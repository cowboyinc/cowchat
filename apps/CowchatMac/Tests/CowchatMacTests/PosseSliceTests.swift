import XCTest
@testable import CowchatMac
@testable import CowchatKit

@MainActor
private final class PosseStubConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?

    var rooms: [Room]
    var historyByRoomID: [String: [ChatMessage]]
    var redeemedTokens: [String] = []
    var redeemRoomID: String?

    init(rooms: [Room] = [], historyByRoomID: [String: [ChatMessage]] = [:]) {
        self.rooms = rooms
        self.historyByRoomID = historyByRoomID
    }

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        CowchatRegistration(agentID: agentID)
    }
    func listRooms() async throws -> [Room] { rooms }
    func listAgents(roomID: String) async throws -> [AgentPresence] { [] }
    func createRoom(name: String, description: String?, parentID: String?, isPublic: Bool) async throws -> Room {
        throw CancellationError()
    }
    func rename(roomID: String, name: String) async throws -> Room { throw CancellationError() }
    func destroy(roomID: String) async throws {}
    func createInvite(roomID: String, singleUse: Bool) async throws -> String { throw CancellationError() }
    func listInvites(roomID: String) async throws -> [RoomInvite] { [] }
    func revokeInvite(inviteID: String) async throws {}
    func redeemInvite(token: String) async throws -> String {
        redeemedTokens.append(token)
        guard let redeemRoomID else { throw CowchatConnectionError.invalidResponse }
        return redeemRoomID
    }
    func join(roomID: String) async throws {}
    func leave(roomID: String) async throws {}
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] {
        historyByRoomID[roomID] ?? []
    }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        throw CancellationError()
    }
    func disconnect() {}
}

private final class PosseInMemoryCredentialStore: CowchatCredentialStore {
    private var values: [String: String] = [:]

    func credential(for account: String) throws -> String? { values[account] }

    func setCredential(_ credential: String?, for account: String) throws {
        values[account] = credential
    }
}

final class PosseSliceTests: XCTestCase {
    func testRoomLocalPreferencesRoundTripsRoomNotificationsAndIsolatesScopes() {
        let suite = "PosseSliceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let scopeA = RoomLocalPreferences(defaults: defaults, scope: "cloud-a")
        let scopeB = RoomLocalPreferences(defaults: defaults, scope: "cloud-b")

        let pref = RoomNotificationPreference(mode: .mentionsOnly, watchedActors: ["@Scout", "quant"])
        scopeA.saveRoomNotifications(["trading-desk": pref])

        let reloadedA = RoomLocalPreferences(defaults: defaults, scope: "cloud-a")
        XCTAssertEqual(reloadedA.roomNotifications["trading-desk"], pref)
        XCTAssertEqual(reloadedA.roomNotifications["trading-desk"]?.watchedActors, ["scout", "quant"])
        XCTAssertTrue(scopeB.roomNotifications.isEmpty)
    }

    func testSidebarPlaceIconShowsPosseWhenConnectedAndSwapsWhenDown() {
        XCTAssertEqual(
            SidebarPlaceIcon.icon(place: .online, isLocalServer: false, connection: .up, isPosse: true),
            .posse
        )
        XCTAssertEqual(
            SidebarPlaceIcon.icon(place: .online, isLocalServer: false, connection: .offline, isPosse: true),
            .onlineDown
        )
        XCTAssertEqual(
            SidebarPlaceIcon.icon(place: .online, isLocalServer: false, connection: .failed, isPosse: true),
            .onlineFailed
        )
        XCTAssertEqual(SidebarPlaceIcon.posse.help(connection: .up), "Posse")
        XCTAssertFalse(SidebarPlaceIcon.posse.isDown)
    }

    func testLocalRoomNotificationsSuppressesOnlyWhenRoomAndAppAreActive() {
        let room = Room(
            roomID: "trading-desk",
            name: "Trading desk",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:05:00Z",
            memberCount: 2,
            encrypted: true,
            kind: "posse"
        )
        let message = ChatMessage(
            messageID: "m1",
            roomID: room.id,
            agentID: "posse-door",
            agentName: "posse",
            content: "cow1:encrypted",
            timestamp: "2026-12-07T12:05:00Z",
            seq: 1
        )
        let preference = RoomNotificationPreference(mode: .mentionsOnly, watchedActors: ["scout"])

        // Active app + active room -> suppressed
        XCTAssertNil(LocalRoomNotifications.buildNotification(
            message: message,
            decryptedText: "scout: Minutes out. Hawkish surprise.",
            room: room,
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            preference: preference,
            isRoomActive: true,
            isAppActive: true
        ))

        // Backgrounded app -> delivered
        let background = LocalRoomNotifications.buildNotification(
            message: message,
            decryptedText: "scout: Minutes out. Hawkish surprise.",
            room: room,
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            preference: preference,
            isRoomActive: true,
            isAppActive: false
        )
        XCTAssertEqual(background?.title, "Trading desk")
        XCTAssertEqual(background?.body, "scout: Minutes out. Hawkish surprise.")

        // Active app but user is on another room -> delivered
        let otherRoom = LocalRoomNotifications.buildNotification(
            message: message,
            decryptedText: "scout: Minutes out. Hawkish surprise.",
            room: room,
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            preference: preference,
            isRoomActive: false,
            isAppActive: true
        )
        XCTAssertEqual(otherRoom?.body, "scout: Minutes out. Hawkish surprise.")
    }

