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

    /// The conversation room as both people's room lists give it, in `state`.
    nonisolated private func conversationRoom(session: String, state: String) -> String {
        #"""
        {"room_id":"room-id","name":"@patrick with fee-ledger","owner_id":"nico","kind":"conversation","session":null,
         "conversation":{"requester_id":"patrick","session_id":"\#(session)","state":"\#(state)","team_id":"team-id"}}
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
        let room = { [conversationRoom] (current: String) in conversationRoom(session, current) }
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"{"rooms":[\#(state.value.map(room) ?? "")]}"#)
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
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] { [] }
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
