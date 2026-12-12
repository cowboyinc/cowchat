import Combine
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class RoomSidebarPresentationTests: XCTestCase {
    func testRelativeTimeNeverRendersTheFuture() {
        // A TimelineView tick date is captured when the view was last
        // evaluated, so an event that just arrived can be newer than it.
        let tick = Date()
        let arrivedAfterTick = tick.addingTimeInterval(45)
        let formatted = ISO8601DateFormatter().string(from: arrivedAfterTick)

        XCTAssertEqual(formatted.cowchatRelativeTime(relativeTo: tick), "now")
    }

    func testRelativeTimeRendersNowRatherThanInZeroSeconds() {
        // The delta rounding to zero is the case that produced "in 0s" for a
        // room that had just been created.
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let justNow = formatter.string(from: now.addingTimeInterval(-0.2))

        XCTAssertEqual(justNow.cowchatRelativeTime(relativeTo: now), "now")
    }

    func testRelativeTimeStillRendersThePast() {
        let now = Date()
        let anHourAgo = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))

        XCTAssertFalse(anHourAgo.cowchatRelativeTime(relativeTo: now).isEmpty)
        XCTAssertFalse(anHourAgo.cowchatRelativeTime(relativeTo: now).contains("in "))
    }

    func testSortedByRecencyOrdersByActivityDescending() {
        // The lobby gets no special place in the order.
        let lobby = makeRoom(name: "Lobby", lastActivity: "2026-08-01T00:00:00Z")
        let older = makeRoom(name: "alpha", lastActivity: "2026-08-03T00:00:00Z")
        let newer = makeRoom(name: "zulu", lastActivity: "2026-08-04T00:00:00Z")
        let sorted = RoomSidebarPresentation.sortedByRecency([older, lobby, newer])
        XCTAssertEqual(sorted.map(\.name), ["zulu", "alpha", "Lobby"])
    }

    func testSortedByRecencyTiebreaksOnName() {
        let a = makeRoom(name: "beta", lastActivity: "2026-08-04T00:00:00Z")
        let b = makeRoom(name: "Alpha", lastActivity: "2026-08-04T00:00:00Z")
        XCTAssertEqual(RoomSidebarPresentation.sortedByRecency([a, b]).map(\.name), ["Alpha", "beta"])
    }

    func testMessageMatchesCanSurfaceRoomWithoutNameMatch() {
        let design = makeRoom(id: "design", name: "Design")
        let release = makeRoom(id: "release", name: "Release")

        XCTAssertEqual(
            RoomSidebarPresentation.filteredRooms(
                from: [design, release],
                query: "  deployment  ",
                matchingMessageRoomIDs: ["release"]
            ).map(\.id),
            ["release"]
        )
    }

    func testTheLocalLobbyIsListedUnderThisMac() {
        let lobby = makeRoom(id: "lobby", name: "lobby")
        let scratch = makeRoom(id: "scratch", name: "scratch")

        XCTAssertEqual(
            RoomSidebarPresentation.listedRooms([lobby, scratch], on: .local).map(\.id),
            ["lobby", "scratch"]
        )
    }

    func testAHostedLobbyIsNotListed() {
        let lobby = makeRoom(id: "lobby", name: "Lobby")
        let general = makeRoom(id: "general", name: "general")

        for server in [WorkspaceStore.Server.global, .accountGlobal] {
            XCTAssertEqual(
                RoomSidebarPresentation.listedRooms([lobby, general], on: server).map(\.id),
                ["general"],
                "\(server)"
            )
        }
    }

    // MARK: The lobby's place in the list

    private let now = Date(timeIntervalSince1970: 1_793_000_000)

    private func stamp(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
    }

    private func sidebarRoom(_ name: String, on server: WorkspaceStore.Server = .local, createdMinutesAgo: Double,
                             newestMinutesAgo: Double?) -> SidebarRoom {
        SidebarRoom(server: server,
                    room: Room(roomID: name, name: name, description: nil, parentID: nil,
                               createdAt: stamp(createdMinutesAgo), createdBy: nil, visibility: "public",
                               lastActivity: newestMinutesAgo.map(stamp), memberCount: nil, encrypted: false))
    }

    private func cellNames(_ rows: [SidebarRow]) -> [String] {
        rows.compactMap { row in
            guard case let .cell(room) = row else { return nil }
            return room.room.name
        }
    }

    /// The local server makes the lobby at launch, so its creation would put it above rooms with real work. It sorts
    /// by its newest message only (Mac redesign plan, E1).
    func testAnEmptyLobbySitsLast() {
        let rooms = [
            sidebarRoom("fee-ledger", on: .accountGlobal, createdMinutesAgo: 9_000, newestMinutesAgo: 2_880),
            sidebarRoom("lobby", createdMinutesAgo: 1, newestMinutesAgo: nil),
            sidebarRoom("scratch", createdMinutesAgo: 5, newestMinutesAgo: nil),
        ]
        XCTAssertEqual(cellNames(RoomSidebarPresentation.rows(for: .all, rooms: rooms)),
                       ["scratch", "fee-ledger", "lobby"], "Another empty room still takes its creation")
        XCTAssertEqual(rooms[1].time(relativeTo: now), "", "An empty lobby has no time to show")
    }

    func testALobbyWhoseFeedShowsNothingSitsLast() {
        // `ChatStore.roomAsShown` gives a room whose feed shows no message its creation as its activity.
        let lobby = sidebarRoom("Lobby", createdMinutesAgo: 1, newestMinutesAgo: 1)
        let ledger = sidebarRoom("fee-ledger", on: .accountGlobal, createdMinutesAgo: 9_000, newestMinutesAgo: 600)
        XCTAssertEqual(cellNames(RoomSidebarPresentation.rows(for: .all, rooms: [lobby, ledger])),
                       ["fee-ledger", "Lobby"])
    }

    func testALobbyWithAMessageSortsByIt() {
        let lobby = sidebarRoom("lobby", createdMinutesAgo: 9_000, newestMinutesAgo: 3)
        let ledger = sidebarRoom("fee-ledger", on: .accountGlobal, createdMinutesAgo: 9_000, newestMinutesAgo: 30)
        XCTAssertEqual(cellNames(RoomSidebarPresentation.rows(for: .all, rooms: [ledger, lobby])),
                       ["lobby", "fee-ledger"])
        XCTAssertEqual(lobby.time(relativeTo: now), "3m")
    }

    // MARK: The account offline

    // MARK: The place slot

    /// What each kind of room's cell draws in its place slot, with its connection up, down and failed (Patrick, 8 Dec):
    /// a live session's room its harness's mark, a room people share the people glyph, and a room on this Mac's server
    /// the laptop. The network marks show only while the API key's connection is down or has failed, and This Mac's
    /// failed laptop only once its server has failed.
    func testEachKindOfRoomDrawsItsMarkAndTheNetworkMarksOnlyWhileItsConnectionIsDown() {
        typealias Icon = SidebarPlaceIcon
        let connections: [(SidebarConnection, String)] = [(.up, "up"), (.connecting, "connecting"),
                                                          (.offline, "offline"), (.failed, "failed")]
        for (connection, name) in connections {
            for harness in [LiveSession.Harness.claudeCode, .codex] {
                XCTAssertEqual(Icon.icon(kind: .session(harness), server: .accountGlobal, connection: connection),
                               .session(harness), "A \(harness.appName) session's room, \(name)")
            }
            XCTAssertEqual(Icon.icon(kind: .people, server: .accountGlobal, connection: connection), .people,
                           "An account room, \(name)")
        }
        XCTAssertEqual(Icon.icon(kind: .people, server: .global, connection: .up), .people, "An API-key room, up")
        XCTAssertEqual(Icon.icon(kind: .people, server: .global, connection: .connecting), .onlineDown)
        XCTAssertEqual(Icon.icon(kind: .people, server: .global, connection: .offline), .onlineDown)
        XCTAssertEqual(Icon.icon(kind: .people, server: .global, connection: .failed), .onlineFailed)
        XCTAssertEqual(Icon.icon(kind: .thisMac, server: .local, connection: .up), .thisMac, "A room on this Mac, up")
        XCTAssertEqual(Icon.icon(kind: .thisMac, server: .local, connection: .connecting), .thisMac)
        XCTAssertEqual(Icon.icon(kind: .thisMac, server: .local, connection: .offline), .thisMac)
        XCTAssertEqual(Icon.icon(kind: .thisMac, server: .local, connection: .failed), .thisMacFailed)
    }

    /// While the account's connection is down, one row under Team says so, and its rooms keep their place icon, their
    /// time and Reconnect (Mac redesign plan, E2).
    func testAccountRoomsKeepTheirPlaceIconWhileTheAccountIsDown() {
        for connection in [SidebarConnection.connecting, .offline, .failed] {
            XCTAssertEqual(SidebarPlaceIcon.icon(kind: .session(.claudeCode), server: .accountGlobal,
                                                 connection: connection),
                           .session(.claudeCode), "A live session's room, \(connection)")
            XCTAssertEqual(SidebarPlaceIcon.icon(kind: .people, server: .accountGlobal, connection: connection),
                           .people, "\(connection)")
            XCTAssertTrue(connection.offersReconnect(on: .accountGlobal), "\(connection)")
            XCTAssertEqual(SidebarCellEnd.content(mark: .working, isUnread: true, time: "1h",
                                                  connectionDown: connection != .up), .time("1h"), "\(connection)")
        }
        XCTAssertFalse(SidebarConnection.up.offersReconnect(on: .accountGlobal))
    }

    /// The account's store, down, with the person's presses followed as the row follows them: through every status the
    /// store publishes.
    @MainActor
    private final class DownAccount {
        let store: ChatStore
        var press = SidebarReconnectPress()
        private var following: AnyCancellable?

        init(test: XCTestCase) throws {
            let suite = "RoomSidebarPresentationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            test.addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            let profile = try ConnectionProfile.cowchatCloud(urlString: "wss://account.invalid/ws", apiKey: "cagt_key")
            store = ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: profile)
            store.connectionDownDelay = .milliseconds(20)
            following = store.$connectionStatus.sink { [unowned self] in press.follow($0) }
        }

        var row: SidebarAccountRow? { SidebarAccountRow(connection: SidebarConnection(of: store), press: press) }

        func goDown() async throws {
            store.connectionStatus = .failed("The network connection was lost.")
            let deadline = Date().addingTimeInterval(5)
            while !store.isConnectionDown, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.isConnectionDown)
        }
    }

    @MainActor
    func testTheOfflineRowFollowsTheAccountsConnection() async throws {
        let account = try DownAccount(test: self)
        account.store.connectionStatus = .connected
        XCTAssertNil(account.row)
        account.store.connectionStatus = .failed("The network connection was lost.")
        XCTAssertNil(account.row, "Nothing until it has been down a while, so a quick reconnect shows no row")
        try await account.goDown()
        XCTAssertEqual(account.row, .offline)
        XCTAssertEqual(account.row?.title, "Offline")
        account.store.connectionStatus = .disconnected
        XCTAssertEqual(account.row, .offline)
        account.store.connectionStatus = .connected
        XCTAssertNil(account.row)
    }

    /// The store retries every 2 seconds while the account is down, and each try reads connecting until it fails. The
    /// row doesn't change by itself.
    @MainActor
    func testBackgroundRetriesLeaveTheRowOnOffline() async throws {
        let account = try DownAccount(test: self)
        try await account.goDown()
        for retry in 1...3 {
            account.store.connectionStatus = .connecting
            XCTAssertEqual(account.row, .offline, "Retry \(retry) while connecting")
            account.store.connectionStatus = .failed("The network connection was lost.")
            XCTAssertEqual(account.row, .offline, "Retry \(retry) after it fails")
        }
    }

    /// Pressing the row shows Connecting… until that attempt connects or fails, and the retries after a failure read
    /// Offline again.
    @MainActor
    func testAPressShowsConnectingUntilItsAttemptEnds() async throws {
        let account = try DownAccount(test: self)
        try await account.goDown()
        // The row's action: the press, then `ChatStore.reconnect()`, which sets disconnected and starts an attempt.
        account.press.press()
        account.store.connectionStatus = .disconnected
        XCTAssertEqual(account.row, .connecting)
        XCTAssertEqual(account.row?.title, "Connecting…")
        account.store.connectionStatus = .connecting
        XCTAssertEqual(account.row, .connecting)
        account.store.connectionStatus = .failed("The network connection was lost.")
        XCTAssertEqual(account.row, .offline, "The attempt failed")
        account.store.connectionStatus = .connecting
        XCTAssertEqual(account.row, .offline, "The next retry is the store's own")

        account.press.press()
        account.store.connectionStatus = .disconnected
        XCTAssertEqual(account.row, .connecting)
        account.store.connectionStatus = .connected
        XCTAssertNil(account.row)
        XCTAssertFalse(account.press.isPending, "The attempt connected")
    }

    func testChatPresenceNamesOnlyActiveCollaboratorsAndNeverThisMacClient() throws {
        func agent(_ id: String, name: String, status: String?) throws -> AgentPresence {
            var json: [String: Any] = [
                "agent_id": id,
                "name": name,
                "capabilities": [],
            ]
            if let status { json["status"] = status }
            return try JSONDecoder().decode(
                AgentPresence.self,
                from: JSONSerialization.data(withJSONObject: json)
            )
        }
        let members = try [
            agent("cowchat-mac", name: "Cowchat Mac", status: "working"),
            agent("claude", name: "Claude", status: "thinking"),
            agent("codex", name: "Codex", status: nil),
        ]

        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: members,
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 99
            ).text,
            "Claude active"
        )
        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [members[0]],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 1
            ).text,
            "No agents connected"
        )
    }

    func testChatPresenceUsesNewerRoomCountWhenMemberSnapshotOnlyContainsThisMac() {
        let mac = AgentPresence(agentID: "cowchat-mac", name: "Cowchat Mac")

        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [mac],
                currentAgentID: mac.id,
                fallbackMemberCount: 3
            ).text,
            "2 agents connected"
        )
    }

    func testChatPresenceDoesNotSubtractThisMacBeforeItHasJoinedTheRoom() {
        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 1
            ).text,
            "1 agent connected"
        )
    }

    func testChatPresenceSubtractsThisMacOnlyWhenFallbackSnapshotIncludesIt() {
        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 1,
                fallbackMemberCountIncludesCurrentAgent: true
            ).text,
            "No agents connected"
        )
    }

    func testChatPresenceShowsRecentThinkingAfterOneShotAgentDisconnects() {
        let now = Date()

        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 0,
                recentActivityByAgent: ["claude": now.addingTimeInterval(-30)],
                now: now
            ).text,
            "1 agent active recently"
        )
        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 0,
                recentActivityByAgent: ["claude": now.addingTimeInterval(-121)],
                now: now
            ).text,
            "No agents connected"
        )
    }

    func testChatPresenceCombinesRecentActivityWithConnectedCount() {
        let now = Date()
        let members = [
            AgentPresence(agentID: "claude", name: "Claude"),
            AgentPresence(agentID: "codex", name: "Codex"),
            AgentPresence(agentID: "reviewer", name: "Reviewer"),
        ]

        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: members,
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: nil,
                recentActivityByAgent: ["claude": now.addingTimeInterval(-30)],
                now: now
            ).text,
            "1 agent active recently, 3 connected"
        )
    }

    func testChatPresenceNeverClaimsCachedMembersAreLiveWhileOfflineOrConnecting() {
        let members = [AgentPresence(agentID: "cowchat-mac", name: "Cowchat Mac")]

        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: [],
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 2,
                fallbackMemberCountIncludesCurrentAgent: false,
                connectionStatus: .failed("offline")
            ).text,
            "Offline"
        )
        XCTAssertEqual(
            ChatPresencePresentation.summary(
                members: members,
                currentAgentID: "cowchat-mac",
                fallbackMemberCount: 1,
                fallbackMemberCountIncludesCurrentAgent: true,
                connectionStatus: .connecting
            ).text,
            "Connecting…"
        )
    }

    func testWorkingPredicateHonorsWindow() {
        let now = Date()
        XCTAssertFalse(RoomSidebarPresentation.isWorking(thinkingByAgent: nil, now: now, window: 120))
        XCTAssertTrue(RoomSidebarPresentation.isWorking(
            thinkingByAgent: ["claude": now.addingTimeInterval(-30)], now: now, window: 120))
        XCTAssertFalse(RoomSidebarPresentation.isWorking(
            thinkingByAgent: ["claude": now.addingTimeInterval(-121)], now: now, window: 120))
    }

    func testWorkingPredicateTrueWhenAnyAgentIsFresh() {
        let now = Date()
        XCTAssertTrue(RoomSidebarPresentation.isWorking(
            thinkingByAgent: [
                "claude": now.addingTimeInterval(-200),
                "codex": now.addingTimeInterval(-10),
            ],
            now: now,
            window: 120
        ))
    }

    func testWorkingPredicateFalseWhenAllAgentsExpired() {
        let now = Date()
        XCTAssertFalse(RoomSidebarPresentation.isWorking(
            thinkingByAgent: [
                "claude": now.addingTimeInterval(-200),
                "codex": now.addingTimeInterval(-150),
            ],
            now: now,
            window: 120
        ))
    }

    func testUpdatedThinkingByAgentStampsThinkingAgent() throws {
        let now = Date()
        let message = try makeMessage(roomID: "design", agentID: "claude", isThinking: true)

        let updated = RoomSidebarPresentation.updatedThinkingByAgent([:], message: message, now: now)

        XCTAssertEqual(updated["design"]?["claude"], now)
    }

    func testUpdatedThinkingByAgentClearsOnlyThatAgentsEntry() throws {
        let now = Date()
        let existing: [String: [String: Date]] = [
            "design": [
                "claude": now.addingTimeInterval(-10),
                "codex": now.addingTimeInterval(-5),
            ],
        ]
        let message = try makeMessage(roomID: "design", agentID: "claude", isThinking: false)

        let updated = RoomSidebarPresentation.updatedThinkingByAgent(existing, message: message, now: now)

        XCTAssertNil(updated["design"]?["claude"])
        XCTAssertNotNil(updated["design"]?["codex"])
    }

    func testUpdatedThinkingByAgentPrunesLongExpiredEntries() throws {
        let now = Date()
        let existing: [String: [String: Date]] = [
            "stale": ["ghost": now.addingTimeInterval(-700)],
            "mixed": [
                "ghost": now.addingTimeInterval(-700),
                "fresh": now.addingTimeInterval(-10),
            ],
        ]
        let message = try makeMessage(roomID: "other", agentID: "claude", isThinking: true)

        let updated = RoomSidebarPresentation.updatedThinkingByAgent(existing, message: message, now: now)

        XCTAssertNil(updated["stale"])
        XCTAssertNil(updated["mixed"]?["ghost"])
        XCTAssertNotNil(updated["mixed"]?["fresh"])
        // The unrelated transition must still apply after the prune pass.
        XCTAssertNotNil(updated["other"]?["claude"])
    }

    func testUpdatedThinkingByAgentPrunesRoomWhenLastAgentClears() throws {
        let now = Date()
        let existing: [String: [String: Date]] = [
            "design": ["claude": now.addingTimeInterval(-10)],
        ]
        let message = try makeMessage(roomID: "design", agentID: "claude", isThinking: false)

        let updated = RoomSidebarPresentation.updatedThinkingByAgent(existing, message: message, now: now)

        XCTAssertNil(updated["design"])
    }

    /// `ChatMessage` decodes only (its `init(from:)` suppresses the memberwise
    /// initializer), so fixtures go through JSONDecoder like the AgentPresence
    /// helpers above rather than direct construction.
    private func makeMessage(
        roomID: String,
        agentID: String,
        isThinking: Bool,
        timestamp: String = "2026-08-04T12:00:00Z"
    ) throws -> ChatMessage {
        var json: [String: Any] = [
            "message_id": UUID().uuidString,
            "room_id": roomID,
            "agent_id": agentID,
            "agent_name": agentID,
            "content": "hello",
            "timestamp": timestamp,
            "seq": 1,
        ]
        if isThinking {
            json["metadata"] = ["type": "thinking"]
        }
        return try JSONDecoder().decode(
            ChatMessage.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
    }

    private func makeRoom(
        id: String? = nil,
        name: String,
        lastActivity: String = "2026-08-04T12:00:00Z",
        memberCount: Int? = 1
    ) -> Room {
        Room(
            roomID: id ?? name,
            name: name,
            description: nil,
            parentID: nil,
            createdAt: lastActivity,
            createdBy: nil,
            visibility: "public",
            lastActivity: lastActivity,
            memberCount: memberCount,
            encrypted: false
        )
    }
}
