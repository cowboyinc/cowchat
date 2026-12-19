import Foundation
import CowchatKit

/// One row of the Inbox: who sent it, the room it is in, when, and one line of what it says.
struct InboxItem: Identifiable, Equatable {
    enum Sender: Equatable {
        /// A person, by their display name.
        case person(String)
        /// One of the person's own sessions, by its agent ID, with the name the server gave it.
        case ownSession(agentID: String, name: String)
        /// Someone else's session, with its person's first name when it is known.
        case session(owner: String?, name: String)
    }

    let id: String
    let sender: Sender
    let roomID: String
    /// The room's name as the server gives it.
    let roomName: String
    /// Where the room is: the account's rooms, or the community rooms the API key reaches.
    let server: WorkspaceStore.Server
    let at: Date
    /// The message as the sidebar previews it, without a leading mention of the person, or the invitation's line.
    let message: String
    /// The invitation's ID, for an invitation to a room.
    var invitationID: String?
    /// Whether the invitation still waits for an answer.
    var isOpen = false
    /// The agent ID of the session that sent it, when a session did.
    var senderAgentID: String?
    /// Whether the account's server holds the item as read, for an item whose read and done it keeps. Nil for one it
    /// keeps nothing for, whose marks stay on this Mac: an invitation, a community room's mention, and every item from
    /// a server older than read and done.
    var readOnServer: Bool?
    /// The message's own ID, as its room's feed knows it, which the item's `id` prefixes: `message.<id>` on the account,
    /// `community.<room>.<id>` on the API key. Nil for an invitation.
    var messageID: String?
    /// A teammate's request to talk to one of the person's sessions (Google teams plan, T3), which waits for Approve or
    /// Decline: the session, with its full `session:` prefix, and its name. The server lists it until it is answered,
    /// and leaves it out while the session has ended.
    var conversationRequest: ConversationRequest?
    /// The person's own request to talk to a teammate's session, which its owner declined. Its room no longer exists.
    var isDeclineNotice = false

    struct ConversationRequest: Equatable {
        let sessionID: String
        let sessionName: String
        /// The session's place, from a server that sends it: the hooks name every session after its folder alone, so
        /// two in one folder are told apart by their branch and harness.
        var place: LiveSession?

        // copy:
        /// The session as the Team page names it, "fee-ledger", or the server's name for it from an older server.
        var name: String { place?.baseName ?? sessionName }

        // copy:
        /// The session's harness, folder and branch, "Codex · dashboard · nico/fee-ledger", or nil from an older
        /// server.
        var detail: String? {
            guard let place else { return nil }
            return [place.harness.appName, place.folder, place.branch].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    var isInvitation: Bool { invitationID != nil }
    var isOpenInvitation: Bool { isInvitation && isOpen }
    /// Whether the item waits for the person's answer: an open invitation or a conversation request. It counts as unread
    /// and has no Done until it is answered.
    var awaitsAnswer: Bool { isOpenInvitation || conversationRequest != nil }
    /// Whether selecting the item shows its room: a message or an answered invitation, and not an item that waits for
    /// an answer, nor a decline notice, whose room is gone.
    var opensRoom: Bool { !awaitsAnswer && !isDeclineNotice }

    // copy:
    /// The row's title: who sent it. `ownSessionName` gives the name of one of the person's sessions, which is its
    /// room's name, live or ended.
    func title(ownSessionName: (String) -> String?) -> String {
        switch sender {
        case let .person(name): return name
        case let .ownSession(agentID, name): return ownSessionName(agentID) ?? name
        case let .session(owner?, name): return "\(owner)'s \(name)"
        case let .session(nil, name): return name
        }
    }

    /// The Room column: the room's name, or nothing when the item came from the session the room was made for, since
    /// the title already says that name (navigation note, section 4.5).
    func roomColumn(rooms: [SocialRoom]) -> String {
        // An invitation names the room on the second line, and a conversation's request or decline names the session.
        if isInvitation || conversationRequest != nil || isDeclineNotice { return "" }
        guard server == .accountGlobal, let senderAgentID,
              rooms.first(where: { $0.roomId == roomID })?.session?.agentId == senderAgentID else { return roomName }
        return ""
    }
}

extension InboxItem {
    // copy:
    static let invitationPrefix = "Invited you to "
    static func invitationLine(for room: String) -> String { "\(invitationPrefix)\(room)." }

