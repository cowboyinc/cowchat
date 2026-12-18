#!/usr/bin/env python3
"""Check the live Codex setup with temporary homes and no running Codex or Cowchat processes."""

import importlib.util
import io
import json
import os
from pathlib import Path
import shlex
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("mac_live", Path(__file__).with_name("mac-live.py"))
live = importlib.util.module_from_spec(spec)
spec.loader.exec_module(live)


class CodexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        run = root / "branch's live setup"
        self.personal_home = root / "person"
        self.personal_pid = self.personal_home / ".codex" / live.DAEMON_PID
        self.personal_pid.parent.mkdir(parents=True)
        # Codex 0.177 writes its daemon record as JSON.
        self.personal_pid.write_text('{"pid":101,"processStartTime":"Sun Dec 13 10:06:54 2026"}')
        self.test_pid = run / "codex" / live.DAEMON_PID
        self.processes = {101: "first", 202: "second"}
        for context in (
            patch.dict(os.environ, {"HOME": str(self.personal_home), "CODEX_HOME": "elsewhere",
                                    "COWCHAT_HOME": "elsewhere", "ORCA_TERMINAL_HANDLE": "terminal"}),
            patch.multiple(live, RUN=run, APP_HOME=run / "app", COWCHAT_HOME=run / "app/.cowchat",
                           CODEX_HOME=run / "codex", CLI_FOLDER=run / "cli", SESSIONS=run / "sessions",
                           BRIDGE=root / "cowchat-codex"),
            patch.multiple(live.screens, RUN=run, STATE=run / "state.json", CLI=root / "cowchat",
                           SECRET=run / "acct/.cowchat/debug-oauth-secret", start_time=self.processes.get),
            patch.object(live, "log"),
        ):
            context.start()
            self.addCleanup(context.stop)
        self.state = {"account_port": live.screens.free_port(live.FIRST_PORT, set()), "seeded": True,
                      "rooms": {live.ROOM: "room"}}
        self.state["local_port"] = live.screens.free_port(self.state["account_port"] + 1, {self.state["account_port"]})
        self.personal = live.prepare_codex_home()
        live.screens.private_write(live.COWCHAT_HOME / "hosted-bot.json",
                                   json.dumps({"url": live.screens.account_url(self.state)}))
        self.calls = []

    def fake_run(self, command, env):
        self.calls.append(command)
        self.assertEqual(env["HOME"], str(live.RUN / "app"))
        self.assertEqual(env["COWCHAT_HOME"], str(live.RUN / "app/.cowchat"))
        self.assertEqual(env["CODEX_HOME"], str(live.RUN / "codex"))
        self.assertEqual(env["PATH"].split(":")[0], str(live.CLI_FOLDER))
        self.assertFalse(any(name.startswith("ORCA_") for name in env))
        if command[-1] == "start":
            self.test_pid.parent.mkdir()
            self.test_pid.write_text("202\n")
        if command[-1] == "stop":
            self.test_pid.unlink()

    def test_codex_uses_the_session_repo_and_only_the_test_homes(self):
        live.prepare_sessions(codex=True)
        self.assertTrue((live.SESSIONS / "codex/.git").is_dir())
        self.assertEqual((live.CLI_FOLDER / "cowchat").readlink(), live.screens.CLI)
        with patch.object(live.screens, "run", side_effect=self.fake_run):
            live.start_codex(self.state, self.personal)
            saved = live.screens.load_state()
            with patch("sys.stdout", new_callable=io.StringIO) as output:
                live.print_commands(saved)
            live.stop_codex(saved)
        self.assertEqual(self.calls, [[live.BRIDGE, "install"], ["codex", "app-server", "daemon", "start"],
                                      [live.BRIDGE, "trust"], ["codex", "app-server", "daemon", "stop"]])
        self.assertNotIn("codex", live.screens.load_state())
        rules = (live.CODEX_HOME / "rules/cowchat-live.rules").read_text()
        self.assertEqual(rules, f'prefix_rule(pattern = [{json.dumps(str(live.CLI_FOLDER / "cowchat"))}, '
                                '"session", ["read", "reply"]], decision = "allow")\n')
        for login in (True, False):
            command = live.codex_command(login=login)
            self.assertIn(command, output.getvalue())
            args = shlex.split(command)
            if not login:
                self.assertEqual(args[:3], ["cd", str(live.SESSIONS / "codex"), "&&"])
                args = args[3:]
            self.assertEqual(args[:4], [f"HOME={live.APP_HOME}", f"CODEX_HOME={live.CODEX_HOME}",
                                        f"COWCHAT_HOME={live.COWCHAT_HOME}", f"PATH={live.CLI_FOLDER}:$PATH"])
            self.assertEqual(args[4:], ["codex", "login"] if login else ["codex"])

    def test_stop_refuses_a_different_process_even_with_the_same_pid(self):
        with patch.object(live.screens, "run", side_effect=self.fake_run):
            live.start_codex(self.state, self.personal)
            self.processes[202] = "reused"
            with self.assertRaises(SystemExit):
                live.stop_codex(self.state)
            self.test_pid.write_text("101\n")
            with self.assertRaises(SystemExit):
                live.stop_codex(self.state)
        self.assertNotIn(["codex", "app-server", "daemon", "stop"], self.calls)

    def test_a_failed_trust_still_leaves_the_test_daemon_for_stop(self):
        def fail_trust(command, env):
            self.fake_run(command, env)
            if command[-1] == "trust":
                raise SystemExit("trust failed")

        with patch.object(live.screens, "run", side_effect=fail_trust):
            with self.assertRaisesRegex(SystemExit, "trust failed"):
                live.start_codex(self.state, self.personal)
            live.stop_codex(live.screens.load_state())
        self.assertEqual(self.calls[-1], ["codex", "app-server", "daemon", "stop"])

    def test_a_login_before_first_start_is_preserved(self):
        (live.RUN / live.screens.MARKER).unlink()
        login = live.CODEX_HOME / "auth.json"
        login.write_text("test login")
        live.prepare_codex_home()
        self.assertTrue((live.RUN / live.screens.MARKER).is_file())
        self.assertEqual(login.read_text(), "test login")

    def test_setup_checks_an_existing_daemon_and_requires_a_clean_cowchat_home(self):
        for name in ("codex-hook", "codex-sessions"):
            folder = self.personal_home / ".cowchat" / name
            folder.mkdir(parents=True)
            with self.assertRaisesRegex(SystemExit, name):
                live.check_codex_homes()
            folder.rmdir()
        self.personal_pid.write_text("202")
        with self.assertRaises(SystemExit):
            live.check_codex_homes(self.personal)
        self.processes.clear()
        self.assertIsNone(live.check_codex_homes())

    def test_every_test_home_file_must_have_a_single_name_and_no_links(self):
        outside = self.personal_home / "outside"
        outside.write_text("private")
        for relative in ("app/.cowchat/device.key", "app/.cowchat/debug-credentials.json",
                         "app/.cowchat/codex-hook/trusted.json", "app/.cowchat/app-cli-binary",
                         "app/.claude/plugins/installed_plugins.json", "app/.local/bin/claude",
                         "chad/.cowchat/device.key", "acct/.cowchat/debug-oauth-secret",
                         "codex/auth.json", "codex/config.toml", "codex/hooks.json",
                         "codex/rules/cowchat-live.rules", "codex/app-server-daemon/daemon.pid",
                         "state.json", "state.tmp", "logs/app.log", "sessions/codex/.git/config"):
            path = live.RUN / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            for kind in ("symlink", "hardlink"):
                with self.subTest(path=relative, kind=kind):
                    if kind == "symlink":
                        path.symlink_to(outside)
                    else:
                        os.link(outside, path)
                    try:
                        with self.assertRaisesRegex(SystemExit, "link"):
                            live.check_codex_homes()
                    finally:
                        path.unlink()
        self.assertEqual(outside.read_text(), "private")

    def test_codex_socket_links_in_the_daemon_folder_are_allowed_but_the_folder_itself_is_not_a_link(self):
        folder = live.CODEX_HOME / live.DAEMON_PID.parent
        folder.mkdir()
        # Codex 0.177 links daemon-updater.sock to a socket under /private/tmp.
        (folder / "daemon-updater.sock").symlink_to(self.personal_home / "socket")
        live.check_codex_homes()
        (folder / "daemon-updater.sock").unlink()
        folder.rmdir()
        folder.symlink_to(self.personal_home / ".codex" / live.DAEMON_PID.parent)
        with self.assertRaisesRegex(SystemExit, "link"):
            live.check_codex_homes()

    def test_first_login_cannot_claim_the_run_with_a_hard_link(self):
        marker = live.RUN / live.screens.MARKER
        marker.unlink()
        login = self.personal_home / ".codex/auth.json"
        login.write_text("only a fixture")
        os.link(login, live.CODEX_HOME / "auth.json")
        with self.assertRaisesRegex(SystemExit, "link"):
            live.prepare_codex_home()
        self.assertFalse(marker.exists())

    def test_stop_checks_state_before_trusting_process_records(self):
        state = self.personal_home / "state"
        state.write_text("{}")
        live.screens.STATE.symlink_to(state)
        with self.assertRaisesRegex(SystemExit, "link"):
            live.stop(None)

    def test_stop_reports_a_restarted_personal_daemon_and_stops_only_the_test_processes(self):
        with patch.object(live.screens, "run", side_effect=self.fake_run), \
                patch.object(live.screens, "stop_process") as stop:
            live.start_codex(self.state, self.personal)
            self.personal_pid.write_text("303")
            self.processes[303] = "restarted"
            live.stop(None)
            self.assertEqual(self.calls[-1], ["codex", "app-server", "daemon", "stop"])
            self.assertEqual([c.args[1] for c in stop.call_args_list], ["app", "heartbeat", "account", "local"])
        self.assertTrue(any("changed" in c.args[0] for c in live.log.call_args_list))
        self.assertEqual(self.personal_pid.read_text(), "303")
        self.assertNotIn("codex", live.screens.load_state())

    def test_start_records_an_absent_personal_daemon_and_still_starts_the_test_daemon(self):
        self.personal_pid.unlink()
        self.state["sessions"] = {}
        self.state["procs"] = {name: {"pid": 300 + i} for i, name in enumerate(("account", "local"))}
        live.screens.save_state(self.state)
        for binary in (live.BRIDGE, live.screens.CLI):
            binary.touch()
        with patch.multiple(live.screens, APP=live.BRIDGE, SERVER=live.BRIDGE), \
                patch.object(live.screens, "started", return_value=True), \
                patch.object(live, "prepare_sessions"), patch.object(live, "print_commands"), \
                patch.object(live.screens, "run", side_effect=self.fake_run):
            live.start(SimpleNamespace(build=False, app=False, codex=True))
            state = live.screens.load_state()
            self.assertIsNone(state["codex"]["personal"])
            self.assertEqual(state["codex"]["test"]["pid"], 202)
            live.stop_codex(state)
        self.assertEqual(self.calls[-1], ["codex", "app-server", "daemon", "stop"])

    def test_a_link_to_the_persons_codex_is_refused(self):
        live.CODEX_HOME.rmdir()
        live.CODEX_HOME.symlink_to(self.personal_home / ".codex")
        with self.assertRaises(SystemExit):
            live.check_codex_homes()

    def test_saved_server_address_must_match_the_app(self):
        (live.COWCHAT_HOME / "hosted-bot.json").write_text('{"url":"wss://chat.example/ws"}')
        with patch.object(live.screens, "run") as run, self.assertRaises(SystemExit):
            live.start_codex(self.state, self.personal)
        run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
