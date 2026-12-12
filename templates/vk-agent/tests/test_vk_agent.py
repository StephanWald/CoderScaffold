"""Tests of the vk-agent wrapper against a fake Vikunja, a fake GitHub API, a real local git origin and a fake
`claude`. Standard library only:  python3 -m unittest discover -s templates/vk-agent/tests
"""

import importlib.machinery
import importlib.util
import base64
import io
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import urllib.parse
from datetime import datetime, timedelta, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
# VK_AGENT_PATH lets the in-image integration check load the installed /usr/local/bin/vk-agent.
_path = os.environ.get("VK_AGENT_PATH", str(HERE.parent / "vk_agent.py"))
spec = importlib.util.spec_from_loader("vk_agent", importlib.machinery.SourceFileLoader("vk_agent", _path))
vk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vk)

BOT_ID = 7
CARD = 12
PROJECT = 5
REPO = "acme/shop"
GITHUB_TOKEN = "ghp_secret_github_token_value"
VIKUNJA_TOKEN = "tk_secret_vikunja_token_value"
OAUTH = "sk-ant-oat01-secret-model-token"

FAKE_CLAUDE = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
home = os.environ["HOME"]
with open(os.path.join(home, "scenario.json")) as f:
    scenario = json.load(f)
with open(os.path.join(home, "seen.json"), "w") as f:
    json.dump({"argv": sys.argv[1:], "env": sorted(os.environ), "cwd": os.getcwd(),
               "secrets_in_env": [k for k, v in os.environ.items() if "secret" in v and "oat01" not in v]}, f)
for change in scenario.get("commits", []):
    with open(change["file"], "w") as f:
        f.write(change["text"])
    subprocess.run(["git", "add", change["file"]], check=True)
    subprocess.run(["git", "commit", "-q", "-m", change["message"]], check=True)
if scenario.get("screenshots"):
    import base64, re as _re
    run_dir = _re.search(r"files are in (\S+?): read", sys.argv[2]).group(1)
    for name, spec in scenario["screenshots"].items():
        target = os.path.join(run_dir, "screenshots", name)
        if spec == "symlink":
            os.symlink("/etc/passwd", target)
        else:
            with open(target, "wb") as f:
                f.write(base64.b64decode(spec))
