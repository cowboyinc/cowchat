import Foundation
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Add person and New room against the invitation the server returns, in the contract's shape and in a 0.9.16
/// server's (plan task 3).
@MainActor
final class AccountRoomTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!

    override func setUp() async throws {
        server = AccountServer()
        server.routes["GET /social/v1/friends"] = { _ in
            (200, #"""
            {"friends":[
              {"account":{"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"},"agents":[]},
              {"account":{"id":"nico","handle":"nico","display_name":"Nico Park"},"agents":[]},
              {"account":{"id":"theo","handle":"theo","display_name":"Theo Lane"},"agents":[]}]}
            """#)
        }
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friend-requests": "requests", "agents": "agents", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
    }

    override func tearDown() async throws { server.close() }

    private func invitation(to friend: String, shape: Shape) -> String {
        let extra = shape == .contract ? #","created_at":"2026-12-05T10:00:00+00:00","ok":true"# : #","created_at":"2026-12-05 10:00:00""#
        return #"""
        {"id":"inv-\#(friend)","room_id":"r-live","room_name":"fix",
         "from":{"id":"me","handle":"chad","display_name":"Chad DePue"},
         "to":{"id":"\#(friend)","handle":"\#(friend)","display_name":"\#(friend)"},
         "proposed_agents":[],"members":[{"id":"me","handle":"chad","display_name":"Chad DePue"}],"agents":[],
         "history_policy":"full","encrypted":false,"slack_connected":false,"status":"pending"\#(extra)}
        """#
    }

    private enum Shape { case contract, today }

    private func workspace() throws -> WorkspaceStore {
        let workspace = try AccountWorkspace.make(server: server, credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        return workspace
    }

    func testAddPersonSucceedsOnTheInvitationEitherServerReturns() async throws {
        server.routes["POST /social/v1/rooms/r-live/invitations"] = { [unowned self] body in
            switch body["friend_id"] as? String {
            case "renzo": return (200, invitation(to: "renzo", shape: .contract))
            case "nico": return (200, invitation(to: "nico", shape: .today))
            default: return (400, #"{"error":"Request could not be completed"}"#)
            }
        }
        let session = LiveSession(id: "s-live", harness: .claudeCode, folder: "cowchat", branch: "chad/fix",
                                  startedAt: Date(), roomID: "r-live")
        let workspace = try workspace()
        let failed = await workspace.addPeople(["renzo", "nico", "theo"], to: session)
        XCTAssertEqual(failed, ["theo"], "Only the refused invitation fails")
        XCTAssertEqual(server.calls("POST", "/social/v1/rooms/r-live/invitations").count, 3)
    }

    func testNewRoomInvitesEveryoneAndSaysWhoCouldNotBeInvited() async throws {
        server.routes["POST /social/v1/rooms"] = { _ in (200, #"{"room_id":"r-new","invitation":null}"#) }
        server.routes["POST /social/v1/rooms/r-new/invitations"] = { [unowned self] body in
            switch body["friend_id"] as? String {
            case "nico": return (400, #"{"error":"Request could not be completed"}"#)
            case let friend?: return (200, invitation(to: friend, shape: .today))
            default: return (400, #"{"error":"invalid friend_id"}"#)
            }
        }
        let workspace = try workspace()
        await workspace.social.refresh()
        XCTAssertEqual(workspace.social.friends.count, 3)
        var draft = SocialRoomDraft(name: "launch")
        draft.friendIDs = ["renzo", "nico", "theo"]
        let made = await workspace.social.createRoom(draft)
        XCTAssertEqual(made, SocialStore.CreatedRoom(roomID: "r-new", uninvited: ["nico"]))
        XCTAssertEqual(server.calls("POST", "/social/v1/rooms/r-new/invitations").map { $0.body["friend_id"] as? String },
                       ["nico", "theo"], "A failed invitation doesn't stop the rest")
        XCTAssertNil(workspace.social.errorMessage)

        let outcome = await workspace.createRoom(.account, name: "launch two", draft: draft)
        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(workspace.accountGlobal?.errorMessage, "The room was made, but Nico Park could not be invited.")
    }

    // MARK: Mentions

    func testMentionsResolveInARoomThePersonDoesNotOwn() async throws {
        server.routes["GET /social/v1/rooms/r-theirs/participants"] = { _ in
            (200, #"""
            {"room_id":"r-theirs","name":"fix-2","owner_id":"renzo","history_policy":"full","encrypted":false,
             "slack_connected":false,
             "members":[{"id":"me","handle":"chad","display_name":"Chad DePue"},
                        {"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"},
                        {"id":"nico","handle":"nico-p","display_name":"Nico Park"}],
             "agents":[{"id":"bot-renzo","owner_id":"renzo","name":"Renzo_bot","discoverable":true},
                       {"id":"s-theirs","owner_id":"renzo","name":"fix-2","discoverable":false}]}
            """#)
        }
        let workspace = try workspace()
        let mentions = await workspace.mentions(in: "@renzo can @fix-2 look? @Nico too. cc chad@example.com",
                                                inAccountRoom: "r-theirs")
        XCTAssertEqual(mentions, ["account:renzo", "s-theirs", "account:nico"])
        let bot = await workspace.mentions(in: "@Renzo_bot", inAccountRoom: "r-theirs")
        XCTAssertEqual(bot, ["bot-renzo"])
        XCTAssertEqual(server.calls("GET", "/social/v1/rooms/r-theirs/participants").count, 1, "The list is kept")
        XCTAssertEqual(workspace.participants["r-theirs"]?.members.count, 3)
    }

    func testTheRoomsOwnSessionResolvesOnAServerThatListsOnlyBots() async throws {
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"""
            {"rooms":[{"room_id":"r-mine","name":"inbox-fix","owner_id":"me","kind":"session",
              "session":{"agent_id":"s-mine","name":"Claude · cowchat","harness":"claude","folder":"cowchat",
                "branch":"chad/inbox-fix","started_at":1796464800,"last_seen":1796464900,"ended_at":null}}]}
            """#)
        }
        server.routes["GET /social/v1/rooms/r-mine/participants"] = { _ in
            (200, #"""
            {"room_id":"r-mine","name":"session-0b6f","owner_id":"me","history_policy":"full","encrypted":false,
             "slack_connected":false,"members":[{"id":"me","handle":"chad","display_name":"Chad DePue"}],"agents":[]}
            """#)
        }
        let workspace = try workspace()
        await workspace.social.refresh()
        let mentions = await workspace.mentions(in: "Go on, @inbox-fix.", inAccountRoom: "r-mine")
        XCTAssertEqual(mentions, ["s-mine"])
    }

    func testADraftEditedWhileParticipantsLoadGoesOutWithItsOwnMentions() async throws {
        server.routes["GET /social/v1/rooms/r-theirs/participants"] = { _ in
            (200, #"""
            {"room_id":"r-theirs","name":"fix-2","owner_id":"renzo","history_policy":"full","encrypted":false,
             "slack_connected":false,
             "members":[{"id":"me","handle":"chad","display_name":"Chad DePue"},
                        {"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"},
                        {"id":"nico","handle":"nico","display_name":"Nico Park"}],"agents":[]}
            """#)
        }
        server.hold("GET /social/v1/rooms/r-theirs/participants")
        // The account's room list names the room, so the Mac knows it isn't a conversation with a session.
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"{"rooms":[{"room_id":"r-theirs","name":"fix-2","owner_id":"renzo","kind":"chat","session":null}]}"#)
        }
        let workspace = try workspace()
        await workspace.social.refresh()
        let connection = SendRecorder()
        let suite = "AccountRoomTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatStore(connection: connection, defaults: defaults, roomCredentialStore: AccountCredentials())
        store.rooms = [Room(roomID: "r-theirs", name: "fix-2", description: nil, parentID: nil,
                            createdAt: "2026-12-05T10:00:00Z", createdBy: nil, visibility: "private", lastActivity: nil,
                            memberCount: nil, encrypted: false)]
        store.selectedRoomID = "r-theirs"
        store.connectionStatus = .connected
        store.draft = "@renzo can you look?"

        // Enter while the participants load, then an edit before they arrive.
        let sending = Task { await workspace.sendAccountDraft(in: store, roomID: "r-theirs") }
        for _ in 0..<500 where server.calls("GET", "/social/v1/rooms/r-theirs/participants").isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        store.draft = "@nico can you look?"
        server.release("GET /social/v1/rooms/r-theirs/participants")
        await sending.value
        for _ in 0..<500 where connection.sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(connection.sent.map(\.content), ["@nico can you look?"])
        XCTAssertEqual(connection.sent.first?.mentions, ["account:nico"], "The mentions are the sent text's")
    }

    func testADraftWithoutAnAtLoadsNothing() async throws {
        let workspace = try workspace()
        let mentions = await workspace.mentions(in: "no mentions here", inAccountRoom: "r-theirs")
        XCTAssertEqual(mentions, [])
        XCTAssertTrue(server.calls("GET", "/social/v1/rooms/r-theirs/participants").isEmpty)
    }

    // MARK: The Inbox on a server without one

    func testAServerWithoutTheInboxShowsOpenInvitationsAndFinishesLoading() async throws {
        server.routes["GET /social/v1/room-invitations"] = { [unowned self] _ in
            let incoming = invitation(to: "me", shape: .today).replacingOccurrences(of: #""id":"inv-me""#, with: #""id":"in""#)
            let outgoing = invitation(to: "renzo", shape: .today)
            return (200, #"{"invitations":[\#(incoming),\#(outgoing)]}"#)
        }
        let workspace = try workspace()
        // The account refresh polls the Inbox itself, as it does every 30 seconds in the app. The test waits for that
        // one poll rather than starting a second that races it.
        await workspace.social.refresh()
        for _ in 0..<2_000 where !workspace.inbox.isLoaded { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(workspace.inbox.isLoaded, "A 404 from the Inbox no longer leaves it loading")
        XCTAssertEqual(server.calls("GET", "/social/v1/inbox").count, 1, "One poll asks once and stops at the 404")
        XCTAssertEqual(workspace.inbox.items.map(\.id), ["invitation.in"], "Only invitations sent to the person")
        let item = try XCTUnwrap(workspace.inbox.items.first)
        XCTAssertTrue(item.isOpenInvitation)
        XCTAssertEqual(item.title { _ in nil }, "Chad DePue")
        XCTAssertEqual(item.at, Date(timeIntervalSince1970: 1_796_464_800), "SQLite's time, read as UTC")
        XCTAssertEqual(workspace.inbox.invitation(for: item)?.id, "in")
    }

    func testAnInboxThatFailsOtherwiseStaysAnError() async throws {
        server.routes["GET /social/v1/inbox"] = { _ in (500, #"{"error":"Request could not be completed"}"#) }
        let workspace = try workspace()
        await workspace.social.refresh()
        await workspace.inbox.refresh(social: workspace.social, community: nil, people: [], owner: { _ in nil })
        XCTAssertFalse(workspace.inbox.isLoaded)
        XCTAssertTrue(workspace.inbox.items.isEmpty)
    }

    func testACommunityMentionNamesThePersonEitherWay() throws {
        func message(_ mentions: [String]) throws -> ChatMessage {
            let object: [String: Any] = ["message_id": "m", "room_id": "r", "agent_id": "a", "agent_name": "A",
                                         "content": "@chad", "timestamp": "2026-12-05T10:00:00Z", "seq": 1,
                                         "metadata": ["mentions": mentions]]
            return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertTrue(InboxStore.mentions(me, in: try message(["me"])))
        XCTAssertTrue(InboxStore.mentions(me, in: try message(["account:me"])))
        XCTAssertFalse(InboxStore.mentions(me, in: try message(["account:renzo", "metoo"])))
    }

    func testAnInvitationItemWithASenderIsStillAnInvitation() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let wire = try decoder.decode(InboxWireItem.self, from: Data(#"""
        {"id":"invitation.inv-me","kind":"invitation","room_id":"r-live","room_name":"fix","at":"2026-12-05T10:00:00+00:00",
         "sender":{"kind":"person","account":{"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"},"name":"Renzo Bianchi"},
         "invitation":\#(invitation(to: "me", shape: .contract))}
        """#.utf8))
        let item = try XCTUnwrap(InboxItem(wire: wire, viewer: me))
        XCTAssertTrue(item.isOpenInvitation)
        XCTAssertEqual(item.id, "invitation.inv-me")
        XCTAssertEqual(item.invitationID, "inv-me")
    }
}

/// A connection that keeps what it was asked to send, then fails the send.
@MainActor
private final class SendRecorder: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    private(set) var sent: [(content: String, mentions: [String])] = []

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration { CowchatRegistration(agentID: agentID) }
    func listRooms() async throws -> [Room] { [] }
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
        sent.append((content, mentions))
        throw CancellationError()
    }
    func disconnect() {}
}
