import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// A room's names for who sent each message and who is active in its header, and the harness behind a session's
/// avatar and Open in chip (Mac redesign plan, C1). Chad views. His session inbox-badges runs in Claude Code.
@MainActor
final class RoomSendersTests: XCTestCase {
    private let chad = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let ryan = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")
    private let inboxBadges = LiveSession(id: "s-inbox", harness: .claudeCode, folder: "cowchat",
                                          branch: "chad/inbox-badges", startedAt: Date(), roomID: "inbox-badges")
    private var savedFinder: ((String) -> URL?)!

    override func setUp() async throws { savedFinder = AgentAppResolver.findApplication }
    override func tearDown() async throws { AgentAppResolver.findApplication = savedFinder }

    private var senders: RoomSenders { senders(serverStamps: true) }

    /// Chad's view of mac-launch, on an account server that stamps senders when `serverStamps` says so.
    private func senders(serverStamps: Bool) -> RoomSenders {
        let participants = SocialParticipants(
            roomId: "mac-launch", name: "mac-launch", ownerId: "chad", historyPolicy: "full", encrypted: false,
            slackConnected: false, members: [chad, ryan],
            agents: [SocialAgent(id: "s-inbox", ownerId: "chad", name: "inbox-badges", discoverable: false),
                     SocialAgent(id: "bot-reviewer", ownerId: "chad", name: "Reviewer", discoverable: false),
                     SocialAgent(id: "s-search", ownerId: "ryan", name: "sidebar-search", discoverable: false)])
        return RoomSenders(viewerID: "chad", participants: participants, sessions: [inboxBadges],
                           sessionNames: ["s-inbox": "inbox-badges"], serverStamps: serverStamps)
    }

