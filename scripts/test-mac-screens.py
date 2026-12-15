#!/usr/bin/env python3
"""Tests for the parts of scripts/mac-screens.py that guard the person's files and processes (the folders it may use
and delete, and the processes it may signal), its stand-in for cowchat-codex, and scripts/mac-screens-compare.py.
They need no servers and no app."""
import base64
import importlib.util
import json
import os
import socket
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("mac_screens", Path(__file__).with_name("mac-screens.py"))
screens = importlib.util.module_from_spec(spec)
spec.loader.exec_module(screens)
spec = importlib.util.spec_from_file_location("mac_screens_compare",
                                              Path(__file__).with_name("mac-screens-compare.py"))
compare = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = compare  # its dataclasses look their module up by name
spec.loader.exec_module(compare)


class FolderTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        (root / "target").mkdir()
        folders = patch.multiple(screens, ROOT=root, TARGET=root / "target")
        folders.start()
        self.addCleanup(folders.stop)

    def test_only_folders_strictly_inside_target_are_taken(self):
        for value in ["", "   ", ".", "..", "target", "target/", "/tmp/elsewhere", "target/../..",
                      "target/../scripts", str(Path.home())]:
            with self.assertRaises(SystemExit, msg=repr(value)):
                screens.folder_in_target(value, "MAC_SCREENS_OUT")
        with self.assertRaises(SystemExit):
            screens.folder_in_target(None, "MAC_SCREENS_OUT")
        self.assertEqual(screens.folder_in_target("target/mac-screens-check", "MAC_SCREENS_OUT"),
                         screens.TARGET / "mac-screens-check")
        self.assertEqual(screens.folder_in_target(str(screens.TARGET / "msx"), "MAC_SCREENS_RUN"),
                         screens.TARGET / "msx")

    def test_a_link_out_of_target_is_refused(self):
        with tempfile.TemporaryDirectory() as elsewhere:
            link = screens.TARGET / f"link-{uuid.uuid4().hex}"
            link.symlink_to(elsewhere)
            try:
                with self.assertRaises(SystemExit):
                    screens.folder_in_target(str(link), "MAC_SCREENS_RUN")
            finally:
                link.unlink()

    def test_it_deletes_only_inside_its_own_marked_folders(self):
        root = screens.TARGET / f"test-mac-screens-{uuid.uuid4().hex}"
        # A folder with files the script didn't make is neither taken on nor deleted.
        (root / "someone").mkdir(parents=True)
        (root / "someone" / "notes.txt").write_text("keep")
        with self.assertRaises(SystemExit):
            screens.own_folder(root / "someone")
        with self.assertRaises(SystemExit):
            screens.remove(root / "someone", root / "someone")
        self.assertTrue((root / "someone" / "notes.txt").exists())

        # Its own folder: a subfolder goes, a path outside it is refused.
        run = root / "run"
        screens.own_folder(run)
        (run / "logs").mkdir()
        (run / "logs" / "app.log").write_text("log")
        screens.remove(run / "logs", run)
        self.assertFalse((run / "logs").exists())
        with self.assertRaises(SystemExit):
            screens.remove(root / "someone", run)
        with self.assertRaises(SystemExit):
            screens.remove(run / ".." / "someone", run)

        # A link inside it that leads out of target/ is refused, and what it leads to stays.
        with tempfile.TemporaryDirectory() as elsewhere:
            (Path(elsewhere) / "real.txt").write_text("keep")
            (run / "acct").symlink_to(elsewhere)
            with self.assertRaises(SystemExit):
                screens.remove(run / "acct", run)
            self.assertTrue((Path(elsewhere) / "real.txt").exists())


