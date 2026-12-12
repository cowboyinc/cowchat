#!/usr/bin/env python3
"""Tests for the parts of scripts/mac-screens.py that guard the person's files and processes (the folders it may use
and delete, and the processes it may signal), its stand-in for cowchat-codex, and scripts/mac-screens-compare.py.
They need no servers and no app."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

spec = importlib.util.spec_from_file_location("mac_screens", Path(__file__).with_name("mac-screens.py"))
screens = importlib.util.module_from_spec(spec)
spec.loader.exec_module(screens)
spec = importlib.util.spec_from_file_location("mac_screens_compare",
                                              Path(__file__).with_name("mac-screens-compare.py"))
compare = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = compare  # its dataclasses look their module up by name
spec.loader.exec_module(compare)


class FolderTests(unittest.TestCase):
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
        try:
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
        finally:
            subprocess.run(["rm", "-rf", str(root)])


class ProcessTests(unittest.TestCase):
    def setUp(self):
        self.state_file = screens.STATE
        screens.STATE = Path(tempfile.mkdtemp()) / "state.json"
        self.child = subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE)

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
            self.assertEqual(Image.open(inbox).size, (3 * 1080 + 4 * compare.GAP, compare.TITLE + compare.LABEL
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