    /// An item from the server, or nil for one this app does not show, such as a declined invitation, or a request
    /// for a session that has ended, which has nothing left to decide.
    init?(wire: InboxWireItem, viewer: SocialAccount) {
        guard let at = wire.at.cowchatDate else { return nil }
        if wire.kind == Self.conversationRequestKind || wire.kind == Self.conversationDeclinedKind {
            guard let sender = wire.sender, let sessionID = wire.sessionId else { return nil }
            let isRequest = wire.kind == Self.conversationRequestKind
            if isRequest, wire.sessionEnded == true { return nil }
            let session = wire.sessionName ?? ""
            let handle = sender.account?.handle ?? sender.name
            var request = ConversationRequest(sessionID: sessionID, sessionName: session)
            if isRequest, let folder = wire.sessionFolder,
               let harness = wire.sessionHarness.flatMap(LiveSession.Harness.init(rawValue:)) {
                request.place = LiveSession(id: sessionID, harness: harness, folder: folder,
                                            branch: wire.sessionBranch ?? "", startedAt: .distantPast)
            }
            // copy: a request that names its session's place says it, "Wants to talk to fee-ledger in Codex", the name
            // first so a narrow row keeps it, since the server's line names the session as the hooks do, after its
            // folder alone. The row's title says who asks. Otherwise the server's own line, "@nico wants to talk to
            // fee-ledger", or the same made here without one.
            let line = request.place.map { "Wants to talk to \($0.baseName) in \($0.harness.appName)" }
                ?? wire.content
                ?? (isRequest ? "@\(handle) wants to talk to \(session)"
                              : "@\(handle) declined your request to talk to \(session)")
            self.init(id: wire.id, sender: .person(sender.account?.displayName ?? sender.name), roomID: wire.roomId,
                      roomName: wire.roomName, server: .accountGlobal, at: at, message: line,
                      readOnServer: isRequest ? nil : wire.read,
                      conversationRequest: isRequest ? request : nil,
                      isDeclineNotice: !isRequest)
            return
        }
        if wire.kind == "invitation" {
            guard let invitation = wire.invitation, invitation.status != "declined" else { return nil }
            self.init(id: wire.id, sender: .person(invitation.from.displayName), roomID: wire.roomId,
                      roomName: wire.roomName, server: .accountGlobal, at: at, message: Self.invitationLine(for: wire.roomName),
                      invitationID: invitation.id, isOpen: invitation.status == "pending")
            return
        }
        guard let sender = wire.sender, let content = wire.content else { return nil }
        let from: Sender
        if sender.kind == "agent" {
            if sender.account?.id == viewer.id {
                from = .ownSession(agentID: sender.agentId ?? "", name: sender.name)
            } else {
                from = .session(owner: sender.account.map { Self.firstName(of: $0.displayName) }, name: sender.name)
            }
        } else {
            from = .person(sender.account?.displayName ?? sender.name)
        }
        self.init(id: wire.id, sender: from, roomID: wire.roomId, roomName: wire.roomName, server: .accountGlobal,
                  at: at, message: Self.line(for: content, viewer: viewer),
                  senderAgentID: sender.kind == "agent" ? sender.agentId : nil, readOnServer: wire.read,
                  messageID: wire.id.hasPrefix(Self.messagePrefix)
                      ? String(wire.id.dropFirst(Self.messagePrefix.count)) : nil)
    }

    /// The prefix of a message item's ID on the account (`store/social.rs`, `message.{message_id}`).
    static let messagePrefix = "message."
    static let conversationRequestKind = "conversation_request"
    static let conversationDeclinedKind = "conversation_declined"

    /// Whether the server keeps read and done for the item with this ID: a message, and a conversation's decline
    /// notice (`conversation_declined.<room id>`).
    static func serverKeepsMarks(of id: String) -> Bool {
        id.hasPrefix(messagePrefix) || id.hasPrefix(conversationDeclinedKind + ".")
    }

    /// The Inbox's order: what waits for an answer first, open invitations and conversation requests, newest first, then
    /// every other item, newest first.
    static func ordered(_ items: [InboxItem]) -> [InboxItem] {
        items.sorted { lhs, rhs in
            if lhs.awaitsAnswer != rhs.awaitsAnswer { return lhs.awaitsAnswer }
            if lhs.at != rhs.at { return lhs.at > rhs.at }
            return lhs.id < rhs.id
        }
    }

