#!/usr/bin/env python3
"""vk-agent: the wrapper of the Vikunja agent pipeline, contract v1.

Installed in the vk-agent workspace image as /usr/local/bin/vk-agent. The normative source is
vikunja-deployment/docs/agent-workflow.md ("contract v1"); docs/coder-handover.md describes the parts that may
be tuned. The model decides, the wrapper writes: this program reads the card, runs `claude -p` as the separate
Unix user vk-model, validates the one JSON outcome and does every external write itself.

Standard library only. Exit codes: 0 done (also: lock held, card not ours), 1 a write-back step failed (the
card stays assigned, so the dispatcher's stale return recovers it), 2 bad run input, 3 a token was rejected.

Repository handling (a hardening of the contract's "Branch and pull request", same observable behaviour):
the wrapper keeps a private bare repository $HOME/vk-git-<card>.git (mode 0700) and never runs git as itself
inside the model's checkout. The model's checkout $HOME/vk-repo-<card> belongs to vk-model; after the run the
wrapper has vk-model write a git bundle of vk/<card>, fetches that bundle into the private repository with
object checks, requires a fast-forward, and pushes from there. A hook, fsmonitor or filter the model plants in
its checkout therefore never runs as the wrapper's user, who holds the GitHub token.
"""

import base64
import fcntl
import grp
import html
import http.client
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from html.parser import HTMLParser
from pathlib import Path

CONTRACT_VERSION = 1
BOT_USERNAME = "bot-agent"
IN_PROGRESS = "In progress"
NEEDS_CLARIFICATION = "Needs clarification"
READY_FOR_REVIEW = "Ready for review"  # where a card with a pull request waits for a person; optional on a board
SAFE_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
SAFE_VALUE = re.compile(r"[A-Za-z0-9:._+-]+")
RUN_ID = re.compile(r"(?:[a-z0-9]{1,12}-)?vk-[0-9]+")
REPO_NAME = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
REF_NAME = re.compile(r"[A-Za-z0-9._/-]{1,200}")
SHA = re.compile(r"[0-9a-f]{40}([0-9a-f]{24})?")
PER_PAGE = 50
TRIES = 3
MAX_RETRY_AFTER = 120
ATTACH_MAX_COUNT = 20
ATTACH_MAX_BYTES = 10 * 1024 * 1024
ATTACH_MAX_TOTAL = 50 * 1024 * 1024
MODEL_GRACE_SECONDS = 30
MAX_MODEL_SECONDS = 24 * 3600  # a sanity cap; the real limit comes from VK_DEADLINE
MAX_BUNDLE_BYTES = 512 * 1024 * 1024  # the model's commits of one run; more is refused
MAX_RESULT_BYTES = 16 * 1024 * 1024  # the model's JSON result; more is refused unread
WATCH_SECONDS = 5  # how often the wrapper looks at the model's live output while it runs
ANSWER_GRACE_SECONDS = 20  # after the final answer, claude may still wait for background tasks; then they are ended
SCREENSHOT_MAX_COUNT = 3
SCREENSHOT_MAX_BYTES = 5 * 1024 * 1024
SCREENSHOT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,40}\.png")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
WARNINGS_MAX = 3

OUTCOME_SCHEMA = {
    "type": "object",
    "additionalProperties": False,
    "required": ["outcome", "language"],
    "properties": {
        "outcome": {"type": "string", "enum": ["pr", "questions", "gave_up"]},
        "language": {"type": "string"},
        "pr_title": {"type": "string"},
        "pr_body": {"type": "string"},
        "summary": {"type": "string"},
        "questions": {"type": "array", "items": {"type": "string"}},
        "reason": {"type": "string"},
        # Things the reviewer must not miss (risks, side effects, untested parts); shown prominently.
        "warnings": {"type": "array", "items": {"type": "string"}},
        # PNG files the model saved in the run directory's screenshots folder; attached to the card.
        "screenshots": {"type": "array", "items": {
            "type": "object", "additionalProperties": False, "required": ["file", "caption"],
            "properties": {"file": {"type": "string"}, "caption": {"type": "string"}}}},
    },
}

FILE_TOOLS = ["Read", "Edit", "Write", "Glob", "Grep"]  # must be allowed explicitly: dontAsk refuses the rest
GIT_TOOLS = [
    "Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)",
    "Bash(git add:*)", "Bash(git commit:*)",
]
DEFAULT_CONFIG = {
    "model": "sonnet",
    "max_turns": 60,
    "max_budget_usd": 5,
    # Build and test commands of the repositories (tunable in /etc/vk-agent/config.json, key build_tools).
    "build_tools": [
        "Bash(mvn:*)", "Bash(./mvnw:*)", "Bash(java:*)", "Bash(javac:*)",
        "Bash(npm:*)", "Bash(npx:*)", "Bash(node:*)",
        "Bash(ls:*)", "Bash(cat:*)", "Bash(head:*)", "Bash(tail:*)", "Bash(wc:*)", "Bash(find:*)", "Bash(grep:*)",
    ],
}
PROMPT = (
    "Work on the Vikunja card whose files are in {run_dir}: read card.md, comments.md and attachments.md "
    "there first, then work in the current directory, which is the repository checkout on the branch vk/{card}. "
    "Follow your system instructions and end with exactly one JSON outcome."
)


class InputError(Exception):
    """The run input (environment or stdin line) is not what the contract promises."""


class Stopped(Exception):
    """TERM, INT or HUP arrived."""


class Failed(Exception):
    """The run ends as `failed`; the message is for the log only and never contains card or model text."""


class ApiError(Exception):
    def __init__(self, method, url, status, unclear=False, service=""):
        path = urllib.parse.urlsplit(url).path
        super().__init__(f"{service} {method} {path} -> {status}".strip())
        self.status = status
        self.unclear = unclear  # no answer, or a 5xx: the request may or may not have taken effect
        self.service = service


class Unauthorized(ApiError):
    pass


def utcnow():
    return datetime.now(timezone.utc)


def stamp(moment):
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --- HTTP -----------------------------------------------------------------------------------------------

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Every request carries a token; a redirect would send it on (urllib keeps Authorization), so none is followed."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None  # urllib then raises HTTPError with the 3xx status


_OPENER = urllib.request.build_opener(_NoRedirect)


def urllib_transport(method, url, headers, body, timeout=60):
    if not url.startswith("https://"):
        raise urllib.error.URLError("only https is allowed")
    request = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with _OPENER.open(request, timeout=timeout) as response:
            return response.status, dict(response.headers), response.read()
    except urllib.error.HTTPError as exc:
        return exc.code, dict(exc.headers or {}), exc.read()


def _retry_after(headers, default):
    for key, value in (headers or {}).items():
        if key.lower() == "retry-after":
            try:
                return max(1, min(MAX_RETRY_AFTER, int(value)))
            except ValueError:
                return default
    return default


