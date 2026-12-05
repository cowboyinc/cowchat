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
}