    /// A message's line: the sidebar's preview of it, with a leading mention of the person removed and what follows
    /// capitalised ("@chad merged. Can you…" reads "Merged. Can you…"). Other mentions stay.
    static func line(for content: String, viewer: SocialAccount) -> String {
        let preview = MessagePreview.line(for: content)
        guard preview.hasPrefix("@"), let space = preview.firstIndex(where: \.isWhitespace) else { return preview }
        let token = preview[preview.index(after: preview.startIndex)..<space]
            .trimmingCharacters(in: CharacterSet(charactersIn: ",:;"))
            .lowercased()
        let names = [viewer.handle, firstName(of: viewer.displayName), viewer.displayName].map { $0.lowercased() }
        guard names.contains(token) else { return preview }
        let rest = preview[space...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? preview : rest.prefix(1).uppercased() + rest.dropFirst()
    }

    /// A person's first name, from their display name.
    static func firstName(of displayName: String) -> String {
        displayName.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? displayName
    }
}

/// The person's Inbox: the server's items and the community rooms' mentions, polled with the friends every 30
/// seconds, which item is selected, which the person has read and marked done, and the last Done to undo.
///
/// A server that keeps read and done holds them for its own items (`InboxItem.readOnServer`). Everything else keeps
/// its marks on this Mac, for each account: community mentions, invitations, and every item when the server is older
/// than read and done.
///
/// For the server's items each mark is the person's latest choice, kept on this Mac until the server confirms that
/// state: a request for it succeeds, or a whole list shows the item in that state while no request for it is out. A
/// choice made later replaces it. So a failed or interrupted request keeps the choice for the next try, a list from
/// before a request's answer can't overturn it, and a choice the server already held never goes again. The read marks
/// this Mac kept before the server could hold them move to it the same way.
@MainActor
final class InboxStore: ObservableObject {
    /// How many of a community room's newest messages are read for mentions when the room has moved on.
    static let communityDepth = 50

    /// Every item the list shows, in the Inbox's order: what the last poll found, less what is done.
    @Published private(set) var items: [InboxItem] = []
    /// False until the first poll answers, while the page draws only its header.
    @Published private(set) var isLoaded = false
    /// Items read on this Mac: an item the server keeps nothing for, and the server's items until it confirms them.
    @Published private(set) var readIDs: Set<String> = []
    /// Items done on this Mac, the same way.
    @Published private(set) var doneIDs: Set<String> = []
    /// The server's items marked unread on this Mac, until the server confirms them.
    @Published private(set) var unreadIDs: Set<String> = []
    /// The server's items Undo brought back, until the server answers that they are no longer done.
    @Published private(set) var undoneIDs: Set<String> = []
    /// The item the Inbox's right side shows.
    @Published private(set) var selectedID: String?
    /// What the last Done, E or Clear all took out of the list, which Undo brings back, until `undoLifetime` has passed
    /// or the next Done replaces it.
    @Published private(set) var lastDone: DoneItems?
    /// How long Undo is offered after a Done, in seconds.
    var undoLifetime: TimeInterval = 8
    /// How many times the selection has changed, so work queued for one selection can tell a newer one replaced it.
    private(set) var selectionCount = 0
    /// Called when the selection changes, after it has.
    var onSelectionChanged: (() -> Void)?
    /// The account's API for read and done, which the workspace sets. It throws while another account, or none, is
    /// signed in.
    var api: (() throws -> SocialAPI)?

    /// Where the read and done marks are kept: the workspace's defaults, which also hold the app's settings.
    let defaults: UserDefaults
    private(set) var account: SocialAccount?
    private var scope: String?
    private var generation = 0
    private var invitations: [String: SocialRoomInvitation] = [:]
    /// Each community room's mentions of the person, by the room's activity when they were read.
    private var communityMentions: [String: (activity: String, items: [InboxItem])] = [:]
    /// What the last poll found, done items included.
    private var found: [InboxItem] = []
    /// Whether the server answered 404 to read or done, as one older than them does. Its marks then stay on this Mac.
    private(set) var serverLacksMarks = false
    /// How many read or done requests the server has answered. A poll that crosses an answer asks again, since its
    /// list may be from before the change.
    private var marksAnswered = 0
    /// The requests handing the server its marks, and whether another pass is wanted when they end.
    private var syncing: Task<Void, Never>?
    private var syncsAgain = false
    /// The items of the request the server is answering now. A list can't confirm their state, since the request may
    /// still change it.
    private var inFlight: Set<String> = []
    /// The items Undo brought back on screen while `undoneIDs` waits for the server: they show, whatever a poll lists.
    private var restored: [String: InboxItem] = [:]
    private var doneCount = 0
    private var undoExpiry: Task<Void, Never>?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    nonisolated static func readStateKey(accountScope: String) -> String { "CowchatMac.inbox.read.v1." + accountScope }
    nonisolated static func doneStateKey(accountScope: String) -> String { "CowchatMac.inbox.done.v1." + accountScope }
    nonisolated static func unreadStateKey(accountScope: String) -> String {
        "CowchatMac.inbox.unread.v1." + accountScope
    }
    nonisolated static func undoneStateKey(accountScope: String) -> String {
        "CowchatMac.inbox.undone.v1." + accountScope
    }

