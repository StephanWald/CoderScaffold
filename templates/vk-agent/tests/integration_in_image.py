"""Integration check inside the vk-agent image: the real Runner (sudo to vk-model, the vkwork group, the ACL on
the home directory, chown of the checkout) with a fake Vikunja/GitHub, a local git origin and a fake claude.

Run on the Coder host (no Coder, no network writes):
  docker run --rm -v "$PWD/templates/vk-agent/tests:/t:ro" --entrypoint python3 vk-agent-workspace:current \
      /t/integration_in_image.py
Exit 0 means every check passed.
"""

import io
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, "/t")
import test_vk_agent as t  # noqa: E402  (World, FAKE_CLAUDE, ok_result, tokens)

vk = t.vk
failures = []


def check(name, condition):
    print(("PASS " if condition else "FAIL ") + name)
    if not condition:
        failures.append(name)


def sh(*argv, **kw):
    return subprocess.run(argv, capture_output=True, text=True, **kw)


def as_model_shell(command):
    return sh("sudo", "-n", "-u", "vk-model", "sh", "-c", command)


home = Path("/home/coder")
tmp = Path(tempfile.mkdtemp(prefix="vk-int-", dir="/tmp"))
os.chmod(tmp, 0o755)
origin = tmp / "remotes" / "acme" / "shop.git"
origin.parent.mkdir(parents=True)
t.git("init", "--bare", "-q", "-b", "main", str(origin))
seed = tmp / "seed"
t.git("clone", "-q", str(origin), str(seed))
(seed / "README.md").write_text("hi\n")
t.git("add", "README.md", cwd=seed)
t.git("commit", "-q", "-m", "seed", cwd=seed)
t.git("push", "-q", "origin", "HEAD:main", cwd=seed)

claude = tmp / "fake-claude"
claude.write_text(t.FAKE_CLAUDE)
claude.chmod(0o755)
instructions = tmp / "instructions.md"
instructions.write_text("rules\n")
instructions.chmod(0o644)

scenario = {"result": t.ok_result({"outcome": "pr", "language": "en", "pr_title": "Say hello", "summary": "Done."}),
            "commits": [{"file": "README.md", "text": "hello\n", "message": "Say hello"}],
            "background": True}  # a detached leftover the wrapper must kill before it reads the bundle
as_model_shell(f"cat > /home/vk-model/scenario.json <<'EOF'\n{json.dumps(scenario)}\nEOF")

settings = vk.Settings(home=home, claude=str(claude), instructions=str(instructions),
                       git_base=f"file://{tmp}/remotes/", github_api="https://api.github.test")
world = t.World()
environ = {"VK_CARD": "12", "VK_PROJECT": "5", "VK_PROJECT_TITLE": "Shop", "VK_REPO": "acme/shop", "VK_REPOS": "acme/shop",
           "VK_URL": "https://tickets.test/", "VK_RUN": "prod-vk-12", "VK_PREVIEW_URL": "", "VK_PR_DRAFT": "true",
           "VK_DEADLINE": (t.datetime.now(t.timezone.utc) + t.timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ"), "VK_CLAUDE_CODE_OAUTH_TOKEN": t.OAUTH, "HOME": str(home),
           "LANG": "C.UTF-8"}
line = json.dumps({"v": 1, "vikunja_token": t.VIKUNJA_TOKEN, "github_token": t.GITHUB_TOKEN}) + "\n"
log = io.StringIO()
code = vk.Run(environ, io.StringIO(line), settings=settings, transport=world, sleep=lambda s: None, out=log).main()
print(log.getvalue())

check("wrapper exit 0", code == 0)
check("write order pr_create, comment, unassign", [w[0] for w in world.writes] == ["pr_create", "comment", "unassign"])
remote = sh("git", "-C", str(origin), "log", "--format=%s|%an|%ae", "refs/heads/vk/12").stdout.split("\n")[0]
author = as_model_shell("git config --global user.name; git config --global user.email").stdout.split()
check("commit pushed, authored by the configured bot", author and remote == f"Say hello|{author[0]}|{author[1]}")

seen = json.loads(as_model_shell("cat /home/vk-model/seen.json").stdout or "{}")
check("model ran as vk-model in the checkout", seen.get("cwd") == "/home/coder/vk-repo-12")
check("model env holds no wrapper secret", seen.get("secrets_in_env") == [])
check("model env is the allow-list", set(seen.get("env", [])) <= {
    "PATH", "HOME", "LANG", "VK_CARD", "VK_RUN", "DISABLE_AUTOUPDATER", "CLAUDE_CODE_OAUTH_TOKEN", "NODE_PATH", "PLAYWRIGHT_BROWSERS_PATH",
    "PWD", "SHLVL", "_", "SUDO_COMMAND", "SUDO_USER", "SUDO_UID", "SUDO_GID", "SUDO_HOME", "LOGNAME", "USER",
    "SHELL", "MAIL", "TERM", "COLUMNS", "LINES"})
check("checkout owned by vk-model", sh("stat", "-c", "%U", "/home/coder/vk-repo-12").stdout.strip() == "vk-model")
check("private repo is 0700 coder", sh("stat", "-c", "%a %U", "/home/coder/vk-git-12.git").stdout.strip() == "700 coder")
check("vk-model cannot read the private repo", as_model_shell("ls /home/coder/vk-git-12.git").returncode != 0)
check("vk-model cannot list /home/coder", as_model_shell("ls /home/coder").returncode != 0)
check("vk-model can read the run files", as_model_shell("cat /home/coder/vk-run-12/card.md").returncode == 0)
check("vk-model cannot write the run files", as_model_shell("touch /home/coder/vk-run-12/x").returncode != 0)
check("vk-model cannot sudo", as_model_shell("sudo -n true").returncode != 0)
check("no model process left", sh("pgrep", "-r", "R,S,D,T", "-u", "vk-model").returncode != 0)
logs = log.getvalue() + json.dumps(world.writes)
check("no token in log or writes", not any(s in logs for s in (t.GITHUB_TOKEN, t.VIKUNJA_TOKEN, t.OAUTH)))
check("vk-agent installed root 0755", sh("stat", "-c", "%a %U", "/usr/local/bin/vk-agent").stdout.strip() == "755 root")
check("instructions root-owned, read-only", sh("stat", "-c", "%a %U", "/etc/vk-agent/instructions.md").stdout.strip()
      == "644 root")

# Leftover background tasks after the final answer: the real Runner ends every vk-model process but claude.
helper_dir = tempfile.mkdtemp()
fake = os.path.join(helper_dir, "claude")  # a process named exactly "claude" that has a child, like Claude Code
with open(fake, "w") as handle:
    handle.write("#!/bin/sh\nsleep 600 &\nwait\n")
os.chmod(fake, 0o755)
os.chmod(helper_dir, 0o755)
proc = subprocess.Popen(["sudo", "-n", "-u", "vk-model", fake])
for _ in range(50):
    if sh("pgrep", "-u", "vk-model", "-x", "sleep").returncode == 0 and sh("pgrep", "-u", "vk-model", "-x", "claude").returncode == 0:
        break
    time.sleep(0.1)
stopped = t.vk.Runner().stop_model_helpers()
try:
    code = proc.wait(timeout=20)  # its child is gone, so `wait` returns and the "claude" exits by itself
except subprocess.TimeoutExpired:
    code = None
check("leftover task stopped, claude itself left to exit", stopped >= 1 and code is not None)
sh("pkill", "-KILL", "-u", "vk-model")

print("ALL PASS" if not failures else f"{len(failures)} FAILED")
sys.exit(1 if failures else 0)