class Api:
    """JSON over HTTP with the contract's retry rule: 3 tries, 429 honours Retry-After, 401 never retries."""

    def __init__(self, base, headers, transport, sleep, service):
        self.service = service
        self.base = base.rstrip("/")
        self.headers = headers
        self.transport = transport
        self.sleep = sleep

    def url(self, path, params=None):
        query = "?" + urllib.parse.urlencode(params, doseq=True) if params else ""
        return f"{self.base}{path}{query}"

    def call(self, method, path, *, params=None, body=None, tries=TRIES, raw=False, files=None):
        url = self.url(path, params)
        headers = dict(self.headers)
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if files is not None:  # [(field, filename, content_type, bytes)] as multipart/form-data
            boundary = "vk-agent-" + base64.b32encode(os.urandom(15)).decode().lower()
            chunks = []
            for name, filename, ctype, content in files:
                chunks.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"; '
                              f'filename="{filename}"\r\nContent-Type: {ctype}\r\n\r\n'.encode() + content + b"\r\n")
            data = b"".join(chunks) + f"--{boundary}--\r\n".encode()
            headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
        last = None
        for attempt in range(1, tries + 1):
            svc = self.service
            try:
                status, answer_headers, payload = self.transport(method, url, headers, data)
            except (OSError, urllib.error.URLError, http.client.HTTPException) as exc:
                last = ApiError(method, url, type(exc).__name__, unclear=True, service=svc)
                self.sleep(2 * attempt)
                continue
            if status == 401:
                raise Unauthorized(method, url, status, service=svc)
            if status == 429 or (status == 403 and any(k.lower() == "retry-after" for k in answer_headers or {})):
                last = ApiError(method, url, status, service=svc)
                self.sleep(_retry_after(answer_headers, 10 * attempt))
                continue
            if status >= 500:
                last = ApiError(method, url, status, unclear=True, service=svc)
                self.sleep(2 * attempt)
                continue
            if 200 <= status < 300:
                if raw:
                    return payload
                try:
                    return json.loads(payload) if payload.strip() else None
                except ValueError as exc:
                    raise ApiError(method, url, "invalid-json", service=svc) from exc
            raise ApiError(method, url, status, service=svc)
        raise last


class Vikunja:
    def __init__(self, public_url, token, transport, sleep):
        self.api = Api(public_url.rstrip("/") + "/api/v2",
                       {"Authorization": f"Bearer {token}", "Accept": "application/json"}, transport, sleep,
                       "vikunja")

    def items(self, path, params=None):
        """Every item of a list, page by page with per_page 50 until a page is short."""
        page = 1
        while True:
            query = dict(params or {})
            query.update({"page": page, "per_page": PER_PAGE})
            body = self.api.call("GET", path, params=query)
            if isinstance(body, list):
                batch, pages = body, None
            else:
                batch, pages = (body or {}).get("items") or [], (body or {}).get("total_pages")
            yield from batch
            if len(batch) < PER_PAGE or (pages is not None and page >= int(pages)):
                return
            page += 1

    def me(self):
        return self.api.call("GET", "/user")

    def task(self, task_id):
        return self.api.call("GET", f"/tasks/{task_id}", params={"expand": ["buckets"]})

    def comments(self, task_id):
        found = list(self.items(f"/tasks/{task_id}/comments"))
        return sorted(found, key=lambda c: (str(c.get("created") or ""), c.get("id") or 0))

    def attachments(self, task_id):
        return list(self.items(f"/tasks/{task_id}/attachments"))

    def download(self, task_id, attachment_id):
        return self.api.call("GET", f"/tasks/{task_id}/attachments/{attachment_id}", raw=True)

    def upload(self, task_id, filename, content):
        # One try: an unclear answer is not retried, so an attachment is never uploaded twice.
        return self.api.call("POST", f"/tasks/{task_id}/attachments",
                             files=[("files", filename, "image/png", content)], tries=1)

    def add_comment(self, task_id, comment_html):
        # Raw HTML and no format=markdown: Markdown rendering would replace the hidden marker.
        return self.api.call("POST", f"/tasks/{task_id}/comments", body={"comment": comment_html}, tries=1)

    def kanban_view(self, project_id):
        views = self.api.call("GET", f"/projects/{project_id}/views") or []
        views = views.get("items", []) if isinstance(views, dict) else views
        kanban = [v for v in views if v.get("view_kind") == "kanban"]
        if len(kanban) != 1:
            raise Failed(f"project {project_id} has {len(kanban)} kanban views")
        return kanban[0]["id"]

    def bucket_id(self, project_id, view_id, title):
        for bucket in self.items(f"/projects/{project_id}/views/{view_id}/buckets"):
            if bucket.get("title") == title:
                return bucket["id"]
        raise Failed(f"project {project_id} has no column {title!r}")

    def move(self, project_id, view_id, bucket, task_id):
        self.api.call("PUT", f"/projects/{project_id}/views/{view_id}/buckets/{bucket}/tasks",
                      body={"task_id": task_id})

    def unassign(self, task_id, user_id):
        self.api.call("DELETE", f"/tasks/{task_id}/assignees/{user_id}")


class GitHub:
    def __init__(self, api_base, token, transport, sleep):
        self.api = Api(api_base, {
            "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "vk-agent",
        }, transport, sleep, "github")

    def default_branch(self, repo):
        branch = (self.api.call("GET", f"/repos/{repo}") or {}).get("default_branch")
        if not isinstance(branch, str) or not REF_NAME.fullmatch(branch) or ".." in branch:
            raise Failed("the repository has no usable default branch")
        return branch

    def open_pull(self, repo, branch):
        owner = repo.split("/", 1)[0]
        found = self.api.call("GET", f"/repos/{repo}/pulls",
                              params={"state": "open", "head": f"{owner}:{branch}", "per_page": 10}) or []
        return found[0] if found else None

    def create_pull(self, repo, *, title, head, base, body, draft):
        payload = {"title": title, "head": head, "base": base, "body": body, "draft": draft}
        try:
            return self.api.call("POST", f"/repos/{repo}/pulls", body=payload, tries=1)
        except ApiError as exc:
            if exc.status == 422 and draft:
                # Draft pull requests are not available on every plan (private repositories on GitHub Free).
                payload["draft"] = False
                return self.api.call("POST", f"/repos/{repo}/pulls", body=payload, tries=1)
            raise

    def update_body(self, repo, number, body):
        return self.api.call("PATCH", f"/repos/{repo}/pulls/{number}", body={"body": body})


# --- Text ---------------------------------------------------------------------------------------------

