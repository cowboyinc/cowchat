import XCTest
@testable import CowchatKit

/// The account server's replies, each in two shapes: the wire contract in `docs/plans/cowchat-wire-contract.md`, and
/// what a 0.9.16 server sends (`crates/cowchat-server/src/store/social.rs` at `da5eb6c`). The JSON is written by hand
/// from both. `testServerContractFixturesDecode` decodes replies the real server wrote, when there are some.
final class SocialWireContractTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try Self.decoder.decode(type, from: Data(json.utf8))
    }

    /// The decoder `SocialAPI.request` uses.
    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private let me = #"{"id":"me","handle":"chad","display_name":"Chad DePue"}"#
    private let renzo = #"{"id":"renzo","handle":"renzo","display_name":"Renzo Bianchi"}"#

    private func invitation(extra: String) -> String {
        #"""
        {"id":"inv1","room_id":"r-live","room_name":"fix","from":\#(me),"to":\#(renzo),"proposed_agents":[],
         "members":[\#(me)],"agents":[{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}],
         "history_policy":"full","encrypted":false,"slack_connected":false,"status":"pending"\#(extra)}
        """#
    }

    // MARK: GET /social/v1/rooms

    func testRoomsInTheContractShape() throws {
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[
          {"room_id":"r-live","name":"fix","owner_id":"me","kind":"session",
           "session":{"agent_id":"s-live","name":"Claude · cowchat","harness":"claude-code","folder":"cowchat",
             "branch":"pmandia/fix","started_at":"2026-12-05T10:00:00+00:00","last_seen":"2026-12-05T10:05:00+00:00",
             "ended_at":null,"state":"working"}},
          {"room_id":"r-ended","name":"docs","owner_id":"me","kind":"session",
           "session":{"agent_id":"s-ended","name":"Codex · docs","harness":"codex","folder":"docs","branch":"main",
             "started_at":"2026-12-05T08:00:00Z","last_seen":"2026-12-05T08:30:00Z","ended_at":"2026-12-05T09:00:00Z",
             "state":"ended"}},
          {"room_id":"r-theirs","name":"review","owner_id":"renzo","kind":"session",
           "session":{"agent_id":"s-theirs","name":"Claude · api","harness":"claude-code","folder":"api","branch":"",
             "started_at":"2026-12-05T09:00:00+00:00","last_seen":"2026-12-05T09:01:00+00:00","ended_at":null}},
          {"room_id":"r-chat","name":"design","owner_id":"renzo","kind":"chat","session":null}
        ]}
        """#).rooms
        XCTAssertEqual(rooms.map(\.name), ["fix", "docs", "review", "design"])
        let live = try XCTUnwrap(rooms[0].session)
        XCTAssertEqual(live.startedAt.cowchatDate, Date(timeIntervalSince1970: 1_796_464_800))
        XCTAssertNil(live.endedAt)
        XCTAssertEqual(live.state, "working")
        XCTAssertEqual(LiveSession.Harness(rawValue: live.harness), .claudeCode)
        XCTAssertEqual(rooms[1].session?.endedAt?.cowchatDate, Date(timeIntervalSince1970: 1_796_461_200))
        XCTAssertEqual(rooms[1].session?.state, "ended")
        XCTAssertNil(rooms[2].session?.state, "state is sent only to the session's owner")
        XCTAssertNil(rooms[3].session)
        XCTAssertFalse(rooms[3].isSessionRoom)
    }

    func testRoomsInTheShapeA0916ServerSends() throws {
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[
          {"room_id":"r-live","name":"fix","owner_id":"me","kind":"session",
           "session":{"agent_id":"s-live","name":"Claude · cowchat","harness":"claude","folder":"cowchat",
             "branch":"pmandia/fix","started_at":1796464800,"last_seen":1796465100,"ended_at":null}},
          {"room_id":"r-ended","name":"docs","owner_id":"me","kind":"session",
           "session":{"agent_id":"s-ended","name":"Codex · docs","harness":"codex","folder":"docs","branch":"main",
             "started_at":1796457600,"last_seen":1796459400,"ended_at":1796461200}},
          {"room_id":"r-chat","name":"design","owner_id":"renzo","kind":"chat","session":null}
        ]}
        """#).rooms
        let live = try XCTUnwrap(rooms[0].session)
        XCTAssertEqual(live.startedAt.cowchatDate, Date(timeIntervalSince1970: 1_796_464_800))
        XCTAssertNil(live.endedAt)
        XCTAssertNil(live.state)
        XCTAssertEqual(LiveSession.Harness(rawValue: live.harness), .claudeCode, "0.9.16 sends claude")
        XCTAssertEqual(rooms[1].session?.endedAt?.cowchatDate, Date(timeIntervalSince1970: 1_796_461_200))
        XCTAssertEqual(rooms[1].session?.startedAt.cowchatDate, Date(timeIntervalSince1970: 1_796_457_600))
    }

    func testHarnessNames() {
        XCTAssertEqual(LiveSession.Harness(rawValue: "claude-code"), .claudeCode)
        XCTAssertEqual(LiveSession.Harness(rawValue: "claude"), .claudeCode)
        XCTAssertEqual(LiveSession.Harness(rawValue: "codex"), .codex)
        XCTAssertNil(LiveSession.Harness(rawValue: "cursor"))
        XCTAssertEqual(LiveSession.Harness.claudeCode.rawValue, "claude-code", "What the app writes stays claude-code")
    }

    // MARK: Live sessions from the rooms list

    @MainActor
    func testLiveSessionsUseTheListedStateUntilAnEventArrives() throws {
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[{"room_id":"r-live","name":"fix","owner_id":"me","kind":"session",
          "session":{"agent_id":"s-live","harness":"claude","folder":"cowchat","branch":"pmandia/fix",
            "started_at":1796464800,"last_seen":1796465100,"ended_at":null,"state":"prompt"}}]}
        """#).rooms
        let sessions = LiveSessions()
        sessions.update(from: rooms, viewerID: "me")
        XCTAssertEqual(sessions.sessions.map(\.id), ["s-live"], "A 0.9.16 claude session is listed")
        XCTAssertEqual(sessions.sessions.first?.state, .prompt, "The list's state before any event")
        XCTAssertEqual(sessions.sessions.first?.startedAt, Date(timeIntervalSince1970: 1_796_464_800))
        sessions.apply(SessionStateEvent(agentID: "s-live", roomID: "r-live", state: .working))
        XCTAssertEqual(sessions.sessions.first?.state, .working, "A live event wins")
        sessions.update(from: rooms, viewerID: "me")
        XCTAssertEqual(sessions.sessions.first?.state, .working, "and keeps winning over the next list")
    }

    @MainActor
    func testAListedStateTheAppDoesNotKnowReadsIdle() throws {
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[{"room_id":"r-live","name":"fix","owner_id":"me","kind":"session",
          "session":{"agent_id":"s-live","harness":"claude-code","folder":"cowchat","branch":"pmandia/fix",
            "started_at":"2026-12-05T10:00:00+00:00","ended_at":null,"state":"compacting"}},
          {"room_id":"r-ended","name":"docs","owner_id":"me","kind":"session",
          "session":{"agent_id":"s-ended","harness":"codex","folder":"docs","branch":"main",
            "started_at":"2026-12-05T08:00:00+00:00","ended_at":"2026-12-05T09:00:00+00:00","state":"ended"}}]}
        """#).rooms
        let sessions = LiveSessions()
        sessions.update(from: rooms, viewerID: "me")
        XCTAssertEqual(sessions.sessions.map(\.id), ["s-live"], "An ended session isn't live")
        XCTAssertEqual(sessions.sessions.first?.state, .idle)
    }

    // MARK: POST /social/v1/rooms/:room/invitations

    func testInvitationCreateInBothShapes() throws {
        let contract = try decode(SocialRoomInvitation.self,
                                  invitation(extra: #","created_at":"2026-12-05T10:00:00+00:00","ok":true"#))
        XCTAssertEqual(contract.id, "inv1")
        let withSession = try decode(SocialRoomInvitation.self, invitation(extra: #","ok":true"#).replacingOccurrences(
            of: #""discoverable":true}]"#,
            with: #""discoverable":true},{"id":"s-live","owner_id":"me","name":"fix","discoverable":false}]"#))
        XCTAssertEqual(withSession.agents.map(\.discoverable), [true, false], "The room's live sessions are listed too")
        XCTAssertEqual(contract.to.id, "renzo")
        XCTAssertEqual(contract.roomName, "fix")
        let today = try decode(SocialRoomInvitation.self, invitation(extra: #","created_at":"2026-12-05 10:00:00""#))
        XCTAssertEqual(today.status, "pending")
        XCTAssertTrue(try decode(SocialAcknowledgement.self,
                                 invitation(extra: #","created_at":"2026-12-05T10:00:00+00:00","ok":true"#)).ok,
                      "Installed 0.9.16 Mac apps decode the contract's reply as an acknowledgement")
    }

    // MARK: POST /social/v1/agents/:id/credentials

    func testCredentialCreateInBothShapes() throws {
        let agent = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        let contract = try decode(SocialCreatedAgent.self,
                                  #"{"agent":\#(agent),"api_key":"csoc_new","expires_at":"2027-01-04T10:00:00+00:00"}"#)
        XCTAssertEqual(contract.apiKey, "csoc_new")
        XCTAssertEqual(contract.expiresAt?.cowchatDate, Date(timeIntervalSince1970: 1_799_056_800))
        let today = try decode(SocialCreatedAgent.self, #"{"agent":\#(agent),"api_key":"csoc_old"}"#)
        XCTAssertEqual(today.agent.id, "bot")
        XCTAssertNil(today.expiresAt)
    }

    // MARK: GET /social/v1/rooms/:room/participants

    func testParticipantsInBothShapes() throws {
        let contract = try decode(SocialParticipants.self, #"""
        {"room_id":"r-live","name":"fix","owner_id":"renzo","history_policy":"full","encrypted":false,
         "slack_connected":false,"members":[\#(me),\#(renzo)],
         "agents":[{"id":"bot","owner_id":"renzo","name":"Renzo_bot","discoverable":true},
                   {"id":"s-live","owner_id":"renzo","name":"fix","discoverable":false}]}
        """#)
        XCTAssertEqual(contract.agents.map(\.name), ["Renzo_bot", "fix"])
        XCTAssertEqual(contract.agents.last?.discoverable, false)
        XCTAssertNil(contract.sessionWakes)
        let today = try decode(SocialParticipants.self, #"""
        {"room_id":"r-live","name":"session-0b6f","owner_id":"renzo","history_policy":"full","encrypted":false,
         "slack_connected":false,"members":[\#(me),\#(renzo)],
         "agents":[{"id":"bot","owner_id":"renzo","name":"Renzo_bot","discoverable":true}]}
        """#)
        XCTAssertEqual(today.members.count, 2)
        XCTAssertNil(today.sessionWakes)
    }

    func testParticipantsPreserveUnattributedAndUnrecognizedWakeChoices() throws {
        let reply = try decode(SocialParticipants.self, #"""
        {"room_id":"shared","name":"shared","owner_id":"me","history_policy":"full","encrypted":false,
         "slack_connected":false,"members":[\#(me)],"agents":[
           {"id":"session:old","owner_id":"me","name":"old","discoverable":false},
           {"id":"session:new","owner_id":"me","name":"new","discoverable":false}],
         "session_wakes":{
           "session:old":{"harness":"claude","supported":false,
             "wake":{"mode":"mentions","roundup_minutes":null,"set_by":null,"set_at":null}},
           "session:new":{"harness":"codex","supported":true,"wake":{"mode":"future"}}}}
        """#)
        let wakes = try XCTUnwrap(reply.sessionWakes)
        XCTAssertEqual(wakes["session:old"]?.wake, SocialWake(mode: "mentions"))
        XCTAssertEqual(wakes["session:old"]?.supported, false)
        XCTAssertEqual(wakes["session:new"]?.wake.mode, "future")
        XCTAssertEqual(wakes["session:new"]?.supported, true)
    }

    // MARK: GET /social/v1/inbox

    func testInboxInTheContractShape() throws {
        let reply = try decode(InboxReply.self, #"""
        {"items":[
          {"id":"invitation.inv1","kind":"invitation","room_id":"r-live","room_name":"fix",
           "at":"2026-12-05T10:00:00+00:00","sender":{"kind":"person","account":\#(me),"name":"Chad DePue"},
           "invitation":\#(invitation(extra: ""))},
          {"id":"message.42","kind":"mention","room_id":"r-chat","room_name":"design","at":"2026-12-05T11:00:00.123Z",
           "content":"@chad can you look?","sender":{"kind":"person","account":\#(renzo),"agent_id":"cowchat-mac-1",
           "name":"Renzo Bianchi"}},
          {"id":"message.43","kind":"marked","room_id":"r-live","room_name":"fix","at":"2026-12-05T11:30:00Z",
           "content":"Done.","sender":{"kind":"agent","account":\#(me),"agent_id":"s-live","name":"fix"}}
        ],"next_cursor":"43"}
        """#)
        XCTAssertEqual(reply.items.map(\.id), ["invitation.inv1", "message.42", "message.43"])
        XCTAssertEqual(reply.nextCursor, "43")
        XCTAssertNotNil(reply.items[0].at.cowchatDate, "Invitation times are RFC 3339")
        XCTAssertNotNil(reply.items[1].at.cowchatDate)
        XCTAssertEqual(reply.items[2].sender?.name, "fix")
        XCTAssertNil(try decode(InboxReply.self, #"{"items":[]}"#).nextCursor, "The last page has no cursor")
        XCTAssertTrue(reply.items.allSatisfy { $0.read == nil }, "A server older than read and done sends none")
    }

    /// A server that keeps read and done says whether each message item is read, and `inbox/read` and `inbox/done`
    /// answer with the items they changed.
    func testInboxReadAndTheMarkReply() throws {
        let reply = try decode(InboxReply.self, #"""
        {"items":[
          {"id":"invitation.inv1","kind":"invitation","room_id":"r-live","room_name":"fix",
           "at":"2026-12-05T10:00:00+00:00","sender":{"kind":"person","account":\#(me),"name":"Chad DePue"},
           "invitation":\#(invitation(extra: ""))},
          {"id":"message.42","kind":"mention","room_id":"r-chat","room_name":"design","at":"2026-12-05T11:00:00Z",
           "content":"@chad can you look?","sender":{"kind":"person","account":\#(renzo),"agent_id":null,
           "name":"Renzo Bianchi"},"invitation":null,"read":true},
          {"id":"message.43","kind":"marked","room_id":"r-live","room_name":"fix","at":"2026-12-05T11:30:00Z",
           "content":"Done.","sender":{"kind":"agent","account":\#(me),"agent_id":"s-live","name":"fix"},
           "invitation":null,"read":false}
        ],"next_cursor":null}
        """#)
        XCTAssertEqual(reply.items.map(\.read), [nil, true, false])
        XCTAssertEqual(try decode(InboxMarkReply.self, #"{"ids":["message.42"]}"#).ids, ["message.42"])
        XCTAssertEqual(try decode(InboxMarkReply.self, #"{"ids":[]}"#).ids, [])
    }

    // MARK: GET /social/v1/team and /social/v1/setup

    func testTeamBeforeSessionWakes() throws {
        let reply = try decode(TeamReply.self, #"""
        {"sharing":true,"people":[{"account":\#(renzo),"sessions":[
          {"id":"s-theirs","folder":"api","branch":"renzo/limits","state":"working",
           "started_at":"2026-12-05T09:00:00+00:00","room":{"room_id":"r-theirs","name":"limits"},
           "pull_request":null,"pull_request_at":null,"repository":"cowboyinc/api"},
          {"id":"s-hidden","folder":"api","branch":"main","state":"idle","started_at":"2026-12-05T08:00:00+00:00",
           "room":null,"pull_request":null,"pull_request_at":null,"repository":null}]}]}
        """#)
        XCTAssertTrue(reply.sharing)
        XCTAssertEqual(reply.people.first?.id, "renzo")
        XCTAssertEqual(reply.people.first?.sessions.map(\.id), ["s-theirs", "s-hidden"])
        XCTAssertEqual(reply.people.first?.sessions.first?.room?.name, "limits")
        XCTAssertEqual(reply.people.first?.sessions.first?.repository, "cowboyinc/api")
        XCTAssertNotNil(reply.people.first?.sessions.first?.startedAt.cowchatDate)
        let sessions = try XCTUnwrap(reply.people.first?.sessions)
        XCTAssertTrue(sessions.allSatisfy { $0.wake == nil && $0.supported == nil })
        XCTAssertTrue(sessions.allSatisfy { $0.harness == nil && $0.readsAdmittedSeq == nil }, "An older server")
        XCTAssertNil(reply.team)
        XCTAssertNil(reply.members)
    }

    /// The Team page with Workspace teams (Google teams plan, T2 and T3a reports): the team shown, each session's
    /// harness and whether a teammate may ask to talk to it, and every member for an admin.
    func testTeamWithItsTeamSessionsAndAdminMembers() throws {
        let reply = try decode(TeamReply.self, #"""
        {"team":{"id":"team-id","name":"Cowboy","domain":"example.test","role":"admin"},"sharing":false,
         "people":[{"account":\#(renzo),"sessions":[
          {"id":"session:11111111-1111-4111-8111-111111111111","harness":"codex","reads_admitted_seq":true,
           "folder":"Demo Project","branch":"main","state":"idle",
           "wake":{"mode":"mentions","roundup_minutes":null,"set_by":"launcher","set_at":"2026-12-18T15:00:00Z"},
           "supported":false,"started_at":"2026-12-18T15:00:00+00:00","room":null,"pull_request":null,
           "pull_request_at":null,"repository":null},
          {"id":"session:22222222-2222-4222-8222-222222222222","harness":"claude-code","folder":"Demo Project",
           "branch":"main","state":"working","started_at":"2026-12-18T15:01:00+00:00","room":null,"pull_request":null,
           "pull_request_at":null,"repository":null}]}],
         "members":[{"account":\#(me),"role":"admin"},{"account":\#(renzo),"role":"member"}],
         "removed":[]}
        """#)
        XCTAssertEqual(reply.team, TeamReply.Team(id: "team-id", name: "Cowboy", domain: "example.test", role: "admin"))
        let sessions = try XCTUnwrap(reply.people.first?.sessions)
        XCTAssertEqual(sessions.map(\.harness), ["codex", "claude-code"])
        XCTAssertEqual(sessions.map(\.readsAdmittedSeq), [true, nil], "Missing reads as false")
        XCTAssertEqual(reply.members?.map(\.id), ["me", "renzo"])
        XCTAssertEqual(reply.members?.map(\.isAdmin), [true, false])
        XCTAssertNil(try decode(TeamReply.self, #"{"team":null,"sharing":false,"people":[]}"#).team, "On no team")
    }

    // MARK: Conversations with a teammate's session (Google teams plan, T3a report)

    func testAConversationRoomAndItsInboxItems() throws {
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[{"room_id":"room-id","name":"@requester with Build agent","owner_id":"owner-id",
          "kind":"conversation","session":null,
          "conversation":{"requester_id":"requester-id","session_id":"session:11111111-1111-4111-8111-111111111111",
            "state":"requested","team_id":"team-id"}},
          {"room_id":"r-chat","name":"design","owner_id":"renzo","kind":"chat","session":null}]}
        """#).rooms
        XCTAssertTrue(rooms[0].isConversation)
        XCTAssertEqual(rooms[0].conversation, SocialRoom.Conversation(
            requesterId: "requester-id", sessionId: "session:11111111-1111-4111-8111-111111111111",
            state: "requested", teamId: "team-id"))
        XCTAssertFalse(try XCTUnwrap(rooms[0].conversation).isApproved)
        XCTAssertFalse(rooms[1].isConversation)
        XCTAssertNil(rooms[1].conversation)

        let person = { (id: String, handle: String) in
            #"{"kind":"person","account":{"id":"\#(id)","handle":"\#(handle)","display_name":"\#(handle.capitalized)"},"agent_id":null,"name":"\#(handle.capitalized)"}"#
        }
        let inbox = try decode(InboxReply.self, #"""
        {"items":[
          {"id":"conversation_request.room-id","kind":"conversation_request","room_id":"room-id",
           "room_name":"@requester with Build agent","at":"2026-12-18T15:01:00Z",
           "session_id":"session:11111111-1111-4111-8111-111111111111","session_name":"Build agent",
           "content":"@requester wants to talk to Build agent","sender":\#(person("requester-id", "requester")),
           "invitation":null},
          {"id":"conversation_declined.room-id","kind":"conversation_declined","room_id":"room-id",
           "room_name":"@requester with Build agent","at":"2026-12-18T15:02:00Z",
           "session_id":"session:11111111-1111-4111-8111-111111111111","session_name":"Build agent",
           "content":"@owner declined your request to talk to Build agent","sender":\#(person("owner-id", "owner")),
           "invitation":null,"read":false}
        ],"next_cursor":null}
        """#)
        XCTAssertEqual(inbox.items.map(\.kind), ["conversation_request", "conversation_declined"])
        XCTAssertEqual(inbox.items.map(\.sessionId), Array(repeating: "session:11111111-1111-4111-8111-111111111111",
                                                             count: 2))
        XCTAssertEqual(inbox.items.map(\.sessionName), ["Build agent", "Build agent"])
        XCTAssertEqual(inbox.items.map(\.read), [nil, false], "A pending request has no read")
        XCTAssertTrue(inbox.items.allSatisfy { $0.sessionFolder == nil && $0.sessionEnded == nil }, "An older server")
        XCTAssertFalse(try XCTUnwrap(rooms[0].conversation).hasEnded)
    }

    /// Fix round 1's fields: the request and the conversation name the session's folder, branch and harness, since the
    /// hooks name every session after its folder alone, and say whether it has ended. An admin's Team reply lists the
    /// people removed, and a server with teams sends `team` even when it is null.
    func testTheRequestAndTheConversationNameTheSessionExactly() throws {
        let place = #""session_folder":"dashboard","session_branch":"nico/fee-ledger","session_harness":"codex""#
        let rooms = try decode(SocialRooms.self, #"""
        {"rooms":[{"room_id":"room-id","name":"@patrick with Codex · dashboard","owner_id":"nico",
          "kind":"conversation","session":null,
          "conversation":{"requester_id":"patrick","session_id":"session:codex","state":"approved",
            "team_id":"team-id",\#(place),"session_ended":true}}]}
        """#).rooms
        XCTAssertEqual(rooms[0].conversation, SocialRoom.Conversation(
            requesterId: "patrick", sessionId: "session:codex", state: "approved", teamId: "team-id",
            sessionFolder: "dashboard", sessionBranch: "nico/fee-ledger", sessionHarness: "codex", sessionEnded: true))
        XCTAssertTrue(try XCTUnwrap(rooms[0].conversation).hasEnded)

        let inbox = try decode(InboxReply.self, #"""
        {"items":[{"id":"conversation_request.room-id","kind":"conversation_request","room_id":"room-id",
          "room_name":"@patrick with Codex · dashboard","at":"2026-12-18T15:01:00Z","session_id":"session:codex",
          "session_name":"Codex · dashboard",\#(place),"session_ended":false,
          "content":"@patrick wants to talk to Codex · dashboard","sender":null,"invitation":null}],"next_cursor":null}
        """#)
        let item = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual([item.sessionFolder, item.sessionBranch, item.sessionHarness],
                       ["dashboard", "nico/fee-ledger", "codex"])
        XCTAssertEqual(item.sessionEnded, false)

        let admin = try decode(TeamReply.self, #"""
        {"team":{"id":"team-id","name":"Cowboy","domain":"example.test","role":"admin"},"sharing":false,"people":[],
         "members":[{"account":\#(me),"role":"admin"}],"removed":[\#(renzo)]}
        """#)
        XCTAssertEqual(admin.removed?.map(\.id), ["renzo"])
        XCTAssertTrue(admin.hasTeams)
        XCTAssertTrue(try decode(TeamReply.self, #"{"team":null,"sharing":false,"people":[]}"#).hasTeams, "On no team")
        let older = try decode(TeamReply.self, #"{"sharing":true,"people":[]}"#)
        XCTAssertFalse(older.hasTeams)
        XCTAssertNil(older.removed)
    }

    /// The account's own identities carry each one's email, so Settings can tell same-named Google accounts apart. An
    /// identity that hasn't signed in since sends null.
    func testIdentityEmails() throws {
        let me = try decode(SocialMe.self, #"""
        {"account":\#(me),"identities":[
          {"provider":"google","subject":"g-1","label":"Chad DePue","email":null,"hosted_domain":null},
          {"provider":"google","subject":"g-2","label":"Chad DePue","email":"chad@cowboy.example",
           "hosted_domain":"cowboy.example"},
          {"provider":"google","subject":"g-3","label":"Chad DePue"}]}
        """#)
        XCTAssertEqual(me.identities.map(\.email), [nil, "chad@cowboy.example", nil])
    }

    func testSetupAsTheServerSendsIt() throws {
        let reply = try decode(SocialSetupReply.self, #"""
        {"setup":{"agent_id":"bot","agent_name":"Chad_DePue_bot","room_id":"home","room_name":"Chad_DePue_Home",
          "agent":{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true},
          "room":{"room_id":"home","name":"Chad_DePue_Home","owner_id":"me"},"bot_admitted":true}}
        """#)
        XCTAssertEqual(reply.setup?.agent?.id, "bot")
        XCTAssertNil(try decode(SocialSetupReply.self, #"{"setup":null}"#).setup)
    }

    // MARK: GET /social/v1/capabilities

    func testSessionWakeCapabilityIsOptional() throws {
        XCTAssertEqual(try decode(SocialCapabilities.self, #"{"providers":[],"session_wake":1}"#).sessionWake, 1)
        XCTAssertNil(try decode(SocialCapabilities.self, #"{"providers":[]}"#).sessionWake)
    }

    /// `sender_stamps`: the server strips the `sender_account_id` and `sender_harness` a client sends and stamps its
    /// own. A server from before it sends none.
    func testCapabilitiesSayWhetherTheServerStampsSenders() throws {
        let stamping = try decode(SocialCapabilities.self, #"{"providers":["google"],"setup_version":1,"sender_stamps":true}"#)
        XCTAssertEqual(stamping.senderStamps, true)
        XCTAssertNil(try decode(SocialCapabilities.self, #"{"providers":["google"],"setup_version":1}"#).senderStamps)
    }

    // MARK: Replies the real server wrote

    /// The replies `cargo test` writes into `COWCHAT_CONTRACT_FIXTURES_DIR` (plan task 5), one file per route, named
    /// here. Without the variable the test skips, so a plain `swift test` needs no server.
    func testServerContractFixturesDecode() throws {
        guard let path = ProcessInfo.processInfo.environment["COWCHAT_CONTRACT_FIXTURES_DIR"], !path.isEmpty else {
            throw XCTSkip("Set COWCHAT_CONTRACT_FIXTURES_DIR to a folder of server replies (scripts/test-social-contract.sh).")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        func fixture<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            do { return try Self.decoder.decode(type, from: data) }
            catch { XCTFail("\(name): \(error)"); throw error }
        }
        let rooms = try fixture("rooms.json", as: SocialRooms.self).rooms
        let sessions = rooms.compactMap(\.session)
        XCTAssertTrue(sessions.contains { $0.endedAt == nil }, "rooms.json has a live session")
        XCTAssertTrue(sessions.contains { $0.endedAt != nil }, "rooms.json has an ended session")
        for session in sessions {
            XCTAssertNotNil(LiveSession.Harness(rawValue: session.harness), session.harness)
            XCTAssertNotNil(session.startedAt.cowchatDate, session.startedAt)
            XCTAssertTrue(session.endedAt.map { $0.cowchatDate != nil } ?? true)
        }
        let participants = try fixture("participants.json", as: SocialParticipants.self)
        let live = try XCTUnwrap(sessions.first { $0.endedAt == nil })
        let entry = try XCTUnwrap(participants.sessionWakes?[live.agentId])
        XCTAssertEqual(participants.sessionWakes?.count, 1)
        XCTAssertTrue(participants.agents.contains { $0.id == live.agentId })
        XCTAssertEqual(entry.harness, "claude", "Participants include the registered harness")
        XCTAssertEqual(LiveSession.Harness(rawValue: entry.harness), LiveSession.Harness(rawValue: live.harness))
        XCTAssertTrue(entry.supported)
        XCTAssertEqual(entry.wake.mode, "roundup")
        XCTAssertEqual(entry.wake.roundupMinutes, 60)
        XCTAssertEqual(entry.wake.setBy, "owner")
        XCTAssertNotNil(entry.wake.setAt?.cowchatDate)
        _ = try fixture("invitation-create.json", as: SocialRoomInvitation.self)
        XCTAssertTrue(try fixture("invitation-create.json", as: SocialAcknowledgement.self).ok)
        let inbox = try fixture("inbox.json", as: InboxReply.self)
        for item in inbox.items { XCTAssertNotNil(item.at.cowchatDate, "\(item.id) at \(item.at)") }
        // Each message item says whether it is read; an invitation, which waits for an answer, doesn't.
        for item in inbox.items {
            XCTAssertEqual(item.read == nil, item.kind == "invitation", "\(item.id) read \(String(describing: item.read))")
        }
        XCTAssertEqual(inbox.items.compactMap(\.read).sorted { !$0 && $1 }, [false, true], "inbox.json has one of each")
        let read = try fixture("inbox-read.json", as: InboxMarkReply.self)
        XCTAssertEqual(read.ids.count, 1)
        XCTAssertTrue(read.ids.allSatisfy { $0.hasPrefix("message.") })
        XCTAssertEqual(try fixture("inbox-done.json", as: InboxMarkReply.self).ids.count, 1)
        // `inbox/done` with `done: false`, Undo's request, answers with the same shape.
        XCTAssertEqual(try fixture("inbox-undone.json", as: InboxMarkReply.self).ids,
                       try fixture("inbox-done.json", as: InboxMarkReply.self).ids)
        let team = try fixture("team.json", as: TeamReply.self)
        let session = try XCTUnwrap(team.people.first?.sessions.first)
        XCTAssertEqual(session.id, live.agentId)
        XCTAssertEqual(session.wake, entry.wake)
        XCTAssertEqual(session.supported, entry.supported)
        XCTAssertEqual(session.pullRequest?.number, 91)
        _ = try fixture("setup.json", as: SocialSetupReply.self)
        let credential = try fixture("credential-create.json", as: SocialCreatedAgent.self)
        XCTAssertNotNil(credential.expiresAt?.cowchatDate)
        XCTAssertTrue(try fixture("credential-handover.json", as: SocialAcknowledgement.self).ok)
    }
}
