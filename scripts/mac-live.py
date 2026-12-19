#!/usr/bin/env python3
"""Run this branch's Cowchat on this Mac with Claude Code or Codex sessions and the debug Mac app.

    python3 scripts/mac-live.py start [--codex] [--no-build] [--no-app]
    python3 scripts/mac-live.py commands                       # print the session commands again
    python3 scripts/mac-live.py say TEXT [--mention ID]...     # Chad posts TEXT in live-test
    python3 scripts/mac-live.py stop                           # stop what start started; the data stays

It reuses scripts/mac-screens.py. Everything is under target/live/: the two servers' data, the app's test HOME (app/),
Chad's CLI home (chad/), the folders the sessions run in and the logs. The first start signs in a made-up Test Patrick (@patrick)
in through the account server's stand-in for GitHub, mints his bot's key into the app's app/.cowchat/hosted-bot.json,
and adds a made-up Test Chad (@chad) with one session, a team room both share and the shared room live-test. A later start uses
the same data and ports.

The Claude Code sessions run with the person's own HOME, so they keep their login, and with COWCHAT_HOME set to the
app's app/.cowchat. The plugin hooks and this branch's CLI then share hosted-bot.json and the claude-sessions records
with the app. The plugin is loaded with --plugin-dir, never installed into ~/.claude.

With --codex, Codex runs with the app's test HOME and a separate CODEX_HOME in target/live/codex. Sign in there
once with the printed login command. Start and stop check the person's own daemon PID and look for unexpected
hook or session folders under ~/.cowchat. Only the test daemon is started or stopped.
"""
from __future__ import annotations

import argparse
import base64
import importlib.util
import json
import secrets
import shlex
import signal
import socket
import stat
import subprocess
import sys
import time
import uuid
from pathlib import Path

spec = importlib.util.spec_from_file_location("mac_screens", Path(__file__).with_name("mac-screens.py"))
screens = importlib.util.module_from_spec(spec)
spec.loader.exec_module(screens)

ROOT = screens.ROOT
RUN = screens.TARGET / "live"
APP_HOME = RUN / "app"
COWCHAT_HOME = APP_HOME / ".cowchat"
CODEX_HOME = RUN / "codex"
BRIDGE = screens.TARGET / "debug" / "cowchat-codex"
DAEMON_PID = Path("app-server-daemon/daemon.pid")
# The CLI the sessions find first on PATH: a link to this branch's build, alone in its folder.
CLI_FOLDER = RUN / "cli"
PLUGIN = ROOT / "plugins" / "cowchat-claude"
SESSIONS = RUN / "sessions"
SESSION_FOLDERS = ("one", "two", "three")
ROOM = "live-test"
TEAM = "Cowboy"
SIZE = "1080x740"
# Above the ports scripts/mac-screens.py and scripts/test-mac-session-wake.py start from.
FIRST_PORT = 19631

# scripts/mac-screens.py reads these at each call, so its helpers work in target/live/ for these two people.
screens.RUN = RUN
screens.STATE = RUN / "state.json"
screens.SECRET = RUN / "acct" / ".cowchat" / "debug-oauth-secret"
screens.SETTINGS = COWCHAT_HOME / "debug-settings"
screens.TOOL = RUN / "bin" / "msh-tool"
screens.SCRIPT = Path(__file__).resolve()
# Made-up people, so a copy of the app never looks signed in to a real person's account.
screens.PEOPLE = {"patrick": "Test Patrick", "chad": "Test Chad"}
screens.SIGNED_IN = "patrick"


def log(message: str) -> None:
    print(f"[mac-live] {message}", flush=True)


screens.log = log


def port_free(port: int) -> bool:
    with socket.socket() as probe:
        try:
            probe.bind(("127.0.0.1", port))
        except OSError:
            return False
    return True