class _TextOf(HTMLParser):
    BLOCK = {"p", "div", "br", "li", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "pre", "blockquote"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag == "li":
            self.parts.append("\n- ")
        elif tag in self.BLOCK:
            self.parts.append("\n")
        if tag == "img":
            alt = dict(attrs).get("alt")
            self.parts.append(f"[image{': ' + alt if alt else ''}]")

    def handle_endtag(self, tag):
        if tag in self.BLOCK:
            self.parts.append("\n")

    def handle_data(self, data):
        self.parts.append(data)

    def handle_comment(self, data):
        pass  # hidden markers and every other HTML comment are dropped


def text_of(markup):
    """Plain text of Vikunja's rich text: tags become line breaks, `<!-- -->` comments are removed."""
    parser = _TextOf()
    parser.feed(markup or "")
    parser.close()
    text = "".join(parser.parts)
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    text = re.sub(r"[ \t]+\n", "\n", text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def strip_markup(text):
    """Entities decoded, HTML comments, tags and stray comment delimiters removed, repeated until nothing changes.

    One pass is not enough: `<!<!---->` or `&lt;!--` turn into a fresh `<!--` after a single removal.
    """
    previous = None
    while previous != text:
        previous = text
        text = html.unescape(text)
        text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
        text = re.sub(r"<[^>]*>", "", text)
        text = text.replace("<!--", "").replace("-->", "")
    return text


def no_mentions(text):
    return text.replace("@", "(at)").replace("\uff20", "(at)")  # @ and the full-width ＠


def clean(value, limit, *, one_line=False, max_lines=None):
    """A model string made safe to post: no tags, no comment delimiters, no @, capped with an ellipsis."""
    text = no_mentions(strip_markup(str(value or "")))
    if one_line:
        text = " ".join(text.split())
    else:
        lines = [line.rstrip() for line in text.strip().splitlines()]
        if max_lines is not None and len(lines) > max_lines:
            lines = lines[:max_lines]
            lines[-1] = lines[-1] + "…"
        text = "\n".join(lines)
    text = text.strip()
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    return text


def as_html(text):
    return html.escape(text).replace("\n", "<br>")


def link(url):
    safe = html.escape(url, quote=True)
    return f'<a href="{safe}">{safe}</a>'


def safe_name(index, name):
    base = re.sub(r"[^A-Za-z0-9._-]", "_", name or "") or "file"
    base = base.lstrip(".") or "file"
    return f"{index:02d}-{base}"[:80]


def https_url(text):
    parts = urllib.parse.urlsplit(text or "")
    return parts.scheme == "https" and bool(parts.hostname) and not re.search(r"[\s\"'<>]", text)


def marker(outcome, now, run, lang):
    values = {"outcome": outcome, "ts": stamp(now), "run": run, "lang": lang}
    for key, value in values.items():
        if not SAFE_VALUE.fullmatch(value):
            raise ValueError(f"marker value {key} is not safe")
    return f"<!-- vk-agent v1 outcome={outcome} ts={values['ts']} run={run} lang={lang} -->"


FRAMES = {
    "en": {
        "pr": "Pull request:",
        "preview": ("Preview (a prediction): once the build has finished, the preview should be available at {link}. "
                    "If the page does not load yet, the build is still running or has failed."),
        "questions_intro": "The AI agent needs more information before it can continue:",
        "questions_outro": ("Please answer in a comment on this card. A person then moves the card back to Accepted, "
                            "and the agent continues where it stopped."),
        "gave_up": "The AI agent could not complete this card. Reason:",
        "failed": "The AI agent run ended without a result (run {run}).",
        "branch": "The work so far is on the branch {branch}.",
        "next": "A person will look at this. To try again, add details and move the card back to Accepted.",
        "warning": "Warning:",
        "screenshots": "Screenshots, attached to this card:",
    },
    "de": {
        "pr": "Pull Request:",
        "preview": ("Vorschau (eine Vorhersage): Sobald der Build fertig ist, sollte die Vorschau unter {link} "
                    "erreichbar sein. Lädt die Seite noch nicht, läuft der Build noch oder ist fehlgeschlagen."),
        "questions_intro": "Der KI-Agent braucht weitere Angaben, bevor er weitermachen kann:",
        "questions_outro": ("Bitte antworten Sie in einem Kommentar auf dieser Karte. Danach schiebt eine Person die "
                            "Karte zurück nach Accepted, und der Agent macht dort weiter, wo er aufgehört hat."),
        "gave_up": "Der KI-Agent konnte diese Karte nicht erledigen. Grund:",
        "failed": "Der Lauf des KI-Agenten endete ohne Ergebnis (Lauf {run}).",
        "branch": "Der bisherige Stand liegt im Branch {branch}.",
        "next": ("Eine Person sieht sich das an. Für einen neuen Versuch ergänzen Sie Details und schieben die Karte "
                 "zurück nach Accepted."),
        "warning": "Achtung:",
        "screenshots": "Screenshots, an dieser Karte angehängt:",
    },
}


def p(text_html):
    return f"<p>{text_html}</p>"


def comment_body(kind, lang, *, run, branch, branch_pushed, pr_url=None, preview=None, summary=None,
                 questions=None, reason=None, warnings=None, screenshots=None):
    """The HTML of the wrapper's one comment, without the marker. Model strings must already be clean()ed.

    Vikunja's editor keeps no colours, so a warning is made visible by what it does keep: a quote block, bold
    text and a warning sign.
    """
    def warn(f):
        if not warnings:
            return []
        inner = "".join(p(f"<strong>\u26a0\ufe0f {html.escape(f['warning'])} {as_html(w)}</strong>") for w in warnings)
        return [f"<blockquote>{inner}</blockquote>"]

    def shots(f):
        if not screenshots:
            return []
        items = "".join(f"<li>{as_html(caption)} ({html.escape(name)})</li>" for name, caption in screenshots)
        return [p(html.escape(f["screenshots"])), f"<ul>{items}</ul>"]

    def build(language):
        f = FRAMES[language]
        parts = []
        if kind == "pr":
            parts.append(p(f"{html.escape(f['pr'])} {link(pr_url)}"))
            if preview:
                parts.append(p(html.escape(f["preview"]).replace("{link}", link(preview))))
            parts += warn(f)
            if summary:
                parts.append(p(as_html(summary)))
            return parts + shots(f)
        if kind == "questions":
            items = "".join(f"<li>{as_html(q)}</li>" for q in questions)
            return [p(html.escape(f["questions_intro"])), f"<ol>{items}</ol>"] + warn(f) + shots(f) + \
                [p(html.escape(f["questions_outro"]))]
        if kind == "gave_up":
            parts.append(p(f"{html.escape(f['gave_up'])} {as_html(reason)}"))
            parts += warn(f)
        else:
            parts.append(p(html.escape(f["failed"].format(run=run))))
        if branch_pushed:
            parts.append(p(html.escape(f["branch"].format(branch=branch))))
        parts.append(p(html.escape(f["next"])))
        return parts

    if lang == "both":
        return "".join(build("en") + build("de"))
    return "".join(build(lang))


def pr_body(text, *, card, card_url, instance, run, warnings=None):
    body = strip_markup(str(text or ""))
    body = "\n".join(line for line in body.splitlines() if "vk-card" not in line)
    body = no_mentions(body).strip()
    if len(body) > 20000:
        body = body[:19999].rstrip() + "…"
    head = f"From Vikunja card [#{card}]({card_url})"
    if warnings:  # GitHub renders this alert in red; the texts are clean()ed one-liners
        head += "\n\n> [!CAUTION]\n" + "\n".join(f"> - {w}" for w in warnings)
    tail = f"<!-- vk-card v1 card={card} instance={instance} run={run} -->"
    return f"{head}\n\n{body}\n\n{tail}" if body else f"{head}\n\n{tail}"


def pr_marker(body):
    found = re.search(r"<!--\s*vk-card\s+v1\s+([^>]*?)\s*-->", body or "")
    if not found:
        return None
    return dict(re.findall(r"([a-z_]+)=([A-Za-z0-9:._+-]+)", found.group(1)))


# --- Processes ----------------------------------------------------------------------------------------

class Runner:
    """Every process the wrapper starts. The test suite swaps it for one that needs no sudo and no vk-model."""

    model_user = "vk-model"
    model_home = "/home/vk-model"
    shared_group = "vkwork"

    def run(self, argv, *, env, cwd=None, timeout=900):
        return subprocess.run(argv, env=env, cwd=cwd, timeout=timeout, capture_output=True, text=True, check=False)

    def sudo(self, argv, timeout=300):
        return subprocess.run(["sudo", "-n", *argv], env={"PATH": SAFE_PATH}, timeout=timeout,
                              capture_output=True, text=True, check=False)

    def as_model(self, argv, env_names):
        """argv run as vk-model with exactly the variables named (sudo resets everything else) and umask 002."""
        names = ",".join(env_names)
        return ["sudo", "-n", "-u", self.model_user, f"--preserve-env={names}",
                "sh", "-c", 'umask 002; exec "$@"', "sh", *argv]

    def grant_traverse(self, home):
        subprocess.run(["setfacl", "-m", f"u:{self.model_user}:x", str(home)], check=True,
                       capture_output=True, timeout=60)

    def give_to_model(self, path):
        result = self.sudo(["chown", "-R", f"{self.model_user}:{self.shared_group}", str(path)])
        if result.returncode != 0:
            raise Failed("could not hand the checkout to the model user")

    def remove_model_path(self, path):
        self.sudo(["rm", "-rf", "--one-file-system", str(path)])

    def reset_model_config(self):
        self.sudo(["rm", "-rf", f"{self.model_home}/.claude", f"{self.model_home}/.claude.json"])

    def signal_model(self, signame):
        self.sudo(["pkill", f"-{signame}", "-u", self.model_user])

    def kill_model_processes(self, attempts=10):
        """SIGKILL every process of the model user until none is left (zombies aside); False if some survive."""
        for _ in range(attempts):
            self.sudo(["pkill", "-KILL", "-u", self.model_user])
            if self.sudo(["pgrep", "-r", "R,S,D,T,t", "-u", self.model_user]).returncode == 1:
                return True
            time.sleep(0.2)
        return False

    def stop_model_helpers(self):
        """SIGKILL every process of the model user except claude itself (its background tasks such as a dev server);
        claude then sees them end and exits. Returns how many were signalled."""
        keep = set(self.sudo(["pgrep", "-u", self.model_user, "-x", "claude"]).stdout.split())
        pids = [pid for pid in self.sudo(["pgrep", "-u", self.model_user]).stdout.split() if pid.isdigit() and pid not in keep]
        if pids:
            self.sudo(["kill", "-KILL", *pids])
        return len(pids)

    def group_id(self):
        try:
            return grp.getgrnam(self.shared_group).gr_gid
        except KeyError:
            return -1


@dataclass
class Settings:
    home: Path
    claude: str = "claude"
    instructions: str = "/etc/vk-agent/instructions.md"
    config_file: str = "/etc/vk-agent/config.json"
    git_base: str = "https://github.com/"
    github_api: str = "https://api.github.com"
    config: dict = field(default_factory=dict)


# --- The run ------------------------------------------------------------------------------------------

class Run:
    def __init__(self, environ, stdin, *, settings, runner=None, transport=urllib_transport, sleep=time.sleep,
                 clock=utcnow, out=None):
        self.environ = environ
        self.stdin = stdin
        self.settings = settings
        self.runner = runner or Runner()
        self.transport = transport
        self.sleep = sleep
        self.clock = clock
        self.out = out or sys.stdout
        self.phase = "start"
        self.can_write = False
        self.signalled = None
        self.model_proc = None
        self.model_ran = False
        self.repo_ready = False
        self.collected = False
        self.comments = []

    # logging: ids and outcomes only, never card text, model text or a token
    def log(self, message):
        try:
            print(f"{stamp(self.clock())} vk-agent card={getattr(self, 'card', '?')} {message}", file=self.out,
                  flush=True)
        except (OSError, ValueError):
            pass  # a full disk must not stop the write-back

    # -- input --------------------------------------------------------------------------------------------
    def read_env(self):
        env = self.environ
        card = env.get("VK_CARD", "")
        if not card.isdigit():
            raise InputError("VK_CARD is not a card id")
        self.card = int(card)
        project = env.get("VK_PROJECT", "")
        if not project.isdigit():
            raise InputError("VK_PROJECT is not a project id")
        self.project = int(project)
        self.repo = env.get("VK_REPO", "")
        if not REPO_NAME.fullmatch(self.repo) or ".." in self.repo:
            raise InputError("VK_REPO is not owner/name")
        self.vk_url = env.get("VK_URL", "")
        if not https_url(self.vk_url):
            raise InputError("VK_URL is not an https URL")
        if not self.vk_url.endswith("/"):
            self.vk_url += "/"
        self.run_id = env.get("VK_RUN", "")
        if not RUN_ID.fullmatch(self.run_id) or not self.run_id.endswith(f"vk-{self.card}"):
            raise InputError("VK_RUN does not match the card")
        self.preview = env.get("VK_PREVIEW_URL", "")
        self.draft = env.get("VK_PR_DRAFT", "true") != "false"
        self.branch = f"vk/{self.card}"
        self.started = self.clock()
        try:
            deadline = datetime.strptime(env.get("VK_DEADLINE", ""), "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        except ValueError:
            deadline = self.started + timedelta(hours=6)
            self.log("VK_DEADLINE missing or malformed; assuming 6 hours")
        self.deadline = deadline
        left = max(timedelta(0), deadline - self.started)
        self.model_stop_at = max(deadline - timedelta(hours=1), self.started + left / 4)

    def read_secrets(self):
        line = self.stdin.readline()
        try:
            data = json.loads(line)
        except ValueError as exc:
            raise InputError("stdin is not one JSON line") from exc
        if not isinstance(data, dict) or data.get("v") != CONTRACT_VERSION:
            raise InputError("stdin has no contract version 1")
        vikunja, github = data.get("vikunja_token"), data.get("github_token")
        if not (isinstance(vikunja, str) and vikunja.strip() and isinstance(github, str) and github.strip()):
            raise InputError("a token on stdin is empty")
        return vikunja.strip(), github.strip()

    # -- main ---------------------------------------------------------------------------------------------
    def main(self):
        try:
            self.read_env()
        except InputError as exc:
            self.card = "?"
            self.log(f"bad run input: {exc}")
            return 2
        lock = os.open(self.settings.home / f"vk-agent-{self.card}.lock", os.O_RDWR | os.O_CREAT, 0o600)
        try:
            return self._locked(lock)
        finally:
            os.close(lock)  # releases the flock

    def _locked(self, lock):
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.log("another wrapper holds the lock for this card; exiting without a write")
            return 0
        try:
            vikunja_token, github_token = self.read_secrets()
        except InputError as exc:
            self.log(f"bad run input: {exc}")
            return 2
        self.vk = Vikunja(self.vk_url, vikunja_token, self.transport, self.sleep)
        self.gh = GitHub(self.settings.github_api, github_token, self.transport, self.sleep)
        self.github_token = github_token
        self.config = {**DEFAULT_CONFIG, **self.settings.config}
        previous = {s: signal.signal(s, self._on_signal) for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
        try:
            return self._main()
        except Stopped:
            self.log("stopped before the start check; nothing written")
            return 0
        finally:
            for sig, handler in previous.items():
                signal.signal(sig, handler)

    def _main(self):
        self.log(f"start run={self.run_id} repo={self.repo}")
        try:
            self.me = self.vk.me()
            card = self.vk.task(self.card)
        except Unauthorized as exc:
            self.log(f"Vikunja rejected the token: {exc}")
            return 3
        except ApiError as exc:
            self.log(f"start check failed: {exc}")
            return 1
        columns = [b.get("title") for b in card.get("buckets") or []]
        assigned = any(a.get("id") == self.me.get("id") for a in card.get("assignees") or [])
        if IN_PROGRESS not in columns or not assigned or self.me.get("username") != BOT_USERNAME:
            self.log("card is not In progress with bot-agent assigned; nothing to do")
            return 0
        self.card_data = card
        self.can_write = True

        outcome = None
        try:
            self.phase = "prefetch"
            self.prefetch()
            self.phase = "clone"
            self.prepare_repo()
            self.phase = "model"
            result = self.run_model()
            self.phase = "collect"
            commits = self.collect_commits()
            outcome = self.validate(result, commits)
        except Stopped:
            self.log(f"signal {self.signalled} during {self.phase}")
        except Failed as exc:
            self.log(f"failed during {self.phase}: {exc}")
        except Unauthorized as exc:
            if exc.service == "vikunja":
                self.log(f"Vikunja rejected the token during {self.phase}: {exc}")
                return 3  # no comment can be posted; the stale return recovers the card
            self.log(f"a token was rejected during {self.phase}: {exc}")
        except Exception as exc:  # noqa: BLE001 - any error before the write-back ends as `failed`
            self.log(f"failed during {self.phase}: {type(exc).__name__}: {exc}")
        finally:
            self.phase = "stopping"  # from here on a signal is recorded, never raised
            try:
                self.stop_model()
            except Exception as exc:  # noqa: BLE001
                self.log(f"stopping the model failed: {type(exc).__name__}")
        if outcome is not None and self.signalled:
            self.log(f"signal {self.signalled} arrived after the model; the run ends as failed")
            outcome = None
        if outcome is None and self.model_ran and self.repo_ready and not self.collected:
            # A run that ended early (signal, time limit, bad result) still pushes the commits that exist.
            self.phase = "collect-late"
            try:
                self.collect_commits()
            except Exception as exc:  # noqa: BLE001 - nothing may stop the failed write-back now
                self.log(f"could not collect the model's commits: {type(exc).__name__}: {exc}")
        self.phase = "writeback"
        try:
            return self.write_back(outcome or {"outcome": "failed"})
        except Unauthorized as exc:
            self.log(f"a token was rejected during write-back: {exc}")
            return 3
        except Exception as exc:  # noqa: BLE001 - the card stays assigned, so the stale return recovers it
            self.log(f"write-back stopped: {type(exc).__name__}: {exc}")
            return 1

    def _on_signal(self, signum, frame):
        self.signalled = signal.Signals(signum).name
        if self.phase in ("start", "prefetch", "clone", "model"):
            raise Stopped()
        # collect, stopping, writeback: recorded only; the run finishes its steps and ends as failed

    # -- prefetch -----------------------------------------------------------------------------------------
    def _write(self, path, data, mode=0o640):
        path.write_bytes(data if isinstance(data, bytes) else data.encode())
        os.chmod(path, mode)
        os.chown(path, -1, self.runner.group_id())

    def prefetch(self):
        home = self.settings.home
        self.runner.grant_traverse(home)
        run_dir = home / f"vk-run-{self.card}"
        shutil.rmtree(run_dir, ignore_errors=True)
        run_dir.mkdir(mode=0o750)
        os.chown(run_dir, -1, self.runner.group_id())
        os.chmod(run_dir, 0o2750)
        self.run_dir = run_dir
        # The model may write here (group vkwork, setgid): check scripts in work/, PNG files in screenshots/.
        for name in ("work", "screenshots"):
            (run_dir / name).mkdir(mode=0o770)
            os.chown(run_dir / name, -1, self.runner.group_id())
            os.chmod(run_dir / name, 0o2770)
        card = self.card_data

        labels = ", ".join(str(label.get("title", "")) for label in card.get("labels") or []) or "none"
        columns = ", ".join(str(b.get("title", "")) for b in card.get("buckets") or [])
        card_md = (
            f"# Card #{self.card}: {card.get('title', '')}\n\n"
            f"- Project: {self.environ.get('VK_PROJECT_TITLE', '')}\n"
            f"- Column: {columns}\n- Labels: {labels}\n"
            f"- Created: {card.get('created', '')}\n- Updated: {card.get('updated', '')}\n\n"
            f"## Description\n\n{text_of(card.get('description')) or '(empty)'}\n"
        )
        self._write(run_dir / "card.md", card_md)

        reporter = (card.get("created_by") or {}).get("id")
        self.comments = self.vk.comments(self.card)
        lines = [f"# Comments on card #{self.card}, oldest first\n"]
        for comment in self.comments:
            author = comment.get("author") or {}
            if author.get("username") == BOT_USERNAME:
                role = "agent"
            elif author.get("id") == reporter:
                role = "reporter"
            else:
                role = "person"
            when = str(comment.get("created") or "")
            lines.append(f"## {when} · {author.get('username', '?')} ({role})\n\n{text_of(comment.get('comment'))}\n")
        if not self.comments:
            lines.append("(no comments)\n")
        self._write(run_dir / "comments.md", "\n".join(lines))

        folder = run_dir / "attachments"
        folder.mkdir(mode=0o2750)
        os.chown(folder, -1, self.runner.group_id())
        os.chmod(folder, 0o2750)
        listed, skipped, total = [], [], 0
        for index, item in enumerate(self.vk.attachments(self.card), start=1):
            info = item.get("file") or {}
            original = str(info.get("name") or "")
            size = info.get("size") if isinstance(info.get("size"), int) else 0
            if len(listed) >= ATTACH_MAX_COUNT:
                skipped.append((original, "more than 20 attachments"))
                continue
            if size > ATTACH_MAX_BYTES:
                skipped.append((original, "larger than 10 MiB"))
                continue
            if total + size > ATTACH_MAX_TOTAL:
                skipped.append((original, "over the 50 MiB total"))
                continue
            data = self.vk.download(self.card, item.get("id"))
            if len(data) > ATTACH_MAX_BYTES or total + len(data) > ATTACH_MAX_TOTAL:
                skipped.append((original, "over a size cap"))
                continue
            total += len(data)
            name = safe_name(index, original)
            self._write(folder / name, data)
            listed.append((name, original, len(data), str(info.get("mime") or "")))
        md = ["# Attachments\n", "Never execute an attachment.\n"]
        md += [f"- {name}: original name {orig!r}, {size} bytes, {mime or 'unknown type'}" for name, orig, size, mime in listed]
        md += [f"- skipped {orig!r}: {why}" for orig, why in skipped]
        if not listed and not skipped:
            md.append("(no attachments)")
        self._write(run_dir / "attachments.md", "\n".join(md) + "\n")
        self.log(f"prefetch done comments={len(self.comments)} attachments={len(listed)} skipped={len(skipped)}")

    # -- repository ---------------------------------------------------------------------------------------
    def _git_env(self, network=False):
        env = {"PATH": SAFE_PATH, "HOME": str(self.settings.home), "LANG": "C", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
        if network:
            basic = base64.b64encode(f"x-access-token:{self.github_token}".encode()).decode()
            env.update({"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.extraHeader",
                        "GIT_CONFIG_VALUE_0": f"Authorization: Basic {basic}"})
        return env

    def git(self, *args, network=False, check=True, timeout=900):
        argv = ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                "-c", "protocol.file.allow=always", "-C", str(self.private), *args]
        try:
            result = self.runner.run(argv, env=self._git_env(network), timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            raise Failed(f"git {args[0]} timed out") from exc
        if check and result.returncode != 0:
            raise Failed(f"git {args[0]} failed with exit {result.returncode}")
        return result.stdout.strip()

    def model_git(self, *args):
        env = {"PATH": SAFE_PATH, "HOME": self.runner.model_home, "LANG": "C", "GIT_TERMINAL_PROMPT": "0"}
        argv = self.runner.as_model(["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                                     "-C", str(self.checkout), *args], sorted(env))
        try:
            result = self.runner.run(argv, env=env, timeout=600)
        except subprocess.TimeoutExpired as exc:
            raise Failed(f"git {args[0]} in the checkout timed out") from exc
        if result.returncode != 0:
            raise Failed(f"git {args[0]} in the checkout failed with exit {result.returncode}")
        return result.stdout.strip()

    def rev(self, ref):
        value = self.git("rev-parse", "--verify", "-q", ref, check=False)
        return value if SHA.fullmatch(value) else None

    def is_ancestor(self, older, newer):
        argv = ["git", "-c", "core.hooksPath=/dev/null", "-C", str(self.private), "merge-base", "--is-ancestor",
                older, newer]
        return self.runner.run(argv, env=self._git_env()).returncode == 0

    def prepare_repo(self):
        home = self.settings.home
        self.private = home / f"vk-git-{self.card}.git"
        self.checkout = home / f"vk-repo-{self.card}"
        self.outbox = home / f"vk-out-{self.card}"
        self.default = self.gh.default_branch(self.repo)
        url = f"{self.settings.git_base}{self.repo}.git"
        if self.private.is_dir() and not (self.private / "HEAD").is_file():
            shutil.rmtree(self.private)  # left over from a run that died between mkdir and init
        if not self.private.is_dir():
            self.private.mkdir(mode=0o700)
            self.git("init", "--bare", "-q")
        os.chmod(self.private, 0o700)
        if self.git("remote", "get-url", "origin", check=False):
            self.git("remote", "set-url", "origin", url)
        else:
            self.git("remote", "add", "origin", url)
        remote = self.git("ls-remote", "origin", f"refs/heads/{self.branch}", network=True)
        has_remote_branch = any(line.split("\t")[-1] == f"refs/heads/{self.branch}" for line in remote.splitlines())
        specs = [f"+refs/heads/{self.default}:refs/remotes/origin/{self.default}"]
        if has_remote_branch:
            specs.append(f"+refs/heads/{self.branch}:refs/remotes/origin/{self.branch}")
        self.git("fetch", "-q", "--no-tags", "origin", *specs, network=True)
        self.git("update-ref", f"refs/heads/{self.default}", f"refs/remotes/origin/{self.default}")
        local = self.rev(f"refs/heads/{self.branch}")
        if has_remote_branch:
            remote_tip = self.rev(f"refs/remotes/origin/{self.branch}")
            if not remote_tip:
                raise Failed("the remote branch did not arrive")
            # Local commits are kept only when they fast-forward from origin's branch.
            if not (local and self.is_ancestor(remote_tip, local)):
                self.git("update-ref", f"refs/heads/{self.branch}", remote_tip)
        else:
            self.git("update-ref", f"refs/heads/{self.branch}", f"refs/remotes/origin/{self.default}")
        self.base_sha = self.rev(f"refs/heads/{self.branch}")
        if not self.base_sha:
            raise Failed("no base commit for the branch")
        self.git("symbolic-ref", "HEAD", f"refs/heads/{self.branch}")

        # A fresh checkout for the model on every run, owned by vk-model, without hardlinks into the private repo.
        # The wrapper only copies the objects (--no-checkout); vk-model writes the working tree itself, so no
        # checkout-time processing of repository content (.gitattributes, filters) ever runs as this user.
        self.runner.remove_model_path(self.checkout)
        result = self.runner.run(
            ["git", "-c", "core.hooksPath=/dev/null", "clone", "-q", "--no-hardlinks", "--no-checkout",
             "--branch", self.branch, str(self.private), str(self.checkout)], env=self._git_env(), timeout=900)
        if result.returncode != 0:
            raise Failed(f"local clone failed with exit {result.returncode}")
        self.runner.give_to_model(self.checkout)
        self.model_git("checkout", "-q", "-f", self.branch)
        self.repo_ready = True
        self.log(f"repository ready default={self.default} remote_branch={'yes' if has_remote_branch else 'no'}")

    def ahead(self):
        count = self.git("rev-list", "--count", f"refs/heads/{self.default}..refs/heads/{self.branch}", check=False)
        return int(count) if count.isdigit() else 0

    def collect_commits(self):
        """Bring the model's commits on vk/<card> into the private repository; returns the commits ahead of default."""
        if not self.model_ran:
            return self.ahead()
        # Nothing of the model may still run while the wrapper reads what it produced (review finding 1).
        if not self.runner.kill_model_processes():
            raise Failed("processes of the model user survived SIGKILL")
        head = self.model_git("symbolic-ref", "-q", "HEAD")
        if head != f"refs/heads/{self.branch}":
            raise Failed("HEAD of the checkout is no longer the card's branch")
        tip = self.model_git("rev-parse", f"refs/heads/{self.branch}")
        if not SHA.fullmatch(tip):
            raise Failed("the branch tip is not a commit id")
        if tip != self.base_sha:
            shutil.rmtree(self.outbox, ignore_errors=True)
            self.runner.remove_model_path(self.outbox)
            self.outbox.mkdir(mode=0o770)
            os.chown(self.outbox, -1, self.runner.group_id())
            os.chmod(self.outbox, 0o2770)
            bundle = self.outbox / "vk.bundle"
            self.model_git("bundle", "create", "-q", str(bundle), f"refs/heads/{self.branch}", f"^{self.base_sha}")
            # The git call above ran as the model user and could have started something; stop it again, then
            # read the bundle only as a regular file (no link, no FIFO) into a copy the model cannot touch.
            if not self.runner.kill_model_processes():
                raise Failed("processes of the model user survived SIGKILL")
            incoming = self.copy_bundle(bundle)
            self.git("-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true", "fetch", "-q", "--no-tags",
                     str(incoming), f"+refs/heads/{self.branch}:refs/vk-model/{self.card}")
            incoming.unlink()
            fetched = self.rev(f"refs/vk-model/{self.card}")
            if not fetched or not self.is_ancestor(self.base_sha, fetched):
                raise Failed("the model's branch does not fast-forward from its base")
            self.git("update-ref", f"refs/heads/{self.branch}", fetched)
            self.runner.remove_model_path(self.outbox)
        commits = self.ahead()
        self.collected = True
        self.log(f"commits ahead of {self.default}: {commits}")
        return commits

    def copy_bundle(self, path):
        """Copy the model's bundle into the private repository: regular file only, never through a link."""
        target = self.private / "incoming.bundle"
        try:
            source = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError as exc:
            raise Failed(f"the bundle cannot be opened safely ({type(exc).__name__})") from exc
        try:
            info = os.fstat(source)
            if not stat.S_ISREG(info.st_mode):
                raise Failed("the bundle is not a regular file")
            if info.st_size > MAX_BUNDLE_BYTES:
                raise Failed("the bundle is larger than the cap")
            if target.is_symlink() or target.exists():
                target.unlink()
            sink = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            copied = 0
            try:
                while chunk := os.read(source, 1 << 20):
                    copied += len(chunk)
                    if copied > MAX_BUNDLE_BYTES:
                        raise Failed("the bundle grew beyond the cap")
                    os.write(sink, chunk)
            finally:
                os.close(sink)
        finally:
            os.close(source)
        return target

    # -- model --------------------------------------------------------------------------------------------
    def run_model(self):
        if not os.path.isfile(self.settings.instructions):
            raise Failed("the instruction file is missing")
        config = self.config
        oauth = self.environ.get("VK_CLAUDE_CODE_OAUTH_TOKEN", "")
        api_key = self.environ.get("ANTHROPIC_API_KEY", "")
        env = {"PATH": SAFE_PATH, "HOME": self.runner.model_home, "LANG": self.environ.get("LANG", "C.UTF-8"),
               "VK_CARD": str(self.card), "VK_RUN": self.run_id, "DISABLE_AUTOUPDATER": "1",
               # Playwright for UI checks: the global package and the browsers baked into the image.
               "NODE_PATH": "/usr/lib/node_modules", "PLAYWRIGHT_BROWSERS_PATH": "/ms-playwright"}
        argv = [self.settings.claude, "-p", PROMPT.format(run_dir=self.run_dir, card=self.card)]
        if oauth:
            env["CLAUDE_CODE_OAUTH_TOKEN"] = oauth
        elif api_key:
            env["ANTHROPIC_API_KEY"] = api_key
            argv.append("--bare")  # --bare reads only ANTHROPIC_API_KEY, so it is used with an API key only
        else:
            raise Failed("no Claude credential in the workspace")
        argv += [
            "--output-format", "stream-json", "--verbose",  # events as they happen: the wrapper sees the final answer
            "--json-schema", json.dumps(OUTCOME_SCHEMA, separators=(",", ":")),
            "--append-system-prompt-file", self.settings.instructions,
            "--permission-mode", "dontAsk",
            "--tools", "Read,Edit,Write,Glob,Grep,Bash",
            "--strict-mcp-config",
            "--setting-sources", "user",
            "--disable-slash-commands",
            "--max-turns", str(int(config["max_turns"])),
            "--max-budget-usd", str(config["max_budget_usd"]),
            "--model", str(config["model"]),
            "--add-dir", str(self.run_dir),
            "--allowedTools", *FILE_TOOLS, *GIT_TOOLS, *[str(t) for t in config["build_tools"]],
        ]
        self.runner.reset_model_config()
        seconds = min((self.model_stop_at - self.clock()).total_seconds(), MAX_MODEL_SECONDS)
        if seconds <= 0:
            raise Failed("no model time left before the deadline")
        home = self.settings.home
        out_path, err_path = home / f"vk-model-{self.card}.out", home / f"vk-model-{self.card}.err"
        self.log(f"model start model={config['model']} limit_seconds={int(seconds)}")
        # stdout goes to a file only this user can open (never into memory unbounded); stderr likewise.
        flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW
        with os.fdopen(os.open(out_path, flags, 0o600), "wb") as stdout, \
                os.fdopen(os.open(err_path, flags, 0o600), "wb") as stderr:
            self.model_ran = True
            self.model_proc = subprocess.Popen(self.runner.as_model(argv, sorted(env)), env=env, cwd=self.checkout,
                                               stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr)
            code = self.wait_for_model(out_path, seconds)
        self.model_proc = None
        self.log(f"model exit={code}")
        if os.path.getsize(out_path) > MAX_RESULT_BYTES:
            raise Failed("the model's output is larger than the cap")
        text = out_path.read_text(errors="replace")
        if code != 0:
            raise Failed(f"claude exited with {code}")
        return result_of(text)

    def wait_for_model(self, out_path, seconds):
        """Wait for claude; once its final answer is in the live output and it still runs ANSWER_GRACE_SECONDS later
        (it waits for background tasks it started, such as `mvn jetty:run`), end those tasks so it can exit."""
        deadline = time.monotonic() + seconds
        answered = None  # monotonic time the final answer was first seen
        watcher = AnswerWatcher(out_path)
        while True:
            try:
                return self.model_proc.wait(timeout=max(0.1, min(WATCH_SECONDS, deadline - time.monotonic())))
            except subprocess.TimeoutExpired:
                pass
            now = time.monotonic()
            if now >= deadline:
                self.log("model time limit reached")
                raise Failed("model time limit")
            if answered is None and watcher.answered():
                answered = now
            if answered is not None and now - answered >= ANSWER_GRACE_SECONDS:
                stopped = self.runner.stop_model_helpers()
                if stopped:
                    self.log(f"final answer given; stopped {stopped} leftover model processes")
                answered = now  # look again after another grace period

    def stop_model(self):
        proc = self.model_proc
        if proc is None:
            if self.model_ran:
                self.runner.kill_model_processes()  # leftovers of a finished run (build daemons, background git)
            return
        self.runner.signal_model("TERM")
        try:
            proc.wait(timeout=MODEL_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            self.runner.signal_model("KILL")
            proc.kill()
            proc.wait(timeout=10)
        if proc.stdout:
            proc.stdout.close()
        self.model_proc = None
        self.runner.kill_model_processes()  # leftovers such as build daemons

    def validate(self, result, commits):
        if not isinstance(result, dict):
            raise Failed("the result is not an object")
        if result.get("is_error") or result.get("subtype") != "success":
            raise Failed(f"the result is an error (subtype {result.get('subtype')!s:.40})")
        out = result.get("structured_output")
        if not isinstance(out, dict):
            raise Failed("structured_output is missing")
        kind = out.get("outcome")
        lang = out.get("language") if out.get("language") in ("de", "en") else "en"

        def text(key):
            value = out.get(key)
            return value if isinstance(value, str) and value.strip() else None

        def extras():
            # Optional fields: malformed entries are dropped, never a reason to fail the run.
            warnings = [w for w in out.get("warnings") or [] if isinstance(w, str) and w.strip()][:WARNINGS_MAX]
            shots = [s for s in out.get("screenshots") or [] if isinstance(s, dict) and isinstance(s.get("file"), str)
                     and isinstance(s.get("caption"), str)][:SCREENSHOT_MAX_COUNT]
            return {"warnings": warnings, "screenshots": shots}

        if kind == "pr":
            if not (text("pr_title") and text("summary")):
                raise Failed("pr without pr_title or summary")
            if commits < 1:
                raise Failed("pr without a commit ahead of the default branch")
            return {"outcome": "pr", "language": lang, "pr_title": out["pr_title"], "pr_body": out.get("pr_body") or "",
                    "summary": out["summary"], **extras()}
        if kind == "questions":
            questions = out.get("questions")
            if not isinstance(questions, list) or not 1 <= len(questions) <= 5 or \
                    not all(isinstance(q, str) and q.strip() for q in questions):
                raise Failed("questions must be 1 to 5 non-empty strings")
            return {"outcome": "questions", "language": lang, "questions": questions, **extras()}
        if kind == "gave_up":
            if not text("reason"):
                raise Failed("gave_up without a reason")
            return {"outcome": "gave_up", "language": lang, "reason": out["reason"], "warnings": extras()["warnings"]}
        raise Failed("unknown outcome")

    # -- write-back ---------------------------------------------------------------------------------------
    def failed_language(self):
        comments = self.comments
        if not comments:
            try:
                comments = self.vk.comments(self.card)
            except ApiError:
                return "both"
        lang = "both"
        for comment in comments:
            if (comment.get("author") or {}).get("username") != BOT_USERNAME:
                continue
            for body in re.findall(r"<!--\s*vk-agent\s+v1\s+([^>]*?)\s*-->", comment.get("comment") or ""):
                pairs = dict(re.findall(r"([a-z_]+)=([A-Za-z0-9:._+-]+)", body))
                if pairs.get("lang") in ("de", "en"):
                    lang = pairs["lang"]
        return lang

    def write_back(self, outcome):
        kind = outcome["outcome"]
        commits = self.ahead() if self.repo_ready else 0
        instance = urllib.parse.urlsplit(self.vk_url).hostname or "unknown"
        existing, may_push = None, commits > 0
        if commits > 0:
            try:
                existing = self.gh.open_pull(self.repo, self.branch)
            except ApiError as exc:
                self.log(f"pull request lookup failed: {exc}; nothing is pushed")
                may_push, kind = False, "failed"
            if existing is not None:
                mark = pr_marker(existing.get("body"))
                if mark and (mark.get("instance") != instance or mark.get("card") != str(self.card)):
                    self.log("the open pull request belongs to another instance or card; nothing is pushed")
                    may_push, kind, existing = False, "failed", None

        pushed = False
        if may_push:
            try:
                self.git("push", "-q", "origin", f"refs/heads/{self.branch}:refs/heads/{self.branch}", network=True)
                pushed = True
                self.log(f"pushed {self.branch}")
            except Failed as exc:
                self.log(f"push failed: {exc}")
                if kind in ("pr", "questions"):
                    kind = "failed"

        pr_url = None
        if kind == "pr":
            body = pr_body(outcome.get("pr_body"), card=self.card, card_url=f"{self.vk_url}tasks/{self.card}",
                           instance=instance, run=self.run_id,
                           warnings=[clean(w, 300, one_line=True) for w in outcome.get("warnings") or []])
            try:
                if existing is not None:
                    self.gh.update_body(self.repo, existing["number"], body)
                    pr = existing
                else:
                    pr = self.gh.create_pull(self.repo, title=clean(outcome["pr_title"], 120, one_line=True),
                                             head=self.branch, base=self.default, body=body, draft=self.draft)
                pr_url = (pr or {}).get("html_url")
                if not https_url(pr_url or ""):
                    raise Failed("GitHub returned no pull request URL")
                self.pr_number = pr.get("number")
                self.log(f"pull request {'updated' if existing is not None else 'created'} number={self.pr_number}")
            except (ApiError, Failed, KeyError) as exc:
                self.log(f"pull request step failed: {exc}")
                kind = "failed"

        if kind == "failed":
            lang = self.failed_language()
        else:
            lang = outcome["language"]
        preview = None
        if kind == "pr" and self.preview:
            candidate = self.preview.replace("{pr}", str(self.pr_number)).replace("{card}", str(self.card))
            preview = candidate if https_url(candidate) else None
        warnings = [clean(w, 300, one_line=True) for w in outcome.get("warnings") or []] if kind != "failed" else []
        shots = self.upload_screenshots(outcome.get("screenshots") or []) if kind in ("pr", "questions") else []
        content = comment_body(
            kind, lang, run=self.run_id, branch=self.branch, branch_pushed=pushed, pr_url=pr_url, preview=preview,
            warnings=warnings, screenshots=shots,
            summary=clean(outcome.get("summary"), 800, max_lines=5) if kind == "pr" else None,
            questions=[clean(q, 300) for q in outcome.get("questions", [])] if kind == "questions" else None,
            reason=clean(outcome.get("reason"), 600) if kind == "gave_up" else None,
        )
        now = self.clock()
        mark = marker(kind, now, self.run_id, lang)
        if not self.post_comment(content + mark, f"run={self.run_id}", f"ts={stamp(now)}"):
            return 1
        self.log(f"comment posted outcome={kind} lang={lang}")

        if kind == "questions":
            if not self.move_to_clarification():
                self.log("move to Needs clarification not confirmed; the bot stays assigned")
                return 1
        if kind == "pr":
            # Best effort: a board without the column, or a move that fails, leaves the card in In progress
            # without the bot, which the dispatcher treats the same way (finished, waiting for a person).
            moved = self.move_to_column(READY_FOR_REVIEW)
            if moved is None:
                self.log("the board has no Ready for review column; the card stays In progress")
            elif not moved:
                self.log("move to Ready for review not confirmed; the card stays In progress")
            else:
                self.log("moved to Ready for review")
        try:
            self.vk.unassign(self.card, self.me["id"])
        except Unauthorized:
            raise
        except ApiError as exc:
            self.log(f"unassign failed: {exc}")
            return 1
        self.log(f"done outcome={kind}")
        return 0

    def read_screenshot(self, name):
        """The bytes of one PNG the model saved, or None: a plain name, a regular file, PNG, within the cap."""
        if not SCREENSHOT_NAME.fullmatch(name):
            return None
        try:
            fd = os.open(self.run_dir / "screenshots" / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            return None
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= SCREENSHOT_MAX_BYTES:
                return None
            data = os.read(fd, SCREENSHOT_MAX_BYTES + 1)
        finally:
            os.close(fd)
        return data if len(data) <= SCREENSHOT_MAX_BYTES and data.startswith(PNG_MAGIC) else None

    def upload_screenshots(self, wanted):
        """Attach the model's screenshots to the card; returns [(attachment name, clean caption)] of the uploaded."""
        done = []
        stamp_ = self.clock().strftime("%Y%m%d-%H%M%S")
        for index, shot in enumerate(wanted[:SCREENSHOT_MAX_COUNT], 1):
            data = self.read_screenshot(shot["file"])
            if data is None:
                self.log(f"screenshot {index} skipped: not a readable PNG within the limits")
                continue
            name = f"vk-{self.card}-{stamp_}-{index}.png"
            try:
                self.vk.upload(self.card, name, data)
            except Unauthorized:
                raise
            except ApiError as exc:
                self.log(f"screenshot {index} upload failed: {exc}")
                continue
            done.append((name, clean(shot["caption"], 200, one_line=True)))
        if wanted:
            self.log(f"screenshots attached={len(done)} of {len(wanted)}")
        return done

    def post_comment(self, content, run_key, ts_key):
        for attempt in range(1, TRIES + 1):
            try:
                self.vk.add_comment(self.card, content)
                return True
            except Unauthorized:
                raise
            except ApiError as exc:
                self.log(f"comment attempt {attempt} failed: {exc}")
                if not exc.unclear:
                    if exc.status == 429:
                        continue
                    return False
                try:
                    for comment in self.vk.comments(self.card):
                        body = comment.get("comment") or ""
                        if (comment.get("author") or {}).get("username") == BOT_USERNAME and \
                                run_key in body and ts_key in body and "vk-agent v1" in body:
                            self.log("the comment was posted after all")
                            return True
                except ApiError as exc:
                    # Unknown whether the first POST landed; posting again could make a second comment.
                    self.log(f"cannot tell whether the comment was posted ({exc}); stopping")
                    return False
        return False

    def move_to_clarification(self):
        return self.move_to_column(NEEDS_CLARIFICATION) is True

    def move_to_column(self, title):
        """Move the card into the column of that title and read it back: True when it is there, False when the move
        failed or did not stick, None when the board has no column of that title (nothing was written)."""
        try:
            view = self.vk.kanban_view(self.project)
            try:
                bucket = self.vk.bucket_id(self.project, view, title)
            except Failed:
                return None
            self.vk.move(self.project, view, bucket, self.card)
            card = self.vk.task(self.card)
        except (ApiError, Failed) as exc:
            self.log(f"move failed: {exc}")
            return False
        return any(b.get("title") == title for b in card.get("buckets") or [])


class AnswerWatcher:
    """Reads the model's stream-json output as it grows and tells whether the final answer (the StructuredOutput
    tool call of an assistant event) has been given. Reads at most MAX_RESULT_BYTES; partial lines wait."""

    def __init__(self, path):
        self.path = path
        self.offset = 0
        self.rest = b""
        self.seen = False

    def answered(self):
        if self.seen or self.offset >= MAX_RESULT_BYTES:
            return self.seen
        try:
            with open(self.path, "rb") as handle:
                handle.seek(self.offset)
                chunk = handle.read(MAX_RESULT_BYTES - self.offset)
        except OSError:
            return False
        self.offset += len(chunk)
        lines = (self.rest + chunk).split(b"\n")
        self.rest = lines.pop()
        for line in lines:
            if b'"StructuredOutput"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            content = ((event.get("message") or {}).get("content") if isinstance(event, dict) else None) or []
            if event.get("type") == "assistant" and any(
                    isinstance(c, dict) and c.get("type") == "tool_use" and c.get("name") == "StructuredOutput"
                    for c in content):
                self.seen = True
        return self.seen


def result_of(text):
    """The result object of claude's output: the `result` event of stream-json (the last one), or a single JSON
    object (the plain json format)."""
    try:
        whole = json.loads(text)
    except ValueError:
        whole = None
    if isinstance(whole, dict):
        return whole
    for line in reversed(text.splitlines()):
        line = line.strip()
        if not line:
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("type") == "result":
            return event
    raise Failed("the model printed no JSON result")


def load_config(path):
    try:
        with open(path) as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else {}
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        print("vk-agent: ignoring an unreadable config file", file=sys.stderr)
        return {}


def main():
    settings = Settings(home=Path(os.environ.get("HOME", "/home/coder")))
    settings.config = load_config(settings.config_file)
    settings.claude = shutil.which("claude", path=SAFE_PATH) or "claude"
    return Run(dict(os.environ), sys.stdin, settings=settings).main()


if __name__ == "__main__":
    sys.exit(main())
