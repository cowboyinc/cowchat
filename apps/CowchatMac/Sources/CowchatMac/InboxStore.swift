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

    var isInvitation: Bool { invitationID != nil }
    var isOpenInvitation: Bool { isInvitation && isOpen }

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
        guard server == .accountGlobal, let senderAgentID,
              rooms.first(where: { $0.roomId == roomID })?.session?.agentId == senderAgentID else { return roomName }
        return ""
    }
}

extension InboxItem {
    // copy:
    static let invitationLine = "Invited you to join."

    /// An item from the server, or nil for one this app does not show, such as a declined invitation.
    init?(wire: InboxWireItem, viewer: SocialAccount) {
        guard let at = wire.at.cowchatDate else { return nil }
        if wire.kind == "invitation" {
            guard let invitation = wire.invitation, invitation.status != "declined" else { return nil }
            self.init(id: wire.id, sender: .person(invitation.from.displayName), roomID: wire.roomId,
                      roomName: wire.roomName, server: .accountGlobal, at: at, message: Self.invitationLine,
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
                  senderAgentID: sender.kind == "agent" ? sender.agentId : nil, readOnServer: wire.read)
    }

    /// The Inbox's order: open invitations first, newest first, then every other item, newest first.
    static func ordered(_ items: [InboxItem]) -> [InboxItem] {
        items.sorted { lhs, rhs in
            if lhs.isOpenInvitation != rhs.isOpenInvitation { return lhs.isOpenInvitation }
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
/// than read and done. A mark the server should hold waits on this Mac until the server answers with it, so a failed or
/// interrupted request keeps it for the next try, and the read marks this Mac kept before the server could hold them
/// move to it the same way.
@MainActor
final class InboxStore: ObservableObject {
    /// How many of a community room's newest messages are read for mentions when the room has moved on.
    static let communityDepth = 50

    /// Every item the list shows, in the Inbox's order: what the last poll found, less what is done.
    @Published private(set) var items: [InboxItem] = []
    /// False until the first poll answers, while the page draws only its header.
    @Published private(set) var isLoaded = false
    /// Items read on this Mac that the server doesn't hold as read.
    @Published private(set) var readIDs: Set<String> = []
    /// Items done on this Mac that the server doesn't hold as done.
    @Published private(set) var doneIDs: Set<String> = []
    /// The server's items marked unread here that it still holds as read. Not kept: a mark lost to a quit shows as the
    /// server holds it.
    @Published private(set) var unreadIDs: Set<String> = []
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
    /// The read or unread request the server is answering now: each of its items with the state it asks for. A mark
    /// made meanwhile is judged against that state, which the server will hold once it answers, so the person's last
    /// choice is sent after it.
    private var readsInFlight: [String: Bool] = [:]
    /// The done request the server is answering now.
    private var donesInFlight: Set<String> = []
    /// The server's items Undo brought back while the server holds them done, or is being asked to: they show, whatever
    /// a poll lists, until the server answers that they are no longer done.
    private var restored: [String: InboxItem] = [:]
    private var doneCount = 0
    private var undoExpiry: Task<Void, Never>?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    nonisolated static func readStateKey(accountScope: String) -> String { "CowchatMac.inbox.read.v1." + accountScope }
    nonisolated static func doneStateKey(accountScope: String) -> String { "CowchatMac.inbox.done.v1." + accountScope }

    /// Starts over for the account signed in, with what this Mac read and marked done of its Inbox before.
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
        unreadIDs = []
        syncing = nil
        syncsAgain = false
        readsInFlight = [:]
        donesInFlight = []
        restored = [:]
        forgetDone()
        readIDs = scope.flatMap { defaults.array(forKey: Self.readStateKey(accountScope: $0)) as? [String] }
            .map(Set.init) ?? []
        doneIDs = scope.flatMap { defaults.array(forKey: Self.doneStateKey(accountScope: $0)) as? [String] }
            .map(Set.init) ?? []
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

    /// Whether an item shows and counts as unread. An open invitation always does until it is answered, whatever read
    /// mark this Mac holds for it.
    func isUnread(_ item: InboxItem) -> Bool {
        if item.isOpenInvitation || unreadIDs.contains(item.id) { return true }
        return !readIDs.contains(item.id) && item.readOnServer != true
    }

    /// Every unread item that is not done, open invitations included, which the sidebar and the Dock show.
    var unreadCount: Int { items.filter(isUnread).count }

    /// Whether Clear all has anything to do: an item that is not an open invitation, which waits for an answer.
    var hasClearable: Bool { items.contains { !$0.isOpenInvitation } }

    func markRead(_ item: InboxItem) { markRead([item]) }

    func markUnread(_ item: InboxItem) {
        setRead(readIDs.subtracting([item.id]))
        guard serverHoldsRead(item) == true, !serverLacksMarks else { return }
        unreadIDs.insert(item.id)
        syncMarks()
    }

    private func markRead(_ targets: [InboxItem]) {
        let ids = Set(targets.map(\.id))
        unreadIDs.subtract(ids)
        setRead(readIDs.union(targets.filter { serverHoldsRead($0) != true }.map(\.id)))
        if targets.contains(where: { $0.readOnServer != nil }) { syncMarks() }
    }

    /// Whether the server holds an item as read once the request it is answering now ends: that request's state for
    /// the item, or else the state it last gave. Nil for an item it keeps nothing for.
    private func serverHoldsRead(_ item: InboxItem) -> Bool? {
        guard let held = found.first(where: { $0.id == item.id })?.readOnServer ?? item.readOnServer else { return nil }
        return readsInFlight[item.id] ?? held
    }

    /// Marks messages done, which takes them out of the list, and offers Undo for them in place of the last Done. An
    /// open invitation has no Done; it waits for an answer.
    func markDone(_ targets: [InboxItem]) {
        let ids = Set(targets.filter { !$0.isOpenInvitation }.map(\.id))
        guard !ids.isEmpty else { return }
        offerUndo(items.filter { ids.contains($0.id) })
        unreadIDs.subtract(ids)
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

    /// Undo: the last Done's items come back to the list with the read state they had. One the server holds done, or
    /// is being asked to hold done, is asked to bring it back; anything else is undone on this Mac, as a community
    /// item's done always is.
    func undoDone() {
        guard let batch = lastDone else { return }
        forgetDone()
        let ids = Set(batch.items.map(\.id))
        for item in batch.items {
            if item.readOnServer != nil, !serverLacksMarks,
               !doneIDs.contains(item.id) || donesInFlight.contains(item.id) {
                restored[item.id] = item
            }
            if !found.contains(where: { $0.id == item.id }) { found.append(item) }
        }
        setDone(doneIDs.subtracting(ids))
        show()
        markRead(batch.items.filter { !batch.unread.contains($0.id) })
        for item in batch.items where batch.unread.contains(item.id) && !isUnread(item) { markUnread(item) }
        if !restored.isEmpty { syncMarks() }
    }

    /// The item to select once `targets` are done, when the selected one is among them: the item after it that stays,
    /// or the one before it at the end. Nil when the selection stays as it is or nothing is left.
    func selection(afterDone targets: [InboxItem]) -> InboxItem? {
        let ids = Set(targets.filter { !$0.isOpenInvitation }.map(\.id))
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

    /// The list from what the last poll found, less what is done. A selected item that leaves the list is no longer
    /// selected.
    private func show() {
        let shown = InboxItem.ordered(found.filter { !doneIDs.contains($0.id) })
        if shown != items { items = shown }
        if let selectedID, !items.contains(where: { $0.id == selectedID }) { select(nil) }
    }

    /// Hands the server the marks it should hold and doesn't yet, for the items it last listed: Undo's first, then
    /// done, read and unread, 100 IDs a request. Each request takes the marks as they are when it goes, so one the
    /// person changed meanwhile goes as they left it. Each mark goes once the server answers with it. A failed request
    /// keeps its marks and the rest for the next poll, and a 404 keeps every mark on this Mac from then on.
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
                switch mark {
                case .read, .unread: for id in batch { readsInFlight[id] = mark == .read }
                case .done: donesInFlight.formUnion(batch)
                case .undone: break
                }
                let reply: Result<InboxMarkReply, Error>
                do {
                    reply = .success(try await api.social(["inbox", mark.path], method: "POST", body: body))
                } catch {
                    reply = .failure(error)
                }
                guard ticket == generation else { return }
                for id in batch { readsInFlight[id] = nil }
                donesInFlight.subtract(batch)
                switch reply {
                case let .success(answer):
                    marksAnswered += 1
                    settle(mark, batch: batch, changed: Set(answer.ids))
                case let .failure(error):
                    if SocialAPI.httpStatus(of: error) == 404 { serverLacksMarks = true }
                    return
                }
            }
        }
    }

    /// The marks the server should hold and doesn't, for the items it last listed and the items Undo brought back.
    private func waiting(_ mark: Mark) -> [String] {
        let rows = found.filter { $0.readOnServer != nil }
        switch mark {
        case .undone: return rows.map(\.id).filter { restored[$0] != nil }
        case .done: return rows.map(\.id).filter(doneIDs.contains)
        case .read: return rows.filter { $0.readOnServer == false }.map(\.id).filter(readIDs.contains)
        case .unread: return rows.filter { $0.readOnServer == true }.map(\.id).filter(unreadIDs.contains)
        }
    }

    /// Takes the server's answer to a request for `batch`: each mark it now holds leaves this Mac, and the items show its
    /// state. Every item of an Undo request is no longer done on the server, whether the request changed it or not.
    private func settle(_ mark: Mark, batch: [String], changed ids: Set<String>) {
        switch mark {
        case .undone:
            for id in batch { restored[id] = nil }
        case .done:
            guard !ids.isEmpty else { return }
            // An item Undo brought back while this request ran stays, and is brought back on the server next.
            found.removeAll { ids.contains($0.id) && restored[$0.id] == nil }
            setDone(doneIDs.subtracting(ids))
            show()
        case .read, .unread:
            guard !ids.isEmpty else { return }
            for index in found.indices where ids.contains(found[index].id) { found[index].readOnServer = mark == .read }
            if mark == .read { setRead(readIDs.subtracting(ids)) } else { unreadIDs.subtract(ids) }
            show()
        }
    }

    /// Drops marks the server needs no more, after a whole list from a server that keeps read and done: a read of an
    /// item it lists as read, and any mark of one of its items it no longer lists, which is done or out of reach.
    private func dropSettledMarks(complete: Bool) {
        guard complete, !serverLacksMarks, found.contains(where: { $0.readOnServer != nil }) else { return }
        let listed = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func settled(_ id: String) -> Bool {
            guard id.hasPrefix("message.") else { return false }
            guard let item = listed[id] else { return true }
            return item.readOnServer == true
        }
        setRead(readIDs.filter { !settled($0) })
        setDone(doneIDs.filter { !$0.hasPrefix("message.") || listed[$0] != nil })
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
        // Items Undo brought back stay until the server says they are no longer done, which a poll may not know yet.
        found += restored.values.filter { seen.insert($0.id).inserted }
        self.invitations = Dictionary(invitations.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        dropSettledMarks(complete: complete)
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
                         roomName: invitation.roomName, server: .accountGlobal, at: at, message: InboxItem.invitationLine,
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
                                 message: InboxItem.line(for: message.content, viewer: viewer))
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
