#!/usr/bin/env python3
"""Run the real CowchatMac debug build against servers on this Mac, seed realistic data and capture every screen.

    python3 scripts/mac-screens.py all          # build, start, seed, capture, stop
    python3 scripts/mac-screens.py build start feed stop  # only the shared-room wake and admission screens
    python3 scripts/mac-screens.py build start wake stop  # only the wake choice's screens
    python3 scripts/mac-screens.py <phase>...   # build start seed-others first-run seed capture dark feed disconnected
                                                # join stop, or manifest to write manifest.md again

Everything runs under target/: the servers, the app's HOME, the people's CLI homes and the captures, which land in
target/mac-screens/ with manifest.md. Nothing touches the person's own ~/.cowchat, ~/.claude, ~/.codex, Keychain or
the released app's settings: the app runs with a test HOME and the debug-only settings described in
apps/CowchatKit/Sources/CowchatKit/DebugLoopback.swift, and the account server with the loopback stand-in for Google
in crates/cowchat-server/src/social/debug_oauth.rs. Port 9229 is never used.

The app is never brought forward: it launches with -debugNoActivate, screens open through -debugScreen, first run is
driven through `orca computer` in the background, and captures read each window with `screencapture -l`.

Each run makes a random secret for the server's stand-in for Google, keeps it in a 0600 file in the run's folder and
hands it to the server and the app through the environment. The script signals only processes it started, after
checking that each ID still runs what it launched. MAC_SCREENS_RUN and MAC_SCREENS_OUT, paths under the repository,
move the run's folder (default target/msh) and the captures (default target/mac-screens).
"""
from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import secrets
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import time
import urllib.parse
import uuid
from contextlib import ExitStack, closing
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = Path(__file__).resolve()
TARGET = (ROOT / "target").resolve()
# The file the script leaves in each folder it makes. It deletes only inside folders that hold it.
MARKER = ".made-by-mac-screens"


def folder_in_target(value: str | None, name: str) -> Path:
    """A folder strictly inside the worktree's target/, from a setting such as MAC_SCREENS_OUT, resolved to its real
    path. An empty value, the repository itself, target/ itself or anywhere else stops the script."""
    if value is None or not value.strip():
        raise SystemExit(f"{name} is empty; give a folder inside {TARGET}")
    path = (ROOT / value.strip()).resolve()
    if path in (ROOT, TARGET) or TARGET not in path.parents:
        raise SystemExit(f"{name} must be a folder inside {TARGET}, not {path}")
    return path


# MAC_SCREENS_RUN and MAC_SCREENS_OUT move the run's folder and the captures elsewhere under target/, so a check run
# never touches captures someone is reading. The run's folder stays short, so the servers' Unix sockets fit.
RUN = folder_in_target(os.environ.get("MAC_SCREENS_RUN", "target/msh"), "MAC_SCREENS_RUN")
OUT = folder_in_target(os.environ.get("MAC_SCREENS_OUT", "target/mac-screens"), "MAC_SCREENS_OUT")
STATE = RUN / "state.json"
# The run's secret for the server's stand-in for Google, in the account server's own test home.
SECRET = RUN / "acct" / ".cowchat" / "debug-oauth-secret"
SERVER = ROOT / "target" / "debug" / "cowchat-server"
CLI = ROOT / "target" / "debug" / "cowchat"
APP = ROOT / "apps" / "CowchatMac" / ".build" / "debug" / "CowchatMac"
TOOL = RUN / "bin" / "msh-tool"
SETTINGS = RUN / "app" / ".cowchat" / "debug-settings"  # the app's settings file while it runs against these servers
DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
DEFAULT_SIZE = "1080x740"
NARROW_SIZE = "900x740"  # the window's minimum width

PEOPLE = {"chad": "Chad DePue", "ryan": "Ryan Chan", "cal": "Cal Fisher"}
SIGNED_IN = "chad"
# The Workspace domain everyone signs in on, so they form one team (teams form only from an allowed domain).
TEAM_DOMAIN = "cowboy.test"


# MARK: State

def load_state() -> dict:
    return json.loads(STATE.read_text()) if STATE.exists() else {}


def save_state(state: dict) -> None:
    RUN.mkdir(parents=True, exist_ok=True)
    # The heartbeat reads this while the capture process saves each new image.
    temporary = STATE.with_suffix(".tmp")
    private_write(temporary, json.dumps(state, indent=2))
    temporary.replace(STATE)


def log(message: str) -> None:
    print(f"[mac-screens] {message}", flush=True)


def own_folder(path: Path) -> None:
    """Makes a folder the script owns, or takes on an empty one, and marks it. A folder that already holds files the
    script did not make stops the script."""
    path.mkdir(parents=True, exist_ok=True)
    marker = path / MARKER
    if marker.is_file():
        return
    if any(path.iterdir()):
        raise SystemExit(f"{path} holds files this script did not make; give another folder")
    marker.write_text("Made by scripts/mac-screens.py, which deletes only inside folders that hold this file.\n")


def remove(path: Path, owner: Path) -> None:
    """Deletes a folder or file inside one of the script's own folders, and nothing else: the real path must be inside
    target/, inside `owner`, and `owner` must hold the script's marker."""
    real = path.resolve()
    owner = owner.resolve()
    if (TARGET not in real.parents or not (owner / MARKER).is_file()
            or (real != owner and owner not in real.parents)):
        raise SystemExit(f"refusing to delete {path}: not inside a folder this script made in {TARGET}")
    if path.is_symlink():
        path.unlink()
    elif real.is_dir():
        shutil.rmtree(real)
    elif real.exists():
        real.unlink()


def private_log(name: str):
    """A log file only the user can read, in the run's logs folder, which `stop` removes."""
    folder = RUN / "logs"
    folder.mkdir(parents=True, exist_ok=True)
    folder.chmod(0o700)
    path = folder / name
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.chmod(path, 0o600)
    return os.fdopen(descriptor, "a")


def oauth_secret() -> str:
    return SECRET.read_text().strip()


def private_write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.parent.chmod(0o700)
    path.write_text(text)
    path.chmod(0o600)


# MARK: Build

TOOL_SOURCE = r'''
import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments

func windows(of pid: Int32) -> [[String: Any]] {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return all.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }
}

func bounds(_ window: [String: Any]) -> CGRect {
    CGRect(dictionaryRepresentation: window[kCGWindowBounds as String] as! CFDictionary) ?? .zero
}

func number(_ window: [String: Any]) -> Int { window[kCGWindowNumber as String] as? Int ?? 0 }
func layer(_ window: [String: Any]) -> Int { window[kCGWindowLayer as String] as? Int ?? 0 }

func json(_ value: Any) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

switch args.count > 1 ? args[1] : "" {
case "windows":
    let pid = Int32(args[2])!
    json(windows(of: pid).map { window -> [String: Any] in
        let frame = bounds(window)
        return ["id": number(window), "layer": layer(window), "x": frame.minX, "y": frame.minY,
                "width": frame.width, "height": frame.height,
                "name": window[kCGWindowName as String] as? String ?? ""]
    })
case "capture":
    // The app's main window with everything of the app drawn over it (sheets, popovers, menus), clipped to the
    // window, as a person sees it. Each window is read from its own backing store, so other apps never show.
    let pid = Int32(args[2])!
    let output = URL(fileURLWithPath: args[3])
    let mine = windows(of: pid).filter { layer($0) >= 0 && bounds($0).width > 30 && bounds($0).height > 30 }
    guard let main = mine.filter({ layer($0) == 0 }).max(by: { bounds($0).width * bounds($0).height
        < bounds($1).width * bounds($1).height }) else {
        json(["error": "no window"]); exit(1)
    }
    let mainFrame = bounds(main)
    let stack = mine.reversed().filter { bounds($0).intersects(mainFrame) }  // back to front
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("msh-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    func shot(_ window: [String: Any]) -> CGImage? {
        let file = temporary.appendingPathComponent("\(number(window)).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-o", "-x", "-l\(number(window))", file.path]
        try! process.run(); process.waitUntilExit()
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    // The main window's capture already holds its attached sheets, and a sheet's capture is the whole window again,
    // so only windows that capture at their own size (menus, popovers) are drawn over it.
    guard let base = shot(main) else { json(["error": "capture failed"]); exit(1) }
    var images: [(CGRect, CGImage)] = [(mainFrame, base)]
    for window in stack where number(window) != number(main) {
        guard let image = shot(window), image.width != base.width || image.height != base.height else { continue }
        images.append((bounds(window), image))
    }
    let scale = CGFloat(base.width) / mainFrame.width
    let width = base.width, height = base.height
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for (frame, image) in images {
        let x = (frame.minX - mainFrame.minX) * scale
        let top = (frame.minY - mainFrame.minY) * scale
        let drawn = CGRect(x: x, y: CGFloat(height) - top - CGFloat(image.height),
                           width: CGFloat(image.width), height: CGFloat(image.height))
        context.draw(image, in: drawn)
    }
    let result = context.makeImage()!
    // A locked screen gives black windows.
    var bright = 0
    if let data = result.dataProvider?.data, let bytes = CFDataGetBytePtr(data) {
        let count = CFDataGetLength(data)
        var index = 0
        while index + 2 < count {
            if Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2]) > 60 { bright += 1 }
            index += 4 * 97
        }
    }
    let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, result, nil)
    CGImageDestinationFinalize(destination)
    json(["windows": stack.map(number), "width": width, "height": height, "black": bright < 50])
case "resize":
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("CowchatMac.debugWindowSize"), object: args[2], userInfo: nil, deliverImmediately: true)
case "frontmost":
    let app = NSWorkspace.shared.frontmostApplication
    json(["pid": Int(app?.processIdentifier ?? 0), "name": app?.localizedName ?? ""])
default:
    FileHandle.standardError.write("usage: msh-tool windows|capture|resize|frontmost\n".data(using: .utf8)!)
    exit(2)
}
'''

STUB_CLAUDE = """#!/bin/sh
# Stands in for Claude Code in the test home: `claude plugin install cowchat` records the plugin as the real one does.
if [ "$1" = plugin ] && [ "$2" = install ]; then
  mkdir -p "$HOME/.claude/plugins"
  printf '{"version":2,"plugins":{"cowchat@cowchat":[{"scope":"user","version":"0.9.16"}]}}' \\
    > "$HOME/.claude/plugins/installed_plugins.json"
  printf '{"ok":true}\\n'
fi
exit 0
"""

STUB_CODEX = """#!/bin/sh
# Stands in for Codex in the test home. Connect runs `codex app-server daemon start`, which starts nothing here.
exit 0
"""

# The five events `cowchat-codex install` hooks and `trust` must see trusted (crates/cowchat-codex/src/trust.rs).
CODEX_HOOK_EVENTS = ("SessionStart", "UserPromptSubmit", "PermissionRequest", "Stop", "SessionEnd")

STUB_BRIDGE = """#!/bin/sh
# Stands in for cowchat-codex in the test home. `install` writes Cowchat's five hooks to hooks.json as the real bridge
# does. `trust` records them in ~/.cowchat/codex-hook/trusted.json, as the real one does once Codex trusts them, and
# `trust --check` exits 1 until then and 0 after, as the real one does when Codex's app-server answers.
record="$HOME/.cowchat/codex-hook/trusted.json"
if [ "$1" = install ]; then
  mkdir -p "$HOME/.codex"
  hooks=''
  for event in EVENTS; do
    hook='[{"hooks":[{"type":"command","command":"python3 '"'$HOME/.cowchat/codex-hook/session.py'"'","timeout":20}]}]'
    hooks="$hooks${hooks:+,}\\"$event\\":$hook"
  done
  printf '{"hooks":{%s}}' "$hooks" > "$HOME/.codex/hooks.json"
elif [ "$1" = trust ] && [ "$2" = --check ]; then
  [ -f "$record" ] && exit 0
  exit 1
elif [ "$1" = trust ]; then
  mkdir -p "$(dirname "$record")"
  trusted=''
  for event in EVENTS; do
    entry="{\\"event\\":\\"$event\\",\\"key\\":\\"stand-in:$event:0:0\\",\\"hash\\":\\"stand-in\\"}"
    trusted="$trusted${trusted:+,}$entry"
  done
  printf '{"hooks_path":"%s","hooks":[%s]}' "$HOME/.codex/hooks.json" "$trusted" > "$record"
  chmod 600 "$record"
fi
exit 0
""".replace("EVENTS", " ".join(CODEX_HOOK_EVENTS))


