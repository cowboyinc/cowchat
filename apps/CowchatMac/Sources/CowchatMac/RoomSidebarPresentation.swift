import Foundation
import CowchatKit

enum RoomSidebarPresentation {
    /// The rooms a server's list shows before a search narrows it. The local
    /// lobby is an ordinary room in the This Mac list (Patrick removed the Lobby
    /// page, 2 November). A hosted server's lobby stays hidden.
    static func listedRooms(_ rooms: [Room], on server: WorkspaceStore.Server) -> [Room] {
        server == .local
            ? rooms
            : rooms.filter { $0.name.localizedCaseInsensitiveCompare("lobby") != .orderedSame }
    }

    static func filteredRooms(
        from rooms: [Room],
        query: String,
        matchingMessageRoomIDs: Set<String> = []
    ) -> [Room] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rooms }
        return rooms.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.description?.localizedCaseInsensitiveContains(query) ?? false)
                || matchingMessageRoomIDs.contains($0.id)
        }
    }

    /// Flat iMessage-style ordering by recency, with no special case for the
    /// lobby.
    static func sortedByRecency(_ rooms: [Room]) -> [Room] {
        rooms.sorted { lhs, rhs in
            let l = lhs.activityDate ?? .distantPast
            let r = rhs.activityDate ?? .distantPast
            if l != r { return l > r }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Sidebar working signal: presence is selected-room-only and unattributable
    /// per-room (presence_update has no room_id), so background rooms light up on
    /// thinking-message recency instead — see the spec's §4 validation notes.
    /// Tracked per agent (not per room) so one agent finishing a turn cannot
    /// clear the indicator while another agent in the same room is still
    /// composing.
    static func isWorking(thinkingByAgent: [String: Date]?, now: Date, window: TimeInterval = 120) -> Bool {
        guard let thinkingByAgent else { return false }
        return thinkingByAgent.values.contains { now.timeIntervalSince($0) < window }
    }

    /// Per-agent thinking tracking: a thinking message stamps that agent's entry;
    /// a non-thinking message clears ONLY that agent's entry (another agent may
    /// still be composing). Empty room maps are pruned so `isEmpty` stays a
    /// cheap "anything working?" check.
    static func updatedThinkingByAgent(
        _ current: [String: [String: Date]],
        message: ChatMessage,
        now: Date
    ) -> [String: [String: Date]] {
        var updated = current
        // Opportunistic prune: entries far past the working window would
        // otherwise linger forever (an agent that pulses once and vanishes),
        // pinning the sidebar's fast refresh cadence indefinitely.
        for (roomID, agents) in updated {
            let live = agents.filter { now.timeIntervalSince($0.value) < 600 }
            if live.isEmpty {
                updated.removeValue(forKey: roomID)
            } else if live.count != agents.count {
                updated[roomID] = live
            }
        }
        if message.isThinking {
            // Live working state is about when this client observed the pulse.
            // Agent clocks can be skewed far enough that the message timestamp
            // would otherwise make a just-received pulse look expired.
            updated[message.roomID, default: [:]][message.agentID] = now
        } else {
            updated[message.roomID]?.removeValue(forKey: message.agentID)
            if updated[message.roomID]?.isEmpty == true {
                updated.removeValue(forKey: message.roomID)
            }
        }
        return updated
    }
}

// MARK: The sidebar's list

/// The sidebar's filter, which the search field's filter button chooses (navigation round 2, section 3.4). It is not
/// kept across launches, so the app always starts on All.
enum SidebarFilter: String, CaseIterable, Identifiable {
    case all
    case sessions
    case rooms
    case archived

    var id: String { rawValue }

    // copy:
    var title: String {
        switch self {
        case .all: return "All"
        case .sessions: return "Sessions"
        case .rooms: return "Rooms"
        case .archived: return "Archived"
        }
    }

    /// The values the filter's menu lists. Signed out there are no sessions, so Sessions would be empty and Rooms would
    /// equal All.
    static func offered(signedIn: Bool) -> [SidebarFilter] {
        signedIn ? allCases : [.all, .archived]
    }

    // copy:
    /// The search field's placeholder, which says what the list holds while a filter is set. Nothing else on screen
    /// names the filter's value.
    var searchPlaceholder: String {
        switch self {
        case .all: return "Search"
        case .sessions: return "Search sessions"
        case .rooms: return "Search rooms"
        case .archived: return "Search archived"
        }
    }

    // copy:
    /// The one line an empty list shows under this value. Under All an empty list shows nothing.
    var emptyLine: String? {
        switch self {
        case .all: return nil
        case .sessions: return "No live sessions."
        case .rooms: return "No rooms."
        case .archived: return "No archived rooms."
        }
    }

    /// Whether an unarchived room belongs in the list under this value: a live session's room under Sessions, every
    /// other room under Rooms, and every room under All. Archived holds archived rooms only, which the list takes apart.
    func holds(_ room: SidebarRoom) -> Bool {
        switch self {
        case .all, .archived: return true
        case .sessions: return room.session != nil
        case .rooms: return room.session == nil
        }
    }
}

/// What kind of room a cell holds, which its place slot shows (Patrick, 8 Dec): a room made for a session, by the
/// session's harness, while the session is live and after it ends; a room on this Mac's server; or any other room,
/// which people share, on the account or the API key's server.
enum SidebarRoomKind: Equatable {
    case session(LiveSession.Harness)
    case thisMac
    case people
    /// A room with a posse door.
    case posse
}

/// What the app knows of a server's connection for its cells, once it has been down for a while
/// (`ChatStore.isConnectionDown`), so launch and a quick reconnect change no icon.
enum SidebarConnection: Equatable {
    case up
    case connecting
    case offline
    case failed

    init(status: ConnectionStatus, isDown: Bool) {
        guard isDown else { self = .up; return }
        switch status {
        case .connected: self = .up
        case .connecting: self = .connecting
        case .disconnected: self = .offline
        case .failed: self = .failed
        }
    }

    /// A server's connection as its store has it.
    @MainActor init(of store: ChatStore) {
        self.init(status: store.connectionStatus, isDown: store.isConnectionDown)
    }

    /// Whether a cell on the server offers Reconnect in its right-click menu: while the connection is down, and on This
    /// Mac's server once it has failed, as its icon shows.
    func offersReconnect(on server: WorkspaceStore.Server) -> Bool {
        server == .local ? self == .failed : self != .up
    }
}

/// The row under Team while the account's connection is down (Mac redesign plan, E2): "Offline" with the
/// network-error glyph, or "Connecting…" with a spinner while the person's press of it is being tried. The store retries
/// every 2 seconds on its own, and each of those tries reads Offline, so the row doesn't change by itself. It follows
/// `SidebarConnection`, so it shows only once the connection has been down a while, and nothing while it is up.
enum SidebarAccountRow: Equatable {
    case offline
    case connecting

    init?(connection: SidebarConnection, press: SidebarReconnectPress = SidebarReconnectPress()) {
        guard connection != .up else { return nil }
        self = press.isPending ? .connecting : .offline
    }

    // copy:
    var title: String {
        switch self {
        case .offline: return "Offline"
        case .connecting: return "Connecting…"
        }
    }
}

/// The person's press of the account's offline row, from the press until that attempt connects or fails. `follow` takes
/// every status the store publishes; the store's own retries never start one.
struct SidebarReconnectPress: Equatable {
    private(set) var isPending = false

    mutating func press() { isPending = true }

    mutating func follow(_ status: ConnectionStatus) {
        switch status {
        case .connected, .failed: isPending = false
        case .connecting, .disconnected: break
        }
    }
}

/// The icon in a cell's place slot (navigation note, sections 3.4 and 3.11; Patrick, 8 Dec): a session's room, live or
/// ended, draws its harness's mark, a room people share Gallop's people glyph, and a room on this Mac's server the
/// laptop. The network marks take the place of the people glyph only while the API key's connection is down or has
/// failed.
enum SidebarPlaceIcon: Equatable {
    case session(LiveSession.Harness)
    case people
    case thisMac
    case posse
    /// This Mac's server has failed.
    case thisMacFailed
    /// The API key's connection is connecting or disconnected.
    case onlineDown
    /// The API key's connection has failed.
    case onlineFailed

    /// The icon for a room of `kind` on a server whose connection is as given. The account's rooms keep theirs while
    /// its connection is down, since the row under Team says so (`SidebarAccountRow`).
    static func icon(kind: SidebarRoomKind, server: WorkspaceStore.Server,
                     connection: SidebarConnection) -> SidebarPlaceIcon {
        switch server {
        case .local:
            if connection == .failed { return .thisMacFailed }
            return kind == .posse ? .posse : .thisMac
        case .accountGlobal:
            return icon(kind)
        case .global:
            switch connection {
            case .up: return icon(kind)
            case .connecting, .offline: return .onlineDown
            case .failed: return .onlineFailed
            }
        }
    }

    private static func icon(_ kind: SidebarRoomKind) -> SidebarPlaceIcon {
        switch kind {
        case let .session(harness): return .session(harness)
        case .thisMac: return .thisMac
        case .people: return .people
        case .posse: return .posse
        }
    }

    // copy:
    /// The slot's help, which says what kind of room it is, or what is wrong while a connection is down.
    func help(connection: SidebarConnection) -> String {
        switch self {
        case let .session(harness): return "\(harness.appName) session"
        case .people: return "Room with people"
        case .thisMac: return "On this Mac"
        case .posse: return "Posse"
        case .thisMacFailed: return "Can't reach this Mac's server"
        case .onlineDown: return connection == .connecting ? "Connecting…" : "Offline"
        case .onlineFailed: return "Offline"
        }
    }
}

/// One room as the sidebar's list holds it, on whichever of the three connections it is.
struct SidebarRoom: Identifiable, Equatable {
    let server: WorkspaceStore.Server
    /// The room as its feed shows it (`ChatStore.roomAsShown`), so its time is its newest shown message.
    let room: Room
    /// The person's live session the room was made for, while it is live.
    var session: LiveSession?
    /// The harness of the session the room was made for, live or ended, from the account's room list.
    var harness: LiveSession.Harness?
    var isArchived = false
    var isUnread = false
    /// Whether a message in the room matches the search (`ChatStore.messageSearchRoomIDs`).
    var matchesMessages = false
    /// Whether a posse door presence or forwarded actor message has been observed in this room.
    var hasPosseDoor = false

    var isPosse: Bool { room.isPosse || hasPosseDoor }

    var id: String { Self.id(room.id, on: server) }

    /// A room's ID in the list. Room IDs are each server's own, so the server is part of it.
    static func id(_ roomID: String, on server: WorkspaceStore.Server) -> String { "\(server.rawValue)/\(roomID)" }

    var kind: SidebarRoomKind {
        if isPosse { return .posse }
        if server == .local { return .thisMac }
        return (session?.harness ?? harness).map { .session($0) } ?? .people
    }

    /// The time the cell shows and the list orders by: the newest shown message, and for a live session's room also
    /// the session's start and the moment the app saw it stop at a prompt, so a session that starts waiting rises to
    /// the top. A room with no shown message takes its creation, except the lobby (`newestMessage`).
    var activity: Date {
        [newestMessage, session?.startedAt, session?.waitingSince].compactMap { $0 }.max() ?? .distantPast
    }

    /// The cell's short time for its activity, or nothing for a room with none.
    func time(relativeTo now: Date) -> String {
        activity == .distantPast ? "" : activity.cowchatShortTime(relativeTo: now)
    }

    /// The room's newest shown message, or its creation while it has none. The local server makes the lobby at
    /// launch, so the lobby takes its newest message only and an empty one sits last (Mac redesign plan, E1).
    /// `ChatStore.roomAsShown` gives a room whose feed shows no message its creation as its activity, so that counts as
    /// none.
    private var newestMessage: Date? {
        guard room.name.localizedCaseInsensitiveCompare("lobby") == .orderedSame else { return room.activityDate }
        guard let newest = room.lastActivity, newest != room.createdAt else { return nil }
        return newest.cowchatDate
    }
}

/// A room the person can join, which the search's To join group lists (navigation note, section 3.7).
struct SidebarJoinable: Identifiable, Equatable {
    enum Source: Equatable {
        /// An open invitation in the Inbox, by its item's ID. Pressing it opens the Join sheet.
        case invitation(itemID: String)
        /// A room on the API-key connection that the person is not in. Pressing it opens the room, which joins it.
        case room(Room)
    }

    let name: String
    var description: String?
    let server: WorkspaceStore.Server
    let at: Date?
    let source: Source

    var id: String {
        switch source {
        case let .invitation(itemID): return "join/invitation/\(itemID)"
        case let .room(room): return "join/" + SidebarRoom.id(room.id, on: server)
        }
    }
}

/// A row of the sidebar's list.
enum SidebarRow: Identifiable, Equatable {
    /// A room's cell. A room with a parent on the server is an ordinary cell, since the list shows no folders
    /// (navigation round 2, section 3.7).
    case cell(SidebarRoom)
    /// A search group's label.
    case label(String)
    /// A room the person can join.
    case joinable(SidebarJoinable)

    var id: String {
        switch self {
        case let .cell(room): return room.id
        case let .label(title): return "label/\(title)"
        case let .joinable(item): return item.id
        }
    }
}

extension RoomSidebarPresentation {
    /// The time each room orders by. While the pointer is over the list, `frozen` holds each room's `activity` from when
    /// the pointer came over, so a busy room never moves a cell under a press. A room missing from it, because it was
    /// listed after that, orders by its own `activity`, which is the time its cell shows.
    static func orderingActivity(frozen: [String: Date]?) -> (SidebarRoom) -> Date {
        { room in frozen?[room.id] ?? room.activity }
    }

    /// Rooms newest first by `activity`, then by name.
    static func ordered(_ rooms: [SidebarRoom], activity: (SidebarRoom) -> Date = { $0.activity }) -> [SidebarRoom] {
        rooms.sorted { lhs, rhs in
            let l = activity(lhs), r = activity(rhs)
            if l != r { return l > r }
            return lhs.room.name.localizedCaseInsensitiveCompare(rhs.room.name) == .orderedAscending
        }
    }

    /// The list under the line with no search typed: the filter's rooms, or under Archived the archived rooms, each in
    /// its own place by its own activity (navigation round 2, section 3.6).
    static func rows(for filter: SidebarFilter, rooms: [SidebarRoom],
                     activity: (SidebarRoom) -> Date = { $0.activity }) -> [SidebarRow] {
        let listed = filter == .archived ? rooms.filter(\.isArchived)
            : rooms.filter { !$0.isArchived && filter.holds($0) }
        return ordered(listed, activity: activity).map(SidebarRow.cell)
    }

    /// Whether a room matches the search: its name or description, a live session's folder or branch, or a message.
    static func matches(_ room: SidebarRoom, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return room.room.name.localizedCaseInsensitiveContains(query)
            || (room.room.description?.localizedCaseInsensitiveContains(query) ?? false)
            || (room.session.map {
                $0.folder.localizedCaseInsensitiveContains(query) || $0.branch.localizedCaseInsensitiveContains(query)
            } ?? false)
            || room.matchesMessages
    }

    /// The search's groups under the line (navigation note, section 3.7, flat as round 2's section 3.6 makes it). First
    /// the rooms the person is in that match, in the list's order with no label; then "To join"; then "Archived". The
    /// filter narrows each group: Sessions shows only the first group's live sessions' rooms, Rooms shows all three
    /// without them, and Archived shows only the archived rooms, without their label. An empty group is not drawn.
    static func searchRows(query: String, filter: SidebarFilter, rooms: [SidebarRoom], joinable: [SidebarJoinable],
                           activity: (SidebarRoom) -> Date = { $0.activity }) -> [SidebarRow] {
        var rows: [SidebarRow] = []
        if filter != .archived {
            let matching = rooms.filter { !$0.isArchived && filter.holds($0) && matches($0, query: query) }
            rows += ordered(matching, activity: activity).map(SidebarRow.cell)
        }
        if filter == .all || filter == .rooms {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let join = joinable
                .filter {
                    $0.name.localizedCaseInsensitiveContains(query)
                        || ($0.description?.localizedCaseInsensitiveContains(query) ?? false)
                }
                .sorted { ($0.at ?? .distantPast, $1.name) > ($1.at ?? .distantPast, $0.name) }
            if !join.isEmpty {
                // copy:
                rows.append(.label("To join"))
                rows += join.map(SidebarRow.joinable)
            }
        }
        if filter != .sessions {
            let archived = rooms.filter { $0.isArchived && (filter != .rooms || $0.session == nil) }
                .filter { matches($0, query: query) }
            if !archived.isEmpty {
                // copy:
                if filter != .archived { rows.append(.label("Archived")) }
                rows += ordered(archived, activity: activity).map(SidebarRow.cell)
            }
        }
        return rows
    }

    // copy:
    /// The one line an empty list shows: while searching, "Searching…" until the message search answers and then
    /// "Nothing matches."; otherwise the filter's line, or nothing under All.
    static func emptyLine(filter: SidebarFilter, isSearching: Bool, isSearchingMessages: Bool) -> String? {
        if isSearching { return isSearchingMessages ? "Searching…" : "Nothing matches." }
        return filter.emptyLine
    }
}
