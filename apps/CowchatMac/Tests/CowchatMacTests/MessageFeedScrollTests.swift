import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The room's feed across a window resize (Mac redesign plan, C4; capture 25). A narrower window rewraps every row, so
/// a feed that was at its newest message must return there, and a feed scrolled up must stay where it was.
@MainActor
final class MessageFeedScrollTests: XCTestCase {
    private var window: NSWindow!

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    private var connection: FeedConnection!
    private var store: ChatStore!

    /// A 1080 by 740 window holding a room of long messages, laid out as `ContentView` lays it out beside the sidebar.
    private func hostRoom() async throws -> NSScrollView {
        let room = Room(roomID: "mac-launch", name: "mac-launch", description: nil, parentID: nil,
                        createdAt: "2026-12-07T08:00:00Z", createdBy: nil, visibility: "private",
                        lastActivity: "2026-12-07T10:00:00Z", memberCount: nil, encrypted: false)
        let connection = FeedConnection(room: room, messages: try (1...30).map(Self.message))
        self.connection = connection
        let suite = "MessageFeedScrollTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatStore(connection: connection, defaults: defaults, connectionProfile: .local)
        self.store = store
        let workspace = WorkspaceStore(
            local: store,
            preferences: ConnectionProfilePreferences(defaults: defaults, credentialStore: AccountCredentials()),
            defaults: defaults, socialCredentials: AccountCredentials(), hostedCredentialFile: .temporary(),
            agentConnections: AgentConnections(installer: UnavailableAgentHookInstaller()))
        store.start()
        for _ in 0..<500 where store.messages.count < 30 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(store.messages.count, 30)

        let view = HStack(spacing: 0) {
            Color.clear.frame(width: 280)
            ChatRoomView(room: room, isSidebarVisible: .constant(true))
                .padding([.top, .trailing, .bottom], 8)
        }
        .environmentObject(store)
        .environmentObject(workspace)
        .environmentObject(workspace.liveSessions)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        try await settle()
        return try XCTUnwrap(scrollView(in: try XCTUnwrap(window.contentView)), "The feed's scroll view")
    }