def child_env() -> dict:
    return {k: v for k, v in os.environ.items()
            if not k.startswith(("ORCA_", "COWCHAT_", "CLAUDE_", "CLAUDECODE", "CODEX_"))}


def run(command: list, env: dict | None = None, check: bool = True,
        cwd: Path | None = None) -> subprocess.CompletedProcess:
    result = subprocess.run([str(c) for c in command], env=env or child_env(), cwd=cwd, text=True, capture_output=True)
    if check and result.returncode != 0:
        raise SystemExit(f"command failed ({result.returncode}): {' '.join(map(str, command[:6]))}…\n"
                         f"{result.stdout[-2000:]}\n{result.stderr[-2000:]}")
    return result


def phase_build(state: dict) -> None:
    own_folder(RUN)  # the window helper is built into it
    log("building cowchat-server and cowchat (debug)")
    cargo = shutil.which("cargo")
    if not cargo:
        raise SystemExit("cargo must be on PATH")
    run([cargo, "build", "-p", "cowchat-server", "-p", "cowchat-cli"], cwd=ROOT)
    charts = ROOT / "apps" / "CowchatMac" / "Sources" / "CowchatMac" / "Bundled" / "Charts"
    if not all((charts / name).is_file() for name in ("index.html", "client.js", "client.css")):
        log("bundling the Mac chart viewer")
        run(["pnpm", "--dir", ROOT / "tools" / "cowchat-charts", "install", "--frozen-lockfile"], cwd=ROOT)
        run(["node", ROOT / "tools" / "cowchat-charts" / "bundle-mac.mjs"], cwd=ROOT)
    log("building CowchatMac (debug)")
    env = dict(child_env(), DEVELOPER_DIR=DEVELOPER_DIR)
    run(["swift", "build", "--disable-sandbox"], env=env, cwd=ROOT / "apps" / "CowchatMac")
    log("building the window helper")
    source = RUN / "bin" / "msh-tool.swift"
    source.parent.mkdir(parents=True, exist_ok=True)
    source.write_text(TOOL_SOURCE)
    run(["swiftc", "-O", "-o", TOOL, source], env=env)


# MARK: Servers

def free_port(start: int, taken: set) -> int:
    for port in range(start, start + 400):
        if port == 9229 or port in taken:
            continue
        with socket.socket() as probe:
            try:
                probe.bind(("127.0.0.1", port))
            except OSError:
                continue
        return port
    raise SystemExit("no free port")


def account_url(state: dict) -> str:
    return f"ws://127.0.0.1:{state['account_port']}/ws"


def home(person: str) -> Path:
    return RUN / ("app" if person == SIGNED_IN else person)


def start_account_server(state: dict) -> None:
    acct = RUN / "acct"
    (acct / ".cowchat").mkdir(parents=True, exist_ok=True)
    port = state["account_port"]
    # Warnings only: at info the server prints its API key.
    env = dict(child_env(), HOME=str(acct), RUST_LOG="warn",
               COWCHAT_SOCIAL_PUBLIC_ORIGIN=f"http://127.0.0.1:{port}/",
               COWCHAT_DEBUG_FAKE_OAUTH=f"{SIGNED_IN}:{PEOPLE[SIGNED_IN]}",
               COWCHAT_DEBUG_FAKE_OAUTH_EMAIL=f"{SIGNED_IN}@{TEAM_DOMAIN}",
               COWCHAT_DEBUG_FAKE_OAUTH_HD=TEAM_DOMAIN,
               COWCHAT_TEAM_DOMAINS=TEAM_DOMAIN,
               COWCHAT_DEBUG_FAKE_OAUTH_SECRET=oauth_secret())
    logfile = private_log("account-server.log")
    process = subprocess.Popen(
        [SERVER, "serve", "--http", f"127.0.0.1:{port}", "--no-tcp", "--enable-http-signup",
         "--socket", acct / ".cowchat" / "cowchat.sock", "--db", acct / ".cowchat" / "cowchat.db",
         "--key-file", acct / ".cowchat" / "auth.key"],
        env=env, stdout=logfile, stderr=logfile, start_new_session=True)
    remember(state, "account", process, SERVER)

    def answers() -> bool:
        try:
            status, body, _ = request(state, "GET", "/social/v1/capabilities")
        except OSError:
            return False
        return status == 200 and isinstance(body, dict) and body.get("providers") == ["google"]

    await_server(state, "account", process, port, answers)


def start_local_server(state: dict) -> None:
    app = RUN / "app"
    (app / ".cowchat").mkdir(parents=True, exist_ok=True)
    port = state["local_port"]
    logfile = private_log("local-server.log")
    process = subprocess.Popen(
        [SERVER, "serve", "--tcp", f"127.0.0.1:{port}", "--socket", app / ".cowchat" / "cowchat.sock"],
        env=dict(child_env(), HOME=str(app), RUST_LOG="warn"), stdout=logfile, stderr=logfile,
        start_new_session=True)
    remember(state, "local", process, SERVER)

    def answers() -> bool:
        with socket.socket() as probe:
            return probe.connect_ex(("127.0.0.1", port)) == 0

    await_server(state, "local", process, port, answers)


def await_server(state: dict, name: str, process: subprocess.Popen, port: int, answers) -> None:
    """Waits until the server the script started is running, listens on its port itself and answers there, so a
    stranger's server on the same port is never taken for it."""
    for _ in range(100):
        if process.poll() is not None:
            forget(state, name)
            save_state(state)
            raise SystemExit(f"the {name} server exited ({process.returncode}); see {RUN / 'logs'}")
        if owns_port(process.pid, port) and answers():
            log(f"{name} server on 127.0.0.1:{port} (pid {process.pid})")
            return
        time.sleep(0.2)
    stop_process(state, name)
    raise SystemExit(f"the {name} server never listened on 127.0.0.1:{port}; see {RUN / 'logs'}")


def owns_port(pid: int, port: int) -> bool:
    result = run(["lsof", "-nP", "-a", "-p", str(pid), f"-iTCP:{port}", "-sTCP:LISTEN"], check=False)
    return result.returncode == 0 and str(pid) in result.stdout


def start_time(pid: int) -> str:
    return run(["ps", "-p", str(pid), "-o", "lstart="], check=False).stdout.strip()


def remember(state: dict, name: str, process: subprocess.Popen, executable: Path | str) -> None:
    """Records a process the script started with what it runs and when it started, so it is only ever signalled while
    the same process still runs."""
    state.setdefault("procs", {})[name] = {"pid": process.pid, "exe": str(executable),
                                           "started": start_time(process.pid)}
    save_state(state)


def forget(state: dict, name: str) -> None:
    state.setdefault("procs", {}).pop(name, None)


def started(state: dict, name: str) -> int | None:
    """The process ID of a process the script started, while that ID still runs what the script launched there and
    started when it did. An ID that now runs anything else, or a later process, is forgotten and never signalled."""
    record = state.setdefault("procs", {}).get(name)
    if not record:
        return None
    pid = record["pid"]
    if not record.get("started") or start_time(pid) != record["started"]:
        forget(state, name)
        return None
    if record["exe"] == "heartbeat":
        command = run(["ps", "-ww", "-p", str(pid), "-o", "args="], check=False).stdout.split()
        ours = len(command) >= 3 and command[-2:] == [str(SCRIPT), "heartbeat"]
    else:
        ours = run(["ps", "-ww", "-p", str(pid), "-o", "comm="], check=False).stdout.strip() == record["exe"]
    if not ours:
        forget(state, name)
        return None
    return pid


def stop_process(state: dict, name: str, first: signal.Signals = signal.SIGINT) -> None:
    """Stops a process the script started, and only that: the ID is checked against what the script launched before
    the first signal and again before the last."""
    pid = started(state, name)
    record = state.get("procs", {}).get(name)
    forget(state, name)
    save_state(state)
    if not pid:
        return
    try:
        os.kill(pid, first)
    except ProcessLookupError:
        return
    for _ in range(50):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            log(f"stopped the {name} process (pid {pid})")
            return
        time.sleep(0.1)
    check = {"procs": {name: record}}
    if started(check, name) == pid:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        log(f"killed the {name} process (pid {pid})")


def phase_start(state: dict) -> None:
    own_folder(RUN)
    for name in ("app", "heartbeat", "account", "local"):
        stop_process(state, name)
    # The settings file goes through cfprefsd, which keeps a copy after the file is deleted.
    run(["defaults", "delete", SETTINGS], check=False)
    for folder in ("acct", "app", "ryan", "cal", "assets", "logs", "feed"):
        remove(RUN / folder, RUN)
    if OUT.exists():
        own_folder(OUT)
        remove(OUT, OUT)
    own_folder(OUT)
    state.clear()
    private_write(SECRET, secrets.token_hex(32))
    state["account_port"] = free_port(19231, set())
    state["local_port"] = free_port(state["account_port"] + 1, {state["account_port"]})
    state["captures"] = []
    state["people"] = {}
    state["sessions"] = {}
    state["rooms"] = {}
    prepare_app_home()
    start_account_server(state)
    start_local_server(state)
    save_state(state)


def prepare_app_home() -> None:
    """The app's test HOME: the stand-ins for Claude Code, Codex and the Codex bridge, and its settings folder."""
    app = RUN / "app"
    bin_dir = app / ".local" / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    for name, text in (("claude", STUB_CLAUDE), ("codex", STUB_CODEX), ("cowchat-codex", STUB_BRIDGE)):
        path = bin_dir / name
        path.write_text(text)
        path.chmod(0o700)


# MARK: The account server's API

def request(state: dict, method: str, path: str, key: str | None = None, body=None,
            headers: dict | None = None):
    connection = http.client.HTTPConnection("127.0.0.1", state["account_port"], timeout=20)
    data = None
    all_headers = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode()
        all_headers["Content-Type"] = "application/json"
    if key:
        all_headers["x-cowchat-key"] = key
    connection.request(method, path, body=data, headers=all_headers)
    response = connection.getresponse()
    raw = response.read().decode()
    try:
        parsed = json.loads(raw) if raw else {}
    except json.JSONDecodeError:
        parsed = raw
    return response.status, parsed, dict(response.getheaders())


def social(state: dict, key: str, method: str, path: str, body=None):
    status, parsed, _ = request(state, method, f"/social/v1/{path}", key, body)
    if status != 200:
        raise SystemExit(f"{method} {path} failed: {status} {parsed}")
    return parsed


def sign_in(state: dict, login: str, name: str) -> dict:
    """Signs in through the server's stand-in for Google as the app does, following the browser's redirects."""
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    status, start, _ = request(state, "POST", "/auth/social/start",
                               body={"provider": "google", "code_challenge": challenge, "callback_port": 49233})
    assert status == 200, start
    authorize = urllib.parse.urlsplit(start["authorization_url"])
    query = authorize.query + "&" + urllib.parse.urlencode(
        {"login": login, "name": name, "email": f"{login}@{TEAM_DOMAIN}", "email_verified": "true",
         "hd": TEAM_DOMAIN})
    status, _, headers = request(state, "GET", f"{authorize.path}?{query}",
                                 headers={"x-cowchat-debug-oauth-secret": oauth_secret()})
    assert status in (302, 303, 307), status
    callback = urllib.parse.urlsplit(headers["location"])
    status, _, headers = request(state, "GET", f"{callback.path}?{callback.query}")
    assert status == 303, status
    back = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(headers["location"]).query))
    status, result, _ = request(state, "POST", "/auth/social/exchange", body={
        "request_id": start["request_id"], "code_verifier": verifier, "completion_code": back["completion_code"]})
    assert status == 200 and result.get("status") == "complete", result
    return result


def person_key(person: str) -> str:
    return (home(person) / ".cowchat" / "device.key").read_text().strip()


def add_person(state: dict, person: str, set_up: bool) -> dict:
    """Signs a person in from the script, keeps the device key in their test home, and sets up their bot."""
    result = sign_in(state, person, PEOPLE[person])
    private_write(home(person) / ".cowchat" / "device.key", result["device_key"])
    record = {"id": result["account"]["id"], "handle": result["account"]["handle"]}
    key = result["device_key"]
    if set_up:
        social(state, key, "POST", "setup", {"display_name": PEOPLE[person], "handle": person})
        record["handle"] = person
        bot = social(state, key, "GET", "setup")["setup"]
        minted = social(state, key, "POST", f"agents/{bot['agent_id']}/credentials", {"mint_only": True})
        private_write(home(person) / ".cowchat" / "hosted-bot.json", json.dumps({
            "url": account_url(state), "api_key": minted["api_key"], "account_id": record["id"],
            "agent_id": bot["agent_id"], "kind": "mint_only", "expires_at": minted.get("expires_at")}))
    state["people"][person] = record
    return record