    /// Starts over for the account signed in, with the marks this Mac kept for its Inbox before.
    func use(account: SocialAccount?, scope: String?) {
        guard account?.id != self.account?.id || scope != self.scope else { return }
        generation += 1
        self.account = account
        self.scope = scope
        items = []
        found = []
        isLoaded = false
        invitations = [:]
        communityMentions = [:]
        invitationSeenAt = [:]
        serverLacksMarks = false
        syncing = nil
        syncsAgain = false
        inFlight = []
        restored = [:]
        forgetDone()
        func kept(_ key: (String) -> String) -> Set<String> {
            scope.flatMap { defaults.array(forKey: key($0)) as? [String] }.map(Set.init) ?? []
        }
        readIDs = kept(Self.readStateKey)
        doneIDs = kept(Self.doneStateKey)
        unreadIDs = kept(Self.unreadStateKey)
        undoneIDs = kept(Self.undoneStateKey)
        select(nil)
    }

    // MARK: Selection

    /// The selected item, while the list holds it.
    var selected: InboxItem? { selectedID.flatMap { id in items.first { $0.id == id } } }

    func select(_ item: InboxItem?) {
        guard item?.id != selectedID else { return }
        selectedID = item?.id
        selectionCount += 1
        onSelectionChanged?()
    }

    /// The item `offset` places from the selected one, or the first item when none is selected and `offset` moves
    /// down, as the list's arrow keys move.
    func item(movingBy offset: Int) -> InboxItem? {
        guard let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) else {
            return offset > 0 ? items.first : nil
        }
        let target = index + offset
        return items.indices.contains(target) ? items[target] : nil
    }

    // MARK: Read and done

    /// Whether an item shows and counts as unread. An open invitation or a conversation request always does until it is
    /// answered, whatever read mark this Mac holds for it.
    func isUnread(_ item: InboxItem) -> Bool {
        if item.awaitsAnswer || unreadIDs.contains(item.id) { return true }
        return !readIDs.contains(item.id) && item.readOnServer != true
    }

    /// Every unread item that is not done, open invitations included, which the sidebar and the Dock show.
    var unreadCount: Int { items.filter(isUnread).count }

    /// Whether Clear all has anything to do: an item that doesn't wait for an answer.
    var hasClearable: Bool { items.contains { !$0.awaitsAnswer } }

    func markRead(_ item: InboxItem) { markRead([item]) }

    /// Marks an item unread: the read mark goes, and for one of the server's items the choice is kept until the server
    /// confirms it, or for good while the server lacks the mark routes.
    func markUnread(_ item: InboxItem) {
        setRead(readIDs.subtracting([item.id]))
        guard item.readOnServer != nil else { return }
        setUnread(unreadIDs.union([item.id]))
        syncMarks()
    }

    private func markRead(_ targets: [InboxItem]) {
        setUnread(unreadIDs.subtracting(targets.map(\.id)))
        setRead(readIDs.union(targets.map(\.id)))
        if targets.contains(where: { $0.readOnServer != nil }) { syncMarks() }
    }

    /// Marks messages done, which takes them out of the list, and offers Undo for them in place of the last Done. An
    /// open invitation or a conversation request has no Done; it waits for an answer.
    func markDone(_ targets: [InboxItem]) {
        let ids = Set(targets.filter { !$0.awaitsAnswer }.map(\.id))
        guard !ids.isEmpty else { return }
        offerUndo(items.filter { ids.contains($0.id) })
        setUnread(unreadIDs.subtracting(ids))
        setUndone(undoneIDs.subtracting(ids))
        for id in ids { restored[id] = nil }
        setDone(doneIDs.union(ids))
        if targets.contains(where: { ids.contains($0.id) && $0.readOnServer != nil }) { syncMarks() }
    }

    /// Items one Done, E or Clear all took out of the list, as they were, and which of them were unread.
    struct DoneItems: Equatable {
        let id: Int
        let items: [InboxItem]
        let unread: Set<String>
    }

