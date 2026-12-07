#!/usr/bin/env python3
"""Run the real CowchatMac debug build against servers on this Mac, seed realistic data and capture every screen.

    python3 scripts/mac-screens.py all          # build, start, seed, capture, stop
    python3 scripts/mac-screens.py <phase>...   # build start seed-others first-run seed capture dark disconnected
                                                # join stop, or manifest to write manifest.md again

Everything runs under target/: the servers, the app's HOME, the people's CLI homes and the captures, which land in
target/mac-screens/ with manifest.md. Nothing touches the person's own ~/.cowchat, ~/.claude, ~/.codex, Keychain or
the released app's settings: the app runs with a test HOME and the debug-only settings described in
apps/CowchatKit/Sources/CowchatKit/DebugLoopback.swift, and the account server with the loopback stand-in for GitHub
in crates/cowchat-server/src/social/debug_oauth.rs. Port 9229 is never used.

The app is never brought forward: it launches with -debugNoActivate, screens open through -debugScreen, first run is
driven through `orca computer` in the background, and captures read each window with `screencapture -l`.

Each run makes a random secret for the server's stand-in for GitHub, keeps it in a 0600 file in the run's folder and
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
# The run's secret for the server's stand-in for GitHub, in the account server's own test home.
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


# MARK: State

def load_state() -> dict:
    return json.loads(STATE.read_text()) if STATE.exists() else {}


def save_state(state: dict) -> None:
    RUN.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps(state, indent=2))
    STATE.chmod(0o600)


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

/// The share of an image's pixels that are mostly opaque, from a sample of them.
func solid(_ image: CGImage) -> Double {
    let width = image.width, height = image.height
    guard width > 0, height > 0, let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4 * width,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let data = context.data else { return 0 }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = data.bindMemory(to: UInt8.self, capacity: 4 * width * height)
    var seen = 0, opaque = 0, index = 3
    while index < 4 * width * height {
        seen += 1
        if bytes[index] > 128 { opaque += 1 }
        index += 4 * 13
    }
    return Double(opaque) / Double(max(seen, 1))
}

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
    // With a fourth argument `menu`, it first waits up to 6 seconds for a menu window and captures a quarter of a
    // second after one shows, since a click anywhere on the screen closes it.
    let pid = Int32(args[2])!
    let output = URL(fileURLWithPath: args[3])
    func visible() -> [[String: Any]] {
        windows(of: pid).filter { layer($0) >= 0 && bounds($0).width > 30 && bounds($0).height > 30 }
    }
    var mine = visible()
    if args.count > 4 && args[4] == "menu" {
        let deadline = Date().addingTimeInterval(6)
        while !mine.contains(where: { layer($0) > 0 }) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            mine = visible()
        }
        Thread.sleep(forTimeInterval: 0.25)
        mine = visible()
    }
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
    // The windows over the main one are read first, since a menu can close at any moment.
    let over = stack.filter { number($0) != number(main) }.map { ($0, shot($0)) }
    guard let base = shot(main) else { json(["error": "capture failed"]); exit(1) }
    var images: [(CGRect, CGImage)] = [(mainFrame, base)]
    // A window whose image is its own size (a menu or popover) is drawn over the main one. macOS sometimes reads a
    // menu together with the window under it, as one image covering both; that image, cut to the main window, is
    // used whole. A sheet's image is the whole window again, already in the main window's image. Each drawn window
    // is listed with the share of its pixels that are solid, so an empty window can be told from a drawn menu.
    let scale = CGFloat(base.width) / mainFrame.width
    func fits(_ image: CGImage, _ frame: CGRect) -> Bool {
        abs(CGFloat(image.width) - frame.width * scale) < 3 && abs(CGFloat(image.height) - frame.height * scale) < 3
    }
    var drawn: [[String: Any]] = []
    for (window, image) in over {
        guard let image else { continue }
        let frame = bounds(window), both = bounds(window).union(mainFrame)
        if fits(image, frame) {
            images.append((frame, image))
            drawn.append(["layer": layer(window), "solid": solid(image), "with_window": false])
        } else if layer(window) > 0, fits(image, both), let whole = image.cropping(to: CGRect(
            x: (mainFrame.minX - both.minX) * scale, y: (mainFrame.minY - both.minY) * scale,
            width: CGFloat(base.width), height: CGFloat(base.height))) {
            images = [(mainFrame, whole)]
            drawn.append(["layer": layer(window), "solid": solid(whole), "with_window": true])
        }
    }
    let width = base.width, height = base.height
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for (frame, image) in images {
        let x = (frame.minX - mainFrame.minX) * scale
        let top = (frame.minY - mainFrame.minY) * scale
        let place = CGRect(x: x, y: CGFloat(height) - top - CGFloat(image.height),
                           width: CGFloat(image.width), height: CGFloat(image.height))
        context.draw(image, in: place)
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
    json(["drawn": drawn, "width": width, "height": height, "black": bright < 50])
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
# Stands in for Codex in the test home.
exit 0
"""

