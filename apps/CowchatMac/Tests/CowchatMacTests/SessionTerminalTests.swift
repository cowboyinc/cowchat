import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The session room header's Open in button (Mac feedback plan, T5): the record each hook keeps on this Mac, the
/// checks on the file, the handle and the bundle ID, and Orca's command, here a stand-in, since the real one would
/// change what Orca shows.
@MainActor
final class SessionTerminalTests: XCTestCase {
    private nonisolated static let handle = "term_21cfe9c0-2b37-4baf-b248-b4748fc9c720"
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    /// Where the stand-in `orca` writes each argument it was given, one to a line.
    private var orcaArguments: URL { root.appendingPathComponent("orca-arguments") }
    private var orcaApp: URL { root.appendingPathComponent("Orca.app") }
    private var installed: [String: URL] = [:]
    private var lookedUp: [String] = []
    private var activated: [URL] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SessionTerminalTests-\(UUID().uuidString)")
        for folder in SessionTerminals.folders {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".cowchat/\(folder)"),
                                                    withIntermediateDirectories: true)
        }
        installed = [SessionTerminals.orcaBundleID: orcaApp]
        lookedUp = []
        activated = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func session(_ id: String = "session:mine") -> LiveSession {
        LiveSession(id: id, harness: .claudeCode, folder: "cowchat", branch: "pmandia/fb-orca", state: .working,
                    startedAt: Date(timeIntervalSince1970: 1_796_000_000), roomID: "r-mine")
    }

    /// The app's lookups and Orca's command, with the stand-in `orca` that exits with `status` after `delay` seconds.
    private func terminals(orcaStatus status: Int32 = 0, delay: Double = 0, orcaInstalled: Bool = true,
                           deadline: TimeInterval = 5) throws -> SessionTerminals {
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let orca = bin.appendingPathComponent("orca")
        let script = """
        #!/bin/sh
        for argument in "$@"; do printf '%s\\n' "$argument"; done > '\(orcaArguments.path)'
        sleep \(delay)
        exit \(status)
        """
        try? FileManager.default.removeItem(at: orca)
        if orcaInstalled {
            try script.write(to: orca, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: orca.path)
        }
        var terminals = SessionTerminals(
            home: home,
            orcaCommands: [root.appendingPathComponent("Applications/Orca.app/Contents/Resources/bin/orca"), orca],
            findApplication: { [unowned self] in lookedUp.append($0); return installed[$0] },
            activate: { [unowned self] in activated.append($0) })
        terminals.switchDeadline = deadline
        return terminals
    }

    /// Writes a record as a hook does, as `name` in `folder`, with `mode`.
    @discardableResult
    private func writeRecord(_ record: [String: Any], name: String = UUID().uuidString + ".json",
                             folder: String = "claude-sessions", mode: Int = 0o600) throws -> URL {
        let url = home.appendingPathComponent(".cowchat/\(folder)/\(name)")
        let data = try JSONSerialization.data(withJSONObject: record)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: data,
                                                     attributes: [.posixPermissions: mode]))
        return url
    }

    private func record(id: String = "session:mine", terminal: [String: String]? = ["orca_handle": handle],
                        ended: Bool = false, startedAt: Double = 1_796_000_000) -> [String: Any] {
        var record: [String: Any] = ["id": id, "name": "Claude · cowchat", "folder": "cowchat", "branch": "main",
                                     "session_file": root.appendingPathComponent("never-opened").path,
                                     "started_at": startedAt, "ended": ended]
        if let terminal { record["terminal"] = terminal }
        return record
    }

    private func orcaRan() -> [String]? {
        (try? String(contentsOf: orcaArguments, encoding: .utf8)).map { $0.split(separator: "\n").map(String.init) }
    }

    // MARK: Finding the record

    func testTheSessionsLiveRecordIsFoundInEitherFolderByItsID() async throws {
        let terminals = try terminals()
        try writeRecord(record(id: "session:other", terminal: ["orca_handle": "term_other"]))
        try writeRecord(record(terminal: ["orca_handle": "term_ended"], ended: true, startedAt: 1_796_000_900))
        try writeRecord(record(terminal: ["orca_handle": "term_older"], startedAt: 1_795_000_000))
        try writeRecord(record(terminal: ["orca_handle": Self.handle], startedAt: 1_796_000_000))
        let command = root.appendingPathComponent("bin/orca")
        let target = await terminals.target(for: session())
        XCTAssertEqual(target, .orca(handle: Self.handle, command: command))
        XCTAssertEqual(target?.title, "Open in Orca")

        // A Codex session's record is in its own folder, with the thread beside the ID.
        var codex = record(id: "session:codex", terminal: ["orca_handle": "term_codex-1", "app": "com.stablyai.orca"])
        codex["thread_id"] = UUID().uuidString
        try writeRecord(codex, folder: "codex-sessions")
        let found = await terminals.target(for: session("session:codex"))
        XCTAssertEqual(found, .orca(handle: "term_codex-1", command: command))
        // The cursor files beside the records are not records.
        try writeRecord(["seq": 4], name: "abc.cursor.json", folder: "codex-sessions")
        let again = await terminals.target(for: session("session:codex"))
        XCTAssertEqual(again, found)
    }

    func testAnEndedOrOlderRecordShowsNoButton() async throws {
        let terminals = try terminals()
        try writeRecord(record(ended: true))
        let ended = await terminals.target(for: session())
        XCTAssertNil(ended, "An ended record is skipped")
        // A record an older hook wrote has no terminal.
        try writeRecord(record(terminal: nil))
        let older = await terminals.target(for: session())
        XCTAssertNil(older)
        let unknown = await terminals.target(for: session("session:unknown"))
        XCTAssertNil(unknown)
    }

    // MARK: Refusing a record

    func testALinkToAPrivateRecordIsRefused() async throws {
        let terminals = try terminals()
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        let data = try JSONSerialization.data(withJSONObject: record())
        XCTAssertTrue(FileManager.default.createFile(atPath: elsewhere.path, contents: data,
                                                     attributes: [.posixPermissions: 0o600]))
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".cowchat/claude-sessions/linked.json"), withDestinationURL: elsewhere)
        let target = await terminals.target(for: session())
        XCTAssertNil(target)
        XCTAssertNil(CowchatSessionRecords.privateFileContents(
            home.appendingPathComponent(".cowchat/claude-sessions/linked.json"), userID: getuid()))
        XCTAssertNotNil(CowchatSessionRecords.privateFileContents(elsewhere, userID: getuid()), "The file itself passes")
    }

    func testARecordAGroupOrOthersCanReachIsRefused() async throws {
        let terminals = try terminals()
        for mode in [0o640, 0o620, 0o604, 0o602, 0o666] {
            let url = try writeRecord(record(), mode: mode)
            let target = await terminals.target(for: session())
            XCTAssertNil(target, String(mode, radix: 8))
            try FileManager.default.removeItem(at: url)
        }
        try writeRecord(record(), mode: 0o600)
        let target = await terminals.target(for: session())
        XCTAssertNotNil(target)
    }

    func testARecordSomeoneElseOwnsIsRefused() async throws {
        var terminals = try terminals()
        try writeRecord(record())
        terminals.userID = getuid() + 1
        let target = await terminals.target(for: session())
        XCTAssertNil(target)
    }

    func testWhatIsNotARegularFileIsRefusedWithoutWaiting() async throws {
        let terminals = try terminals()
        let folder = home.appendingPathComponent(".cowchat/claude-sessions")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.json"),
                                                withIntermediateDirectories: false)
        let pipe = folder.appendingPathComponent("pipe.json")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let started = Date()
        let lookup = Task { await terminals.target(for: session()) }
        // A plain open of a pipe waits for a writer. After two seconds the test becomes that writer, so a lookup that
        // waited fails here rather than holding the run.
        let release = Task.detached {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let writer = Darwin.open(pipe.path, O_WRONLY)
            if writer >= 0 { close(writer) }
        }
        let target = await lookup.value
        release.cancel()
        XCTAssertNil(target)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAnOversizedRecordIsRefused() async throws {
        let terminals = try terminals()
        var large = record()
        large["padding"] = String(repeating: "x", count: CowchatSessionRecords.recordSizeLimit)
        try writeRecord(large)
        let target = await terminals.target(for: session())
        XCTAssertNil(target)
    }

    // MARK: The handle and the bundle ID

    func testOnlyOrcasHandleFormAndReverseDNSBundleIDsPass() {
        for handle in ["term_abc", "term_21cfe9c0-2b37-4baf-b248-b4748fc9c720", "term_A-9"] {
            XCTAssertTrue(SessionTerminals.isOrcaHandle(handle), handle)
        }
        for handle in ["term_", "term_abc; open -a Calculator", "--help", "-term_abc", "term_abc def", "term_abc\n",
                       "term_$(id)", "term_ä", "term_a/b", "term_a.b", "TERM_abc", "xterm_abc",
                       "term_" + String(repeating: "a", count: 200), ""] {
            XCTAssertFalse(SessionTerminals.isOrcaHandle(handle), handle)
        }
        for bundleID in ["com.stablyai.orca", "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable"] {
            XCTAssertTrue(SessionTerminals.isBundleID(bundleID), bundleID)
        }
        for bundleID in ["orca", "com..orca", ".com.orca", "com.orca.", "../../Applications/Evil.app", "/Applications",
                         "com.apple.Terminal; rm -rf ~", "com.apple.Términal", "com.apple.Terminal\n", "-a com.x",
                         "com.app_le", String(repeating: "a.", count: 200) + "a", ""] {
            XCTAssertFalse(SessionTerminals.isBundleID(bundleID), bundleID)
        }
    }

    func testAHostileHandleNeverReachesOrca() async throws {
        let terminals = try terminals()
        try writeRecord(record(terminal: ["orca_handle": "term_x; touch /tmp/cowchat-pwned"]))
        let target = await terminals.target(for: session())
        XCTAssertNil(target)
        // With an app beside it, the app opens instead, and Orca's command never runs.
        try writeRecord(record(terminal: ["orca_handle": "--help", "app": "com.stablyai.orca"], startedAt: 1_796_000_100))
        let appFound = await terminals.target(for: session())
        let app = try XCTUnwrap(appFound)
        XCTAssertEqual(app, .app(bundleID: "com.stablyai.orca", name: "Orca"))
        let appOutcome = await terminals.open(app)
        XCTAssertEqual(appOutcome, .opened)
        XCTAssertEqual(activated, [orcaApp])
        XCTAssertNil(orcaRan())
    }

    func testAHostileOrUninstalledBundleIDShowsNoButtonAndIsNeverLookedUp() async throws {
        let terminals = try terminals()
        for (index, app) in ["../../Applications/Evil.app", "com.apple.Terminal; rm -rf ~", "-a"].enumerated() {
            try writeRecord(record(terminal: ["app": app], startedAt: 1_796_000_000 + Double(index)))
            let target = await terminals.target(for: session())
            XCTAssertNil(target, app)
        }
        XCTAssertEqual(lookedUp, [], "Nothing hostile reaches Launch Services")
        try writeRecord(record(terminal: ["app": "com.example.NotInstalled"], startedAt: 1_796_000_100))
        let missing = await terminals.target(for: session())
        XCTAssertNil(missing)
        XCTAssertEqual(lookedUp, ["com.example.NotInstalled"])
    }

    func testAnotherAppOpensByItsBundleIDUnderItsOwnName() async throws {
        let terminals = try terminals()
        let ghostty = root.appendingPathComponent("Ghostty.app")
        try FileManager.default.createDirectory(at: ghostty.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "com.mitchellh.ghostty", "CFBundleName": "Ghostty"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: ghostty.appendingPathComponent("Contents/Info.plist"))
        installed["com.mitchellh.ghostty"] = ghostty
        try writeRecord(record(terminal: ["app": "com.mitchellh.ghostty"]))
        let targetFound = await terminals.target(for: session())
        let target = try XCTUnwrap(targetFound)
        XCTAssertEqual(target.title, "Open in Ghostty")
        let targetOutcome = await terminals.open(target)
        XCTAssertEqual(targetOutcome, .opened)
        XCTAssertEqual(activated, [ghostty])
        XCTAssertNil(orcaRan())
    }

    // MARK: Orca's command

    func testTheSwitchGivesOrcaEachValueAsItsOwnArgumentAndBringsOrcaForward() async throws {
        let terminals = try terminals()
        try writeRecord(record())
        let targetFound = await terminals.target(for: session())
        let target = try XCTUnwrap(targetFound)
        let targetOutcome = await terminals.open(target)
        XCTAssertEqual(targetOutcome, .opened)
        XCTAssertEqual(orcaRan(), ["terminal", "switch", "--terminal", Self.handle])
        XCTAssertEqual(activated, [orcaApp])
    }

    func testAFailedSwitchBringsOrcaForwardAndSaysSo() async throws {
        let terminals = try terminals(orcaStatus: 1)
        try writeRecord(record())
        let targetFound = await terminals.target(for: session())
        let target = try XCTUnwrap(targetFound)
        let targetOutcome = await terminals.open(target)
        XCTAssertEqual(targetOutcome, .failed("Couldn't find this session's terminal in Orca."))
        XCTAssertEqual(orcaRan(), ["terminal", "switch", "--terminal", Self.handle])
        XCTAssertEqual(activated, [orcaApp])
    }

    func testASwitchStillRunningAtTheLimitIsKilledAndFails() async throws {
        let terminals = try terminals(delay: 30, deadline: 0.5)
        try writeRecord(record())
        let targetFound = await terminals.target(for: session())
        let target = try XCTUnwrap(targetFound)
        let started = Date()
        let targetOutcome = await terminals.open(target)
        XCTAssertEqual(targetOutcome, .failed(SessionTerminals.switchFailed))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(activated, [orcaApp])
    }

    func testWithoutOrcasCommandAHandleFallsBackToTheApp() async throws {
        let terminals = try terminals(orcaInstalled: false)
        try writeRecord(record(terminal: ["orca_handle": Self.handle]))
        let alone = await terminals.target(for: session())
        XCTAssertNil(alone, "No command and no app: nothing to open")
        try writeRecord(record(terminal: ["orca_handle": Self.handle, "app": "com.stablyai.orca"],
                               startedAt: 1_796_000_100))
        let app = await terminals.target(for: session())
        XCTAssertEqual(app, .app(bundleID: "com.stablyai.orca", name: "Orca"))
    }

    // MARK: The button

    private func host(_ session: LiveSession?, terminals: SessionTerminals) throws -> (SheetHost<AnyView>, ChatStore) {
        let suite = "SessionTerminalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: .local)
        let view = AnyView(SessionTerminalButton(session: session)
            .environmentObject(store)
            .environment(\.sessionTerminals, terminals))
        return (SheetHost(view, size: CGSize(width: 200, height: 60)), store)
    }

    private func until(_ seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testTheButtonOpensTheSessionsOrcaTab() async throws {
        try writeRecord(record())
        let (host, store) = try host(session(), terminals: try terminals())
        try await until { host.settle(for: 0.02); return host.labels == ["Open in Orca"] }
        XCTAssertEqual(host.labels, ["Open in Orca"])
        try host.press("Open in Orca")
        try await until { host.settle(for: 0.02); return !activated.isEmpty }
        XCTAssertEqual(orcaRan(), ["terminal", "switch", "--terminal", Self.handle])
        XCTAssertNil(store.errorMessage)
    }

    func testAFailedSwitchFromTheButtonSaysSo() async throws {
        try writeRecord(record())
        let (host, store) = try host(session(), terminals: try terminals(orcaStatus: 1))
        try await until { host.settle(for: 0.02); return host.labels == ["Open in Orca"] }
        try host.press("Open in Orca")
        try await until { host.settle(for: 0.02); return store.errorMessage != nil }
        XCTAssertEqual(store.errorMessage, "Couldn't find this session's terminal in Orca.")
        XCTAssertEqual(activated, [orcaApp])
    }

    /// A session that ends between the button's drawing and its press has no live record when pressed, so the press
    /// opens nothing and the button goes, with no error (Codex, 7).
    func testARecordThatEndsBeforeThePressOpensNothingAndHidesTheButton() async throws {
        let file = try writeRecord(record())
        let (host, store) = try host(session(), terminals: try terminals())
        try await until { host.settle(for: 0.02); return host.labels == ["Open in Orca"] }
        let ended = try JSONSerialization.data(withJSONObject: record(ended: true))
        try ended.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try host.press("Open in Orca")
        try await until(1) { host.settle(for: 0.02); return host.labels.isEmpty }
        XCTAssertEqual(host.labels, [], "The button goes")
        XCTAssertNil(orcaRan(), "Orca's switch never ran with the old handle")
        XCTAssertEqual(activated, [], "Nothing came forward")
        XCTAssertNil(store.errorMessage)
    }

    func testNoSessionOrNoRecordShowsNoButton() async throws {
        let (none, _) = try host(nil, terminals: try terminals())
        none.settle(for: 0.3)
        XCTAssertEqual(none.labels, [])
        try writeRecord(record(terminal: nil))
        let (older, _) = try host(session(), terminals: try terminals())
        older.settle(for: 0.3)
        XCTAssertEqual(older.labels, [])
    }

    // MARK: The room header

    /// The real room page for one of the person's own session rooms, with the button in its header, saved in light and
    /// dark when `COWCHAT_SHEET_SNAPSHOTS` names a folder.
    func testTheSessionRoomsHeaderShowsTheButton() async throws {
        let server = AccountServer()
        addTeardownBlock { server.close() }
        let me = SocialAccount(id: "me", handle: "patrick", displayName: "Patrick")
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"patrick","display_name":"Patrick"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"""
            {"rooms":[{"room_id":"r-mine","name":"fb-orca","owner_id":"me","kind":"session",
              "session":{"agent_id":"session:mine","harness":"claude-code","folder":"cowchat","branch":"pmandia/fb-orca",
                "state":"working","started_at":"2026-12-08T09:00:00Z","ended_at":null}}]}
            """#)
        }
        let room = Room(roomID: "r-mine", name: "fb-orca", description: nil, parentID: nil,
                        createdAt: "2026-12-08T09:00:00Z", createdBy: "me", visibility: "private",
                        lastActivity: "2026-12-08T09:20:00Z", memberCount: nil, encrypted: false)
        let team = Room(roomID: "r-team", name: "release", description: nil, parentID: nil,
                        createdAt: "2026-12-08T09:00:00Z", createdBy: "me", visibility: "private",
                        lastActivity: "2026-12-08T09:20:00Z", memberCount: nil, encrypted: false)
        let connection = MockRoomConnection()
        connection.listedRooms = [room, team]
        connection.historiesByRoom["r-mine"] = try [
            ("me-1", "me", "Patrick", "person", "Add the button that opens this session's terminal."),
            ("s-1", "session:mine", "fb-orca", "agent", "The hooks now record the Orca handle. The Mac app reads it."),
        ].enumerated().map { index, message in
            let wire: [String: Any] = ["message_id": message.0, "room_id": "r-mine", "agent_id": message.1,
                                       "agent_name": message.2, "content": message.4,
                                       "metadata": ["sender_kind": message.3],
                                       "timestamp": "2026-12-08T09:1\(index):00Z", "seq": index + 1]
            return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection,
                                                  credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        let store = try XCTUnwrap(workspace.accountGlobal)
        await workspace.social.refresh()
        try await until { workspace.liveSessions.session(inRoom: "r-mine") != nil && store.connectionStatus.isConnected }
        await workspace.select(room: room, on: .accountGlobal)
        try await until { store.messages.count == 2 }
        XCTAssertEqual(workspace.activeServer, .accountGlobal)

        try writeRecord(record())
        let terminals = try terminals()
        func page(_ room: Room) -> AnyView {
            AnyView(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                .environmentObject(store)
                .environmentObject(workspace)
                .environmentObject(workspace.liveSessions)
                .environment(\.sessionTerminals, terminals))
        }
        let host = SheetHost(page(room), size: CGSize(width: 760, height: 360))
        try await until { host.settle(for: 0.02); return host.labels.contains("Open in Orca") }
        let button = try host.action("Open in Orca")
        XCTAssertGreaterThan(button.frame.minX, 500, "At the header's trailing end")
        XCTAssertGreaterThan(button.frame.minY, 360 - 58, "In the header")
        try host.snapshot("room-session-open-in-orca")

        // A session started outside Orca names its app, here Terminal.
        let terminalApp = root.appendingPathComponent("Terminal.app")
        try FileManager.default.createDirectory(at: terminalApp.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Terminal"], format: .xml, options: 0)
            .write(to: terminalApp.appendingPathComponent("Contents/Info.plist"))
        installed["com.apple.Terminal"] = terminalApp
        try writeRecord(record(terminal: ["app": "com.apple.Terminal"], startedAt: 1_796_000_100))
        let app = SheetHost(page(room), size: CGSize(width: 760, height: 360))
        try await until { app.settle(for: 0.02); return app.labels.contains("Open in Terminal") }
        XCTAssertTrue(app.labels.contains("Open in Terminal"), "\(app.labels)")
        try app.snapshot("room-session-open-in-terminal")

        // A room that isn't a session's has no button.
        let other = SheetHost(page(team), size: CGSize(width: 760, height: 360))
        other.settle(for: 0.3)
        XCTAssertFalse(other.labels.contains { $0.hasPrefix("Open in") }, "\(other.labels)")
    }
}