def ensure_server(state: dict, name: str, start) -> None:
    """Starts a server unless the one this script started still runs. A saved port someone else took stops the run,
    since the app's credentials and hosted-bot.json name it."""
    if screens.started(state, name):
        log(f"the {name} server is already running (pid {state['procs'][name]['pid']})")
        return
    port = state[f"{name}_port"]
    if not port_free(port):
        raise SystemExit(f"127.0.0.1:{port}, which the {name} server used before, is taken by another process. "
                         f"Stop that process, or remove {RUN} to start over on new ports.")
    start(state)


def save_app_credentials(state: dict, key: str, account: dict) -> None:
    """The app's saved sign-in, in the file that stands in for the Keychain in a debug loopback run
    (DebugFileCredentialStore in apps/CowchatKit/Sources/CowchatKit/DebugLoopback.swift)."""
    saved = {"endpoint": screens.account_url(state), "deviceKey": key, "scopeId": str(uuid.uuid4()),
             "account": {"id": account["id"], "handle": account["handle"],
                         "displayName": account.get("display_name") or screens.PEOPLE["patrick"]}}
    entry = "inc.cowboy.cowchat.credentials/cowchat-social-session-v1"
    screens.private_write(COWCHAT_HOME / "debug-credentials.json",
                          json.dumps({entry: base64.b64encode(json.dumps(saved).encode()).decode()}))


def connect_claude_code() -> None:
    """Claude Code as the app sees it once Connect has run: a `claude` in the test home and the plugin recorded as
    installed in its .claude. The sessions load the plugin with --plugin-dir; this only lets the app's Settings say
    Connected."""
    stub = APP_HOME / ".local" / "bin" / "claude"
    stub.parent.mkdir(parents=True, exist_ok=True)
    stub.write_text(screens.STUB_CLAUDE)
    stub.chmod(0o700)
    manifest = APP_HOME / ".claude" / "plugins" / "installed_plugins.json"
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text(json.dumps({"version": 2, "plugins": {"cowchat@cowchat": [{"scope": "user"}]}}))


def seed(state: dict) -> None:
    """Patrick signed in and set up with his bot's key saved for the hooks, Chad with one session, the team room and
    live-test with both of them in it."""
    patrick = screens.sign_in(state, "patrick", screens.PEOPLE["patrick"])
    key = patrick["device_key"]
    screens.private_write(COWCHAT_HOME / "device.key", key)
    bot = screens.social(state, key, "POST", "setup",
                         {"display_name": screens.PEOPLE["patrick"], "handle": "patrick"})["setup"]["agent_id"]
    account = screens.social(state, key, "GET", "me")["account"]
    state["people"]["patrick"] = {"id": account["id"], "handle": account["handle"]}
    save_app_credentials(state, key, account)
    minted = screens.social(state, key, "POST", f"agents/{bot}/credentials", {"mint_only": True})
    # The app's own format (HostedAgentCredentialFile.swift). The app keeps a key with more than 7 days left.
    screens.private_write(COWCHAT_HOME / "hosted-bot.json", json.dumps({
        "url": screens.account_url(state), "api_key": minted["api_key"], "account_id": account["id"],
        "agent_id": bot, "kind": "mint_only", "expires_at": minted.get("expires_at")}))
    screens.run(["defaults", "write", screens.SETTINGS, "CowchatMac.completedOnboardingVersion", "-int", "1"])
    connect_claude_code()

    chad = screens.add_person(state, "chad", set_up=True)
    chad_key = screens.person_key("chad")
    request = screens.social(state, key, "POST", "friend-requests", {"handle": "chad"})["request"]["id"]
    screens.social(state, chad_key, "POST", f"friend-requests/{request}/accept", {})
    session = screens.start_session(state, "chad", "chad", "claude", "cowchat-site", "chad/pricing-copy", "idle")

    # Making the team adds Chad, who already signed in on the domain.
    team = screens.social(state, key, "POST", "teams", {"name": TEAM, "domain": screens.TEAM_DOMAIN})["team"]["id"]
    state.setdefault("teams", {})[TEAM] = team
    for person_key in (key, chad_key):
        screens.social(state, person_key, "PUT", "team/sharing", {"sharing": True})

    room = screens.social(state, key, "POST", "rooms", {"name": ROOM})["room_id"]
    state["rooms"][ROOM] = room
    invitation = screens.social(state, key, "POST", f"rooms/{room}/invitations",
                                {"friend_id": chad["id"], "proposed_agent_ids": []})["id"]
    screens.social(state, chad_key, "POST", f"room-invitations/{invitation}/accept", {"agent_ids": [session["id"]]})
    state["seeded"] = True
    screens.save_state(state)
    log(f"signed in Test Patrick (@patrick); Test Chad (@chad) and his session are in {ROOM}")


