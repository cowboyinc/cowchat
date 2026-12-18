import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The Inbox's side of a teammate's conversation with a session (Google teams plan, T3), on a fake account server with
/// the items and routes the T3a server report gives: Nico's request from Patrick, with Approve and Decline, and the
/// notice Patrick gets when Nico declines.
@MainActor
final class ConversationInboxTests: XCTestCase {
    private let patrick = SocialAccount(id: "patrick", handle: "patrick", displayName: "Patrick Mandia")
    private let nico = SocialAccount(id: "nico", handle: "nico", displayName: "Nico Park")
    private var server: AccountServer!
    /// The items the Inbox route lists.
    private let items = Shared<[String]>([])

    override func setUp() async throws {
        server = AccountServer()
    }

    override func tearDown() async throws { server.close() }

    nonisolated private func json(_ account: SocialAccount) -> String {
        #"{"id":"\#(account.id)","handle":"\#(account.handle)","display_name":"\#(account.displayName)"}"#
    }

    nonisolated private func sender(_ account: SocialAccount) -> String {
        #"{"kind":"person","account":\#(json(account)),"agent_id":null,"name":"\#(account.displayName)"}"#
    }

    /// Patrick's request to talk to Nico's Codex session, as Nico's Inbox lists it.
    private var request: String {
        #"""
        {"id":"conversation_request.room-id","kind":"conversation_request","room_id":"room-id",
         "room_name":"@patrick with fee-ledger","at":"2026-12-18T15:01:00Z","session_id":"session:codex",
         "session_name":"fee-ledger","content":"@patrick wants to talk to fee-ledger","sender":\#(sender(patrick)),
         "invitation":null}
        """#
    }

    /// Nico's decline, as Patrick's Inbox lists it, with `read`.
    private func declined(read: Bool = false) -> String {
        #"""
        {"id":"conversation_declined.room-id","kind":"conversation_declined","room_id":"room-id",
         "room_name":"@patrick with fee-ledger","at":"2026-12-18T15:02:00Z","session_id":"session:codex",
         "session_name":"fee-ledger","content":"@nico declined your request to talk to fee-ledger",
         "sender":\#(sender(nico)),"invitation":null,"read":\#(read)}
        """#
    }

    /// A message mentioning the person, newer than the request, which the request still goes above.
    private var mention: String {
        #"""
        {"id":"message.m1","kind":"mention","room_id":"design","room_name":"design","at":"2026-12-18T15:30:00Z",
         "content":"@nico can you look?","sender":\#(sender(patrick)),"invitation":null,"read":false}
        """#
    }

    /// `viewer` signed in, with the Inbox listing `items`, polled once as the account refresh polls it.
    private func signedIn(as viewer: SocialAccount) async throws -> WorkspaceStore {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"],"sender_stamps":true}"#) }
        server.routes["GET /social/v1/me"] = { [json] _ in (200, #"{"account":\#(json(viewer)),"identities":[]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/team"] = { _ in (200, #"{"team":null,"sharing":true,"people":[]}"#) }
        let items = items
        server.routes["GET /social/v1/inbox"] = { _ in
            (200, #"{"items":[\#(items.value.joined(separator: ","))],"next_cursor":null}"#)
        }
        for mark in ["read", "done"] {
            server.routes["POST /social/v1/inbox/\(mark)"] = { body in
                let ids = (body["ids"] as? [String]) ?? []
                let json = try JSONSerialization.data(withJSONObject: ["ids": ids])
                return (200, String(decoding: json, as: UTF8.self))
            }
        }
        let workspace = try AccountWorkspace.make(server: server, accountConnection: ConversationConnection { [] },
                                                  credentials: .signedIn(viewer, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        try await until { workspace.inbox.isLoaded }
        return workspace
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    private func inboxPage(_ workspace: WorkspaceStore) -> SheetHost<some View> {
        SheetHost(InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions, social: workspace.social,
                            isSidebarVisible: .constant(true))
                    .background(SemanticColor.surface500)
                    .environmentObject(workspace)
                    .environmentObject(workspace.local)
                    .environmentObject(workspace.liveSessions),
                  size: CGSize(width: 1080 - 288, height: 520))
    }

    // MARK: The owner's request

    /// Nico's Inbox shows Patrick's request as "@patrick wants to talk to fee-ledger", above a newer message, unread
    /// until it is answered and with no Done; selected, it shows the session with Decline and Approve, and opens no
    /// room.
    func testAConversationRequestShowsWithDeclineAndApprove() async throws {
        items.value = [mention, request]
        let workspace = try await signedIn(as: nico)
        XCTAssertEqual(workspace.inbox.items.map(\.id), ["conversation_request.room-id", "message.m1"],
                       "What waits for an answer goes first")
        let item = try XCTUnwrap(workspace.inbox.items.first)
        XCTAssertEqual(item.title { _ in nil }, "Patrick Mandia")
        XCTAssertEqual(item.message, "@patrick wants to talk to fee-ledger")
        XCTAssertEqual(item.conversationRequest, InboxItem.ConversationRequest(sessionID: "session:codex",
                                                                               sessionName: "fee-ledger"))
        XCTAssertEqual(item.roomColumn(rooms: []), "", "The line names the session")
        XCTAssertTrue(item.awaitsAnswer)
        XCTAssertEqual(InboxItemMenu.actions(for: item, isUnread: true), [.decline], "No Done")
        workspace.inbox.markRead(item)
        XCTAssertTrue(workspace.inbox.isUnread(item), "Unread until it is answered")

        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        XCTAssertEqual(workspace.inboxDetail, .conversationRequest(item))
        XCTAssertFalse(workspace.showsSelectedRoom(of: .accountGlobal))
        let page = inboxPage(workspace)
        try await until { page.labels.contains("Approve") }
        XCTAssertTrue(page.labels.contains("Decline"), "\(page.labels)")
        XCTAssertFalse(page.labels.contains("Done"))
        try page.snapshot("inbox-conversation-request")
    }

    /// Approve admits the requested session to the conversation room, with Nico's key, through the route that adds a
    /// session to a room, and the request leaves the Inbox.
    func testApproveAdmitsTheRequestedSession() async throws {
        items.value = [request]
        server.routes["POST /social/v1/rooms/room-id/agents"] = { [items] _ in
            items.value = []
            return (200, #"{"ok":true}"#)
        }
        let workspace = try await signedIn(as: nico)
        let item = try XCTUnwrap(workspace.inbox.items.first)
        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        let page = inboxPage(workspace)
        try await until { page.labels.contains("Approve") }
        try page.press("Approve")
        try await until { workspace.inbox.items.isEmpty && !workspace.social.busy }

        let calls = server.calls("POST", "/social/v1/rooms/room-id/agents")
        XCTAssertEqual(calls.map { $0.body["agent_ids"] as? [String] }, [["session:codex"]])
        XCTAssertEqual(calls.map(\.key), ["csoc_device"])
        XCTAssertTrue(server.calls("POST", "/social/v1/rooms/room-id/conversation/decline").isEmpty)
        XCTAssertEqual(workspace.page, .inbox, "Nico stays in his Inbox")
    }

    /// Decline, beside the list and in the row's menu, posts to the conversation's own decline route for that room,
    /// never the invitations', and the request leaves the Inbox.
    func testDeclineEndsTheRequestThroughItsOwnRoute() async throws {
        items.value = [request]
        server.routes["POST /social/v1/rooms/room-id/conversation/decline"] = { [items] _ in
            items.value = []
            return (200, #"{"ok":true}"#)
        }
        let workspace = try await signedIn(as: nico)
        let item = try XCTUnwrap(workspace.inbox.items.first)
        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        let page = inboxPage(workspace)
        try await until { page.labels.contains("Decline") }
        try page.press("Decline")
        try await until { workspace.inbox.items.isEmpty && !workspace.social.busy }

        let calls = server.calls("POST", "/social/v1/rooms/room-id/conversation/decline")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.key, "csoc_device")
        XCTAssertTrue(server.calls("POST", "/social/v1/rooms/room-id/agents").isEmpty)
        XCTAssertFalse(server.calls.contains { $0.path.hasPrefix("/social/v1/room-invitations/") && $0.method == "POST" })
    }

    /// A refused Approve, such as one for a session that ended meanwhile, says why beside its buttons and keeps the
    /// request.
    func testARefusedApproveSaysWhyAndKeepsTheRequest() async throws {
        items.value = [request]
        server.routes["POST /social/v1/rooms/room-id/agents"] = { _ in (403, #"{"error":"forbidden"}"#) }
        let workspace = try await signedIn(as: nico)
        let item = try XCTUnwrap(workspace.inbox.items.first)
        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        let approved = await workspace.approve(item)
        XCTAssertFalse(approved)
        XCTAssertEqual(workspace.invitationFailure, .init(itemID: item.id, message: "forbidden"))
        XCTAssertEqual(workspace.inbox.items.map(\.id), [item.id])
    }

    /// Patrick's request for one of Nico's sessions as a fix-round-1 server lists it, with the session's folder, branch
    /// and harness, under the name the hooks give every session in the folder, `Claude · dashboard`.
    private func placedRequest(room: String, session: String, harness: String, branch: String,
                               ended: Bool = false) -> String {
        #"""
        {"id":"conversation_request.\#(room)","kind":"conversation_request","room_id":"\#(room)",
         "room_name":"@patrick with Claude · dashboard","at":"2026-12-18T15:01:00Z","session_id":"\#(session)",
         "session_name":"Claude · dashboard","session_folder":"dashboard","session_branch":"\#(branch)",
         "session_harness":"\#(harness)","session_ended":\#(ended),
         "content":"@patrick wants to talk to Claude · dashboard","sender":\#(sender(patrick)),"invitation":null}
        """#
    }

    /// Two Claude Code sessions in Nico's dashboard folder, on different branches, both registered as `Claude ·
    /// dashboard`: each request names its own branch on its row, and beside the list the request shows the session's
    /// harness, folder and branch.
    func testTwoSessionsInOneFolderOnDifferentBranchesLookDifferent() async throws {
        items.value = [
            placedRequest(room: "room-a", session: "session:a", harness: "claude-code", branch: "nico/fee-ledger"),
            placedRequest(room: "room-b", session: "session:b", harness: "claude-code", branch: "nico/store-feed"),
        ]
        let workspace = try await signedIn(as: nico)
        let messages = workspace.inbox.items.map(\.message)
        XCTAssertEqual(Set(messages), ["Wants to talk to fee-ledger in Claude Code",
                                       "Wants to talk to store-feed in Claude Code"])
        let item = try XCTUnwrap(workspace.inbox.items.first { $0.roomID == "room-a" })
        XCTAssertEqual(item.conversationRequest?.name, "fee-ledger")
        XCTAssertEqual(item.conversationRequest?.detail, "Claude Code · dashboard · nico/fee-ledger")

        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        let page = inboxPage(workspace)
        try await until { page.labels.contains("Approve") }
        page.settle(for: 0.2)
        try page.snapshot("inbox-conversation-request-placed")
    }

    /// A request for a session that has ended says so beside the list and has no Approve there, and Approve from
    /// anywhere else asks the server nothing. Decline stays, to clear it.
    func testARequestForAnEndedSessionSaysSoAndHasNoApprove() async throws {
        items.value = [placedRequest(room: "room-id", session: "session:codex", harness: "codex",
                                     branch: "nico/fee-ledger", ended: true)]
        let workspace = try await signedIn(as: nico)
        let item = try XCTUnwrap(workspace.inbox.items.first)
        XCTAssertEqual(item.conversationRequest?.ended, true)
        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        let page = inboxPage(workspace)
        try await until { page.labels.contains("Decline") }
        page.settle(for: 0.2)
        XCTAssertFalse(page.labels.contains("Approve"), "\(page.labels)")
        let approved = await workspace.approve(item)
        XCTAssertFalse(approved)
        XCTAssertTrue(server.calls("POST", "/social/v1/rooms/room-id/agents").isEmpty)
        try page.snapshot("inbox-conversation-request-ended")
    }

    // MARK: The requester's decline notice

    /// Patrick's Inbox shows Nico's decline, which says so beside the list and never opens its room, which no longer
    /// exists: selecting it, Return, and its notification's click all stay in the Inbox. It is read and done through
    /// the server's routes.
    func testTheDeclineNoticeShowsAndNeverOpensItsRoom() async throws {
        items.value = [declined()]
        let workspace = try await signedIn(as: patrick)
        let item = try XCTUnwrap(workspace.inbox.items.first)
        XCTAssertTrue(item.isDeclineNotice)
        XCTAssertEqual(item.title { _ in nil }, "Nico Park")
        XCTAssertEqual(item.message, "@nico declined your request to talk to fee-ledger")
        XCTAssertFalse(item.awaitsAnswer)
        XCTAssertEqual(InboxItemMenu.actions(for: item, isUnread: true), [.markRead, .done])
        let store = try XCTUnwrap(workspace.accountGlobal)

        workspace.show(.inbox)
        await workspace.selectInInbox(item)
        XCTAssertEqual(workspace.inboxDetail, .notice(item), "Not the room, nor a line saying it can't be opened")
        try await until { !self.server.calls("POST", "/social/v1/inbox/read").isEmpty }
        XCTAssertEqual(server.calls("POST", "/social/v1/inbox/read").first?.body["ids"] as? [String],
                       ["conversation_declined.room-id"])
        XCTAssertEqual(server.calls("POST", "/social/v1/inbox/read").first?.body["read"] as? Bool, true)
        XCTAssertNotEqual(store.selectedRoomID, "room-id")
        let page = inboxPage(workspace)
        page.settle(for: 0.3)
        try page.snapshot("inbox-conversation-declined")

        await workspace.openInboxSelection()
        await workspace.openInboxItem(id: item.id)
        XCTAssertEqual(workspace.page, .inbox)
        XCTAssertNil(workspace.activeStore.errorMessage, "No \"Can't open this room\"")
        guard case let .notice(shown) = workspace.inboxDetail else { return XCTFail("\(workspace.inboxDetail)") }
        XCTAssertEqual(shown.id, item.id)

        await workspace.markInboxDone([item])
        try await until { !self.server.calls("POST", "/social/v1/inbox/done").isEmpty }
        XCTAssertEqual(server.calls("POST", "/social/v1/inbox/done").first?.body["ids"] as? [String],
                       ["conversation_declined.room-id"])
        XCTAssertTrue(workspace.inbox.items.isEmpty)
    }
}