    private func offerUndo(_ done: [InboxItem]) {
        guard !done.isEmpty else { return }
        doneCount += 1
        let batch = DoneItems(id: doneCount, items: done, unread: Set(done.filter(isUnread).map(\.id)))
        lastDone = batch
        undoExpiry?.cancel()
        let lifetime = undoLifetime
        undoExpiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000))
            guard !Task.isCancelled, let self, self.lastDone?.id == batch.id else { return }
            self.forgetDone()
        }
    }

    /// Stops offering Undo.
    private func forgetDone() {
        undoExpiry?.cancel()
        undoExpiry = nil
        lastDone = nil
    }

    /// Undo: the last Done's items come back to the list with the read state they had. Each of the server's items is
    /// asked to come back with `done: false`, which the server ignores for a row that isn't done, since its Done may
    /// have reached the server though the answer was lost. The request is kept on this Mac, per account, until the
    /// server answers. Only while the server lacks the mark routes, which no Done reached, is it undone on this Mac
    /// alone, as a community item's done always is.
    func undoDone() {
        guard let batch = lastDone else { return }
        forgetDone()
        let ids = Set(batch.items.map(\.id))
        let server = batch.items.filter { $0.readOnServer != nil && !serverLacksMarks }
        for item in server { restored[item.id] = item }
        for item in batch.items where !found.contains(where: { $0.id == item.id }) { found.append(item) }
        setUndone(undoneIDs.union(server.map(\.id)))
        setDone(doneIDs.subtracting(ids))
        show()
        markRead(batch.items.filter { !batch.unread.contains($0.id) })
        for item in batch.items where batch.unread.contains(item.id) && !isUnread(item) { markUnread(item) }
        if !server.isEmpty { syncMarks() }
    }

    /// The item to select once `targets` are done, when the selected one is among them: the item after it that stays,
    /// or the one before it at the end. Nil when the selection stays as it is or nothing is left.
    func selection(afterDone targets: [InboxItem]) -> InboxItem? {
        let ids = Set(targets.filter { !$0.awaitsAnswer }.map(\.id))
        guard let selectedID, ids.contains(selectedID),
              let index = items.firstIndex(where: { $0.id == selectedID }) else { return nil }
        return items[(index + 1)...].first { !ids.contains($0.id) } ?? items[..<index].last { !ids.contains($0.id) }
    }

    private func setRead(_ ids: Set<String>) {
        guard ids != readIDs else { return }
        readIDs = ids
        if let scope { defaults.set(ids.sorted(), forKey: Self.readStateKey(accountScope: scope)) }
    }

    private func setDone(_ ids: Set<String>) {
        guard ids != doneIDs else { return }
        doneIDs = ids
        if let scope { defaults.set(ids.sorted(), forKey: Self.doneStateKey(accountScope: scope)) }
        show()
    }

    private func setUnread(_ ids: Set<String>) {
        guard ids != unreadIDs else { return }
        unreadIDs = ids
        if let scope { defaults.set(ids.sorted(), forKey: Self.unreadStateKey(accountScope: scope)) }
    }

    private func setUndone(_ ids: Set<String>) {
        guard ids != undoneIDs else { return }
        undoneIDs = ids
        if let scope { defaults.set(ids.sorted(), forKey: Self.undoneStateKey(accountScope: scope)) }
    }

    /// The list from what the last poll found, less what is done. A selected item that leaves the list is no longer
    /// selected.
    private func show() {
        let shown = InboxItem.ordered(found.filter { !doneIDs.contains($0.id) })
        if shown != items { items = shown }
        if let selectedID, !items.contains(where: { $0.id == selectedID }) { select(nil) }
    }

    /// Hands the server the marks it should hold and doesn't yet: Undo's first, then done, read and unread, 100 IDs a
    /// request. Each request takes the marks as they are when it goes, so one the person changed meanwhile goes as they
    /// left it. A request that succeeds confirms its marks, whichever IDs it changed. A failed request keeps its marks
    /// and the rest for the next poll, and a 404 keeps every mark on this Mac from then on.
    func syncMarks() {
        guard syncing == nil else {
            syncsAgain = true
            return
        }
        let ticket = generation
        syncing = Task { [weak self] in
            while let self, ticket == self.generation {
                self.syncsAgain = false
                await self.sendMarks()
                guard self.syncsAgain else { break }
            }
            if let self, ticket == self.generation { self.syncing = nil }
        }
    }

    /// Waits for the marks being handed to the server.
    func marksSettled() async {
        while let syncing { await syncing.value }
    }

    /// A mark the server holds for its items: `inbox/done` with `done` true or false, and `inbox/read` with `read`.
    private enum Mark: CaseIterable {
        case undone, done, read, unread

        var path: String { self == .undone || self == .done ? "done" : "read" }
        var field: (name: String, value: Bool)? {
            switch self {
            case .undone: return ("done", false)
            case .done: return nil
            case .read: return ("read", true)
            case .unread: return ("read", false)
            }
        }
    }

    private func sendMarks() async {
        guard !serverLacksMarks, let api = try? api?() else { return }
        let ticket = generation
        for mark in Mark.allCases {
            var sent: Set<String> = []
            while true {
                let batch = Array(waiting(mark).filter { !sent.contains($0) }.prefix(InboxMarkReply.batch))
                guard !batch.isEmpty else { break }
                sent.formUnion(batch)
                var body: [String: Any] = ["ids": batch]
                if let field = mark.field { body[field.name] = field.value }
                inFlight = Set(batch)
                let reply: Result<InboxMarkReply, Error>
                do {
                    reply = .success(try await api.social(["inbox", mark.path], method: "POST", body: body))
                } catch {
                    reply = .failure(error)
                }
                guard ticket == generation else { return }
                inFlight = []
                switch reply {
                case .success:
                    marksAnswered += 1
                    settle(mark, batch: batch)
                case let .failure(error):
                    if SocialAPI.httpStatus(of: error) == 404 { serverLacksMarks = true }
                    return
                }
            }
        }
    }

    /// The marks the server should hold and doesn't: Undo's for every item it waits on, which the server no longer
    /// lists, and the others for the items it last listed whose state differs from the person's choice.
    private func waiting(_ mark: Mark) -> [String] {
        let rows = found.filter { $0.readOnServer != nil }
        switch mark {
        case .undone: return undoneIDs.sorted()
        case .done: return rows.map(\.id).filter(doneIDs.contains)
        case .read: return rows.filter { $0.readOnServer == false }.map(\.id).filter(readIDs.contains)
        case .unread: return rows.filter { $0.readOnServer == true }.map(\.id).filter(unreadIDs.contains)
        }
    }

    /// Takes a successful answer to a request for `batch`. The server now holds what it asked for each of the person's
    /// rows, whether the request changed it or found it so, and IDs of no row need nothing more, so each mark in the
    /// batch that is still the person's choice leaves this Mac and the items show the server's state. A choice made
    /// while the request ran stays, for the next request.
    private func settle(_ mark: Mark, batch: [String]) {
        let ids = Set(batch)
        switch mark {
        case .undone:
            setUndone(undoneIDs.subtracting(ids))
            for id in ids { restored[id] = nil }
        case .done:
            let confirmed = ids.intersection(doneIDs)
            found.removeAll { confirmed.contains($0.id) }
            setDone(doneIDs.subtracting(confirmed))
            show()
        case .read, .unread:
            for index in found.indices where ids.contains(found[index].id) { found[index].readOnServer = mark == .read }
            if mark == .read { setRead(readIDs.subtracting(ids)) } else { setUnread(unreadIDs.subtracting(ids)) }
            show()
        }
    }

    /// Drops the marks a whole list from a server that keeps read and done confirms: a read of an item it lists as read,
    /// an unread of one it lists as unread, and a read, unread or done of one it no longer lists, which is done or out
    /// of reach. An item whose request is out, or whose Undo waits, is left alone, since the list may be older than its
    /// change. `listed` is the list's own items, without the ones Undo is bringing back.
    private func dropSettledMarks(listed: [String: InboxItem], complete: Bool) {
        guard complete, !serverLacksMarks, listed.values.contains(where: { $0.readOnServer != nil }) else { return }
        func confirms(_ id: String, read: Bool?) -> Bool {
            guard InboxItem.serverKeepsMarks(of: id), !inFlight.contains(id), !undoneIDs.contains(id) else { return false }
            guard let item = listed[id] else { return true }
            return read.map { item.readOnServer == $0 } ?? false
        }
        setRead(readIDs.filter { !confirms($0, read: true) })
        setUnread(unreadIDs.filter { !confirms($0, read: false) })
        setDone(doneIDs.filter { !confirms($0, read: nil) })
    }

    /// The invitation an item stands for, as the server last sent it.
    func invitation(for item: InboxItem) -> SocialRoomInvitation? {
        item.invitationID.flatMap { invitations[$0] }
    }

    // MARK: Polling

    /// Takes a poll's items. An invitation answered since the last poll is read, and one declined leaves the Inbox.
    /// `complete` says the poll read the server's whole list, which is when it can say which marks it holds.
    func receive(_ fresh: [InboxItem], invitations: [SocialRoomInvitation] = [], complete: Bool = true) {
        let answered = items.filter(\.isOpenInvitation).map(\.id).filter { id in
            fresh.contains { $0.id == id && $0.isInvitation && !$0.isOpenInvitation }
        }
        var seen: Set<String> = []
        found = fresh.filter { seen.insert($0.id).inserted }
        let listed = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Items Undo brought back stay until the server says they are no longer done, which a poll may not know yet.
        found += restored.values.filter { seen.insert($0.id).inserted }
        self.invitations = Dictionary(invitations.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        dropSettledMarks(listed: listed, complete: complete)
        show()
        isLoaded = true
        if !answered.isEmpty { setRead(readIDs.union(answered)) }
        syncMarks()
    }

    /// Takes an item out at once, as declining its invitation does, before the next poll confirms it.
    func remove(_ item: InboxItem) {
        found.removeAll { $0.id == item.id }
        show()
    }

    /// Asks the server for the account's items, page by page, and reads the community rooms that moved on for mentions
    /// of the person. `people` names the people a community message's sender may be, and `owner` says whose a
    /// community room's session is. A list that crossed an answer to read or done, while it was asked for or while the
    /// community rooms were read after it, is asked for again, three times at most, and a list still older than an
    /// answer is dropped, so a done item doesn't come back until the next poll. A server older than the Inbox answers
    /// 404: the Inbox then shows the open invitations the friends' poll loaded, with the community mentions. Any other
    /// failure leaves the Inbox as it was.
    func refresh(social: SocialStore, community: ChatStore?, people: [SocialAccount],
                 owner: @escaping (LiveSession) -> SocialAccount?) async {
        guard let account, social.savedSession?.account.id == account.id else { return }
        let ticket = generation
        var wire: [InboxWireItem] = []
        var complete = false
        var olderServer = false
        var mentions: [InboxItem] = []
        var current = false
        do {
            for _ in 0..<3 {
                let answered = marksAnswered
                (wire, complete) = try await list(social.readingAPI())
                guard ticket == generation else { return }
                guard answered == marksAnswered else { continue }
                mentions = await self.mentions(in: community, viewer: account, people: people, owner: owner,
                                               ticket: ticket)
                guard ticket == generation else { return }
                // Nothing is awaited from here to the list's use, so no answer can land between.
                if answered == marksAnswered {
                    current = true
                    break
                }
            }
        } catch let error where SocialAPI.httpStatus(of: error) == 404 {
            guard ticket == generation else { return }
            olderServer = true
            mentions = await self.mentions(in: community, viewer: account, people: people, owner: owner, ticket: ticket)
            guard ticket == generation else { return }
        } catch {
            return
        }
        guard olderServer || current else { return }
        if olderServer {
            let open = social.invitations.filter { $0.status == "pending" && $0.to.id == account.id }
            receive(open.map(invitationItem) + mentions, invitations: open, complete: false)
        } else {
            receive(wire.compactMap { InboxItem(wire: $0, viewer: account) } + mentions,
                    invitations: wire.compactMap(\.invitation), complete: complete)
        }
    }

    /// The server's whole list, 50 pages at most, and whether that was all of it.
    private func list(_ api: SocialAPI) async throws -> (items: [InboxWireItem], complete: Bool) {
        var wire: [InboxWireItem] = []
        var cursor = ""
        for _ in 0..<50 {
            let reply: InboxReply = try await api.social(["inbox"], query: [URLQueryItem(name: "cursor", value: cursor)])
            wire += reply.items
            guard let next = reply.nextCursor, !next.isEmpty, next != cursor else { return (wire, true) }
            cursor = next
        }
        return (wire, false)
    }

    /// An open invitation as a server without the Inbox lists it, dated when it was sent, or when this Mac first saw
    /// it when its time can't be read.
    private func invitationItem(_ invitation: SocialRoomInvitation) -> InboxItem {
        let id = "invitation.\(invitation.id)"
        let at = invitation.createdAt.flatMap(Self.sentAt) ?? invitationSeenAt[id] ?? Date()
        invitationSeenAt[id] = at
        return InboxItem(id: id, sender: .person(invitation.from.displayName), roomID: invitation.roomId,
                         roomName: invitation.roomName, server: .accountGlobal, at: at,
                         message: InboxItem.invitationLine(for: invitation.roomName),
                         invitationID: invitation.id, isOpen: true)
    }

    private var invitationSeenAt: [String: Date] = [:]

    /// A time as the server writes one: RFC 3339, or SQLite's "2026-12-05 10:00:00" in UTC.
    nonisolated static func sentAt(_ text: String) -> Date? {
        if let date = text.cowchatDate { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)
    }

    /// The person's mentions in the community rooms the API key reaches, which the account's Inbox endpoint can't see
    /// (Chad's plan, task 5). A room is read again only when its activity has moved on.
    private func mentions(in store: ChatStore?, viewer: SocialAccount, people: [SocialAccount],
                          owner: (LiveSession) -> SocialAccount?, ticket: Int) async -> [InboxItem] {
        guard let store, store.connectionStatus.isConnected else {
            return communityMentions.values.flatMap(\.items)
        }
        var found: [InboxItem] = []
        var listed: Set<String> = []
        for room in store.rooms where !room.encrypted {
            listed.insert(room.id)
            let activity = room.lastActivity ?? room.createdAt
            if let known = communityMentions[room.id], known.activity == activity {
                found += known.items
                continue
            }
            guard let messages = try? await store.recentMessages(in: room.id, limit: Self.communityDepth) else {
                found += communityMentions[room.id]?.items ?? []
                continue
            }
            guard ticket == generation else { return [] }
            let mentioning = messages.filter {
                Self.mentions(viewer, in: $0) && $0.agentID != store.agentID && !$0.isThinking
            }
            var agents: [AgentPresence] = []
            if mentioning.contains(where: { $0.metadata.senderKind == .agent }) {
                agents = (try? await store.agents(in: room.id)) ?? []
                guard ticket == generation else { return [] }
            }
            let items = mentioning.compactMap { message -> InboxItem? in
                guard let at = message.timestamp.cowchatDate else { return nil }
                return InboxItem(id: "community.\(room.id).\(message.id)",
                                 sender: Self.communitySender(of: message, agents: agents, people: people,
                                                              viewer: viewer, owner: owner),
                                 roomID: room.id, roomName: room.name, server: .global, at: at,
                                 message: InboxItem.line(for: message.content, viewer: viewer), messageID: message.id)
            }
            communityMentions[room.id] = (activity, items)
            found += items
        }
        communityMentions = communityMentions.filter { listed.contains($0.key) }
        return found
    }

    /// Whether a message's mentions name the person, by account ID or as `account:<id>`, the form account rooms use.
    nonisolated static func mentions(_ viewer: SocialAccount, in message: ChatMessage) -> Bool {
        message.metadata.mentions.contains(viewer.id) || message.metadata.mentions.contains("account:\(viewer.id)")
    }

    /// Who wrote a community room's message. On the API key's connection a person's messages carry their first name and
    /// a session's carry its name alone, so a person is found among `people`, and a session's person from its folder
    /// and branch.
    nonisolated static func communitySender(of message: ChatMessage, agents: [AgentPresence], people: [SocialAccount],
                                            viewer: SocialAccount,
                                            owner: (LiveSession) -> SocialAccount?) -> InboxItem.Sender {
        if message.metadata.senderKind == .agent {
            let session = agents.first { $0.agentID == message.agentID }.flatMap(Self.session(of:))
            guard let person = session.flatMap(owner) else { return .session(owner: nil, name: message.agentName) }
            if person.id == viewer.id { return .ownSession(agentID: message.agentID, name: message.agentName) }
            return .session(owner: InboxItem.firstName(of: person.displayName), name: message.agentName)
        }
        let name = message.agentName.lowercased()
        let person = people.first {
            $0.handle.lowercased() == name || $0.displayName.lowercased() == name
                || InboxItem.firstName(of: $0.displayName).lowercased() == name
        }
        return .person(person?.displayName ?? message.agentName)
    }

    /// A community room's agent as a session, from the `harness:`, `folder:` and `branch:` its hook registers, or nil
    /// for an agent that is not a session. The API key's connection carries no account, so the folder and branch are
    /// what say whose session it is.
    nonisolated static func session(of agent: AgentPresence) -> LiveSession? {
        var fields: [String: String] = [:]
        for capability in agent.capabilities {
            guard let colon = capability.firstIndex(of: ":") else { continue }
            let key = String(capability[..<colon])
            if fields[key] == nil { fields[key] = String(capability[capability.index(after: colon)...]) }
        }
        guard let harness = fields["harness"].flatMap(LiveSession.Harness.init(rawValue:)),
              let folder = fields["folder"], !folder.isEmpty else { return nil }
        return LiveSession(id: agent.agentID, harness: harness, folder: folder, branch: fields["branch"] ?? "",
                           state: LiveSession.State(presence: agent.status),
                           startedAt: agent.connectedAt?.cowchatDate ?? .distantPast)
    }
}