    private static func message(_ seq: Int) throws -> ChatMessage {
        try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire(seq)))
    }

    /// Ryan's message `seq` as the server sends it.
    private static func wire(_ seq: Int) -> [String: Any] {
        let words = "The reconnect fix holds after a restart, the badge counts invitations, and the log is attached "
            + "for the release notes. The narrow window case still needs a check, since the feed rewraps every row "
            + "when the window changes width, and the composer sits over the last lines while it is open, so this "
            + "message runs over more lines in a narrower window."
        return ["message_id": "m\(seq)", "room_id": "mac-launch", "agent_id": "ryan-mac",
                "agent_name": "Ryan Chan", "content": "\(seq). \(words)",
                "metadata": ["sender_kind": "person"],
                "timestamp": "2026-12-07T09:\(String(format: "%02d", seq)):00Z", "seq": seq]
    }

    /// Lets SwiftUI lay out, publish the feed's geometry and run what it queued on the main queue.
    private func settle() async throws {
        for _ in 0..<12 {
            window.display()
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1_000 { return scroll }
        return view.subviews.lazy.compactMap(scrollView(in:)).first
    }

    /// How far the feed's visible part ends above the end of its content. A room opens at its newest message, so the
    /// distance it opens with is the feed at its end.
    private func distanceFromTheEnd(_ scroll: NSScrollView) -> CGFloat {
        (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.maxY
    }

    func testAFeedAtItsEndReturnsThereAfterTheWindowNarrows() async throws {
        let scroll = try await hostRoom()
        let atTheEnd = distanceFromTheEnd(scroll)
        XCTAssertLessThan(atTheEnd, 120, "A room opens at its newest message")
        let height = scroll.documentView?.frame.height ?? 0

        window.setContentSize(NSSize(width: 900, height: 740))
        try await settle()
        XCTAssertGreaterThan(scroll.documentView?.frame.height ?? 0, height + 300, "The rows rewrapped taller")
        XCTAssertEqual(distanceFromTheEnd(scroll), atTheEnd, accuracy: 2, "The newest message is still in view")
    }

    /// The message field shows as the room opens, with nothing pressed first (Patrick, 8 Dec).
    func testTheMessageFieldShowsAsTheRoomOpens() async throws {
        _ = try await hostRoom()
        let fields = views(ComposerTextView.self, in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(fields.count, 1, "The field is there without the pencil")
        XCTAssertEqual(fields.first?.accessibilityLabel(), "Message mac-launch")
        XCTAssertTrue(fields.first?.isEditable == true)
    }

    /// Sending scrolls the feed to the person's new message wherever the feed was (Patrick, 8 Dec).
    func testSendingScrollsAFeedScrolledUpToTheNewMessage() async throws {
        let scroll = try await hostRoom()
        let atTheEnd = distanceFromTheEnd(scroll)
        XCTAssertLessThan(atTheEnd, 120, "A room opens at its newest message")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        XCTAssertGreaterThan(distanceFromTheEnd(scroll), atTheEnd + 1_000, "Scrolled well up")

        store.draft = "On it."
        store.sendDraft()
        for _ in 0..<100 where store.messages.last?.content != "On it." { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(store.messages.last?.agentID, store.agentID, "The person's own message arrived")
        try await settle()
        XCTAssertLessThan(distanceFromTheEnd(scroll), atTheEnd + 2, "The feed went to the new message")
    }

    /// A send that lands in the same update as a newer message from someone else still takes a feed scrolled up to
    /// the end, since one of the messages that arrived is the person's own (Codex, 4).
    func testASendThatLandsWithANewerMessageStillScrollsDown() async throws {
        let scroll = try await hostRoom()
        let atTheEnd = distanceFromTheEnd(scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        XCTAssertGreaterThan(distanceFromTheEnd(scroll), atTheEnd + 1_000, "Scrolled well up")

        connection.arrivingWithSend = Self.wire(32)
        store.draft = "On it."
        store.sendDraft()
        for _ in 0..<100 where store.messages.count < 32 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(store.messages.suffix(2).map(\.agentID), [store.agentID, "ryan-mac"],
                       "The send and Ryan's newer message both arrived")
        try await settle()
        XCTAssertLessThan(distanceFromTheEnd(scroll), atTheEnd + 2, "The feed went to the end")
    }

    /// Which messages an update brought: those after the one the feed last acted on.
    func testTheArrivalsAreTheMessagesAfterTheLastOneActedOn() throws {
        let messages = try (1...4).map(Self.message)
        func arrivals(after acted: ChatMessage?) -> [String] {
            FeedArrival.arrivals(in: messages, after: acted.flatMap { MessageArrivalIdentity.latest(in: [$0]) })
                .map(\.id)
        }
        XCTAssertEqual(arrivals(after: messages[1]), ["m3", "m4"])
        XCTAssertEqual(arrivals(after: messages[3]), [])
        XCTAssertEqual(arrivals(after: nil), ["m1", "m2", "m3", "m4"], "Nothing acted on yet")
        XCTAssertEqual(arrivals(after: try Self.message(9)), ["m4"], "One no longer in the feed: the newest alone")
    }

    /// Who sent the newest message, and where the feed was, decide what the feed does (Patrick, 8 Dec).
    func testTheFeedFollowsThePersonsOwnMessageWhereverItWas() {
        var asked = 0
        let isOwnRow = { () -> Bool in asked += 1; return true }
        XCTAssertEqual(FeedArrival.action(hasPositioned: false, isNearEnd: false, isFromViewer: true, isOwnRow: isOwnRow),
                       .position, "A room's first messages place the feed")
        XCTAssertEqual(FeedArrival.action(hasPositioned: true, isNearEnd: false, isFromViewer: true, isOwnRow: isOwnRow),
                       .follow, "A send follows a feed scrolled up")
        XCTAssertEqual(FeedArrival.action(hasPositioned: true, isNearEnd: true, isFromViewer: true, isOwnRow: isOwnRow),
                       .follow)
        XCTAssertEqual(FeedArrival.action(hasPositioned: true, isNearEnd: true, isFromViewer: false, isOwnRow: isOwnRow),
                       .follow, "Someone else's message follows a feed at its end")
        XCTAssertEqual(asked, 0, "A followed arrival needs no feed")
        XCTAssertEqual(FeedArrival.action(hasPositioned: true, isNearEnd: false, isFromViewer: false, isOwnRow: isOwnRow),
                       .count, "and counts over a feed scrolled up")
        XCTAssertEqual(FeedArrival.action(hasPositioned: true, isNearEnd: false, isFromViewer: false,
                                          isOwnRow: { false }), .stay, "unless it joined a fold")
    }

    // MARK: The message field

    private func field() throws -> ComposerTextView {
        try XCTUnwrap(views(ComposerTextView.self, in: try XCTUnwrap(window.contentView)).first, "The message field")
    }

    private func waitForASend() async throws {
        for _ in 0..<200 where connection.sent.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// Return sends a pasted block of code as it was pasted: the line break before it, its lines and its indentation.
    func testReturnSendsAPastedMultiLineDraftAsItIs() async throws {
        _ = try await hostRoom()
        let field = try field()
        window.makeFirstResponder(field)
        let pasted = "\n    func reconnect() {\n        retry(after: 30)\n    }"
        field.insertText(pasted, replacementRange: field.selectedRange())
        XCTAssertEqual(store.draft, pasted)

        window.pressKey("\r", code: 36)
        try await waitForASend()
        XCTAssertEqual(connection.sent, [pasted])
        XCTAssertEqual(store.draft, "")
    }

    /// Shift-Return and Option-Return add a line break and send nothing, and the field grows with the lines. Return
    /// then sends them all.
    func testShiftReturnAndOptionReturnAddALineAndReturnSends() async throws {
        _ = try await hostRoom()
        let field = try field()
        let scroll = try XCTUnwrap(field.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, ComposerTextField.naturalHeight, accuracy: 1, "One line to start")
        window.makeFirstResponder(field)

        window.pressKey("a", code: 0)
        window.pressKey("\r", code: 36, modifiers: .shift)
        window.pressKey("b", code: 11)
        window.pressKey("\r", code: 36, modifiers: .option)
        window.pressKey("c", code: 8)
        XCTAssertEqual(store.draft, "a\nb\nc")
        try await settle()
        XCTAssertEqual(connection.sent, [], "Neither modified Return sends")
        XCTAssertEqual(scroll.frame.height, ComposerTextField.naturalHeight * 3, accuracy: 3, "Three lines tall")

        window.pressKey("\r", code: 36)
        try await waitForASend()
        XCTAssertEqual(connection.sent, ["a\nb\nc"])
        try await settle()
        XCTAssertEqual(scroll.frame.height, ComposerTextField.naturalHeight, accuracy: 1, "One line again once sent")
    }

    /// A long draft grows the field to five lines and scrolls the rest, and the field and Send stay in the window at
    /// its smallest.
    func testALongDraftStopsAtFiveLinesAndTheFieldStaysInASmallWindow() async throws {
        _ = try await hostRoom()
        let field = try field()
        let scroll = try XCTUnwrap(field.enclosingScrollView)
        store.draft = (1...12).map { "line \($0)" }.joined(separator: "\n")
        try await settle()
        let five = ComposerTextField.height(of: "1\n2\n3\n4\n5", width: 400)
        XCTAssertEqual(scroll.frame.height, five, accuracy: 1, "Five lines tall")
        XCTAssertGreaterThan(field.frame.height, scroll.frame.height * 2, "The rest of the draft scrolls")

        // ContentView's smallest window.
        window.setContentSize(NSSize(width: 900, height: 600))
        try await settle()
        let content = try XCTUnwrap(window.contentView).bounds
        XCTAssertTrue(content.contains(scroll.convert(scroll.bounds, to: nil)), "The field is in the window")
        let send = try XCTUnwrap(SheetHost<EmptyView>.actionViews(in: try XCTUnwrap(window.contentView))
            .first { $0.label == "Send message" })
        XCTAssertTrue(content.contains(send.convert(send.bounds, to: nil)), "Send is in the window")
    }

    func testAFeedScrolledUpStaysPutAfterTheWindowNarrows() async throws {
        let scroll = try await hostRoom()
        let atTheEnd = distanceFromTheEnd(scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        XCTAssertGreaterThan(distanceFromTheEnd(scroll), atTheEnd + 1_000)

        window.setContentSize(NSSize(width: 900, height: 740))
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.minY, 400, accuracy: 1, "The reader's place is kept")
        XCTAssertGreaterThan(distanceFromTheEnd(scroll), atTheEnd + 1_000)
    }
}

/// A connection with one room and its history.
@MainActor
private final class FeedConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    let room: Room
    let messages: [ChatMessage]
    /// A message from someone else, newer than the next send, that the server delivers with that send's own echo in
    /// one update.
    var arrivingWithSend: [String: Any]?
    /// The agent ID the store registered with, which a sent message carries.
    private var agentID = ""
    /// The content of each send, as the server got it.
    private(set) var sent: [String] = []

    init(room: Room, messages: [ChatMessage]) {
        self.room = room
        self.messages = messages
    }

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        self.agentID = agentID
        return CowchatRegistration(agentID: agentID)
    }
    func listRooms() async throws -> [Room] { [room] }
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
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] {
        before == nil && roomID == room.id ? Array(messages.suffix(limit)) : []
    }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        sent.append(content)
        let wire: [String: Any] = ["message_id": "sent-\(UUID().uuidString)", "room_id": roomID, "agent_id": agentID,
                                   "agent_name": "Chad DePue", "content": content,
                                   "metadata": ["sender_kind": "person"], "timestamp": "2026-12-07T10:30:00Z",
                                   "seq": messages.count + 1]
        if let newer = arrivingWithSend {
            arrivingWithSend = nil
            onEvent?("message_received", wire)
            onEvent?("message_received", newer)
        }
        return try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
    }
    func disconnect() {}
}
