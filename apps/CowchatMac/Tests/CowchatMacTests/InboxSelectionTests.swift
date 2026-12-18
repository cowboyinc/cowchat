import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The account server's Inbox for one person, keeping read and done as the server does: `GET inbox` leaves done items
/// out and says whether each is read, and `inbox/read` and `inbox/done`, which `done: false` reverses, answer with the
/// IDs they changed. A server
/// older than read and done sends no `read` (`sendsRead`) and answers both routes 404 (`takesMarks`).
final class InboxServer: @unchecked Sendable {
    struct Row {
        let id: String
        let room: String
        let at: String
        var content = "@chad can you look?"
        var sender = SocialAccount(id: "renzo", handle: "renzo", displayName: "Renzo Bianchi")
    }

    var sendsRead = true
    var takesMarks = true
    /// The mark requests, counted from 1, that fail as an unreachable server's do.
    var failing: Set<Int> = []
    /// The mark requests, counted from 1, that the server carries out but whose reply is lost.
    var losingReply: Set<Int> = []
    private let lock = NSLock()
    private var rows: [Row] = []
    private var invitations: [String] = []
    private var read: Set<String> = []
    private var done: Set<String> = []
    private var requests: [(path: String, ids: [String], done: Bool?)] = []

    init(rows: [Row], invitations: [String] = []) {
        self.rows = rows
        self.invitations = invitations
    }

    var readIDs: Set<String> { lock.withLock { read } }
    /// Marks items read on the server, as another device would.
    func markRead(_ ids: [String]) { lock.withLock { read.formUnion(ids) } }
    /// Marks items unread on the server, as another device would.
    func markUnread(_ ids: [String]) { lock.withLock { read.subtract(ids) } }
    var doneIDs: Set<String> { lock.withLock { done } }
    /// Each mark request that reached the server: its path, its IDs, and its `done` when it sent one.
    var markRequests: [(path: String, ids: [String], done: Bool?)] { lock.withLock { requests } }

    func install(on server: AccountServer) {
        server.routes["GET /social/v1/inbox"] = { [self] _ in (200, list()) }
        for path in ["read", "done"] {
            server.routes["POST /social/v1/inbox/\(path)"] = { [self] body in mark(path, body) }
        }
    }