# MARK: Sessions, through the real CLI

def cli(state: dict, person: str, args: list, session: dict | None = None, check: bool = True):
    env = dict(child_env(), HOME=str(home(person)))
    command = [CLI, "--url", account_url(state)]
    if session:
        env["COWCHAT_SESSION_FILE"] = session["file"]
        command += ["--agent-id", session["id"]]
    return run(command + args, env=env, check=check)


def start_session(state: dict, person: str, label: str, harness: str, folder: str, branch: str,
                  mode: str = "idle") -> dict:
    session_id = f"session:{uuid.uuid4()}"
    name = f"{'Claude' if harness == 'claude' else 'Codex'} · {folder}"
    result = cli(state, person, ["--name", name, "--agent-id", session_id, "session", "start", "--id", session_id,
                                 "--harness", harness, "--folder", folder, "--branch", branch])
    started = json.loads(result.stdout.strip().splitlines()[-1])
    session = {"id": session_id, "person": person, "name": name, "file": started["session_file"],
               "room_id": started["room_id"], "room": started["room_name"], "mode": mode, "harness": harness}
    state["sessions"][label] = session
    state["rooms"][started["room_name"]] = started["room_id"]
    presence(state, session)
    save_state(state)
    log(f"{PEOPLE[person]}'s session {label}: room {started['room_name']}, {mode}")
    return session


def presence(state: dict, session: dict) -> None:
    if session["mode"] == "ended":
        return
    cli(state, session["person"], ["session", "heartbeat", session["id"]], session, check=False)
    detail = "Claude Code session" if session["harness"] == "claude" else "Codex session"
    cli(state, session["person"], ["presence", session["mode"], "--detail", detail], session, check=False)


def end_session(state: dict, label: str) -> None:
    session = state["sessions"][label]
    cli(state, session["person"], ["session", "end", session["id"]], session)
    session["mode"] = "ended"
    save_state(state)


def session_says(state: dict, label: str, room: str, text: str, mentions: list = (), marked: bool = False,
                 pull_request: dict | None = None) -> None:
    session = state["sessions"][label]
    args = ["send", room_id(state, room), text]
    for mention in mentions:
        args += ["--mention", mention]
    if marked:
        args += ["--display-external", "true"]
    if pull_request:
        path = RUN / "assets" / f"pr-{pull_request['number']}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(pull_request))
        args += ["--pull-request", path]
    cli(state, session["person"], args, session)


def person_says(state: dict, person: str, room: str, text: str, mentions: list = ()) -> None:
    args = ["--key-file", home(person) / ".cowchat" / "device.key", "--name", PEOPLE[person],
            "--agent-id", f"{person}-mac", "send", room_id(state, room), text]
    for mention in mentions:
        args += ["--mention", mention]
    cli(state, person, args)


def room_id(state: dict, room: str) -> str:
    return state["rooms"].get(room, room)


# The Orca terminal handle the seed's session record names, in Orca's form: `term_` and letters, digits and dashes.
# The run only shows Open in Orca and never presses it, so nothing is ever switched to it.
ORCA_HANDLE = "term_mac-screens-tokens-sync"


def write_terminal_record(session: dict, handle: str, app_home: Path | None = None) -> Path:
    """Writes the record a session's hook keeps on this Mac (plugins/cowchat-claude/hooks/session.py) into the app's
    test home, or `app_home`, with an Orca terminal handle, so the session room's header offers Open in Orca. The app
    reads each record in the folder, private to the user and not a link, and matches it by `id`; it never opens
    `session_file`, so the record names none. The hook names its files by a keyed hash, which the app doesn't read."""
    folder = "claude-sessions" if session["harness"] == "claude" else "codex-sessions"
    path = (app_home or home(SIGNED_IN)) / ".cowchat" / folder / f"{uuid.uuid4().hex}.json"
    private_write(path, json.dumps({"id": session["id"], "room_id": session.get("room_id"), "started_at": time.time(),
                                    "ended": False, "terminal": {"orca_handle": handle}}))
    return path


def newest_message_item(items: list, room: str) -> str | None:
    """The ID of the newest message item from the room named `room`, among the items `GET /social/v1/inbox` lists: the
    item `-debugScreen inbox:<room>` selects."""
    found = [item for item in items if item.get("kind") != "invitation" and item.get("room_name") == room]
    return max(found, key=lambda item: item.get("at") or "")["id"] if found else None


def mark_inbox_unread(state: dict, room: str) -> None:
    """Marks the signed-in person's newest Inbox item from `room` unread again on the account server, as the row's
    Mark as unread does. Selecting it for a capture read it, and the later Inbox captures show the Inbox as the seed
    left it. A failure is logged and the run goes on."""
    key = person_key(SIGNED_IN)
    status, listed, _ = request(state, "GET", "/social/v1/inbox", key)
    item = newest_message_item(listed.get("items", []), room) if status == 200 and isinstance(listed, dict) else None
    if not item:
        log(f"warning: no Inbox item from {room} to mark unread ({status})")
        return
    status, answer, _ = request(state, "POST", "/social/v1/inbox/read", key, {"ids": [item], "read": False})
    if status != 200:
        log(f"warning: marking {item} unread failed: {status} {answer}")


def heartbeat_forever(state: dict) -> None:
    """Keeps the live sessions alive and their state shown: the server ends a session it hasn't heard from in five
    minutes. `start_heartbeats` runs it in its own process."""
    while True:
        current = load_state()
        for session in current.get("sessions", {}).values():
            presence(state, session)
        if current.get("feed"):
            try:
                feed_heartbeats(current)
            except (OSError, http.client.HTTPException) as error:
                # The disconnected phase deliberately stops the server, then starts it again.
                log(f"will retry feed heartbeats after reconnecting: {error}")
        time.sleep(45)


def start_heartbeats(state: dict) -> None:
    stop_process(state, "heartbeat")
    logfile = private_log("heartbeat.log")
    process = subprocess.Popen([sys.executable, str(SCRIPT), "heartbeat"], stdout=logfile, stderr=logfile,
                               env=child_env(), start_new_session=True)
    remember(state, "heartbeat", process, "heartbeat")


# MARK: The app

def app_env(state: dict, screen: str | None = None) -> dict:
    env = child_env()
    fixture = feed_home(screen) if screen in FEED else RUN / "app"
    env.update(HOME=str(fixture), COWCHAT_DEBUG_SERVER=account_url(state),
               COWCHAT_DEBUG_LOCAL_PORT=str(state["local_port"]), COWCHAT_DEBUG_FAKE_OAUTH_SECRET=oauth_secret(),
               COWCHAT_DEBUG_FAKE_OAUTH_EMAIL=f"{SIGNED_IN}@{TEAM_DOMAIN}", COWCHAT_DEBUG_FAKE_OAUTH_HD=TEAM_DOMAIN)
    return env


def tool(*args) -> dict | list:
    result = run([TOOL, *args], check=False)
    return json.loads(result.stdout) if result.stdout.strip() else {}


def launch(state: dict, screen: str | None = None, size: str = DEFAULT_SIZE, wait: float = 6.0,
           appearance: str = "light") -> int:
    quit_app(state)
    front_before = tool("frontmost")
    # The app is drawn light, or dark for the dark captures, whatever the system's appearance is at the time. Its
    # scroll bars stay hidden until a list scrolls, whether or not a mouse is connected, so two runs draw the same.
    args = [APP, "-debugNoActivate", "-debugWindowSize", size, "-debugAppearance", appearance,
            "-ApplePersistenceIgnoreState", "YES", "-NSAppSleepDisabled", "YES", "-AppleShowScrollBars", "WhenScrolling"]
    if screen:
        args += ["-debugScreen", screen]
    logfile = private_log("app.log")
    logfile.write(f"\n--- launch {screen or 'plain'} {size} ---\n")
    logfile.flush()
    process = subprocess.Popen([str(a) for a in args], env=app_env(state, screen), stdout=logfile, stderr=logfile,
                               start_new_session=True)
    remember(state, "app", process, APP)
    for _ in range(100):
        if any(w["layer"] == 0 and w["width"] > 500 for w in tool("windows", str(process.pid))):
            break
        time.sleep(0.2)
    else:
        raise SystemExit(f"the app showed no window; see {RUN / 'logs' / 'app.log'}")
    time.sleep(wait)
    front_after = tool("frontmost")
    if front_after.get("pid") == process.pid:
        log("warning: the app came to the front")
    elif front_before.get("pid") != front_after.get("pid"):
        log(f"note: frontmost app changed from {front_before.get('name')} to {front_after.get('name')}")
    return process.pid


def quit_app(state: dict) -> None:
    stop_process(state, "app", signal.SIGTERM)


def app_pid(state: dict) -> int:
    pid = started(state, "app")
    if not pid:
        raise SystemExit("the app the script launched is not running")
    return pid


def resize(size: str) -> None:
    tool("resize", size)
    time.sleep(1.2)


def capture_slug(name: str) -> str:
    number, separator, slug = Path(name).stem.partition("-")
    return slug if separator and number.isdecimal() else ""


def captured(state: dict, slug: str) -> bool:
    """Whether this run already holds a capture by that name, so a phase run again picks up where it stopped."""
    return any(capture_slug(entry["file"]) == slug and (OUT / entry["file"]).is_file()
               for entry in state["captures"])


def capture(state: dict, slug: str, shows: str, how: str, note: str = "", min_width: int = 0) -> str:
    """Takes the app's window as `slug`. Given `min_width`, the window's width in points, a capture narrower than that is
    the window drawn as a thumbnail, as Mission Control draws it, so it is taken again, up to three more times 2 seconds
    apart, before the run stops."""
    entries = state["captures"]
    existing = next((entry for entry in entries if capture_slug(entry["file"]) == slug), None)
    if existing and captured(state, slug):
        return existing["file"]
    number = 1 + max((int(entry["file"].partition("-")[0]) for entry in entries), default=0)
    name = existing["file"] if existing else f"{number:02d}-{slug}.png"
    # A failed retake must not turn a missing image into a completed capture on the next run.
    pending = OUT / f".{name}.partial"
    for attempt in range(4):
        result = tool("capture", str(app_pid(state)), str(pending))
        if not isinstance(result, dict) or result.get("error"):
            raise SystemExit(f"capture {name} failed: {result}")
        if result.get("black"):
            raise SystemExit(f"capture {name} came out black: the screen is locked. Stopping.")
        if result.get("width", 0) >= min_width:
            break
        if attempt == 3:
            raise SystemExit(f"capture {name} stayed {result.get('width')} wide, narrower than the window. Stopping.")
        log(f"capture {name} came out {result.get('width')} wide, narrower than the window; taking it again")
        time.sleep(2)
    pending.replace(OUT / name)
    if existing is None:
        existing = {"file": name}
        entries.append(existing)
    existing.update(shows=shows, how=how, note=note, size=f"{result['width']}x{result['height']} px")
    save_state(state)
    write_manifest(state)
    log(f"captured {name}")
    return name


def capture_both(state: dict, slug: str, shows: str, how: str, note: str = "") -> None:
    capture(state, slug, shows + " Default window size, 1080 × 740.", how, note)
    if captured(state, slug + "-narrow"):
        return
    resize(NARROW_SIZE)
    capture(state, slug + "-narrow", shows + " The window's narrowest width, 900 × 740.",
            how + " Then the window was set to 900 wide.", note)
    resize(DEFAULT_SIZE)


def screen(state: dict, target: str, slug: str, shows: str, note: str = "", wait: float = 8.0,
           both: bool = True) -> None:
    if captured(state, slug) and (not both or captured(state, slug + "-narrow")):
        return
    launch(state, target, wait=wait)
    how = f"Launched with `-debugScreen {target}`."
    if both:
        capture_both(state, slug, shows, how, note)
    else:
        capture(state, slug, shows + " Default window size, 1080 × 740.", how, note)


