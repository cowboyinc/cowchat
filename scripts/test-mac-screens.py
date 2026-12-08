#!/usr/bin/env python3
"""Tests for the parts of scripts/mac-screens.py that guard the person's files and processes: the folders it may use
and delete, and the processes it may signal. They need no servers and no app."""
import importlib.util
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


if __name__ == "__main__":
    sys.exit(unittest.main(argv=[sys.argv[0]], exit=False).result.wasSuccessful() is False)
