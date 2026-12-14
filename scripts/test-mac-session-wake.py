#!/usr/bin/env python3
"""After cargo build --locked -p cowchat-server -p cowchat-cli, test a Mac pick against one running waiter.

The Swift test picks Every message through the handler the session's menus call. No app, menu, screenshot or
installed helper is used.
"""
import argparse
import importlib.util
import json
import os
import secrets
import subprocess
import tempfile
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

spec = importlib.util.spec_from_file_location("mac_screens", Path(__file__).with_name("mac-screens.py"))
screens = importlib.util.module_from_spec(spec)
spec.loader.exec_module(screens)


@contextmanager
def running(command, **kwargs):
    with subprocess.Popen(command, **kwargs) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()


def exercise(state, scratch):
    login = screens.SIGNED_IN
    home = screens.home(login)
    screens.private_write(home / ".cowchat/auth.key", secrets.token_hex(32))
    key, account, mint = screens.feed_account(state, login)
    url = screens.account_url(state)
    screens.private_write(home / ".cowchat/device.key", key)
    screens.private_write(home / ".cowchat/hosted-bot.json", json.dumps({
        "url": url, "api_key": mint, "account_id": account["id"], "kind": "mint_only"}))
    session_id = f"session:{uuid.uuid4()}"
    start = screens.cli(state, login, ["--name", "inbox-badges", "--agent-id", session_id, "session", "start",
                                       "--id", session_id, "--harness", "claude", "--folder", "inbox-badges",
                                       "--wake", "roundup"])
    session = json.loads(start.stdout)
    room = screens.social(state, key, "POST", "rooms", {"name": "mac-launch"})["room_id"]
    screens.social(state, key, "POST", f"rooms/{room}/agents", {"agent_ids": [session_id]})
    folder = home / ".cowchat/claude-sessions"
    folder.mkdir(mode=0o700)
    cursor = folder / "session.wake.sqlite"
    env = dict(screens.child_env(), HOME=str(home), COWCHAT_TEST_MINUTE_MS="5000",
               COWCHAT_SESSION_FILE=session["session_file"], COWCHAT_WAKE_FILE=str(cursor))
    command = [screens.CLI, "--url", url, "--agent-id", session_id, "wait", session["room_id"],
               "--approved-rooms", "--session-wake", "--loop", "--heartbeat-secs", "0", "--cursor-file", cursor]
    with running(command, env=env, stdout=subprocess.PIPE, text=True) as waiter:
        post = "One ordinary post before the pick"
        screens.person_says(state, login, room, post)
        for _ in range(100):
            if waiter.poll() is not None:
                raise RuntimeError("Waiter exited before the pick")
            status = json.loads(screens.run([screens.CLI, "session", "wake"], env=env).stdout)
            if status["supported"] and status["pending_count"] == 1:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("The waiter did not queue the ordinary post")
        if status["wake"]["mode"] != "roundup" or status["unread_ids"]:
            raise RuntimeError("Expected an unfrozen roundup before the pick")

        mac = screens.app_env(state, "wake-people:mac-launch")
        mac.update(DEVELOPER_DIR=screens.DEVELOPER_DIR, COWCHAT_TEST_WAKE_ROOM=room)
        test = "SessionWakeTests/testAMenuPickReleasesARunningWaitersRoundup"
        args = ["swift", "test", "--disable-sandbox", "--package-path", screens.ROOT / "apps/CowchatMac",
                "--filter", test]
        if scratch:
            args.extend(["--scratch-path", scratch])
        result = subprocess.run(args, env=mac, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
        if result.returncode or f"{test.split('/')[1]}]' passed" not in result.stdout:
            raise RuntimeError(result.stdout[-3000:])

        output, _ = waiter.communicate(timeout=10)
        if waiter.returncode:
            raise RuntimeError(f"Waiter exited with status {waiter.returncode}")
        notice = json.loads(output)
        if notice["kind"] != "message" or notice["count"] != 1:
            raise AssertionError("Expected one immediate message after the pick")
        read = screens.run([screens.CLI, "session", "read", "--wake", notice["wake_id"]], env=env)
        if post not in read.stdout or room not in read.stdout:
            raise AssertionError("The wake did not contain the original post and room")
        print("A Mac menu pick switched the running waiter to Every message and released its one pending post.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch-path", help="SwiftPM build directory")
    args = parser.parse_args()
    debug = Path(os.environ.get("CARGO_TARGET_DIR", screens.TARGET)) / "debug"
    screens.CLI = debug / "cowchat"
    with tempfile.TemporaryDirectory(prefix="wake-", dir="/tmp") as tmp:
        screens.RUN = Path(tmp)
        screens.SECRET = screens.RUN / "acct/.cowchat/debug-oauth-secret"
        screens.private_write(screens.SECRET, secrets.token_hex(32))
        port = screens.free_port(19400, set())
        state = {"account_port": port, "local_port": screens.free_port(port + 1, {port}), "rooms": {}}
        env = dict(screens.child_env(), HOME=str(screens.RUN / "acct"), RUST_LOG="warn",
                   COWCHAT_SOCIAL_PUBLIC_ORIGIN=f"http://127.0.0.1:{port}/",
                   COWCHAT_DEBUG_FAKE_OAUTH="chad:Chad DePue", COWCHAT_DEBUG_FAKE_OAUTH_SECRET=screens.oauth_secret())
        command = [debug / "cowchat-server", "serve", "--http", f"127.0.0.1:{port}", "--no-tcp",
                   "--enable-http-signup", "--socket", screens.RUN / "acct/server.sock",
                   "--db", screens.RUN / "acct/server.db", "--key-file", screens.RUN / "acct/auth.key"]
        with running(command, env=env, stdout=subprocess.DEVNULL) as server:
            for _ in range(100):
                if server.poll() is not None:
                    raise RuntimeError("Loopback server exited")
                try:
                    if screens.request(state, "GET", "/social/v1/capabilities")[0] == 200:
                        break
                except ConnectionRefusedError:
                    pass
                time.sleep(0.05)
            else:
                raise RuntimeError("Loopback server did not start")
            exercise(state, args.scratch_path)


if __name__ == "__main__":
    main()