NOT_CAPTURED = [
    "A bot's Connect sheet in Settings, Agents. It shows a newly minted key, and keys are kept out of files. The New "
    "bot sheet on the same page is captured instead.",
    "Google's own consent page. The debug build opens no browser; the server's stand-in answers at once.",
    "Mac notification banners. A bare `swift build` binary is not an app bundle, so the app turns its notification "
    "centre off (`SocialNotifications.swift`); Settings, Notifications shows Allow for that reason.",
    "First run in dark mode. The run draws the app light with `-debugAppearance light`, and first run follows that, "
    "not the app's Theme setting.",
    "The toolbar's New menu, with and without the API-key connection. An open menu takes the keyboard from the app "
    "the person is typing in, even when its own app is in the background, so a run beside the person does not open "
    "it. `-debugScreen newMenu` still opens it, for a capture by hand when nobody is typing.",
    "Narrow versions of the New bot sheet, Settings, Connection after Connect, the dark captures and both servers "
    "stopped: the window was only captured at its default size for those.",
    "Screens the redesign removed, which the run before the redesign captured: Codex's Start Codex service? "
    "confirmation (plan B3), What's New and Settings, What's new (D6), and Settings, Room icons (D7).",
    "Open in Orca pressed. Pressing it runs `orca terminal switch` against the Orca on this Mac and brings Orca "
    "forward, so the run only shows the button.",
]

# What each capture should show, by its name without the number, from docs/plans/mac-redesign.md and the groups'
# reports in .superpowers/sdd/mac-redesign/reports/, and from docs/plans/mac-feedback.md, whose tasks are T1 to T5.
# Written before the run, so it is what to check each image against, not what was seen. A narrow capture without its
# own entry takes its default-size capture's.
EXPECTED: dict[str, str] = {
    "first-run-sign-in": "The server offers only Google sign-in.",
    "first-run-waiting-for-browser": "The door shows a spinner and Waiting for your browser. No browser opens, "
    "because the debug build follows the stand-in's page itself.",
    "first-run-name": "The username field holds Chad-DePue, which the server made from the Google name.",
    "first-run-agents": "Claude Code and Codex each end in Connect, since stand-ins for both are in the test home. "
    'Codex has one meta line, "Approves Cowchat\'s hooks and starts a 400 MB service", and with nothing connected the '
    "button under the card is Skip (B3, B4).",
    "first-run-agents-connected": "Both rows read Connected with a tick, the Codex row has no meta line, and the "
    "button reads Continue. No dialog came up on the way (B3). Before the redesign the run showed Trust in Codex and "
    "Open Codex here.",
    "first-run-waiting-for-session": 'Titled Start a session, with the line "Run claude or codex in a project '
    'folder." The card holds only the waiting row, and the button is Skip (B4).',
    "first-run-done-session-room": "First run ends on the new session's room, inbox-badges, joined and empty, with No "
    "messages yet in one quiet line and no icon above it (B5, T1). Before the redesign the run ended on the Inbox.",
    "inbox-empty": "You're all caught up. The header's one button is Clear all, disabled with nothing to clear, and "
    "the right side is blank (T4). The sidebar holds the new session's room, with Claude Code's mark, and This Mac's "
    "lobby, with the laptop (T2), and no Chad_DePue_Home and no General (A1, B6); the empty lobby sits last (E1).",
    "inbox": "The Inbox is a list 340 wide at the left, headed Inbox with Clear all as its only button, and the right "
    "side reads Nothing selected (T4). Cal's invitation to pricing-page comes first, then the rest newest first. "
    'Ryan\'s last mention reads "Merged. Can you cut the release notes?", with the leading @chad dropped and the next '
    "word capitalised (C2), and the message inbox-badges marked shows no room name, since that room's own session sent "
    "it. In the sidebar, Chad's live session rooms carry their agent's mark, Claude Code's on inbox-badges and "
    "tokens-sync and Codex's on fix-reconnect; the other account rooms, such as mac-launch, Cowboy and standup, "
    "carry Gallop's people glyph, and no room has a globe; This Mac's lobby keeps the laptop (T2). inbox-badges "
    "shows the working spinner and tokens-sync the waiting mark. There is no Home room or General, and the empty "
    "lobby sits last (A1, B6, E1).",
    "session-room": "The header line reads Working, in the warning colour, since inbox-badges is working; main's run "
    "said Active (T1). No name or header line holds a middle dot or a trailing @handle, such as Claude · cowchat · "
    "@chad (C1, A2), and the session's avatar is the 24 Claude Code mark (C3). The session's first message, alone "
    "before Chad's reply, shows as itself in quiet text where main's run showed 1 agent message, and the two after "
    "the reply still fold into 2 agent messages (T1). The message field shows under the feed, with no pencil button "
    "(T1). The header ends in the People button, with no Open in Orca, since this session has no record on this Mac "
    "(T5).",
    "session-room-all-messages": "Show full response sits under the cut code block, with no lone … line. Inline code "
    "such as InboxStore.unreadCount is in Gallop's Code style, mono 14 at weight 500, lighter than before. The pull "
    "request #128 shows as a card (C3).",
    "shared-room": "People read Chad DePue and Ryan Chan with no trailing @handle (C1, A2). Runs of two or more of the "
    "sessions' unmarked messages fold into one quiet row, such as 3 agent messages above Ryan's note on the chart, "
    "and the restart test log, a single session message between two people's, shows as itself in quiet text where "
    "main's run showed 1 agent message (T1). The feed's top 16 points fade under the header, so no row is cut there "
    "(C4). The message field shows under the feed, with no pencil button (T1).",
    "shared-room-narrow": "After the window narrowed to 900, the feed is still at its newest message (C4). Before the "
    "redesign it was not.",
    "shared-room-all-messages": "Ryan's session's messages read Ryan's sidebar-search and Chad's Codex session's read "
    "fix-reconnect, with one Codex mark as its avatar (C1, C3). The chart has the code block's frame (C3). Ryan's "
    "session posted pull request #126 near the top of the thread, above this view. The seed has Ryan's session post a "
    "CI time chart after saying it would show search timing, and Ryan points that out; the mismatch is in the seed "
    "text, not the app.",
    "empty-room": "The header says No agents connected. The feed shows one quiet line, No messages yet, with no icon "
    "above it, and Copy connect prompt under it, since Chad owns the room (T1). The message field shows under the "
    "feed. The room was made three hours ago by the seed's clock.",
    "add-person": "Both friends are listed; Add is disabled until one is picked.",
    "room-participants": "The 300-point panel groups Chad’s and Ryan’s sessions under their names and handles. "
    "A session opens its wake setting and Remove. Add sessions opens in place. Send stays visible at both widths.",
    "invites": "Invites as D3 draws it: titled Invites, No invites, then New invite at the left and Done at the right.",
    "new-room": "Where is Account, and the people area is one row tall, as many rows as it shows (D8). Create is "
    "disabled until a name is typed.",
    "friends": "There are no pending friend requests, so the page lists the two friends, with no group head above "
    "them (D8).",
    "team": "One column at the Inbox's reading width, with no column labels: each person's name heads their rows, "
    "and each row is a branch's name over its repo and pull request in Caption, ending in its state as a dot and a "
    "word, Working, Waiting or Idle (T3). Ryan's sidebar-search row reads cowchat · #126, since the session posted "
    "#126 in mac-launch, a room Chad shares (A3, plan F). Cal's rows show only their repos, site and billing, since "
    "Cal's sessions posted their pull requests only in rooms Chad isn't in. Chad's inbox-badges reads cowchat · #128. "
    "The ended session release-notes is not listed. Only a row that opens one of Chad's rooms, such as his own "
    "sessions', ends in a chevron.",
    "inbox-mention-selected": 'Ryan\'s "Merged. Can you cut the release notes?" row is selected, with the pressed '
    "fill and no unread dot, since selecting an item reads it, and the sidebar's Inbox count is one lower than in "
    "the inbox capture (T4). The right side is the mac-launch room, with its header, the People button and the "
    "message field, at its newest message, Ryan's. It shows every message, because Show all messages was turned on "
    "for mac-launch in an earlier capture and is kept. The script marks the mention unread again after this capture, "
    "so the later Inbox captures show it unread.",
    "inbox-mention-selected-narrow": "As at 1080, with the room beside the 340 list about 270 wide, so its lines "
    "wrap more.",
    "inbox-invitation-selected": "Cal's invitation row is selected and keeps its unread dot, since an open "
    "invitation stays unread until it is answered (T4). The right side shows pricing-page with Invited by Cal Fisher "
    "under it, then Add sessions with Chad's three live sessions, inbox-badges, fix-reconnect and tokens-sync, none "
    "picked: the Join sheet's No session row is gone, and pressing a session picks it (T2). Decline is at the left "
    "and Join at the right. The room itself isn't shown, since Chad can't open it before he joins.",
    "session-room-orca": "The header ends in Open in Orca, then the People button, both 36 tall, since the "
    "session's record in the test home names an Orca terminal (T5). The header line reads Waiting on you, in the "
    "warning colour (T1). The session's one message, unmarked, shows as itself in quiet text, with no fold (T1), and "
    "the message field shows under the feed. The run never presses Open in Orca. It shows only when Orca's command "
    "is on this Mac, at /Applications/Orca.app/Contents/Resources/bin/orca or on PATH; without it the header has "
    "People alone.",
    "settings-account": "The list is headed Settings and holds six pages. No page title has a line under it, nothing "
    "is focused when Settings opens, so the name field's text is not selected (D5, D8), and Done is a 36 pill at the "
    "bottom right (D1).",
    "settings-connection": "One card of rows, This Mac, Account and API key, each ending in its state, with API key "
    "reading Off; then API key server with its address and key fields and Connect (D5). No paragraph, middle dot or "
    "em dash.",
    "settings-connection-api-key": "The API key row reads Connected, and Disconnect sits beside Connect (D5).",
    "settings-agents": "Claude Code and Codex both read Connected (B3). The Bots card holds only the New bot row, "
    "since the bot setup made is left out (D4). The Team switch follows.",
    "settings-agents-new-bot": "New bot's sheet opens with an empty name field and Create disabled (D4). Before the "
    "redesign the run filled in Chad_DePue_bot.",
    "settings-theme": "System, Light and Dark as tick rows, with no preview tiles and no Show onboarding again (D5).",
    "settings-notifications": "One card of switches: Mac notifications, Messages for you, Room invitations, Friend "
    "requests and Accepted requests (D5). Allow shows under it, because a bare `swift build` binary has no "
    "notification centre and its permission stays undecided (see Not captured).",
    "settings-updates": "The version with Check, then the two switches (D5). The version is empty and both switches "
    "are off and disabled, because the debug binary has no Info.plist and Sparkle runs only in the installed app.",
    "dark-inbox": "The Inbox and sidebar as in light mode, in dark colours, with nothing selected and Ryan's "
    "mention unread again.",
    "dark-shared-room": "The chart image keeps its light background, now inside the code block's frame, so it reads "
    "as an image (C3).",
    "disconnected-account": "Account rooms keep their place marks, the agent's mark on Chad's live session rooms "
    "and the people glyph on the others, and show their time, and one row under Team reads Offline with the "
    "network-error glyph (E2, T2). Main's run showed the laptop and the globe here; before the redesign the run "
    "showed a red globe on every account room and nothing saying the account was offline.",
    "disconnected-both": "With the local server stopped too, This Mac's lobby swaps its icon for the down mark, as "
    "before, and the Offline row stays.",
    "join-with-code": "The sheet has one field and Join, disabled until a code is typed.",
}


def made_from() -> str:
    """The branch and commit the run builds, for the manifest."""
    def git(*args: str) -> str:
        return run(["git", *args], cwd=ROOT, check=False).stdout.strip()
    return f"`{git('rev-parse', '--abbrev-ref', 'HEAD') or 'unknown'}` at {git('rev-parse', '--short', 'HEAD')}"