if scenario.get("background"):
    subprocess.Popen(["sleep", "600"], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
if scenario.get("sleep"):
    import time
    time.sleep(scenario["sleep"])
if scenario.get("switch_branch"):
    subprocess.run(["git", "checkout", "-q", "-b", "elsewhere"], check=True)
if scenario.get("stream"):
    # stream-json as the real claude writes it; with "wait_helper" it then waits for a background task, as claude
    # does for `mvn jetty:run`, and prints the result only once that task has ended.
    def event(obj):
        print(json.dumps(obj), flush=True)
    event({"type": "system", "subtype": "init"})
    event({"type": "assistant", "message": {"content": [{"type": "text", "text": scenario.get("text", "Done.")}]}})
    if not scenario.get("no_answer"):
        event({"type": "assistant", "message": {"content": [
            {"type": "tool_use", "name": "StructuredOutput", "input": scenario["result"].get("structured_output")}]}})
    if scenario.get("wait_helper"):
        helper = subprocess.Popen(["sleep", "600"])
        with open(os.path.join(home, "helper.pid"), "w") as f:
            f.write(str(helper.pid))
        helper.wait()
    event(scenario["result"])
    sys.exit(scenario.get("exit", 0))
print(json.dumps(scenario["result"]))
if scenario.get("pad"):
    print("x" * scenario["pad"])
sys.exit(scenario.get("exit", 0))
'''


def ok_result(structured):
    return {"type": "result", "subtype": "success", "is_error": False, "structured_output": structured}


class World:
    """Fake Vikunja and GitHub behind one transport function; every write is recorded in order."""

    def __init__(self):
        self.column = "In progress"
        self.assignees = [{"id": BOT_ID, "username": "bot-agent"}]
        self.comments = [
            {"id": 1, "author": {"id": 2, "username": "alice"}, "created": "2026-12-09T10:00:00Z",
             "comment": "<p>Please also check <b>mobile</b>.</p>"},
            {"id": 2, "author": {"id": BOT_ID, "username": "bot-agent"}, "created": "2026-12-09T10:05:00Z",
             "comment": "<p>An AI agent has picked this up (run prod-vk-12).</p>"
                        "<!-- vk-dispatcher v1 kind=claim ts=2026-12-09T10:05:00Z run=prod-vk-12 attempt=1 -->"},
        ]
        self.uploaded = []
        self.attachments = [{"id": 31, "file": {"name": "../secret plan.pdf", "size": 5, "mime": "application/pdf"}}]
        self.prs = []
        self.writes = []
        self.fail = {}  # (method, path regex) -> status to answer once
        self.move_sticks = True
        self.buckets = [{"id": 101, "title": "New"}, {"id": 102, "title": "Needs clarification"},
                        {"id": 103, "title": "Accepted"}, {"id": 104, "title": "In progress"},
                        {"id": 105, "title": "Done"}, {"id": 106, "title": "Declined"}]

    def task(self):
        return {"id": CARD, "title": "Change the greeting", "description": "<p>Say <i>hello</i> instead of hi.</p>"
                "<!-- hidden -->", "created_by": {"id": 2, "username": "alice"}, "assignees": list(self.assignees),
                "labels": [{"title": "Feature"}], "created": "2026-12-09T09:00:00Z", "updated": "2026-12-09T09:30:00Z",
                "buckets": [b for b in self.buckets if b["title"] == self.column], "bucket_id": 0}

    def __call__(self, method, url, headers, body):
        parts = urllib.parse.urlsplit(url)
        path = parts.path
        if body and headers.get("Content-Type", "").startswith("multipart/form-data"):
            data = body
        else:
            data = json.loads(body) if body else None
        for (m, pattern), status in list(self.fail.items()):
            if m == method and re.search(pattern, path):
                del self.fail[(m, pattern)]
                return status, {}, b"{}"
        if parts.hostname == "tickets.test":
            assert headers["Authorization"] == f"Bearer {VIKUNJA_TOKEN}"
            return self.vikunja(method, path.removeprefix("/api/v2"), data)
        if parts.hostname == "api.github.test":
            assert headers["Authorization"] == f"Bearer {GITHUB_TOKEN}"
            return self.github(method, path, urllib.parse.parse_qs(parts.query), data)
        raise AssertionError(f"unexpected host {parts.hostname}")

    @staticmethod
    def js(value, status=200):
        return status, {}, json.dumps(value).encode()

    def vikunja(self, method, path, data):
        if method == "GET" and path == "/user":
            return self.js({"id": BOT_ID, "username": "bot-agent"})
        if method == "GET" and path == f"/tasks/{CARD}":
            return self.js(self.task())
        if method == "GET" and path == f"/tasks/{CARD}/comments":
            return self.js(self.comments)
        if method == "POST" and path == f"/tasks/{CARD}/attachments":
            name = re.search(rb'filename="([^"]+)"', data).group(1).decode()
            self.writes.append(("upload", name))
            self.uploaded.append(data)
            return self.js({"success": [{"id": 77}]})
        if method == "POST" and path == f"/tasks/{CARD}/comments":
            self.writes.append(("comment", data["comment"]))
            self.comments.append({"id": 100 + len(self.comments), "author": {"id": BOT_ID, "username": "bot-agent"},
                                  "created": "2026-12-09T11:00:00Z", "comment": data["comment"]})
            return self.js({"id": 99}, 201)
        if method == "GET" and path == f"/tasks/{CARD}/attachments":
            return self.js(self.attachments)
        if method == "GET" and path == f"/tasks/{CARD}/attachments/31":
            return 200, {}, b"%PDF-"
        if method == "GET" and path == f"/projects/{PROJECT}/views":
            return self.js([{"id": 20, "view_kind": "list"}, {"id": 21, "view_kind": "kanban"}])
        if method == "GET" and path == f"/projects/{PROJECT}/views/21/buckets":
            return self.js(self.buckets)
        m = re.fullmatch(rf"/projects/{PROJECT}/views/21/buckets/(\d+)/tasks", path)
        if method == "PUT" and m:
            title = next(b["title"] for b in self.buckets if b["id"] == int(m.group(1)))
            self.writes.append(("move", title))
            if self.move_sticks:
                self.column = title
            return self.js({"task_id": CARD})
        if method == "DELETE" and path == f"/tasks/{CARD}/assignees/{BOT_ID}":
            self.writes.append(("unassign", BOT_ID))
            self.assignees = []
            return self.js({})
        raise AssertionError(f"unexpected Vikunja call {method} {path}")

    def github(self, method, path, query, data):
        if method == "GET" and path == f"/repos/{REPO}":
            return self.js({"default_branch": "main"})
        if method == "GET" and path == f"/repos/{REPO}/pulls":
            head = query["head"][0]
            return self.js([pr for pr in self.prs if f"acme:{pr['head']}" == head and pr["state"] == "open"])
        if method == "POST" and path == f"/repos/{REPO}/pulls":
            number = 3 + len(self.prs)
            pr = {"number": number, "html_url": f"https://github.com/{REPO}/pull/{number}", "state": "open", **data}
            self.prs.append(pr)
            self.writes.append(("pr_create", number))
            return self.js(pr, 201)
        m = re.fullmatch(rf"/repos/{REPO}/pulls/(\d+)", path)
        if method == "PATCH" and m:
            pr = next(p for p in self.prs if p["number"] == int(m.group(1)))
            pr["body"] = data["body"]
            self.writes.append(("pr_update", pr["number"]))
            return self.js(pr)
        raise AssertionError(f"unexpected GitHub call {method} {path}")


class TestRunner(vk.Runner):
    """No sudo, no second user: the 'model' runs as the test user."""

    def __init__(self, model_home):
        self.model_home = str(model_home)

    def as_model(self, argv, env_names):
        return ["sh", "-c", 'umask 002; exec "$@"', "sh", *argv]

    def grant_traverse(self, home):
        pass

    def give_to_model(self, path):
        pass

    def remove_model_path(self, path):
        shutil.rmtree(path, ignore_errors=True)

    def reset_model_config(self):
        pass

    def signal_model(self, signame):
        pass

    def kill_model_processes(self, attempts=10):
        return True

    def stop_model_helpers(self):
        """Kill the fake's background task, the way the real one ends everything of vk-model but claude."""
        self.helper_stops = getattr(self, "helper_stops", 0) + 1
        pid_file = os.path.join(self.model_home, "helper.pid")
        try:
            with open(pid_file) as f:
                os.kill(int(f.read()), signal.SIGKILL)
        except (OSError, ValueError):
            return 0
        os.unlink(pid_file)
        return 1

    def group_id(self):
        return -1


def git(*args, cwd=None):
    env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


class WrapperTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vk-agent-test-"))
        self.home = self.tmp / "home"
        self.model_home = self.tmp / "model"
        self.home.mkdir()
        self.model_home.mkdir()
        (self.model_home / ".gitconfig").write_text("[user]\n\tname = vk-agent\n\temail = vk-agent@localhost\n")
        origin = self.tmp / "remotes" / "acme" / "shop.git"
        origin.parent.mkdir(parents=True)
        git("init", "--bare", "-q", "-b", "main", str(origin))
        work = self.tmp / "seed"
        git("clone", "-q", str(origin), str(work))
        (work / "README.md").write_text("hi\n")
        git("add", "README.md", cwd=work)
        git("commit", "-q", "-m", "seed", cwd=work)
        git("push", "-q", "origin", "HEAD:main", cwd=work)
        self.origin = origin
        claude = self.tmp / "fake-claude"
        claude.write_text(FAKE_CLAUDE)
        claude.chmod(0o755)
        instructions = self.tmp / "instructions.md"
        instructions.write_text("rules\n")
        self.settings = vk.Settings(home=self.home, claude=str(claude), instructions=str(instructions),
                                    git_base=f"file://{self.tmp}/remotes/", github_api="https://api.github.test")
        self.world = World()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def scenario(self, result, commits=(), **extra):
        (self.model_home / "scenario.json").write_text(json.dumps({"result": result, "commits": list(commits), **extra}))

    def environ(self, **changes):
        deadline = (datetime.now(timezone.utc) + timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ")
        env = {"VK_CARD": str(CARD), "VK_PROJECT": str(PROJECT), "VK_PROJECT_TITLE": "Shop", "VK_REPO": REPO,
               "VK_REPOS": REPO, "VK_URL": "https://tickets.test/", "VK_RUN": f"prod-vk-{CARD}",
               "VK_PREVIEW_URL": "https://pr-{pr}.preview.test/", "VK_PR_DRAFT": "true", "VK_DEADLINE": deadline,
               "VK_CLAUDE_CODE_OAUTH_TOKEN": OAUTH, "HOME": str(self.home)}
        env.update(changes)
        return env

    def run_wrapper(self, stdin=None, **env_changes):
        line = stdin if stdin is not None else json.dumps(
            {"v": 1, "vikunja_token": VIKUNJA_TOKEN, "github_token": GITHUB_TOKEN}) + "\n"
        self.log = io.StringIO()
        self.runner = TestRunner(self.model_home)
        run = vk.Run(self.environ(**env_changes), io.StringIO(line), settings=self.settings,
                     runner=self.runner, transport=self.world, sleep=lambda s: None, out=self.log)
        return run.main()

    def log_text(self):
        return self.log.getvalue()

    def seen(self):
        return json.loads((self.model_home / "seen.json").read_text())

    def kinds(self):
        return [w[0] for w in self.world.writes]

    def comment(self):
        found = [w[1] for w in self.world.writes if w[0] == "comment"]
        self.assertEqual(len(found), 1, "exactly one wrapper comment")
        return found[0]

    def remote_branch(self):
        out = subprocess.run(["git", "-C", str(self.origin), "rev-parse", "--verify", "-q", f"refs/heads/vk/{CARD}"],
                             capture_output=True, text=True)
        return out.stdout.strip() or None

    def assert_no_secret_leaks(self):
        text = self.log.getvalue() + json.dumps(self.world.writes) + json.dumps(self.world.prs)
        for secret in (GITHUB_TOKEN, VIKUNJA_TOKEN, OAUTH):
            self.assertNotIn(secret, text)

    # --- outcomes ------------------------------------------------------------------------------------
    # --- the model's live output and its leftover background tasks ---------------------------------------
    def test_a_background_task_after_the_final_answer_is_ended_and_the_run_finishes(self):
        result = ok_result({"outcome": "pr", "language": "en", "pr_title": "Say hello", "summary": "Hello.",
                            "pr_body": "Changed README."})
        self.scenario(result, commits=[{"file": "README.md", "text": "hello\n", "message": "Say hello"}],
                      stream=True, wait_helper=True)
        with mock.patch.object(vk, "ANSWER_GRACE_SECONDS", 0.3), mock.patch.object(vk, "WATCH_SECONDS", 0.1):
            started = time.monotonic()
            self.assertEqual(self.run_wrapper(), 0)
        self.assertLess(time.monotonic() - started, 30)
        self.assertGreaterEqual(self.runner.helper_stops, 1)
        self.assertEqual(self.kinds(), ["pr_create", "comment", "unassign"])
        self.assertIn("stopped 1 leftover model processes", self.log_text())

    def test_stream_output_without_leftovers_is_read_from_the_result_event(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "No."}), stream=True)
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["comment", "unassign"])
        self.assertEqual(getattr(self.runner, "helper_stops", 0), 0)

    def test_without_a_final_answer_nothing_is_ended_early(self):
        # the model only mentions the tool in text and never calls it: the wrapper waits (here until the time limit)
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "No."}), stream=True,
                      no_answer=True, wait_helper=True, text='I will call "StructuredOutput" later.')
        with mock.patch.object(vk, "ANSWER_GRACE_SECONDS", 0.2), mock.patch.object(vk, "WATCH_SECONDS", 0.1), \
                mock.patch.object(vk, "MAX_MODEL_SECONDS", 2):
            self.run_wrapper()
        self.assertEqual(getattr(self.runner, "helper_stops", 0), 0)
        self.assertIn("model time limit reached", self.log_text())
        self.runner.stop_model_helpers()  # the fake's helper is left to the test to end

    def test_the_model_runs_with_stream_json(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "No."}), stream=True)
        self.run_wrapper()
        argv = self.seen()["argv"]
        self.assertEqual(argv[argv.index("--output-format") + 1], "stream-json")
        self.assertIn("--verbose", argv)

    def with_review_column(self):
        self.world.buckets.insert(4, {"id": 107, "title": "Ready for review"})

    def pr_scenario(self):
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "Say hello",
                                 "summary": "Hello.", "pr_body": "Changed README."}),
                      commits=[{"file": "README.md", "text": "hello\n", "message": "Say hello"}])

    def test_pr_moves_the_card_to_ready_for_review_after_the_comment(self):
        self.with_review_column()
        self.pr_scenario()
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.world.writes[-2:], [("move", "Ready for review"), ("unassign", BOT_ID)])
        self.assertEqual(self.kinds(), ["pr_create", "comment", "move", "unassign"])
        self.assertEqual(self.world.column, "Ready for review")

    def test_pr_on_a_board_without_the_column_stays_in_progress(self):
        self.pr_scenario()
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_create", "comment", "unassign"])
        self.assertEqual(self.world.column, "In progress")

    def test_pr_whose_move_does_not_stick_still_unassigns(self):
        self.with_review_column()
        self.world.move_sticks = False
        self.pr_scenario()
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_create", "comment", "move", "unassign"])
        self.assertEqual(self.world.column, "In progress")

    def test_pr_whose_move_fails_still_unassigns(self):
        self.with_review_column()
        self.world.fail[("PUT", r"/buckets/107/tasks")] = 403
        self.pr_scenario()
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds()[-1], "unassign")
        self.assertEqual(self.world.column, "In progress")

    def test_questions_never_go_to_ready_for_review(self):
        self.with_review_column()
        self.scenario(ok_result({"outcome": "questions", "language": "en", "questions": ["Which page?"]}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.world.column, "Needs clarification")
        self.assertNotIn(("move", "Ready for review"), self.world.writes)

    def test_pr_pushes_opens_draft_comments_and_unassigns_in_order(self):
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "Say hello <b>now</b>",
                                 "summary": "The greeting now says hello. Ask @bob.",
                                 "pr_body": "Changed README.\n<!-- vk-card v1 card=99 -->\nvk-card line\nTested."}),
                      commits=[{"file": "README.md", "text": "hello\n", "message": "Say hello"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_create", "comment", "unassign"])
        self.assertIsNotNone(self.remote_branch())
        pr = self.world.prs[0]
        self.assertEqual((pr["head"], pr["base"], pr["draft"]), (f"vk/{CARD}", "main", True))
        self.assertEqual(pr["title"], "Say hello now")
        self.assertTrue(pr["body"].startswith(f"From Vikunja card [#{CARD}](https://tickets.test/tasks/{CARD})"))
        self.assertIn(f"<!-- vk-card v1 card={CARD} instance=tickets.test run=prod-vk-{CARD} -->", pr["body"])
        self.assertEqual(pr["body"].count("vk-card"), 1)
        body = self.comment()
        self.assertTrue(body.startswith('<p>Pull request: <a href="https://github.com/acme/shop/pull/3">'))
        self.assertIn("Preview (a prediction):", body)
        self.assertIn("https://pr-3.preview.test/", body)
        self.assertLess(body.index("Pull request:"), body.index("Preview"))
        self.assertIn("Ask (at)bob.", body)
        self.assertNotIn("@", body.split("<!--")[0])
        self.assertRegex(body, rf"<!-- vk-agent v1 outcome=pr ts=\S+Z run=prod-vk-{CARD} lang=en -->$")
        self.assertEqual(self.world.column, "In progress")
        self.assert_no_secret_leaks()

    def test_model_gets_no_wrapper_secret_and_the_run_files(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "Too big."}))
        self.run_wrapper()
        seen = json.loads((self.model_home / "seen.json").read_text())
        self.assertEqual(seen["secrets_in_env"], [])
        self.assertIn("CLAUDE_CODE_OAUTH_TOKEN", seen["env"])
        self.assertNotIn("VK_CLAUDE_CODE_OAUTH_TOKEN", seen["env"])
        self.assertEqual(seen["cwd"], str(self.home / f"vk-repo-{CARD}"))
        for flag in ("--json-schema", "--append-system-prompt-file", "--strict-mcp-config", "--permission-mode"):
            self.assertIn(flag, seen["argv"])
        allowed = seen["argv"][seen["argv"].index("--allowedTools") + 1:]
        for tool in ("Read", "Edit", "Write", "Glob", "Grep", "Bash(git commit:*)", "Bash(mvn:*)"):
            self.assertIn(tool, allowed)  # dontAsk refuses every tool that is not listed here
        self.assertNotIn("--dangerously-skip-permissions", seen["argv"])
        self.assertNotIn("bypassPermissions", seen["argv"])
        run_dir = self.home / f"vk-run-{CARD}"
        card_md = (run_dir / "card.md").read_text()
        self.assertIn("Say hello instead of hi.", card_md)
        self.assertNotIn("hidden", card_md)
        comments_md = (run_dir / "comments.md").read_text()
        self.assertIn("alice (reporter)", comments_md)
        self.assertIn("bot-agent (agent)", comments_md)
        self.assertNotIn("vk-dispatcher", comments_md)
        self.assertEqual((run_dir / "attachments" / "01-_secret_plan.pdf").read_bytes(), b"%PDF-")
        self.assertIn("01-_secret_plan.pdf", (run_dir / "attachments.md").read_text())
        names = [p.name for p in (run_dir / "attachments").iterdir()]
        self.assertTrue(all(re.fullmatch(r"[A-Za-z0-9._-]+", n) and not n.startswith(".") for n in names))

    def test_questions_push_then_comment_then_move_then_unassign(self):
        self.scenario(ok_result({"outcome": "questions", "language": "de",
                                 "questions": ["Welche Seite?", "Welche Farbe?"]}),
                      commits=[{"file": "notes.txt", "text": "wip\n", "message": "WIP"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["comment", "move", "unassign"])
        self.assertIsNotNone(self.remote_branch())
        body = self.comment()
        self.assertIn("Der KI-Agent braucht weitere Angaben", body)
        self.assertIn("<ol><li>Welche Seite?</li><li>Welche Farbe?</li></ol>", body)
        self.assertIn("lang=de", body)
        self.assertEqual(self.world.column, "Needs clarification")

    def test_questions_move_not_confirmed_keeps_bot_assigned(self):
        self.world.move_sticks = False
        self.scenario(ok_result({"outcome": "questions", "language": "en", "questions": ["Which page?"]}))
        self.assertEqual(self.run_wrapper(), 1)
        self.assertEqual(self.kinds(), ["comment", "move"])
        self.assertEqual(self.world.assignees[0]["id"], BOT_ID)

    def test_gave_up_without_commits_has_no_branch_sentence(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "Out of scope."}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["comment", "unassign"])
        body = self.comment()
        self.assertIn("The AI agent could not complete this card. Reason: Out of scope.", body)
        self.assertNotIn("branch", body)
        self.assertIn("A person will look at this.", body)
        self.assertIsNone(self.remote_branch())
        self.assertEqual(self.world.prs, [])

    def test_gave_up_with_commits_pushes_and_mentions_branch_but_opens_no_pr(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "Half done."}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "part"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertIn(f"The work so far is on the branch vk/{CARD}.", self.comment())
        self.assertIsNotNone(self.remote_branch())
        self.assertEqual(self.world.prs, [])

    # --- failed ---------------------------------------------------------------------------------------
    def test_missing_structured_output_is_failed_in_both_languages(self):
        self.scenario({"type": "result", "subtype": "error_max_turns", "is_error": True})
        self.assertEqual(self.run_wrapper(), 0)
        body = self.comment()
        self.assertIn(f"The AI agent run ended without a result (run prod-vk-{CARD}).", body)
        self.assertIn(f"Der Lauf des KI-Agenten endete ohne Ergebnis (Lauf prod-vk-{CARD}).", body)
        self.assertLess(body.index("The AI agent"), body.index("Der Lauf"))
        self.assertIn("outcome=failed", body)
        self.assertIn("lang=both", body)
        self.assertEqual(self.kinds(), ["comment", "unassign"])

    def test_failed_uses_language_of_last_wrapper_marker(self):
        self.world.comments.append({"id": 3, "author": {"id": BOT_ID, "username": "bot-agent"},
                                    "created": "2026-12-09T10:30:00Z",
                                    "comment": "<p>x</p><!-- vk-agent v1 outcome=questions ts=2026-12-09T10:30:00Z "
                                               "run=prod-vk-12 lang=de -->"})
        self.scenario({"type": "result", "subtype": "success", "is_error": False, "structured_output": "nope"})
        self.run_wrapper()
        body = self.comment()
        self.assertIn("Der Lauf des KI-Agenten", body)
        self.assertNotIn("The AI agent", body)
        self.assertIn("lang=de", body)

    def test_pr_without_commits_is_failed(self):
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}))
        self.run_wrapper()
        self.assertIn("outcome=failed", self.comment())
        self.assertEqual(self.world.prs, [])

    def test_model_switching_branch_is_failed(self):
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}], switch_branch=True)
        self.run_wrapper()
        self.assertIn("outcome=failed", self.comment())
        self.assertIsNone(self.remote_branch())

    def test_foreign_open_pr_means_failed_and_nothing_pushed(self):
        self.world.prs.append({"number": 9, "head": f"vk/{CARD}", "state": "open", "html_url": "https://github.com/x",
                               "body": "<!-- vk-card v1 card=12 instance=qa.tickets.test run=qa-vk-12 -->"})
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.run_wrapper()
        self.assertIn("outcome=failed", self.comment())
        self.assertIsNone(self.remote_branch())
        self.assertNotIn("pr_update", self.kinds())

    def test_existing_own_pr_body_is_updated_not_duplicated(self):
        self.world.prs.append({"number": 9, "head": f"vk/{CARD}", "state": "open",
                               "html_url": f"https://github.com/{REPO}/pull/9",
                               "body": "<!-- vk-card v1 card=12 instance=tickets.test run=prod-vk-12 -->"})
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y", "pr_body": "v2"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_update", "comment", "unassign"])
        self.assertEqual(len(self.world.prs), 1)
        self.assertIn("https://github.com/acme/shop/pull/9", self.comment())

    def test_second_round_continues_the_remote_branch(self):
        self.scenario(ok_result({"outcome": "questions", "language": "en", "questions": ["Which?"]}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "first"}])
        self.run_wrapper()
        first = self.remote_branch()
        # a person moves the card back; the dispatcher claims it again
        self.world.column, self.world.assignees, self.world.writes = "In progress", [{"id": BOT_ID}], []
        shutil.rmtree(self.home / f"vk-repo-{CARD}")
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "done"}),
                      commits=[{"file": "b.txt", "text": "b\n", "message": "second"}])
        self.assertEqual(self.run_wrapper(), 0)
        log = git("-C", str(self.origin), "log", "--format=%s", f"refs/heads/vk/{CARD}")
        self.assertEqual(log.splitlines()[:2], ["second", "first"])
        self.assertNotEqual(first, self.remote_branch())

    def test_surviving_model_processes_mean_failed_and_no_push(self):
        class Stubborn(TestRunner):
            def kill_model_processes(self, attempts=10):
                return False

        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.log = io.StringIO()
        line = json.dumps({"v": 1, "vikunja_token": VIKUNJA_TOKEN, "github_token": GITHUB_TOKEN}) + "\n"
        code = vk.Run(self.environ(), io.StringIO(line), settings=self.settings, runner=Stubborn(self.model_home),
                      transport=self.world, sleep=lambda s: None, out=self.log).main()
        self.assertEqual(code, 0)
        self.assertIn("outcome=failed", self.comment())
        self.assertIsNone(self.remote_branch())
        self.assertIn("survived SIGKILL", self.log.getvalue())

    # --- review fixes 5-11 -----------------------------------------------------------------------------
    def test_nonzero_claude_exit_is_failed_even_with_valid_json(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}), exit=1)
        self.assertEqual(self.run_wrapper(), 0)
        self.assertIn("outcome=failed", self.comment())
        self.assertIn("claude exited with 1", self.log.getvalue())

    def test_oversized_model_output_is_failed(self):
        old = vk.MAX_RESULT_BYTES
        vk.MAX_RESULT_BYTES = 1000
        try:
            self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}), pad=5000)
            self.run_wrapper()
        finally:
            vk.MAX_RESULT_BYTES = old
        self.assertIn("outcome=failed", self.comment())

    def test_lookalike_remote_branch_is_not_the_cards_branch(self):
        work = self.tmp / "seed"
        git("push", "-q", "origin", "HEAD:refs/heads/x/vk/12", cwd=work)
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertIn("outcome=pr", self.comment())
        self.assertIn("remote_branch=no", self.log.getvalue())

    def test_half_created_private_repo_is_repaired(self):
        (self.home / f"vk-git-{CARD}.git").mkdir()
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertIn("outcome=pr", self.comment())

    def test_unclear_post_and_failed_reread_posts_only_once(self):
        class Blind(World):
            def vikunja(self, method, path, data):
                if method == "POST" and path.endswith("/comments"):
                    super().vikunja(method, path, data)
                    return 502, {}, b""
                if method == "GET" and path.endswith("/comments") and self.writes:
                    return 500, {}, b""
                return super().vikunja(method, path, data)

        self.world = Blind()
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.assertEqual(self.run_wrapper(), 1)
        self.assertEqual(self.kinds(), ["comment"])  # one POST, no second comment, bot stays assigned
        self.assertEqual(self.world.assignees[0]["id"], BOT_ID)

    def test_github_401_still_posts_failed(self):
        self.world.fail[("GET", rf"^/repos/{REPO}$")] = 401
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertIn("outcome=failed", self.comment())
        self.assertEqual(self.kinds(), ["comment", "unassign"])

    def test_signal_is_raised_only_before_and_during_the_model(self):
        run = vk.Run({}, io.StringIO(""), settings=self.settings, runner=TestRunner(self.model_home))
        import signal
        for phase in ("start", "prefetch", "clone", "model"):
            run.phase = phase
            with self.assertRaises(vk.Stopped):
                run._on_signal(signal.SIGTERM, None)
        for phase in ("collect", "stopping", "collect-late", "writeback"):
            run.phase = phase
            run._on_signal(signal.SIGTERM, None)  # recorded, not raised
        self.assertEqual(run.signalled, "SIGTERM")

    # --- warnings and screenshots -----------------------------------------------------------------------
    PNG = base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"x" * 20).decode()

    def pr_result(self, **extra):
        return ok_result({"outcome": "pr", "language": "de", "pr_title": "x", "summary": "y", **extra})

    def test_warnings_are_prominent_in_comment_and_pr(self):
        self.scenario(self.pr_result(warnings=["Gleichzeitiges Speichern kann Daten @bob <b>überschreiben</b>"]),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.assertEqual(self.run_wrapper(), 0)
        comment = self.comment()
        self.assertIn("<blockquote><p><strong>\u26a0\ufe0f Achtung: Gleichzeitiges Speichern kann Daten (at)bob "
                      "überschreiben</strong></p></blockquote>", comment)
        self.assertLess(comment.index("Pull Request:"), comment.index("Achtung"))
        body = self.world.prs[0]["body"]
        self.assertIn("> [!CAUTION]\n> - Gleichzeitiges Speichern kann Daten (at)bob überschreiben", body)

    def test_screenshots_are_attached_before_the_comment(self):
        self.scenario(self.pr_result(screenshots=[{"file": "after.png", "caption": "Neue Felder"}]),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}], screenshots={"after.png": self.PNG})
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_create", "upload", "comment", "unassign"])
        name = [w[1] for w in self.world.writes if w[0] == "upload"][0]
        self.assertRegex(name, rf"^vk-{CARD}-\d{{8}}-\d{{6}}-1\.png$")
        self.assertIn(b"\x89PNG", self.world.uploaded[0])
        self.assertIn(f"<li>Neue Felder ({name})</li>", self.comment())

    def test_bad_screenshots_are_skipped(self):
        shots = [{"file": "link.png", "caption": "a"}, {"file": "../x.png", "caption": "b"},
                 {"file": "text.png", "caption": "c"}, {"file": "missing.png", "caption": "d"}]
        self.scenario(self.pr_result(screenshots=shots), commits=[{"file": "a.txt", "text": "a\n", "message": "a"}],
                      screenshots={"link.png": "symlink", "text.png": base64.b64encode(b"not a png").decode()})
        self.assertEqual(self.run_wrapper(), 0)
        self.assertNotIn("upload", self.kinds())
        self.assertNotIn("Screenshots", self.comment())

    def test_failed_upload_is_not_retried_and_the_run_continues(self):
        self.world.fail[("POST", rf"^/api/v2/tasks/{CARD}/attachments$")] = 502
        self.scenario(self.pr_result(screenshots=[{"file": "a.png", "caption": "x"}]),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}], screenshots={"a.png": self.PNG})
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["pr_create", "comment", "unassign"])
        self.assertIn("outcome=pr", self.comment())

    def test_gave_up_shows_warnings_but_takes_no_screenshots(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "too big", "warnings": ["w1"],
                                 "screenshots": [{"file": "a.png", "caption": "x"}]}), screenshots={"a.png": self.PNG})
        self.assertEqual(self.run_wrapper(), 0)
        self.assertNotIn("upload", self.kinds())
        self.assertIn("Warning: w1", self.comment())

    def test_model_gets_playwright_paths_and_writable_folders(self):
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.run_wrapper()
        seen = json.loads((self.model_home / "seen.json").read_text())
        self.assertIn("PLAYWRIGHT_BROWSERS_PATH", seen["env"])
        self.assertIn("NODE_PATH", seen["env"])
        run_dir = self.home / f"vk-run-{CARD}"
        for name in ("work", "screenshots"):
            self.assertEqual(oct((run_dir / name).stat().st_mode & 0o7777), "0o2770")

    # --- start and input ------------------------------------------------------------------------------
    def test_card_not_in_progress_means_no_write(self):
        self.world.column = "Accepted"
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.world.writes, [])
        self.assertFalse((self.model_home / "seen.json").exists())

    def test_card_released_means_no_write(self):
        self.world.assignees = []
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.world.writes, [])

    def test_bad_stdin_exits_2_without_write(self):
        for line in ("not json\n", json.dumps({"v": 2, "vikunja_token": "a", "github_token": "b"}) + "\n",
                     json.dumps({"v": 1, "vikunja_token": "", "github_token": "b"}) + "\n"):
            self.assertEqual(self.run_wrapper(stdin=line), 2)
        self.assertEqual(self.world.writes, [])

    def test_bad_run_id_exits_2(self):
        self.assertEqual(self.run_wrapper(VK_RUN="vk-13"), 2)

    def test_plain_http_vikunja_url_exits_2(self):
        self.assertEqual(self.run_wrapper(VK_URL="http://tickets.test/"), 2)
        self.assertEqual(self.world.writes, [])

    def test_second_wrapper_for_the_same_card_exits_0(self):
        import fcntl
        fd = os.open(self.home / f"vk-agent-{CARD}.lock", os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
            self.assertEqual(self.run_wrapper(), 0)
            self.assertEqual(self.world.writes, [])
        finally:
            os.close(fd)

    # --- write-back details ---------------------------------------------------------------------------
    def test_comment_post_with_unclear_answer_is_found_and_not_repeated(self):
        class Flaky(World):
            def __init__(self):
                super().__init__()
                self.first = True

            def vikunja(self, method, path, data):
                answer = super().vikunja(method, path, data)
                if method == "POST" and path.endswith("/comments") and self.first:
                    self.first = False
                    return 502, {}, b""
                return answer

        self.world = Flaky()
        self.scenario(ok_result({"outcome": "gave_up", "language": "en", "reason": "x"}))
        self.assertEqual(self.run_wrapper(), 0)
        self.assertEqual(self.kinds(), ["comment", "unassign"])

    def test_draft_refused_retries_as_ready_pr(self):
        class NoDraft(World):
            def github(self, method, path, query, data):
                if method == "POST" and path.endswith("/pulls") and data.get("draft"):
                    return 422, {}, b'{"message":"Draft pull requests are not supported"}'
                return super().github(method, path, query, data)

        self.world = NoDraft()
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.assertEqual(self.run_wrapper(), 0)
        self.assertFalse(self.world.prs[0]["draft"])

    def test_push_failure_turns_pr_into_failed(self):
        self.origin.joinpath("hooks").mkdir(exist_ok=True)
        hook = self.origin / "hooks" / "pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "a"}])
        self.run_wrapper()
        body = self.comment()
        self.assertIn("outcome=failed", body)
        self.assertNotIn("branch vk/", body)
        self.assertEqual(self.world.prs, [])

    def test_term_during_model_stops_it_pushes_and_posts_failed(self):
        import signal
        import threading
        vk.MODEL_GRACE_SECONDS = 1
        self.scenario(ok_result({"outcome": "pr", "language": "en", "pr_title": "x", "summary": "y"}),
                      commits=[{"file": "a.txt", "text": "a\n", "message": "partial"}], sleep=30)
        timer = threading.Timer(1.5, os.kill, (os.getpid(), signal.SIGTERM))
        timer.start()
        try:
            self.assertEqual(self.run_wrapper(), 0)
        finally:
            timer.cancel()
        body = self.comment()
        self.assertIn("outcome=failed", body)
        self.assertIn(f"The work so far is on the branch vk/{CARD}.", body)
        self.assertIsNotNone(self.remote_branch())
        self.assertEqual(self.kinds(), ["comment", "unassign"])
        self.assertIn("signal SIGTERM during model", self.log.getvalue())

    def test_vikunja_401_at_start_exits_3(self):
        self.world.fail[("GET", r"^/api/v2/user$")] = 401
        self.assertEqual(self.run_wrapper(), 3)
        self.assertEqual(self.world.writes, [])


class BundleSafetyTest(unittest.TestCase):
    """Review finding 1: the wrapper reads the model's bundle only as a regular file and only via a private copy."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vk-bundle-test-"))
        self.run = vk.Run({}, io.StringIO(""), settings=vk.Settings(home=self.tmp), runner=TestRunner(self.tmp))
        self.run.private = self.tmp / "private.git"
        self.run.private.mkdir()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_regular_file_is_copied_privately(self):
        source = self.tmp / "vk.bundle"
        source.write_bytes(b"# v2 git bundle\n")
        copy = self.run.copy_bundle(source)
        self.assertEqual(copy.read_bytes(), b"# v2 git bundle\n")
        self.assertEqual(copy.parent, self.run.private)
        self.assertEqual(oct(copy.stat().st_mode & 0o777), "0o600")

    def test_symlink_is_refused(self):
        target = self.tmp / "elsewhere"
        target.mkdir()
        (self.tmp / "vk.bundle").symlink_to(target)
        with self.assertRaises(vk.Failed):
            self.run.copy_bundle(self.tmp / "vk.bundle")

    def test_fifo_is_refused_without_blocking(self):
        os.mkfifo(self.tmp / "vk.bundle")
        with self.assertRaises(vk.Failed):
            self.run.copy_bundle(self.tmp / "vk.bundle")

    def test_oversized_bundle_is_refused(self):
        source = self.tmp / "vk.bundle"
        source.write_bytes(b"x" * 10)
        old = vk.MAX_BUNDLE_BYTES
        vk.MAX_BUNDLE_BYTES = 5
        try:
            with self.assertRaises(vk.Failed):
                self.run.copy_bundle(source)
        finally:
            vk.MAX_BUNDLE_BYTES = old


class TextTest(unittest.TestCase):
    def test_clean(self):
        self.assertEqual(vk.clean("a <b>b</b> <!-- x --> @c", 100), "a b  (at)c")
        self.assertEqual(vk.clean("x" * 10, 5), "xxxx…")
        self.assertEqual(vk.clean("1\n2\n3\n4\n5\n6", 800, max_lines=5), "1\n2\n3\n4\n5…")
        self.assertEqual(vk.clean("a\nb", 120, one_line=True), "a b")
        self.assertNotIn("-->", vk.clean("<!- -->-->", 100))

    def test_markup_tricks_from_the_review(self):
        body = vk.pr_body("hi\n<!<!----\nhidden &#64;someone &amp;#64;team &lt;!-- x", card=12,
                          card_url="https://t/tasks/12", instance="t", run="vk-12")
        head, _, tail = body.rpartition("<!-- vk-card v1")
        self.assertNotIn("<!--", head)
        self.assertNotIn("@", head)
        self.assertIn("hidden (at)someone (at)team", head)
        self.assertTrue(tail.startswith(" card=12 instance=t run=vk-12 -->"))
        self.assertEqual(vk.clean("&#64;bob ＠amy <<b>!--x", 100), "(at)bob (at)amy !--x")

    def test_transport_refuses_redirects_and_plain_http(self):
        import http.server
        import threading

        class Redirect(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", "http://evil.test/steal")
                self.end_headers()

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Redirect)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with self.assertRaises(Exception):
                vk.urllib_transport("GET", f"http://127.0.0.1:{server.server_port}/", {}, None)
            # the redirect handler itself: a 302 is returned as the status, never followed
            request = vk.urllib.request.Request(f"http://127.0.0.1:{server.server_port}/", headers={"Authorization": "x"})
            with self.assertRaises(vk.urllib.error.HTTPError) as caught:
                vk._OPENER.open(request, timeout=5)
            self.assertEqual(caught.exception.code, 302)
        finally:
            server.shutdown()
            server.server_close()

    def test_safe_name(self):
        self.assertEqual(vk.safe_name(1, "../a b.pdf"), "01-_a_b.pdf")
        self.assertEqual(vk.safe_name(2, ".env"), "02-env")
        self.assertEqual(len(vk.safe_name(3, "x" * 200)), 80)

    def test_marker_rejects_unsafe_values(self):
        with self.assertRaises(ValueError):
            vk.marker("pr", datetime.now(timezone.utc), "vk-1 -->", "en")

    def test_text_of_drops_comments(self):
        self.assertEqual(vk.text_of("<p>a</p><!-- m --><ul><li>b</li></ul>"), "a\n\n- b")


if __name__ == "__main__":
    unittest.main()