class ProcessTests(unittest.TestCase):
    def setUp(self):
        self.state_file = screens.STATE
        screens.STATE = Path(tempfile.mkdtemp()) / "state.json"
        self.child = subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE, env=screens.child_env())

    def tearDown(self):
        self.child.stdin.close()
        self.child.kill()
        self.child.wait()
        screens.STATE.unlink(missing_ok=True)
        screens.STATE.parent.rmdir()
        screens.STATE = self.state_file

    def test_a_process_is_its_own_only_with_the_same_path_and_start_time(self):
        state = {}
        screens.remember(state, "app", self.child, "/bin/cat")
        self.assertEqual(screens.started(state, "app"), self.child.pid)

        state["procs"]["app"]["started"] = "Thu Jan  1 00:00:00 1970"
        self.assertIsNone(screens.started(state, "app"))
        self.assertNotIn("app", state["procs"])

        screens.remember(state, "app", self.child, "/Users/someone/CowchatMac")
        self.assertIsNone(screens.started(state, "app"))

    def test_a_reused_id_is_never_signalled(self):
        state = {}
        screens.remember(state, "account", self.child, "/bin/cat")
        state["procs"]["account"]["started"] = "Thu Jan  1 00:00:00 1970"
        screens.stop_process(state, "account")
        self.assertIsNone(self.child.poll(), "a process the script did not start was signalled")
        state = {"procs": {"heartbeat": {"pid": self.child.pid, "exe": "heartbeat",
                                         "started": screens.start_time(self.child.pid)}}}
        screens.stop_process(state, "heartbeat")
        self.assertIsNone(self.child.poll(), "a process that is not the heartbeat was signalled")

    def test_its_own_process_is_stopped(self):
        state = {}
        screens.remember(state, "app", self.child, "/bin/cat")
        screens.stop_process(state, "app")
        self.assertIsNotNone(self.child.wait(timeout=5))