def launch_app(state: dict, extra: tuple = ()) -> None:
    """Launches the debug app for a person to use. It comes forward: -debugNoActivate would let clicks fall through
    to the app behind. `extra` adds arguments for a check, such as -debugScreen people:live-test."""
    if screens.started(state, "app"):
        log(f"the app is already running (pid {state['procs']['app']['pid']})")
        return
    logfile = screens.private_log("app.log")
    logfile.write(f"\n--- launch {time.strftime('%Y-%m-%d %H:%M:%S')} ---\n")
    logfile.flush()
    command = [str(screens.APP), "-debugWindowSize", SIZE, "-ApplePersistenceIgnoreState", "YES", *extra]
    process = subprocess.Popen(command, env=screens.app_env(state), stdout=logfile, stderr=logfile,
                               start_new_session=True)
    screens.remember(state, "app", process, screens.APP)
    time.sleep(3)
    if process.poll() is not None:
        screens.forget(state, "app")
        screens.save_state(state)
        raise SystemExit(f"the app exited ({process.returncode}); see {RUN / 'logs' / 'app.log'}")
    log(f"the app is running as Patrick (pid {process.pid})")


def session_command(folder: str, launch: str = "") -> str:
    """The line a person pastes into a terminal to start a Claude Code session in one of the session folders."""
    words = [f"cd {shlex.quote(str(SESSIONS / folder))} &&"]
    if launch:
        words.append(launch)
    words += [f"COWCHAT_HOME={shlex.quote(str(COWCHAT_HOME))}", f'PATH={shlex.quote(str(CLI_FOLDER))}:"$PATH"',
              "claude", "--plugin-dir", shlex.quote(str(PLUGIN))]
    return " ".join(words)


def codex_folders() -> dict:
    return {"HOME": str(APP_HOME), "CODEX_HOME": str(CODEX_HOME), "COWCHAT_HOME": str(COWCHAT_HOME)}


def codex_env() -> dict:
    env = screens.child_env()
    env.update(codex_folders())
    env["PATH"] = f"{CLI_FOLDER}:{env['PATH']}"
    return env


def codex_command(login: bool = False) -> str:
    folders = " ".join(f"{key}={shlex.quote(value)}" for key, value in codex_folders().items())
    command = f'{folders} PATH={shlex.quote(str(CLI_FOLDER))}:"$PATH" codex'
    if login:
        return f"{command} login"
    return f"cd {shlex.quote(str(SESSIONS / 'codex'))} && {command}"


def running_daemon(home: Path) -> dict | None:
    """Read a daemon's PID and check when the process started, as screens.started does for the servers."""
    path = home / DAEMON_PID
    try:
        text = path.read_text().strip()
        # Codex 0.177 writes a JSON record such as {"pid":1892,"processStartTime":...}; older ones a bare number.
        pid = json.loads(text)["pid"] if text.startswith("{") else int(text)
        if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
            raise ValueError
    except FileNotFoundError:
        return None
    except (ValueError, KeyError, TypeError, OSError) as error:
        raise SystemExit(f"Cannot verify the daemon PID in {path}") from error
    started = screens.start_time(pid)
    return {"pid": pid, "started": started} if started else None