def write_manifest(state: dict) -> None:
    lines = ["# CowchatMac screens", "",
             "The real CowchatMac debug build, signed in through its own sign-in code to a `cowchat-server`, both "
             f"built from {made_from()} and run on this Mac. Captured by `scripts/mac-screens.py`. "
             f"The signed-in person is {PEOPLE[SIGNED_IN]} (@{SIGNED_IN}). Each Join scene signs in as a separate "
             "copy of Chad with its own invitation. The other people are Ryan Chan (@ryan) and Cal Fisher (@cal).", "",
             "Each PNG is one window read from its own backing store with `screencapture -o -x -l<id>`. A sheet, "
             "popover or menu is a separate window, so it is drawn over the main window at its place. The app was "
             "never brought forward, so the traffic lights are grey and no control shows focus.", "",
             "Expected is what the redesign plan, the feedback plan and the builders' reports say the capture should "
             "show, written before the run. Noticed is what the run itself found.", ""]
    for slug, entry in {capture_slug(e["file"]): e for e in state["captures"]}.items():
        base = slug.removeprefix("dark-").removesuffix("-narrow")
        expected = EXPECTED.get(slug) or EXPECTED.get(base)
        lines.append(f"## {entry['file']}")
        lines.append("")
        lines.append(f"- Shows: {entry['shows']}")
        lines.append(f"- Reached: {entry['how']}")
        if expected:
            lines.append(f"- Expected: {expected}")
        if entry.get("note"):
            lines.append(f"- Noticed: {entry['note']}")
        lines.append("")
    lines += ["## Not captured", ""] + [f"- {item}" for item in NOT_CAPTURED] + [""]
    (OUT / "manifest.md").write_text("\n".join(lines))


# MARK: orca computer, for first run's clicks

def orca(*args) -> dict:
    result = run(["orca", "computer", *args, "--json"], check=False)
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"ok": False, "error": result.stdout + result.stderr}


def find_element(pid: int, text: str, role: str | None = None, timeout: float = 15.0) -> int:
    """The index of the element whose line, `<index> <role> <label>`, ends with `text`, or failing that contains
    it. `role` narrows it to lines naming that role, such as `button`."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        reply = orca("get-app-state", "--app", f"pid:{pid}", "--query", text, "--no-screenshot")
        tree = reply.get("result", {}).get("snapshot", {}).get("treeText", "")
        exact, loose = [], []
        for line in tree.splitlines():
            stripped = line.strip()
            index, _, rest = stripped.partition(" ")
            if not index.isdigit() or text.lower() not in rest.lower() or "disabled" in rest:
                continue
            if role and not rest.startswith(role):
                continue
            label = rest.split(",")[0]
            (exact if label.lower().endswith(" " + text.lower()) else loose).append(int(index))
        if exact or loose:
            return (exact or loose)[0]
        time.sleep(0.5)
    raise SystemExit(f"no element with {text!r} in the app's window")


def click(pid: int, text: str, role: str | None = None) -> None:
    index = find_element(pid, text, role)
    reply = orca("click", "--app", f"pid:{pid}", "--element-index", str(index), "--no-screenshot")
    if not reply.get("ok"):
        raise SystemExit(f"click {text!r} failed: {reply}")
    delivery = reply.get("result", {}).get("action", {}).get("delivery")
    if delivery and delivery != "background":
        log(f"warning: click {text!r} was delivered in the {delivery}")


def set_value(pid: int, text: str, value: str) -> None:
    index = find_element(pid, text)
    reply = orca("set-value", "--app", f"pid:{pid}", "--element-index", str(index), "--value", value,
                 "--no-screenshot")
    if not reply.get("ok"):
        raise SystemExit(f"set {text!r} failed: {reply}")


def wait_for(pid: int, text: str, timeout: int = 30) -> None:
    reply = orca("wait", "--app", f"pid:{pid}", "--text", text, "--timeout", str(timeout * 1000))
    if not reply.get("ok"):
        raise SystemExit(f"the app never showed {text!r}: {reply.get('error')}")


def appears(pid: int, text: str, timeout: int = 30) -> bool:
    """Whether the app's window shows `text` within `timeout` seconds, for a step whose capture is wanted either way."""
    return bool(orca("wait", "--app", f"pid:{pid}", "--text", text, "--timeout", str(timeout * 1000)).get("ok"))