class CodexStandInTests(unittest.TestCase):
    """The stand-in for cowchat-codex answers Connect's three steps and the app's state check as the real bridge does
    when Codex's app-server answers: `trust --check` exits 1 until `trust` has run and 0 after."""

    def test_trust_check_follows_trust(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            bridge = home / "cowchat-codex"
            bridge.write_text(screens.STUB_BRIDGE)
            bridge.chmod(0o700)

            def bridge_says(*args) -> int:
                return subprocess.run([str(bridge), *args], env={"HOME": str(home), "PATH": "/usr/bin:/bin"}).returncode

            self.assertEqual(bridge_says("trust", "--check"), 1)
            self.assertEqual(bridge_says("install"), 0)
            hooks = json.loads((home / ".codex" / "hooks.json").read_text())["hooks"]
            self.assertEqual(sorted(hooks), sorted(screens.CODEX_HOOK_EVENTS))
            self.assertEqual(hooks["Stop"][0]["hooks"][0]["command"],
                             f"python3 '{home}/.cowchat/codex-hook/session.py'")
            self.assertEqual(bridge_says("trust", "--check"), 1, "installed but not yet trusted")

            self.assertEqual(bridge_says("trust"), 0)
            record = home / ".cowchat" / "codex-hook" / "trusted.json"
            self.assertEqual({hook["event"] for hook in json.loads(record.read_text())["hooks"]},
                             set(screens.CODEX_HOOK_EVENTS))
            self.assertEqual(record.stat().st_mode & 0o777, 0o600)
            self.assertEqual(bridge_says("trust", "--check"), 0)


class SeedTests(unittest.TestCase):
    """The seed's session record, which gives a session room Open in Orca, and the Inbox item the run marks unread
    again after its selected capture."""

    def test_the_session_record_is_one_the_app_reads(self):
        run = screens.RUN
        with tempfile.TemporaryDirectory() as folder:
            screens.RUN = Path(folder)
            try:
                claude = screens.write_terminal_record(
                    {"id": "session:1", "room_id": "room-1", "harness": "claude"}, screens.ORCA_HANDLE)
                codex = screens.write_terminal_record(
                    {"id": "session:2", "room_id": "room-2", "harness": "codex"}, screens.ORCA_HANDLE)
            finally:
                screens.RUN = run
            records = Path(folder) / "app" / ".cowchat"
            self.assertEqual(claude.parent, records / "claude-sessions")
            self.assertEqual(codex.parent, records / "codex-sessions")
            for path in (claude, codex):
                self.assertTrue(path.name.endswith(".json") and not path.name.startswith("."), path.name)
                self.assertFalse(path.is_symlink())
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
            record = json.loads(claude.read_text())
            self.assertEqual(record["id"], "session:1")
            self.assertIs(record["ended"], False)
            self.assertNotIn("session_file", record, "the app never opens it, so the record names none")
            # Orca's form, which the app checks (SessionTerminal.swift, isOrcaHandle).
            self.assertRegex(record["terminal"]["orca_handle"], r"^term_[A-Za-z0-9-]+$")

    def test_the_item_marked_unread_is_the_one_the_screen_selects(self):
        items = [
            {"id": "invitation.1", "kind": "invitation", "room_name": "mac-launch", "at": "2026-12-08T10:09:00Z"},
            {"id": "message.a", "kind": "mention", "room_name": "mac-launch", "at": "2026-12-08T09:20:00Z"},
            {"id": "message.b", "kind": "mention", "room_name": "mac-launch", "at": "2026-12-08T10:00:00Z"},
            {"id": "message.c", "kind": "marked", "room_name": "inbox-badges", "at": "2026-12-08T10:05:00Z"},
        ]
        self.assertEqual(screens.newest_message_item(items, "mac-launch"), "message.b")
        self.assertIsNone(screens.newest_message_item(items, "pricing-page"), "an invitation is never marked")


class CaptureTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        locations = patch.multiple(screens, RUN=self.root, OUT=self.root, STATE=self.root / "state.json",
                                   SECRET=self.root / "secret", made_from=lambda: "test")
        locations.start()
        self.addCleanup(locations.stop)
        screens.own_folder(self.root)
        screens.SECRET.write_text("test")

    def test_the_app_and_child_processes_drop_inherited_bindings(self):
        inherited = {"ORCA_HANDLE": "term_old", "ORCA_MORE": "x", "COWCHAT_SESSION_FILE": "old",
                     "CODEX_HOME": "old", "CLAUDE_CONFIG_DIR": "old"}
        with patch.dict(os.environ, inherited):
            env = screens.app_env({"account_port": 19231, "local_port": 19232})
            for name in inherited:
                self.assertNotIn(name, env)
                self.assertNotIn(name, screens.child_env())
        self.assertEqual(env["HOME"], str(self.root / "app"))
        self.assertEqual(env["COWCHAT_DEBUG_SERVER"], "ws://127.0.0.1:19231/ws")

    def test_the_build_uses_cargo_on_path(self):
        with patch.object(screens.shutil, "which", return_value="/tools/cargo") as which, \
                patch.object(screens, "run") as run:
            screens.phase_build({})
        which.assert_called_once_with("cargo")
        self.assertEqual(run.call_args_list[0].args[0][0], "/tools/cargo")

    def test_capture_and_manifest_read_the_whole_number(self):
        for prefix in ("1", "99", "100", "1001"):
            name = prefix + "-wake-people.png"
            path = self.root / name
            path.touch()
            state = {"captures": [{"file": name, "how": "test", "shows": "people"}]}
            self.assertTrue(screens.captured(state, "wake-people"))
            self.assertFalse(screens.captured(state, "wake-people-narrow"))
            screens.write_manifest(state)
            self.assertEqual(compare.captures(self.root)["wake-people"], path)
            self.assertEqual(compare.manifest_notes(self.root)["wake-people"],
                             ["Expected: " + screens.EXPECTED["wake-people"]])
            path.unlink()
            tour = self.root / (prefix + "-scene-wake-people.png")
            tour.touch()
            self.assertEqual(compare.tour_images(self.root), {"wake-people": tour})
            tour.unlink()

    def test_wake_peer_has_a_long_session_beside_the_short_name_used_in_people(self):
        state = {"sessions": {}, "rooms": {"mac-launch": "launch", "pricing-page": "pricing", "Cowboy": "team"}}
        names = {}
        admitted = []

        def social(state, key, method, path, body):
            if path == "sessions":
                names[body["id"]] = body["name"]
                return {"session_token": "token"}
            if path == "rooms/launch/agents" and key == "ryan":
                admitted.extend(names[agent_id] for agent_id in body["agent_ids"])
            return {}

        with patch.multiple(screens, JOIN_USERS={}, social=social, feed_account=lambda state, login: (login, {}, login)):
            screens.seed_feed(state)
        self.assertIn("sidebar-search", admitted)
        self.assertEqual([name for name in admitted if len(name) >= 30], ["sidebar-search-keyboard-shortcuts"])

    def test_feed_seeds_a_team_and_own_sessions_with_unsupported_wake_choices(self):
        state = {"sessions": {}, "rooms": {"mac-launch": "launch", "pricing-page": "pricing"}}
        calls = []
        created = {}

        def social(state, key, method, path, body=None):
            calls.append((key, method, path, body))
            if path == "sessions":
                created[body["name"]] = body
                return {"session_token": body["name"] + "-token"}
            if path == "rooms":
                return {"room_id": "team"}
            if path == "rooms/team/invitations":
                return {"id": "invitation"}
            return {}

        accounts = {"chad": {"id": "chad-id"}, "ryan": {"id": "ryan-id"}, "cal": {"id": "cal-id"}}
        with patch.multiple(screens, JOIN_USERS={}, social=social,
                            feed_account=lambda state, login: (login, accounts[login], login)):
            screens.seed_feed(state)
        self.assertEqual(state["rooms"]["Cowboy"], "team")
        self.assertIn(("chad", "POST", "rooms", {"name": "Cowboy", "kind": "team"}), calls)
        self.assertIn(("chad", "POST", "rooms/team/invitations", {"friend_id": "ryan-id", "proposed_agent_ids": []}),
                      calls)
        self.assertIn(("ryan", "POST", "room-invitations/invitation/accept", {"agent_ids": []}), calls)
        self.assertEqual([key for key, method, path, body in calls if path == "team/sharing"], ["chad", "ryan"])
        admitted = next(body["agent_ids"] for key, method, path, body in calls
                        if key == "chad" and path == "rooms/launch/agents")
        tokens = json.loads((self.root / "feed" / "heartbeats.json").read_text())
        for name, harness in (("changelog", "claude"), ("fix-reconnect", "codex")):
            session = created[name]
            self.assertIn(("chad", "POST", "sessions", session), calls)
            self.assertEqual((session["harness"], session["wake"]), (harness, {"mode": "all"}))
            self.assertIn(session["id"], admitted)
            self.assertEqual(tokens[session["id"]], [name + "-token", False])
        self.assertEqual(tokens[created["inbox-badges"]["id"]], ["inbox-badges-token", True])
        train = [created[name] for name in ("release-train", "release-train-docs", "release-train-tests")]
        self.assertEqual({body["branch"] for body in train}, {"chad/release-train"}, "One Team row")
        self.assertEqual([(body["harness"], body["wake"]["mode"]) for body in train],
                         [("claude", "all"), ("claude", "mentions"), ("codex", "mentions")])
        self.assertTrue(all(tokens[body["id"]][1] for body in train))
        # tokens-sync's record names an Orca terminal in the home the feed's captures run in, so its room's header
        # shows Open in Orca beside the pop-up.
        records = list((self.root / "feed" / "chad" / ".cowchat" / "claude-sessions").glob("*.json"))
        self.assertEqual([json.loads(path.read_text())["id"] for path in records], [created["tokens-sync"]["id"]])
        self.assertEqual(created["tokens-sync"]["harness"], "claude")
        self.assertEqual(json.loads(records[0].read_text())["terminal"], {"orca_handle": screens.ORCA_HANDLE})

    def test_feed_keeps_admitted_sessions_connected_until_the_last_capture(self):
        account = self.root / "acct" / ".cowchat"
        account.mkdir(parents=True)
        tokens = {"session:live": ["live-token", False], "session:ended": ["old-token", True]}
        screens.private_write(self.root / "feed" / "heartbeats.json", json.dumps(tokens))
        with closing(sqlite3.connect(account / "cowchat.db")) as db:
            db.executescript("""
                CREATE TABLE social_sessions(id, name, harness, folder, branch, room_id, ended_at);
                CREATE TABLE social_admissions(agent_id, room_id);
                INSERT INTO social_sessions VALUES
                    ('session:live', 'fix', 'codex', 'repo', 'chad/fix', 'own', NULL),
                    ('session:ended', 'old', 'codex', 'repo', 'old', 'old', 1),
                    ('other', 'other', 'claude', 'repo', 'other', 'other', NULL);
                INSERT INTO social_admissions VALUES
                    ('session:live', 'own'), ('session:live', 'shared'), ('session:live', 'second'),
                    ('session:ended', 'shared'), ('other', 'shared');
            """)

        def serve(listener):
            requests = []
            connection, _ = listener.accept()
            connection.settimeout(5)
            with connection, connection.makefile("rwb") as stream:
                for line in stream:
                    frame = json.loads(line)
                    requests.append(frame)
                    stream.write(b'{"type":"agent_joined","payload":{}}\n')
                    reply = {"reply_to": frame["id"], "type": "pong" if frame["type"] == "ping" else "ok"}
                    stream.write((json.dumps(reply) + "\n").encode())
                    stream.flush()
            return requests

        state = {"account_port": 19231, "feed": {"ready": True}, "captures": []}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener, ThreadPoolExecutor() as pool:
            listener.settimeout(5)
            listener.bind(str(account / "cowchat.sock"))
            listener.listen()
            requests = pool.submit(serve, listener)
            with patch.multiple(screens, FEED={"wake-people:mac-launch": ""}, run=lambda *args: None,
                                quit_app=lambda state: None, launch=lambda *args, **kwargs: None,
                                capture=lambda *args, **kwargs: None, feed_heartbeats=lambda state: None, started=lambda *args: 1):
                screens.phase_feed(state)
            frames = requests.result(timeout=5)
        self.assertEqual([frame["type"] for frame in frames], ["register", "join_room", "join_room", "ping", "ping", "ping"])
        registration = frames[0]["payload"]
        self.assertEqual(registration["agent_id"], "session:live")
        self.assertEqual(registration["key"], "live-token")
        prefix, metadata = registration["capabilities"][0].split(":", 1)
        self.assertEqual(prefix, "cowchat.session.v1")
        self.assertEqual(json.loads(metadata), {"harness": "codex", "folder": "repo", "branch": "chad/fix"})
        self.assertEqual({frame["payload"]["room_id"] for frame in frames[1:3]}, {"shared", "second"})

    def test_wake_scenes_restore_the_owners_choices_including_codex_on_team(self):
        saved = {"deviceKey": "test-owner", "account": {"id": "chad"}}
        path = screens.feed_home("wake-mentions:inbox-badges") / ".cowchat" / "debug-credentials.json"
        screens.private_write(path, json.dumps({
            "inc.cowboy.cowchat.credentials/cowchat-social-session-v1":
                base64.b64encode(json.dumps(saved).encode()).decode()
        }))
        updates = []

        def social(state, key, method, route, body=None):
            self.assertEqual(key, "test-owner")
            if method == "GET" and route == "rooms":
                return {"rooms": [{"owner_id": owner, "name": name, "room_id": owner + name,
                                   "session": {"agent_id": owner + "-" + name}}
                                  for owner in ("ryan", "chad")
                                  for name in ("inbox-badges", "changelog", "release-train-tests")]}
            self.assertEqual(method, "PUT")
            updates.append((route, body))

        with patch.object(screens, "social", social):
            with ExitStack() as stack:
                screens.restore_wake_choice({}, stack)
                self.assertEqual(updates, [], "The scenes pick their own choices through the app")
            self.assertEqual(sorted(updates, key=lambda update: update[0]),
                             [("sessions/chad-changelog/wake", {"mode": "all"}),
                              ("sessions/chad-inbox-badges/wake", {"mode": "roundup", "roundup_minutes": 60}),
                              ("sessions/chad-release-train-tests/wake", {"mode": "mentions"})])

    def test_the_wake_scenes_put_inbox_badges_first_in_the_sidebar(self):
        saved = {"deviceKey": "test-owner", "account": {"id": "chad"}}
        path = screens.feed_home("wake-mentions:inbox-badges") / ".cowchat" / "debug-credentials.json"
        screens.private_write(path, json.dumps({
            "inc.cowboy.cowchat.credentials/cowchat-social-session-v1":
                base64.b64encode(json.dumps(saved).encode()).decode()
        }))
        screens.private_write(self.root / "feed" / "heartbeats.json", json.dumps({"chad-id": ["badges-token", True]}))
        posts = []

        def social(state, key, method, route, body=None):
            if method == "GET" and route == "rooms":
                return {"rooms": [{"owner_id": "chad", "name": "inbox-badges", "room_id": "badges-room",
                                   "session": {"agent_id": "chad-id"}}]}
            posts.append((key, method, route, body["room_id"]))

        with patch.object(screens, "social", social):
            screens.lift_inbox_badges({})
        self.assertEqual(posts, [("badges-token", "POST", "sessions/chad-id/messages", "badges-room")])

    def test_feed_resumes_each_appearance_and_size_without_repeating_entries(self):
        state = {"captures": [{"file": "98-inbox.png", "shows": "inbox", "how": "test"}],
                 "account_port": 19231, "local_port": 19232, "feed": {"ready": True}}
        (self.root / "98-inbox.png").touch()
        launches = []

        def window_tool(command, pid, path):
            self.assertEqual(command, "capture")
            Path(path).touch()
            return {"width": 2160, "height": 1480}

        def launch(state, target, size, appearance, wait):
            launches.append((target, size, appearance))

        with patch.multiple(screens, run=lambda *args: None, quit_app=lambda state: None, launch=launch,
                            feed_heartbeats=lambda state: None, connect_feed_sessions=lambda stack: [],
                            restore_wake_choice=lambda state, stack: None, lift_inbox_badges=lambda state: None,
                            started=lambda *args: 1, tool=window_tool,
                            log=lambda text: None):
            screens.phase_feed(state)
            self.assertEqual(len(launches), 72)
            self.assertEqual(len(screens.FEED), 24)
            for name in ("mentions", "roundup", "all", "error", "header", "sidebar-error"):
                self.assertIn(f"wake-{name}:inbox-badges", screens.FEED)
            for scene in ("wake-codex:fix-reconnect", "wake-paused:changelog", "wake-paused-pick:changelog",
                          "wake-team-error:team", "wake-team-partial:team", "wake-remove:mac-launch",
                          "wake-longest:mac-launch", "wake-orca:tokens-sync"):
                self.assertIn(scene, screens.FEED)
            for scene in screens.FEED:
                self.assertEqual([t[1:] for t in launches if t[0] == scene],
                                 [("1080x740", "light"), ("900x740", "light"), ("1080x740", "dark")])
            self.assertEqual(len({screens.app_env(state, target)["HOME"] for target in screens.FEED
                                  if target.startswith("join-")}), 4)
            launches.clear()
            self.assertTrue((self.root / "99-wake-people.png").exists())
            (self.root / "100-wake-people-narrow.png").unlink()
            screens.phase_feed(state)
            self.assertEqual(launches, [("wake-people:mac-launch", "900x740", "light")])
            launches.clear()
            (self.root / "101-dark-wake-people.png").unlink()
            screens.phase_feed(state)
            screens.phase_feed(state)
            self.assertEqual(launches, [("wake-people:mac-launch", "1080x740", "dark")])
            self.assertEqual(len(state["captures"]), 73)
            self.assertEqual(len(compare.captures(self.root)), 73)
            manifest = (self.root / "manifest.md").read_text()
            self.assertEqual(manifest.count("## 100-wake-people-narrow.png"), 1)
            self.assertEqual(manifest.count("## 101-dark-wake-people.png"), 1)
            self.assertIn("dark-join-complete", compare.manifest_notes(self.root))

    def test_the_wake_phase_captures_only_the_wake_scenes(self):
        state = {"captures": [], "account_port": 19231, "local_port": 19232, "feed": {"ready": True}}
        launches = []

        def window_tool(command, pid, path):
            Path(path).touch()
            return {"width": 2160, "height": 1480}

        with patch.multiple(screens, run=lambda *args: None, quit_app=lambda state: None,
                            launch=lambda state, target, size, appearance, wait: launches.append(target),
                            feed_heartbeats=lambda state: None, connect_feed_sessions=lambda stack: [],
                            restore_wake_choice=lambda state, stack: None, lift_inbox_badges=lambda state: None,
                            started=lambda *args: 1,
                            tool=window_tool, log=lambda text: None):
            screens.PHASES["wake"](state)
        self.assertEqual(len(launches), 48)
        self.assertTrue(all(target.startswith("wake-") for target in launches))
        self.assertEqual(launches[-3:], ["wake-orca:tokens-sync"] * 3, "Last, so the others keep their numbers")
        self.assertEqual(launches[:3], ["wake-people:mac-launch"] * 3)

    def test_a_black_capture_does_not_enter_the_manifest(self):
        state = {"captures": []}
        def locked_screen(command, pid, path):
            Path(path).touch()
            return {"black": True}

        with patch.object(screens, "app_pid", return_value=1), patch.object(screens, "tool", locked_screen):
            with self.assertRaisesRegex(SystemExit, "black"):
                screens.capture(state, "wake-people", "test", "test")
            self.assertEqual(state["captures"], [])
            state["captures"].append({"file": "103-wake-people.png"})
            with self.assertRaisesRegex(SystemExit, "black"):
                screens.capture(state, "wake-people", "test", "test")
            self.assertFalse(screens.captured(state, "wake-people"))
            self.assertFalse(list(self.root.glob("*.png")))


    def test_the_feed_takes_a_scaled_capture_again_and_lifts_inbox_badges_once(self):
        state = {"captures": [], "account_port": 19231, "local_port": 19232, "feed": {"ready": True}}
        widths = {"1080": [2160], "900": [1608, 1800]}
        lifts = []

        def window_tool(command, pid, path):
            Path(path).touch()
            size = "900" if "narrow" in path else "1080"
            found = widths[size]
            return {"width": found.pop(0) if len(found) > 1 else found[0], "height": 1480}

        with patch.multiple(screens, run=lambda *args: None, quit_app=lambda state: None,
                            launch=lambda state, target, size, appearance, wait: None, app_pid=lambda state: 1,
                            feed_heartbeats=lambda state: None, connect_feed_sessions=lambda stack: [],
                            restore_wake_choice=lambda state, stack: None,
                            lift_inbox_badges=lambda state: lifts.append(1), started=lambda *args: 1,
                            tool=window_tool, log=lambda text: None), \
                patch.object(screens.time, "sleep", lambda seconds: None):
            screens.PHASES["wake"](state)
            self.assertEqual({entry["size"].partition("x")[0] for entry in state["captures"]}, {"2160", "1800"},
                             "The scaled narrow capture was taken again at the run's own pixels per point")
            self.assertEqual(state["scale"], 2)
            (self.root / state["captures"][-1]["file"]).unlink()
            screens.PHASES["wake"](state)
        self.assertEqual(lifts, [1], "A resumed run doesn't post inbox-badges' message again")

    def test_a_capture_drawn_as_a_thumbnail_is_taken_again(self):
        state = {"captures": []}
        widths = [500, 1800]

        def window_tool(command, pid, path):
            Path(path).touch()
            return {"width": widths.pop(0), "height": 1480}

        with patch.multiple(screens, app_pid=lambda state: 1, tool=window_tool, log=lambda text: None), \
                patch.object(screens.time, "sleep", lambda seconds: None):
            name = screens.capture(state, "wake-people-narrow", "test", "test", min_width=900)
            self.assertEqual(state["captures"][0]["size"], "1800x1480 px")
            self.assertTrue((self.root / name).is_file())
            widths.extend([500] * 4)
            with self.assertRaisesRegex(SystemExit, "narrower than the window"):
                screens.capture(state, "wake-own-narrow", "test", "test", min_width=900)
            self.assertFalse(screens.captured(state, "wake-own-narrow"))


class CompareTests(unittest.TestCase):
    def test_a_screen_gets_its_approved_base_and_branch_images_side_by_side(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow is not installed")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for path, colour in ((root / "tour" / "03-scene-inbox.png", "orange"),
                                 (root / "base" / "18-inbox.png", "grey"),
                                 (root / "branch" / "07-inbox.png", "white")):
                path.parent.mkdir(exist_ok=True)
                Image.new("RGB", (216, 148), colour).save(path)
            (root / "branch" / "manifest.md").write_text("## 07-inbox.png\n\n- Expected: The lobby sits last.\n")
            result = subprocess.run(
                [sys.executable, str(Path(__file__).with_name("mac-screens-compare.py")), "--approved",
                 str(root / "tour"), "--approved-dark", str(root / "none"), "--base", str(root / "base"),
                 "--branch", str(root / "branch"), "--out", str(root / "out")], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            inbox = next((root / "out").glob("*-inbox.png"))
            # Three panels of 1080 points at the panel height, the gaps around them, and the labels over them.
            with Image.open(inbox) as image:
                self.assertEqual(image.size, (3 * 1080 + 4 * compare.GAP, compare.TITLE + compare.LABEL
                                              + compare.PANEL_HEIGHT + compare.GAP))
            self.assertIn("The lobby sits last.", (root / "out" / "index.html").read_text())
            self.assertIn("missing: session-room: no image for scene session-working", result.stdout)

    def test_each_tour_lists_every_scene_its_screens_need(self):
        light, dark = compare.tour_scenes(False), compare.tour_scenes(True)
        for screen in compare.SCREENS:
            self.assertTrue(set(screen.scenes) <= set(dark if compare.is_dark(screen.slug) else light), screen.slug)
        self.assertNotIn("filter-menu", light, "a scene that opens a menu takes the person's keystrokes")


if __name__ == "__main__":
    sys.exit(unittest.main(argv=[sys.argv[0]], exit=False).result.wasSuccessful() is False)