def check_run_files() -> None:
    """Check each directory before descending, including paths used by mac-screens
    for state, logs, builds, sign-in and session credentials."""
    def check(path: Path) -> None:
        try:
            info = path.lstat()
        except FileNotFoundError:
            return
        if stat.S_ISLNK(info.st_mode):
            # prepare_sessions creates this one link outside the test homes.
            if path == CLI_FOLDER / "cowchat" and path.readlink() == screens.CLI:
                return
            raise SystemExit(f"Refusing to use a symbolic link at {path}")
        if not stat.S_ISDIR(info.st_mode):
            if info.st_nlink > 1:
                raise SystemExit(f"Refusing to use a hard link at {path}")
            return
        # Codex manages its own runtime links (including its control socket)
        # and macOS manages Library. Only walk the folders this script uses.
        if path == CODEX_HOME:
            for name in ("auth.json", "config.toml", "hooks.json", "rules"):
                check(path / name)
            # The daemon folder holds Codex's own socket links, such as daemon-updater.sock. Only its PID is read.
            daemon = path / DAEMON_PID.parent
            if daemon.is_symlink():
                raise SystemExit(f"Refusing to use a symbolic link at {daemon}")
            check(path / DAEMON_PID)
        elif path == APP_HOME:
            for name in (".cowchat", ".claude", ".local"):
                check(path / name)
        else:
            for child in path.iterdir():
                check(child)

    check(RUN)


def check_codex_homes(expected: dict | None = None) -> dict | None:
    """Keep the test files and stop command inside this run."""
    check_run_files()
    home = Path.home()
    for name in ("codex-sessions", "codex-hook"):
        path = home / ".cowchat" / name
        if path.exists() or path.is_symlink():
            raise SystemExit(f"Unexpected {path}. Check the main Cowchat home before continuing.")
    personal = running_daemon(home / ".codex")
    if expected is not None and personal != expected:
        raise SystemExit("Patrick's original Codex daemon is no longer running at the expected PID.")
    return personal


def prepare_codex_home() -> dict | None:
    personal = check_codex_homes()
    # A first login may have created the two test homes before screens.own_folder marks the run.
    if (CODEX_HOME / "auth.json").is_file() and set(RUN.iterdir()) <= {APP_HOME, CODEX_HOME}:
        (RUN / screens.MARKER).write_text("Prepared for scripts/mac-live.py with a test Codex login.\n")
    screens.own_folder(RUN)
    CODEX_HOME.mkdir(mode=0o700, exist_ok=True)
    return personal


def start_codex(state: dict, personal: dict | None) -> None:
    if check_codex_homes() != personal:
        raise SystemExit("Patrick's Codex daemon changed during setup.")
    saved = state.get("codex")
    if saved and saved["personal"] != personal:
        raise SystemExit("Patrick's Codex daemon changed since this run started.")
    bot = json.loads((COWCHAT_HOME / "hosted-bot.json").read_text())
    if bot.get("url") != screens.account_url(state):
        raise SystemExit("The app's hosted-bot.json does not point at this run's account server.")
    current = running_daemon(CODEX_HOME)
    if current and (current == personal or not saved or current != saved["test"]):
        raise SystemExit(f"Another daemon is using {CODEX_HOME}.")
    env = codex_env()
    screens.run([BRIDGE, "install"], env=env)
    # The listener names the link it finds on PATH. Only those two commands may run without approval.
    cli = json.dumps(str(CLI_FOLDER / "cowchat"))
    screens.private_write(CODEX_HOME / "rules/cowchat-live.rules",
                          f'prefix_rule(pattern = [{cli}, "session", ["read", "reply"]], decision = "allow")\n')
    if not current:
        screens.run(["codex", "app-server", "daemon", "start"], env=env)
        current = running_daemon(CODEX_HOME)
        if not current or current == personal:
            raise SystemExit(f"Cannot verify the test daemon in {CODEX_HOME}.")
    # Keep stop available even if trusting the hooks fails.
    state["codex"] = {"personal": personal, "test": current}
    screens.save_state(state)
    screens.run([BRIDGE, "trust"], env=env)
    log(f"Codex trusts the hooks in {CODEX_HOME} (test daemon pid {current['pid']})")