def gone(pid: int, text: str, timeout: float = 15.0) -> bool:
    """Whether `text` has left the app's window within `timeout` seconds."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        reply = orca("get-app-state", "--app", f"pid:{pid}", "--query", text, "--no-screenshot")
        tree = reply.get("result", {}).get("snapshot", {}).get("treeText", "")
        if reply.get("ok") and text.lower() not in tree.lower():
            return True
        time.sleep(0.5)
    return False


def wait_for_file(path: Path, what: str, timeout: float) -> None:
    """Waits for a file the app or a stand-in it runs writes into the test home."""
    deadline = time.time() + timeout
    while not path.exists():
        if time.time() > deadline:
            raise SystemExit(f"the app never wrote {what} to {path}")
        time.sleep(0.2)


# MARK: Phases

def phase_seed_others(state: dict) -> None:
    """Ryan Chan and Cal Fisher: signed in, set up, friends with each other, and their Claude Code and Codex
    sessions."""
    for person in ("ryan", "cal"):
        add_person(state, person, set_up=True)
    ryan, cal = person_key("ryan"), person_key("cal")
    request_id = social(state, ryan, "POST", "friend-requests", {"handle": "cal"})["request"]["id"]
    social(state, cal, "POST", f"friend-requests/{request_id}/accept", {})
    start_session(state, "ryan", "ryan-search", "claude", "cowchat", "ryan/sidebar-search", "working")
    start_session(state, "ryan", "ryan-share", "codex", "cowchat-ios", "ryan/share-sheet", "idle")
    start_session(state, "cal", "cal-pricing", "claude", "site", "cal/pricing-copy", "working")
    start_session(state, "cal", "cal-webhooks", "codex", "billing", "cal/stripe-webhooks", "idle")
    save_state(state)
    # First run comes before the seed, and on a busy Mac it can take more than the five minutes after which the
    # server ends a session it hasn't heard from, so these sessions are kept alive from here.
    start_heartbeats(state)


def phase_first_run(state: dict) -> None:
    """First run on a Mac that has never run Cowchat: sign-in through the app's own code, the name, the agents, and
    the wait for the first session, whose room opens when the script starts one."""
    pid = launch(state, None, wait=5)
    wait_for(pid, "Continue with Google")
    capture_both(state, "first-run-sign-in", "First run on a fresh Mac, before sign-in: the signed-out page with "
                 "the server's one provider, Google.", "Launched with no saved account.")
    click(pid, "Continue with Google")
    time.sleep(1.0)
    capture_both(state, "first-run-waiting-for-browser", "Cowchat is waiting for Google sign-in in the browser.",
                 "Pressed Continue with Google in the background. The debug build follows the stand-in's page "
                 "after five seconds instead of opening a browser.")
    wait_for(pid, "What should we call you", 40)
    time.sleep(1.5)
    capture_both(state, "first-run-name", "Setup right after sign-in: the name and username step, filled from the "
                 "Google account: the name, and a username the server made from it.", "Sign-in finished through the "
                 "app's callback and the server's exchange. Continue was pressed with these values; the seed "
                 "later changes the username to @chad, as the person could in Settings.")
    click(pid, "Continue", "button")
    wait_for(pid, "Connect your agents", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-agents", "Setup: Connect your agents, with Claude Code and Codex installed and "
                 "not connected.", "Pressed Continue on the name step, which set up the account's bot.")
    click(pid, "Connect Claude Code", "button")
    wait_for(pid, "Connected", 30)
    time.sleep(1)
    # Codex's Connect asks nothing: it runs the stand-ins' `cowchat-codex install`, `codex app-server daemon start`
    # and `cowchat-codex trust`, whose record says the row now reads Connected.
    click(pid, "Connect Codex", "button")
    wait_for_file(RUN / "app" / ".cowchat" / "codex-hook" / "trusted.json", "Codex's trust record", 30)
    if not gone(pid, "Approves Cowchat's hooks", 15):
        log("warning: the Codex row still shows what Connect does")
    time.sleep(1.5)
    capture_both(state, "first-run-agents-connected", "Setup: Claude Code and Codex both connected.",
                 "Pressed both Connect buttons. Stand-ins for `claude`, `codex` and `cowchat-codex` in the test home "
                 "record the plugin, the hooks and Codex's trust as the real ones do.")
    click(pid, "Continue", "button")
    wait_for(pid, "Waiting for your first session", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-waiting-for-session", "Setup's last step, Start a session: the line that says "
                 "where to run claude or codex, the wait for the first session, and Skip.",
                 "Pressed Continue on the agents step.")
    wait_for_file(RUN / "app" / ".cowchat" / "hosted-bot.json", "the hooks' key", 10)
    start_session(state, SIGNED_IN, "chad-badges", "claude", "cowchat", "chad/inbox-badges", "working")
    opened = appears(pid, "No messages yet", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-done-session-room", "The end of first run, once the first session registered: "
                 "the app opens and joins that session's room.", "Started a Claude Code session with the real CLI and "
                 "the key the app wrote for the hooks, then waited up to 30 seconds for the empty room.",
                 "" if opened else "The empty room's No messages yet did not show within 30 seconds of the session "
                 "registering, so this capture shows where first run was instead.")
    quit_app(state)
    screen(state, "inbox", "inbox-empty", "The Inbox of a new account, with nothing in it.")
    save_state(state)


def phase_seed(state: dict) -> None:
    """Everything the signed-in person sees: friends, a team, sessions live, idle and ended, a shared room, a long
    thread with mentions, code, an attachment and a chart, an invitation, Inbox items and unread rooms."""
    if SIGNED_IN not in state["people"]:
        add_person(state, SIGNED_IN, set_up=False)
    chad, ryan, cal = person_key(SIGNED_IN), person_key("ryan"), person_key("cal")
    ids = {p: state["people"][p]["id"] for p in PEOPLE}
    marks = state.setdefault("ages", [])

    def mark(minutes: float) -> None:
        marks.append({"minutes": minutes, "after": newest_message_rowid()})

    # The username the fixtures use, as Settings > Account would change it.
    social(state, chad, "PATCH", "me", {"display_name": PEOPLE[SIGNED_IN], "handle": SIGNED_IN})
    state["people"][SIGNED_IN]["handle"] = SIGNED_IN

    # Friends.
    request_id = social(state, chad, "POST", "friend-requests", {"handle": "ryan"})["request"]["id"]
    social(state, ryan, "POST", f"friend-requests/{request_id}/accept", {})
    request_id = social(state, cal, "POST", "friend-requests", {"handle": SIGNED_IN})["request"]["id"]
    social(state, chad, "POST", f"friend-requests/{request_id}/accept", {})

    # The team, with everyone sharing their sessions. Making it adds everyone already signed in on the domain.
    team = social(state, chad, "POST", "teams", {"name": "Cowboy", "domain": TEAM_DOMAIN})["team"]["id"]
    state.setdefault("teams", {})["Cowboy"] = team
    for key in (chad, ryan, cal):
        social(state, key, "PUT", "team/sharing", {"sharing": True})

    # Chad's other sessions.
    start_session(state, SIGNED_IN, "chad-reconnect", "codex", "cowchat", "chad/fix-reconnect", "idle")
    start_session(state, SIGNED_IN, "chad-tokens", "claude", "gallop", "chad/tokens-sync", "prompt")
    start_session(state, SIGNED_IN, "chad-release", "codex", "cowchat", "chad/release-notes", "idle")
    # tokens-sync runs in an Orca terminal, as its hook would record it; no other session has a record.
    write_terminal_record(state["sessions"]["chad-tokens"], ORCA_HANDLE)

    # The session room's thread (chad-badges), oldest first.
    badges = state["sessions"]["chad-badges"]["room"]
    mark(118)
    session_says(state, "chad-badges", badges, "Starting on the Inbox badge. Plan: count unread mentions and marked "
                 "messages per account, show the count on the Dock icon, clear it when the Inbox is read.")
    mark(111)
    person_says(state, SIGNED_IN, badges, "Sounds right. Keep invitations in the count too.")
    mark(97)
    session_says(state, "chad-badges", badges, "The badge reads from `InboxStore.unreadCount`:\n\n```swift\n"
                 "var unreadCount: Int {\n    items.filter { !readIDs.contains($0.id) }.count\n}\n```\n\n"
                 "Invitations are items too, so they count.")
    mark(64)
    session_says(state, "chad-badges", badges, "Tests pass (421). Opened PR #128 for review.", pull_request={
        "repository": "cowboyinc/cowchat", "number": 128, "title": "Inbox count on the Dock icon",
        "address": "https://github.com/cowboyinc/cowchat/pull/128"})
    mark(9)
    session_says(state, "chad-badges", badges, "Ready for your review: the Dock badge now matches the Inbox, "
                 "including invitations. Screenshot and test log are in the PR.", marked=True)

    # Cal's pull request, posted in the session's own room, which Chad isn't in, so Team doesn't show it to Chad.
    # Ryan's session posts its pull request in mac-launch, which Chad shares, below.
    mark(70)
    session_says(state, "cal-pricing", state["sessions"]["cal-pricing"]["room"], "Pricing copy updated to the "
                 "three-tier table.", pull_request={"repository": "cowboyinc/site", "number": 342,
                                                    "title": "Pricing page: three tiers",
                                                    "address": "https://github.com/cowboyinc/site/pull/342"})

    # The shared room: Chad and Ryan with a session each, and a long thread.
    launch_room = social(state, chad, "POST", "rooms", {"name": "mac-launch"})["room_id"]
    state["rooms"]["mac-launch"] = launch_room
    social(state, chad, "POST", f"rooms/{launch_room}/agents",
           {"agent_ids": [state["sessions"]["chad-reconnect"]["id"]]})
    invitation = social(state, chad, "POST", f"rooms/{launch_room}/invitations",
                        {"friend_id": ids["ryan"], "proposed_agent_ids": []})
    social(state, ryan, "POST", f"room-invitations/{invitation['id']}/accept",
           {"agent_ids": [state["sessions"]["ryan-search"]["id"]]})
    save_state(state)
    search_pull_request = {"repository": "cowboyinc/cowchat", "number": 126, "title": "Sidebar search matches messages",
                           "address": "https://github.com/cowboyinc/cowchat/pull/126"}
    thread = [
        (52, "person", SIGNED_IN, "Plan for 0.9.17: reconnect fix, sidebar search, Dock badge. Release Thursday?", []),
        (50, "session", "ryan-search", "Search now matches message text as well as room names. Opened PR #126.", [],
         search_pull_request),
        (49, "person", "ryan", "Thursday works. Search is in review, PR 126.", []),
        (47, "session", "chad-reconnect", "Reproduced the reconnect loop: after sleep the socket comes back before "
         "the account refresh, so the first register uses a stale key.", []),
        (44, "session", "chad-reconnect", "Proposed fix, register only after the refresh:\n\n```swift\n"
         "func resume() async {\n    await social.refresh()\n    store.start()\n}\n```", []),
        (41, "person", "ryan", "@chad does that also cover the case where the server restarts while the Mac is "
         "awake?", ["account:" + ids[SIGNED_IN]]),
        (38, "person", SIGNED_IN, "It should. Codex, can you add a test for the restart case?", []),
        (33, "session", "chad-reconnect", "Added `testReconnectAfterServerRestart`. It fails on main and passes "
         "with the fix.", []),
        (29, "session", "ryan-search", "Search timing on a 2,000-room account, before and after the index:", []),
        (28, "chart", "ryan-search", "CI minutes per run, last 6 runs", []),
        (24, "person", "ryan", "That chart is CI time, not search time. Search is under 5 ms either way.", []),
        (19, "file", "chad-reconnect", "Test log for the restart case", []),
        (14, "person", SIGNED_IN, "Good. @ryan can you check the log before we merge?", ["account:" + ids["ryan"]]),
        (11, "person", "ryan", "Looks clean. Merging after CI.", []),
        (6, "person", "ryan", "@chad merged. Can you cut the release notes?", ["account:" + ids[SIGNED_IN]]),
    ]
    assets = RUN / "assets"
    assets.mkdir(parents=True, exist_ok=True)
    openui = assets / "ci-times.openui"
    openui.write_text('root = Stack([title, chart])\ntitle = TextContent("CI minutes per run, last 6 runs", '
                      '"large-heavy")\nchart = BarChart(labels, [s1, s2], "grouped")\nlabels = ["Mon", "Tue", '
                      '"Wed", "Thu", "Fri", "Sat"]\ns1 = Series("Before cache", [14.2, 13.8, 15.1, 14.6, 13.9, '
                      '14.4])\ns2 = Series("With cache", [9.1, 8.7, 8.9, 8.4, 8.8, 8.2])\n')
    png = assets / "ci-times.png"
    if not png.exists():
        run(["pnpm", "--dir", ROOT / "tools" / "cowchat-charts", "render", openui, "--out", png],
            env=dict(child_env(), OPENUI_TELEMETRY_DISABLED="1", DO_NOT_TRACK="1"))
    test_log = assets / "reconnect-restart-test.log"
    test_log.write_text("Test Suite 'ReconnectTests' started\n"
                        "Test Case 'testReconnectAfterSleep' passed (0.412 seconds)\n"
                        "Test Case 'testReconnectAfterServerRestart' passed (1.084 seconds)\n"
                        "Executed 2 tests, with 0 failures in 1.496 seconds\n")
    for minutes, kind, who, text, mentions, *pull_request in thread:
        mark(minutes)
        if kind == "person":
            person_says(state, who, "mac-launch", text, mentions)
        elif kind == "session":
            session_says(state, who, "mac-launch", text, mentions,
                         pull_request=pull_request[0] if pull_request else None)
        elif kind == "chart":
            session = state["sessions"][who]
            cli(state, session["person"], ["send-chart", launch_room, png, "--title", text, "--openui", openui],
                session)
        elif kind == "file":
            session = state["sessions"][who]
            cli(state, session["person"], ["send-file", launch_room, test_log, "--note", text], session)

    # Unread work in Chad's background session rooms.
    mark(26)
    session_says(state, "chad-tokens", state["sessions"]["chad-tokens"]["room"], "Synced 214 colour tokens from "
                 "Gallop. Three changed value; waiting for you to choose whether Hay/600 follows Dash.")
    mark(3)
    session_says(state, "chad-reconnect", state["sessions"]["chad-reconnect"]["room"], "Restart test is in. Want me "
                 "to open the PR now or wait for Ryan's merge?")
    mark(31)
    session_says(state, "chad-release", state["sessions"]["chad-release"]["room"], "Drafted the 0.9.17 notes from "
                 "the merged PRs.")
    end_session(state, "chad-release")

    # Cal invites Chad to a room; the invitation waits in the Inbox.
    pricing = social(state, cal, "POST", "rooms", {"name": "pricing-page"})["room_id"]
    state["rooms"]["pricing-page"] = pricing
    mark(16)
    social(state, cal, "POST", f"rooms/{pricing}/invitations", {"friend_id": ids[SIGNED_IN],
                                                                 "proposed_agent_ids": []})
    # An empty room of Chad's own.
    state["rooms"]["standup"] = social(state, chad, "POST", "rooms", {"name": "standup"})["room_id"]
    save_state(state)
    backdate(state)
    start_heartbeats(state)


def newest_message_rowid() -> int:
    with sqlite3.connect(f"file:{RUN / 'acct' / '.cowchat' / 'cowchat.db'}?mode=ro", uri=True) as db:
        return db.execute("SELECT COALESCE(MAX(rowid),0) FROM messages").fetchone()[0]


def backdate(state: dict) -> None:
    """Spreads the seeded messages over the last two hours: each message gets the age noted before it was sent.
    SQL is used for this only. The server is stopped while the database changes."""
    stop_process(state, "account")
    database = RUN / "acct" / ".cowchat" / "cowchat.db"
    with sqlite3.connect(database) as db:
        marks = state.get("ages", [])
        for index, entry in enumerate(marks):
            upper = marks[index + 1]["after"] if index + 1 < len(marks) else None
            rows = db.execute("SELECT rowid FROM messages WHERE rowid>? AND (? IS NULL OR rowid<=?) ORDER BY rowid",
                              (entry["after"], upper, upper)).fetchall()
            for offset, (rowid,) in enumerate(rows):
                seconds = int(entry["minutes"] * 60) - offset * 7
                db.execute("UPDATE messages SET created_at=strftime('%Y-%m-%dT%H:%M:%fZ','now',?) WHERE rowid=?",
                           (f"-{seconds} seconds", rowid))
        # Sessions started before their first messages; the ended one ended half an hour ago.
        starts = {"chad-badges": 125, "chad-reconnect": 58, "chad-tokens": 40, "chad-release": 90,
                  "ryan-search": 140, "ryan-share": 75, "cal-pricing": 100, "cal-webhooks": 180}
        for label, minutes in starts.items():
            session = state["sessions"].get(label)
            if session:
                db.execute("UPDATE social_sessions SET started_at=strftime('%s','now')-? WHERE id=?",
                           (minutes * 60, session["id"]))
        if "chad-release" in state["sessions"]:
            db.execute("UPDATE social_sessions SET ended_at=strftime('%s','now')-1500 WHERE id=?",
                       (state["sessions"]["chad-release"]["id"],))
        db.execute("UPDATE social_room_invitations SET created_at=datetime('now','-16 minutes') WHERE status='pending'")
        db.execute("UPDATE rooms SET created_at=strftime('%Y-%m-%dT%H:%M:%fZ','now','-3 hours')")
        db.commit()
    start_account_server(state)
    for session in state["sessions"].values():
        presence(state, session)
    save_state(state)


def phase_capture(state: dict) -> None:
    """The main window and every sheet, each opened by a launch argument."""
    sessions = state["sessions"]
    badges = sessions["chad-badges"]["room"]
    screen(state, "inbox", "inbox", "The Inbox with nothing selected: a room invitation from Cal, mentions from "
           "Ryan and a message Chad's session marked for him, and the sidebar's room list with live, idle and unread "
           "rooms.")
    screen(state, f"room:{badges}", "session-room", "A live Claude Code session's room with its thread: a plan, "
           "a code block, a pull request and a message marked for the owner.")
    screen(state, f"allMessages:{badges}", "session-room-all-messages", "The same session room with the room "
           "menu's Show all messages on, so the session's working messages, its code block and its pull request "
           "show.")
    screen(state, "room:mac-launch", "shared-room", "The room Chad shares with Ryan and a session each, as it "
           "opens: what people wrote, with runs of the sessions' messages folded and a lone one shown.")
    screen(state, "allMessages:mac-launch", "shared-room-all-messages", "The shared room's long thread with Show "
           "all messages on: mentions, code blocks, a chart and an attached test log, at the newest message.")
    screen(state, "room:standup", "empty-room", "An empty room Chad made.")
    screen(state, f"addPerson:{badges}", "add-person", "Add person on Chad's live session.")
    screen(state, "people:mac-launch", "room-participants", "The People panel at the right of the shared room Chad "
           "owns: Chad and Ryan, and the two sessions in it.")
    screen(state, f"invites:{badges}", "invites", "Invites for a session room Chad owns, with no invite made yet.")
    screen(state, "newRoom", "new-room", "New room.")
    screen(state, "friends", "friends", "Friends: Ryan and Cal, with Add by handle and Copy link.")
    screen(state, "team", "team", "Team: the Cowboy team's people, each over their branches, with repos, pull "
           "requests and states.")
    # The Inbox with an item selected, after the rooms' captures, so the room shown beside the list changes none of
    # them. Selecting Ryan's mention reads it on the server, so it is marked unread again for the Inbox captures after.
    screen(state, "inbox:mac-launch", "inbox-mention-selected", "The Inbox with Ryan's mention in mac-launch "
           "selected: the list on the left and the mac-launch room on the right.")
    quit_app(state)
    mark_inbox_unread(state, "mac-launch")
    screen(state, "inbox:pricing-page", "inbox-invitation-selected", "The Inbox with Cal's invitation to "
           "pricing-page selected: the list on the left, and who invited Chad with the sessions to join with, Decline "
           "and Join on the right.")
    tokens = sessions["chad-tokens"]["room"]
    screen(state, f"room:{tokens}", "session-room-orca", "Chad's tokens-sync session room. The session waits at a "
           "prompt, and its record in the test home names an Orca terminal.")
    for page, shows in (("account", "Settings, Account."), ("connection", "Settings, Connection."),
                        ("agents", "Settings, Agents, with Claude Code and Codex connected."),
                        ("theme", "Settings, Theme."), ("notifications", "Settings, Notifications."),
                        ("updates", "Settings, Updates.")):
        screen(state, f"settings:{page}", f"settings-{page.lower()}", shows)
    if captured(state, "settings-agents-new-bot"):
        return
    pid = launch(state, "settings:agents", wait=8)
    click(pid, "New bot")
    time.sleep(2)
    capture(state, "settings-agents-new-bot", "Settings, Agents, with New bot's sheet over it. Default window size.",
            "Launched with `-debugScreen settings:agents`, then pressed New bot in the background.")


def phase_join(state: dict) -> None:
    """Join with invite code needs the API-key connection. Settings > Connection sets it up: its Connect, with the
    server's address filled in and no key, has the server mint one."""
    pid = launch(state, "settings:connection", wait=8)
    click(pid, "Connect", "button")
    wait_for(pid, "Disconnect", 30)  # shown once the API-key connection is on
    time.sleep(3)
    capture(state, "settings-connection-api-key", "Settings, Connection, after Connect set up the API-key "
            "connection. Default window size.", "Launched with `-debugScreen settings:connection`, then pressed "
            "Connect with the address the field offered and no key.")
    screen(state, "joinWithCode", "join-with-code", "Join with invite code, from the New menu, once the API-key "
           "connection is connected.")