    private func list() -> String {
        lock.withLock {
            let messages = rows.filter { !done.contains("message.\($0.id)") }.map { row in
                let isRead = read.contains("message.\(row.id)")
                let state = sendsRead ? #","read":\#(isRead)"# : ""
                return #"""
                {"id":"message.\#(row.id)","kind":"mention","room_id":"\#(row.room)","room_name":"\#(row.room)",
                 "at":"\#(row.at)","content":"\#(row.content)","sender":{"kind":"person",
                 "account":{"id":"\#(row.sender.id)","handle":"\#(row.sender.handle)",
                 "display_name":"\#(row.sender.displayName)"},"agent_id":null,
                 "name":"\#(row.sender.displayName)"},"invitation":null\#(state)}
                """#
            }
            return #"{"items":[\#((invitations + messages).joined(separator: ","))],"next_cursor":null}"#
        }
    }

    private func mark(_ path: String, _ body: [String: Any]) -> (Int, String) {
        lock.withLock {
            guard takesMarks else { return (404, #"{"error":"not found"}"#) }
            let ids = body["ids"] as? [String] ?? []
            requests.append((path, ids, body["done"] as? Bool))
            if failing.contains(requests.count) { return (500, #"{"error":"Request could not be completed"}"#) }
            let known = Set(rows.map { "message.\($0.id)" })
            var changed: [String] = []
            for id in ids where known.contains(id) {
                switch (path, body["read"] as? Bool, body["done"] as? Bool ?? true) {
                case ("done", _, true): guard done.insert(id).inserted else { continue }
                case ("done", _, false): guard done.remove(id) != nil else { continue }
                case (_, true?, _): guard !done.contains(id), read.insert(id).inserted else { continue }
                case (_, false?, _): guard !done.contains(id), read.remove(id) != nil else { continue }
                default: continue
                }
                changed.append(id)
            }
            if losingReply.contains(requests.count) { return (500, #"{"error":"Request could not be completed"}"#) }
            let reply = try! JSONSerialization.data(withJSONObject: ["ids": changed])
            return (200, String(decoding: reply, as: UTF8.self))
        }
    }
}

@MainActor
final class InboxSelectionTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!

    override func setUp() async throws { server = AccountServer() }

    override func tearDown() async throws {
        server.close()
    }

    private func defaults() throws -> UserDefaults {
        try AccountWorkspace.defaults(for: self)
    }

    private func room(_ id: String) -> Room {
        Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z", createdBy: nil,
             visibility: "private", lastActivity: "2026-12-08T09:00:00Z", memberCount: nil, encrypted: false)
    }

    private func message(_ id: String, in roomID: String, from sender: String = "renzo-mac", name: String = "Renzo",
                         content: String = "On it.", mentions: [String] = [], seq: Int = 1) throws -> ChatMessage {
        let wire: [String: Any] = ["message_id": id, "room_id": roomID, "agent_id": sender, "agent_name": name,
                                   "content": content, "metadata": ["sender_kind": "person", "mentions": mentions],
                                   "timestamp": "2026-12-08T09:0\(seq):00Z", "seq": seq]
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    private func invitation(_ id: String) -> String {
        let me = #"{"id":"me","handle":"chad","display_name":"Chad DePue"}"#
        let renzo = #"{"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"}"#
        return #"""
        {"id":"invitation.\#(id)","kind":"invitation","room_id":"room-\#(id)","room_name":"launch-plan",
         "at":"2026-12-08T09:30:00Z","invitation":{"id":"\#(id)","room_id":"room-\#(id)","room_name":"launch-plan",
         "from":\#(renzo),"to":\#(me),"proposed_agents":[],"members":[\#(renzo)],"agents":[],"history_policy":"full",
         "encrypted":false,"slack_connected":false,"status":"pending"}}
        """#
    }

    /// Two account rooms with a message each, and a community room on the API key with a message mentioning the person.
    private struct Setup {
        let workspace: WorkspaceStore
        let account: ChatStore
        let accountConnection: MockRoomConnection
        let community: ChatStore
        let communityConnection: MockRoomConnection
        let defaults: UserDefaults
    }

    /// `histories` replaces the account rooms' histories it names.
    private func setUp(_ inbox: InboxServer, defaults given: UserDefaults? = nil,
                       histories: [String: [ChatMessage]] = [:]) async throws -> Setup {
        inbox.install(on: server)
        let defaults = try given ?? defaults()
        let accountConnection = MockRoomConnection()
        accountConnection.listedRooms = [room("r1"), room("r2")]
        accountConnection.historiesByRoom = ["r1": [try message("m1", in: "r1")], "r2": [try message("m2", in: "r2")]]
            .merging(histories) { _, given in given }
        let communityConnection = MockRoomConnection()
        communityConnection.listedRooms = [room("c1")]
        communityConnection.historiesByRoom = ["c1": [try message("cm1", in: "c1", from: "renzo-community",
                                                                  content: "@chad the release notes?",
                                                                  mentions: ["me"])]]
        let profile = try ConnectionProfile.cowchatCloud(urlString: "wss://community.example/ws", apiKey: "cagt_shared")
        let community = ChatStore(connection: communityConnection, defaults: defaults, connectionProfile: profile)
        let workspace = try AccountWorkspace.make(server: server, accountConnection: accountConnection,
                                                  global: community, defaults: defaults,
                                                  credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        community.start()
        workspace.useSocialSession(workspace.social.savedSession)
        let account = try XCTUnwrap(workspace.accountGlobal)
        try await until("both stores open a room") { account.selectedRoomID != nil && community.selectedRoomID != nil }
        return Setup(workspace: workspace, account: account, accountConnection: accountConnection,
                     community: community, communityConnection: communityConnection, defaults: defaults)
    }

    /// The account's room list names r1 and r2, as the server's does, so the Mac knows neither is a conversation with a
    /// session and its Send may send.
    private func listAccountRooms(_ setup: Setup) async {
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"""
            {"rooms":[{"room_id":"r1","name":"r1","owner_id":"renzo","kind":"chat","session":null},
                      {"room_id":"r2","name":"r2","owner_id":"renzo","kind":"chat","session":null}]}
            """#)
        }
        await setup.workspace.social.refreshRooms()
    }

    private func refresh(_ setup: Setup) async {
        await setup.workspace.inbox.refresh(social: setup.workspace.social, community: setup.community, people: [me],
                                            owner: { _ in nil })
        await setup.workspace.inbox.marksSettled()
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// Shows the focused message of a store on screen, as its room's feed does once it scrolls there, which reads the
    /// item opened at it. The tests that leave the feed undrawn use it in place of the feed.
    private func showFocusedMessage(_ setup: Setup, on server: WorkspaceStore.Server = .accountGlobal,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        let store = server == .global ? setup.community : setup.account
        let focus = try XCTUnwrap(store.focus, "No message to show", file: file, line: line)
        XCTAssertEqual(focus.state, .found, file: file, line: line)
        setup.workspace.focusedMessageShown(focus, in: store)
    }

    private func item(_ id: String, in inbox: InboxStore) throws -> InboxItem {
        try XCTUnwrap(inbox.items.first { $0.id == id }, "\(id) is not in \(inbox.items.map(\.id))")
    }

    /// What the right side shows, by IDs: "nothing", "invitation <item>", "request <item>", "notice <item>",
    /// "room <item> <server> <room>", "loading <item>" or "unavailable <item>".
    private func shown(_ workspace: WorkspaceStore) -> String {
        switch workspace.inboxDetail {
        case .nothing: return "nothing"
        case let .invitation(item): return "invitation \(item.id)"
        case let .conversationRequest(item): return "request \(item.id)"
        case let .notice(item): return "notice \(item.id)"
        case let .room(item, server, roomID): return "room \(item.id) \(server.rawValue) \(roomID)"
        case let .loading(item): return "loading \(item.id)"
        case let .unavailable(item, _): return "unavailable \(item.id)"
        }
    }

    private var rows: [InboxServer.Row] {
        [.init(id: "m1", room: "r1", at: "2026-12-08T09:20:00Z"), .init(id: "m2", room: "r2", at: "2026-12-08T09:10:00Z")]
    }

    // MARK: Selection

    /// Selecting a message shows its room from its own store at once, and reads it only once its message is on screen.
    func testSelectingAMessageShowsItsRoomFromItsOwnStoreAndReadsItOnceItShows() async throws {
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let second = try item("message.m2", in: inbox)
        XCTAssertTrue(inbox.isUnread(second))
        XCTAssertEqual(shown(setup.workspace), "nothing")

        await setup.workspace.selectInInbox(second)
        XCTAssertEqual(setup.workspace.page, .inbox, "The Inbox stays, with the room beside its list")
        XCTAssertEqual(setup.account.selectedRoomID, "r2")
        XCTAssertEqual(setup.workspace.activeServer, .accountGlobal)
        XCTAssertEqual(shown(setup.workspace), "room message.m2 accountGlobal r2")
        XCTAssertTrue(setup.account.isOnScreen, "The room beside the list is on screen")
        XCTAssertEqual(setup.account.focus?.messageID, "m2", "Its feed opens at the message")
        XCTAssertTrue(inbox.isUnread(try item("message.m2", in: inbox)), "Not read before its message shows")
        try showFocusedMessage(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m2", in: inbox)), "Read once it shows")

        await inbox.marksSettled()
        XCTAssertEqual(server.readIDs, ["message.m2"], "The server holds the read")
        XCTAssertFalse(inbox.readIDs.contains("message.m2"), "And this Mac no longer needs to")
        await refresh(setup)
        XCTAssertEqual(try item("message.m2", in: inbox).readOnServer, true)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)))
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "2", "The other message and the community mention")
    }

    /// While the Inbox shows a message's room beside its list, the sidebar highlights the Inbox's row alone, though the
    /// room still counts as open for the archive rule. Once the room fills the main area, its cell is the one
    /// highlighted.
    func testTheSidebarHighlightsOnlyTheInboxWhileItShowsAMessagesRoom() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("message.m2", in: workspace.inbox))
        XCTAssertTrue(workspace.isSelected(room("r2"), on: .accountGlobal), "The archive rule still counts it open")
        let sidebar = SheetHost(SidebarView(isSidebarVisible: .constant(true)).environmentObject(workspace)
                                    .background(SemanticColor.surface400),
                                size: CGSize(width: 280, height: 360))
        XCTAssertEqual(highlighted(in: sidebar), ["Open Inbox"])
        try sidebar.snapshot("sidebar-inbox-shows-a-message")

        await workspace.select(room: room("r2"), on: .accountGlobal)
        sidebar.settle()
        XCTAssertEqual(highlighted(in: sidebar), ["r2"])
        try sidebar.snapshot("sidebar-room-open")
    }

    /// Add person on one of the person's sessions opens the session's room in the main area once the invitation is
    /// sent, even while the Inbox shows that room beside its list (Fable, round 2).
    func testAddPersonOpensTheSessionsRoomFromTheInbox() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("message.m2", in: workspace.inbox))
        XCTAssertEqual(workspace.page, .inbox)
        XCTAssertTrue(workspace.isSelected(room("r2"), on: .accountGlobal), "The Inbox shows r2 beside its list")
        server.routes["POST /social/v1/rooms/r2/invitations"] = { _ in
            (200, #"""
            {"id":"inv-renzo","room_id":"r2","room_name":"r2","from":{"id":"me","handle":"chad","display_name":"Chad DePue"},
             "to":{"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"},"proposed_agents":[],
             "members":[{"id":"me","handle":"chad","display_name":"Chad DePue"}],"agents":[],"history_policy":"full",
             "encrypted":false,"slack_connected":false,"status":"pending"}
            """#)
        }
        let session = LiveSession(id: "s-r2", harness: .claudeCode, folder: "cowchat", branch: "chad/r2",
                                  startedAt: Date(), roomID: "r2")

        let failed = await workspace.addPeople(["renzo"], to: session)
        XCTAssertEqual(failed, [])
        XCTAssertNil(workspace.page, "The session's room fills the main area")
        XCTAssertEqual(setup.account.selectedRoomID, "r2")
        XCTAssertTrue(workspace.highlightsInSidebar(room("r2"), on: .accountGlobal))
    }

    private func invitationPane(_ workspace: WorkspaceStore) -> SheetHost<some View> {
        SheetHost(InboxDetailPane(inbox: workspace.inbox, sessions: workspace.liveSessions,
                                  isSidebarVisible: .constant(true))
                    .environmentObject(workspace), size: CGSize(width: 350, height: 560))
    }

    private func sessionRoom(_ id: String) -> SocialRoom {
        SocialRoom(roomId: "s-\(id)", name: id, ownerId: "me", kind: "session",
                   session: .init(agentId: id, harness: "codex", folder: "cowchat", branch: "chad/\(id)",
                                  startedAt: "2026-12-08T08:00:00Z", endedAt: nil))
    }

    func testEmptyJoinSendsAnEmptyArrayAndOpensTheRoomWithoutAPicker() async throws {
        let setup = try await setUp(InboxServer(rows: [], invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        setup.accountConnection.listedRooms.append(room("room-inv1"))
        let path = "/social/v1/room-invitations/inv1/accept"
        server.routes["POST " + path] = { _ in (200, #"{"room_id":"room-inv1"}"#) }
        // The real Inbox lists only pending invitations. Refreshing after Join removes this row.
        server.routes["GET /social/v1/inbox"] = { _ in (200, #"{"items":[],"next_cursor":null}"#) }
        let host = invitationPane(workspace)
        XCTAssertEqual(Set(host.labels), ["Join", "Decline"])
        let join = try host.action("Join").frame
        XCTAssertEqual(join.minX, try host.action("Decline").frame.maxX + 10, accuracy: 1)
        XCTAssertGreaterThan(join.minY, host.view.bounds.height - 140)
        try host.press("Join")
        try await until("opens the new room") { workspace.page == nil && setup.account.selectedRoomID == "room-inv1" }
        XCTAssertNil(workspace.inbox.selectedID)
        XCTAssertEqual(server.calls("POST", path).map { $0.body["agent_ids"] as? [String] }, [[]])
    }

    func testSigningOutDuringJoinDropsTheReplyAndTheInvitation() async throws {
        let setup = try await setUp(InboxServer(rows: [], invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        let invitation = try item("invitation.inv1", in: workspace.inbox)
        await workspace.selectInInbox(invitation)
        let path = "/social/v1/room-invitations/inv1/accept"
        server.routes["POST " + path] = { _ in (200, #"{"room_id":"room-inv1"}"#) }
        server.routes["POST /social/v1/logout"] = { _ in (200, #"{"ok":true}"#) }
        server.hold("POST " + path)
        let join = Task { await workspace.accept(invitation, with: []) }
        try await until("Join sent") { !self.server.calls("POST", path).isEmpty }
        let logout = Task { await workspace.social.signOut() }
        try await until("Signed out") { workspace.social.savedSession == nil }
        server.release("POST " + path)
        await logout.value
        let success = await join.value
        XCTAssertFalse(success)
        XCTAssertNil(workspace.invitationFailure)
        XCTAssertNil(workspace.accountGlobal)
        XCTAssertNil(workspace.inbox.selectedID)
    }

    func testJoinWhileASessionEndsKeepsValidPicksAndWaitsForAnotherPress() async throws {
        let setup = try await setUp(InboxServer(rows: [], invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        workspace.liveSessions.update(from: ["z", "a", "expired"].map(sessionRoom), viewerID: "me")
        let path = "/social/v1/room-invitations/inv1/accept"
        server.routes["POST " + path] = { _ in (404, #"{"error":"not found"}"#) }
        server.hold("POST " + path)
        let host = invitationPane(workspace)
        let foot = try host.action("Join").frame.minY
        XCTAssertEqual(foot, 20, accuracy: 1)
        try host.press("Select all")
        host.settle()
        try host.press("Join")
        try await until("Join is out") { !self.server.calls("POST", path).isEmpty }
        host.settle()
        for label in ["Join", "Decline", "Clear", "a"] { XCTAssertFalse(try host.action(label).isEnabled) }
        workspace.liveSessions.apply(.init(agentID: "expired", roomID: "s-expired", state: .ended))
        server.release("POST " + path)
        try await until("Join rejected") { !workspace.social.busy }
        host.settle()
        XCTAssertNil(workspace.invitationFailure)
        XCTAssertEqual(server.calls("POST", path).map { $0.body["agent_ids"] as? [String] }, [["a", "expired", "z"]])
        XCTAssertFalse(host.labels.contains("expired"))
        XCTAssertTrue(try host.action("Join").isEnabled)
        XCTAssertEqual(try host.action("Join").frame.minY, foot, accuracy: 1)
        XCTAssertEqual(try host.action("Decline").frame.minY, foot, accuracy: 1)
        XCTAssertEqual(workspace.inbox.selectedID, "invitation.inv1")
        setup.accountConnection.listedRooms.append(room("room-inv1"))
        server.routes["POST " + path] = { _ in (200, #"{"room_id":"room-inv1"}"#) }
        try host.press("Join")
        try await until("second press joins") { workspace.page == nil && setup.account.selectedRoomID == "room-inv1" }
        XCTAssertEqual(server.calls("POST", path).last?.body["agent_ids"] as? [String], ["a", "z"])
        XCTAssertTrue(workspace.showsRoomPeople)
    }

    func testLosingTheLastPickOnARejectedJoinCannotSilentlyJoinWithoutIt() async throws {
        try await checkRejectedJoin(rooms: #"{"rooms":[]}"#, expectedState: nil)
    }

    func testRejectedJoinAfterMissingAnEndCannotSilentlyJoinWithoutTheLastPick() async throws {
        try await checkRejectedJoin(rooms: """
            {"rooms":[{"room_id":"s-gone","owner_id":"me","name":"gone","kind":"session",
            "session":{"agent_id":"gone","harness":"codex","folder":"cowchat","branch":"chad/gone",
            "started_at":"2026-12-08T08:00:00Z","ended_at":"2026-12-08T09:00:00Z"}}]}
            """, expectedState: .ended)
    }

    private func checkRejectedJoin(rooms: String, expectedState: SessionStateEvent.Value?) async throws {
        let setup = try await setUp(InboxServer(rows: [], invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        workspace.liveSessions.update(from: [sessionRoom("gone")], viewerID: "me")
        workspace.liveSessions.apply(.init(agentID: "gone", roomID: "s-gone", state: .idle))
        let path = "/social/v1/room-invitations/inv1/accept"
        server.routes["POST " + path] = { _ in (404, #"{"error":"not found"}"#) }
        server.routes["GET /social/v1/rooms"] = { _ in (200, rooms) }
        let host = invitationPane(workspace)
        try host.press("gone")
        host.settle()
        try host.press("Join")
        try await until("refresh removed the last session") { workspace.liveSessions.sessions.isEmpty }
        host.settle()
        XCTAssertEqual(workspace.liveSessions.state(ofRoom: "s-gone"), expectedState)
        XCTAssertFalse(host.labels.contains("gone"))
        XCTAssertFalse(try host.action("Join").isEnabled)
        XCTAssertTrue(try host.action("Decline").isEnabled)
        XCTAssertEqual(server.calls("POST", path).count, 1)
        try host.press("Clear")
        host.settle()
        XCTAssertNil(workspace.invitationFailure)
        XCTAssertTrue(try host.action("Join").isEnabled)
        XCTAssertEqual(server.calls("POST", path).count, 1)
    }

    func testAnswerAfterAnotherInvitationOrRoomIsSelectedDoesNotMoveTheViewerOrCarryPicks() async throws {
        let setup = try await setUp(InboxServer(rows: [], invitations: [invitation("inv1"), invitation("inv2")]))
        let workspace = setup.workspace
        await refresh(setup)
        let first = try item("invitation.inv1", in: workspace.inbox)
        let second = try item("invitation.inv2", in: workspace.inbox)
        await workspace.selectInInbox(first)
        workspace.liveSessions.update(from: [sessionRoom("report")], viewerID: "me")
        let host = invitationPane(workspace)
        let path = "/social/v1/room-invitations/inv1/accept"
        server.routes["POST " + path] = { _ in (404, #"{"error":"not found"}"#) }
        server.hold("POST " + path)
        try host.press("report")
        host.settle()
        try host.press("Join")
        try await until("first Join") { !self.server.calls("POST", path).isEmpty }
        await workspace.selectInInbox(second)
        host.settle()
        server.release("POST " + path)
        try await until("first answer") { !workspace.social.busy }
        host.settle()
        XCTAssertNil(workspace.invitationFailure)
        XCTAssertFalse(try host.action("Clear").isEnabled)
        let secondPath = "/social/v1/room-invitations/inv2/accept"
        server.routes["POST " + secondPath] = { _ in (200, #"{"room_id":"room-inv2"}"#) }
        server.hold("POST " + secondPath)
        try host.press("Join")
        try await until("second Join") { !self.server.calls("POST", secondPath).isEmpty }
        await workspace.select(room: room("r2"), on: .accountGlobal)
        server.release("POST " + secondPath)
        try await until("second answer") { !workspace.social.busy }
        XCTAssertEqual(setup.account.selectedRoomID, "r2")
        XCTAssertNil(workspace.invitationFailure)
        XCTAssertEqual(server.calls("POST", secondPath).first?.body["agent_ids"] as? [String], [])
    }

    /// An invitation's Join and Decline stay in the window however many sessions its picker lists. With 30 live
    /// sessions, in a window at its smallest, 900 by 600, the sessions scroll and the buttons stay
    /// at the pane's foot. They stay there when the list shrinks.
    func testJoinAndDeclineStayInTheWindowWithManySessions() async throws {
        let setup = try await setUp(InboxServer(rows: rows, invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        func live(_ count: Int) -> [SocialRoom] {
            (0..<count).map { index in
                SocialRoom(roomId: "s-room-\(index)", name: "session-\(index + 1)", ownerId: "me", kind: "session",
                           session: .init(agentId: "s\(index)", harness: index.isMultiple(of: 2) ? "claude-code" : "codex",
                                          folder: "cowchat", branch: "chad/session-\(index + 1)",
                                          startedAt: "2026-12-08T08:\(String(format: "%02d", index)):00Z", endedAt: nil,
                                          state: "idle"))
            }
        }
        workspace.liveSessions.update(from: live(30), viewerID: "me")
        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        let size = CGSize(width: 900, height: 600)
        let window = SheetHost(ContentView().environmentObject(workspace).environmentObject(workspace.activeStore),
                               size: size)
        for _ in 0..<100 where !window.labels.contains("Join") { window.settle(for: 0.05) }
        XCTAssertTrue(window.labels.contains("Select all"))
        XCTAssertEqual(window.labels.filter { $0.hasPrefix("session-") }.count, 30)
        try window.press("session-30")
        try window.press("session-29")
        window.settle()
        for label in ["Decline", "Join"] {
            let button = try window.action(label)
            XCTAssertGreaterThanOrEqual(button.frame.minY, 8, "\(label) is inside the window's card")
            XCTAssertLessThanOrEqual(button.frame.maxY, size.height - 8, label)
            XCTAssertTrue(button.isEnabled, label)
        }
        try window.snapshot("inbox-invitation-thirty-sessions")

        let atTheFoot = try window.action("Join").frame

        workspace.liveSessions.update(from: live(3), viewerID: "me")
        window.settle(for: 0.3)
        let join = try window.action("Join").frame
        let lastSession = try XCTUnwrap(window.actions.first { $0.label == "session-1" }).frame
        XCTAssertLessThan(join.maxY, lastSession.minY, "With three sessions the buttons sit under them")
        XCTAssertEqual(join.minY, atTheFoot.minY, accuracy: 1)
        XCTAssertEqual(try window.action("Decline").frame.minY, atTheFoot.minY, accuracy: 1)
        try window.snapshot("inbox-invitation-three-sessions")
    }

    /// A late Remove failure belongs only in People, even if an invitation is selected while the request runs.
    /// The invitation's own failed Join shows its error there (Codex, round 2). The error line sits above Decline and
    /// Join, so a line that shows moves them down.
    func testTheInvitationShowsOnlyItsOwnError() async throws {
        let setup = try await setUp(InboxServer(rows: rows, invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        let social = workspace.social
        await refresh(setup)
        server.routes["DELETE /social/v1/rooms/r1/agents/s-fix"] = { _ in
            (500, #"{"error":"The agent could not be removed."}"#)
        }
        server.routes["POST /social/v1/room-invitations/inv1/accept"] = { _ in
            (410, #"{"error":"The invitation has expired."}"#)
        }
        let r1 = SocialParticipants(roomId: "r1", name: "r1", ownerId: "me", historyPolicy: "full", encrypted: false,
                                    slackConnected: false, members: [me],
                                    agents: [SocialAgent(id: "s-fix", ownerId: "me", name: "fix-reconnect",
                                                         discoverable: false)])
        let people = SheetHost(RoomPeoplePanel(social: social, roomID: "r1", participants: RoomParticipants(initial: r1) { _ in r1 }),
                               size: CGSize(width: RoomPeoplePanel.width, height: 500))
        server.hold("DELETE /social/v1/rooms/r1/agents/s-fix")
        try people.perform("Remove from room…", on: "fix-reconnect")
        try people.pressInSheet("Remove")
        try await until("Remove is out") { social.busy }

        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        let page = SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions, social: social,
                                       isSidebarVisible: .constant(true))
                                .background(SemanticColor.surface500)
                                .environmentObject(workspace)
                                .environmentObject(workspace.local)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: 800, height: 640))
        for _ in 0..<100 where !page.labels.contains("Join") { page.settle(for: 0.05) }
        let withNoError = try page.action("Join").frame
        server.release("DELETE /social/v1/rooms/r1/agents/s-fix")
        try await until("Remove fails") { !social.busy && !server.calls("DELETE", "/social/v1/rooms/r1/agents/s-fix").isEmpty }
        page.settle(for: 0.2)
        let afterRemove = try page.action("Join")
        XCTAssertEqual(afterRemove.frame.minY, withNoError.minY, accuracy: 1, "Remove's error stays out of the invitation")
        XCTAssertTrue(afterRemove.isEnabled, "Join is ready once Remove has ended")

        try page.press("Join")
        try await until("Join fails") { workspace.invitationFailure != nil && !social.busy }
        page.settle(for: 0.2)
        XCTAssertEqual(workspace.invitationFailure?.itemID, "invitation.inv1")
        XCTAssertLessThan(try page.action("Join").frame.minY, withNoError.minY - 16,
                          "Join's own error shows above Decline and Join")
        try page.snapshot("inbox-invitation-join-error")
    }

    /// The sidebar's rows that say they are selected, by the first part of their accessible names.
    private func highlighted<Sidebar: View>(in host: SheetHost<Sidebar>) -> [String] {
        func actions(in view: NSView) -> [AccessibleActionOverlay.ActionView] {
            (view as? AccessibleActionOverlay.ActionView).map { [$0] } ?? view.subviews.flatMap(actions(in:))
        }
        return actions(in: host.view).filter { $0.accessibilityValueText?.contains("selected") == true }
            .map { $0.label.components(separatedBy: ", ")[0] }
    }

    func testAnOpenInvitationShowsItsAnswerNotItsRoomAndStaysUnread() async throws {
        let setup = try await setUp(InboxServer(rows: rows, invitations: [invitation("inv1")]))
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let invitation = try item("invitation.inv1", in: inbox)
        let accountRoom = setup.account.selectedRoomID
        await setup.workspace.selectInInbox(invitation)
        XCTAssertEqual(shown(setup.workspace), "invitation invitation.inv1")
        XCTAssertEqual(setup.account.selectedRoomID, accountRoom, "No room is opened for it")
        XCTAssertTrue(inbox.isUnread(invitation), "It counts until it is answered")
        await setup.workspace.openInboxSelection()
        XCTAssertEqual(setup.workspace.page, .inbox, "Return has no room to open")
    }

    /// An open invitation counts as unread until it is answered. Its menu has no Mark as read, and a read mark this Mac
    /// holds for it, as the menu could leave before, doesn't take it out of the Inbox's count, which the sidebar shows,
    /// or the Dock's.
    func testAnOpenInvitationCountsUntilItIsAnswered() async throws {
        let defaults = try defaults()
        let setup = try await setUp(InboxServer(rows: rows, invitations: [invitation("inv1")]), defaults: defaults)
        let inbox = setup.workspace.inbox
        let scope = try XCTUnwrap(setup.workspace.social.savedSession.map(WorkspaceStore.accountScope))
        defaults.set(["invitation.inv1"], forKey: InboxStore.readStateKey(accountScope: scope))
        inbox.use(account: nil, scope: nil)
        inbox.use(account: me, scope: scope)
        await refresh(setup)
        let invitation = try item("invitation.inv1", in: inbox)
        XCTAssertTrue(inbox.isUnread(invitation), "The stored read mark doesn't count while it is open")
        XCTAssertEqual(inbox.unreadCount, 4, "The invitation, two messages and the community mention")
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "4")
        inbox.markRead(invitation)
        XCTAssertTrue(inbox.isUnread(invitation))
        XCTAssertEqual(InboxItemMenu.actions(for: invitation, isUnread: true), [.decline], "No Mark as read")

        let message = try item("message.m1", in: inbox)
        XCTAssertEqual(InboxItemMenu.actions(for: message, isUnread: true), [.markRead, .done])
        XCTAssertEqual(InboxItemMenu.actions(for: message, isUnread: false), [.markUnread, .done])
    }

    /// VoiceOver hears a row's time spelled out, since it can read the row's "39m" as metres, and the room after "in".
    func testARowsSpokenLabelSpellsOutItsTimeAndNamesItsRoom() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let at = now.addingTimeInterval(-39 * 60)
        XCTAssertEqual(InboxRow.accessibilityLabel(title: "Logan's sign-in-field", room: "cowboy-junction", at: at,
                                                   now: now, message: "could you review…"),
                       "Logan's sign-in-field, in cowboy-junction, 39 minutes ago, could you review…")
        XCTAssertEqual(InboxRow.accessibilityLabel(title: "inbox-badges", room: "", at: now, now: now,
                                                   message: "Ready for your review"),
                       "inbox-badges, now, Ready for your review", "A session's own message names no room")
    }

    /// The right side's Send reaches the room it shows, after the selection moves between an account item and a
    /// community item, whose rooms are on different stores.
    func testASendFromTheRightSideReachesTheShownRoomAcrossAccountAndCommunityItems() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        await listAccountRooms(setup)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let accountItem = try item("message.m1", in: inbox)
        let communityItem = try item("community.c1.cm1", in: inbox)
        XCTAssertEqual(communityItem.server, .global)
        let host = SheetHost(InboxPage(inbox: inbox, sessions: setup.workspace.liveSessions,
                                       social: setup.workspace.social, isSidebarVisible: .constant(true))
                                .environmentObject(setup.workspace)
                                .environmentObject(setup.workspace.local)
                                .environmentObject(setup.workspace.liveSessions),
                             size: CGSize(width: 1000, height: 700))

        func send(_ text: String, through store: ChatStore) async throws {
            try await until("the room shows") { host.labels.contains("Write a message") || host.labels.contains("Send message") }
            if host.labels.contains("Write a message") { try host.press("Write a message") }
            host.settle()
            store.draft = text
            host.settle()
            try host.press("Send message")
            try await until("the send goes") {
                (setup.accountConnection.operations + setup.communityConnection.operations).contains { $0.hasSuffix(text) }
            }
        }

        await setup.workspace.selectInInbox(accountItem)
        host.settle()
        await setup.workspace.selectInInbox(communityItem)
        host.settle()
        XCTAssertEqual(shown(setup.workspace), "room community.c1.cm1 global c1")
        try await send("to the community", through: setup.community)
        XCTAssertTrue(setup.communityConnection.operations.contains("send:c1:to the community"))
        XCTAssertFalse(setup.accountConnection.operations.contains { $0.hasPrefix("send:") })

        await setup.workspace.selectInInbox(accountItem)
        host.settle()
        XCTAssertEqual(shown(setup.workspace), "room message.m1 accountGlobal r1")
        try await send("to the account room", through: setup.account)
        XCTAssertTrue(setup.accountConnection.operations.contains("send:r1:to the account room"))
        XCTAssertEqual(setup.communityConnection.operations.filter { $0.hasPrefix("send:") }, ["send:c1:to the community"])
    }

    /// With People left open in a room, and so saved on this Mac, the Inbox's right side still shows no People button
    /// and no panel, so its feed and message field keep the whole side. The same room in the main window keeps both.
    func testPeopleLeftOpenNeverCoversTheRightSide() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: "CowchatMac.showsRoomPeople")
        let setup = try await setUp(InboxServer(rows: rows), defaults: defaults)
        let workspace = setup.workspace
        XCTAssertTrue(workspace.showsRoomPeople, "People was left open")
        await refresh(setup)
        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        // The page beside the sidebar in the narrowest window.
        let size = CGSize(width: 612, height: 640)
        let inboxHost = SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions,
                                            social: workspace.social, isSidebarVisible: .constant(true))
                                     .environmentObject(workspace)
                                     .environmentObject(workspace.local)
                                     .environmentObject(workspace.liveSessions),
                                  size: size)
        try await until("the room shows") { inboxHost.labels.contains("Send message") }
        inboxHost.settle(for: 0.3)
        XCTAssertFalse(inboxHost.labels.contains("People"), "\(inboxHost.labels)")
        XCTAssertGreaterThan(try inboxHost.action("Send message").frame.maxX, size.width - RoomPeoplePanel.width,
                             "Send isn't pushed in by a panel")

        let room = try XCTUnwrap(setup.account.selectedRoom)
        let roomHost = SheetHost(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                                    .environmentObject(setup.account)
                                    .environmentObject(workspace)
                                    .environmentObject(workspace.liveSessions),
                                 size: CGSize(width: 800, height: 640))
        try await until("the room shows") { roomHost.labels.contains("Send message") }
        roomHost.settle(for: 0.3)
        XCTAssertTrue(roomHost.labels.contains("People"), "\(roomHost.labels)")
        XCTAssertLessThan(try roomHost.action("Send message").frame.maxX, 800 - RoomPeoplePanel.width,
                          "In the main window the panel is open")
    }

    func testPeopleKeepsTheTranscriptAndSendInsideTheNarrowWindow() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let workspace = setup.workspace
        let text = "I tested reconnect after sleep. The room stayed open and the draft was still there."
        setup.accountConnection.historiesByRoom["r2"] = [try message("long", in: "r2", content: text)]
        await workspace.select(room: room("r2"), on: .accountGlobal)
        workspace.showRoomPeople(true, keep: false)
        let size = CGSize(width: 900, height: 740)
        let host = SheetHost(ContentView().environmentObject(workspace).environmentObject(workspace.activeStore),
                             size: size)
        host.settle(for: 0.3)
        XCTAssertEqual(setup.account.messages.first?.content, text)
        func scrollFrames(_ view: NSView) -> [CGRect] {
            if let scroll = view as? NSScrollView { return [scroll.convert(scroll.bounds, to: nil)] }
            return view.subviews.flatMap(scrollFrames)
        }
        let feed = try XCTUnwrap(scrollFrames(host.view).first { $0.minX == 280 && $0.height > 300 })
        let edge = size.width - 8 - RoomPeoplePanel.width
        XCTAssertEqual(feed.maxX, edge, accuracy: 1)
        XCTAssertEqual(try host.action("Send message").frame.maxX, edge - 14, accuracy: 1)

        let original = AgentAppResolver.findApplication
        defer { AgentAppResolver.findApplication = original }
        AgentAppResolver.findApplication = { _ in URL(fileURLWithPath: "/Applications/Claude.app") }
        let message = try XCTUnwrap(setup.account.messages.first)
        let now = try XCTUnwrap(message.timestamp.cowchatDate).addingTimeInterval(20)
        for name in ["inbox-badges", "Ryan's sidebar-search"] {
            let row = MessageFeedRow(message: message, isMine: false, now: now, senderName: name, harness: .claudeCode)
            let label = "\(name), open in Claude"
            func headerWidth(_ width: CGFloat) throws -> CGFloat {
                let host = SheetHost(row, size: CGSize(width: width, height: 200))
                return try host.action(label).frame.width
            }
            // The feed has 20 points of padding on each side. The action covers the name and time.
            XCTAssertEqual(try headerWidth(feed.width - 40), try headerWidth(600), accuracy: 1, name)
        }
    }

    /// Choosing an invitation under To join in the sidebar's search shows the Inbox, which queues putting back the
    /// room of the message it showed last, and then selects the invitation. The queued restore is older than that
    /// selection, so it is dropped and the invitation's Join and Decline stay.
    func testAnInvitationChosenFromSearchStaysSelected() async throws {
        let setup = try await setUp(InboxServer(rows: rows, invitations: [invitation("inv1")]))
        let workspace = setup.workspace
        await refresh(setup)
        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        XCTAssertEqual(shown(workspace), "room message.m1 accountGlobal r1")
        let other = try XCTUnwrap(setup.account.rooms.first { $0.id == "r2" })
        await workspace.select(room: other, on: .accountGlobal)
        XCTAssertNil(workspace.page, "Another room is open in the main window")

        await workspace.openInvitation(itemID: "invitation.inv1")
        for _ in 0..<5 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(workspace.page, .inbox)
        XCTAssertEqual(workspace.inbox.selectedID, "invitation.inv1")
        XCTAssertEqual(shown(workspace), "invitation invitation.inv1")
        XCTAssertEqual(setup.account.selectedRoomID, "r2", "The message's room wasn't put back")

        // With no newer selection, showing the Inbox puts its message's room back.
        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        await workspace.select(room: other, on: .accountGlobal)
        workspace.show(.inbox)
        try await until("the message's room is back") { shown(workspace) == "room message.m1 accountGlobal r1" }
    }

    // MARK: Keys

    private func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
        window.pressKey(characters, code: code, modifiers: modifiers)
    }

    private func composer(in view: NSView) -> ComposerTextView? {
        (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(composer(in:)).first
    }

    /// Up, down, Return and E act on the list only while it has the keyboard; typed in the message field they are the
    /// field's.
    func testTheListKeysActOnlyWhileTheListHasTheKeyboard() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        await listAccountRooms(setup)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = SheetHost(InboxPage(inbox: inbox, sessions: setup.workspace.liveSessions,
                                       social: setup.workspace.social, isSidebarVisible: .constant(true))
                                .environmentObject(setup.workspace)
                                .environmentObject(setup.workspace.local)
                                .environmentObject(setup.workspace.liveSessions),
                             size: CGSize(width: 1000, height: 700))
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try await until("the room shows") { host.labels.contains("Write a message") || host.labels.contains("Send message") }
        if host.labels.contains("Write a message") { try host.press("Write a message") }
        host.settle()
        let field = try XCTUnwrap(composer(in: host.view), "The room's message field")
        XCTAssertFalse(host.window.firstResponder === field, "Beside the list, the field waits for a click")
        host.window.makeFirstResponder(field)

        key("e", code: 14, in: host.window)
        key(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125, in: host.window)
        key("\r", code: 36, in: host.window)
        host.settle()
        XCTAssertEqual(inbox.selectedID, "message.m1", "Down in the field doesn't move the selection")
        XCTAssertNotNil(inbox.items.first { $0.id == "message.m1" }, "E in the field doesn't mark it done")
        XCTAssertEqual(setup.workspace.page, .inbox, "Return in the field doesn't open the room")
        try await until("Return sends the field's text") { setup.accountConnection.operations.contains("send:r1:e") }

        // A click on a row gives the list the keyboard.
        let row = try XCTUnwrap(host.actions.first { $0.label.hasPrefix("Renzo Bianchi, in r2") }, "\(host.labels)")
        host.click(at: CGPoint(x: row.frame.minX + 40, y: row.frame.midY))
        try await until("the click selects the row") { inbox.selectedID == "message.m2" }
        XCTAssertFalse(host.window.firstResponder === field)
        key(String(UnicodeScalar(NSUpArrowFunctionKey)!), code: 126, in: host.window)
        try await until("up moves the selection") { inbox.selectedID == "message.m1" }
        key("e", code: 14, in: host.window)
        try await until("E marks it done") { !inbox.items.contains { $0.id == "message.m1" } }
        XCTAssertNotNil(inbox.selectedID, "The selection moves to the next item")
        let next = try XCTUnwrap(inbox.selectedID)
        let nextRoom = try XCTUnwrap(inbox.items.first { $0.id == next }).roomID
        key("\r", code: 36, in: host.window)
        try await until("Return opens the room in the main window") { setup.workspace.page == nil }
        XCTAssertEqual(setup.workspace.store(for: setup.workspace.activeServer)?.selectedRoomID, nextRoom)
    }

    func testOnlyUnmodifiedListKeysCount() throws {
        func event(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        XCTAssertEqual(InboxListKeys.key(for: try event("e", code: 14)), .done)
        XCTAssertEqual(InboxListKeys.key(for: try event("E", code: 14, flags: .capsLock)), .done)
        XCTAssertNil(InboxListKeys.key(for: try event("e", code: 14, flags: .command)), "⌘E is a menu's")
        XCTAssertNil(InboxListKeys.key(for: try event("E", code: 14, flags: .shift)))
        XCTAssertEqual(InboxListKeys.key(for: try event("\r", code: 36)), .open)
        XCTAssertEqual(InboxListKeys.key(for: try event("\u{F701}", code: 125, flags: [.numericPad, .function])), .down)
        XCTAssertEqual(InboxListKeys.key(for: try event("\u{F700}", code: 126, flags: [.numericPad, .function])), .up)
        XCTAssertNil(InboxListKeys.key(for: try event("x", code: 7)))
        XCTAssertEqual(InboxListKeys.key(for: try event("z", code: 6, flags: .command)), .undo)
        XCTAssertNil(InboxListKeys.key(for: try event("z", code: 6)))
        XCTAssertNil(InboxListKeys.key(for: try event("z", code: 6, flags: [.command, .shift])), "⇧⌘Z is Redo")
    }

    // MARK: Done and Clear all

    /// The list's header holds Clear all alone, at its end: the list is 340 wide, and selecting an item already reads
    /// it, so there is no Mark all read beside it.
    func testTheListsHeaderHoldsOnlyClearAll() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        await refresh(setup)
        let workspace = setup.workspace
        let size = CGSize(width: 800, height: 640)
        let host = SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions,
                                       social: workspace.social, isSidebarVisible: .constant(true))
                                .environmentObject(workspace)
                                .environmentObject(workspace.local)
                                .environmentObject(workspace.liveSessions),
                             size: size)
        host.settle(for: 0.3)
        XCTAssertFalse(host.labels.contains("Mark all read"))
        let header = host.actions.filter { $0.frame.minY > size.height - PageLayout.titleTop - 40 }
        XCTAssertEqual(header.map(\.label), ["Clear all"])
        let clear = try host.action("Clear all")
        XCTAssertTrue(clear.isEnabled)
        XCTAssertEqual(clear.frame.maxX, InboxPage.listColumnMaxWidth - 20, accuracy: 1, "At the header's end")
    }

    // MARK: The narrow window

    /// The list narrows with the window, from 340 down to 260, and the right side gets the rest. In the narrowest
    /// window the page beside the sidebar is 612 wide, so the list is 260 and the right side about 350.
    func testTheListNarrowsWithTheWindow() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        await refresh(setup)
        let workspace = setup.workspace
        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        for (page, list) in [(612, 260), (700, 260), (740, 300), (792, 340), (1_000, 340)] as [(CGFloat, CGFloat)] {
            let host = SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions,
                                           social: workspace.social, isSidebarVisible: .constant(true))
                                    .environmentObject(workspace)
                                    .environmentObject(workspace.local)
                                    .environmentObject(workspace.liveSessions),
                                 size: CGSize(width: page, height: 640))
            try await until("the room shows") { host.labels.contains("Send message") }
            host.settle(for: 0.2)
            XCTAssertEqual(try host.action("Clear all").frame.maxX, list - 20, accuracy: 1, "A page \(page) wide")
            let send = try host.action("Send message")
            XCTAssertEqual(send.frame.maxX, page - 14, accuracy: 2, "The right side reaches the page's end")
        }
    }

    func testInvitationFitsTheNarrowListAndKeepsTheFullRoomNameForVoiceOver() throws {
        let width = InboxPage.listColumnMinWidth - 2 * (InboxPage.listMargin + InboxRowFace.inset)
        let textWidth = width - 20 - 8 // The unread dot and the gap after it.
        XCTAssertLessThanOrEqual(NSHostingView(rootView: InboxInvitationLine(room: "pricing-page")).fittingSize.width,
                                 textWidth)
        let now = Date()
        for room in ["pricing-page", String(repeating: "long-room-name", count: 8)] {
            let item = InboxItem(id: "invitation.x", sender: .person("Cal Fisher"), roomID: "r", roomName: room,
                                 server: .accountGlobal, at: now, message: InboxItem.invitationLine(for: room),
                                 invitationID: "x", isOpen: true)
            let row = InboxRow(item: item, title: item.title { _ in nil }, room: item.roomColumn(rooms: []),
                               isUnread: true, isSelected: false, now: now, select: {}, toggleRead: {}, done: nil, decline: nil)
            let host = SheetHost(row, size: CGSize(width: width + 2 * InboxRowFace.inset, height: InboxRow.height))
            XCTAssertEqual(host.labels, ["Cal Fisher, now, Invited you to \(room)."])
            let line = NSHostingController(rootView: InboxInvitationLine(room: room))
            let size = line.sizeThatFits(in: CGSize(width: textWidth, height: 100))
            XCTAssertLessThanOrEqual(size.width, textWidth)
            XCTAssertEqual(size.height, 20)
        }
    }

    /// A message's name and time stay on one line in a narrow room, as beside the list: a long name is cut with "…"
    /// and the time stays whole, so its row is as tall as one with a short name.
    func testANarrowRoomKeepsTheNameAndTimeOnOneLine() throws {
        let message = try message("m", in: "r1", content: "Test log for the restart case")
        let now = try XCTUnwrap(message.timestamp.cowchatDate).addingTimeInterval(24 * 60)
        func height(_ name: String, width: CGFloat) -> CGFloat {
            let row = MessageFeedRow(message: message, isMine: false, now: now, senderName: name)
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 2_000)).height
        }
        for width: CGFloat in [200, 240, 320] {
            XCTAssertEqual(height("fix-reconnect-after-sleep", width: width), height("Ryan", width: width),
                           accuracy: 0.5, "\(width) wide")
        }
    }

    /// In the invitation pane's session picker a session's name keeps its whole width before the repo does: in a row
    /// too narrow for both at their widths, the repo is cut first, so the name draws as it does with no repo beside it.
    func testThePickersSessionNameKeepsItsWidthBeforeTheRepo() throws {
        let width: CGFloat = 250
        func drawing(fact: String?) throws -> NSBitmapImageRep {
            let row = SheetChoiceRow(name: "tokens-sync", fact: fact, isChosen: false, choose: {}) {
                HarnessMark(harness: .claudeCode, size: 24)
            }
            .namingFirst()
            .background(SemanticColor.surface500)
            let host = SheetHost(row, size: CGSize(width: width, height: 44))
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            return bitmap
        }
        let alone = try drawing(fact: nil)
        let beside = try drawing(fact: "gallop")
        let name = NSHostingView(rootView: Text("tokens-sync").gallopText(.bodyM, color: SemanticColor.textPrimary))
            .fittingSize.width
        let leading = SheetChoiceRow<EmptyView>.nameLeading
        XCTAssertGreaterThan(leading + name, width - 16 - 28 - 100, "Too narrow for the name beside a 100 repo column")
        let scale = CGFloat(alone.pixelsWide) / width
        var differing = 0
        for x in Int(leading * scale)..<Int((leading + name) * scale) {
            for y in 0..<alone.pixelsHigh {
                guard let one = alone.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let other = beside.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(one.redComponent - other.redComponent) + abs(one.greenComponent - other.greenComponent)
                    + abs(one.blueComponent - other.blueComponent) > 0.06 { differing += 1 }
            }
        }
        XCTAssertEqual(differing, 0, "The name is drawn whole beside the repo")
    }

    func testDoneAndClearAllOnEachKindOfItem() async throws {
        let server = InboxServer(rows: rows + [.init(id: "m3", room: "r1", at: "2026-12-08T09:05:00Z")],
                                 invitations: [invitation("inv1")])
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertEqual(Set(inbox.items.map(\.id)),
                       ["invitation.inv1", "message.m1", "message.m2", "message.m3", "community.c1.cm1"])

        // An account message: gone at once, and done on the server.
        await setup.workspace.selectInInbox(try item("message.m2", in: inbox))
        await setup.workspace.markInboxDone([try item("message.m2", in: inbox)])
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m2" })
        XCTAssertEqual(inbox.selectedID, "message.m3", "The item after it is selected")
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m2"])
        XCTAssertFalse(inbox.doneIDs.contains("message.m2"), "The server holds it now")

        // A community mention: gone, and done on this Mac only.
        await setup.workspace.markInboxDone([try item("community.c1.cm1", in: inbox)])
        XCTAssertFalse(inbox.items.contains { $0.id == "community.c1.cm1" })
        XCTAssertTrue(inbox.doneIDs.contains("community.c1.cm1"))
        await inbox.marksSettled()
        XCTAssertFalse(server.markRequests.flatMap(\.ids).contains("community.c1.cm1"))

        // An open invitation has no Done.
        await setup.workspace.markInboxDone([try item("invitation.inv1", in: inbox)])
        XCTAssertNotNil(inbox.items.first { $0.id == "invitation.inv1" })

        // Clear all: everything on screen but the open invitation, sending only those IDs.
        await setup.workspace.clearInbox()
        XCTAssertEqual(inbox.items.map(\.id), ["invitation.inv1"])
        XCTAssertFalse(inbox.hasClearable)
        XCTAssertEqual(inbox.selectedID, nil, "Nothing is left to select")
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m1", "message.m2", "message.m3"])
        XCTAssertEqual(server.markRequests.filter { $0.path == "done" }.last?.ids.sorted(), ["message.m1", "message.m3"],
                       "Clear all sends the IDs it showed")
        await refresh(setup)
        XCTAssertEqual(inbox.items.map(\.id), ["invitation.inv1"], "A refresh brings none of them back")
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "1", "The open invitation still counts")
    }

    func testCommunityItemsStayDoneAfterARefreshAndARelaunch() async throws {
        let defaults = try defaults()
        let setup = try await setUp(InboxServer(rows: rows), defaults: defaults)
        await refresh(setup)
        let mention = try item("community.c1.cm1", in: setup.workspace.inbox)
        await setup.workspace.selectInInbox(mention)
        XCTAssertEqual(shown(setup.workspace), "room community.c1.cm1 global c1")
        await setup.workspace.markInboxDone([mention])
        await refresh(setup)
        XCTAssertFalse(setup.workspace.inbox.items.contains { $0.id == mention.id }, "Still done after a refresh")

        let relaunched = try await setUp(InboxServer(rows: rows), defaults: defaults)
        await refresh(relaunched)
        XCTAssertTrue(relaunched.workspace.inbox.isLoaded)
        XCTAssertFalse(relaunched.workspace.inbox.items.contains { $0.id == mention.id }, "And after a relaunch")
        XCTAssertNotNil(relaunched.workspace.inbox.items.first { $0.id == "message.m1" })
    }

    // MARK: Read and unread on their way

    /// Selecting an unread message asks the server to read it. Marked unread before that answer comes, it stays
    /// unread, here and on the server. The other way round, marked read while its unread is on its way, it ends read.
    func testTheLastReadOrUnreadWinsOverARequestOnItsWay() async throws {
        let server = InboxServer(rows: rows)
        server.markRead(["message.m2"])
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)

        self.server.hold("POST /social/v1/inbox/read")
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try showFocusedMessage(setup)
        try await until("the read is on its way") { server.markRequests.count == 1 }
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
        inbox.markUnread(try item("message.m1", in: inbox))
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Unread at once")
        self.server.release("POST /social/v1/inbox/read")
        await inbox.marksSettled()
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "The read's answer doesn't undo it")
        XCTAssertEqual(server.readIDs, ["message.m2"], "The server holds it unread")
        XCTAssertEqual(server.markRequests.map(\.ids), [["message.m1"], ["message.m1"]], "Read, then unread")

        self.server.hold("POST /social/v1/inbox/read")
        inbox.markUnread(try item("message.m2", in: inbox))
        try await until("the unread is on its way") { server.markRequests.count == 3 }
        inbox.markRead(try item("message.m2", in: inbox))
        XCTAssertFalse(inbox.isUnread(try item("message.m2", in: inbox)), "Read at once")
        self.server.release("POST /social/v1/inbox/read")
        await inbox.marksSettled()
        XCTAssertFalse(inbox.isUnread(try item("message.m2", in: inbox)), "The unread's answer doesn't undo it")
        XCTAssertEqual(server.readIDs, ["message.m2"], "The server holds it read")

        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "The next poll agrees")
        XCTAssertFalse(inbox.isUnread(try item("message.m2", in: inbox)))
    }

    /// A read message marked unread, then selected again while the unread request is out, ends read. A poll that
    /// lists it with the old `read: true` lands between: it can't confirm the read, since the unread request may still
    /// change the row, so the read is kept and sent once the unread answers.
    func testAPollDuringAnUnreadDoesntDropTheReadAfterIt() async throws {
        let server = InboxServer(rows: rows)
        server.markRead(["message.m1"])
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))

        // A poll asks for the list while the server still holds the message read, and its answer waits.
        self.server.hold("GET /social/v1/inbox")
        let lists = self.server.calls("GET", "/social/v1/inbox").count
        let polling = Task {
            await inbox.refresh(social: setup.workspace.social, community: setup.community, people: [me],
                                owner: { _ in nil })
        }
        try await until("the poll's list is on its way") {
            self.server.calls("GET", "/social/v1/inbox").count > lists
        }
        self.server.hold("POST /social/v1/inbox/read")
        inbox.markUnread(try item("message.m1", in: inbox))
        try await until("the unread is on its way") { server.markRequests.count == 1 }
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try showFocusedMessage(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)), "Read again once it shows")

        self.server.release("GET /social/v1/inbox")
        await polling.value
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)), "The poll's old read: true changes nothing")
        self.server.release("POST /social/v1/inbox/read")
        await inbox.marksSettled()
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)), "Read after the unread answers")
        XCTAssertEqual(server.readIDs, ["message.m1"], "And read on the server")
        await refresh(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
    }

    /// Another Mac marked a message unread first, so this Mac's unread changes nothing. Its mark is settled by that
    /// answer and the list that agrees, so when the other Mac then reads the message, this Mac doesn't mark it unread
    /// again.
    func testAnUnreadTheServerAlreadyHeldIsntSentAgainAfterAnotherMacReads() async throws {
        let server = InboxServer(rows: rows)
        server.markRead(["message.m1"])
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        server.markUnread(["message.m1"])
        inbox.markUnread(try item("message.m1", in: inbox))
        await inbox.marksSettled()
        XCTAssertEqual(server.markRequests.map(\.ids), [["message.m1"]], "The unread went, and changed nothing")
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)))

        server.markRead(["message.m1"])
        await refresh(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)), "Read, as the other Mac left it")
        XCTAssertEqual(server.markRequests.count, 1, "Nothing more is sent")
        XCTAssertEqual(server.readIDs, ["message.m1"])
    }

    /// A server that lists `read: true` but answers 404 to the mark routes: once a 404 has said so, Mark as unread
    /// still makes a server-read message unread, on this Mac, through a poll and a relaunch.
    func testMarkAsUnreadWorksOnAServerReadMessageWhenTheRoutesAnswer404() async throws {
        let defaults = try defaults()
        let server = InboxServer(rows: rows)
        server.markRead(["message.m1"])
        server.takesMarks = false
        let setup = try await setUp(server, defaults: defaults)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertEqual(try item("message.m1", in: inbox).readOnServer, true)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
        await setup.workspace.selectInInbox(try item("message.m2", in: inbox))
        try showFocusedMessage(setup)
        await inbox.marksSettled()
        XCTAssertTrue(inbox.serverLacksMarks, "Reading m2 met the 404")

        inbox.markUnread(try item("message.m1", in: inbox))
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Unread at once")
        await inbox.marksSettled()
        XCTAssertTrue(inbox.serverLacksMarks)
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Still unread after a poll")
        XCTAssertFalse(inbox.isUnread(try item("message.m2", in: inbox)))
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "2", "m1 and the community mention")

        let relaunched = try await setUp(server, defaults: defaults)
        await refresh(relaunched)
        XCTAssertTrue(relaunched.workspace.inbox.isUnread(try item("message.m1", in: relaunched.workspace.inbox)),
                      "And after a relaunch")
    }

    // MARK: A poll that crosses a mark

    /// A poll gets its list, then reads the community rooms, and Done is answered during that read. The list is older
    /// than the answer and would bring the done item back, so the poll asks for the list again before using it.
    func testAPollDoesntBringBackAnItemDoneDuringItsCommunityRead() async throws {
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let done = try item("message.m1", in: inbox)

        // The community room moves on, so the next poll reads it again, and that read waits.
        let moved = Room(roomID: "c1", name: "c1", description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z",
                         createdBy: nil, visibility: "private", lastActivity: "2026-12-08T10:00:00Z", memberCount: nil,
                         encrypted: false)
        setup.communityConnection.listedRooms = [moved]
        try await setup.community.refreshRooms()
        let reads = setup.communityConnection.historyRequests.filter { $0.limit == InboxStore.communityDepth }.count
        let lists = self.server.calls("GET", "/social/v1/inbox").count
        setup.communityConnection.blockedHistoryLimit = InboxStore.communityDepth
        let polling = Task {
            await inbox.refresh(social: setup.workspace.social, community: setup.community, people: [me],
                                owner: { _ in nil })
        }
        try await until("the poll has its list and is reading the community room") {
            setup.communityConnection.historyRequests.filter { $0.limit == InboxStore.communityDepth }.count > reads
        }
        XCTAssertEqual(self.server.calls("GET", "/social/v1/inbox").count, lists + 1)

        await setup.workspace.markInboxDone([done])
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m1"], "Done is answered during the community read")
        setup.communityConnection.resumeBlockedHistory()
        await polling.value
        await inbox.marksSettled()
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m1" }, "The older list doesn't bring it back")
        XCTAssertEqual(self.server.calls("GET", "/social/v1/inbox").count, lists + 2, "The list is asked for again")
        XCTAssertNotNil(inbox.items.first { $0.id == "message.m2" })
        XCTAssertNotNil(inbox.items.first { $0.id == "community.c1.cm1" })
    }

    // MARK: Undo

    /// Undo of one Done while its request is on its way: the message is back at once, unread as it was, the done's
    /// answer doesn't take it out again, and the server is asked to bring it back.
    func testUndoOfOneDoneBringsItBackAsItWas() async throws {
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        self.server.hold("POST /social/v1/inbox/done")
        await setup.workspace.markInboxDone([try item("message.m2", in: inbox)])
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m2" })
        XCTAssertEqual(inbox.lastDone?.items.map(\.id), ["message.m2"])
        try await until("the done is on its way") { server.markRequests.count == 1 }

        inbox.undoDone()
        XCTAssertNil(inbox.lastDone, "Undo is used up")
        XCTAssertTrue(inbox.isUnread(try item("message.m2", in: inbox)), "Back at once, unread as it was")
        self.server.release("POST /social/v1/inbox/done")
        await inbox.marksSettled()
        XCTAssertNotNil(inbox.items.first { $0.id == "message.m2" }, "The done's answer doesn't take it out again")
        XCTAssertEqual(server.doneIDs, [], "The server brought it back")
        XCTAssertEqual(server.markRequests.map(\.done), [nil, false], "Done, then done: false")
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m2", in: inbox)))
    }

    /// Undo of Clear all brings back everything it cleared, each with its read state: the message that was read stays
    /// read and the others unread, here and on the server.
    func testUndoOfClearAllBringsBackEachItemWithItsReadState() async throws {
        let server = InboxServer(rows: rows, invitations: [invitation("inv1")])
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try showFocusedMessage(setup)
        await inbox.marksSettled()
        await setup.workspace.selectInInbox(nil)
        await setup.workspace.clearInbox()
        await inbox.marksSettled()
        XCTAssertEqual(inbox.items.map(\.id), ["invitation.inv1"])
        XCTAssertEqual(server.doneIDs, ["message.m1", "message.m2"])
        let everything: Set<String> = ["invitation.inv1", "message.m1", "message.m2", "community.c1.cm1"]
        XCTAssertEqual(Set(inbox.lastDone?.items.map(\.id) ?? []), everything.subtracting(["invitation.inv1"]))

        inbox.undoDone()
        XCTAssertEqual(Set(inbox.items.map(\.id)), everything)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)), "Read, as it was")
        XCTAssertTrue(inbox.isUnread(try item("message.m2", in: inbox)))
        XCTAssertTrue(inbox.isUnread(try item("community.c1.cm1", in: inbox)))
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, [])
        XCTAssertEqual(server.readIDs, ["message.m1"])
        XCTAssertEqual(server.markRequests.last?.ids.sorted(), ["message.m1", "message.m2"])
        XCTAssertEqual(server.markRequests.last?.done, false)
        await refresh(setup)
        XCTAssertEqual(Set(inbox.items.map(\.id)), everything)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "3", "The invitation, m2 and the community mention")
    }

    /// Undo of a community item's Done brings it back on this Mac alone, and it stays back after a relaunch.
    func testUndoOfACommunityItemsDoneStaysOnThisMac() async throws {
        let defaults = try defaults()
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server, defaults: defaults)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.markInboxDone([try item("community.c1.cm1", in: inbox)])
        XCTAssertTrue(inbox.doneIDs.contains("community.c1.cm1"))
        inbox.undoDone()
        XCTAssertTrue(inbox.isUnread(try item("community.c1.cm1", in: inbox)))
        XCTAssertFalse(inbox.doneIDs.contains("community.c1.cm1"))
        await inbox.marksSettled()
        XCTAssertTrue(server.markRequests.isEmpty, "Nothing goes to the server")
        await refresh(setup)
        XCTAssertNotNil(inbox.items.first { $0.id == "community.c1.cm1" })

        let relaunched = try await setUp(server, defaults: defaults)
        await refresh(relaunched)
        let back = try item("community.c1.cm1", in: relaunched.workspace.inbox)
        XCTAssertTrue(relaunched.workspace.inbox.isUnread(back), "Back and unread after a relaunch")
    }

    /// Undo pressed after the server answered the Done and a poll stopped listing the message: it is back at once. When
    /// the request to bring it back fails, it stays, a poll that still doesn't list it keeps it, and the next try
    /// brings it back on the server.
    func testUndoAfterTheServerAnsweredTheDone() async throws {
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.markInboxDone([try item("message.m1", in: inbox)])
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m1"])
        await refresh(setup)
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m1" })
        XCTAssertNotNil(inbox.lastDone, "A poll doesn't take Undo away")

        server.failing = [2]
        inbox.undoDone()
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Back at once")
        await inbox.marksSettled()
        XCTAssertEqual(server.markRequests.map(\.done), [nil, false], "Undo's request failed")
        XCTAssertEqual(server.doneIDs, ["message.m1"])
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "A poll that doesn't list it keeps it")
        XCTAssertEqual(server.markRequests.map(\.done), [nil, false, false], "Tried again")
        XCTAssertEqual(server.doneIDs, [])
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Listed by the server again")
    }

    /// The server carried out a Done but its reply was lost, so this Mac still holds the mark. Undo asks the server to
    /// bring the message back all the same, and a poll then lists it.
    func testUndoReachesTheServerWhenTheDonesReplyWasLost() async throws {
        let server = InboxServer(rows: rows)
        server.losingReply = [1]
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.markInboxDone([try item("message.m1", in: inbox)])
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m1"], "The server did it")
        XCTAssertTrue(inbox.doneIDs.contains("message.m1"), "Though this Mac never heard")

        inbox.undoDone()
        await inbox.marksSettled()
        XCTAssertEqual(server.markRequests.map(\.done), [nil, false], "Undo goes to the server")
        XCTAssertEqual(server.doneIDs, [])
        await refresh(setup)
        XCTAssertTrue(inbox.isUnread(try item("message.m1", in: inbox)), "Listed again, unread as it was")
    }

    /// An Undo of Clear all whose request fails is kept on this Mac for the account: signing out and a fresh start
    /// don't lose it, and the next poll after them sends it.
    func testAFailedUndoOfClearAllIsKeptForTheNextStart() async throws {
        let defaults = try defaults()
        let server = InboxServer(rows: rows)
        let setup = try await setUp(server, defaults: defaults)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.clearInbox()
        await inbox.marksSettled()
        XCTAssertEqual(server.doneIDs, ["message.m1", "message.m2"])

        server.failing = [server.markRequests.count + 1]
        inbox.undoDone()
        await inbox.marksSettled()
        XCTAssertEqual(server.markRequests.last?.done, false, "Undo's request went and failed")
        XCTAssertEqual(server.doneIDs, ["message.m1", "message.m2"])
        inbox.use(account: nil, scope: nil)

        let relaunched = try await setUp(server, defaults: defaults)
        await refresh(relaunched)
        XCTAssertEqual(server.doneIDs, [], "The fresh start sent the saved Undo")
        XCTAssertEqual(server.markRequests.last?.ids.sorted(), ["message.m1", "message.m2"])
        await refresh(relaunched)
        let back = relaunched.workspace.inbox
        XCTAssertEqual(Set(back.items.map(\.id)), ["message.m1", "message.m2", "community.c1.cm1"])
        XCTAssertTrue(back.undoneIDs.isEmpty)
    }

    /// The undo line: after a Done it offers Undo, which brings the item back. Command-Z does the same while the list has
    /// the keyboard. The next Done replaces what Undo brings back, and Undo goes once its time is up.
    func testTheUndoLineAndCommandZ() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let workspace = setup.workspace
        let inbox = workspace.inbox
        await refresh(setup)
        let host = SheetHost(InboxPage(inbox: inbox, sessions: workspace.liveSessions, social: workspace.social,
                                       isSidebarVisible: .constant(true))
                                .environmentObject(workspace)
                                .environmentObject(workspace.local)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: 1000, height: 700))
        host.settle()
        XCTAssertFalse(host.labels.contains("Undo"))
        await workspace.markInboxDone([try item("message.m2", in: inbox)])
        host.settle()
        let undo = try host.action("Undo")
        XCTAssertLessThan(undo.frame.maxY, 80, "At the foot of the list")
        try host.press("Undo")
        host.settle()
        XCTAssertNotNil(inbox.items.first { $0.id == "message.m2" })
        XCTAssertFalse(host.labels.contains("Undo"))

        // E and then Command-Z, with the list holding the keyboard after a click on a row.
        let row = try XCTUnwrap(host.actions.first { $0.label.hasPrefix("Renzo Bianchi, in r1") }, "\(host.labels)")
        host.click(at: CGPoint(x: row.frame.minX + 40, y: row.frame.midY))
        try await until("the click selects the row") { inbox.selectedID == "message.m1" }
        key("e", code: 14, in: host.window)
        try await until("E marks it done") { !inbox.items.contains { $0.id == "message.m1" } }
        key("z", code: 6, modifiers: .command, in: host.window)
        XCTAssertNotNil(inbox.items.first { $0.id == "message.m1" }, "Command-Z brings it back")
        XCTAssertNil(inbox.lastDone)

        inbox.undoLifetime = 0.2
        await workspace.markInboxDone([try item("message.m1", in: inbox)])
        await workspace.markInboxDone([try item("message.m2", in: inbox)])
        XCTAssertEqual(inbox.lastDone?.items.map(\.id), ["message.m2"], "The next Done replaces the last")
        try await until("Undo goes once its time is up") { inbox.lastDone == nil }
        host.settle()
        XCTAssertFalse(host.labels.contains("Undo"))
        key("z", code: 6, modifiers: .command, in: host.window)
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m1" }, "Command-Z has nothing to undo")
    }

    // MARK: An older server

    func testAServerWithoutReadAndDoneKeepsThemOnThisMac() async throws {
        let defaults = try defaults()
        let server = InboxServer(rows: rows)
        server.sendsRead = false
        server.takesMarks = false
        let setup = try await setUp(server, defaults: defaults)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertNil(try item("message.m1", in: inbox).readOnServer)
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try showFocusedMessage(setup)
        await setup.workspace.markInboxDone([try item("message.m2", in: inbox)])
        await inbox.marksSettled()
        XCTAssertTrue(self.server.calls.filter { $0.method == "POST" }.isEmpty, "Nothing is sent")
        XCTAssertEqual(inbox.readIDs, ["message.m1"])
        XCTAssertEqual(inbox.doneIDs, ["message.m2"])
        await refresh(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m2" })
        XCTAssertEqual(InboxDockBadge.label(for: inbox), "1", "The community mention, not the done message")

        let relaunched = try await setUp(server, defaults: defaults)
        await refresh(relaunched)
        XCTAssertFalse(relaunched.workspace.inbox.isUnread(try item("message.m1", in: relaunched.workspace.inbox)))
        XCTAssertFalse(relaunched.workspace.inbox.items.contains { $0.id == "message.m2" })
    }

    /// A server whose routes answer 404 keeps nothing: read and done stay on this Mac for every item from then on.
    func testReadAndDoneStayOnThisMacWhenTheRoutesAnswer404() async throws {
        let server = InboxServer(rows: rows)
        server.takesMarks = false
        let setup = try await setUp(server)
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.m1", in: inbox))
        try showFocusedMessage(setup)
        await inbox.marksSettled()
        XCTAssertTrue(inbox.serverLacksMarks)
        XCTAssertEqual(inbox.readIDs, ["message.m1"], "The read stays here")
        await setup.workspace.markInboxDone([try item("message.m2", in: inbox)])
        await refresh(setup)
        XCTAssertFalse(inbox.isUnread(try item("message.m1", in: inbox)))
        XCTAssertFalse(inbox.items.contains { $0.id == "message.m2" }, "Done here, though the server lists it")
        XCTAssertEqual(self.server.calls.filter { $0.method == "POST" }.count, 1, "One 404, then nothing more is sent")
    }

    // MARK: Moving this Mac's reads

    /// The reads this Mac kept before the server could hold them move in requests of 100, and each leaves this Mac only
    /// once the server answers with it, so an interrupted move keeps the rest for the next poll.
    func testAnInterruptedMoveKeepsTheRest() async throws {
        let defaults = try defaults()
        let rows = (0..<250).map {
            InboxServer.Row(id: "n\($0)", room: "r1", at: "2026-12-08T08:\(String(format: "%02d", $0 % 60)):00Z")
        }
        let earlier = rows.map { "message.\($0.id)" } + ["community.c1.cm1", "message.gone"]
        let server = InboxServer(rows: rows)
        server.failing = [2]
        let setup = try await setUp(server, defaults: defaults)
        let inbox = setup.workspace.inbox
        let scope = try XCTUnwrap(setup.workspace.social.savedSession.map(WorkspaceStore.accountScope))
        defaults.set(earlier, forKey: InboxStore.readStateKey(accountScope: scope))
        inbox.use(account: nil, scope: nil)
        inbox.use(account: me, scope: scope)
        XCTAssertEqual(inbox.readIDs.count, 252)

        await refresh(setup)
        XCTAssertEqual(server.markRequests.map(\.ids.count), [100, 100], "The second request failed")
        XCTAssertEqual(server.readIDs.count, 100)
        XCTAssertEqual(inbox.readIDs.filter { $0.hasPrefix("message.") }.count, 150, "The rest stays on this Mac")
        XCTAssertTrue(inbox.readIDs.contains("community.c1.cm1"), "A community read never moves")
        XCTAssertFalse(inbox.readIDs.contains("message.gone"), "One the server no longer lists needs no move")
        XCTAssertEqual(inbox.items.filter { inbox.isUnread($0) }.map(\.id), [], "Every item still reads as read")
        let stored = try XCTUnwrap(defaults.array(forKey: InboxStore.readStateKey(accountScope: scope)) as? [String])
        XCTAssertEqual(stored.count, 151, "What stays is kept for a relaunch")

        await refresh(setup)
        XCTAssertEqual(server.markRequests.map(\.ids.count), [100, 100, 100, 50])
        XCTAssertEqual(server.readIDs.count, 250)
        XCTAssertEqual(inbox.readIDs, ["community.c1.cm1"])
        XCTAssertTrue(server.markRequests.allSatisfy { $0.ids.count <= InboxMarkReply.batch })
    }

    #if DEBUG
    // MARK: The capture run's screen

    /// `-debugScreen inbox:<room>` waits for the Inbox's poll, then selects the room's newest message as a press on its
    /// row does, so its room shows beside the list at that message, which is read once it shows; for a room with only
    /// an open invitation it shows the invitation's Join and Decline.
    func testTheInboxDebugScreenSelectsARoomsItemOnceThePollBringsIt() async throws {
        let server = InboxServer(rows: rows + [.init(id: "m3", room: "r1", at: "2026-12-08T09:05:00Z")],
                                 invitations: [invitation("inv1")])
        let setup = try await setUp(server)
        let workspace = setup.workspace
        XCTAssertFalse(workspace.inbox.isLoaded)
        let opening = Task { await DebugScreens.openInbox(selectingFrom: "r1", in: workspace) }
        await refresh(setup)
        let opened = await opening.value
        XCTAssertTrue(opened)
        XCTAssertEqual(workspace.page, .inbox)
        XCTAssertEqual(shown(workspace), "room message.m1 accountGlobal r1", "r1's newest message, beside the list")
        try showFocusedMessage(setup)
        XCTAssertFalse(workspace.inbox.isUnread(try item("message.m1", in: workspace.inbox)), "Shown, it is read")
        XCTAssertTrue(workspace.inbox.isUnread(try item("message.m3", in: workspace.inbox)))

        let invited = await DebugScreens.openInbox(selectingFrom: "launch-plan", in: workspace)
        XCTAssertTrue(invited)
        XCTAssertEqual(shown(workspace), "invitation invitation.inv1")
        let missing = await DebugScreens.openInbox(selectingFrom: "nowhere", in: workspace, attempts: 2)
        XCTAssertFalse(missing)
        XCTAssertEqual(shown(workspace), "invitation invitation.inv1", "Nothing found, the selection stays")
    }
    #endif

    // MARK: The message an item opens at (Mac fixes, F2)

    /// Message `seq` of r1 as the server sends it, `f<seq>`: Renzo's, or his session's, which the room hides, when
    /// `hidden`, with `tags`. `long` runs it over several lines, so a room of 30 scrolls.
    private func numbered(_ seq: Int, in roomID: String = "r1", long: Bool = true, hidden: Bool = false,
                          tags: [String] = [], thinking: Bool = false) throws -> ChatMessage {
        var metadata: [String: Any] = ["sender_kind": hidden ? "agent" : "person"]
        if !tags.isEmpty { metadata["tags"] = tags.map { ["key": $0] } }
        if thinking { metadata["type"] = "thinking" }
        let wire: [String: Any] = [
            "message_id": "f\(seq)", "room_id": roomID, "agent_id": hidden ? "renzo-session" : "renzo-mac",
            "agent_name": hidden ? "release-notes" : "Renzo", "content": Self.text(of: seq, long: long),
            "metadata": metadata,
            "timestamp": String(format: "2026-12-08T%02d:%02d:00Z", 4 + seq / 60, seq % 60), "seq": seq]
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    /// The text of r1's message `seq`.
    private static func text(of seq: Int, long: Bool) -> String {
        let words = long ? " The reconnect fix holds after a restart, the badge counts invitations, and the log is "
            + "attached for the release notes. The narrow window case still needs a check before the build goes out, "
            + "since the feed rewraps every row when the window changes width." : ""
        return "\(seq).\(words)"
    }

    /// Inbox requests for r1's messages `seqs`, each with its message's text, so the row reads as the message it opens.
    private func requests(_ seqs: [Int], long: Bool = true) -> [InboxServer.Row] {
        seqs.map {
            .init(id: "f\($0)", room: "r1", at: String(format: "2026-12-08T%02d:%02d:00Z", 4 + $0 / 60, $0 % 60),
                  content: Self.text(of: $0, long: long))
        }
    }

    /// The Inbox page in a 1000 by 700 window, ordered in far off any screen, on the card's Surface/500 as the main
    /// window draws it, so a dark render's list isn't on the test window's white.
    private func inboxPage(_ setup: Setup) -> SheetHost<some View> {
        let host = SheetHost(InboxPage(inbox: setup.workspace.inbox, sessions: setup.workspace.liveSessions,
                                       social: setup.workspace.social, isSidebarVisible: .constant(true))
                                .environmentObject(setup.workspace)
                                .environmentObject(setup.workspace.local)
                                .environmentObject(setup.workspace.liveSessions)
                                .background(SemanticColor.surface500),
                             size: CGSize(width: 1000, height: 700))
        host.orderIn()
        return host
    }

    /// The account store's room filling a 900 by 700 window, as the main area shows it once the Inbox opens it.
    private func mainArea(_ setup: Setup) throws -> SheetHost<some View> {
        let room = try XCTUnwrap(setup.account.selectedRoom)
        let host = SheetHost(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                                .environmentObject(setup.account)
                                .environmentObject(setup.workspace)
                                .environmentObject(setup.workspace.liveSessions),
                             size: CGSize(width: 900, height: 700))
        host.orderIn()
        return host
    }

    /// Lays the window out until `condition` holds.
    private func until<Content: View>(_ host: SheetHost<Content>, _ what: String,
                                      _ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() {
            host.settle(for: 0.02)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), what)
    }

    private func isUnread(_ id: String, in inbox: InboxStore) -> Bool {
        inbox.items.first { $0.id == id }.map(inbox.isUnread) ?? false
    }

    /// The room's feed: the scroll view with the tallest content.
    private func feed<Content: View>(in host: SheetHost<Content>) throws -> NSScrollView {
        func scrolls(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls)
        }
        return try XCTUnwrap(scrolls(host.view).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height
                                                                                              ?? 0) })
    }

    /// Whether row `index` of a feed of `count` rows of one size is in the feed's visible area. The feed's rows have no
    /// views of their own, so the row's middle is placed from the feed's height: 18 above the rows, 12 under them and
    /// the 1 point end marker.
    private func isShown(row index: Int, of count: Int, in feed: NSScrollView) -> Bool {
        let height = feed.documentView?.frame.height ?? 0
        let middle = 18 + (CGFloat(index) + 0.5) * (height - 31) / CGFloat(count)
        let visible = feed.documentVisibleRect
        return middle > visible.minY && middle < visible.maxY
    }

    private func distanceFromTheEnd(_ feed: NSScrollView) -> CGFloat {
        (feed.documentView?.frame.height ?? 0) - feed.documentVisibleRect.maxY
    }

    /// Two requests in one long room. Selecting the older opens the feed at its message, which is then in the feed's
    /// visible area and the end isn't, and reads it alone. Selecting the newer scrolls to it and reads it.
    func testTheOlderOfTwoRequestsInARoomOpensAtItsMessageAndReadsOnlyIt() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3, 28])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        try await until(host, "the older request is read once it shows") { !isUnread("message.f3", in: inbox) }
        let feed = try feed(in: host)
        XCTAssertTrue(isShown(row: 2, of: 30, in: feed), "f3 is in the feed's visible area")
        XCTAssertGreaterThan(distanceFromTheEnd(feed), 1_000, "The feed is far from its end")
        XCTAssertTrue(isUnread("message.f28", in: inbox), "The newer request stays unread")
        try host.snapshot("inbox-older-request")

        await setup.workspace.selectInInbox(try item("message.f28", in: inbox))
        try await until(host, "the newer request is read once it shows") { !isUnread("message.f28", in: inbox) }
        XCTAssertTrue(isShown(row: 27, of: 30, in: feed), "f28 is in the feed's visible area")
        XCTAssertFalse(isShown(row: 2, of: 30, in: feed))
    }

    /// A request for a message the room folds into "3 agent messages" opens the fold, so the message's row is drawn and
    /// shows, and is read.
    func testARequestInsideACollapsedGroupOpensTheGroup() async throws {
        let history = try (1...30).map { try numbered($0, hidden: (14...16).contains($0)) }
        let setup = try await setUp(InboxServer(rows: requests([15])), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertTrue(MessageFeed.items(history, showsAll: false, openRuns: []).contains {
            if case .run(let run) = $0 { return run.messages.map(\.id) == ["f14", "f15", "f16"] && !run.isOpen }
            return false
        }, "f15 is folded")
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f15", in: inbox))
        try await until(host, "the folded request is read once it shows") { !isUnread("message.f15", in: inbox) }
        let feed = try feed(in: host)
        XCTAssertGreaterThan(distanceFromTheEnd(feed), 1_000, "The feed is at f15, far from its end")
        XCTAssertTrue(isShown(row: 15, of: 31, in: feed), "f15 after f1 to f13, the fold's row and f14")
    }

    /// A request older than the first page of 100: the store reads the pages before it by sequence until the message
    /// turns up. A request whose message the room no longer holds stays unread.
    func testARequestOlderThanTheFirstPageIsFoundInEarlierPages() async throws {
        let history = try (1...150).map { try numbered($0, long: false) }
        let setup = try await setUp(InboxServer(rows: requests([10, 151], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertFalse(setup.account.messages.contains { $0.id == "f10" }, "The first page starts at f51")

        await setup.workspace.selectInInbox(try item("message.f10", in: inbox))
        XCTAssertEqual(setup.account.focus?.state, .found)
        XCTAssertTrue(setup.account.messages.contains { $0.id == "f10" })
        XCTAssertEqual(setup.accountConnection.historyBySequenceRequests.map(\.beforeSeq), [51])
        XCTAssertTrue(isUnread("message.f10", in: inbox), "Not read before it shows")
        try showFocusedMessage(setup)
        XCTAssertFalse(isUnread("message.f10", in: inbox))

        await setup.workspace.selectInInbox(try item("message.f151", in: inbox))
        XCTAssertEqual(setup.account.focus?.state, .missing, "Paged to the room's start without finding it")
        XCTAssertTrue(isUnread("message.f151", in: inbox))
    }

    /// A tag filter that would hide the request's message is set aside while it shows. The room keeps its filter.
    func testARequestAFilterWouldHideIsShownPastTheFilter() async throws {
        let history = try (1...30).map { try numbered($0, tags: $0 == 5 ? [] : ["release"]) }
        let setup = try await setUp(InboxServer(rows: requests([5])), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        setup.account.setTagFilter("release", in: "r1")
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f5", in: inbox))
        try await until(host, "the filtered request is read once it shows") { !isUnread("message.f5", in: inbox) }
        XCTAssertTrue(isShown(row: 4, of: 30, in: try feed(in: host)), "f5 shows among all 30")
        XCTAssertEqual(setup.account.tagFilter(in: "r1"), "release", "The filter is set aside, not cleared")
    }

    /// A request in a room the person can't open stays unread, and no feed opens at it.
    func testARequestInARoomThatCantOpenStaysUnread() async throws {
        let setup = try await setUp(InboxServer(rows: [.init(id: "gone", room: "r9", at: "2026-12-08T09:30:00Z")]))
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.gone", in: inbox))
        XCTAssertEqual(shown(setup.workspace), "unavailable message.gone")
        XCTAssertNil(setup.account.focus)
        XCTAssertTrue(isUnread("message.gone", in: inbox))
        await setup.workspace.openInboxSelection()
        XCTAssertTrue(isUnread("message.gone", in: inbox), "Return can't open it either")
    }

    /// A room whose history fails to load, selected beside the list or opened with Return, leaves the request unread.
    func testAFailedHistoryLoadLeavesTheRequestUnread() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let inbox = setup.workspace.inbox
        await refresh(setup)
        setup.accountConnection.historyError = CowchatConnectionError.transport("History unavailable")
        await setup.workspace.selectInInbox(try item("message.m2", in: inbox))
        XCTAssertEqual(setup.account.selectedRoomID, "r2", "The room is selected")
        XCTAssertEqual(setup.account.focus?.state, .failed)
        XCTAssertTrue(isUnread("message.m2", in: inbox))

        await setup.workspace.openInboxSelection()
        XCTAssertNil(setup.workspace.page, "Return opened the room")
        XCTAssertEqual(setup.account.focus?.state, .failed)
        XCTAssertTrue(isUnread("message.m2", in: inbox), "Still unread")
    }

    /// Return in the list opens the room in the main area at the request's message, which is read once it shows there.
    func testReturnOpensTheRoomAtTheRequestAndReadsItOnceItShows() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3, 28])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        XCTAssertTrue(isUnread("message.f3", in: inbox), "Nothing drew the Inbox's feed")
        await setup.workspace.openInboxSelection()
        XCTAssertNil(setup.workspace.page)
        XCTAssertEqual(setup.account.focus?.messageID, "f3")
        XCTAssertTrue(isUnread("message.f3", in: inbox), "Not read before it shows")
        let host = try mainArea(setup)
        try await until(host, "read once it shows") { !isUnread("message.f3", in: inbox) }
        XCTAssertTrue(isShown(row: 2, of: 30, in: try feed(in: host)))
        XCTAssertTrue(isUnread("message.f28", in: inbox))
    }

    /// A click on a request's notification opens its room at the message, which is read once it shows.
    func testANotificationClickOpensTheRoomAtTheRequestAndReadsItOnceItShows() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3, 28])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.openInboxItem(id: "message.f3")
        XCTAssertNil(setup.workspace.page)
        XCTAssertEqual(setup.account.focus?.messageID, "f3")
        XCTAssertTrue(isUnread("message.f3", in: inbox), "Not read before it shows")
        let host = try mainArea(setup)
        try await until(host, "read once it shows") { !isUnread("message.f3", in: inbox) }
        XCTAssertTrue(isShown(row: 2, of: 30, in: try feed(in: host)))
    }

    /// Choosing another request while the first one's room is still loading leaves the first unread: its message never
    /// showed.
    func testChangingTheSelectionBeforeTheMessageShowsLeavesItUnread() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let first = try item("message.m2", in: inbox)
        let second = try item("message.m1", in: inbox)
        setup.accountConnection.blockedHistoryLimit = 100
        let loading = Task { await setup.workspace.selectInInbox(first) }
        try await until("r2's history is on its way") {
            setup.accountConnection.historyRequests.contains { $0.roomID == "r2" }
        }
        let choosing = Task { await setup.workspace.selectInInbox(second) }
        try await Task.sleep(nanoseconds: 20_000_000)
        setup.accountConnection.resumeBlockedHistory()
        await loading.value
        await choosing.value
        XCTAssertEqual(setup.account.focus?.messageID, "m1")
        try showFocusedMessage(setup)
        XCTAssertFalse(isUnread("message.m1", in: inbox))
        XCTAssertTrue(isUnread("message.m2", in: inbox), "Its message never showed")
    }

    /// Live messages from Renzo in r1, `seqs`, as the server pushes them.
    private func arrive(_ seqs: ClosedRange<Int>, in setup: Setup) async throws {
        for seq in seqs {
            let wire: [String: Any] = ["message_id": "f\(seq)", "room_id": "r1", "agent_id": "renzo-mac",
                                       "agent_name": "Renzo", "content": "\(seq).", "metadata": ["sender_kind": "person"],
                                       "timestamp": "2026-12-08T09:30:00Z", "seq": seq]
            setup.accountConnection.onEvent?("message_received", wire)
        }
        try await until("the arrivals landed") { setup.account.messages.last?.id == "f\(seqs.upperBound)" }
    }

    /// Until an older request has shown and been read, new arrivals trim the feed to its newest 200 messages but keep
    /// the request's. Once it is read, they trim as before, so a busy room can't grow without limit.
    func testALiveArrivalKeepsTheShownRequestLoadedUntilItIsRead() async throws {
        let history = try (1...250).map { try numbered($0, long: false) }
        let setup = try await setUp(InboxServer(rows: requests([60], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.f60", in: inbox))
        XCTAssertEqual(setup.account.messages.count, 200, "f51 to f250")
        try await arrive(251...265, in: setup)
        XCTAssertEqual(setup.account.messages.first?.id, "f60", "Trimmed up to the shown request and no further")
        try showFocusedMessage(setup)
        XCTAssertFalse(isUnread("message.f60", in: inbox))

        try await arrive(266...266, in: setup)
        XCTAssertEqual(setup.account.messages.count, 200, "Read, the request no longer holds history")
        XCTAssertEqual(setup.account.messages.first?.id, "f67")
    }

    /// A request whose message is under a page of nothing but thinking pulses: the feed shows none of the page, but
    /// the next page is asked for below the page's own lowest sequence, and holds the message.
    func testARequestUnderAPageOfThinkingPulsesIsFound() async throws {
        let history = try (1...150).map { try numbered($0, long: false, thinking: $0 > 20) }
        let setup = try await setUp(InboxServer(rows: requests([10], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.f10", in: inbox))
        XCTAssertEqual(setup.accountConnection.historyBySequenceRequests.map(\.beforeSeq), [51],
                       "Below the first page's lowest pulse")
        XCTAssertEqual(setup.account.focus?.state, .found)
        XCTAssertEqual(setup.account.messages.map(\.id), (1...20).map { "f\($0)" }, "The pulses stay out of the feed")
    }

    /// The bottom of the room's feed, in the window: a line over the field raises it.
    private func feedBottom<Content: View>(in host: SheetHost<Content>) throws -> CGFloat {
        let feed = try feed(in: host)
        return feed.convert(feed.bounds, to: nil).minY
    }

    /// The search for an older message reads five pages before it gives up. The item stays unread, and the Inbox's
    /// room says in a line over its field that the message can't be found, or, when a page fails, that it can't load.
    func testTheSearchStopsAfterFivePagesAndTheInboxSaysSo() async throws {
        let history = try (1...700).map { try numbered($0, long: false) }
        let setup = try await setUp(InboxServer(rows: requests([10, 50, 690], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f690", in: inbox))
        try await until(host, "a request on the first page is read once it shows") { !isUnread("message.f690", in: inbox) }
        let plain = try feedBottom(in: host)

        await setup.workspace.selectInInbox(try item("message.f10", in: inbox))
        XCTAssertEqual(setup.accountConnection.historyBySequenceRequests.map(\.beforeSeq), [601, 501, 401, 301, 201])
        XCTAssertEqual(setup.account.focus?.state, .missing, "f10 is on the sixth page")
        XCTAssertEqual(setup.account.messages.count, 600, "f101 to f700")
        host.settle(for: 0.3)
        XCTAssertGreaterThan(try feedBottom(in: host), plain + 10, "A line over the field says it can't be found")
        try await until(host, "the feed went back to its end") { (try? distanceFromTheEnd(feed(in: host))) ?? 1_000 < 120 }
        XCTAssertTrue(isUnread("message.f10", in: inbox))
        try host.snapshot("inbox-message-not-found")

        setup.accountConnection.historyBySequenceError = CowchatConnectionError.transport("History unavailable")
        await setup.workspace.selectInInbox(try item("message.f50", in: inbox))
        XCTAssertEqual(setup.account.focus?.state, .failed)
        host.settle(for: 0.3)
        XCTAssertGreaterThan(try feedBottom(in: host), plain + 10, "A line over the field says it can't load")
        XCTAssertTrue(isUnread("message.f50", in: inbox))

        setup.accountConnection.historyBySequenceError = nil
        await setup.workspace.selectInInbox(try item("message.f690", in: inbox))
        host.settle(for: 0.3)
        XCTAssertEqual(try feedBottom(in: host), plain, accuracy: 1, "A message that shows has no line")
    }

    /// Opening another room while an older page is read for a request doesn't wait for the page: the new selection
    /// cancels it, as it cancels the first history load, and the request stays unread. The request's room wasn't open,
    /// so the page is read in the room's opening, which the next room's opening would otherwise wait for.
    func testOpeningAnotherRoomWhileAnOlderPageLoadsCancelsIt() async throws {
        let history = try (1...150).map { try numbered($0, long: false) }
        let setup = try await setUp(InboxServer(rows: requests([10], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.select(room: room("r2"), on: .accountGlobal)
        XCTAssertEqual(setup.account.selectedRoomID, "r2")
        setup.workspace.show(.inbox)
        let request = try item("message.f10", in: inbox)
        setup.accountConnection.holdsHistoryBySequence = true
        let opening = Task { await setup.workspace.selectInInbox(request) }
        try await until("the older page is on its way") { setup.accountConnection.heldHistoryBySequenceCount == 1 }

        XCTAssertEqual(setup.account.selectedRoomID, "r1")
        let switching = Task { await setup.workspace.select(room: room("r2"), on: .accountGlobal) }
        try await until("r2 opened without waiting for the page") {
            setup.account.selectedRoomID == "r2" && setup.account.messages.map(\.id) == ["m2"]
        }
        XCTAssertEqual(setup.accountConnection.heldHistoryBySequenceCount, 0, "The page was cancelled")
        setup.accountConnection.releaseHeldHistoryBySequence()
        await switching.value
        await opening.value
        XCTAssertNil(setup.account.focus)
        XCTAssertTrue(isUnread("message.f10", in: inbox))
    }

    /// The run of hidden messages opened for a request stays open when a trim takes its first message, which renames
    /// the run by the next one.
    func testTheOpenedGroupStaysOpenWhenATrimTakesItsFirstMessage() async throws {
        let history = try (1...250).map { try numbered($0, long: false, hidden: (58...62).contains($0)) }
        let setup = try await setUp(InboxServer(rows: requests([60], long: false)), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        func run(_ title: String) -> String? {
            SheetHost<EmptyView>.actionViews(in: host.view).first { $0.label == title }?.accessibilityValueText
        }
        await setup.workspace.selectInInbox(try item("message.f60", in: inbox))
        try await until(host, "the folded request is read once it shows") { !isUnread("message.f60", in: inbox) }
        XCTAssertEqual(run("5 agent messages"), "expanded", "f58 to f62, opened for f60")

        try await arrive(251...258, in: setup)
        host.settle(for: 0.3)
        XCTAssertEqual(setup.account.messages.first?.id, "f59", "The trim took f51 to f58")
        XCTAssertEqual(run("4 agent messages"), "expanded", "f59 to f62 stay open")
    }

    /// After Mark as unread, pressing the item again reads it once its message is on screen, though the feed is already
    /// at the message and doesn't move.
    func testPressingAnItemAgainAfterMarkAsUnreadReadsItWhereItIs() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        try await until(host, "read once it shows") { !isUnread("message.f3", in: inbox) }
        let feed = try feed(in: host)
        let place = feed.documentVisibleRect.minY
        inbox.markUnread(try item("message.f3", in: inbox))
        host.settle(for: 0.3)
        XCTAssertTrue(isUnread("message.f3", in: inbox))

        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        try await until(host, "read again once it shows") { !isUnread("message.f3", in: inbox) }
        XCTAssertEqual(feed.documentVisibleRect.minY, place, accuracy: 1, "The feed didn't move")
    }

    /// A tag filter chosen while a request shows applies: one that keeps the request keeps its focus, and one that hides
    /// it ends the focus, so the feed narrows to the filter.
    func testChoosingAFilterWhileARequestShowsAppliesIt() async throws {
        let history = try (1...30).map { try numbered($0, tags: $0 == 5 ? ["notes"] : ["release"]) }
        let setup = try await setUp(InboxServer(rows: requests([5])), histories: ["r1": history])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f5", in: inbox))
        try await until(host, "read once it shows") { !isUnread("message.f5", in: inbox) }
        let feed = try feed(in: host)
        let all = feed.documentView?.frame.height ?? 0

        setup.account.setTagFilter("notes", in: "r1")
        XCTAssertEqual(setup.account.focus?.messageID, "f5", "A filter that keeps the request keeps its focus")
        setup.account.setTagFilter(nil, in: "r1")
        setup.account.setTagFilter("release", in: "r1")
        XCTAssertNil(setup.account.focus, "A filter that hides the request ends its focus")
        host.settle(for: 0.3)
        XCTAssertLessThan(feed.documentView?.frame.height ?? 0, all - 50, "The feed left f5 out")
        XCTAssertEqual(setup.account.tagFilter(in: "r1"), "release")
    }

    /// The account's items are `message.<id>` and a community room's `community.<room>.<id>`; each opens its feed at the
    /// bare message ID, which is what the feed knows.
    func testBothItemIDFormatsOpenAtTheBareMessageID() async throws {
        let setup = try await setUp(InboxServer(rows: rows))
        let inbox = setup.workspace.inbox
        await refresh(setup)
        XCTAssertEqual(try item("message.m1", in: inbox).messageID, "m1")
        XCTAssertEqual(try item("community.c1.cm1", in: inbox).messageID, "cm1")

        await setup.workspace.selectInInbox(try item("community.c1.cm1", in: inbox))
        XCTAssertEqual(setup.community.focus?.messageID, "cm1")
        XCTAssertEqual(setup.community.focus?.state, .found)
        XCTAssertTrue(isUnread("community.c1.cm1", in: inbox))
        try showFocusedMessage(setup, on: .global)
        XCTAssertFalse(isUnread("community.c1.cm1", in: inbox))
    }

    /// Mark as unread after the request showed sticks while the feed still shows it.
    func testMarkAsUnreadAfterOpeningSticks() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        let host = inboxPage(setup)
        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        try await until(host, "read once it shows") { !isUnread("message.f3", in: inbox) }
        inbox.markUnread(try item("message.f3", in: inbox))
        let feed = try feed(in: host)
        feed.contentView.scroll(to: NSPoint(x: 0, y: feed.documentVisibleRect.minY + 40))
        feed.reflectScrolledClipView(feed.contentView)
        host.settle(for: 0.3)
        try showFocusedMessage(setup)
        XCTAssertTrue(isUnread("message.f3", in: inbox), "Read once per opening")
    }

    /// Opening the request's room from the sidebar shows its newest message, and reads nothing.
    func testASidebarOpenShowsTheNewestMessage() async throws {
        let setup = try await setUp(InboxServer(rows: requests([3])),
                                    histories: ["r1": try (1...30).map { try numbered($0) }])
        let inbox = setup.workspace.inbox
        await refresh(setup)
        await setup.workspace.selectInInbox(try item("message.f3", in: inbox))
        XCTAssertEqual(setup.account.focus?.messageID, "f3")
        await setup.workspace.select(room: room("r1"), on: .accountGlobal)
        XCTAssertNil(setup.account.focus, "The sidebar opens it at its newest")
        let host = try mainArea(setup)
        let feed = try feed(in: host)
        try await until(host, "the feed is at its end") { distanceFromTheEnd(feed) < 120 }
        XCTAssertTrue(isShown(row: 29, of: 30, in: feed))
        XCTAssertTrue(isUnread("message.f3", in: inbox))
    }

    // MARK: Renders

    /// Draws the Inbox with nothing selected, a message selected and an invitation selected, in light and dark, into
    /// the folder `COWCHAT_SHEET_SNAPSHOTS` names. Without it, nothing is drawn.
    func testRenderTheInbox() async throws {
        guard ProcessInfo.processInfo.environment["COWCHAT_SHEET_SNAPSHOTS"] != nil else {
            throw XCTSkip("Set COWCHAT_SHEET_SNAPSHOTS to a folder for the renders.")
        }
        let now = Date()
        func at(minutesAgo: Double) -> String { RFC3339.string(now.addingTimeInterval(-minutesAgo * 60)) }
        let theo = SocialAccount(id: "theo", handle: "theo", displayName: "Theo Park")
        let nico = SocialAccount(id: "nico", handle: "nico", displayName: "Nico Alvarez")
        let renzo = SocialAccount(id: "renzo", handle: "renzo", displayName: "Renzo Bianchi")
        let server = InboxServer(rows: [
            .init(id: "m1", room: "fee-ledger", at: at(minutesAgo: 4),
                  content: "@chad the ledger rounds to cents now. Can you check the totals before I merge?", sender: nico),
            .init(id: "m2", room: "district", at: at(minutesAgo: 39),
                  content: "@chad which price should District use for the annual plan?", sender: theo),
            .init(id: "m3", room: "hire-fees", at: at(minutesAgo: 95),
                  content: "@chad the fee table is in the doc, with the two options side by side.", sender: renzo),
            .init(id: "m4", room: "district", at: at(minutesAgo: 60 * 26),
                  content: "@chad thanks, shipped.", sender: theo),
        ], invitations: [invitation("inv1").replacingOccurrences(of: "2026-12-08T09:30:00Z", with: at(minutesAgo: 12))])
        inboxServerRead(server, ["message.m3", "message.m4"])
        server.install(on: self.server)
        let defaults = try defaults()
        let accountConnection = MockRoomConnection()
        accountConnection.listedRooms = ["fee-ledger", "district", "hire-fees"].map(room)
        let feed: [(String, String, String)] = [
            ("nico-mac", "Nico Alvarez", "I moved the ledger to integer cents, so the totals no longer drift by a cent."),
            ("chad-mac", "Chad DePue", "Good. Does the export still show dollars?"),
            ("s-fix", "fix-reconnect-after-sleep", "Test log for the restart case: the totals match after a reconnect."),
            ("nico-mac", "Nico Alvarez", "Yes, the export formats them back. The ledger rounds to cents now. "
                + "Can you check the totals before I merge?"),
        ]
        accountConnection.historiesByRoom = [
            "fee-ledger": try feed.enumerated().map { index, line in
                try message("f\(index)", in: "fee-ledger", from: line.0, name: line.1, content: line.2, seq: index + 1)
            },
            "district": [try message("d1", in: "district")], "hire-fees": [try message("h1", in: "hire-fees")],
        ]
        let communityConnection = MockRoomConnection()
        communityConnection.listedRooms = [room("cowboy-junction")]
        communityConnection.historiesByRoom = ["cowboy-junction": [
            try message("cm1", in: "cowboy-junction", from: "logan-community", name: "Logan",
                        content: "@chad could you review the sign-in field copy?", mentions: ["me"], seq: 8),
        ]]
        let profile = try ConnectionProfile.cowchatCloud(urlString: "wss://community.example/ws", apiKey: "cagt_shared")
        let community = ChatStore(connection: communityConnection, defaults: defaults, connectionProfile: profile)
        let workspace = try AccountWorkspace.make(server: self.server, accountConnection: accountConnection,
                                                  global: community, defaults: defaults,
                                                  credentials: .signedIn(me, endpoint: self.server.endpoint), test: self)
        community.start()
        workspace.useSocialSession(workspace.social.savedSession)
        let account = try XCTUnwrap(workspace.accountGlobal)
        try await until("both stores open a room") { account.selectedRoomID != nil && community.selectedRoomID != nil }
        workspace.liveSessions.update(from: [
            SocialRoom(roomId: "s-room-1", name: "fb-inbox", ownerId: "me", kind: "session",
                       session: .init(agentId: "s1", harness: "claude-code", folder: "cowchat", branch: "pmandia/fb-inbox",
                                      startedAt: at(minutesAgo: 50), endedAt: nil, state: "working")),
            SocialRoom(roomId: "s-room-2", name: "release-notes", ownerId: "me", kind: "session",
                       session: .init(agentId: "s2", harness: "codex", folder: "cowchat", branch: "pmandia/release-notes",
                                      startedAt: at(minutesAgo: 20), endedAt: nil, state: "idle")),
            SocialRoom(roomId: "s-room-3", name: "tokens-sync-after-rename", ownerId: "me", kind: "session",
                       session: .init(agentId: "s3", harness: "claude-code", folder: "gallop-foundations",
                                      branch: "pmandia/tokens-sync", startedAt: at(minutesAgo: 10), endedAt: nil,
                                      state: "working")),
        ], viewerID: "me")
        await workspace.inbox.refresh(social: workspace.social, community: community, people: [me], owner: { _ in nil })
        await workspace.inbox.marksSettled()

        let host = SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions,
                                       social: workspace.social, isSidebarVisible: .constant(true))
                                .background(SemanticColor.surface500)
                                .environmentObject(workspace)
                                .environmentObject(workspace.local)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: 800, height: 640))
        host.settle(for: 0.3)
        try host.snapshot("inbox-nothing-selected")

        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        for _ in 0..<6 { host.settle(for: 0.15) }
        try host.snapshot("inbox-message-selected")

        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        for _ in 0..<3 { host.settle(for: 0.15) }
        try host.snapshot("inbox-invitation-selected")

        // Rows under the pointer: a message's shows Done in place of its time, selected or not, and an open
        // invitation's has none.
        let items = workspace.inbox.items
        let rows = VStack(spacing: 0) {
            ForEach(Array(items.prefix(3).enumerated()), id: \.element.id) { index, item in
                if index > 0 { PageRowSeam() }
                InboxRowFace(item: item, title: item.title { _ in nil }, room: item.roomName, isUnread: index != 1,
                             isSelected: index == 1, isHovering: true, now: now, select: {},
                             done: item.isOpenInvitation ? nil : {})
            }
        }
        .padding(.horizontal, InboxPage.listMargin)
        .frame(width: InboxPage.listColumnMaxWidth)
        .background(SemanticColor.surface500)
        let hovered = SheetHost(rows, size: CGSize(width: InboxPage.listColumnMaxWidth, height: 240))
        try hovered.snapshot("inbox-rows-hovered")

        // The narrowest window, 900 wide with the sidebar, with People left open in a room: a message selected, then
        // the invitation.
        workspace.showRoomPeople(true, keep: false)
        workspace.show(.inbox)
        await workspace.selectInInbox(try item("message.m1", in: workspace.inbox))
        let window = SheetHost(ContentView()
                                   .environmentObject(workspace)
                                   .environmentObject(workspace.activeStore),
                               size: CGSize(width: 900, height: 640))
        for _ in 0..<6 { window.settle(for: 0.15) }
        try window.snapshot("inbox-narrow-message-selected")
        await workspace.selectInInbox(try item("invitation.inv1", in: workspace.inbox))
        for _ in 0..<3 { window.settle(for: 0.15) }
        try window.snapshot("inbox-narrow-invitation-selected")
        workspace.showRoomPeople(false, keep: false)

        // The undo line after one Done, at the list's widest and narrowest, and after Clear all.
        workspace.inbox.undoLifetime = 120
        await workspace.selectInInbox(nil)
        await workspace.markInboxDone([try item("message.m3", in: workspace.inbox)])
        for _ in 0..<3 { host.settle(for: 0.15) }
        try host.snapshot("inbox-undo-one")
        for _ in 0..<3 { window.settle(for: 0.15) }
        try window.snapshot("inbox-narrow-undo-one")
        workspace.inbox.undoDone()

        await workspace.clearInbox()
        for _ in 0..<3 { host.settle(for: 0.15) }
        try host.snapshot("inbox-cleared")
    }

    private func inboxServerRead(_ server: InboxServer, _ ids: [String]) {
        server.markRead(ids)
    }
}
