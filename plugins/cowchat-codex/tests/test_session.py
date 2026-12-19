import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid


SCRIPT = Path(__file__).resolve().parents[1] / "hooks" / "session.py"
spec = importlib.util.spec_from_file_location("cowchat_codex_hook", SCRIPT)
hook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook)
# A test run started from a live session's COWCHAT_HOME would use its files.
os.environ.pop("COWCHAT_HOME", None)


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

                with patch.object(hook.Path, "home", return_value=home), \
                        patch.object(hook, "run", side_effect=fake_run), \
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

            with patch.object(hook.Path, "home", return_value=home), patch.object(hook, "run", side_effect=fake_run), patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO) as output:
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
            with patch.object(hook.Path, "home", return_value=home), patch.object(hook, "run", side_effect=fake_run), patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO):
                hook.hook_main("start", payload)
            self.assertEqual(calls[1][1], record["session_file"])
            self.assertEqual(calls[1][0][calls[1][0].index("--id") + 1], record["id"])
            detached = []
            with patch.object(hook.Path, "home", return_value=home), \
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
            with patch.object(hook.Path, "home", return_value=home), patch.object(hook, "run", side_effect=fake_run), patch.object(hook, "start_listener"), patch("sys.stdout", new_callable=io.StringIO):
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
        with patch.dict(os.environ, {**environment, **variables}, clear=True), \
                patch.object(hook.Path, "home", return_value=home), \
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
            with patch.object(hook.Path, "home", return_value=home), patch.object(hook, "detach"):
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
                with patch.object(hook.Path, "home", return_value=home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "detach"), \
                        patch.object(hook, "start_listener"), \
                        patch.object(hook, "parent_process", return_value=(1, "now")), \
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
            began = time.time()
            subprocess.run([sys.executable, str(SCRIPT)], text=True, env=env, check=True, capture_output=True,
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
                with patch.object(hook.Path, "home", return_value=home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "start_listener"), \
                        patch.object(hook, "parent_process", return_value=(1, "now")), \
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
                with patch.object(hook.Path, "home", return_value=home), \
                        patch.object(hook, "run", side_effect=fake_run), \
                        patch.object(hook, "start_listener"), \
                        patch.object(hook, "parent_process", return_value=(1, "now")), \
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
