import fcntl
import http.server
import importlib.util
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import uuid


ROOT = Path(__file__).resolve().parents[1]
# These tests run as an interactive Claude Code session would. A test run
# started from `claude -p` would otherwise switch the listener off, and one
# started from a live session's COWCHAT_HOME would use that session's files.
for variable in ("CLAUDE_CODE_ENTRYPOINT", "CLAUDE_PID", "COWCHAT_HOME"):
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
    "if '--help' in sys.argv: print(os.getenv('HELP_FLAGS','')); sys.exit(int(os.getenv('HELP_CODE','0')))\n"
    "with open(os.environ['CALLS'], 'a') as out:\n"
    "  out.write(json.dumps({'args':sys.argv[1:],'file':os.getenv('COWCHAT_SESSION_FILE'),'cli':sys.argv[0],"
    "'wake_env':os.getenv('COWCHAT_WAKE'),'cowchat_home':os.getenv('COWCHAT_HOME'),"
    "'orca':any(k.startswith('ORCA_') for k in os.environ)})+'\\n')\n"
    "error = os.getenv('START_ERROR')\n"
    "if '--wake' in sys.argv and os.getenv('REFUSE_WAKE'):\n"
    "  print('Error: session creation failed: 403 Forbidden',file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv and error and not os.getenv('COWCHAT_SESSION_FILE'):\n"
    "  print(error, file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv and os.getenv('COWCHAT_SESSION_FILE') and os.getenv('FAIL_RESUME'):\n"
    "  print('session heartbeat failed: 404 Not Found',file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv and os.getenv('REFUSE') == sys.argv[sys.argv.index('--id')+1]:\n"
    "  print('session creation failed: 409 Conflict',file=sys.stderr); sys.exit(1)\n"
    "if 'start' in sys.argv: print(json.dumps({'session_file':os.environ['MOCK_SESSION_FILE'],'room_id':'room-1',"
    "'room_name':'hostile room','wake':json.loads(os.getenv('SAVED_WAKE','null'))}))\n"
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

    def start_with_terminal(self, variables):
        # Supply a synthetic terminal handle to the hook in this process.
        # No child process should inherit an Orca binding.
        env = {k: v for k, v in self.env.items()
               if not k.startswith("ORCA_") and k != "__CFBundleIdentifier"}
        with patch.dict(os.environ, {**env, **variables}, clear=True), \
                patch("sys.stdout", new_callable=io.StringIO) as output:
            hook.hook_main("start", {"session_id": self.identifier, "cwd": str(self.home)})
            return output.getvalue()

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


class WakeLaunchTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Home(temporary.name)
        self.requests = []
        requests = self.requests

        class Capabilities(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append((self.path, self.headers.get("x-cowchat-key")))
                self.send_response(self.server.status)
                self.end_headers()
                self.wfile.write(self.server.body)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Capabilities)
        server.body = b'{"session_wake":1}'
        server.status = 200
        self.server = server
        thread = threading.Thread(target=server.serve_forever, args=(0.02,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        (self.home.home / ".cowchat/hosted-bot.json").write_text(json.dumps({
            "url": f"ws://127.0.0.1:{server.server_port}/ws", "api_key": "mint-secret"}))
        self.home.env.update(HELP_FLAGS="--wake --roundup-minutes", COWCHAT_WAKE="roundup")

    def start(self):
        result = self.home.event("start")
        self.assertEqual(result.stderr, "")
        context = json.loads(result.stdout)["hookSpecificOutput"]["additionalContext"]
        self.assertNotIn("hostile room", context)
        return context

    def test_no_launch_request_leaves_the_default_to_the_server(self):
        del self.home.env["COWCHAT_WAKE"]
        self.assertNotIn("Couldn't", self.start())
        call, = self.home.invocations()
        self.assertNotIn("--wake", call["args"])
        self.assertNotIn("--roundup-minutes", call["args"])

    def test_forbidden_choice_retries_the_same_id_without_flags(self):
        self.home.env.update(REFUSE_WAKE="1", COWCHAT_ROUNDUP_MINUTES="30")
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", self.start())
        first, second = self.home.invocations()
        self.assertEqual(first["args"][-4:], ["--wake", "roundup", "--roundup-minutes", "30"])
        self.assertEqual(first["args"][:-4], second["args"])
        self.assertEqual(self.home.mapping()[1]["id"], started_id(first))

    def test_help_retries_one_timeout(self):
        ready = subprocess.CompletedProcess([], 0, "--session-wake", "")
        timeout = subprocess.TimeoutExpired("cowchat", 2)
        with patch.object(subprocess, "run", side_effect=[timeout, ready]) as probe:
            self.assertEqual(hook.help_text("cowchat", "wait"), ready.stdout)
            self.assertEqual(probe.call_count, 2)
        with patch.object(subprocess, "run", side_effect=timeout) as probe:
            self.assertIsNone(hook.help_text("cowchat", "wait"))
            self.assertEqual(probe.call_count, 2)

    def test_capability_retries_one_timeout(self):
        url = f"ws://127.0.0.1:{self.server.server_port}/ws"
        connection = hook.http.client.HTTPConnection
        with patch.object(hook.http.client, "HTTPConnection",
                          side_effect=[TimeoutError(), connection("127.0.0.1", self.server.server_port)]) as probe:
            self.assertTrue(hook.server_wakes(url))
            self.assertEqual(probe.call_count, 2)
        # No answer is None, so the listener asks again soon. A refusal is False.
        with patch.object(hook.http.client, "HTTPConnection", side_effect=TimeoutError) as probe:
            self.assertIsNone(hook.server_wakes(url))
            self.assertEqual(probe.call_count, 2)
        self.server.status = 503
        self.assertIsNone(hook.server_wakes(url))
        self.server.status = 404
        self.assertIs(hook.server_wakes(url), False)
        self.server.status, self.server.body = 200, b"{}"
        self.assertIs(hook.server_wakes(url), False)

    def test_machine_dispatch_only_applies_to_first_creation(self):
        home = self.home
        home.env.update(COWCHAT_ROUNDUP_MINUTES="30",
                        SAVED_WAKE='{"mode":"roundup","roundup_minutes":30}')
        self.assertNotIn("Couldn't", self.start())
        first, = home.invocations()
        self.assertEqual(first["args"][-4:], ["--wake", "roundup", "--roundup-minutes", "30"])
        self.assertIsNone(first["wake_env"])
        self.assertEqual(self.requests, [("/social/v1/capabilities", None)])
        mapping, original = home.mapping()
        self.assertEqual(original["wake_file"], str(mapping.with_suffix(".wake.sqlite")))
        self.assertIn(f"export COWCHAT_WAKE_FILE={original['wake_file']}\n", home.env_file.read_text())
        home.env.update(COWCHAT_WAKE="all", SAVED_WAKE='{"mode":"mentions"}')
        del home.env["COWCHAT_ROUNDUP_MINUTES"]
        self.start()
        _, resumed = home.mapping()
        self.assertNotEqual(resumed["launch_id"], original["launch_id"])
        self.assertEqual(resumed["wake_file"], original["wake_file"])
        home.env.update(FAIL_RESUME="1", REFUSE=original["id"])
        self.start()
        _, replacement = home.mapping()
        for key in ("id", "cursor", "wake_file"):
            self.assertNotEqual(replacement[key], original[key])
        self.assertEqual(len(home.invocations()), 5)
        for call in home.invocations()[1:]:
            self.assertNotIn("--wake", call["args"])
            self.assertNotIn("--roundup-minutes", call["args"])
            self.assertIsNone(call["wake_env"])

    def test_old_bundled_helper_still_registers(self):
        home = self.home.home
        app = home / "Older Cowchat.app/Contents/Helpers/cowchat"
        app.parent.mkdir(parents=True)
        app.write_text(FAKE_CLI.replace("os.getenv('HELP_FLAGS','')", "'--wake'"))
        app.chmod(0o700)
        binding = home / ".cowchat/app-cli-binary"
        binding.write_text(str(app))
        binding.chmod(0o600)
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", self.start())
        call, = self.home.invocations()
        self.assertEqual(call["cli"], str(app))
        self.assertNotIn("--wake", call["args"])

    def test_failed_capability_probe_names_the_requested_choice(self):
        self.home.env["COWCHAT_WAKE"] = "all"
        self.server.body = b'not JSON'
        self.assertIn("Couldn't save the requested every-message setting. Using mentions only.", self.start())
        self.assertNotIn("--wake", self.home.invocations()[0]["args"])

    def test_failed_cli_probe_keeps_the_old_arguments(self):
        self.home.env["HELP_CODE"] = "2"
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", self.start())
        self.assertNotIn("--wake", self.home.invocations()[0]["args"])

    def test_unconfirmed_choice_and_default_interval(self):
        self.assertIn("Couldn't confirm whether the requested roundup was saved.", self.start())
        self.assertEqual(self.home.invocations()[0]["args"][-2:], ["--roundup-minutes", "60"])
        self.assertIn("Using mentions only", hook.check_choice(
            ["--wake", "roundup", "--roundup-minutes", "60"], {"wake": {"mode": "mentions"}}))

    def test_prune_respects_reader_lock_and_removes_sqlite_side_files(self):
        self.start()
        mapping, saved = self.home.mapping()
        old = time.time() - hook.UNUSED_SECONDS - 1
        os.utime(mapping, (old, old))
        files = [Path(saved["wake_file"] + suffix) for suffix in
                 ("", ".lock", ".use.lock", "-journal", "-wal", "-shm")]
        for path in files:
            path.touch(mode=0o600)
        abandoned = mapping.parent / "previous.wake.sqlite-journal"
        abandoned.touch(mode=0o600)
        os.utime(abandoned, (old, old))
        with files[2].open() as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            hook.prune(mapping.parent, None)
            self.assertFalse(abandoned.exists())
            self.assertTrue(all(p.exists() for p in files))
            self.assertTrue(mapping.exists())
        hook.prune(mapping.parent, None)
        self.assertFalse(any(p.exists() for p in files))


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

    def test_cowchat_home_takes_the_place_of_the_home_folders_cowchat(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            moved = home.home / "live" / ".cowchat"
            moved.mkdir(parents=True)
            (home.home / ".cowchat" / "hosted-bot.json").rename(moved / "hosted-bot.json")
            home.env["COWCHAT_HOME"] = str(moved)
            started = home.event("start")
            self.assertIn("additionalContext", started.stdout)
            (mapping,) = (moved / "claude-sessions").glob("*.json")
            self.assertEqual(json.loads(mapping.read_text())["room_id"], "room-1")
            self.assertEqual(list((home.home / ".cowchat").iterdir()), [])
            # The CLI it runs reads the same folder.
            self.assertEqual(home.invocations()[0]["cowchat_home"], str(moved))
            cli = home.home / "Cowchat.app/Contents/Helpers/cowchat"
            cli.parent.mkdir(parents=True)
            cli.write_text("#!/bin/sh\n")
            cli.chmod(0o700)
            (moved / "app-cli-binary").write_text(str(cli))
            (moved / "app-cli-binary").chmod(0o600)
            with patch.object(hook.Path, "home", return_value=home.home):
                with patch.dict(os.environ, {"COWCHAT_HOME": str(moved)}):
                    self.assertEqual(hook.cowchat_binary(), str(cli))
                with patch.dict(os.environ, {"COWCHAT_HOME": "live/.cowchat"}):
                    self.assertEqual(hook.cowchat_home(), Path.cwd() / "live" / ".cowchat")
                with patch.dict(os.environ, {"COWCHAT_HOME": ""}):
                    self.assertEqual(hook.cowchat_home(), home.home / ".cowchat")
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
                started = home.start_with_terminal(variables)
                path, record = home.mapping()
                self.assertEqual(record["terminal"], expected)
                self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
                for value in filter(None, variables.values()):
                    self.assertNotIn(value, started)
                    for call in home.invocations():
                        self.assertFalse(call["orca"])
                        self.assertNotIn(value, " ".join(call["args"]))

    def test_a_record_from_before_the_terminal_gains_it_at_the_next_start(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            terminal = {"ORCA_TERMINAL_HANDLE": "term_abc-123"}
            home.start_with_terminal(terminal)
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
            home.start_with_terminal(terminal)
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
                self.assertIn("Your Cowchat session room ID is", context)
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

    def test_failed_first_registration_leaves_no_permanent_lock(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Home(temporary)
            home.env["START_ERROR"] = "session creation failed: 503"
            home.event("start")
            records = home.home / ".cowchat/claude-sessions"
            lock = hook.registration_lock(hook.private_mapping(records, home.identifier))
            self.assertFalse(hook.locked(lock))
            old = time.time() - 31 * 24 * 3600
            os.utime(lock, (old, old))
            with lock.open() as retry:
                fcntl.flock(retry, fcntl.LOCK_EX)
                hook.prune(records, None)
                self.assertTrue(lock.exists())
            hook.prune(records, None)
            self.assertFalse(lock.exists())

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
                hook.registration_lock(mapping).write_text("")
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