    @MainActor
    func testKeylessInviteRedeemMintsKeySavesRoomKeyConnectsAndDecrypts() async throws {
        let suite = "PosseSliceTests.Keyless.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let profileCredentials = PosseInMemoryCredentialStore()
        let roomCredentials = PosseInMemoryCredentialStore()
        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: profileCredentials)
        let roomSecret = "ck_trading_desk_secret"
        let posseRoom = Room(
            roomID: "room-trading-desk",
            name: "Trading desk",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:05:00Z",
            memberCount: 2,
            encrypted: true,
            kind: "posse"
        )
        let ciphertext = try RoomCrypto.encrypt(
            "scout: Minutes out. Hawkish surprise.",
            secret: roomSecret,
            roomID: posseRoom.id
        )
        let encryptedMessage = ChatMessage(
            messageID: "m-enc",
            roomID: posseRoom.id,
            agentID: "posse-door",
            agentName: "posse",
            content: ciphertext,
            timestamp: "2026-12-07T12:05:00Z",
            seq: 1
        )
        let globalConnection = PosseStubConnection(
            rooms: [posseRoom],
            historyByRoomID: [posseRoom.id: [encryptedMessage]]
        )

        var redeemedCalls: [(URL, String)] = []
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: nil,
            makeGlobalStore: { profile, configError in
                ChatStore(
                    connection: globalConnection,
                    defaults: defaults,
                    connectionProfile: profile,
                    connectionPreferences: preferences,
                    roomCredentialStore: roomCredentials,
                    connectionConfigurationError: configError
                )
            },
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { url, token in
                redeemedCalls.append((url, token))
                return RedeemedInvite(
                    apiKey: "ckey_minted_for_mia",
                    roomID: posseRoom.id,
                    roomName: posseRoom.name
                )
            }
        )

        XCTAssertNil(workspace.global)
        XCTAssertTrue(workspace.canRedeemInvite)

        let pastedPrompt = """
        You're joining "Trading desk", a Cowboy posse: AI actors that work together.
        Setup (run once):
          cowchat invites redeem cinv_mia_7Qx
          export COWCHAT_ROOM_KEY=\(roomSecret)        # the room is encrypted
        """

        try await workspace.redeemInvite(pastedPrompt)

        XCTAssertEqual(redeemedCalls.count, 1)
        XCTAssertEqual(redeemedCalls[0].0.path, "/api/invites/redeem")
        XCTAssertEqual(redeemedCalls[0].1, "cinv_mia_7Qx")

        let globalStore = try XCTUnwrap(workspace.global)
        XCTAssertEqual(workspace.activeServer, .global)
        XCTAssertEqual(globalStore.selectedRoomID, posseRoom.id)
        XCTAssertTrue(globalStore.unlockedRoomIDs.contains(posseRoom.id))
        XCTAssertEqual(try preferences.loadConfiguredCloudProfile()?.apiKey, "ckey_minted_for_mia")
        XCTAssertTrue(preferences.isGlobalEnabled())

        // Encrypted message in history decrypts immediately without prompting for a room key
        let displayed = globalStore.displayMessage(encryptedMessage)
        XCTAssertEqual(displayed.content, "scout: Minutes out. Hawkish surprise.")

        // Default notification preference for posse room is mentions-only
        XCTAssertEqual(globalStore.notificationPreference(for: posseRoom).mode, .mentionsOnly)
        XCTAssertTrue(workspace.sidebarRooms.first(where: { $0.room.id == posseRoom.id })?.isPosse == true)
    }

    @MainActor
    func testAuthenticatedRedeemWithExplicitRoomKeySavesKeyAndOpensRoom() async throws {
        let suite = "PosseSliceTests.Auth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let roomCredentials = PosseInMemoryCredentialStore()
        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-key")
        )
        let posseRoom = Room(
            roomID: "room-posse-2",
            name: "Macro",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:05:00Z",
            memberCount: 2,
            encrypted: true,
            kind: "posse"
        )
        let conn = PosseStubConnection(rooms: [posseRoom])
        conn.redeemRoomID = posseRoom.id
        let globalStore = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: roomCredentials
        )
        await globalStore.connect()

        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: globalStore,
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                XCTFail("Keyless HTTP redeem should not be called when global key is already configured")
                throw InviteRedeemError.invalidInvite
            }
        )

        try await workspace.joinWithCode("cinv_existing_key_token", roomKey: "ck_explicit_secret")

        XCTAssertEqual(conn.redeemedTokens, ["cinv_existing_key_token"])
        XCTAssertEqual(workspace.activeServer, .global)
        XCTAssertEqual(globalStore.selectedRoomID, posseRoom.id)
        XCTAssertTrue(globalStore.unlockedRoomIDs.contains(posseRoom.id))
        let storedSecret = try roomCredentials.credential(
            for: RoomCrypto.credentialAccount(profile: profile, roomID: posseRoom.id)
        )
        XCTAssertEqual(storedSecret, "ck_explicit_secret")
    }
}
