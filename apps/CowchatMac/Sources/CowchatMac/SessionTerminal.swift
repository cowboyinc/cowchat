import AppKit
import CowchatKit
import Darwin
import os
import SwiftUI

/// Where one of the person's own live sessions runs, from the record its hook keeps on this Mac
/// (`plugins/cowchat-claude/hooks/session.py` and `plugins/cowchat-codex/hooks/session.py`), and how the session room's
/// header brings it forward: Orca's tab by the terminal handle Orca gave it, or else the app the session started in.
struct SessionTerminals {
    /// What the header's button opens.
    enum Target: Equatable {
        /// An Orca tab, which `orca terminal switch` run from `command` shows.
        case orca(handle: String, command: URL)
        /// An installed app, brought forward by its bundle ID.
        case app(bundleID: String, name: String)

        var title: String {
            switch self {
            // copy:
            case .orca: return "Open in Orca"
            // copy:
            case .app(_, let name): return "Open in \(name)"
            }
        }
    }

    enum Outcome: Equatable {
        case opened
        case failed(String)
    }

    /// What a live record says of its session's terminal, before any of it is checked.
    struct Recorded: Equatable {
        var orcaHandle: String?
        var app: String?
    }

    /// The hooks' record folders under `~/.cowchat`: the Claude Code plugin's and the Codex hook's.
    static let folders = ["claude-sessions", "codex-sessions"]
    /// A record is a few hundred bytes, so a file larger than this isn't one.
    static let recordSizeLimit = 64 * 1024
    static let orcaBundleID = "com.stablyai.orca"
    static let orcaAppCommand = URL(fileURLWithPath: "/Applications/Orca.app/Contents/Resources/bin/orca")
    // copy:
    static let switchFailed = "Couldn't find this session's terminal in Orca."

    /// The folder that holds `.cowchat`.
    var home: URL
    /// Where Orca's command is looked for, in order.
    var orcaCommands: [URL]
    /// Who a record must belong to.
    var userID: uid_t = getuid()
    /// An installed app's location by its bundle ID.
    var findApplication: (String) -> URL?
    /// Brings an app forward, opening it if it isn't running.
    var activate: (URL) -> Void
    /// How long `orca terminal switch` may run before it is killed and counts as failed.
    var switchDeadline: TimeInterval = 5

    /// The app's own: the home its hooks write under, Orca's app and then each folder on `PATH`, and Launch Services.
    static var system: SessionTerminals {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let onPath = path.split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("orca") }
        return SessionTerminals(
            home: SystemAgentHookInstaller.defaultHome,
            orcaCommands: [orcaAppCommand] + onPath,
            findApplication: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
            activate: { url in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            })
    }

    /// What the button opens for a session: its Orca tab when its record has a handle in Orca's form and Orca's
    /// command is here, or else the app its record names when that is a bundle ID of an installed app. Nil when no
    /// live record for the session passes its checks, as for one an older hook wrote.
    @MainActor
    func target(for session: LiveSession) async -> Target? {
        let home = home
        let userID = userID
        let agentID = session.id
        let recorded = await Task.detached {
            Self.recordedTerminal(forAgent: agentID, home: home, userID: userID)
        }.value
        guard let recorded else { return nil }
        if let handle = recorded.orcaHandle, Self.isOrcaHandle(handle), let command = orcaCommand() {
            return .orca(handle: handle, command: command)
        }
        if let bundleID = recorded.app, Self.isBundleID(bundleID), let url = findApplication(bundleID) {
            return .app(bundleID: bundleID, name: Self.appName(at: url))
        }
        return nil
    }

    /// Brings the target forward. An Orca tab is shown with `orca terminal switch`, and Orca comes forward either
    /// way; when the switch fails, the outcome says the session's terminal couldn't be found.
    @MainActor
    func open(_ target: Target) async -> Outcome {
        switch target {
        case .app(let bundleID, _):
            if let url = findApplication(bundleID) { activate(url) }
            return .opened
        case .orca(let handle, let command):
            let switched = await Self.runSwitch(command, handle: handle, deadline: switchDeadline)
            if let orca = findApplication(Self.orcaBundleID) { activate(orca) }
            return switched ? .opened : .failed(Self.switchFailed)
        }
    }

    /// The first of `orcaCommands` that is an executable file.
    private func orcaCommand() -> URL? {
        orcaCommands.first { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
                && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    // MARK: The records

    /// What the newest live record for `agentID` says of its terminal. Files are named by a keyed hash of the harness's
    /// session ID, so each record is read and matched by its `id`. Ended records are skipped, and the session file a
    /// record names is never opened.
    static func recordedTerminal(forAgent agentID: String, home: URL, userID: uid_t) -> Recorded? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var newest: (startedAt: Double, recorded: Recorded)?
        for folder in folders {
            let directory = home.appendingPathComponent(".cowchat").appendingPathComponent(folder)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
                guard let data = privateFileContents(directory.appendingPathComponent(name), userID: userID),
                      let record = try? decoder.decode(Record.self, from: data),
                      record.id == agentID, record.ended != true, let terminal = record.terminal else { continue }
                let startedAt = record.startedAt ?? 0
                if newest.map({ startedAt > $0.startedAt }) ?? true {
                    newest = (startedAt, Recorded(orcaHandle: terminal.orcaHandle, app: terminal.app))
                }
            }
        }
        return newest?.recorded
    }

    /// A file's bytes, read only when it opens without following a link and, once open, is a regular file that
    /// `userID` owns, that no group or other user can read or write, and that is no larger than `recordSizeLimit`.
    /// It opens without waiting, so a pipe in a record's place is refused rather than read.
    static func privateFileContents(_ url: URL, userID: uid_t) -> Data? {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == userID,
              status.st_mode & 0o077 == 0, status.st_size <= off_t(recordSizeLimit) else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count <= recordSizeLimit {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data.count <= recordSizeLimit ? data : nil
    }

    private struct Record: Decodable {
        struct Terminal: Decodable {
            let orcaHandle: String?
            let app: String?
        }

        let id: String?
        let ended: Bool?
        let startedAt: Double?
        let terminal: Terminal?
    }

    // MARK: The checks

    /// Orca's form for a terminal handle: `term_` and then letters, digits and dashes.
    static func isOrcaHandle(_ value: String) -> Bool {
        let prefix = "term_"
        guard value.hasPrefix(prefix), value.utf8.count <= 128 else { return false }
        let rest = value.utf8.dropFirst(prefix.utf8.count)
        return !rest.isEmpty && rest.allSatisfy(isLetterDigitOrDash)
    }

    /// A bundle ID in reverse-DNS form: two or more parts of letters, digits and dashes, joined by dots.
    static func isBundleID(_ value: String) -> Bool {
        guard value.utf8.count <= 255 else { return false }
        let parts = value.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(isLetterDigitOrDash) }
    }

    private static func isLetterDigitOrDash(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }

    /// An installed app's name as its bundle gives it, or its file's name.
    static func appName(at url: URL) -> String {
        let bundle = Bundle(url: url)
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            let value = bundle?.localizedInfoDictionary?[key] ?? bundle?.infoDictionary?[key]
            if let name = value as? String, !name.isEmpty { return name }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    // MARK: Orca's command

    /// Runs `orca terminal switch --terminal <handle>` with each value its own argument and no shell, and says whether
    /// it exited 0 within `deadline` seconds. One still running then is killed and counts as failed.
    static func runSwitch(_ command: URL, handle: String, deadline: TimeInterval) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = command
            process.arguments = ["terminal", "switch", "--terminal", handle]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            let timedOut = OSAllocatedUnfairLock(initialState: false)
            let killer = DispatchWorkItem {
                guard process.isRunning else { return }
                timedOut.withLock { $0 = true }
                kill(process.processIdentifier, SIGKILL)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline, execute: killer)
            process.waitUntilExit()
            killer.cancel()
            return !timedOut.withLock { $0 } && process.terminationReason == .exit && process.terminationStatus == 0
        }.value
    }
}