    /// A message as the server sends it, with only the metadata given.
    private func message(_ agentID: String, _ name: String, _ metadata: [String: Any] = [:]) throws -> ChatMessage {
        let wire: [String: Any] = ["message_id": "m-\(agentID)", "room_id": "mac-launch", "agent_id": agentID,
                                   "agent_name": name, "content": "Done.", "metadata": metadata,
                                   "timestamp": "2026-12-07T10:00:00Z", "seq": 1]
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    // MARK: Names on messages

    func testTheStampsDecode() throws {
        let stamped = try message("s-search", "@ryan/sidebar-search",
                                  ["sender_kind": "agent", "sender_account_id": "ryan", "sender_harness": "codex"])
        XCTAssertEqual(stamped.metadata.senderAccountID, "ryan")
        XCTAssertEqual(stamped.metadata.senderHarness, "codex")
        let odd = try message("s-search", "x", ["sender_kind": "agent", "sender_account_id": 7, "sender_harness": true])
        XCTAssertEqual(odd.metadata.senderKind, .agent, "A malformed stamp leaves the rest of the metadata")
        XCTAssertNil(odd.metadata.senderAccountID)
        XCTAssertNil(odd.metadata.senderHarness)
    }

    func testEachKindOfSenderIsNamedOnItsMessages() throws {
        let senders = senders
        func name(_ agentID: String, _ sent: String, _ metadata: [String: Any]) throws -> String {
            senders.name(of: try message(agentID, sent, metadata))
        }
        XCTAssertEqual(try name("mac-ryan", "Ryan Chan", ["sender_kind": "person", "sender_account_id": "ryan"]),
                       "Ryan Chan", "A person")
        XCTAssertEqual(try name("s-inbox", "@chad/inbox-badges", ["sender_kind": "agent", "sender_account_id": "chad"]),
                       "inbox-badges", "The viewer's session")
        XCTAssertEqual(try name("bot-reviewer", "@chad/Reviewer", ["sender_kind": "agent", "sender_account_id": "chad"]),
                       "Reviewer", "The viewer's bot")
        XCTAssertEqual(try name("s-search", "@ryan/sidebar-search",
                                ["sender_kind": "agent", "sender_account_id": "ryan", "sender_harness": "codex"]),
                       "Ryan's sidebar-search", "Another person's session")
        XCTAssertEqual(try name("guest-1", "Guest: Dana", ["sender_kind": "person"]), "Guest: Dana", "A guest")
    }

    func testWithoutTheStampsAMessageKeepsItsSentNameUnlessItIsTheViewersSession() throws {
        let senders = senders
        XCTAssertEqual(senders.name(of: try message("mac-ryan", "Ryan Chan · @ryan", ["sender_kind": "person"])),
                       "Ryan Chan · @ryan", "An older server's person")
        XCTAssertEqual(senders.name(of: try message("s-inbox", "Claude · cowchat · @chad", ["sender_kind": "agent"])),
                       "inbox-badges", "The viewer's live session, by its room's name")
        XCTAssertEqual(senders.name(of: try message("s-search", "Claude · cowchat · @ryan", ["sender_kind": "agent"])),
                       "Claude · cowchat · @ryan", "Someone else's session, which no name alone says is theirs")
    }

    /// An account server that hasn't said it stamps senders may pass on a client's own `sender_account_id` and
    /// `sender_harness`, so neither names a message or its app. The viewer's live session is still known by its agent ID.
    func testWithoutTheServersStampsAMessageKeepsItsSentNameAndItsStampedHarnessIsIgnored() throws {
        let senders = senders(serverStamps: false)
        let claimed = try message("s-x", "@ryan/sidebar-search",
                                  ["sender_kind": "agent", "sender_account_id": "ryan", "sender_harness": "codex"])
        XCTAssertEqual(senders.name(of: claimed), "@ryan/sidebar-search", "Not Ryan's sidebar-search")
        XCTAssertNil(senders.harness(of: claimed), "No app from the stamp")
        XCTAssertEqual(senders.name(of: try message("mac-x", "Ryan", ["sender_kind": "person", "sender_account_id": "ryan"])),
                       "Ryan", "Not Ryan Chan")
        let own = try message("s-inbox", "Claude · cowchat · @chad", ["sender_kind": "agent", "sender_harness": "codex"])
        XCTAssertEqual(senders.name(of: own), "inbox-badges")
        XCTAssertEqual(senders.harness(of: own), .claudeCode, "The viewer's session's own harness, not the stamp")

        let stamped = self.senders
        XCTAssertEqual(stamped.name(of: claimed), "Ryan's sidebar-search", "A server that stamps is believed")
        XCTAssertEqual(stamped.harness(of: claimed), .codex)
    }

    /// `sender_stamps` in the account server's capabilities, which a server from before it doesn't send.
    func testTheAccountServerSaysWhetherItStampsSenders() async throws {
        let server = AccountServer()
        defer { server.close() }
        var capabilities = #"{"providers":["github"],"sender_stamps":true}"#
        server.routes["GET /social/v1/capabilities"] = { _ in (200, capabilities) }
        let social = SocialStore(endpoint: server.endpoint, credentials: AccountCredentials(), session: server.session,
                                 hostedCredentialFile: .temporary())
        XCTAssertFalse(social.senderStampsSupported, "Not before the server says so")
        await social.refresh()
        XCTAssertTrue(social.senderStampsSupported)
        capabilities = #"{"providers":["github"]}"#
        await social.refresh()
        XCTAssertFalse(social.senderStampsSupported)

        capabilities = #"{"providers":["github"],"sender_stamps":true}"#
        await social.refresh()
        XCTAssertTrue(social.senderStampsSupported)
        server.routes["GET /social/v1/capabilities"] = nil
        await social.refresh()
        XCTAssertFalse(social.senderStampsSupported, "A server without capabilities is older still")
    }

    func testARoomOffTheAccountKeepsEverySentName() throws {
        let stamped = try message("s-search", "@ryan/sidebar-search",
                                  ["sender_kind": "agent", "sender_account_id": "ryan", "sender_harness": "codex"])
        XCTAssertEqual(RoomSenders().name(of: stamped), "@ryan/sidebar-search")
        XCTAssertEqual(RoomSenders().harness(of: stamped), .codex, "The stamped harness still names its app")
    }

    // MARK: Names in the header

    private func header(_ members: [AgentPresence], senders: RoomSenders, title: String? = nil) -> String {
        ChatPresencePresentation.summary(members: members, currentAgentID: "mac-chad", fallbackMemberCount: nil,
                                         title: title, name: senders.name(of:)).text
    }

    private func working(_ id: String, _ name: String) -> AgentPresence {
        AgentPresence(agentID: id, name: name, status: "working")
    }

    func testEachKindOfMemberIsNamedInTheHeader() {
        let senders = senders
        XCTAssertEqual(header([working("s-inbox", "Claude · cowchat · @chad")], senders: senders), "inbox-badges active",
                       "The viewer's session, not the server's built name")
        XCTAssertEqual(header([working("bot-reviewer", "@chad/Reviewer")], senders: senders), "Reviewer active",
                       "The viewer's bot")
        XCTAssertEqual(header([working("s-search", "@ryan/sidebar-search")], senders: senders),
                       "Ryan's sidebar-search active", "Another person's session")
        XCTAssertEqual(header([working("s-inbox", "x"), working("s-search", "y")], senders: senders),
                       "inbox-badges, Ryan's sidebar-search active")
        XCTAssertEqual(header([working("mac-ryan", "Ryan Chan")], senders: senders), "Ryan Chan active",
                       "A member the participants don't list keeps the name they connected with")
        XCTAssertEqual(header([working("s-inbox", "Claude · cowchat · @chad")], senders: RoomSenders()),
                       "Claude · cowchat · @chad active", "A room off the account")
    }

    /// Two members named Alex (the final review's Codex 9). Presence carries no account, so the header learns whose a
    /// person's connection is from the account the server stamped on their messages, and names them as their rows do.
    func testTwoMembersNamedAlexEachShowWithTheirHandleInTheHeader() throws {
        let alexA = SocialAccount(id: "alex-a", handle: "alexa", displayName: "Alex")
        let alexB = SocialAccount(id: "alex-b", handle: "alexb", displayName: "Alex")
        let participants = SocialParticipants(
            roomId: "mac-launch", name: "mac-launch", ownerId: "chad", historyPolicy: "full", encrypted: false,
            slackConnected: false, members: [chad, alexA, alexB], agents: [])
        let messages = [try message("mac-alexa", "Alex", ["sender_kind": "person", "sender_account_id": "alex-a"]),
                        try message("mac-alexb", "Alex", ["sender_kind": "person", "sender_account_id": "alex-b"])]
        func senders(serverStamps: Bool = true, messages: [ChatMessage] = messages) -> RoomSenders {
            RoomSenders(viewerID: "chad", participants: participants, sessions: [], sessionNames: [:],
                        serverStamps: serverStamps, messages: messages)
        }
        let present = { (activeID: String) in
            [AgentPresence(agentID: "mac-alexa", name: "Alex", status: activeID == "mac-alexa" ? "working" : nil),
             AgentPresence(agentID: "mac-alexb", name: "Alex", status: activeID == "mac-alexb" ? "working" : nil)]
        }
        XCTAssertEqual(messages.map(senders().name(of:)), ["Alex @alexa", "Alex @alexb"], "Their rows")
        XCTAssertEqual(header(present("mac-alexb"), senders: senders()), "Alex @alexb active")
        XCTAssertEqual(header(present("mac-alexa"), senders: senders()), "Alex @alexa active")

        XCTAssertEqual(header(present("mac-alexb"), senders: senders(serverStamps: false)), "Alex active",
                       "A server that doesn't stamp senders says nothing about whose a connection is")
        XCTAssertEqual(header(present("mac-alexb"), senders: senders(messages: [messages[0]])), "Alex active",
                       "No loaded message of theirs, so the name they connected with")
    }

    // MARK: A session room's header

    /// Chad's account on a fake account server whose rooms list is `rooms`, as JSON, signed in with the account's own
    /// connection, which `connection` stands in for. The workspace reads its live sessions from that list, as the app
    /// does.
    private func signedIn(rooms: String, connection: QuietConnection? = nil,
                          server: AccountServer) async throws -> WorkspaceStore {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"chad","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[\#(rooms)]}"#) }
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection ?? QuietConnection(),
                                                  credentials: .signedIn(chad, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        return workspace
    }

    /// The account rooms list's entry for a room made for a session.
    private func sessionRoom(_ id: String, owner: String = "chad", agent: String, state: String,
                             endedAt: String? = nil) -> String {
        let ended = endedAt.map { "\"\($0)\"" } ?? "null"
        return #"{"room_id":"\#(id)","name":"\#(id)","owner_id":"\#(owner)","kind":"session","session":{"agent_id":"\#(agent)","harness":"claude-code","folder":"cowchat","branch":"chad/\#(id)","started_at":"2026-12-08T01:00:00Z","ended_at":\#(ended),"state":"\#(state)"}}"#
    }

    /// The room's header line as the room view builds it: from the workspace's live sessions, on the account.
    private func header(of roomID: String, in workspace: WorkspaceStore, members: [AgentPresence] = [],
                        connection: ConnectionStatus = .connected) -> ChatPresenceSummary {
        ChatPresencePresentation.summary(members: members, currentAgentID: "mac-chad", fallbackMemberCount: nil,
                                         connectionStatus: connection,
                                         sessionState: workspace.liveSessions.state(ofRoom: roomID), title: roomID,
                                         name: senders.name(of:))
    }

    /// In the person's own session room the line says what the session is doing, as the rooms list gives it, whoever
    /// else is in the room or active there (Patrick, 8 Dec). It is in the warning colour while the session works or
    /// waits on its person.
    func testASessionsOwnRoomSaysWhatItsSessionIsDoing() async throws {
        let server = AccountServer()
        defer { server.close() }
        let workspace = try await signedIn(rooms: [
            sessionRoom("inbox-badges", agent: "s-inbox", state: "working"),
            sessionRoom("parity-sign-in", agent: "s-parity", state: "prompt"),
            sessionRoom("fix-reconnect", agent: "s-fix", state: "idle"),
        ].joined(separator: ","), server: server)
        XCTAssertEqual(header(of: "inbox-badges", in: workspace), ChatPresenceSummary(text: "Working", isActive: true))
        XCTAssertEqual(header(of: "parity-sign-in", in: workspace),
                       ChatPresenceSummary(text: "Waiting on you", isActive: true))
        XCTAssertEqual(header(of: "fix-reconnect", in: workspace), ChatPresenceSummary(text: "Idle", isActive: false))
        XCTAssertEqual(header(of: "fix-reconnect", in: workspace, members: [working("s-search", "y"),
                                                                            AgentPresence(agentID: "s-fix", name: "x")]),
                       ChatPresenceSummary(text: "Idle", isActive: false),
                       "Not \"Ryan's sidebar-search active\" or \"1 agent connected\"")
        XCTAssertEqual(header(of: "inbox-badges", in: workspace, connection: .disconnected).text, "Offline",
                       "The connection's state comes first, as in any room")
    }

    /// A session that ends while its room is open: the account's connection hears its `session_state`, and the line
    /// says Ended, though the session is no longer live (`LiveSessions.session(inRoom:)` skips it).
    func testASessionsRoomSaysEndedOnceItsEndEventArrives() async throws {
        let server = AccountServer()
        defer { server.close() }
        let connection = QuietConnection()
        let workspace = try await signedIn(rooms: sessionRoom("inbox-badges", agent: "s-inbox", state: "working"),
                                           connection: connection, server: server)
        XCTAssertEqual(header(of: "inbox-badges", in: workspace).text, "Working")
        let account = try XCTUnwrap(workspace.accountGlobal)
        for _ in 0..<200 where !account.connectionStatus.isConnected { try await Task.sleep(nanoseconds: 2_000_000) }
        connection.onEvent?("session_state", ["agent_id": "s-inbox", "room_id": "inbox-badges", "state": "ended"])
        for _ in 0..<200 where workspace.liveSessions.session(inRoom: "inbox-badges") != nil {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNil(workspace.liveSessions.session(inRoom: "inbox-badges"), "The session is no longer live")
        XCTAssertEqual(header(of: "inbox-badges", in: workspace), ChatPresenceSummary(text: "Ended", isActive: false))
    }

    /// Reopening the room of a session that ended while the app was closed: the rooms list says it ended.
    func testAnEndedSessionsRoomSaysEndedWhenItIsOpenedAgain() async throws {
        let server = AccountServer()
        defer { server.close() }
        let workspace = try await signedIn(rooms: [
            sessionRoom("inbox-badges", agent: "s-inbox", state: "idle", endedAt: "2026-12-08T02:00:00Z"),
            sessionRoom("sidebar-search", owner: "ryan", agent: "s-search", state: "working"),
        ].joined(separator: ","), server: server)
        XCTAssertEqual(header(of: "inbox-badges", in: workspace), ChatPresenceSummary(text: "Ended", isActive: false))
        XCTAssertNil(workspace.liveSessions.state(ofRoom: "sidebar-search"), "A teammate's session room isn't Chad's")
        XCTAssertEqual(header(of: "sidebar-search", in: workspace).text, "No agents connected",
                       "and keeps the line any other room has")
    }

    /// Only a room's own session, alone, reads Active. A shared room, or anyone else active beside it, keeps the names.
    /// Either way the header draws the line as someone active, which it no longer reads from the text.
    func testOnlyASessionAloneInItsOwnRoomReadsActive() {
        let senders = senders
        let own = ChatPresencePresentation.summary(members: [working("s-inbox", "x")], currentAgentID: "mac-chad",
                                                   fallbackMemberCount: nil, title: "inbox-badges",
                                                   name: senders.name(of:))
        XCTAssertEqual(own, ChatPresenceSummary(text: "Active", isActive: true))
        XCTAssertEqual(header([working("s-search", "y")], senders: senders, title: "mac-launch"),
                       "Ryan's sidebar-search active", "A shared room")
        XCTAssertEqual(header([working("s-inbox", "x")], senders: senders, title: "mac-launch"), "inbox-badges active",
                       "The viewer's session in a shared room")
        XCTAssertEqual(header([working("s-search", "y")], senders: senders, title: "inbox-badges"),
                       "Ryan's sidebar-search active", "Someone else in the session's room")
        XCTAssertEqual(header([working("s-inbox", "x"), working("s-search", "y")], senders: senders,
                              title: "inbox-badges"),
                       "inbox-badges, Ryan's sidebar-search active", "Two active")
        let idle = ChatPresencePresentation.summary(members: [], currentAgentID: "mac-chad", fallbackMemberCount: nil,
                                                    title: "inbox-badges", name: senders.name(of:))
        XCTAssertEqual(idle, ChatPresenceSummary(text: "No agents connected", isActive: false))
    }

    func testARoomWithNoAgentSaysSo() {
        XCTAssertEqual(header([], senders: senders), "No agents connected")
    }

    // MARK: The harness and Open in

    func testTheHarnessComesFromTheStampOrTheViewersSessionNeverTheName() throws {
        let senders = senders
        XCTAssertEqual(senders.harness(of: try message("s-search", "@ryan/sidebar-search", ["sender_harness": "codex"])),
                       .codex)
        XCTAssertEqual(senders.harness(of: try message("s-old", "@ryan/old", ["sender_harness": "claude"])),
                       .claudeCode, "A 0.9.16 hook's name for Claude Code")
        XCTAssertEqual(senders.harness(of: try message("s-inbox", "Claude · cowchat · @chad")), .claudeCode,
                       "The viewer's live session, from an older server")
        XCTAssertNil(senders.harness(of: try message("bot-x", "claude-helper")), "A name alone")
        XCTAssertNil(senders.harness(of: try message("s-search", "@ryan/x", ["sender_harness": "cursor"])),
                     "A harness this app doesn't know")
    }

    func testAClaudeCodeSessionStillOffersOpenInClaude() throws {
        AgentAppResolver.findApplication = { $0 == "com.anthropic.claudefordesktop" ? URL(fileURLWithPath: "/Applications/Claude.app") : nil }
        let session = try message("s-inbox", "@chad/inbox-badges",
                                  ["sender_kind": "agent", "sender_account_id": "chad", "sender_harness": "claude-code"])
        XCTAssertEqual(try actionLabels(of: session), ["inbox-badges, open in Claude"])

        let named = try message("bot-x", "claude-helper", ["sender_kind": "agent"])
        XCTAssertEqual(try actionLabels(of: named), [], "No chip from a name")
        AgentAppResolver.findApplication = { _ in nil }
        XCTAssertEqual(try actionLabels(of: session), [], "No chip when the app isn't installed")
    }

    /// The accessible actions a message's row draws, as a screen reader finds them.
    private func actionLabels(of message: ChatMessage) throws -> [String] {
        let senders = senders
        let row = MessageFeedRow(message: message, isMine: false, now: Date(), senderName: senders.name(of: message),
                                 harness: senders.harness(of: message))
        let host = NSHostingView(rootView: row.frame(width: 700))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.display()
        host.layoutSubtreeIfNeeded()
        func labels(in view: NSView) -> [String] {
            ((view as? AccessibleActionOverlay.ActionView).map { [$0.label] } ?? []) + view.subviews.flatMap(labels(in:))
        }
        return labels(in: host)
    }
}
