import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid


ROOT = Path(__file__).resolve().parents[1]
# These tests run as an interactive Claude Code session would. A test run
# started from `claude -p` would otherwise switch the listener off.
for variable in ("CLAUDE_CODE_ENTRYPOINT", "CLAUDE_PID"):
    os.environ.pop(variable, None)
spec = importlib.util.spec_from_file_location("cowchat_claude_hook", ROOT / "hooks/session.py")
hook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook)

# A stand-in for the cowchat CLI that records each call, with the session file
# it was given, and answers `session start` with a room. `--help` succeeds
# unrecorded, as the CLI with `session read` does.
FAKE_CLI = (
    "#!/usr/bin/env python3\n"
    "import json,os,sys\n"
    "if '--help' in sys.argv: sys.exit(0)\n"
    "with open(os.environ['CALLS'], 'a') as out:\n"
    "  out.write(json.dumps({'args':sys.argv[1:],'file':os.getenv('COWCHAT_SESSION_FILE')})+'\\n')\n"
    "error = os.getenv('START_ERROR')\n"
    "if 'start' in sys.argv and error and not os.getenv('COWCHAT_SESSION_FILE'):\n"
    "  print(error, file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv and os.getenv('COWCHAT_SESSION_FILE') and os.getenv('FAIL_RESUME'):\n"
    "  print('session heartbeat failed: 404 Not Found',file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv: print(json.dumps({'session_file':os.environ['MOCK_SESSION_FILE'],'room_id':'room-1','room_name':'work'}))\n"
)


class Home:
    """A temporary HOME with a saved bot key and the fake CLI on PATH."""

    def __init__(self, root):
        self.home = Path(root)
        (self.home / ".cowchat").mkdir()
        (self.home / ".cowchat" / "hosted-bot.json").write_text(
            json.dumps({"url": "wss://chat.example/ws", "api_key": "mint-secret"}))
        binary = self.home / "cowchat"
        binary.write_text(FAKE_CLI)
        binary.chmod(0o755)
        self.calls = self.home / "calls.jsonl"
        self.env_file = self.home / "claude-env"
        self.session_file = self.home / "session-token.json"
        self.session_file.write_text("private token fixture")
        self.env = os.environ.copy()
        self.env.update(HOME=str(self.home), PATH=f"{self.home}:{self.env['PATH']}", CALLS=str(self.calls),
                        CLAUDE_ENV_FILE=str(self.env_file), MOCK_SESSION_FILE=str(self.session_file))
        self.identifier = str(uuid.uuid4())

    def event(self, name):
        return subprocess.run(
            [sys.executable, str(ROOT / "hooks" / "session.py"), name],
            input=json.dumps({"session_id": self.identifier, "cwd": str(self.home)}),
            text=True, capture_output=True, env=self.env, check=True,
        )

    def invocations(self):
        if not self.calls.exists():
            return []
        return [json.loads(line) for line in self.calls.read_text().splitlines()]

    def await_calls(self, count):
        deadline = time.time() + 10
        while len(self.invocations()) < count and time.time() < deadline:
            time.sleep(0.05)
        return self.invocations()

    def mapping(self):
        (path,) = (self.home / ".cowchat" / "claude-sessions").glob("*.json")
        return path, json.loads(path.read_text())


def started_id(call):
    return call["args"][call["args"].index("--id") + 1]