STUB_BRIDGE = """#!/bin/sh
# Stands in for cowchat-codex in the test home: `install` adds the SessionStart hook as the real bridge does. Codex
# then waits for the person to trust it.
if [ "$1" = install ]; then
  mkdir -p "$HOME/.codex"
  printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"python3 %s/.cowchat/codex-hook/session.py start"}]}]}}' \\
    "$HOME" > "$HOME/.codex/hooks.json"
fi
exit 0
"""


def run(command: list, env: dict | None = None, check: bool = True,
        cwd: Path | None = None) -> subprocess.CompletedProcess:
    result = subprocess.run([str(c) for c in command], env=env, cwd=cwd, text=True, capture_output=True)
    if check and result.returncode != 0:
        raise SystemExit(f"command failed ({result.returncode}): {' '.join(map(str, command[:6]))}…\n"
                         f"{result.stdout[-2000:]}\n{result.stderr[-2000:]}")
    return result


def phase_build(state: dict) -> None:
    own_folder(RUN)  # the window helper is built into it
    log("building cowchat-server and cowchat (debug)")
    cargo = Path.home() / ".cargo" / "bin" / "cargo"
    run([cargo, "build", "-p", "cowchat-server", "-p", "cowchat-cli"], cwd=ROOT)
    charts = ROOT / "apps" / "CowchatMac" / "Sources" / "CowchatMac" / "Bundled" / "Charts"
    if not any(charts.glob("*")):
        log("bundling the Mac chart viewer")
        run(["pnpm", "--dir", ROOT / "tools" / "cowchat-charts", "install", "--frozen-lockfile"], cwd=ROOT)
        run(["node", ROOT / "tools" / "cowchat-charts" / "bundle-mac.mjs"], cwd=ROOT)
    log("building CowchatMac (debug)")
    env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
    run(["swift", "build"], env=env, cwd=ROOT / "apps" / "CowchatMac")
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
    env = dict(os.environ, HOME=str(acct), RUST_LOG="warn",
               COWCHAT_SOCIAL_PUBLIC_ORIGIN=f"http://127.0.0.1:{port}/",
               COWCHAT_DEBUG_FAKE_OAUTH=f"{SIGNED_IN}:{PEOPLE[SIGNED_IN]}",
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
        return status == 200 and isinstance(body, dict) and body.get("providers") == ["github"]

    await_server(state, "account", process, port, answers)


def start_local_server(state: dict) -> None:
    app = RUN / "app"
    (app / ".cowchat").mkdir(parents=True, exist_ok=True)
    port = state["local_port"]
    logfile = private_log("local-server.log")
    process = subprocess.Popen(
        [SERVER, "serve", "--tcp", f"127.0.0.1:{port}", "--socket", app / ".cowchat" / "cowchat.sock"],
        env=dict(os.environ, HOME=str(app), RUST_LOG="warn"), stdout=logfile, stderr=logfile,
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
    for folder in ("acct", "app", "ryan", "cal", "assets", "logs"):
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
    """Signs in through the server's stand-in for GitHub as the app does, following the browser's redirects."""
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    status, start, _ = request(state, "POST", "/auth/social/start",
                               body={"provider": "github", "code_challenge": challenge, "callback_port": 49233})
    assert status == 200, start
    authorize = urllib.parse.urlsplit(start["authorization_url"])
    query = authorize.query + "&" + urllib.parse.urlencode({"login": login, "name": name})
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
    env = dict(os.environ, HOME=str(home(person)))
    env.pop("COWCHAT_URL", None)
    env.pop("COWCHAT_AGENT_ID", None)
    env.pop("CODEX_SESSION_ID", None)
    env.pop("COWCHAT_SESSION_FILE", None)
    env.pop("COWCHAT_ROOM_KEY", None)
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


def heartbeat_forever(state: dict) -> None:
    """Keeps the live sessions alive and their state shown: the server ends a session it hasn't heard from in five
    minutes. `start_heartbeats` runs it in its own process."""
    while True:
        for session in load_state().get("sessions", {}).values():
            presence(state, session)
        time.sleep(45)


def start_heartbeats(state: dict) -> None:
    stop_process(state, "heartbeat")
    logfile = private_log("heartbeat.log")
    process = subprocess.Popen([sys.executable, str(SCRIPT), "heartbeat"], stdout=logfile, stderr=logfile,
                               start_new_session=True)
    remember(state, "heartbeat", process, "heartbeat")


# MARK: The app

def app_env(state: dict) -> dict:
    env = dict(os.environ)
    for name in ("COWCHAT_URL", "COWCHAT_AGENT_ID", "COWCHAT_SESSION_FILE", "CODEX_SESSION_ID", "COWCHAT_ROOM_KEY",
                 "CLAUDE_CONFIG_DIR", "CODEX_HOME"):
        env.pop(name, None)
    env.update(HOME=str(RUN / "app"), COWCHAT_DEBUG_SERVER=account_url(state),
               COWCHAT_DEBUG_LOCAL_PORT=str(state["local_port"]), COWCHAT_DEBUG_FAKE_OAUTH_SECRET=oauth_secret())
    return env


def tool(*args) -> dict | list:
    result = run([TOOL, *args], check=False)
    return json.loads(result.stdout) if result.stdout.strip() else {}


def launch(state: dict, screen: str | None = None, size: str = DEFAULT_SIZE, wait: float = 6.0) -> int:
    quit_app(state)
    front_before = tool("frontmost")
    args = [APP, "-debugNoActivate", "-debugWindowSize", size, "-ApplePersistenceIgnoreState", "YES",
            "-NSAppSleepDisabled", "YES"]
    if screen:
        args += ["-debugScreen", screen]
    logfile = private_log("app.log")
    logfile.write(f"\n--- launch {screen or 'plain'} {size} ---\n")
    logfile.flush()
    process = subprocess.Popen([str(a) for a in args], env=app_env(state), stdout=logfile, stderr=logfile,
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


def captured(state: dict, slug: str) -> bool:
    """Whether this run already holds a capture by that name, so a phase run again picks up where it stopped."""
    return any(entry["file"][3:-4] == slug for entry in state["captures"])


MENU_NOTES = {
    False: "The menu was read on its own and drawn over the window. Read alone, its material comes out grey; on "
           "screen it is lighter glass that blurs the window behind it.",
    True: "macOS read the menu together with the window under it, so the menu's material blurs the app's own window, "
          "as on screen.",
}


def capture(state: dict, slug: str, shows: str, how: str, note: str = "", menu: bool = False) -> str | None:
    """Captures the app's window into the next numbered file. With `menu`, a capture with no menu drawn over the
    window (it closed before its own window was read) is deleted and None is returned, so it can be tried again. The
    menu's window is larger than the menu and clear around it, so a drawn New menu read alone has about a fifth of
    its pixels solid and an empty window has none. The note then says how the menu was read."""
    number = len(state["captures"]) + 1
    name = f"{number:02d}-{slug}.png"
    result = tool("capture", str(app_pid(state)), str(OUT / name), *(["menu"] if menu else []))
    if not isinstance(result, dict) or result.get("error"):
        raise SystemExit(f"capture {name} failed: {result}")
    if result.get("black"):
        raise SystemExit(f"capture {name} came out black: the screen is locked. Stopping.")
    if menu:
        menus = [w for w in result.get("drawn", []) if w["layer"] > 0 and w["solid"] > 0.05]
        if not menus:
            (OUT / name).unlink(missing_ok=True)
            return None
        note = MENU_NOTES[menus[0]["with_window"]]
    state["captures"].append({"file": name, "shows": shows, "how": how, "note": note,
                              "size": f"{result['width']}x{result['height']} px"})
    save_state(state)
    write_manifest(state)
    log(f"captured {name}")
    return name


def capture_both(state: dict, slug: str, shows: str, how: str, note: str = "") -> None:
    capture(state, slug, shows + " Default window size, 1080 × 740.", how, note)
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
    "GitHub's own consent page. The debug build opens no browser; the server's stand-in answers at once.",
    "Mac notification banners. A bare `swift build` binary is not an app bundle, so the app turns its notification "
    "centre off (`SocialNotifications.swift:134`); Settings, Notifications shows Allow notifications for that reason.",
    "First run in dark mode. First run follows the system appearance, not the app's Theme setting, and the system was "
    "in light mode.",
    "Narrow versions of the New menu, the Codex confirmation, the New bot sheet and the dark captures: the window was "
    "only captured at its default size for those.",
]

# What was noticed in each capture, by its name without the number, added to the manifest. Written after looking at
# the captures; it describes what shows and does not judge the design.
NOTES: dict[str, str] = {
    "first-run-sign-in": "The page offers one door, GitHub, because the server lists only that provider.",
    "first-run-waiting-for-browser": "The door shows a spinner and Waiting for your browser; no browser opened, "
    "because the debug build follows the stand-in's page itself.",
    "first-run-name": "The username field is filled with Chad-DePue, which the server made from the GitHub name; the "
    "tick shows it is available.",
    "first-run-agents": "Both rows offer Connect because stand-ins for `claude` and `codex` are in the test home's "
    "`.local/bin`.",
    "first-run-codex-confirm": "The confirmation is a system alert drawn over a dimmed window. Neither button shows "
    "as the default one because the window is not key.",
    "first-run-agents-connected": "Codex reads Trust in Codex with an Open Codex button because Codex.app is "
    "installed on this Mac; without it the row would say Start Codex to trust.",
    "first-run-done-session-room": "Six seconds after the session registered, the window showed the Inbox with the "
    "new session's room inbox-badges in the sidebar, not the room itself. In a rehearsal run of the same script an "
    "hour earlier, first run ended on the room (No messages yet, Copy connect prompt).",
    "inbox-empty": "Mark all read is shown, disabled, with nothing to mark.",
    "inbox": "The sidebar lists General and lobby first: they are the local server's rooms, which it made when it "
    "started minutes earlier. Session rooms carry a laptop icon and other account rooms a globe; inbox-badges shows a "
    "spinner (working), tokens-sync a warning triangle (waiting at a prompt), and unread rooms an orange dot. The "
    "Inbox's mention rows drop the leading @chad from the message.",
    "session-room": "The session's working messages are folded into 1 agent message and 2 agent messages; only "
    "Chad's reply and the message the session marked for him show. Messages from the session are named by the "
    "room, inbox-badges, and the header reads Claude · cowchat · @chad active.",
    "session-room-all-messages": "With every message shown, the code block sits behind Show full response and an "
    "ellipsis, and the pull request shows as a card. Agents' messages are in a lighter grey than people's.",
    "shared-room": "The newest message is at the bottom; the first visible message slides under the header, so its "
    "name line is cut off.",
    "shared-room-narrow": "After the window narrowed, the feed no longer reaches the newest message.",
    "shared-room-all-messages": "The chart and the attached log show in full. The seed has Ryan's session post a CI "
    "time chart after saying it would show search timing, and Ryan points that out; the mismatch is in the seed "
    "text, not the app.",
    "empty-room": "The header says No agents connected. The room was made three hours ago by the seed's clock.",
    "add-person": "Both friends are listed; Add is disabled until one is picked.",
    "room-participants": "The sheet lists the bot by its internal name, Chad_DePue_bot, under Approve additional "
    "agents. Remove agent is offered for Ryan's session sidebar-search as well as Chad's own. The room behind shows "
    "every message, because Show all messages was turned on for it in an earlier capture and is kept.",
    "invites": "No invite has been minted for this room.",
    "new-room": "Where is set to Account; Create is disabled until a name is typed.",
    "new-menu": "Join with invite code is disabled because the API-key connection is off. The sidebar is in name "
    "order in this capture only. The sidebar freezes its order while the pointer is over it (`frozenActivity`, "
    "ContentView.swift:645), and for this capture the window took pointer events so the menu could open; that is "
    "the likely cause.",
    "new-menu-api-key": "Join with invite code is highlighted because the real pointer passed over the open menu.",
    "settings-agents-new-bot": "The name field is filled with Chad_DePue_bot, the name of the bot the account "
    "already has, and Create is enabled.",
    "settings-connection-api-key": "The API key field is masked. Global rooms · API key now reads Connected; the key "
    "the server minted gave no extra rooms.",
    "dark-shared-room": "The chart keeps its light background in dark mode; it is the PNG the session sent.",
    "friends": "There are no pending friend requests, so the page lists only the two friends.",
    "team": "Ryan's and Cal's rows show no pull request number, although their sessions sent one; only Chad's own "
    "rows show #128 and an arrow that opens the room. The ended session release-notes is not listed.",
    "settings-account": "The name field's text is selected because the field has focus when the sheet opens.",
    "settings-connection": "The API key field is cut off at the bottom of the page and the Connect button is below "
    "it, out of view; the page scrolls.",
    "settings-agents": "The Bots list shows Chad_DePue_bot, the account's bot from setup.",
    "settings-roomicons": "Initials is chosen, but the sidebar shows laptop and globe marks, not initials.",
    "settings-notifications": "Allow notifications shows because a bare `swift build` binary has no notification "
    "centre (see Not captured); an installed app would show its real permission state.",
    "settings-updates": "The version after Cowchat is empty and both switches are off and disabled, because the "
    "debug binary has no Info.plist and Sparkle runs only in the installed app.",
    "settings-whatsnew": "The newest entry is 0.9.13 from 19 October; the app is 0.9.16.",
    "whats-new": "The same entries as Settings, What's new, in a sheet with its own close button.",
    "dark-inbox": "The sidebar and toolbar are near black, the Inbox page a dark brown.",
    "disconnected-account": "With the account server stopped, every account room shows a red globe with a "
    "disconnected mark and its age; unread dots and session states are gone. The Inbox still shows its four items "
    "and no banner says the account is offline.",
    "disconnected-both": "With the local server stopped too, General and lobby show a red laptop with a warning "
    "mark. Nothing else on the page changes.",
    "join-with-code": "The sheet has one field and Join, disabled until a code is typed.",
}


def write_manifest(state: dict) -> None:
    lines = ["# CowchatMac screens", "",
             "The real CowchatMac debug build, signed in through its own sign-in code to a `cowchat-server` built "
             "from `pmandia/mac-ui-audit`, both on this Mac. Captured by `scripts/mac-screens.py`. "
             f"The signed-in person is {PEOPLE[SIGNED_IN]} (@{SIGNED_IN}); the other people are "
             "Ryan Chan (@ryan) and Cal Fisher (@cal).", "",
             "Each PNG is one window read from its own backing store with `screencapture -o -x -l<id>`. A sheet, "
             "popover or menu is a separate window, so it is drawn over the main window at its place. The app was "
             "never brought forward, so the traffic lights are grey and no control shows focus.", ""]
    for entry in state["captures"]:
        slug = entry["file"][3:-4]
        seen = NOTES.get(slug) or NOTES.get(slug.removesuffix("-narrow"))
        noticed = " ".join(n for n in (entry.get("note"), seen) if n)
        lines.append(f"## {entry['file']}")
        lines.append("")
        lines.append(f"- Shows: {entry['shows']}")
        lines.append(f"- Reached: {entry['how']}")
        if noticed:
            lines.append(f"- Noticed: {noticed}")
        lines.append("")
    missed = list(state.get("missed", {}).values())
    lines += ["## Not captured", ""] + [f"- {item}" for item in NOT_CAPTURED + missed] + [""]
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


def phase_first_run(state: dict) -> None:
    """First run on a Mac that has never run Cowchat: sign-in through the app's own code, the name, the agents, and
    the wait for the first session, whose room opens when the script starts one."""
    pid = launch(state, None, wait=5)
    wait_for(pid, "Continue with GitHub")
    capture_both(state, "first-run-sign-in", "First run on a fresh Mac, before sign-in: the signed-out page with "
                 "the server's one provider, GitHub.", "Launched with no saved account.")
    click(pid, "Continue with GitHub")
    time.sleep(1.0)
    capture_both(state, "first-run-waiting-for-browser", "Sign-in under way: the GitHub door waits for the browser.",
                 "Pressed Continue with GitHub in the background. The debug build follows the stand-in's page "
                 "after five seconds instead of opening a browser.")
    wait_for(pid, "What should we call you", 40)
    time.sleep(1.5)
    capture_both(state, "first-run-name", "Setup right after sign-in: the name and username step, filled from the "
                 "GitHub account: the name, and a username the server made from it.", "Sign-in finished through the "
                 "app's callback and the server's exchange. Continue was pressed with these values; the seed "
                 "later changes the username to @chad, as the person could in Settings.")
    click(pid, "Continue", "button")
    wait_for(pid, "Connect your agents", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-agents", "Setup: Connect your agents, with Claude Code and Codex installed and "
                 "not connected.", "Pressed Continue on the name step, which set up the account's bot.")
    click(pid, "Connect", "button")  # Claude Code's row comes first
    wait_for(pid, "Connected", 30)
    time.sleep(1)
    click(pid, "Connect", "button")  # Codex's
    wait_for(pid, "Start Codex service", 15)
    time.sleep(1)
    capture(state, "first-run-codex-confirm", "Setup: the confirmation Codex's Connect asks for before it installs "
            "hooks and starts a service.", "Pressed Connect on Claude Code, then on Codex.")
    # The dialog is a sheet the accessibility tree doesn't list; Return presses its default button, Install hooks
    # and start service.
    reply = orca("press-key", "--app", f"pid:{pid}", "--key", "Return", "--no-screenshot")
    if not reply.get("ok"):
        raise SystemExit(f"Return on the Codex dialog failed: {reply}")
    wait_for(pid, "trust", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-agents-connected", "Setup: Claude Code connected and Codex waiting for the person "
                 "to trust its hooks.", "Pressed both Connect buttons. Stand-ins for `claude`, `codex` and "
                 "`cowchat-codex` in the test home record the plugin and the hook as the real ones do.")
    click(pid, "Continue", "button")
    wait_for(pid, "Waiting for your first session", 30)
    time.sleep(1.5)
    capture_both(state, "first-run-waiting-for-session", "Setup's last step: Start Claude Code or Codex, waiting for "
                 "the first session.", "Pressed Continue on the agents step.")
    hosted = RUN / "app" / ".cowchat" / "hosted-bot.json"
    for _ in range(50):
        if hosted.exists():
            break
        time.sleep(0.2)
    else:
        raise SystemExit("the app never wrote the hooks' key to the test home")
    start_session(state, SIGNED_IN, "chad-badges", "claude", "cowchat", "chad/inbox-badges", "working")
    time.sleep(6)
    capture_both(state, "first-run-done-session-room", "The end of first run, six seconds after the first "
                 "session registered, when the app opens that session's room.", "Started a Claude Code session with "
                 "the real CLI and the key the app wrote for the hooks.")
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

    # The team, with everyone sharing their sessions.
    team = social(state, chad, "POST", "rooms", {"name": "Cowboy", "kind": "team"})["room_id"]
    state["rooms"]["Cowboy"] = team
    for person, key in (("ryan", ryan), ("cal", cal)):
        invitation = social(state, chad, "POST", f"rooms/{team}/invitations",
                            {"friend_id": ids[person], "proposed_agent_ids": []})
        social(state, key, "POST", f"room-invitations/{invitation['id']}/accept", {"agent_ids": []})
    for key in (chad, ryan, cal):
        social(state, key, "PUT", "team/sharing", {"sharing": True})

    # Chad's other sessions.
    start_session(state, SIGNED_IN, "chad-reconnect", "codex", "cowchat", "chad/fix-reconnect", "idle")
    start_session(state, SIGNED_IN, "chad-tokens", "claude", "gallop", "chad/tokens-sync", "prompt")
    start_session(state, SIGNED_IN, "chad-release", "codex", "cowchat", "chad/release-notes", "idle")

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

    # Ryan's and Cal's pull requests, for the Team page.
    mark(80)
    session_says(state, "ryan-search", state["sessions"]["ryan-search"]["room"], "Search now matches message text "
                 "as well as room names.", pull_request={"repository": "cowboyinc/cowchat", "number": 126,
                                                          "title": "Sidebar search matches messages",
                                                          "address": "https://github.com/cowboyinc/cowchat/pull/126"})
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
    thread = [
        (52, "person", SIGNED_IN, "Plan for 0.9.17: reconnect fix, sidebar search, Dock badge. Release Thursday?", []),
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
            env=dict(os.environ, OPENUI_TELEMETRY_DISABLED="1", DO_NOT_TRACK="1"))
    test_log = assets / "reconnect-restart-test.log"
    test_log.write_text("Test Suite 'ReconnectTests' started\n"
                        "Test Case 'testReconnectAfterSleep' passed (0.412 seconds)\n"
                        "Test Case 'testReconnectAfterServerRestart' passed (1.084 seconds)\n"
                        "Executed 2 tests, with 0 failures in 1.496 seconds\n")
    for minutes, kind, who, text, mentions in thread:
        mark(minutes)
        if kind == "person":
            person_says(state, who, "mac-launch", text, mentions)
        elif kind == "session":
            session_says(state, who, "mac-launch", text, mentions)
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
    screen(state, "inbox", "inbox", "The Inbox with a room invitation from Cal, mentions from Ryan and a message "
           "Chad's session marked for him, and the sidebar's room list with live, idle and unread rooms.")
    screen(state, f"room:{badges}", "session-room", "A live Claude Code session's room with its thread: a plan, "
           "a code block, a pull request and a message marked for the owner.")
    screen(state, f"allMessages:{badges}", "session-room-all-messages", "The same session room with the room "
           "menu's Show all messages on, so the session's working messages, its code block and its pull request "
           "show.")
    screen(state, "room:mac-launch", "shared-room", "The room Chad shares with Ryan and a session each, as it "
           "opens: what people wrote, with the sessions' messages folded.")
    screen(state, "allMessages:mac-launch", "shared-room-all-messages", "The shared room's long thread with Show "
           "all messages on: mentions, code blocks, a chart and an attached test log, at the newest message.")
    screen(state, "room:standup", "empty-room", "An empty room Chad made.")
    screen(state, f"addPerson:{badges}", "add-person", "Add person on Chad's live session.")
    screen(state, "people:mac-launch", "room-participants", "The shared room's people: Chad, Ryan and the two "
           "sessions in it.")
    screen(state, f"invites:{badges}", "invites", "Invites for a session room Chad owns.")
    screen(state, "newRoom", "new-room", "New room.")
    new_menu(state)
    screen(state, "friends", "friends", "Friends: Ryan and Cal, with Add by handle and Copy link.")
    screen(state, "team", "team", "Team: the Cowboy team's people and their sessions, with pull requests.")
    for page, shows in (("account", "Settings, Account."), ("connection", "Settings, Connection."),
                        ("agents", "Settings, Agents, with Claude Code connected and Codex waiting for trust."),
                        ("theme", "Settings, Theme."), ("roomIcons", "Settings, Room icons."),
                        ("notifications", "Settings, Notifications."), ("updates", "Settings, Updates."),
                        ("whatsNew", "Settings, What's new.")):
        screen(state, f"settings:{page}", f"settings-{page.lower()}", shows)
    screen(state, "whatsNew", "whats-new", "What's New, from the Help menu's What's New in Cowchat.")
    if captured(state, "settings-agents-new-bot"):
        return
    pid = launch(state, "settings:agents", wait=8)
    click(pid, "New bot")
    time.sleep(2)
    capture(state, "settings-agents-new-bot", "Settings, Agents, with New bot's sheet over it. Default window size.",
            "Launched with `-debugScreen settings:agents`, then pressed New bot in the background.",
            "A bot's Connect shows a newly minted key in a sheet like this one; it was not captured, so no key is "
            "kept in a file.")


def capture_menu(state: dict, slug: str, shows: str, how: str) -> None:
    """The toolbar's New menu. The debug build opens it with a click event of its own and closes it after four
    seconds, so it is captured as soon as it shows. The menu also closes when the person clicks anywhere or switches
    apps, so a capture without the menu is tried again, and after 20 tries the run goes on without it and the
    manifest says so."""
    if captured(state, slug) or slug in state.get("missed", {}):
        return
    for _ in range(20):
        launch(state, "newMenu", wait=0.2)
        if capture(state, slug, shows, how, menu=True):
            return
    state.setdefault("missed", {})[slug] = (
        f"{shows.split('.')[0]}. The menu closed before each of 20 captures in this run; it closes when the person "
        "clicks or switches apps while it is open.")
    log(f"note: {slug} not captured; the menu closed before each of 20 captures")
    save_state(state)
    write_manifest(state)


def new_menu(state: dict) -> None:
    capture_menu(state, "new-menu", "The toolbar's New menu, open over the Inbox. Default window size.",
                 "Launched with `-debugScreen newMenu`, which hands the window a click on the New button.")


def phase_join(state: dict) -> None:
    """Join with invite code needs the API-key connection. Settings > Connection sets it up: its Connect, with the
    server's address filled in and no key, has the server mint one."""
    pid = launch(state, "settings:connection", wait=8)
    click(pid, "Connect", "button")
    wait_for(pid, "Save and reconnect", 30)
    time.sleep(3)
    capture(state, "settings-connection-api-key", "Settings, Connection, after Connect set up the API-key connection "
            "(Global rooms · API key). Default window size.", "Launched with `-debugScreen settings:connection`, "
            "then pressed Connect with the address the field offered and no key.")
    screen(state, "joinWithCode", "join-with-code", "Join with invite code, from the New menu, once the API-key "
           "connection is connected.")
    capture_menu(state, "new-menu-api-key", "The New menu with the API-key connection connected, so Join with "
                 "invite code is enabled. Default window size.", "Launched with `-debugScreen newMenu` after the step "
                 "above.")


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
        launch(state, target, wait=8)
        capture(state, slug, shows + " Default window size.", f"Set Theme to Dark in the test settings, then "
                f"launched with `-debugScreen {target}`.")
    run(["defaults", "delete", prefs, "CowchatMac.appearance"], check=False)


def phase_disconnected(state: dict) -> None:
    launch(state, "inbox", wait=8)
    stop_process(state, "account")
    save_state(state)
    time.sleep(12)
    capture_both(state, "disconnected-account", "The account server stopped while the app runs: the Inbox and "
                 "sidebar after the connection drops.", "Launched on the Inbox, then stopped the account server.")
    stop_process(state, "local")
    save_state(state)
    time.sleep(10)
    capture(state, "disconnected-both", "Both servers stopped: the account server and the stand-in for the local "
            "server.", "Then stopped the local server too.")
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
    "seed": phase_seed, "capture": phase_capture, "dark": phase_dark, "disconnected": phase_disconnected,
    "join": phase_join, "stop": phase_stop, "manifest": phase_manifest,
}


def main() -> None:
    names = sys.argv[1:] or ["all"]
    if names == ["heartbeat"]:
        heartbeat_forever(load_state())
        return
    whole_run = names == ["all"]
    if whole_run:
        names = ["build", "start", "seed-others", "first-run", "seed", "capture", "dark", "disconnected", "join",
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
