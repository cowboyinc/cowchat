from contextlib import contextmanager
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


SCRIPT = Path(__file__).resolve().parents[1] / "hooks" / "session.py"
spec = importlib.util.spec_from_file_location("cowchat_codex_hook", SCRIPT)
hook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook)
# A live session's home and launch choices must not affect the fixtures.
for variable in ("COWCHAT_HOME", "COWCHAT_WAKE", "COWCHAT_ROUNDUP_MINUTES"):
    os.environ.pop(variable, None)


@contextmanager
def installed_hook(home):
    with patch.dict(os.environ, {"HOME": str(home)}), \
            patch.object(hook, "__file__", str(home / ".cowchat/codex-hook/session.py")), \
            patch.object(hook, "parent_process", return_value=(1, "now")), \
            patch.object(hook, "help_text", return_value="start\nread\nreply"):
        yield


class WakeLaunchTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.payload = {"session_id": str(uuid.uuid4()), "cwd": str(self.home)}
        directory = self.home / ".cowchat/codex-sessions"
        directory.mkdir(parents=True)
        self.mapping = hook.private_mapping(directory, self.payload["session_id"])
        self.token = self.home / "session.json"
        self.token.touch(mode=0o600)
        self.requests = []
        requests = self.requests

        class Capabilities(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append((self.path, self.headers.get("x-cowchat-key")))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(self.server.body)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Capabilities)
        server.body = b'{"session_wake":1}'
        self.server = server
        thread = threading.Thread(target=server.serve_forever, args=(0.02,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        (self.home / ".cowchat/hosted-bot.json").write_text(json.dumps({
            "url": f"ws://127.0.0.1:{server.server_port}/ws", "api_key": "mint-secret"}))
        self.parent = "/bin/codex --no-daemon"
        self.flags = "--wake --roundup-minutes"
        self.commands = "start\nheartbeat\nend\nread\nreply"
        self.wake = {"mode": "mentions"}
        self.errors = []
        self.starts = []
        self.help_calls = 0

    def assert_clean_env(self, env):
        self.assertFalse(any(key.startswith("ORCA_") for key in env))
        for key in ("CODEX_SESSION_ID", "COWCHAT_WAKE", "COWCHAT_ROUNDUP_MINUTES",
                    "COWCHAT_WAKE_FILE", "COWCHAT_FALLBACK_CURSOR", "COWCHAT_LISTENER_PID"):
            self.assertNotIn(key, env)

    def command(self, args, *, env, **kwargs):
        self.assert_clean_env(env)
        if args[0] == "git":
            output = "main"
        elif args[0] == "ps":
            # The hook runs under a short-lived shell under Codex.
            pid = args[-1]
            if "ppid=,comm=" in args:
                output = {"42": "21 /bin/zsh", "21": "1 /bin/codex"}[pid]
            elif "lstart=" in args:
                output = f"started {pid}"
            else:
                self.assertIn("command=", args)
                self.assertEqual(pid, "21")
                output = self.parent
        elif args == ["cowchat", "session", "--help"]:
            output = self.commands
        elif args == ["cowchat", "session", "start", "--help"]:
            self.help_calls += 1
            output = self.flags
        else:
            self.assertIn("start", args)
            self.starts.append((args, env.get("COWCHAT_SESSION_FILE")))
            if self.errors:
                raise subprocess.CalledProcessError(1, args, "", self.errors.pop(0))
            output = json.dumps({"session_file": str(self.token), "room_id": "room-1",
                                 "room_name": "room", "wake": self.wake})
        return subprocess.CompletedProcess(args, 0, output, "")

    def start(self, **variables):
        with patch.dict(os.environ, {"HOME": str(self.home), **variables}), \
                patch.object(hook, "__file__", str(self.home / ".cowchat/codex-hook/session.py")), \
                patch.object(os, "getppid", return_value=42), \
                patch.object(subprocess, "run", side_effect=self.command), \
                patch.object(subprocess, "Popen") as listener, \
                patch("sys.stdout", new_callable=io.StringIO) as output:
            hook.hook_main("start", self.payload)
        listener.assert_called_once()
        self.assert_clean_env(listener.call_args.kwargs["env"])
        self.assertNotIn("COWCHAT_SESSION_FILE", listener.call_args.kwargs["env"])
        result = json.loads(output.getvalue())["hookSpecificOutput"]
        self.assertEqual(result["hookEventName"], "SessionStart")
        return result["additionalContext"]

    def test_choice_is_applied_only_on_creation_and_children_get_no_launch_variables(self):
        self.wake = {"mode": "roundup", "roundup_minutes": 30}
        context = self.start(COWCHAT_WAKE="roundup", COWCHAT_ROUNDUP_MINUTES="30",
                             COWCHAT_WAKE_FILE="other.sqlite", COWCHAT_FALLBACK_CURSOR="other.cursor",
                             COWCHAT_LISTENER_PID="123", COWCHAT_SESSION_FILE="other.json",
                             CODEX_SESSION_ID="other", ORCA_TERMINAL_HANDLE="term_test")
        self.assertNotIn("Couldn't", context)
        first, session = self.starts[0]
        self.assertIsNone(session)
        self.assertEqual(first[-4:], ["--wake", "roundup", "--roundup-minutes", "30"])
        record = json.loads(self.mapping.read_text())
        self.assertEqual(record["parent_pid"], 21)
        self.assertEqual(record["parent_started"], "started 21")
        self.assertEqual(record["cursor"], str(self.mapping.with_suffix(".cursor")))
        self.assertEqual(record["wake_file"], str(self.mapping.with_suffix(".wake.sqlite")))
        self.assertNotIn(str(self.mapping.parent), context)
        self.assertNotIn("Couldn't", self.start(COWCHAT_WAKE="all"))
        self.assertEqual(self.starts[1], (first[:-4], str(self.token)))
        self.assertEqual(self.help_calls, 1)
        self.assertEqual(self.requests, [("/social/v1/capabilities", None)])

    def test_a_faster_choice_refused_by_the_server_is_reported(self):
        context = self.start(COWCHAT_WAKE="all")
        self.assertEqual(self.starts[0][0][-2:], ["--wake", "all"])
        self.assertIn("Couldn't save the requested every-message setting. Using mentions only.", context)

    def test_forbidden_choice_retries_the_same_id_without_flags(self):
        self.errors.append("session creation failed: 403 Forbidden")
        context = self.start(COWCHAT_WAKE="roundup")
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", context)
        (first, _), second = self.starts
        self.assertEqual(first[-4:], ["--wake", "roundup", "--roundup-minutes", "60"])
        self.assertEqual(second, (first[:-4], None))
        self.assertEqual(json.loads(self.mapping.read_text())["id"], first[first.index("--id") + 1])

    def test_shared_app_server_ignores_both_variables_before_any_probe(self):
        self.parent = "/home/Test User/codex app-server --listen unix://example"
        context = self.start(COWCHAT_WAKE="roundup", COWCHAT_ROUNDUP_MINUTES="15")
        self.assertTrue(context.endswith("Cowchat didn't apply the wake setting because the Codex app-server "
                                         "shares its environment across sessions."))
        self.assertNotIn("--wake", self.starts[0][0])
        self.assertNotIn("--roundup-minutes", self.starts[0][0])
        self.assertEqual(self.help_calls, 0)
        self.assertEqual(self.requests, [])

    def test_unknown_parent_arguments_leave_the_default_alone(self):
        self.parent = ""
        self.assertIn("couldn't identify the Codex process", self.start(COWCHAT_WAKE="all"))
        self.assertNotIn("--wake", self.starts[0][0])
        self.assertEqual(self.help_calls, 0)

    def test_detached_commands_keep_only_the_supplied_session_binding(self):
        with patch.dict(os.environ, {"COWCHAT_WAKE": "roundup", "COWCHAT_ROUNDUP_MINUTES": "15",
                                     "COWCHAT_WAKE_FILE": "stale", "COWCHAT_FALLBACK_CURSOR": "old",
                                     "COWCHAT_LISTENER_PID": "123", "ORCA_TERMINAL_HANDLE": "term_test"}), \
                patch.object(subprocess, "Popen") as child, patch.object(subprocess, "run") as cli:
            commands = [["cowchat", "session", "heartbeat", "example"]]
            hook.detach(commands, str(self.token))
            env = child.call_args.kwargs["env"]
            self.assert_clean_env(env)
            self.assertEqual(env["COWCHAT_SESSION_FILE"], str(self.token))
            with patch.dict(os.environ, env, clear=True):
                hook.run_detached(commands)
            self.assert_clean_env(cli.call_args.kwargs["env"])
            self.assertEqual(cli.call_args.kwargs["env"]["COWCHAT_SESSION_FILE"], str(self.token))

    def test_an_old_server_gets_no_wake_flags(self):
        self.server.body = b'{}'
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", self.start(COWCHAT_WAKE="roundup"))
        self.assertNotIn("--wake", self.starts[0][0])
        self.assertEqual(len(self.requests), 2)

    def test_old_cli_session_start_does_not_suggest_missing_commands(self):
        self.commands = "start\nheartbeat\nend"
        context = self.start()
        self.assertNotIn("session read", context)
        self.assertNotIn("session reply", context)

    def test_an_old_cli_gets_no_wake_flags(self):
        self.flags = "--wake"
        self.assertIn("Couldn't save the requested roundup. Using mentions only.", self.start(COWCHAT_WAKE="roundup"))
        self.assertNotIn("--wake", self.starts[0][0])
        self.assertEqual(self.requests, [])

    def test_a_replacement_id_gets_its_own_files_and_keeps_them_on_resume(self):
        self.start()
        original = json.loads(self.mapping.read_text())
        legacy = self.mapping.with_suffix(".cursor.json")
        legacy.write_text('{"old": 20}')
        self.errors.extend(["session heartbeat failed: 401 Unauthorized", "session creation failed: 409 Conflict"])
        self.start(COWCHAT_WAKE="all")
        replacement = json.loads(self.mapping.read_text())
        self.assertNotEqual(replacement["id"], original["id"])
        stem = f"{self.mapping.stem}.{replacement['id'].split(':')[1]}"
        for key, suffix in (("cursor", ".cursor"), ("wake_file", ".wake.sqlite")):
            self.assertNotEqual(replacement[key], original[key])
            self.assertEqual(Path(replacement[key]), self.mapping.parent / (stem + suffix))
        self.assertFalse(Path(replacement["cursor"]).exists())
        self.start(COWCHAT_WAKE="all")
        resumed = json.loads(self.mapping.read_text())
        for key in ("id", "cursor", "wake_file"):
            self.assertEqual(resumed[key], replacement[key])
        self.assertEqual(self.help_calls, 0)
        for args, _ in self.starts:
            self.assertNotIn("--wake", args)

    def old_mapping(self):
        self.start()
        record = json.loads(self.mapping.read_text())
        del record["cursor"], record["wake_file"]
        self.mapping.write_text(json.dumps(record))
        legacy = self.mapping.with_suffix(".cursor.json")
        legacy.write_text('{"room-1": 17}\n')
        return legacy, self.mapping.with_suffix(".cursor")

    def test_a_locked_legacy_listener_prompts_a_restart(self):
        self.old_mapping()
        with self.mapping.with_suffix(".lock").open("w") as incumbent:
            fcntl.flock(incumbent, fcntl.LOCK_EX)
            self.assertIn("Restart Codex to let the new Cowchat listener take over.", self.start())

    def test_the_legacy_cursor_is_copied_once_even_if_the_waiter_then_imports_it(self):
        legacy, cursor = self.old_mapping()
        self.start()
        record = json.loads(self.mapping.read_text())
        self.assertEqual(record["cursor"], str(cursor))
        self.assertEqual(record["wake_file"], str(self.mapping.with_suffix(".wake.sqlite")))
        self.assertEqual(cursor.read_bytes(), legacy.read_bytes())
        self.assertFalse(cursor.samefile(legacy))
        self.assertEqual(cursor.stat().st_mode & 0o777, 0o600)
        cursor.unlink()
        self.start()
        self.assertFalse(cursor.exists())

    def test_an_old_listener_can_write_its_first_cursor_after_registration(self):
        self.start()
        legacy = self.mapping.with_suffix(".cursor.json")
        legacy.write_text('{"room-1": 21}')
        self.start()
        self.assertEqual(self.mapping.with_suffix(".cursor").read_bytes(), legacy.read_bytes())

    def test_migration_preserves_an_existing_cursor(self):
        _, cursor = self.old_mapping()
        cursor.write_text('{"room-1": 19}')
        self.start()
        self.assertEqual(json.loads(cursor.read_text()), {"room-1": 19})

    def test_migration_never_follows_a_link(self):
        legacy, cursor = self.old_mapping()
        legacy.unlink()
        legacy.symlink_to(self.token)
        self.start()
        self.assertFalse(cursor.exists())

    def test_prune_respects_readers_and_waiters_and_cleans_up_replacement_files(self):
        self.start()
        self.errors.extend(["session heartbeat failed: 404 Not Found", "session creation failed: 409 Conflict"])
        self.start()
        record = json.loads(self.mapping.read_text())
        old = time.time() - hook.UNUSED_SECONDS - 1
        os.utime(self.mapping, (old, old))
        paths = [Path(record["wake_file"] + suffix) for suffix in
                 ("", ".lock", ".use.lock", "-journal", "-wal", "-shm")]
        paths.extend([Path(record["cursor"]), Path(record["cursor"] + ".lock"), self.mapping.with_suffix(".pause")])
        for path in paths:
            path.touch(mode=0o600)
        abandoned = self.mapping.with_suffix(".wake.sqlite-journal")
        abandoned.touch()
        os.utime(abandoned, (old, old))
        for path in paths:
            if path.suffix == ".lock":
                with path.open() as holder:
                    fcntl.flock(holder, fcntl.LOCK_SH)
                    hook.prune(self.mapping.parent, None)
                    self.assertTrue(self.mapping.exists())
                    self.assertTrue(all(p.exists() for p in paths))
        self.assertFalse(abandoned.exists())
        hook.prune(self.mapping.parent, None)
        self.assertFalse(self.mapping.exists())
        self.assertFalse(any(p.exists() for p in paths))


class HookTests(unittest.TestCase):
    def test_a_codex_exec_run_gets_no_session(self):
        # Nobody waits at a `codex exec` run for a message. Codex names how a
        # thread started in its transcript's first line.
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            transcript = home / "rollout.jsonl"
            payload = {"session_id": str(uuid.uuid4()), "cwd": root, "transcript_path": str(transcript)}

            def started(meta):
                transcript.write_text(json.dumps({"type": "session_meta", "payload": meta}) + "\n"
                                      + json.dumps({"type": "event_msg"}) + "\n")
                calls = []

                def fake_run(args, session_file=None):
                    calls.append(args)
                    return subprocess.CompletedProcess(args, 0, json.dumps({
                        "room_id": "room-1", "room_name": "test-room",
                        "session_file": str(home / ".cowchat/sessions/private.json")}), "")

                with installed_hook(home), patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "start_listener"), \
                        patch("sys.stdout", new_callable=io.StringIO):
                    hook.hook_main("start", payload)
                return bool(calls)

            self.assertFalse(started({"originator": "codex_exec", "source": "exec"}))
            subagent = {"subagent": {"thread_spawn": {"parent_thread_id": "x", "depth": 1}}}
            self.assertFalse(started({"originator": "codex_exec", "source": subagent}))
            self.assertFalse((home / ".cowchat/codex-sessions").exists())
            self.assertTrue(started({"originator": "codex-tui", "source": "cli"}))
            # A resumed exec thread may have a person at it now.
            payload["source"] = "resume"
            self.assertTrue(started({"originator": "codex_exec", "source": "exec"}))
            del payload["source"]
            self.assertTrue(hook.non_interactive(payload))
            for unreadable in ({}, {"transcript_path": str(home / "missing.jsonl")},
                               {"transcript_path": str(home / ".cowchat/hosted-bot.json")}):
                self.assertFalse(hook.non_interactive(unreadable), unreadable)

    def test_hook_refuses_a_dropped_or_different_home_before_reading_credentials(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            moved = home / "live"
            moved.mkdir()
            payload = {"session_id": str(uuid.uuid4())}
            with patch.dict(os.environ, {"HOME": root}), \
                    patch.object(hook, "__file__", str(moved / "codex-hook/session.py")):
                for values in ({}, {"COWCHAT_HOME": str(home / "other")}, {"COWCHAT_HOME": "live"}):
                    with self.subTest(values=values), patch.dict(os.environ, values), \
                            self.assertRaisesRegex(ValueError, "COWCHAT_HOME"):
                        hook.hook_main("start", payload)
                alias = home / "alias"
                alias.symlink_to(moved)
                with patch.dict(os.environ, {"COWCHAT_HOME": str(alias)}):
                    self.assertEqual(hook.installed_home(), alias)

    def test_custom_home_checks_the_clis_socket_before_any_session_command(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            moved = home / "custom home"
            moved.mkdir()
            (moved / "hosted-bot.json").write_text('{"url":"ws://127.0.0.1:1/ws"}')
            cli = home / "cowchat"
            cli.write_text("""#!/bin/sh
if [ "$1 $2" = "session --help" ]; then
    folder="$HOME/.cowchat"
    if [ -e "$HOME/current" ]; then folder="$COWCHAT_HOME"; fi
    printf '  --socket <SOCKET>  Unix socket path [default: "%s/cowchat.sock"]\\n' "$folder"
    exit 0
fi
echo "$*" >> "$HOME/used"
echo '{"room_id":"r","room_name":"room","session_file":"test"}'
""")
            cli.chmod(0o700)
            payload = {"session_id": str(uuid.uuid4()), "cwd": root}
            with patch.dict(os.environ, {"HOME": root, "COWCHAT_HOME": str(moved),
                                         "PATH": f"{root}:{os.environ['PATH']}"}), \
                    patch.object(hook, "__file__", str(moved / "codex-hook/session.py")), \
                    patch.object(hook, "parent_process", return_value=(1, "now")), \
                    patch.object(hook, "start_listener") as listener, patch("sys.stdout", new_callable=io.StringIO):
                with self.assertRaisesRegex(ValueError, "COWCHAT_HOME"):
                    hook.hook_main("start", payload)
                self.assertFalse((home / "used").exists())
                listener.assert_not_called()
                (home / "current").touch()
                hook.hook_main("start", payload)
                self.assertIn("session start", (home / "used").read_text())
                listener.assert_called_once()
                (home / "current").unlink()
                (home / "used").unlink()
                with self.assertRaisesRegex(ValueError, "COWCHAT_HOME"):
                    hook.run_detached([["cowchat", "session", "heartbeat", "fake"]])
                self.assertFalse((home / "used").exists())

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
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            moved = home / "live/.cowchat"
            moved.mkdir(parents=True)
            cli = home / "Cowchat.app/Contents/Helpers/cowchat"
            cli.parent.mkdir(parents=True)
            cli.write_text("#!/bin/sh\n")
            cli.chmod(0o700)
            (moved / "app-cli-binary").write_text(str(cli))
            (moved / "app-cli-binary").chmod(0o600)
            with patch.object(hook.Path, "home", return_value=home):
                with patch.dict(os.environ, {"COWCHAT_HOME": str(moved)}):
                    self.assertEqual(hook.cowchat_home(), moved)
                    self.assertEqual(hook.cowchat_binary(), str(cli))
                with patch.dict(os.environ, {"COWCHAT_HOME": ""}):
                    self.assertEqual(hook.cowchat_home(), home / ".cowchat")
                    self.assertEqual(hook.cowchat_binary(), "cowchat")

    def test_start_and_resume_keep_private_identity_out_of_context(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            identifier = str(uuid.uuid4())
            payload = {"session_id": identifier, "cwd": root}
            calls = []

            def fake_run(args, session_file=None):
                calls.append((args, session_file))
                return subprocess.CompletedProcess(args, 0, json.dumps({
                    "room_id": "room-1", "room_name": "test-room",
                    "session_file": str(home / ".cowchat/sessions/private.json"),
                }), "")

            with installed_hook(home), patch.object(hook, "run", side_effect=fake_run), \
                    patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO) as output:
                hook.hook_main("start", payload)
                context = json.loads(output.getvalue())["hookSpecificOutput"]["additionalContext"]
            mapping_dir = home / ".cowchat/codex-sessions"
            mappings = list(mapping_dir.glob("*.json"))
            self.assertEqual(len(mappings), 1)
            record = json.loads(mappings[0].read_text())
            self.assertEqual(record["id"], calls[0][0][calls[0][0].index("--id") + 1])
            # The room is kept beside the agent ID, as Claude's records keep it, for an app that posts to the session.
            self.assertEqual(record["room_id"], "room-1")
            self.assertNotIn(record["id"], context)
            self.assertNotIn(record["session_file"], context)
            self.assertIn("`cowchat session reply <room> \"...\"`", context)
            self.assertNotIn("50 messages", context)
            self.assertNotIn(identifier, mappings[0].name)
            self.assertEqual(os.stat(mappings[0]).st_mode & 0o077, 0)
            Path(record["session_file"]).parent.mkdir()
            Path(record["session_file"]).write_text("private")
            os.chmod(record["session_file"], 0o600)
            with installed_hook(home), patch.object(hook, "run", side_effect=fake_run), \
                    patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO):
                hook.hook_main("start", payload)
            self.assertEqual(calls[1][1], record["session_file"])
            self.assertEqual(calls[1][0][calls[1][0].index("--id") + 1], record["id"])
            detached = []
            with installed_hook(home), \
                    patch.object(hook, "run", side_effect=fake_run), \
                    patch.object(hook, "detach", side_effect=lambda commands, file: detached.append((commands, file))):
                for event in ("working", "prompt", "idle", "end"):
                    hook.hook_main(event, payload)
                # After the end, presence does nothing.
                hook.hook_main("working", payload)
            self.assertEqual(len(calls), 2)
            for (commands, file), event in zip(detached, ("working", "prompt", "idle")):
                self.assertEqual(file, record["session_file"])
                self.assertEqual(commands[0][-3:], ["session", "heartbeat", record["id"]])
                self.assertEqual(commands[1][-4:-2], ["presence", event])
            self.assertEqual(len(detached), 4)
            self.assertEqual(detached[3][0][0][-3:], ["session", "end", record["id"]])
            self.assertEqual(detached[3][1], record["session_file"])
            # The end keeps the mapping, marked ended, for `codex resume`.
            ended = json.loads(mappings[0].read_text())
            self.assertTrue(ended["ended"])
            self.assertIsNone(ended["session_file"])
            self.assertEqual(ended["id"], record["id"])
            self.assertEqual(os.stat(mappings[0]).st_mode & 0o077, 0)
            # Resuming restarts the same ID without the old token file.
            with installed_hook(home), patch.object(hook, "run", side_effect=fake_run), \
                    patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO):
                hook.hook_main("start", payload)
            self.assertIsNone(calls[2][1])
            self.assertEqual(calls[2][0][calls[2][0].index("--id") + 1], record["id"])
            self.assertFalse(json.loads(mappings[0].read_text())["ended"])

    def start_with(self, home, payload, variables, calls):
        """Runs SessionStart with only `variables` of the two the record keeps set, and returns the record."""
        def fake_run(args, session_file=None):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, json.dumps({
                "room_id": "room-1", "room_name": "test-room",
                "session_file": str(home / ".cowchat/sessions/private.json"),
            }), "")

        environment = {name: value for name, value in os.environ.items()
                       if name not in ("ORCA_TERMINAL_HANDLE", "__CFBundleIdentifier")}
        branch = subprocess.CompletedProcess(["git"], 0, "main", "")
        with patch.dict(os.environ, {**environment, **variables}, clear=True), \
                installed_hook(home), patch.object(subprocess, "run", return_value=branch), \
                patch.object(hook, "run", side_effect=fake_run), patch.object(hook, "start_listener"), \
                patch("sys.stdout", new_callable=io.StringIO) as output:
            hook.hook_main("start", payload)
        (mapping,) = (home / ".cowchat/codex-sessions").glob("*.json")
        self.assertEqual(os.stat(mapping).st_mode & 0o777, 0o600)
        for value in filter(None, variables.values()):
            self.assertNotIn(value, output.getvalue())
        return mapping, json.loads(mapping.read_text())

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
            with self.subTest(variables=variables), tempfile.TemporaryDirectory() as root:
                home = Path(root)
                (home / ".cowchat").mkdir()
                (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
                calls = []
                _, record = self.start_with(home, {"session_id": str(uuid.uuid4()), "cwd": root}, variables, calls)
                self.assertEqual(record["terminal"], expected)
                for value in filter(None, variables.values()):
                    for args in calls:
                        self.assertNotIn(value, " ".join(args))

    def test_a_record_from_before_the_terminal_gains_it_at_the_next_start(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            payload = {"session_id": str(uuid.uuid4()), "cwd": root}
            mapping, record = self.start_with(home, payload, {"ORCA_TERMINAL_HANDLE": "term_abc-123"}, [])
            # The record as the hook before this change wrote it.
            del record["terminal"]
            mapping.write_text(json.dumps(record))
            Path(record["session_file"]).parent.mkdir()
            Path(record["session_file"]).write_text("private")
            os.chmod(record["session_file"], 0o600)
            with installed_hook(home), patch.object(hook, "detach"):
                hook.hook_main("working", payload)
                hook.hook_main("end", payload)
            ended = json.loads(mapping.read_text())
            self.assertNotIn("terminal", ended)
            self.assertTrue(ended["ended"])
            _, resumed = self.start_with(home, payload, {"ORCA_TERMINAL_HANDLE": "term_abc-123"}, [])
            self.assertEqual(resumed["terminal"], {"orca_handle": "term_abc-123"})
            self.assertEqual(resumed["id"], record["id"])

    def test_resume_after_end_starts_a_new_id_only_when_the_restart_is_refused(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            payload = {"session_id": str(uuid.uuid4()), "cwd": root}
            session_file = home / ".cowchat/sessions/private.json"
            calls = []
            restart_error = []

            def fake_run(args, session_file_arg=None):
                calls.append((args[args.index("--id") + 1], session_file_arg))
                if restart_error:
                    raise subprocess.CalledProcessError(1, args, "", restart_error[0])
                return subprocess.CompletedProcess(args, 0, json.dumps({
                    "room_id": "room-1", "room_name": "test-room", "session_file": str(session_file),
                }), "")

            def event(name):
                with installed_hook(home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "detach"), \
                        patch.object(hook, "start_listener"), \
                        patch("sys.stdout", new_callable=io.StringIO):
                    hook.hook_main(name, payload)

            event("start")
            first = calls[0][0]
            session_file.parent.mkdir()
            session_file.write_text("private")
            os.chmod(session_file, 0o600)
            event("end")
            # A server error, a rate limit or a lost connection keeps the ID.
            restart_error.append(None)
            for error in ("session creation failed: 503 Service Unavailable",
                          "session creation failed: 429 Too Many Requests",
                          "error sending request for url (https://chat.example/social/v1/sessions)"):
                restart_error[0] = error
                count = len(calls)
                with self.assertRaises(subprocess.CalledProcessError):
                    event("start")
                self.assertEqual(calls[count:], [(first, None)], error)
            # A 409 from this server, or the 400 a 0.9.16 server answers for
            # any ID it has seen, moves on to a new ID, which this fake also
            # refuses.
            for error in ("session creation failed: 409 Conflict",
                          "session creation failed: 400 Bad Request"):
                restart_error[0] = error
                count = len(calls)
                with self.assertRaises(subprocess.CalledProcessError):
                    event("start")
                self.assertEqual(calls[count], (first, None), error)
                self.assertNotEqual(calls[count + 1][0], first, error)
            restart_error.clear()
            count = len(calls)
            event("start")
            self.assertEqual(calls[count], (first, None))

    def test_presence_returns_before_a_slow_server_answers(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat/codex-sessions").mkdir(parents=True)
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            calls = home / "calls"
            binary = home / "cowchat"
            binary.write_text(
                "#!/usr/bin/env python3\n"
                "import json,os,sys,time\n"
                "time.sleep(2)\n"
                "open(os.environ['CALLS'],'a').write(json.dumps(sys.argv[1:])+'\\n')\n"
            )
            binary.chmod(0o755)
            token = home / "token.json"
            token.write_text("private")
            token.chmod(0o600)
            identifier = str(uuid.uuid4())
            with patch.object(hook.Path, "home", return_value=home):
                mapping = hook.private_mapping(home / ".cowchat/codex-sessions", identifier)
            hook.save(mapping.parent, mapping, {"thread_id": identifier, "id": f"session:{uuid.uuid4()}",
                                                "name": "Codex · repo", "folder": "repo", "branch": "main",
                                                "session_file": str(token), "ended": False})
            env = {**os.environ, "HOME": str(home), "PATH": f"{home}:{os.environ['PATH']}", "CALLS": str(calls)}
            script = home / ".cowchat/codex-hook/session.py"
            script.parent.mkdir()
            shutil.copyfile(SCRIPT, script)
            began = time.time()
            subprocess.run([sys.executable, str(script)], text=True, env=env, check=True, capture_output=True,
                           input=json.dumps({"session_id": identifier, "hook_event_name": "Stop"}))
            self.assertLess(time.time() - began, 1.5)
            deadline = time.time() + 10
            while (not calls.exists() or len(calls.read_text().splitlines()) < 2) and time.time() < deadline:
                time.sleep(0.1)
            heartbeat, presence = [json.loads(line) for line in calls.read_text().splitlines()]
            self.assertEqual(heartbeat[-2:-1], ["heartbeat"])
            self.assertEqual(presence[-4:-2], ["presence", "idle"])

    def test_the_parent_is_found_through_a_wrapping_shell(self):
        script = (
            "import importlib.util,json,os,sys\n"
            f"spec=importlib.util.spec_from_file_location('hook',{str(SCRIPT)!r})\n"
            "hook=importlib.util.module_from_spec(spec); spec.loader.exec_module(hook)\n"
            "print(json.dumps(hook.parent_process()))\n"
        )
        # `; true` stops the shell from replacing itself with python.
        output = subprocess.run(["sh", "-c", f"{shlex.quote(sys.executable)} -c {shlex.quote(script)}; true"],
                                capture_output=True, text=True, check=True).stdout
        pid, started = json.loads(output)
        self.assertEqual(pid, os.getpid())
        self.assertEqual(started, subprocess.run(["ps", "-o", "lstart=", "-p", str(os.getpid())],
                                                 capture_output=True, text=True).stdout.strip())

    def test_hook_commands_bind_by_the_session_file_alone(self):
        # At SessionEnd the mapping is already ended, and the CLI refuses a
        # CODEX_SESSION_ID with no live mapping.
        with patch.dict(os.environ, {"CODEX_SESSION_ID": str(uuid.uuid4())}):
            env = hook.command_env("/private/session.json")
        self.assertNotIn("CODEX_SESSION_ID", env)
        self.assertEqual(env["COWCHAT_SESSION_FILE"], "/private/session.json")

    def test_a_shell_left_behind_by_codex_is_not_its_parent(self):
        with patch.object(hook, "process_info", return_value=(1, "sh", "then")):
            with self.assertRaises(ValueError):
                hook.parent_process()

    def test_mappings_unused_for_thirty_days_are_removed_unless_listening(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            old = time.time() - 31 * 24 * 3600
            for name in ("idle", "listening", "recent"):
                for suffix in (".json", ".lock", ".log", ".cursor.json"):
                    (directory / f"{name}{suffix}").write_text("{}")
                if name != "recent":
                    os.utime(directory / f"{name}.json", (old, old))
            holder = os.open(directory / "listening.lock", os.O_WRONLY)
            fcntl.flock(holder, fcntl.LOCK_EX)
            hook.prune(directory, directory / "recent.json")
            os.close(holder)
            self.assertEqual(sorted(path.name for path in directory.iterdir()), sorted(
                f"{name}{suffix}" for name in ("listening", "recent")
                for suffix in (".json", ".lock", ".log", ".cursor.json")))

    def test_only_a_refused_restart_mints_a_new_identity(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            payload = {"session_id": str(uuid.uuid4()), "cwd": root}
            session_file = home / ".cowchat/sessions/private.json"
            calls = []
            restart_error = []

            def fake_run(args, session_file_arg=None):
                calls.append(args[args.index("--id") + 1])
                if session_file_arg:
                    raise subprocess.CalledProcessError(1, args, "", "session heartbeat failed: 401 Unauthorized")
                if restart_error and calls.count(calls[-1]) > 1:
                    raise subprocess.CalledProcessError(1, args, "", restart_error[0])
                return subprocess.CompletedProcess(args, 0, json.dumps({
                    "room_id": "room-1", "room_name": "test-room", "session_file": str(session_file),
                }), "")

            def start():
                with installed_hook(home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "start_listener"), \
                        patch("sys.stdout", new_callable=io.StringIO):
                    hook.hook_main("start", payload)

            start()
            session_file.parent.mkdir()
            session_file.write_text("private")
            os.chmod(session_file, 0o600)
            first = calls[0]
            restart_error.append("session creation failed: 503 Service Unavailable")
            with self.assertRaises(subprocess.CalledProcessError):
                start()
            self.assertEqual(calls, [first] * 3)
            # Any other 400, such as the server's active-session limit, may clear
            # up, so the identity stays.
            restart_error[0] = "session creation failed: 400 Bad Request"
            with self.assertRaises(subprocess.CalledProcessError):
                start()
            self.assertEqual(calls, [first] * 5)
            restart_error[0] = "session creation failed: 409 Conflict"
            start()
            self.assertEqual(calls[5:7], [first, first])
            self.assertNotEqual(calls[7], first)

    def test_a_restart_refused_after_key_rotation_mints_a_new_identity(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root)
            (home / ".cowchat").mkdir()
            (home / ".cowchat/hosted-bot.json").write_text(json.dumps({"url": "wss://chat.example/ws"}))
            payload = {"session_id": str(uuid.uuid4()), "cwd": root}
            session_file = home / ".cowchat/sessions/private.json"
            calls = []
            rotated = []

            def fake_run(args, session_file_arg=None):
                calls.append(args[args.index("--id") + 1])
                if session_file_arg:
                    raise subprocess.CalledProcessError(1, args, "", "session heartbeat failed: 401 Unauthorized")
                # After rotation the new key cannot restart what the old key minted.
                if rotated and calls[-1] == rotated[0]:
                    raise subprocess.CalledProcessError(1, args, "", "session creation failed: 409 Conflict")
                return subprocess.CompletedProcess(args, 0, json.dumps({
                    "room_id": "room-1", "room_name": "test-room", "session_file": str(session_file),
                }), "")

            def start():
                with installed_hook(home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "start_listener"), \
                        patch("sys.stdout", new_callable=io.StringIO):
                    hook.hook_main("start", payload)

            start()
            session_file.parent.mkdir()
            session_file.write_text("private")
            os.chmod(session_file, 0o600)
            rotated.append(calls[0])
            start()
            self.assertEqual(calls[1:3], [calls[0], calls[0]])
            self.assertNotEqual(calls[3], calls[0])
            record = json.loads(next((home / ".cowchat/codex-sessions").glob("*.json")).read_text())
            self.assertEqual(record["id"], calls[3])


if __name__ == "__main__":
    unittest.main()