def phase_dark(state: dict) -> None:
    prefs = SETTINGS
    run(["defaults", "write", prefs, "CowchatMac.appearance", "-string", "dark"])
    badges = state["sessions"]["chad-badges"]["room"]
    for target, slug, shows in (("inbox", "dark-inbox", "Dark mode: the Inbox."),
                                (f"room:{badges}", "dark-session-room", "Dark mode: a session's room."),
                                ("room:mac-launch", "dark-shared-room", "Dark mode: the shared room's thread."),
                                ("friends", "dark-friends", "Dark mode: Friends."),
                                ("team", "dark-team", "Dark mode: Team."),
                                ("newRoom", "dark-new-room", "Dark mode: New room."),
                                ("settings:account", "dark-settings-account", "Dark mode: Settings, Account.")):
        if captured(state, slug):
            continue
        launch(state, target, wait=8, appearance="dark")
        capture(state, slug, shows + " Default window size.", f"Set Theme to Dark in the test settings, then "
                f"launched with `-debugScreen {target}`.")
    run(["defaults", "delete", prefs, "CowchatMac.appearance"], check=False)


# A single run can capture the feed alone or after the ordinary screens. Each Join has its own test account,
# invitation and defaults. No capture has to undo a successful Join or hide sessions that really exist.
FEED = {
    "wake-people:mac-launch": "Chad and Ryan each head a group. Under Chad, inbox-badges says Mentions now, rest "
                              "hourly. Both fix-reconnect and changelog say Mentions only for now. Under Ryan, "
                              "share-sheet says Mentions only and both sidebar-search sessions say Every message. "
                              "No row has a chevron, and sidebar-search-keyboard-shortcuts is cut in its middle.",
    "wake-remove:mac-launch": "Remove from room… asks first: “Remove sidebar-search-keyboard-shortcuts (@ryan) from "
                              "mac-launch?” with Cancel and Remove side by side, over People.",
    "wake-header:inbox-badges": "inbox-badges' own room with People closed. Before the People button, 12 from it, the "
                                "pop-up says Mentions now, rest hourly in quiet text with a chevron and no capsule.",
    "wake-own:inbox-badges": "In the session's own room the pop-up says Mentions now, rest hourly, and People lists Chad "
                             "and under him inbox-badges with the same words and no ⋯. People's label shares its line "
                             "with Add sessions as a text link, with no pill under the header's controls.",
    "add-sessions:mac-launch": "The picker opens inside People with empty rings and Add disabled.",
    "add-many:mac-launch": "Thirty sessions scroll under search and the count. Three are ticked. Add stays visible.",
    "add-filtered:mac-launch": "Each match shows the matching folder or branch. The count shows 7 selected above 1 not shown.",
    "add-error:mac-launch": "The message “mail-drafts ended.” sits beside Add. The other picks remain selected.",
    "join-none:pricing-page": "The row says “Invited you to pricing-page.” under Cal Fisher. Decline and Join sit "
                              "together below Cal's invitation with no session list.",
    "join-many:pricing-page": "Thirty sessions, three selected, beside the Inbox. Decline and Join stay visible.",
    "join-error:pricing-page": "The message “mail-drafts ended.” sits above Decline and Join. Valid picks remain.",
    "join-complete:pricing-page": "The joined room has People open with the admitted sessions and their choices.",
}
# Scenes that change a choice use the menu's own handler once the room or Team is open.
WAKE_CHOICES = {
    "wake-mentions:inbox-badges": "After Mentions only was picked in the header's pop-up, the pop-up and People say "
                                  "Mentions only.",
    "wake-roundup:inbox-badges": "After Mentions now, rest every 30 min was picked, the pop-up and People say it.",
    "wake-all:inbox-badges": "After Every message was picked, the pop-up and People say it.",
    "wake-error:inbox-badges": "Mentions now, rest every 30 min was picked in the pop-up and refused. The pop-up and "
                               "People still say Every message, and “Didn't change. Retry” sits before the pop-up, and "
                               "nowhere else.",
    "wake-codex:fix-reconnect": "Chad's Codex session fix-reconnect has a pop-up with a chevron in its room header. "
                                "The pop-up and People both say Mentions only for now. The saved choice is Every "
                                "message, but the older bridge sends no wake-aware heartbeat.",
    "wake-paused:changelog": "A Claude Code session whose listener sent no wake-aware heartbeat. Its saved choice is "
                             "Every message, so the pop-up and People say Mentions only for now.",
    "wake-team-error:team": "A pick on the first of Chad's Team rows with one live session was refused, so "
                            "“Didn't change. Retry” takes the place of its repo line. Its sidebar cell keeps its time.",
    "wake-team-partial:team": "Chad's release-train row covers two Claude Code sessions and one Codex session. "
                              "One save failed, so “Changed 2 of 3. Retry” takes the place of its repo line.",
    "wake-paused-pick:changelog": "Mentions now, rest every 30 min was picked for changelog, whose listener isn't "
                                  "wake-aware. The pop-up and People still say Mentions only for now, which is what "
                                  "it gets.",
    "wake-sidebar-error:inbox-badges": "A pick from inbox-badges' cell in the sidebar was refused. The cell stays one "
                                       "line, with Retry in the error colour where its time was.",
    "wake-longest:mac-launch": "inbox-badges set to Mentions now, rest every 30 min, the longest words, under its name "
                               "in mac-launch's People, a row with room kept for its ⋯.",
}
FEED.update(WAKE_CHOICES)
# Last, so the other wake captures keep their numbers.
FEED["wake-orca:tokens-sync"] = ("tokens-sync's own room, whose record names an Orca terminal, with People open. The "
                                 "header's right end reads Every message with its chevron, Open in Orca, then the "
                                 "People button, 12 apart, and only the two buttons are filled.")
EXPECTED.update({screen.partition(":")[0]: description for screen, description in FEED.items()})

# Each login is a separate copy of Chad. Only the last invitation is accepted.
JOIN_USERS = {"join-none": "chadmac", "join-many": "chaddev", "join-error": "chadd", "join-complete": "cdepue"}
SESSION_NAMES = (
    "receipt-copy", "search-index", "import-check", "tax-rates", "link-preview", "login-form", "run-history",
    "build-cache", "sidebar-width", "retry-upload", "sync-status", "export-csv", "invite-links", "app-icons",
    "shortcuts", "docs-search", "email-preview", "room-history", "code-blocks", "sort-threads", "trial-period",
    "webhook-log", "update-check", "mobile-layout", "team-roles", "usage-report", "change-plan", "pricing-copy",
    "checkout", "tokens-sync",
)


def feed_home(target: str) -> Path:
    return RUN / "feed" / JOIN_USERS.get(target.partition(":")[0], SIGNED_IN)


def feed_account(state: dict, login: str) -> tuple[str, dict, str]:
    name = PEOPLE.get(login, PEOPLE[SIGNED_IN])
    key = sign_in(state, login, name)["device_key"]
    setup = social(state, key, "POST", "setup", {"display_name": name, "handle": login})["setup"]
    account = social(state, key, "GET", "me")["account"]
    mint = social(state, key, "POST", f"agents/{setup['agent_id']}/credentials", {"mint_only": True})
    if login == SIGNED_IN or login in JOIN_USERS.values():
        # DebugFileCredentialStore holds the base64-encoded SocialSession under the service/account key.
        folder = RUN / "feed" / login / ".cowchat"
        saved = {"endpoint": account_url(state), "deviceKey": key, "scopeId": str(uuid.uuid4()),
                 "account": {"id": account["id"], "handle": account["handle"], "displayName": name}}
        private_write(folder / "debug-credentials.json", json.dumps({
            "inc.cowboy.cowchat.credentials/cowchat-social-session-v1": base64.b64encode(json.dumps(saved).encode()).decode()
        }))
        # The local server writes its key a moment after it answers, so a run straight after start waits for it.
        local_key = RUN / "app" / ".cowchat" / "auth.key"
        for _ in range(50):
            if local_key.is_file():
                break
            time.sleep(0.2)
        private_write(folder / "auth.key", local_key.read_text())
    return key, account, mint["api_key"]


def seed_feed(state: dict) -> None:
    """Use the ordinary rooms when present. A feed-only run makes just the rooms needed here."""
    tokens = {}
    users = {login: feed_account(state, login) for login in (*PEOPLE, *JOIN_USERS.values())}
    chad, ryan, cal = (users[login][0] for login in PEOPLE)

    def invite(owner: str, guest: str, room: str) -> str:
        key, account, _ = users[guest]
        pending = social(state, owner, "POST", "friend-requests", {"handle": account["handle"]})["request"]
        social(state, key, "POST", f"friend-requests/{pending['id']}/accept", {})
        return social(state, owner, "POST", f"rooms/{room}/invitations", {"friend_id": account["id"]})["id"]

    def register(login: str, name: str, harness: str, mode: str = "mentions", *, legacy=False,
                 folder="cowchat", prefix="chad", ended=False, branch=None) -> str:
        key, _, mint = users[login]
        wake = {"mode": mode}
        if mode == "roundup":
            wake["roundup_minutes"] = 60
        previous = next((s for s in state["sessions"].values()
                         if s["person"] == login and s["room"] == name and s["mode"] != "ended"), None)
        if previous:
            session_id = previous["id"]
            token = json.loads(Path(previous["file"]).read_text())["session_token"]
            social(state, key, "PUT", f"sessions/{session_id}/wake", wake)
        else:
            session_id = f"session:{uuid.uuid4()}"
            created = social(state, mint, "POST", "sessions", {
                "id": session_id, "name": name, "harness": harness, "folder": folder,
                "branch": branch or f"{prefix}/{name}", "wake": wake})
            token = created["session_token"]
        if ended:
            social(state, token, "POST", f"sessions/{session_id}/end", {})
        else:
            tokens[session_id] = [token, not legacy]
        return session_id

    def choices(login: str, count: int) -> list[str]:
        rows = []
        for index, name in enumerate(SESSION_NAMES[:count]):
            rows.append(register(login, name, ("codex", "claude")[index % 2],
                                 ("mentions", "roundup", "all")[index % 3],
                                 folder="billing" if index in (0, 3, 20, 26) else "cowchat",
                                 prefix="billing" if index in (12, 28) else "chad"))
        return rows

    def post(session_id: str, room_id: str, content: str) -> None:
        social(state, tokens[session_id][0], "POST", f"sessions/{session_id}/messages",
               {"room_id": room_id, "content": content, "metadata": {"display_external": True}})

    launch_room = state["rooms"].get("mac-launch")
    if not launch_room:
        launch_room = social(state, chad, "POST", "rooms", {"name": "mac-launch"})["room_id"]
        invitation = invite(chad, "ryan", launch_room)
        social(state, ryan, "POST", f"room-invitations/{invitation}/accept", {"agent_ids": []})
    # The older Codex bridge on fix-reconnect and the paused Claude Code listener on changelog send no wake version.
    own = [register("chad", "inbox-badges", "claude", "roundup"),
           register("chad", "fix-reconnect", "codex", "all", legacy=True),
           register("chad", "changelog", "claude", "all", legacy=True)]
    peer = [register("ryan", "sidebar-search", "claude", "all", prefix="ryan"),
            register("ryan", "share-sheet", "codex", prefix="ryan"),
            register("ryan", "sidebar-search-keyboard-shortcuts", "claude", "all", prefix="ryan")]
    for key, ids in ((chad, own), (ryan, peer)):
        social(state, key, "POST", f"rooms/{launch_room}/agents", {"agent_ids": sorted(ids)})
    if "mac-launch" not in state["rooms"]:
        # Give the feed-only run a short thread. Ryan's share-sheet session never posts.
        post(peer[0], launch_room, "Sidebar search now finds messages as well as room names.")
        post(own[1], launch_room, "I tested reconnect after sleep. The room stayed open and the draft was still there.")
        post(own[0], launch_room, "The Dock badge now counts invitations. Reading the last item clears it.")
        badges = next(r["room_id"] for r in social(state, chad, "GET", "rooms")["rooms"]
                      if r["name"] == "inbox-badges")
        post(own[0], badges, "The unread count now matches the Inbox, including pending invitations.")
    social(state, chad, "POST", "agents", {"name": "Release bot", "mint_only": True})
    if "Cowboy" not in state.get("teams", {}):
        # The team, so Team shows Ryan's sessions over Chad's own. Making it adds Ryan, who is on the domain.
        team = social(state, chad, "POST", "teams", {"name": "Cowboy", "domain": TEAM_DOMAIN})["team"]["id"]
        for key in (chad, ryan):
            social(state, key, "PUT", "team/sharing", {"sharing": True})
        state.setdefault("teams", {})["Cowboy"] = team
    chads = choices("chad", 30)
    # tokens-sync runs in an Orca terminal, as its hook would record it, so its room's header holds the pop-up, Open in
    # Orca and People, as the person's own session rooms do.
    write_terminal_record({"id": chads[SESSION_NAMES.index("tokens-sync")], "harness": "claude"}, ORCA_HANDLE,
                          app_home=RUN / "feed" / SIGNED_IN)
    # One branch with two Claude Code sessions with different choices and a Codex session, for Team's partial failure.
    for name, harness, mode in (("release-train", "claude", "all"), ("release-train-docs", "claude", "mentions"),
                                ("release-train-tests", "codex", "mentions")):
        register("chad", name, harness, mode, branch="chad/release-train")
    register("chad", "mail-drafts", "codex", ended=True)

    pricing = state["rooms"].get("pricing-page")
    if not pricing:
        pricing = social(state, cal, "POST", "rooms", {"name": "pricing-page"})["room_id"]
    invitations = {}
    for scene, login in JOIN_USERS.items():
        invitations[scene] = invite(cal, login, pricing)
        if scene == "join-none":
            continue
        ids = choices(login, 30 if scene == "join-many" else 6)
        if scene == "join-error":
            register(login, "mail-drafts", "codex", ended=True)
        if scene == "join-complete":
            social(state, users[login][0], "POST", f"room-invitations/{invitations[scene]}/accept",
                   {"agent_ids": sorted(ids[:3])})
            post(ids[0], pricing, "The receipt now shows the plan name beside the monthly price.")
    private_write(RUN / "feed" / "heartbeats.json", json.dumps(tokens))
    state["feed"] = invitations
    save_state(state)