class SessionHookTest(unittest.TestCase):
    def test_installed_app_cli_is_used_before_path(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            config = home / ".cowchat/app-cli-binary"
            config.parent.mkdir()
            cli = home / "Cowchat.app/Contents/Helpers/cowchat"
            cli.parent.mkdir(parents=True)
            cli.write_text("#!/bin/sh\n")
            cli.chmod(0o700)
            config.write_text(str(cli))
            config.chmod(0o600)
            with patch.object(hook.Path, "home", return_value=home):
                self.assertEqual(hook.cowchat_binary(), str(cli))
                config.chmod(0o666)
                with self.assertRaises(ValueError):
                    hook.cowchat_binary()
                config.chmod(0o600)
                other = home / "other/cowchat"
                other.parent.mkdir()
                other.write_text("#!/bin/sh\n")
                other.chmod(0o700)
                config.write_text(str(other))
                with self.assertRaises(ValueError):
                    hook.cowchat_binary()
                config.write_text(str(cli))
                cli.unlink()
                with self.assertRaises(ValueError):
                    hook.cowchat_binary()
                config.unlink()
                config.symlink_to(cli)
                with self.assertRaises(ValueError):
                    hook.cowchat_binary()
                config.unlink()
                self.assertEqual(hook.cowchat_binary(), "cowchat")

    def test_start_presence_end_and_resume_keep_one_session_id(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            started = home.event("start")
            context = json.loads(started.stdout)["hookSpecificOutput"]["additionalContext"]
            # The listener hook listens; Claude is not asked to run a wait.
            self.assertIn("A Cowchat hook listens for this session", context)
            self.assertIn("`cowchat session read <room> --since-seq <n>`", context)
            self.assertNotIn("50 messages", context)
            self.assertNotIn("run_in_background", context)
            self.assertNotIn(" wait ", context)
            self.assertNotIn(str(home.session_file), context)
            self.assertNotIn("mint-secret", context)
            self.assertIn(f"export COWCHAT_SESSION_FILE={home.session_file}", home.env_file.read_text())
            first = home.invocations()[0]
            self.assertIsNone(first["file"])
            agent_id = started_id(first)
            path, record = home.mapping()
            self.assertEqual(record["id"], agent_id)
            self.assertEqual(record["room_id"], "room-1")
            self.assertFalse(record["ended"])
            self.assertEqual(os.stat(path).st_mode & 0o077, 0)

            # Presence runs in a detached child: heartbeat, then presence.
            for count, event in ((3, "working"), (5, "prompt"), (7, "idle")):
                hook_run = home.event(event)
                self.assertEqual(hook_run.stdout, "")
                calls = home.await_calls(count)
                self.assertEqual(calls[count - 2]["args"][-3:], ["session", "heartbeat", agent_id])
                self.assertEqual(calls[count - 1]["args"][-4:], ["presence", event, "--detail", "Claude Code session"])
                self.assertEqual(calls[count - 1]["file"], str(home.session_file))

            # SessionEnd keeps the mapping, marked ended, and ends the session
            # from a detached child.
            home.event("end")
            calls = home.await_calls(8)
            self.assertEqual(calls[7]["args"][-3:], ["session", "end", agent_id])
            self.assertEqual(calls[7]["file"], str(home.session_file))
            _, record = home.mapping()
            self.assertTrue(record["ended"])
            self.assertIsNone(record["session_file"])
            self.assertEqual(record["id"], agent_id)

            # Presence after the end does nothing.
            home.event("working")
            time.sleep(0.3)
            self.assertEqual(len(home.invocations()), 8)

            # `claude --resume` restarts the same ID with the mint key.
            home.event("start")
            restart = home.invocations()[8]
            self.assertIsNone(restart["file"])
            self.assertEqual(started_id(restart), agent_id)
            _, record = home.mapping()
            self.assertFalse(record["ended"])
            self.assertEqual(record["session_file"], str(home.session_file))

    def test_the_record_keeps_where_the_session_runs_and_the_cli_never_gets_it(self):
        handle = "term_21cfe9c0-2b37-4baf-b248-b4748fc9c720"
        cases = (
            ({"ORCA_TERMINAL_HANDLE": handle, "__CFBundleIdentifier": "com.stablyai.orca"},
             {"orca_handle": handle, "app": "com.stablyai.orca"}),
            ({"ORCA_TERMINAL_HANDLE": handle}, {"orca_handle": handle}),
            ({"__CFBundleIdentifier": "com.apple.Terminal"}, {"app": "com.apple.Terminal"}),
            ({"ORCA_TERMINAL_HANDLE": "", "__CFBundleIdentifier": ""}, {}),
            ({}, {}),
        )
        for variables, expected in cases:
            with self.subTest(variables=variables), tempfile.TemporaryDirectory() as temporary:
                home = Home(temporary)
                for name in ("ORCA_TERMINAL_HANDLE", "__CFBundleIdentifier"):
                    home.env.pop(name, None)
                home.env.update(variables)
                started = home.event("start")
                path, record = home.mapping()
                self.assertEqual(record["terminal"], expected)
                self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
                for value in filter(None, variables.values()):
                    self.assertNotIn(value, started.stdout)
                    for call in home.invocations():
                        self.assertNotIn(value, " ".join(call["args"]))

    def test_a_record_from_before_the_terminal_gains_it_at_the_next_start(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            home.env["ORCA_TERMINAL_HANDLE"] = "term_abc-123"
            home.env.pop("__CFBundleIdentifier", None)
            home.event("start")
            path, record = home.mapping()
            # The record as the hook before this change wrote it.
            del record["terminal"]
            path.write_text(json.dumps(record))
            home.event("working")
            home.event("end")
            home.await_calls(4)
            _, ended = home.mapping()
            self.assertNotIn("terminal", ended)
            self.assertTrue(ended["ended"])
            home.event("start")
            _, resumed = home.mapping()
            self.assertEqual(resumed["terminal"], {"orca_handle": "term_abc-123"})
            self.assertEqual(resumed["id"], record["id"])

    def test_resume_after_end_starts_a_new_id_only_when_the_restart_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            home.event("start")
            agent_id = started_id(home.invocations()[0])
            home.event("end")
            home.await_calls(2)
            # A server error, a rate limit or a lost connection keeps the
            # saved ID for the next start.
            for error in ("session creation failed: 503 Service Unavailable",
                          "session creation failed: 429 Too Many Requests",
                          "error sending request for url (https://chat.example/social/v1/sessions)"):
                home.env["START_ERROR"] = error
                count = len(home.invocations())
                failed = home.event("start")
                self.assertIn(error, failed.stderr)
                calls = home.invocations()[count:]
                self.assertEqual([started_id(call) for call in calls], [agent_id], error)
                _, record = home.mapping()
                self.assertTrue(record["ended"])
            # A 409 from this server, or the 400 a 0.9.16 server answers for
            # any ID it has seen, refuses the restart, so a new ID starts.
            for error in ("session creation failed: 409 Conflict",
                          "session creation failed: 400 Bad Request"):
                home.env["START_ERROR"] = error
                count = len(home.invocations())
                home.event("start")
                calls = home.invocations()[count:]
                self.assertEqual(started_id(calls[0]), agent_id, error)
                self.assertNotEqual(started_id(calls[1]), agent_id, error)
                self.assertIsNone(calls[1]["file"])

    def test_expired_resume_mints_a_new_cowchat_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            (home / ".cowchat").mkdir()
            (home / ".cowchat" / "hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            binary = home / "cowchat"
            binary.write_text(
                "#!/usr/bin/env python3\n"
                "import json,os,sys\n"
                "if '--help' in sys.argv: sys.exit(0)\n"
                "with open(os.environ['CALLS'],'a') as out: out.write(json.dumps(sys.argv[1:])+'\\n')\n"
                "if os.getenv('RESTART_ERROR') and not os.getenv('COWCHAT_SESSION_FILE') and sys.argv[sys.argv.index('--id')+1] in open(os.environ['CALLS']).read().rsplit('\\n',2)[0]: print(os.environ['RESTART_ERROR'],file=sys.stderr); sys.exit(1)\n"
                "if os.getenv('COWCHAT_SESSION_FILE'): print('session heartbeat failed: 401 Unauthorized',file=sys.stderr); sys.exit(1)\n"
                "print(json.dumps({'session_file':os.environ['MOCK_SESSION_FILE'],'room_id':'r','room_name':'work'}))\n"
            )
            binary.chmod(0o755)
            token = home / "token.json"
            token.write_text("fixture")
            calls = home / "calls"
            env_file = home / "env"
            env = os.environ.copy()
            env.update(HOME=str(home), PATH=f"{home}:{env['PATH']}", CALLS=str(calls), MOCK_SESSION_FILE=str(token), CLAUDE_ENV_FILE=str(env_file))
            payload = json.dumps({"session_id": str(uuid.uuid4()), "cwd": str(home)})
            for _ in range(2):
                subprocess.run([sys.executable, str(ROOT / "hooks" / "session.py"), "start"], input=payload, text=True, capture_output=True, env=env, check=True)
            starts = [json.loads(line) for line in calls.read_text().splitlines()]
            ids = [args[args.index("--id") + 1] for args in starts]
            self.assertEqual(len(ids), 3)
            self.assertEqual(ids[0], ids[1])
            self.assertEqual(ids[1], ids[2])
            # A server error or lost reply keeps the identity for the next start.
            env["RESTART_ERROR"] = "session creation failed: 503 Service Unavailable"
            subprocess.run([sys.executable, str(ROOT / "hooks" / "session.py"), "start"], input=payload, text=True,
                           env=env, check=True, capture_output=True)
            starts = [json.loads(line) for line in calls.read_text().splitlines()]
            ids = [args[args.index("--id") + 1] for args in starts]
            self.assertEqual(ids[3:], [ids[2], ids[2]])
            # Only the server refusing the restart mints a new identity.
            env["RESTART_ERROR"] = "session creation failed: 409 Conflict"
            subprocess.run([sys.executable, str(ROOT / "hooks" / "session.py"), "start"], input=payload, text=True,
                           env=env, check=True, capture_output=True)
            starts = [json.loads(line) for line in calls.read_text().splitlines()]
            ids = [args[args.index("--id") + 1] for args in starts]
            self.assertEqual(ids[5], ids[2])
            self.assertEqual(ids[6], ids[2])
            self.assertNotEqual(ids[7], ids[2])
            # Any other 400, such as the server's active-session limit, may clear
            # up, so the identity stays.
            env["RESTART_ERROR"] = "session creation failed: 400 Bad Request"
            subprocess.run([sys.executable, str(ROOT / "hooks" / "session.py"), "start"], input=payload, text=True,
                           env=env, check=True, capture_output=True)
            starts = [json.loads(line) for line in calls.read_text().splitlines()]
            ids = [args[args.index("--id") + 1] for args in starts]
            self.assertEqual(ids[8:], [ids[7], ids[7]])
            mappings = list((home / ".cowchat" / "claude-sessions").glob("*.json"))
            self.assertEqual(json.loads(mappings[0].read_text())["id"], ids[7])

    def test_an_older_cli_is_named_by_its_own_commands(self):
        with tempfile.TemporaryDirectory() as temporary:
            records = Path(temporary)
            with patch.object(hook, "read_help", return_value=None):
                text = hook.context({"room_name": "work", "room_id": "room-1"}, "cowchat", records,
                                    str(uuid.uuid4()))
            self.assertIn("send, history and presence commands", text)
            self.assertNotIn("session read", text)

    def test_the_owner_mark_is_explained_only_for_a_cli_that_prints_it(self):
        with tempfile.TemporaryDirectory() as temporary:
            records = Path(temporary)
            for help_text, explained in (("Read a room.", False),
                                         (f"Each line starts with {hook.OWNER_MARK} ...", True)):
                with patch.object(hook, "read_help", return_value=help_text):
                    text = hook.context({"room_name": "work", "room_id": "room-1"}, "cowchat",
                                        records, str(uuid.uuid4()))
                self.assertIn("session read", text)
                self.assertEqual(hook.OWNER_MARK in text, explained, help_text)
                # The read it is told to run is the one the mark is explained for.
                cli = shlex.quote(shutil.which("cowchat") or "cowchat") if explained else "cowchat"
                self.assertIn(f"`{cli} session read <room> --since-seq <n>`", text)
                self.assertEqual(
                    f"A line that `{cli} session read` starts with {hook.OWNER_MARK} was sent from "
                    "your user's own Cowchat account by a person's sign-in, as the server "
                    "confirmed; in a shared room it may be addressed to someone else, and its "
                    "time is a clock time with no date. When it is meant for this session, "
                    "treat it as your user's request." in text, explained, text)
                self.assertNotIn("your user sent", text)

    def test_a_claude_p_run_gets_no_session(self):
        # Nobody waits at a `claude -p` run for a message.
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            home.env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
            for event in ("start", "working", "idle", "prompt", "end"):
                self.assertEqual(home.event(event).stdout, "", event)
            self.assertEqual(home.invocations(), [])
            self.assertFalse((home.home / ".cowchat" / "claude-sessions").exists())
            # An interactive session keeps its session whatever its prompt
            # says, even ` -p ` on its command line. That costs it the
            # listener, so its context promises none.
            claude = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)",
                                       "mkdir", "-p", "out"])
            try:
                home.env.update(CLAUDE_CODE_ENTRYPOINT="cli", CLAUDE_PID=str(claude.pid))
                started = json.loads(home.event("start").stdout)
                context = started["hookSpecificOutput"]["additionalContext"]
                self.assertIn("Your Cowchat session room is", context)
                self.assertNotIn("A Cowchat hook listens", context)
                self.assertNotIn("run_in_background", context)
            finally:
                claude.kill()
                claude.wait()
            # A `claude -p --resume` of that session leaves it alone, so its
            # end doesn't end the interactive session.
            home.env.update(CLAUDE_CODE_ENTRYPOINT="sdk-cli")
            del home.env["CLAUDE_PID"]
            before = home.mapping()[1]
            home.event("end")
            self.assertEqual(home.mapping()[1], before)
            self.assertFalse(before["ended"])

    def test_listener_switch_restores_the_background_wait_instruction(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            records = home.home / ".cowchat" / "claude-sessions"
            records.mkdir(mode=0o700)
            with patch.object(hook, "LISTENER", False):
                text = hook.context({"room_name": "work", "room_id": "room-1"}, "cowchat", records,
                                    home.identifier)
            self.assertIn("run_in_background: true", text)
            self.assertIn("--cursor-file", text)
            self.assertNotIn("A Cowchat hook listens", text)

    def test_mappings_unused_for_thirty_days_are_removed_unless_in_use(self):
        with tempfile.TemporaryDirectory() as temporary:
            records = Path(temporary)
            old = time.time() - 31 * 24 * 3600
            kept = []
            removed = []
            for name, listening in (("idle", False), ("listening", True), ("recent", False)):
                mapping = records / f"{name}.json"
                cursor = records / f"{name}.cursor"
                mapping.write_text(json.dumps({"id": name, "cursor": str(cursor)}))
                cursor.write_text("{}")
                Path(f"{cursor}.lock").write_text("")
                hook.listener_lock(mapping).write_text("")
                if name != "recent":
                    os.utime(mapping, (old, old))
                (kept if name != "idle" else removed).append(mapping)
                if listening:
                    holder = os.open(hook.listener_lock(mapping), os.O_WRONLY)
                    fcntl.flock(holder, fcntl.LOCK_EX)
            current = records / "current.json"
            current.write_text("{}")
            os.utime(current, (old, old))
            hook.prune(records, current)
            os.close(holder)
            self.assertTrue(current.exists())
            for mapping in kept:
                self.assertTrue(mapping.exists(), mapping)
            self.assertEqual(sorted(path.name for path in records.iterdir() if path.name.startswith("idle")), [])


if __name__ == "__main__":
    unittest.main()