private struct SessionTerminalsKey: EnvironmentKey {
    static var defaultValue: SessionTerminals { .system }
}

extension EnvironmentValues {
    /// How the session room's header finds and opens a session's terminal. Tests give their own.
    var sessionTerminals: SessionTerminals {
        get { self[SessionTerminalsKey.self] }
        set { self[SessionTerminalsKey.self] = newValue }
    }
}

/// The session room header's Open in button: for one of the person's own live sessions, its Orca tab, or the app it
/// started in. It shows nothing in any other room, or for a session with no record that passes the checks, and then
/// takes no width, so the controls beside it keep their gap.
struct SessionTerminalButton: View {
    /// The room's session, when the room is one of the person's own live session rooms.
    let session: LiveSession?
    /// The space before the button while it shows.
    var leadingGap: CGFloat = 0
    @EnvironmentObject private var store: ChatStore
    @Environment(\.sessionTerminals) private var terminals
    /// What the last read of the records found, and for which session.
    @State private var found: (sessionID: String, target: SessionTerminals.Target)?
    @State private var isOpening = false

    /// The target for the session shown now, never one read for a room shown before.
    private var target: SessionTerminals.Target? {
        guard let found, found.sessionID == session?.id else { return nil }
        return found.target
    }

    var body: some View {
        ZStack {
            if let target {
                Button(target.title) { open() }
                    .buttonStyle(CowchatPillButtonStyle())
                    .lineLimit(1)
                    .fixedSize()
                    .macAccessibleAction(label: target.title) { open() }
                    .padding(.leading, leadingGap)
            }
        }
        // A session's state and start change as it works and resumes, and a resume writes its record again, perhaps
        // from another terminal, so the records are read again each time.
        .task(id: session) {
            guard let session else { return }
            let target = await terminals.target(for: session)
            found = target.map { (session.id, $0) }
        }
    }

    private func open() {
        guard let session, target != nil, !isOpening else { return }
        isOpening = true
        Task {
            // The record may have changed since it was read, as when the session resumed in another tab. With no live
            // record now, as when the session ended, the button goes and nothing opens.
            guard let current = await terminals.target(for: session) else {
                if found?.sessionID == session.id { found = nil }
                isOpening = false
                return
            }
            let outcome = await terminals.open(current)
            isOpening = false
            if case .failed(let message) = outcome { store.errorMessage = message }
        }
    }
}