def feed_heartbeats(state: dict) -> None:
    for session_id, (token, supported) in json.loads((RUN / "feed" / "heartbeats.json").read_text()).items():
        social(state, token, "POST", f"sessions/{session_id}/heartbeat", {"wake_version": 1} if supported else {})


def feed_request(stream, command: str, payload: dict) -> None:
    """Wait for the matching reply, skipping room events and server heartbeat frames."""
    request_id = str(uuid.uuid4())
    stream.write((json.dumps({"id": request_id, "type": command, "payload": payload}) + "\n").encode())
    stream.flush()
    for line in stream:
        frame = json.loads(line)
        if frame.get("reply_to") == request_id:
            if frame["type"] != ("pong" if command == "ping" else "ok"):
                raise SystemExit(f"feed session {command} failed: {frame['type']}")
            return
    raise SystemExit(f"feed session disconnected during {command}")


def connect_feed_sessions(stack: ExitStack) -> list:
    """HTTP heartbeats keep a session live. Room presence also needs a connection to the account server."""
    account = RUN / "acct" / ".cowchat"
    tokens = json.loads((RUN / "feed" / "heartbeats.json").read_text())
    # Read the actual admissions so a resumed run uses the same IDs and metadata. Registration joins the
    # session's own room automatically. Only the shared rooms need an explicit join.
    with closing(sqlite3.connect(f"file:{account / 'cowchat.db'}?mode=ro", uri=True)) as db:
        admitted = db.execute("""
            SELECT s.id, s.name, s.harness, s.folder, s.branch, a.room_id
            FROM social_sessions s JOIN social_admissions a ON a.agent_id = s.id
            WHERE s.ended_at IS NULL AND a.room_id != s.room_id
        """).fetchall()
    streams = {}
    for session_id, name, harness, folder, branch, room_id in admitted:
        if session_id not in tokens:
            continue
        if session_id not in streams:
            sock = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
            sock.settimeout(10)
            sock.connect(str(account / "cowchat.sock"))
            stream = stack.enter_context(sock.makefile("rwb"))
            metadata = json.dumps({"harness": harness, "folder": folder, "branch": branch})
            feed_request(stream, "register", {
                "agent_id": session_id, "name": name, "key": tokens[session_id][0], "reconnect": True,
                "protocol_version": 2, "capabilities": ["cowchat.session.v1:" + metadata]})
            streams[session_id] = stream
        feed_request(streams[session_id], "join_room", {"room_id": room_id})
    return list(streams.values())


# The choices the wake scenes change, as the other captures show them.
SAVED_CHOICES = {"inbox-badges": {"mode": "roundup", "roundup_minutes": 60}, "changelog": {"mode": "all"},
                 "release-train": {"mode": "all"}, "release-train-docs": {"mode": "mentions"},
                 "release-train-tests": {"mode": "mentions"}}


def own_sessions(state: dict) -> tuple[str, dict]:
    """The signed-in person's device key, and their session rooms by name."""
    folder = RUN / "feed" / SIGNED_IN / ".cowchat"
    credentials = json.loads((folder / "debug-credentials.json").read_text())
    saved = json.loads(base64.b64decode(credentials["inc.cowboy.cowchat.credentials/cowchat-social-session-v1"]))
    key = saved["deviceKey"]
    rooms = social(state, key, "GET", "rooms")["rooms"]
    return key, {room["name"]: room for room in rooms
                 if room.get("session") and room["owner_id"] == saved["account"]["id"]}


def restore_wake_choice(state: dict, stack: ExitStack) -> None:
    """The wake scenes change choices through the app. Put back the ones the other captures show when the run ends,
    whether it finished or failed."""
    key, rooms = own_sessions(state)
    for name, wake in SAVED_CHOICES.items():
        if name in rooms:
            stack.callback(social, state, key, "PUT", f"sessions/{rooms[name]['session']['agent_id']}/wake", wake)


def lift_inbox_badges(state: dict) -> None:
    """A new message from inbox-badges in its own room puts its cell first in the sidebar, so the wake scenes show the
    cell whose choice changes, and its Retry."""
    _, rooms = own_sessions(state)
    room = rooms["inbox-badges"]
    session_id = room["session"]["agent_id"]
    token = json.loads((RUN / "feed" / "heartbeats.json").read_text())[session_id][0]
    social(state, token, "POST", f"sessions/{session_id}/messages", {
        "room_id": room["room_id"], "content": "Invitations now leave the count as soon as they are answered.",
        "metadata": {"display_external": True}})


def phase_feed(state: dict, prefix: str = "") -> None:
    """Each file is resumable independently, including a missing narrow image between two completed images. A
    `prefix` keeps only the scenes whose names start with it, as the wake phase keeps the wake choice's."""
    pending = []
    for target in FEED:
        base = target.partition(":")[0]
        if not base.startswith(prefix):
            continue
        for appearance, size, slug in (("light", DEFAULT_SIZE, base), ("light", NARROW_SIZE, base + "-narrow"),
                                       ("dark", DEFAULT_SIZE, "dark-" + base)):
            if not captured(state, slug):
                pending.append((target, appearance, size, slug))
    if not pending:
        return
    if "account_port" not in state or not SECRET.is_file():
        raise SystemExit("Start a fresh run with: python3 scripts/mac-screens.py build start feed stop")
    quit_app(state)
    if not state.get("feed"):
        seed_feed(state)
    feed_heartbeats(state)
    if not started(state, "heartbeat"):
        start_heartbeats(state)
    with ExitStack() as stack:
        streams = connect_feed_sessions(stack)
        restoring = False
        for target, appearance, size, slug in pending:
            if target in WAKE_CHOICES and not restoring:
                restore_wake_choice(state, stack)
                # Once a run, so a resumed run doesn't post it again and every wake capture shows the same thread.
                if not state.get("lifted"):
                    lift_inbox_badges(state)
                    state["lifted"] = True
                    save_state(state)
                restoring = True
            prefs = feed_home(target) / ".cowchat" / "debug-settings"
            run(["defaults", "write", prefs, "CowchatMac.completedOnboardingVersion", "-int", "1"])
            run(["defaults", "write", prefs, "CowchatMac.appearance", "-string", appearance])
            # A choice scene picks a few seconds after its room opens, and its capture waits for the answer.
            launch(state, target, size=size, appearance=appearance, wait=12 if target in WAKE_CHOICES else 7)
            for stream in streams:
                feed_request(stream, "ping", {})
            # A capture narrower than the window at the pixels per point of the run's first capture is the window
            # drawn scaled, as Mission Control draws it, and is taken again.
            points = int(size.partition("x")[0])
            name = capture(state, slug, f"{target.partition(':')[0]}, {appearance}, {size.replace('x', ' × ')}.",
                           f"Launched with `-debugScreen {target}` on its loopback account.",
                           min_width=int(points * state.get("scale", 1)))
            taken = next((entry for entry in state["captures"] if entry["file"] == name), None)
            if taken and "scale" not in state:
                state["scale"] = int(taken["size"].partition("x")[0]) / points
                save_state(state)
            quit_app(state)


def phase_disconnected(state: dict) -> None:
    pid = launch(state, "inbox", wait=8)
    stop_process(state, "account")
    save_state(state)
    time.sleep(12)
    offline = appears(pid, "Offline", 20)
    capture_both(state, "disconnected-account", "The account server stopped while the app runs: the Inbox and "
                 "sidebar after the connection drops.", "Launched on the Inbox, then stopped the account server and "
                 "waited for the sidebar's Offline row.",
                 "" if offline else "The sidebar's Offline row did not show within 32 seconds of the account server "
                 "stopping.")
    stop_process(state, "local")
    save_state(state)
    time.sleep(10)
    capture(state, "disconnected-both", "Both servers stopped: the account server and the stand-in for the local "
            "server. Default window size.", "Then stopped the local server too.")
    quit_app(state)
    start_account_server(state)
    start_local_server(state)
    save_state(state)


def phase_stop(state: dict) -> None:
    quit_app(state)
    for name in ("heartbeat", "account", "local"):
        stop_process(state, name)
    # The logs hold the servers' and the app's output from this run, and the secret was for this run; both go.
    if (RUN / MARKER).is_file():
        remove(RUN / "logs", RUN)
        remove(SECRET, RUN)
    save_state(state)


def phase_manifest(state: dict) -> None:
    write_manifest(state)


PHASES = {
    "build": phase_build, "start": phase_start, "seed-others": phase_seed_others, "first-run": phase_first_run,
    "seed": phase_seed, "capture": phase_capture, "dark": phase_dark, "feed": phase_feed,
    "wake": lambda state: phase_feed(state, prefix="wake-"),
    "disconnected": phase_disconnected,
    "join": phase_join, "stop": phase_stop, "manifest": phase_manifest,
}


def main() -> None:
    names = sys.argv[1:] or ["all"]
    if names == ["heartbeat"]:
        heartbeat_forever(load_state())
        return
    whole_run = names == ["all"]
    if whole_run:
        names = ["build", "start", "seed-others", "first-run", "seed", "capture", "dark", "feed", "disconnected", "join",
                 "stop"]
    state = load_state()
    try:
        for name in names:
            log(f"phase {name}")
            PHASES[name](state)
            save_state(state)
    except BaseException:
        quit_app(state)
        save_state(state)
        raise
    finally:
        # A whole run leaves nothing running, whether it finished or failed.
        if whole_run:
            phase_stop(state)


if __name__ == "__main__":
    main()
