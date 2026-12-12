import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// First run's steps, the agents and Settings' agents, the last step's wait for the first session, and New room's
/// friend search with the invitations it sends.
@MainActor
final class FirstRunTests: XCTestCase {
    /// An installer that records each call and says where the agent stood while its install ran.
    private final class RecordingInstaller: AgentHookInstaller {
        var states: [LiveSession.Harness: AgentHookState] = [:]
        private(set) var calls: [String] = []
        weak var connections: AgentConnections?
        private(set) var whileConnecting: [AgentHookState] = []

        func state(of harness: LiveSession.Harness) async -> AgentHookState { states[harness] ?? .notConnected }

        func connect(_ harness: LiveSession.Harness) async throws -> AgentHookState {
            calls.append("connect \(harness.rawValue)")
            if let connections { whileConnecting.append(connections.state(of: harness)) }
            states[harness] = .connected
            return .connected
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// The room the server made for a session as it registered.
    private func room(_ id: String, minute: Int) -> SocialRoom {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return SocialRoom(roomId: "session-\(id)", name: id, ownerId: "patrick", kind: "session",
                          session: SocialRoom.Session(
                              agentId: id, harness: "claude-code", folder: "cowboy", branch: id,
                              startedAt: formatter.string(from: start.addingTimeInterval(TimeInterval(minute * 60))),
                              endedAt: nil))
    }

    private func friend(_ id: String, _ name: String, agents: [String] = []) -> SocialFriend {
        SocialFriend(account: SocialAccount(id: id, handle: name.replacingOccurrences(of: " ", with: "-"),
                                            displayName: name),
                     agents: agents.map { SocialAgent(id: $0, ownerId: id, name: $0, discoverable: true) })
    }

    // MARK: Steps

    func testTheStepsRunInTheAppsOrderWithTheAgentsAfterTheName() {
        XCTAssertEqual(WizardStep.allCases, [.login, .name, .agents, .ready])

        let firstRun = FirstRun()
        XCTAssertEqual(firstRun.step, .login)
        XCTAssertFalse(firstRun.recovered(hasSetup: false))
        XCTAssertEqual(firstRun.step, .name)
        firstRun.setUp()
        XCTAssertEqual(firstRun.step, .agents)
        firstRun.agentsDone()
        XCTAssertEqual(firstRun.step, .ready)
        XCTAssertTrue(firstRun.waitsForFirstSession)

        firstRun.reset()
        XCTAssertEqual(firstRun.step, .login, "Signing out goes back to the sign-in step")
        XCTAssertFalse(firstRun.waitsForFirstSession)
    }

    /// An account that signs in already set up skips first run, and the wizard shows the Inbox. One that was set up in
    /// this first run stays where it is.
    func testAnAccountThatComesBackSetUpSkipsFirstRun() {
        let returning = FirstRun()
        XCTAssertTrue(returning.recovered(hasSetup: true))
        XCTAssertEqual(returning.step, .login, "The signed-out page finds the setup while it opens")
        XCTAssertFalse(returning.waitsForFirstSession)

        let onTheName = FirstRun(step: .name)
        XCTAssertTrue(onTheName.recovered(hasSetup: true))

        for step in [WizardStep.agents, .ready] {
            let partWay = FirstRun(step: step)
            XCTAssertFalse(partWay.recovered(hasSetup: true), "\(step)")
            XCTAssertEqual(partWay.step, step)
        }
    }

    // MARK: Agents

    func testEachConnectConnectsItsAgent() async {
        let installer = RecordingInstaller()
        let agents = AgentConnections(installer: installer)
        installer.connections = agents
        XCTAssertFalse(agents.hasConnected)

        await agents.connect(.claudeCode)
        await agents.connect(.codex)
        XCTAssertEqual(installer.calls, ["connect claude-code", "connect codex"])
        XCTAssertEqual(installer.whileConnecting, [.connecting, .connecting])
        XCTAssertEqual(agents.state(of: .claudeCode), .connected)
        XCTAssertEqual(agents.state(of: .codex), .connected, "Connect approves Codex's hooks itself")
        XCTAssertTrue(agents.hasConnected)

        // Codex stops trusting the hooks, and the list asks again: Codex alone no longer counts.
        installer.states[.codex] = .notConnected
        installer.states[.claudeCode] = .notConnected
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected)
        XCTAssertFalse(agents.hasConnected)
        installer.states[.claudeCode] = .connected
        await agents.refresh()

        await agents.connect(.claudeCode)
        XCTAssertEqual(installer.calls.count, 2, "Nothing connected is installed again")
    }