def stop_codex(state: dict) -> None:
    saved = state["codex"]
    personal = check_codex_homes()
    if personal != saved["personal"]:
        log("Patrick's Codex daemon changed since setup. Only the recorded test processes will be stopped.")
    current = running_daemon(CODEX_HOME)
    if current:
        if current == personal or current != saved["test"]:
            raise SystemExit(f"Refusing to stop a daemon this run did not start in {CODEX_HOME}.")
        try:
            screens.run(["codex", "app-server", "daemon", "stop"], env=codex_env())
        finally:
            if check_codex_homes() != personal:
                log("Patrick's Codex daemon changed during cleanup.")
        if running_daemon(CODEX_HOME):
            raise SystemExit(f"The test Codex daemon in {CODEX_HOME} is still running.")
        log(f"stopped the test Codex daemon (pid {current['pid']})")
    del state["codex"]
    screens.save_state(state)


def print_commands(state: dict) -> None:
    if not state.get("seeded"):
        raise SystemExit("start the setup first: python3 scripts/mac-live.py start")
    app = ("the debug app is signed in as" if screens.started(state, "app")
           else "the debug app isn't running; it signs in as")
    if state.get("codex"):
        print(f"""
Sign in once to the test Codex home if you haven't already.

  {codex_command(login=True)}

Start Codex in its own repository. Add --no-daemon at the end to run the thread in the terminal process.

  {codex_command()}
""")
    print(f"""
Cowchat is running from this branch: the account server on 127.0.0.1:{state['account_port']} and the local server on
127.0.0.1:{state['local_port']}, and {app} Test Patrick (@patrick). The shared room {ROOM}
({state['rooms'][ROOM]}) holds Test Patrick, Test Chad (@chad) and his session. Both are made-up
people on throwaway servers on this Mac; nothing here touches a real Cowchat account, GitHub or Google.

Start each Claude Code session by pasting one of these into a terminal. Each folder is a small repository of its own,
so the trust prompt the first time trusts only that folder. The session's hooks use this branch's CLI
({CLI_FOLDER / 'cowchat'}) and the app's files ({COWCHAT_HOME}).

  {session_command(SESSION_FOLDERS[0])}
  {session_command(SESSION_FOLDERS[1])}
  {session_command(SESSION_FOLDERS[2])}

To start a session with a launch choice, put the choice before COWCHAT_HOME. For example, an every-15-minutes
roundup:

  {session_command(SESSION_FOLDERS[2], 'COWCHAT_WAKE=roundup COWCHAT_ROUNDUP_MINUTES=15')}

COWCHAT_WAKE=all wakes on every message, and COWCHAT_WAKE=mentions is the default. Then add the sessions to {ROOM}
from its People panel in the app, change their wake settings there and post or @mention them. /exit ends a session.

To post as Chad, who is another person in the room:

  python3 {shlex.quote(str(Path(__file__).resolve()))} say "hello" --mention session:<id>

Stop it all with: python3 {shlex.quote(str(Path(__file__).resolve()))} stop
The data stays in {RUN}, so start brings back the same people, rooms and sessions.
""")


def prepare_sessions(codex: bool = False) -> None:
    CLI_FOLDER.mkdir(parents=True, exist_ok=True)
    link = CLI_FOLDER / "cowchat"
    if link.is_symlink() or link.exists():
        link.unlink()
    link.symlink_to(screens.CLI)
    folders = (*SESSION_FOLDERS, "codex") if codex else SESSION_FOLDERS
    for folder in folders:
        # Give each session a repository so its trust prompt covers only that folder.
        (SESSIONS / folder).mkdir(parents=True, exist_ok=True)
        if not (SESSIONS / folder / ".git").exists():
            screens.run(["git", "init", "-q", SESSIONS / folder])


