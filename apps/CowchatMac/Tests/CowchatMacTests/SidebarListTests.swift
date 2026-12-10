import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The sidebar's list model (navigation note, sections 3.3 to 3.11, with navigation round 2, section 3): the one flat
/// order across the three connections, the filter and its placeholder, the search's groups, the cell's end slot, the
/// place icons and the short time.
final class SidebarListTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_000_000)

    private func stamp(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
    }

    private func room(_ id: String, on server: WorkspaceStore.Server = .accountGlobal, minutesAgo: Double,
                      parent: String? = nil, description: String? = nil, session: LiveSession? = nil,
                      harness: LiveSession.Harness? = nil, archived: Bool = false, unread: Bool = false,
                      messages: Bool = false) -> SidebarRoom {
        SidebarRoom(server: server,
                    room: Room(roomID: id, name: id, description: description, parentID: parent,
                               createdAt: stamp(10_000), createdBy: nil, visibility: "public",
                               lastActivity: stamp(minutesAgo), memberCount: nil, encrypted: false),
                    session: session, harness: harness, isArchived: archived, isUnread: unread,
                    matchesMessages: messages)
    }

    private func session(_ id: String, folder: String = "cowchat", branch: String = "main",
                         state: LiveSession.State = .idle, startedMinutesAgo: Double = 600,
                         waitingMinutesAgo: Double? = nil) -> LiveSession {
        LiveSession(id: id, harness: .codex, folder: folder, branch: branch, state: state,
                    startedAt: now.addingTimeInterval(-startedMinutesAgo * 60), roomID: "session-\(id)",
                    waitingSince: waitingMinutesAgo.map { now.addingTimeInterval(-$0 * 60) })
    }

    private func names(_ rows: [SidebarRow]) -> [String] {
        rows.map { row in
            switch row {
            case let .cell(room): return room.room.name + (room.isUnread ? " *" : "")
            case let .label(title): return "[\(title)]"
            case let .joinable(item): return "join " + item.name
            }
        }
    }

    // MARK: Order

    func testTheThreeConnectionsShareOneOrderByActivity() {
        let rooms = [
            room("lobby", on: .local, minutesAgo: 300), room("junction", on: .global, minutesAgo: 5),
            room("fee-ledger", minutesAgo: 9), room("scratch", on: .local, minutesAgo: 1),
        ]
        let rows = RoomSidebarPresentation.rows(for: .all, rooms: rooms)
        XCTAssertEqual(names(rows), ["scratch", "junction", "fee-ledger", "lobby"])
    }

    func testALiveSessionsRoomTakesItsStartAndItsWaitInItsTime() {
        let started = room("started", minutesAgo: 120, session: session("a", startedMinutesAgo: 3))
        let waiting = room("waiting", minutesAgo: 120,
                           session: session("b", state: .prompt, startedMinutesAgo: 600, waitingMinutesAgo: 1))
        let busy = room("busy", minutesAgo: 2)
        let rows = RoomSidebarPresentation.rows(for: .all, rooms: [started, busy, waiting])
        XCTAssertEqual(names(rows), ["waiting", "busy", "started"], "A session that starts waiting rises to the top")
    }

    func testTheListOrdersByTheTimesItIsGiven() {
        // While the pointer is over the list, the times from when it came over order it, and a room listed since
        // takes its own time.
        let rooms = [room("a", minutesAgo: 1), room("b", minutesAgo: 2), room("new", minutesAgo: 5)]
        let frozen = ["accountGlobal/a": now.addingTimeInterval(-600), "accountGlobal/b": now.addingTimeInterval(-60)]
        let rows = RoomSidebarPresentation.rows(for: .all, rooms: rooms,
                                                activity: RoomSidebarPresentation.orderingActivity(frozen: frozen))
        XCTAssertEqual(names(rows), ["b", "new", "a"])
    }

    /// Rooms that have never been opened, with the times the room list gives them, as a launch lists them: newest
    /// first by the time each cell shows, and the empty lobby last. The pointer may have come over the list before the
    /// rooms were listed, so the order taken then holds none of them, or only This Mac's lobby (the final review's
    /// captures 17 and 61, which were in name order).
    @MainActor
    func testRoomsNeverOpenedOrderByTheirListTimesUnderAnOrderTakenBeforeTheyWereListed() async throws {
        let suite = "SidebarListTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        // A whole second, so the times read back from the list's text are exact and each cell's time is on its minute.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func listed(_ name: String, createdMinutesAgo: Double, newestMinutesAgo: Double?) -> Room {
            Room(roomID: "id-\(name)", name: name, description: nil, parentID: nil,
                 createdAt: formatter.string(from: now.addingTimeInterval(-createdMinutesAgo * 60)), createdBy: nil,
                 visibility: "public",
                 lastActivity: newestMinutesAgo.map { formatter.string(from: now.addingTimeInterval(-$0 * 60)) },
                 memberCount: nil, encrypted: false)
        }
        let connection = QuietConnection()
        connection.rooms = [
            listed("Cowboy", createdMinutesAgo: 180, newestMinutesAgo: nil),
            listed("fix-reconnect", createdMinutesAgo: 180, newestMinutesAgo: 60),
            listed("inbox-badges", createdMinutesAgo: 180, newestMinutesAgo: 17),
            listed("lobby", createdMinutesAgo: 2, newestMinutesAgo: nil),
            listed("mac-launch", createdMinutesAgo: 180, newestMinutesAgo: 14),
            listed("standup", createdMinutesAgo: 180, newestMinutesAgo: nil),
            listed("tokens-sync", createdMinutesAgo: 180, newestMinutesAgo: 48),
        ]
        let store = ChatStore(connection: connection, defaults: defaults, connectionProfile: .local)
        let workspace = WorkspaceStore(
            local: store,
            preferences: ConnectionProfilePreferences(defaults: defaults, credentialStore: AccountCredentials()),
            defaults: defaults, socialCredentials: AccountCredentials(), hostedCredentialFile: .temporary(),
            agentConnections: AgentConnections(installer: UnavailableAgentHookInstaller()))
        try await store.refreshRooms()
        let rooms = workspace.sidebarRooms
        XCTAssertEqual(rooms.count, 7)

        let orders: [(String, [String: Date]?)] = [
            ("the pointer away", nil),
            ("the pointer over the list before any room was listed", [:]),
            ("the pointer over the list once only the lobby was listed", ["local/id-lobby": .distantPast]),
        ]
        for (when, frozen) in orders {
            let cells: [SidebarRoom] = RoomSidebarPresentation.rows(
                for: .all, rooms: rooms, activity: RoomSidebarPresentation.orderingActivity(frozen: frozen)
            ).compactMap { row in
                guard case let .cell(room) = row else { return nil }
                return room
            }
            XCTAssertEqual(cells.map(\.room.name),
                           ["mac-launch", "inbox-badges", "tokens-sync", "fix-reconnect", "Cowboy", "standup", "lobby"],
                           "With \(when)")
            XCTAssertEqual(cells.map { $0.time(relativeTo: now) }, ["14m", "17m", "48m", "1h", "3h", "3h", ""],
                           "With \(when), the times the cells show")
        }
    }

    // MARK: Places

    func testASessionsRoomIsItsHarnessesLiveOrEndedAndOtherRoomsArePeoples() {
        XCTAssertEqual(room("live", minutesAgo: 1, session: session("a"), harness: .codex).kind, .session(.codex))
        XCTAssertEqual(room("ended", minutesAgo: 1, harness: .claudeCode).kind, .session(.claudeCode),
                       "An ended session's room keeps its harness")
        XCTAssertEqual(room("standup", minutesAgo: 1).kind, .people, "A room made for no session")
        XCTAssertEqual(room("scratch", on: .local, minutesAgo: 1).kind, .thisMac)
        XCTAssertEqual(room("junction", on: .global, minutesAgo: 1).kind, .people)
    }

    /// The account's room list names the harness of every session's room, live or ended, so a session's room keeps its
    /// harness's mark once the session ends, while only a live session gets the cell's state and Add person (Fable, 7).
    @MainActor
    func testASessionsRoomKeepsItsHarnessesMarkOnceTheSessionEnds() async throws {
        let server = AccountServer()
        defer { server.close() }
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        func sessionRoom(_ id: String, owner: String = "me", harness: String, ended: Bool) -> String {
            let endedAt = ended ? #""2026-12-08T10:00:00Z""# : "null"
            return #"{"room_id":"\#(id)","name":"\#(id)","owner_id":"\#(owner)","kind":"session","session":{"agent_id":"s-\#(id)","harness":"\#(harness)","folder":"cowchat","branch":"chad/\#(id)","started_at":"2026-12-08T09:00:00Z","ended_at":\#(endedAt)}}"#
        }
        let listed = [sessionRoom("inbox-badges", harness: "claude-code", ended: false),
                      sessionRoom("fix-reconnect", harness: "codex", ended: true),
                      sessionRoom("parity-sign-in", harness: "claude", ended: true),
                      sessionRoom("sidebar-search", owner: "ryan", harness: "codex", ended: false),
                      #"{"room_id":"standup","name":"standup","owner_id":"me","kind":"chat","session":null}"#]
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[\#(listed.joined(separator: ","))]}"#) }
        let connection = QuietConnection()
        connection.rooms = ["inbox-badges", "fix-reconnect", "parity-sign-in", "sidebar-search", "standup"].map {
            Room(roomID: $0, name: $0, description: nil, parentID: nil, createdAt: stamp(100), createdBy: nil,
                 visibility: "private", lastActivity: stamp(10), memberCount: nil, encrypted: false)
        }
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection,
                                                  credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        let store = try XCTUnwrap(workspace.accountGlobal)
        for _ in 0..<500 where store.rooms.count < 5 { try await Task.sleep(nanoseconds: 2_000_000) }

        let cells = workspace.sidebarRooms.filter { $0.server == .accountGlobal }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: cells.map { ($0.room.name, $0.kind) }),
                       ["inbox-badges": .session(.claudeCode), "fix-reconnect": .session(.codex),
                        "parity-sign-in": .session(.claudeCode), "sidebar-search": .session(.codex),
                        "standup": .people])
        XCTAssertEqual(cells.filter { $0.session != nil }.map(\.room.name), ["inbox-badges"],
                       "Only the person's live session has a state and Add person")
        try SheetHost(SidebarView(isSidebarVisible: .constant(true)).environmentObject(workspace)
                          .background(SemanticColor.surface400),
                      size: CGSize(width: 280, height: 420)).snapshot("sidebar-ended-sessions")
    }

    /// The help each place icon gives. Which icon each kind of room draws on each connection is in
    /// `RoomSidebarPresentationTests`.
    func testThePlaceIconSaysWhatKindOfRoomItIsOrWhatIsWrong() {
        typealias Icon = SidebarPlaceIcon
        XCTAssertEqual(Icon.session(.claudeCode).help(connection: .up), "Claude Code session")
        XCTAssertEqual(Icon.session(.codex).help(connection: .up), "Codex session")
        XCTAssertEqual(Icon.people.help(connection: .up), "Room with people")
        XCTAssertEqual(Icon.thisMac.help(connection: .up), "On this Mac")
        XCTAssertEqual(Icon.onlineDown.help(connection: .connecting), "Connecting…")
        XCTAssertEqual(Icon.onlineDown.help(connection: .offline), "Offline")
        XCTAssertEqual(Icon.thisMacFailed.help(connection: .failed), "Can't reach this Mac's server")
        XCTAssertTrue(SidebarConnection.connecting.offersReconnect(on: .global))
        XCTAssertFalse(SidebarConnection.up.offersReconnect(on: .global))
        XCTAssertFalse(SidebarConnection.offline.offersReconnect(on: .local), "This Mac's cells offer it once it fails")
        XCTAssertTrue(SidebarConnection.failed.offersReconnect(on: .local))
    }

    func testTheConnectionReadsDownOnlyOnceItHasBeenDownAWhile() {
        XCTAssertEqual(SidebarConnection(status: .disconnected, isDown: false), .up)
        XCTAssertEqual(SidebarConnection(status: .connecting, isDown: true), .connecting)
        XCTAssertEqual(SidebarConnection(status: .disconnected, isDown: true), .offline)
        XCTAssertEqual(SidebarConnection(status: .failed("no"), isDown: true), .failed)
        XCTAssertEqual(SidebarConnection(status: .connected, isDown: true), .up)
    }

    // MARK: The filter

    func testEachFilterValueHoldsItsRooms() {
        let rooms = [
            room("live", minutesAgo: 1, session: session("a")), room("district", minutesAgo: 2),
            room("old", minutesAgo: 3, archived: true), room("scratch", on: .local, minutesAgo: 4),
        ]
        func list(_ filter: SidebarFilter) -> [String] {
            names(RoomSidebarPresentation.rows(for: filter, rooms: rooms))
        }
        XCTAssertEqual(list(.all), ["live", "district", "scratch"])
        XCTAssertEqual(list(.sessions), ["live"])
        XCTAssertEqual(list(.rooms), ["district", "scratch"])
        XCTAssertEqual(list(.archived), ["old"])
    }

    func testEachFilterValueNamesItsSearch() {
        XCTAssertEqual(SidebarFilter.all.searchPlaceholder, "Search")
        XCTAssertEqual(SidebarFilter.sessions.searchPlaceholder, "Search sessions")
        XCTAssertEqual(SidebarFilter.rooms.searchPlaceholder, "Search rooms")
        XCTAssertEqual(SidebarFilter.archived.searchPlaceholder, "Search archived")
    }

    func testSignedOutOffersAllAndArchived() {
        XCTAssertEqual(SidebarFilter.offered(signedIn: true), [.all, .sessions, .rooms, .archived])
        XCTAssertEqual(SidebarFilter.offered(signedIn: false), [.all, .archived])
    }

    func testArchivedIsFlat() {
        let rooms = [room("district", minutesAgo: 5, archived: true),
                     room("design", minutesAgo: 1, parent: "district", archived: true)]
        XCTAssertEqual(names(RoomSidebarPresentation.rows(for: .archived, rooms: rooms)),
                       ["design", "district"])
    }

    func testTheEmptyLines() {
        XCTAssertNil(RoomSidebarPresentation.emptyLine(filter: .all, isSearching: false, isSearchingMessages: false))
        XCTAssertEqual(RoomSidebarPresentation.emptyLine(filter: .sessions, isSearching: false,
                                                         isSearchingMessages: false), "No live sessions.")
        XCTAssertEqual(RoomSidebarPresentation.emptyLine(filter: .rooms, isSearching: false,
                                                         isSearchingMessages: false), "No rooms.")
        XCTAssertEqual(RoomSidebarPresentation.emptyLine(filter: .archived, isSearching: false,
                                                         isSearchingMessages: false), "No archived rooms.")
        XCTAssertEqual(RoomSidebarPresentation.emptyLine(filter: .all, isSearching: true, isSearchingMessages: true),
                       "Searching…")
        XCTAssertEqual(RoomSidebarPresentation.emptyLine(filter: .rooms, isSearching: true,
                                                         isSearchingMessages: false), "Nothing matches.")
    }

    // MARK: Rooms with a parent

    /// A child and its parent each take their own place by their own activity, and nothing nests, collapses or hides
    /// behind a more row (navigation round 2, sections 3.6 and 3.7).
    func testAChildAndItsParentEachTakeTheirOwnPlace() {
        let rooms = [
            room("fee-ledger", minutesAgo: 9), room("district", minutesAgo: 60),
            room("design", minutesAgo: 1, parent: "district", unread: true),
            room("ops", minutesAgo: 30, parent: "district"),
        ] + (1...7).map { room("child-\($0)", minutesAgo: 100 + Double($0), parent: "district") }
        let rows = RoomSidebarPresentation.rows(for: .all, rooms: rooms)
        XCTAssertEqual(names(rows), ["design *", "fee-ledger", "ops", "district"] + (1...7).map { "child-\($0)" },
                       "A cell's unread is its own room's")
    }

    // MARK: The cell's end

    /// The end slot holds one thing: waiting over working, working over unread, unread over the time, and the time
    /// while the account is down (navigation round 2, section 3.2).
    func testTheEndSlotsPriorities() {
        typealias End = SidebarCellEnd
        XCTAssertEqual(End.content(mark: .waiting("Codex"), isUnread: true, time: "1h", connectionDown: false),
                       .waiting("Codex"))
        XCTAssertEqual(End.content(mark: .working, isUnread: true, time: "1h", connectionDown: false), .working)
        XCTAssertEqual(End.content(mark: nil, isUnread: true, time: "1h", connectionDown: false), .unread)
        XCTAssertEqual(End.content(mark: nil, isUnread: false, time: "1h", connectionDown: false), .time("1h"))
        XCTAssertEqual(End.content(mark: .waiting("Codex"), isUnread: false, time: "1h", connectionDown: true),
                       .time("1h"), "A session's state is not known while the account is down")
        XCTAssertEqual(End.content(mark: .working, isUnread: true, time: "1h", connectionDown: true), .time("1h"),
                       "Not the dot either")
    }

    // MARK: Search

    private var searchRooms: [SidebarRoom] {
        [
            room("general-store", on: .global, minutesAgo: 2880),
            room("district", minutesAgo: 60), room("design", minutesAgo: 30, parent: "district",
                                                   description: "Store page work"),
            room("store-pricing", on: .global, minutesAgo: 50_000, archived: true),
            room("unread-counts", minutesAgo: 1, session: session("u", folder: "cowchat", branch: "p/store-badge")),
            room("scratch", on: .local, minutesAgo: 5, messages: true),
        ]
    }

    private var searchJoinable: [SidebarJoinable] {
        [SidebarJoinable(name: "store-launch", server: .global, at: now.addingTimeInterval(-4320),
                         source: .room(searchRooms[0].room)),
         SidebarJoinable(name: "infra-alerts", server: .global, at: now, source: .room(searchRooms[0].room))]
    }

    func testTheSearchsThreeGroups() {
        let rows = RoomSidebarPresentation.searchRows(query: " store ", filter: .all, rooms: searchRooms,
                                                      joinable: searchJoinable)
        XCTAssertEqual(names(rows), [
            "unread-counts", "scratch", "design", "general-store",
            "[To join]", "join store-launch", "[Archived]", "store-pricing",
        ], "A branch, a message, a child's description and a name all match, and the child brings no parent")
    }

    func testTheFilterNarrowsTheSearch() {
        func search(_ filter: SidebarFilter) -> [String] {
            names(RoomSidebarPresentation.searchRows(query: "store", filter: filter, rooms: searchRooms,
                                                     joinable: searchJoinable))
        }
        XCTAssertEqual(search(.sessions), ["unread-counts"])
        XCTAssertEqual(search(.rooms), ["scratch", "design", "general-store", "[To join]",
                                        "join store-launch", "[Archived]", "store-pricing"])
        XCTAssertEqual(search(.archived), ["store-pricing"], "Archived shows its group without the label")
    }

    func testASearchWithNoMatchHasNoRows() {
        let rooms = searchRooms.map { room -> SidebarRoom in
            var room = room
            room.matchesMessages = false
            return room
        }
        XCTAssertTrue(RoomSidebarPresentation.searchRows(query: "zzz", filter: .all, rooms: rooms,
                                                         joinable: searchJoinable).isEmpty)
    }

    // MARK: Time

    func testTheShortTimeAtEachBoundary() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func short(_ seconds: TimeInterval) -> String {
            now.addingTimeInterval(-seconds).cowchatShortTime(relativeTo: now, calendar: calendar)
        }
        XCTAssertEqual(short(-30), "now", "A time after the tick")
        XCTAssertEqual(short(59), "now")
        XCTAssertEqual(short(60), "1m")
        XCTAssertEqual(short(3599), "59m")
        XCTAssertEqual(short(3600), "1h")
        XCTAssertEqual(short(86_399), "23h")
        XCTAssertEqual(short(86_400), "1d")
        XCTAssertEqual(short(7 * 86_400 - 1), "6d")
        let septemberThird = ISO8601DateFormatter().date(from: "2026-09-03T12:00:00Z")!
        XCTAssertEqual(septemberThird.cowchatShortTime(relativeTo: now, calendar: calendar), "Sep 3")
    }
}