    /// An agent this Mac doesn't have is installed from its page first; Connect does nothing for it.
    func testAnAgentNotInstalledIsNotConnectedThroughTheHooks() async {
        let installer = RecordingInstaller()
        installer.states = [.codex: .notInstalled]
        let agents = AgentConnections(installer: installer)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notInstalled)
        XCTAssertFalse(agents.hasConnected)

        await agents.connect(.codex)
        XCTAssertTrue(installer.calls.isEmpty)
        XCTAssertEqual(agents.state(of: .codex), .notInstalled)
        XCTAssertEqual(LiveSession.Harness.codex.installPage.scheme, "https")
        XCTAssertEqual(LiveSession.Harness.claudeCode.installPage.scheme, "https")
    }

    /// Settings' Connect connects the one agent its row is for.
    func testSettingsConnectsOneAgent() async {
        let installer = RecordingInstaller()
        installer.states = [.claudeCode: .connected]
        let agents = AgentConnections(installer: installer)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected)

        await agents.connect(.codex)
        XCTAssertEqual(installer.calls, ["connect codex"])
        XCTAssertEqual(agents.state(of: .codex), .connected)
        XCTAssertEqual(agents.state(of: .claudeCode), .connected)
    }

    /// The injectable unavailable installer still reports its failure to the UI.
    func testTheUnavailableInstallerSaysItCannotConnectYet() async {
        let agents = AgentConnections(installer: UnavailableAgentHookInstaller())
        await agents.connect(.claudeCode)
        XCTAssertEqual(agents.state(of: .claudeCode), .notConnected)
        XCTAssertEqual(agents.errorMessage, "This version of Cowchat can't connect Claude Code yet.")
    }

    // MARK: The first session

    func testTheLastStepOpensOnTheFirstSessionToJoinAfterItStartsWaiting() throws {
        let sessions = LiveSessions()
        sessions.update(from: [room("already-here", minute: 0)], viewerID: "patrick")
        let firstRun = FirstRun(step: .agents, sessions: sessions)
        var opened: [String] = []
        firstRun.onFirstSession = { opened.append($0.id) }

        sessions.update(from: [room("already-here", minute: 0), room("before-ready", minute: 1)], viewerID: "patrick")
        XCTAssertTrue(opened.isEmpty, "Nothing opens before the last step")

        firstRun.agentsDone()
        sessions.update(from: [room("already-here", minute: 0), room("before-ready", minute: 1)], viewerID: "patrick")
        XCTAssertTrue(opened.isEmpty, "Sessions that were live before the wait do not count")

        sessions.update(from: [room("already-here", minute: 0), room("before-ready", minute: 1),
                               room("first-look", minute: 2)], viewerID: "patrick")
        XCTAssertEqual(opened, ["first-look"])
        XCTAssertTrue(firstRun.waitsForFirstSession, "Waiting until the account has joined the room")

        // Its room could not be opened: the wait goes on, with the reason, and the next update tries the same room.
        let first = try XCTUnwrap(firstRun.firstSession)
        let couldNotOpen = "Couldn't open your session's room. Cowchat will try again, or you can press Skip."
        firstRun.couldNotOpen(first, because: couldNotOpen)
        XCTAssertEqual(firstRun.errorMessage, couldNotOpen)
        sessions.update(from: [room("first-look", minute: 2), room("second", minute: 3)], viewerID: "patrick")
        XCTAssertEqual(opened, ["first-look", "first-look"], "Only the first one opens")
        firstRun.reconnected()
        XCTAssertEqual(opened.count, 2, "Nothing is tried again while a try is under way")

        firstRun.opened(first)
        XCTAssertFalse(firstRun.waitsForFirstSession)
        XCTAssertNil(firstRun.errorMessage)
        firstRun.reconnected()
        sessions.update(from: [room("third", minute: 4)], viewerID: "patrick")
        XCTAssertEqual(opened.count, 2)
    }

    // MARK: New room

    func testTheFriendSearchMatchesNameOrHandleAndAnEmptySearchMatchesNone() {
        let friends = [friend("chad", "Chad DePue"), friend("logan", "Logan Lamb"), friend("nico", "Nico")]
        XCTAssertEqual(FriendSearch.matches(friends, query: "").map(\.id), [])
        XCTAssertEqual(FriendSearch.matches(friends, query: "  ").map(\.id), [])
        XCTAssertEqual(FriendSearch.matches(friends, query: "chad").map(\.id), ["chad"])
        XCTAssertEqual(FriendSearch.matches(friends, query: "@Logan-L").map(\.id), ["logan"], "A handle, with its @")
        XCTAssertEqual(FriendSearch.matches(friends, query: "N").map(\.id), ["logan", "nico"],
                       "Any part of a name, in the friends list's order")
        XCTAssertEqual(FriendSearch.matches(friends, query: "dana").map(\.id), [])
    }

    func testRoomCreationInvitesTheFirstFriendAndEachOtherGetsAnInvitation() {
        let chad = friend("chad", "Chad DePue", agents: ["chad-bot"])
        let logan = friend("logan", "Logan Lamb", agents: ["logan-bot"])
        var draft = SocialRoomDraft(name: " pricing ", friendIDs: ["chad", "logan"])
        draft.proposedAgentIDs = ["chad-bot", "logan-bot"]

        let create = draft.requestBody(inviting: chad)
        XCTAssertEqual(create["name"] as? String, "pricing")
        XCTAssertEqual(create["friend_id"] as? String, "chad")
        XCTAssertEqual(create["proposed_agent_ids"] as? [String], ["chad-bot"], "Only the first friend's agents")

        let invite = draft.invitationBody(for: logan)
        XCTAssertEqual(invite["friend_id"] as? String, "logan")
        XCTAssertEqual(invite["proposed_agent_ids"] as? [String], ["logan-bot"])

        draft.friendID = "logan"
        XCTAssertEqual(draft.friendIDs, ["logan"], "Setting the one friend replaces the list")
    }
}

