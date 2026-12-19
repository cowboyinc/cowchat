import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// A teammate's conversation with one of Nico's sessions, on a fake account server with the routes the T3a server
/// report gives (Google teams plan, T3): Message on the Team page, the room while Nico hasn't answered, and the room
/// once he approves.
@MainActor
final class TeamConversationTests: XCTestCase {
    private let patrick = SocialAccount(id: "patrick", handle: "patrick", displayName: "Patrick Mandia")
    private let nico = SocialAccount(id: "nico", handle: "nico", displayName: "Nico Park")
    private var server: AccountServer!
    /// The conversation's state as the rooms route lists it, or nil before Message made it.
    private let state = Shared<String?>(nil)
    /// Whether the conversation's session has ended, as the room's conversation says.
    private let ended = Shared(false)
    /// Whether the account's room list leaves the room out, as one that hasn't caught up with the connection's does.
    private let hidesRoom = Shared(false)

    override func setUp() async throws {
        server = AccountServer()
    }

    override func tearDown() async throws { server.close() }

    nonisolated private func json(_ account: SocialAccount) -> String {
        #"{"id":"\#(account.id)","handle":"\#(account.handle)","display_name":"\#(account.displayName)"}"#
    }

    /// One of Nico's live sessions as `GET /social/v1/team` sends it, taking conversations.
    nonisolated private func teamSession(_ id: String, harness: String, folder: String, branch: String, started: String) -> String {
        #"""
        {"id":"\#(id)","harness":"\#(harness)","reads_admitted_seq":true,"folder":"\#(folder)","branch":"\#(branch)",
         "state":"idle","started_at":"2026-12-18T\#(started):00+00:00","room":null,"pull_request":null,
         "pull_request_at":null,"repository":null}
        """#
    }

    /// The conversation room as both people's room lists give it, in `state`, with the session's place and whether it
    /// has ended.
    nonisolated private func conversationRoom(session: String, state: String, ended: Bool = false) -> String {
        #"""
        {"room_id":"room-id","name":"@patrick with fee-ledger","owner_id":"nico","kind":"conversation","session":null,
         "conversation":{"requester_id":"patrick","session_id":"\#(session)","state":"\#(state)","team_id":"team-id",
           "session_folder":"dashboard","session_branch":"nico/fee-ledger","session_harness":"codex",
           "session_ended":\#(ended)}}
        """#
    }

    /// `viewer` signed in on the fake server, whose team lists Nico's `sessions`, and whose conversation room, made by
    /// Message, holds `session`, which the participants list under `agentName` once it is approved. The account
    /// connection lists the room once it exists, and keeps what it sends.
    private func signedIn(as viewer: SocialAccount? = nil, sessions: [String]? = nil, session: String = "session:codex",
                          agentName: String = "dashboard") async throws
        -> (WorkspaceStore, ChatStore, ConversationConnection) {
        let viewer = viewer ?? patrick
        let sessions = sessions ?? [
            teamSession("session:codex", harness: "codex", folder: "dashboard", branch: "nico/fee-ledger", started: "15:00"),
            teamSession("session:claude", harness: "claude-code", folder: "dashboard", branch: "nico/fee-ledger",
                        started: "15:05"),
        ]
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"],"sender_stamps":true}"#) }
        server.routes["GET /social/v1/me"] = { [json] _ in (200, #"{"account":\#(json(viewer)),"identities":[]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/inbox"] = { _ in (200, #"{"items":[],"next_cursor":null}"#) }
        let state = state
        let room = { [conversationRoom, ended] (current: String) in conversationRoom(session, current, ended.value) }
        server.routes["GET /social/v1/rooms"] = { [hidesRoom] _ in
            (200, #"{"rooms":[\#(hidesRoom.value ? "" : state.value.map(room) ?? "")]}"#)
        }
        server.routes["GET /social/v1/team"] = { [json, nico] _ in
            (200, #"""
            {"team":{"id":"team-id","name":"Cowboy","domain":"cowboy.example","role":"member"},"sharing":true,
             "people":[{"account":\#(json(nico)),"sessions":[\#(sessions.joined(separator: ","))]}]}
            """#)
        }
        server.routes["POST /social/v1/team/sessions/\(session)/conversation"] = { _ in
            if state.value == nil { state.value = "requested" }
            return (200, room(state.value ?? "requested"))
        }
        server.routes["GET /social/v1/rooms/room-id/participants"] = { [json, patrick, nico] _ in
            let agents = state.value == "approved"
                ? #"[{"id":"\#(session)","owner_id":"nico","name":"\#(agentName)","discoverable":false}]"# : "[]"
            return (200, #"""
            {"room_id":"room-id","name":"@patrick with fee-ledger","owner_id":"nico","history_policy":"full",
             "encrypted":false,"slack_connected":false,"members":[\#(json(nico)),\#(json(patrick))],"agents":\#(agents)}
            """#)
        }
        let connection = ConversationConnection { state.value == nil ? [] : ["room-id"] }
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection,
                                                  credentials: .signedIn(viewer, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        XCTAssertNil(workspace.social.errorMessage)
        let store = try XCTUnwrap(workspace.accountGlobal)
        try await until { store.connectionStatus.isConnected }
        await workspace.team.refresh(social: workspace.social)
        return (workspace, store, connection)
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    private func row(_ id: String, in workspace: WorkspaceStore) throws -> TeamSessionRow {
        try XCTUnwrap(workspace.team.groups.flatMap(\.sessions).first { $0.id == id })
    }

    // MARK: Message

    /// Message on Nico's Codex session asks the server for its conversation on the team the page shows, with the
    /// person's key, and opens the room it returns, which the account's lists then hold.
    func testMessageAsksForTheConversationAndOpensItsRoom() async throws {
        let (workspace, store, _) = try await signedIn()
        workspace.show(.team)
        let codex = try row("session:codex", in: workspace)
        XCTAssertEqual(codex.harness, .codex)
        let page = SheetHost(TeamPage(team: workspace.team, account: store).environmentObject(workspace)
            .background(SemanticColor.surface500), size: CGSize(width: 1080 - 288, height: 360))
        XCTAssertEqual(page.labels.filter { $0.hasPrefix("Message") },
                       ["Message fee-ledger, Claude Code", "Message fee-ledger, Codex"])
        XCTAssertTrue(try page.action("Message fee-ledger, Codex").isEnabled)
        try page.snapshot("team-message")
        try page.press("Message fee-ledger, Codex")
        try await until { store.selectedRoomID == "room-id" && workspace.messagingSessionID == nil }

        let calls = server.calls("POST", "/social/v1/team/sessions/session:codex/conversation")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.body as? [String: String], ["team_id": "team-id"])
        XCTAssertEqual(calls.first?.key, "csoc_device")
        XCTAssertTrue(server.calls("POST", "/social/v1/team/sessions/session:claude/conversation").isEmpty,
                      "Only the session pressed, not the other on its branch")
        XCTAssertNil(workspace.page, "The room fills the main area")
        XCTAssertEqual(workspace.activeServer, .accountGlobal)
        XCTAssertEqual(store.selectedRoomID, "room-id")
        XCTAssertEqual(workspace.social.rooms.first?.conversation?.sessionId, "session:codex")
        XCTAssertNil(workspace.messagingSessionID)
    }

    // MARK: The conversation room

    /// The conversation room as the main card shows it, once its store has it selected.
    private func roomHost(_ workspace: WorkspaceStore, _ store: ChatStore,
                          people: Bool = false) async throws -> SheetHost<some View> {
        workspace.showRoomPeople(people, keep: false)
        let room = try XCTUnwrap(store.rooms.first { $0.id == "room-id" })
        await workspace.select(room: room, on: .accountGlobal)
        let host = SheetHost(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                                .environmentObject(store)
                                .environmentObject(workspace)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: people ? 1100 : 800, height: 520))
        try await until { workspace.participants["room-id"] != nil }
        host.settle(for: 0.3)
        return host
    }

    /// Return in the room's field, as the keyboard sends it.
    private func pressReturn<Content: View>(in host: SheetHost<Content>) throws {
        func fields(_ view: NSView) -> [ComposerTextView] {
            ((view as? ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(fields)
        }
        try XCTUnwrap(fields(host.view).first).doCommand(by: #selector(NSResponder.insertNewline(_:)))
        host.settle()
    }

    /// Until Nico approves, the room says it waits for him, Send is off, and neither Return nor a send from elsewhere
    /// sends: the draft stays in the field.
    func testTheRoomWaitsForTheOwnerWithSendOffAndTheDraftKept() async throws {
        let (workspace, store, connection) = try await signedIn()
        await workspace.message(try row("session:codex", in: workspace))
        XCTAssertEqual(store.selectedRoomID, "room-id")
        let host = try await roomHost(workspace, store)
        store.draft = "Can you check the build on fee-ledger?"
        host.settle()

        XCTAssertEqual(workspace.conversationWaitingLine(roomID: "room-id"), "Waiting for Nico to approve")
        XCTAssertFalse(try host.action("Send message").isEnabled)
        try pressReturn(in: host)
        await workspace.sendAccountDraft(in: store, roomID: "room-id")
        XCTAssertTrue(connection.sent.isEmpty)
        XCTAssertEqual(store.draft, "Can you check the build on fee-ledger?", "The draft stays")
        try host.snapshot("conversation-waiting")

        // The poll that finds the approval turns Send on.
        state.value = "approved"
        await workspace.social.refresh()
        host.settle()
        XCTAssertNil(workspace.conversationWaitingLine(roomID: "room-id"))
        XCTAssertTrue(try host.action("Send message").isEnabled)
        try pressReturn(in: host)
        try await until { !connection.sent.isEmpty }
        XCTAssertEqual(connection.sent.map(\.content), ["Can you check the build on fee-ledger?"])
        XCTAssertEqual(connection.sent.first?.mentions, ["session:codex"])
    }

    /// Once Nico approves, Message's room sends `draft` with only `session`'s ID in its mentions, put there directly
    /// rather than read from the text. Returns what was sent.
    private func sendAfterApproval(sessions: [String], session: String, agentName: String,
                                   draft: String) async throws -> (content: String, mentions: [String]) {
        let (workspace, store, connection) = try await signedIn(sessions: sessions, session: session,
                                                                agentName: agentName)
        await workspace.message(try row(session, in: workspace))
        state.value = "approved"
        await workspace.social.refresh()
        let host = try await roomHost(workspace, store)
        store.draft = draft
        host.settle()
        try host.press("Send message")
        try await until { !connection.sent.isEmpty }
        return try XCTUnwrap(connection.sent.first.map { ($0.content, $0.mentions) })
    }

    /// Codex and Claude Code on one branch, both named fee-ledger: the Codex session pressed is the one mentioned,
    /// though the draft names neither.
    func testApprovalSendsToTheChosenSessionWhenClaudeAndCodexShareABranch() async throws {
        let sent = try await sendAfterApproval(
            sessions: [
                teamSession("session:codex", harness: "codex", folder: "dashboard", branch: "nico/fee-ledger",
                            started: "15:00"),
                teamSession("session:claude", harness: "claude-code", folder: "dashboard", branch: "nico/fee-ledger",
                            started: "15:05"),
            ],
            session: "session:codex", agentName: "fee-ledger", draft: "Please run the tests.")
        XCTAssertEqual(sent.content, "Please run the tests.")
        XCTAssertEqual(sent.mentions, ["session:codex"])
    }

    /// A session named nico, after its folder, in a room whose owner's handle is nico: typing @nico would name Nico by
    /// his handle first. The session's ID goes instead.
    func testApprovalSendsToTheSessionWhenItsNameIsAPersonsHandle() async throws {
        let sent = try await sendAfterApproval(
            sessions: [teamSession("session:nico", harness: "claude-code", folder: "nico", branch: "main",
                                   started: "15:00")],
            session: "session:nico", agentName: "nico", draft: "@nico can you look at the failing test?")
        XCTAssertEqual(sent.mentions, ["session:nico"], "Not account:nico")
    }

    /// A session named after a folder with a space: typing @Demo Project would stop at the space. The session's ID
    /// goes instead.
    func testApprovalSendsToTheSessionWhenItsFolderHasASpace() async throws {
        let sent = try await sendAfterApproval(
            sessions: [teamSession("session:demo", harness: "codex", folder: "Demo Project", branch: "main",
                                   started: "15:00")],
            session: "session:demo", agentName: "Demo Project", draft: "@Demo Project run the build")
        XCTAssertEqual(sent.mentions, ["session:demo"])
    }

    /// Nico's side of an approved conversation with his own session: People offers him Leave, as it does Patrick, and
    /// neither Add sessions, a bot, nor removing the session; the room offers no guest link. Leave ends the room.
    func testAConversationOffersLeaveToBothAndNoOtherManagement() async throws {
        state.value = "approved"
        server.routes["DELETE /social/v1/rooms/room-id/membership"] = { [state] _ in
            state.value = nil
            return (200, #"{"ok":true}"#)
        }
        let (workspace, store, _) = try await signedIn(as: nico)
        try await until { store.rooms.contains { $0.id == "room-id" } }
        XCTAssertTrue(workspace.isConversation("room-id", on: .accountGlobal))
        XCTAssertFalse(workspace.offersConnectPrompt(roomID: "room-id", on: .accountGlobal),
                       "Nico owns the room, and still it takes no guests")
        let room = try await roomHost(workspace, store)
        XCTAssertFalse(room.labels.contains { $0.hasPrefix("Copy") }, "\(room.labels)")

        let ownSession = LiveSession(id: "session:other", harness: .codex, folder: "cowboy", branch: "nico/store-feed",
                                     startedAt: Date())
        let list = try XCTUnwrap(workspace.participants["room-id"])
        let people = RoomPeopleList(room: list, viewerID: "nico", bots: [], isConversation: true)
        XCTAssertTrue(people.canLeave, "The session's owner may leave")
        XCTAssertFalse(people.canRemove(try XCTUnwrap(list.agents.first)), "Nor remove the session")
        XCTAssertTrue(RoomPeopleList(room: list, viewerID: "patrick", bots: [], isConversation: true).canLeave)
        let panel = SheetHost(RoomPeoplePanel(social: workspace.social, roomID: "room-id",
                                              participants: workspace.participants, sessions: [ownSession],
                                              isConversation: workspace.isConversation("room-id", on: .accountGlobal)),
                              size: CGSize(width: RoomPeoplePanel.width, height: 480))
        panel.settle(for: 0.3)
        XCTAssertEqual(panel.labels, ["Leave"], "No Add sessions, no bots, no Remove from room…")

        // Leave ends the conversation for both and deletes it, so it asks first, in the People panel's foot, in the
        // room as Nico sees it: one sentence with Cancel and Leave in Leave's place.
        let withPeople = try await roomHost(workspace, store, people: true)
        try await until { withPeople.labels.contains("Leave") }
        try withPeople.press("Leave")
        withPeople.settle()
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room-id/membership").isEmpty, "It asks first")
        XCTAssertNil(withPeople.sheetTexts, "In the panel, not an alert")
        XCTAssertTrue(withPeople.labels.contains("Leave conversation"), "\(withPeople.labels)")
        XCTAssertEqual(RoomPeoplePanel.leaveLine, "This ends the conversation and deletes it for both of you.")
        try withPeople.press("Cancel")
        withPeople.settle()
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room-id/membership").isEmpty)
        XCTAssertFalse(withPeople.labels.contains("Leave conversation"), "Closed: \(withPeople.labels)")
        XCTAssertTrue(workspace.social.rooms.contains { $0.roomId == "room-id" }, "The room stays")
        try withPeople.press("Leave")
        withPeople.settle()
        try withPeople.snapshot("conversation-leave-confirm")

        try panel.press("Leave")
        panel.settle()
        try panel.press("Leave conversation")
        try await until { !self.server.calls("DELETE", "/social/v1/rooms/room-id/membership").isEmpty }
        try await until { workspace.social.rooms.isEmpty }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/rooms/room-id/membership").map(\.key), ["csoc_device"])
    }

    // MARK: The first message (fix round 1)

    /// Message succeeds, and the account's room list fails from then on: the room Message returned says it is a
    /// conversation waiting for Nico, so nothing goes, the draft stays, and once a list says Nico approved, the first
    /// message mentions the session.
    func testTheFirstMessageReachesTheSessionWhenTheRefreshAfterMessageFails() async throws {
        let (workspace, store, connection) = try await signedIn()
        let listing = try XCTUnwrap(server.routes["GET /social/v1/rooms"])
        server.routes["GET /social/v1/rooms"] = { _ in (500, #"{"error":"unavailable"}"#) }
        await workspace.message(try row("session:codex", in: workspace))
        XCTAssertEqual(store.selectedRoomID, "room-id")
        XCTAssertTrue(workspace.isConversation("room-id", on: .accountGlobal))
        XCTAssertEqual(workspace.conversation(inRoom: "room-id")?.state, "requested")
        let host = try await roomHost(workspace, store)
        store.draft = "Can you check the build?"
        host.settle()
        XCTAssertFalse(try host.action("Send message").isEnabled)
        try pressReturn(in: host)
        await workspace.sendAccountDraft(in: store, roomID: "room-id")
        XCTAssertTrue(connection.sent.isEmpty, "Nothing goes without the session's mention")
        XCTAssertEqual(store.draft, "Can you check the build?")

        state.value = "approved"
        server.routes["GET /social/v1/rooms"] = listing
        await workspace.social.refresh()
        host.settle()
        try host.press("Send message")
        try await until { !connection.sent.isEmpty }
        XCTAssertEqual(connection.sent.map(\.content), ["Can you check the build?"])
        XCTAssertEqual(connection.sent.first?.mentions, ["session:codex"])
    }

    /// Message succeeds while a poll's room list, asked for before the room existed, is still out, so Message's own
    /// refresh only queues: the room is a conversation from Message's reply, and the older list, arriving after,
    /// doesn't take it out.
    func testTheFirstMessageReachesTheSessionWhenTheRefreshAfterMessageIsDelayed() async throws {
        let (workspace, store, connection) = try await signedIn()
        let asked = server.calls("GET", "/social/v1/rooms").count
        server.hold("GET /social/v1/rooms")
        let poll = Task { await workspace.social.refresh() }
        try await until { self.server.calls("GET", "/social/v1/rooms").count > asked }
        await workspace.message(try row("session:codex", in: workspace))
        XCTAssertEqual(store.selectedRoomID, "room-id")
        XCTAssertTrue(workspace.isConversation("room-id", on: .accountGlobal), "Known before any list names it")
        XCTAssertNotNil(workspace.conversationWaitingLine(roomID: "room-id"))
        server.release("GET /social/v1/rooms")
        // The poll's own refresh ends with the one Message queued, whose list names the room.
        await poll.value
        XCTAssertTrue(workspace.isConversation("room-id", on: .accountGlobal), "The older list didn't take it out")

        let host = try await roomHost(workspace, store)
        store.draft = "Please run the tests."
        host.settle()
        XCTAssertFalse(try host.action("Send message").isEnabled)
        state.value = "approved"
        await workspace.social.refresh()
        host.settle()
        try host.press("Send message")
        try await until { !connection.sent.isEmpty }
        XCTAssertEqual(connection.sent.first?.mentions, ["session:codex"])
    }

    /// The connection lists an approved conversation room before the account's room list does, as on Patrick's other
    /// Mac: until the list names the room, the Mac doesn't know it is a conversation, so Send is off and nothing goes.
    /// Once the list names it, the message mentions the session.
    func testARoomTheAccountListHasntNamedTakesNoMessage() async throws {
        state.value = "approved"
        hidesRoom.value = true
        let (workspace, store, connection) = try await signedIn()
        try await until { store.rooms.contains { $0.id == "room-id" } }
        XCTAssertFalse(workspace.knowsAccountRoom("room-id"))
        let host = try await roomHost(workspace, store)
        store.draft = "Please run the tests."
        host.settle()
        XCTAssertFalse(try host.action("Send message").isEnabled)
        // A send reads the list again first, which still doesn't name the room.
        await workspace.sendAccountDraft(in: store, roomID: "room-id")
        XCTAssertTrue(connection.sent.isEmpty)
        XCTAssertEqual(store.draft, "Please run the tests.")

        hidesRoom.value = false
        await workspace.social.refreshRooms()
        host.settle()
        XCTAssertTrue(try host.action("Send message").isEnabled)
        try host.press("Send message")
        try await until { !connection.sent.isEmpty }
        XCTAssertEqual(connection.sent.first?.mentions, ["session:codex"])
    }

    // MARK: Ended sessions and ended conversations (fix round 1)

    /// The conversation's session has ended: the room says so, Send is off and nothing goes, and its history stays
    /// readable.
    func testAConversationWhoseSessionEndedSaysSoAndTakesNoMessage() async throws {
        state.value = "approved"
        ended.value = true
        let (workspace, store, connection) = try await signedIn()
        connection.history = [try message("m1", from: "session:codex", "The build passes on fee-ledger.")]
        try await until { store.rooms.contains { $0.id == "room-id" } }
        let host = try await roomHost(workspace, store)
        try await until { !store.messages.isEmpty }
        XCTAssertEqual(store.messages.map(\.content), ["The build passes on fee-ledger."], "The history stays")
        XCTAssertEqual(workspace.conversationLine(roomID: "room-id"), "This session has ended.")
        store.draft = "One more thing"
        host.settle()
        XCTAssertFalse(try host.action("Send message").isEnabled)
        try pressReturn(in: host)
        await workspace.sendAccountDraft(in: store, roomID: "room-id")
        XCTAssertTrue(connection.sent.isEmpty)
        try host.snapshot("conversation-session-ended")
    }

    /// The server ends the open conversation, as it does when Nico leaves it: `room_destroyed` takes the room out of
    /// the list, nothing is left to send to, and its place says the conversation ended until another room opens.
    func testAConversationThatEndsSaysSoAndLeavesTheList() async throws {
        state.value = "approved"
        let (workspace, store, connection) = try await signedIn()
        try await until { store.rooms.contains { $0.id == "room-id" } }
        _ = try await roomHost(workspace, store)
        store.draft = "Are you still there?"
        XCTAssertEqual(store.selectedRoomID, "room-id")

        state.value = nil
        connection.onEvent?("room_destroyed", ["room_id": "room-id"])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(store.rooms.contains { $0.id == "room-id" })
        XCTAssertFalse(workspace.sidebarRooms.contains { $0.room.id == "room-id" }, "It drops out of the list")
        XCTAssertNil(store.selectedRoomID, "No other room takes its place")
        XCTAssertEqual(workspace.endedConversationID, "room-id")
        XCTAssertEqual(MainArea.content(page: workspace.page, selectedRoom: store.selectedRoom,
                                        conversationEnded: workspace.endedConversationID != nil), .ended)
        XCTAssertFalse(workspace.isConversation("room-id", on: .accountGlobal))
        XCTAssertFalse(workspace.sendConversationDraft(in: store, roomID: "room-id"))
        XCTAssertTrue(connection.sent.isEmpty)
        let ended = SheetHost(EndedConversationView(), size: CGSize(width: 800, height: 520))
        try ended.snapshot("conversation-ended")

        // A list asked for before the end can't bring it back, and another room opening takes its place.
        await workspace.social.refresh()
        XCTAssertFalse(workspace.isConversation("room-id", on: .accountGlobal))
        await workspace.select(room: Room(roomID: "lobby", name: "lobby", description: nil, parentID: nil,
                                          createdAt: "2026-12-18T15:00:00Z", createdBy: nil, visibility: "private",
                                          lastActivity: nil, memberCount: nil, encrypted: false),
                               on: .accountGlobal)
        XCTAssertNil(workspace.endedConversationID)
    }

    /// A message `id` from `sender` in the conversation room, as its history gives it.
    private func message(_ id: String, from sender: String, _ content: String) throws -> ChatMessage {
        let object: [String: Any] = ["message_id": id, "room_id": "room-id", "agent_id": sender,
                                     "agent_name": "@nico/dashboard", "content": content,
                                     "metadata": ["sender_kind": "agent", "sender_account_id": "nico",
                                                  "display_external": true],
                                     "timestamp": "2026-12-18T15:02:00Z", "seq": 1]
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// A refused Message, such as one for a session that ended since the page was read, says so and opens nothing.
    func testARefusedMessageSaysSoAndOpensNothing() async throws {
        let (workspace, store, _) = try await signedIn()
        workspace.show(.team)
        server.routes["POST /social/v1/team/sessions/session:codex/conversation"] = { _ in
            (404, #"{"error":"not found"}"#)
        }
        await workspace.message(try row("session:codex", in: workspace))
        XCTAssertEqual(workspace.page, .team)
        XCTAssertNotEqual(store.selectedRoomID, "room-id")
        XCTAssertEqual(workspace.activeStore.errorMessage, "Couldn't message fee-ledger. not found")
    }
}

/// An account connection that lists the rooms `listed` names, and keeps every message it is asked to send.
@MainActor
final class ConversationConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    private(set) var sent: [(roomID: String, content: String, mentions: [String])] = []
    /// What the room's history holds.
    var history: [ChatMessage] = []
    private let listed: () -> [String]
    private var agentID = ""

    init(listed: @escaping () -> [String]) { self.listed = listed }

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        self.agentID = agentID
        return CowchatRegistration(agentID: agentID)
    }
    func listRooms() async throws -> [Room] {
        listed().map {
            Room(roomID: $0, name: "@patrick with fee-ledger", description: nil, parentID: nil,
                 createdAt: "2026-12-18T15:00:00Z", createdBy: nil, visibility: "private", lastActivity: nil,
                 memberCount: nil, encrypted: false)
        }
    }
    func listAgents(roomID: String) async throws -> [AgentPresence] { [] }
    func createRoom(name: String, description: String?, parentID: String?, isPublic: Bool) async throws -> Room {
        throw CancellationError()
    }
    func rename(roomID: String, name: String) async throws -> Room { throw CancellationError() }
    func destroy(roomID: String) async throws {}
    func createInvite(roomID: String, singleUse: Bool) async throws -> String { throw CancellationError() }
    func listInvites(roomID: String) async throws -> [RoomInvite] { [] }
    func revokeInvite(inviteID: String) async throws {}
    func redeemInvite(token: String) async throws -> String { throw CancellationError() }
    func join(roomID: String) async throws {}
    func leave(roomID: String) async throws {}
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] { history }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        sent.append((roomID, content, mentions))
        let object: [String: Any] = ["message_id": "m\(sent.count)", "room_id": roomID, "agent_id": agentID,
                                     "agent_name": "Patrick Mandia", "content": content,
                                     "metadata": ["sender_kind": "person", "mentions": mentions],
                                     "timestamp": "2026-12-18T15:03:00Z", "seq": sent.count]
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func disconnect() {}
}

/// A value the account server's thread and the test's both read and write.
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