def start(args) -> None:
    check_run_files()
    personal = prepare_codex_home() if args.codex else None
    if args.build:
        screens.phase_build({})
        if args.codex:
            log("building cowchat-codex (debug)")
            screens.run(["cargo", "build", "--locked", "-p", "cowchat-codex"], cwd=ROOT)
    builds = [(screens.SERVER, "cowchat-server"), (screens.CLI, "cowchat"), (screens.APP, "CowchatMac")]
    if args.codex:
        builds.append((BRIDGE, "cowchat-codex"))
    for path, what in builds:
        if not path.is_file():
            raise SystemExit(f"{what} isn't built at {path}; run start without --no-build")
    screens.own_folder(RUN)
    state = screens.load_state()
    if not state.get("account_port"):
        state.clear()
        state["account_port"] = screens.free_port(FIRST_PORT, set())
        state["local_port"] = screens.free_port(state["account_port"] + 1, {state["account_port"]})
        state.update(people={}, sessions={}, rooms={})
        screens.save_state(state)
    if not screens.started(state, "account"):
        # A new secret for the stand-in for GitHub each time the account server starts. The app gets it at launch.
        screens.private_write(screens.SECRET, secrets.token_hex(32))
    ensure_server(state, "account", screens.start_account_server)
    ensure_server(state, "local", screens.start_local_server)
    if not state.get("seeded"):
        check_run_files()
        seed(state)
    prepare_sessions(args.codex)
    if args.codex:
        try:
            start_codex(state, personal)
        finally:
            check_codex_homes(personal)
    if not screens.started(state, "heartbeat"):
        # Chad's session has no listener; this keeps it live, as mac-screens keeps its sessions.
        screens.start_heartbeats(state)
    for session in state["sessions"].values():
        screens.presence(state, session)
    screens.save_state(state)
    if args.app:
        launch_app(state)
    print_commands(state)


def stop(_args) -> None:
    check_run_files()
    state = screens.load_state()
    if not state:
        log(f"nothing to stop: {RUN} has no run")
        return
    if state.get("codex"):
        stop_codex(state)
    for name in ("app", "heartbeat", "account", "local"):
        screens.stop_process(state, name, signal.SIGTERM if name == "app" else signal.SIGINT)
    if (RUN / screens.MARKER).is_file() and screens.SECRET.exists():
        screens.remove(screens.SECRET, RUN)
    screens.save_state(state)
    log(f"stopped. The data stays in {RUN}; sessions still running there stop hearing messages until "
        "the next start.")


def say(args) -> None:
    state = screens.load_state()
    if not state.get("seeded") or not screens.started(state, "account"):
        raise SystemExit("start the setup first: python3 scripts/mac-live.py start")
    screens.person_says(state, "chad", ROOM, args.text, args.mention)
    log(f"Chad said it in {ROOM}")


def main() -> None:
    check_run_files()
    if sys.argv[1:] == ["heartbeat"]:
        screens.heartbeat_forever(screens.load_state())
        return
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    begin = commands.add_parser("start", help="build, start the servers, sign in, launch the app, print commands")
    begin.add_argument("--codex", action="store_true", help="also set up Codex and start its test daemon")
    begin.add_argument("--no-build", dest="build", action="store_false", help="use the builds already in target/")
    begin.add_argument("--no-app", dest="app", action="store_false", help="don't launch the app")
    begin.set_defaults(run=start)
    commands.add_parser("commands", help="print the session commands again").set_defaults(
        run=lambda _args: print_commands(screens.load_state()))
    post = commands.add_parser("say", help=f"post in {ROOM} as Chad")
    post.add_argument("text")
    post.add_argument("--mention", action="append", default=[], help="an ID to mention, such as session:<uuid>")
    post.set_defaults(run=say)
    commands.add_parser("stop", help="stop what start started; the data stays").set_defaults(run=stop)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