/// The end of first run: the first session's room opens once the account has joined it, however the room lists race
/// the session's registration (plan B5, bug 14).
@MainActor
final class FirstSessionRoomTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!
    private var defaults: UserDefaults!
    private var suite = ""

    /// The room the server made for the session as it registered, as the account's rooms list it.
    private static let listedSession = #"{"rooms":[{"room_id":"r-badges","name":"inbox-badges","owner_id":"me","kind":"session","session":{"agent_id":"s-badges","harness":"claude-code","folder":"cowchat","branch":"inbox-badges","started_at":"2026-12-07T10:00:00Z","ended_at":null}}]}"#
    /// The same room as the account's connection lists it.
    private let sessionRoom = Room(roomID: "r-badges", name: "inbox-badges", description: nil, parentID: nil,
                                   createdAt: "2026-12-07T10:00:00Z", createdBy: "me", visibility: "private",
                                   lastActivity: nil, memberCount: nil, encrypted: false)

    override func setUp() async throws {
        server = AccountServer()
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[]}"#) }
        suite = "FirstSessionRoomTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        server.close()
        defaults.removePersistentDomain(forName: suite)
    }

    private var firstRunDone: Bool {
        defaults.integer(forKey: CowchatOnboarding.completedVersionKey) >= CowchatOnboarding.currentVersion
    }

    /// Waits up to `seconds` for `condition`, letting the app's tasks run meanwhile.
    private func until(_ seconds: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// A signed-in workspace whose account connection has listed no rooms, with first run on its last step, waiting.
    private func waitingWorkspace(_ connection: MockRoomConnection) async throws -> (WorkspaceStore, ChatStore) {
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection, defaults: defaults,
                                                  credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        let store = try XCTUnwrap(workspace.accountGlobal)
        try await until { store.connectionStatus.isConnected && connection.operations.contains("listRooms") }
        try await Task.sleep(nanoseconds: 20_000_000)
        workspace.firstRun.setUp()
        workspace.firstRun.agentsDone()
        XCTAssertEqual(workspace.firstRun.step, .ready)
        XCTAssertFalse(firstRunDone)
        return (workspace, store)
    }

    /// The session registers: the server sends `session_state` for a room neither list has shown yet.
    private func register(_ connection: MockRoomConnection, state: String = "working") {
        connection.onEvent?("session_state", ["agent_id": "s-badges", "room_id": "r-badges", "state": state])
    }

    func testFirstRunEndsOnTheJoinedRoomWhenTheRoomsListIsHeldThroughTheSessionState() async throws {
        let connection = MockRoomConnection()
        let (workspace, store) = try await waitingWorkspace(connection)
        connection.listedRooms = [sessionRoom]
        connection.blocksListRooms = true
        server.hold("GET /social/v1/rooms")
        server.routes["GET /social/v1/rooms"] = { _ in (200, Self.listedSession) }

        register(connection)
        // The account connection lists its rooms for the new room, and that list is held.
        try await until { connection.operations.filter { $0 == "listRooms" }.count == 2 }
        // The account's rooms show the session, so first run opens its room while the held list is still out.
        server.release("GET /social/v1/rooms")
        try await until { workspace.liveSessions.sessions.map(\.id) == ["s-badges"] }
        try await Task.sleep(nanoseconds: 50_000_000)
        connection.resumeBlockedListRooms()

        try await until { firstRunDone }
        XCTAssertTrue(firstRunDone)
        XCTAssertNil(workspace.page, "The room shows, not the Inbox")
        XCTAssertEqual(workspace.activeServer, .accountGlobal)
        XCTAssertEqual(store.selectedRoomID, "r-badges")
        XCTAssertEqual(store.joinedRoomID, "r-badges")
        XCTAssertTrue(connection.operations.contains("join:r-badges"))
    }

    /// Reconnect pressed while the account connection's room list is held: the new connection's list doesn't wait for
    /// the old one, and first run still ends on the session's room (Codex final review 2, finding 1).
    func testReconnectWhileTheRoomsListIsHeldStillOpensTheSessionsRoom() async throws {
        let connection = MockRoomConnection()
        let (workspace, store) = try await waitingWorkspace(connection)
        connection.blocksListRooms = true
        server.routes["GET /social/v1/rooms"] = { _ in (200, Self.listedSession) }

        register(connection)
        // The list for the session's state is held, and first run's own list waits behind it.
        try await until { connection.operations.filter { $0 == "listRooms" }.count == 2 }
        try await until { workspace.liveSessions.sessions.map(\.id) == ["s-badges"] }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(firstRunDone)

        // The held list never comes back on the old connection. Reconnect, and the new connection's list answers.
        connection.blocksListRooms = false
        connection.listedRooms = [sessionRoom]
        store.reconnect()
        try await until { firstRunDone }
        XCTAssertTrue(firstRunDone)
        XCTAssertEqual(connection.operations.filter { $0 == "listRooms" }.count, 3, "The new connection listed the rooms")
        XCTAssertNil(workspace.page, "The room shows, not the Inbox")
        XCTAssertEqual(store.selectedRoomID, "r-badges")
        XCTAssertEqual(store.joinedRoomID, "r-badges")

        // The next refresh finishes, and the old list, back late, changes nothing.
        var refreshed = false
        Task { try? await store.refreshRooms(); refreshed = true }
        try await until { refreshed }
        XCTAssertTrue(refreshed, "A later refresh isn't left waiting for the old connection's list")
        connection.resumeBlockedListRooms()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(store.rooms.map(\.id), ["r-badges"])
        XCTAssertEqual(store.joinedRoomID, "r-badges")
    }

    /// A session registers while Skip's room list is out. Skip's lists then find it and queue the opening of its room,
    /// which runs after Skip has shown the Inbox and ended the wait: the Inbox stays (Codex final review 2, finding 3).
    func testASessionThatRegistersWhileSkipListsTheRoomsLeavesTheInboxShowing() async throws {
        let connection = MockRoomConnection()
        let (workspace, store) = try await waitingWorkspace(connection)
        let session = try XCTUnwrap(workspace.social.savedSession)
        connection.blocksListRooms = true
        var skipped: Bool?
        Task { skipped = await workspace.openStarter(session: session) }
        try await until { connection.operations.filter { $0 == "listRooms" }.count == 2 }

        // The session registers while Skip's list is out, so both of Skip's lists show its room.
        connection.listedRooms = [sessionRoom]
        server.routes["GET /social/v1/rooms"] = { _ in (200, Self.listedSession) }
        connection.resumeBlockedListRooms()
        try await until { skipped != nil }
        XCTAssertEqual(skipped, true)
        XCTAssertEqual(workspace.liveSessions.sessions.map(\.id), ["s-badges"], "Skip's list found the session")
        XCTAssertFalse(workspace.firstRun.waitsForFirstSession)

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(workspace.page, .inbox, "The Inbox stays")
        XCTAssertFalse(connection.operations.contains("join:r-badges"), "The session's room didn't open")
        XCTAssertNil(store.joinedRoomID)
    }

    func testAFailedJoinKeepsTheWaitWithItsErrorAndAReconnectOpensTheRoom() async throws {
        let connection = MockRoomConnection()
        let (workspace, store) = try await waitingWorkspace(connection)
        connection.listedRooms = [sessionRoom]
        connection.joinError = CowchatConnectionError.transport("The server refused the join.")
        server.routes["GET /social/v1/rooms"] = { _ in (200, Self.listedSession) }

        register(connection)
        try await until { workspace.firstRun.errorMessage != nil }
        XCTAssertEqual(workspace.firstRun.errorMessage, "Couldn't open your session's room. Cowchat will try again, "
                       + "or you can press Skip. The server refused the join.")
        XCTAssertFalse(firstRunDone)
        XCTAssertEqual(workspace.firstRun.step, .ready)
        XCTAssertTrue(workspace.firstRun.waitsForFirstSession)
        XCTAssertNil(store.joinedRoomID)
        XCTAssertNil(store.errorMessage, "The wizard shows the error, so no alert waits behind it")

        // The connection drops and comes back, and the join now works.
        connection.joinError = nil
        connection.onStatusChange?(.failed("Connection lost"))
        try await until(6) { firstRunDone }
        XCTAssertTrue(firstRunDone)
        XCTAssertNil(workspace.firstRun.errorMessage)
        XCTAssertNil(workspace.page)
        XCTAssertEqual(store.selectedRoomID, "r-badges")
        XCTAssertEqual(store.joinedRoomID, "r-badges")
    }

    func testARoomThatNeverListsKeepsTheWaitUntilASessionUpdateFindsIt() async throws {
        let connection = MockRoomConnection()
        let (workspace, store) = try await waitingWorkspace(connection)
        server.routes["GET /social/v1/rooms"] = { _ in (200, Self.listedSession) }

        register(connection)
        try await until { workspace.liveSessions.sessions.map(\.id) == ["s-badges"] }
        // The account's connection lists its rooms for the session's state and again for first run, without the room.
        try await until { connection.operations.filter { $0 == "listRooms" }.count == 3 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(firstRunDone)
        XCTAssertEqual(workspace.firstRun.step, .ready)
        XCTAssertTrue(workspace.firstRun.waitsForFirstSession)
        XCTAssertNil(workspace.firstRun.errorMessage, "Nothing failed; the room isn't there yet")
        XCTAssertEqual(workspace.page, .inbox, "No room opened under the wizard")
        XCTAssertFalse(connection.operations.contains { $0.hasPrefix("join:") })

        // The room lists, and the session's next state change tries again.
        connection.listedRooms = [sessionRoom]
        register(connection, state: "idle")
        try await until { firstRunDone }
        XCTAssertTrue(firstRunDone)
        XCTAssertEqual(store.joinedRoomID, "r-badges")
    }
}
