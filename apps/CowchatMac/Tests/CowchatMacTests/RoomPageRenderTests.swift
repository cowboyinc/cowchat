import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Renders of the screens the room page and sidebar round changed (Patrick's notes of 8 Dec), in light and dark, saved
/// only when `COWCHAT_SHEET_SNAPSHOTS` names a folder (`SheetHost.snapshot`). Without it, each test only lays its
/// screen out.
@MainActor
final class RoomPageRenderTests: XCTestCase {
    func testHarnessMarksAtThePlaceSlotsSizesAndAt24() throws {
        let marks = HStack(spacing: 24) {
            ForEach([16, 18, 24] as [CGFloat], id: \.self) { size in
                VStack(spacing: 12) {
                    HarnessMark(harness: .claudeCode, size: size)
                    HarnessMark(harness: .codex, size: size)
                }
            }
        }
        .padding(20)
        .frame(width: 200, height: 120)
        .background(SemanticColor.surface400)
        try SheetHost(marks, size: CGSize(width: 200, height: 120)).snapshot("harness-marks")
    }

    /// The sidebar's cells for each kind of room, as the list draws them on the sidebar's Surface/400: live sessions'
    /// rooms with their harness's mark, working, waiting, idle and selected; rooms people share, unread and read; an
    /// API-key room while its connection is down and once it has failed; and rooms on this Mac, up and failed.
    func testTheSidebarsCellsForEachKindOfRoom() throws {
        func cell(_ name: String, _ icon: SidebarPlaceIcon, connection: SidebarConnection = .up, mark: SidebarMark? = nil,
                  time: String = "14m", unread: Bool = false, selected: Bool = false) -> some View {
            SidebarCell(name: name, placeIcon: icon, connection: connection, mark: mark, time: time, isUnread: unread,
                        isSelected: selected, open: {}, menu: { EmptyView() })
        }
        let list = VStack(alignment: .leading, spacing: 2) {
            cell("inbox-badges", .session(.claudeCode), mark: .working)
            cell("parity-sign-in", .session(.codex), mark: .waiting("Codex"))
            cell("fix-reconnect", .session(.claudeCode), selected: true)
            cell("sidebar-search", .session(.codex), time: "1h")
            cell("mac-launch", .people, unread: true)
            cell("Cowboy", .people, time: "3h")
            cell("junction", .onlineDown, connection: .offline, time: "2h")
            cell("district", .onlineFailed, connection: .failed, time: "5h")
            cell("scratch", .thisMac, time: "1d")
            cell("lobby", .thisMacFailed, connection: .failed, time: "")
        }
        .padding(8)
        .frame(width: 280, height: 400, alignment: .top)
        .background(SemanticColor.surface400)
        try SheetHost(list, size: CGSize(width: 280, height: 400)).snapshot("sidebar-cells")
    }

    // MARK: The room page

    private let chad = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let ryan = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")

    /// The Join sheet's sessions with none picked, one picked, and more than five, where the more row follows the
    /// sessions directly now that "No session" is gone.
    func testTheJoinSheetsSessions() throws {
        let renzo = SocialAccount(id: "renzo", handle: "renzo", displayName: "Renzo Bianchi")
        let invitation = SocialRoomInvitation(id: "invitation", roomId: "room", roomName: "Release planning", from: renzo,
                                              to: chad, proposedAgents: [], members: [renzo], agents: [],
                                              historyPolicy: "full", encrypted: false, slackConnected: false,
                                              status: "pending")
        let names = ["fix-reconnect", "sidebar-search", "inbox-badges", "parity-sign-in", "tokens-sync", "mac-launch",
                     "release-notes"]
        let sessions = names.enumerated().map { index, name in
            LiveSession(id: name, harness: index.isMultiple(of: 2) ? .claudeCode : .codex,
                        folder: index < 3 ? "cowchat" : "dashboard", branch: "chad/\(name)",
                        startedAt: Date().addingTimeInterval(Double(-index) * 600))
        }
        func sheet(_ sessions: [LiveSession], picked: String?) -> some View {
            SocialInvitationReview(invitation: invitation, sessions: sessions, sessionName: { $0.baseName },
                                   selectedSession: .constant(picked), busy: false, error: nil, onCancel: {},
                                   onDecline: {}, onAccept: {})
        }
        try SheetHost(sheet(Array(sessions.prefix(2)), picked: nil), size: CGSize(width: 480, height: 290))
            .snapshot("join-two-sessions")
        try SheetHost(sheet(Array(sessions.prefix(2)), picked: "sidebar-search"), size: CGSize(width: 480, height: 290))
            .snapshot("join-two-sessions-picked")
        try SheetHost(sheet(sessions, picked: "inbox-badges"), size: CGSize(width: 480, height: 470))
            .snapshot("join-seven-sessions")
    }

    /// Chad signed in on a fake account server with three rooms: mac-launch, which he shares with Ryan and both their
    /// sessions; standup, empty; and inbox-badges, his Claude Code session's room, whose session is `session`.
    private func signedIn(on server: AccountServer, session: String,
                          messages: @escaping (String, String) -> [[String: Any]] = messages) async throws
        -> (WorkspaceStore, ChatStore) {
        let account = { (person: SocialAccount) in
            #"{"id":"\#(person.id)","handle":"\#(person.handle)","display_name":"\#(person.displayName)"}"#
        }
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"],"sender_stamps":true}"#) }
        server.routes["GET /social/v1/me"] = { [chad] _ in (200, #"{"account":\#(account(chad)),"identities":[]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"{"rooms":[{"room_id":"mac-launch","name":"mac-launch","owner_id":"chad","kind":"chat","session":null},{"room_id":"standup","name":"standup","owner_id":"chad","kind":"chat","session":null},{"room_id":"inbox-badges","name":"inbox-badges","owner_id":"chad","kind":"session","session":\#(session)}]}"#)
        }
        let agents = #"[{"id":"s-fix","owner_id":"chad","name":"fix-reconnect","discoverable":false},{"id":"s-search","owner_id":"ryan","name":"sidebar-search","discoverable":false}]"#
        server.routes["GET /social/v1/rooms/mac-launch/participants"] = { [chad, ryan] _ in
            (200, #"{"room_id":"mac-launch","name":"mac-launch","owner_id":"chad","history_policy":"full","encrypted":false,"slack_connected":false,"members":[\#(account(chad)),\#(account(ryan))],"agents":\#(agents)}"#)
        }
        server.routes["GET /social/v1/rooms/inbox-badges/participants"] = { [chad] _ in
            (200, #"{"room_id":"inbox-badges","name":"inbox-badges","owner_id":"chad","history_policy":"full","encrypted":false,"slack_connected":false,"members":[\#(account(chad))],"agents":[{"id":"s-inbox","owner_id":"chad","name":"inbox-badges","discoverable":false}]}"#)
        }
        let connection = RenderConnection(messages: messages)
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection,
                                                  credentials: .signedIn(chad, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        let store = try XCTUnwrap(workspace.accountGlobal)
        for _ in 0..<200 where !store.connectionStatus.isConnected { try await Task.sleep(nanoseconds: 5_000_000) }
        return (workspace, store)
    }

    /// Each room's history, with `me` standing for the Mac's own agent ID.
    private nonisolated static func messages(_ roomID: String, me: String) -> [[String: Any]] {
        let now = Date()
        func at(_ minutesAgo: Double) -> String {
            ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
        }
        func message(_ seq: Int, _ agent: String, _ name: String, _ text: String, kind: String,
                     forPeople: Bool? = nil, minutesAgo: Double) -> [String: Any] {
            var metadata: [String: Any] = ["sender_kind": kind]
            if let forPeople { metadata["display_external"] = forPeople }
            return ["message_id": "\(roomID)-\(seq)", "room_id": roomID, "agent_id": agent, "agent_name": name,
                    "content": text, "metadata": metadata, "timestamp": at(minutesAgo), "seq": seq]
        }
        switch roomID {
        case "mac-launch":
            return [
                message(1, "mac-ryan", "Ryan Chan", "The badge counts look right on my side. Can someone check the "
                        + "reconnect after sleep?", kind: "person", minutesAgo: 42),
                message(2, "s-fix", "fix-reconnect", "Reading the reconnect path now.", kind: "agent",
                        forPeople: false, minutesAgo: 40),
                message(3, me, "Chad DePue", "@fix-reconnect take the sleep case first.", kind: "person",
                        minutesAgo: 38),
                message(4, "s-fix", "fix-reconnect", "Tried a fix, the test still fails.", kind: "agent",
                        forPeople: false, minutesAgo: 30),
                message(5, "s-fix", "fix-reconnect", "Second attempt passes locally.", kind: "agent",
                        forPeople: false, minutesAgo: 25),
                message(6, "s-fix", "fix-reconnect", "The app reconnects after sleep now. The test covers a 30 second "
                        + "sleep and a network change.", kind: "agent", forPeople: true, minutesAgo: 20),
                message(7, "mac-ryan", "Ryan Chan", "Nice. I'll try it on my laptop tonight.", kind: "person",
                        minutesAgo: 12),
            ]
        case "inbox-badges":
            return [
                message(1, me, "Chad DePue", "Make the Dock badge count invitations too.", kind: "person",
                        minutesAgo: 15),
                message(2, "s-inbox", "inbox-badges", "Counting invitations in the badge now.", kind: "agent",
                        forPeople: false, minutesAgo: 14),
                message(3, "s-inbox", "inbox-badges", "The badge counts open invitations, and a test covers it.",
                        kind: "agent", forPeople: true, minutesAgo: 3),
            ]
        default:
            return []
        }
    }

    private func room(_ id: String) -> Room {
        Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z", createdBy: nil,
             visibility: "private", lastActivity: nil, memberCount: nil, encrypted: false)
    }

    /// The room as the main card shows it at `width`, with the People panel open or closed, saved as `name` when one
    /// is given.
    @discardableResult
    private func render(_ roomID: String, in workspace: WorkspaceStore, store: ChatStore, width: CGFloat = 800,
                        people: Bool = false, name: String?) async throws -> SheetHost<some View> {
        workspace.showRoomPeople(people, keep: false)
        let room = room(roomID)
        await workspace.select(room: room, on: .accountGlobal)
        for _ in 0..<200 where store.isLoadingMessages { try await Task.sleep(nanoseconds: 5_000_000) }
        let host = SheetHost(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                                .environmentObject(store)
                                .environmentObject(workspace)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: width, height: 640))
        for _ in 0..<200 where people && workspace.participants[roomID] == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        host.settle(for: 0.6)
        if let name { try host.snapshot(name) }
        return host
    }

    /// The shared room with the People panel closed and open, beside the feed at 1100 and over it at 760, and a
    /// session's room while its session works and once it has ended.
    func testTheRoomPage() async throws {
        let server = AccountServer()
        defer { server.close() }
        let live = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":null,"state":"working"}"#
        let (workspace, store) = try await signedIn(on: server, session: live)
        try await render("mac-launch", in: workspace, store: store, name: "room-shared")
        try await render("mac-launch", in: workspace, store: store, width: 1100, people: true,
                         name: "room-shared-people-beside")
        try await render("mac-launch", in: workspace, store: store, width: 760, people: true,
                         name: "room-shared-people-over")
        try await render("inbox-badges", in: workspace, store: store, name: "room-session-working")
        try await render("inbox-badges", in: workspace, store: store, width: 1100, people: true,
                         name: "room-session-people")

        let endedServer = AccountServer()
        defer { endedServer.close() }
        let ended = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":"2026-12-08T10:00:00Z","state":"idle"}"#
        let (endedWorkspace, endedStore) = try await signedIn(on: endedServer, session: ended)
        try await render("inbox-badges", in: endedWorkspace, store: endedStore, name: "room-session-ended")
    }

    /// A room with no messages: its one line, and Copy invite for an agent as the secondary pill, which is no louder
    /// than the line (Fable, 9).
    func testTheEmptyRoomsButtonIsTheSecondaryPill() async throws {
        let server = AccountServer()
        defer { server.close() }
        let live = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":null,"state":"working"}"#
        let (workspace, store) = try await signedIn(on: server, session: live)
        let empty = try await render("standup", in: workspace, store: store, name: "room-empty")
        let secondary = SheetHost(Button("Copy invite for an agent") {}
                                    .buttonStyle(CowchatPillButtonStyle())
                                    .macAccessibleAction(label: "Copy invite for an agent") {},
                                  size: CGSize(width: 240, height: 60))
        for dark in [false, true] {
            XCTAssertEqual(try empty.fill(of: empty.action("Copy invite for an agent"), dark: dark),
                           try secondary.fill(of: secondary.action("Copy invite for an agent"), dark: dark),
                           dark ? "Dark" : "Light")
        }
    }

    /// A draft of three lines, one indented, grows the field to three lines with Send level with the last (Mac fixes,
    /// F3).
    func testAThreeLineDraft() async throws {
        let server = AccountServer()
        defer { server.close() }
        let live = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":null,"state":"working"}"#
        let (workspace, store) = try await signedIn(on: server, session: live)
        let host = try await render("mac-launch", in: workspace, store: store, name: "room-before-draft")
        store.draft = "Can you check the reconnect after sleep?\n    func reconnect() { retry(after: 30) }\nThanks."
        host.settle(for: 0.4)
        func fields(_ view: NSView) -> [ComposerTextView] {
            ((view as? ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(fields)
        }
        let field = try XCTUnwrap(fields(host.view).first?.enclosingScrollView)
        XCTAssertEqual(field.frame.height, ComposerTextField.naturalHeight * 3, accuracy: 3)
        try host.snapshot("room-three-line-draft")
    }

    /// An empty ordinary room offers Copy invite for an agent. An empty session's room doesn't, since the server let
    /// its session in as it made the room (Mac fixes, F4).
    func testAnEmptySessionRoomHasNoCopyButton() async throws {
        let server = AccountServer()
        defer { server.close() }
        let live = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":null,"state":"working"}"#
        let (workspace, store) = try await signedIn(on: server, session: live, messages: { _, _ in [] })
        let ordinary = try await render("standup", in: workspace, store: store, name: "room-empty-ordinary")
        XCTAssertTrue(ordinary.labels.contains("Copy invite for an agent"), "\(ordinary.labels)")
        XCTAssertFalse(ordinary.labels.contains("Copy connect prompt"))
        let session = try await render("inbox-badges", in: workspace, store: store, name: "room-empty-session")
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertFalse(session.labels.contains { $0.hasPrefix("Copy") }, "\(session.labels)")
    }

    /// A copy puts the invite on the pasteboard and a line over the field saying what was copied, which goes after a
    /// minute (shortened here) as well as when the room changes or a message arrives (Mac fixes, F4). The line pushes
    /// the empty room's centred pill up by half its height.
    func testTheCopyConfirmationShowsOverTheFieldThenGoes() async throws {
        let server = AccountServer()
        defer { server.close() }
        let live = #"{"agent_id":"s-inbox","harness":"claude-code","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-08T09:00:00Z","ended_at":null,"state":"working"}"#
        let (workspace, store) = try await signedIn(on: server, session: live, messages: { _, _ in [] })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RoomPageRenderTests.\(UUID().uuidString)"))
        ChatRoomView.pasteboard = pasteboard
        ChatRoomView.copyConfirmationLifetime = .milliseconds(800)
        defer {
            ChatRoomView.pasteboard = .general
            ChatRoomView.copyConfirmationLifetime = .seconds(60)
            pasteboard.releaseGlobally()
        }
        let host = try await render("standup", in: workspace, store: store, name: nil)
        let pill = { try host.action("Copy invite for an agent").frame.midY }
        let before = try pill()

        try host.press("Copy invite for an agent")
        for _ in 0..<100 where pasteboard.string(forType: .string) == nil {
            host.settle(for: 0.01)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        host.settle(for: 0.1)
        XCTAssertTrue(pasteboard.string(forType: .string)?.contains("cguest_render") ?? false, "The invite was copied")
        XCTAssertGreaterThan(try pill(), before + 6, "A line over the field")
        try host.snapshot("room-copy-confirmation")

        for _ in 0..<100 where try pill() > before + 1 {
            host.settle(for: 0.02)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try pill(), before, accuracy: 1, "The line went once its time was up")
    }
}

/// An account connection holding three rooms and their histories, which knows the agent ID the store registered with,
/// so the person's own messages draw as theirs.
@MainActor
private final class RenderConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    let messages: (String, String) -> [[String: Any]]
    private var agentID = ""

    init(messages: @escaping (String, String) -> [[String: Any]]) { self.messages = messages }

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        self.agentID = agentID
        return CowchatRegistration(agentID: agentID)
    }
    func listRooms() async throws -> [Room] {
        ["mac-launch", "standup", "inbox-badges"].map {
            Room(roomID: $0, name: $0, description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z",
                 createdBy: nil, visibility: "private", lastActivity: nil, memberCount: nil, encrypted: false)
        }
    }
    func listAgents(roomID: String) async throws -> [AgentPresence] { [] }
    func createRoom(name: String, description: String?, parentID: String?, isPublic: Bool) async throws -> Room {
        throw CancellationError()
    }
    func rename(roomID: String, name: String) async throws -> Room { throw CancellationError() }
    func destroy(roomID: String) async throws {}
    /// An account room's guest invite, which only a copy asks for.
    func createInvite(roomID: String, singleUse: Bool) async throws -> String { "cguest_render" }
    func listInvites(roomID: String) async throws -> [RoomInvite] { [] }
    func revokeInvite(inviteID: String) async throws {}
    func redeemInvite(token: String) async throws -> String { throw CancellationError() }
    func join(roomID: String) async throws {}
    func leave(roomID: String) async throws {}
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] {
        guard before == nil else { return [] }
        return try messages(roomID, agentID).map {
            try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: $0))
        }
    }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage { throw CancellationError() }
    func disconnect() {}
}
