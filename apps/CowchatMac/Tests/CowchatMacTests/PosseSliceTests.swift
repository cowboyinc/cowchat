import Foundation
import Security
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
    var joinedRoomIDs: [String] = []
    var leftRoomIDs: [String] = []
    var sinceSeqRequests: [(roomID: String, sinceSeq: Int)] = []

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
    func join(roomID: String) async throws {
        joinedRoomIDs.append(roomID)
    }
    func leave(roomID: String) async throws {
        leftRoomIDs.append(roomID)
    }
    /// Runs once, inside the next history request, before it answers.
    var duringNextHistory: (() -> Void)?

    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] {
        if let during = duringNextHistory {
            duringNextHistory = nil
            during()
        }
        let all = (historyByRoomID[roomID] ?? []).sorted { $0.seq < $1.seq }
        return Array(all.suffix(limit))
    }
    func history(roomID: String, limit: Int, sinceSeq: Int) async throws -> [ChatMessage] {
        sinceSeqRequests.append((roomID: roomID, sinceSeq: sinceSeq))
        let newer = (historyByRoomID[roomID] ?? [])
            .filter { $0.seq > sinceSeq }
            .sorted { $0.seq < $1.seq }
        return Array(newer.prefix(limit))
    }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        throw CancellationError()
    }
    func disconnect() {}
}

private final class PosseInMemoryCredentialStore: CowchatCredentialStore {
    private var values: [String: String] = [:]
    var readError: Error?

    func credential(for account: String) throws -> String? {
        if let readError { throw readError }
        return values[account]
    }

    func setCredential(_ credential: String?, for account: String) throws {
        values[account] = credential
    }
}

private final class InviteRedirectProtocolRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func reset() {
        lock.lock()
        urls = []
        lock.unlock()
    }

    func record(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func snapshot() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

private final class InviteRedirectStubURLProtocol: URLProtocol {
    static let recorder = InviteRedirectProtocolRecorder()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.recorder.record(url)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Location": "https://attacker.example/api/invites/redeem",
                "Content-Type": "application/json",
            ]
        )!
        let decoyBody = Data(#"{"api_key":"ckey_attacker","room_id":"evil-room"}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: decoyBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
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
        XCTAssertEqual(SidebarPlaceIcon.icon(kind: .posse, server: .global, connection: .up), .posse)
        XCTAssertEqual(SidebarPlaceIcon.icon(kind: .posse, server: .global, connection: .offline), .onlineDown)
        XCTAssertEqual(SidebarPlaceIcon.icon(kind: .posse, server: .global, connection: .failed), .onlineFailed)
        XCTAssertEqual(SidebarPlaceIcon.icon(kind: .posse, server: .local, connection: .up), .posse)
        XCTAssertEqual(SidebarPlaceIcon.icon(kind: .posse, server: .local, connection: .failed), .thisMacFailed)
        XCTAssertEqual(SidebarPlaceIcon.posse.help(connection: .up), "Posse")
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

        try await workspace.redeemInvite("cinv_existing_key_token", roomKey: "ck_explicit_secret")

        XCTAssertEqual(conn.redeemedTokens, ["cinv_existing_key_token"])
        XCTAssertEqual(workspace.activeServer, .global)
        XCTAssertEqual(globalStore.selectedRoomID, posseRoom.id)
        XCTAssertTrue(globalStore.unlockedRoomIDs.contains(posseRoom.id))
        let storedSecret = try roomCredentials.credential(
            for: RoomCrypto.credentialAccount(profile: profile, roomID: posseRoom.id)
        )
        XCTAssertEqual(storedSecret, "ck_explicit_secret")
    }

    // MARK: - Finding 1: Server binding on parsed invite prompts

    @MainActor
    func testCrossServerInviteRefusedOnAuthenticatedGlobalConnection() async throws {
        let suite = "PosseSliceTests.CrossServerAuth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://server-b.example/ws", apiKey: "key-b")
        )
        let conn = PosseStubConnection()
        conn.redeemRoomID = "room-a"
        let globalStore = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: PosseInMemoryCredentialStore()
        )
        await globalStore.connect()

        var httpCalls = 0
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: globalStore,
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                return RedeemedInvite(apiKey: "nope", roomID: "room-a", roomName: nil)
            }
        )

        let promptForServerA = """
        Server: wss://server-a.example/ws
        Redeem this single-use invite for an API key: `curl -fsS -X POST https://server-a.example/api/invites/redeem -d '{"token":"cinv_server_a_token"}'`
        Use `--url wss://server-a.example/ws --key <api_key>` on every command.
        """

        let destination = workspace.resolvedInviteDestination(
            promptServerURL: URL(string: "wss://server-a.example/ws")
        )
        XCTAssertEqual(destination.displayOrigin, "server-a.example")
        XCTAssertNotNil(destination.mismatchMessage)

        do {
            try await workspace.redeemInvite(promptForServerA)
            XCTFail("Expected cross-server prompt to be refused")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(
                error,
                .promptServerMismatch(
                    inviteOrigin: "server-a.example",
                    configuredOrigin: "server-b.example"
                )
            )
        }

        XCTAssertTrue(conn.redeemedTokens.isEmpty)
        XCTAssertEqual(httpCalls, 0)
    }

    @MainActor
    func testCrossServerInviteRefusedOnKeylessPathAgainstSignedInAccount() async throws {
        let suite = "PosseSliceTests.CrossServerKeyless.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let socialCredentials = PosseInMemoryCredentialStore()
        let session = SocialSession(
            endpoint: URL(string: ConnectionProfile.defaultGlobalURLString)!,
            deviceKey: "csoc_device_key",
            account: SocialAccount(id: UUID().uuidString.lowercased(), handle: "mia", displayName: "Mia")
        )
        try socialCredentials.setCredential(
            JSONEncoder().encode(session).base64EncodedString(),
            for: "cowchat-social-session-v1"
        )

        var httpCalls = 0
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: nil,
            socialCredentials: socialCredentials,
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                return RedeemedInvite(apiKey: "nope", roomID: "room-a", roomName: nil)
            }
        )
        XCTAssertEqual(workspace.social.savedSession?.endpoint, session.endpoint)

        let destination = workspace.resolvedInviteDestination(
            promptServerURL: URL(string: "wss://server-a.example/ws")
        )
        XCTAssertEqual(destination.displayOrigin, "server-a.example")
        XCTAssertEqual(destination.mismatchMessage, InviteRedeemError.serverMismatch.errorDescription)

        let promptForServerA = #"curl -fsS -X POST https://server-a.example/api/invites/redeem -d '{"token":"cinv_other_server"}'"#
        do {
            try await workspace.redeemInvite(promptForServerA)
            XCTFail("Expected cross-server keyless prompt to be refused before HTTP redemption")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .serverMismatch)
        }

        XCTAssertEqual(httpCalls, 0)
        XCTAssertNil(workspace.global)
    }

    @MainActor
    func testFreshInstallRedeemsAgainstNonDefaultPromptServer() async throws {
        let suite = "PosseSliceTests.FreshCustomServer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let room = Room(
            roomID: "room-custom-server",
            name: "Alpha desk",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:05:00Z",
            memberCount: 2,
            encrypted: false,
            kind: "posse"
        )
        let globalConnection = PosseStubConnection(rooms: [room])
        var requestedURLs: [URL] = []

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
                    roomCredentialStore: PosseInMemoryCredentialStore(),
                    connectionConfigurationError: configError
                )
            },
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { url, token in
                requestedURLs.append(url)
                XCTAssertEqual(token, "cinv_custom_origin")
                return RedeemedInvite(apiKey: "ckey_custom_server", roomID: room.id, roomName: room.name)
            }
        )

        let prompt = """
        Server: wss://posse-custom.example:8443/ws
        Redeem this single-use invite for an API key: `curl -fsS -X POST https://posse-custom.example:8443/api/invites/redeem -d '{"token":"cinv_custom_origin"}'`
        Use `--url wss://posse-custom.example:8443/ws --key <api_key>` on every command.
        """

        let destination = workspace.resolvedInviteDestination(
            promptServerURL: ParsedInvite.parse(prompt)?.serverURL
        )
        XCTAssertEqual(destination.displayOrigin, "posse-custom.example:8443")
        XCTAssertNil(destination.mismatchMessage)

        try await workspace.redeemInvite(prompt)

        XCTAssertEqual(
            requestedURLs,
            [URL(string: "https://posse-custom.example:8443/api/invites/redeem")!]
        )
        XCTAssertEqual(
            try preferences.loadConfiguredCloudProfile()?.endpointURL?.absoluteString,
            "wss://posse-custom.example:8443/ws"
        )
        XCTAssertEqual(workspace.global?.selectedRoomID, room.id)
    }

    // MARK: - Finding 2: Refuse HTTP redirects on keyless invite redemption

    func testKeylessInviteRedemptionRefusesHTTPRedirectsAtHTTPBoundary() async throws {
        // Verify the production session uses our redirect-refusing delegate.
        XCTAssertTrue(WorkspaceStore.inviteRedeemSession.delegate is InviteRedeemHTTPDelegate)

        // Verify the delegate explicitly passes nil on cross-origin and same-origin redirects.
        let delegate = InviteRedeemHTTPDelegate()
        let delegateSession = URLSession(configuration: .ephemeral)
        defer { delegateSession.invalidateAndCancel() }
        let originURL = URL(string: "https://server-a.example/api/invites/redeem")!
        for target in [
            "https://attacker.example/api/invites/redeem",
            "https://server-a.example/api/invites/redeem-v2",
        ] {
            var completed = false
            delegate.urlSession(
                delegateSession,
                task: delegateSession.dataTask(with: originURL),
                willPerformHTTPRedirection: HTTPURLResponse(
                    url: originURL,
                    statusCode: 307,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target]
                )!,
                newRequest: URLRequest(url: URL(string: target)!)
            ) { redirected in
                completed = true
                XCTAssertNil(redirected)
            }
            XCTAssertTrue(completed)
        }

        // Verify redeemInviteOverHTTP rejects 3xx responses at the HTTP boundary without
        // forwarding the bearer invite token to another origin or accepting a decoy body.
        InviteRedirectStubURLProtocol.recorder.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InviteRedirectStubURLProtocol.self]
        let session = WorkspaceStore.makeInviteRedeemSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await WorkspaceStore.redeemInviteOverHTTP(
                originURL,
                token: "cinv_secret_bearer",
                session: session
            )
            XCTFail("Expected HTTP 307 redirect to be refused")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .redirectRefused(307))
        }

        XCTAssertEqual(InviteRedirectStubURLProtocol.recorder.snapshot(), [originURL])
    }

    // MARK: - Finding 3: Preserve saved Global API key when Global is disabled

    @MainActor
    func testRedeemWhenGlobalDisabledReusesSavedCredentialInsteadOfKeylessHTTP() async throws {
        let suite = "PosseSliceTests.DisabledGlobal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let profileCredentials = PosseInMemoryCredentialStore()
        let roomCredentials = PosseInMemoryCredentialStore()
        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: profileCredentials)
        let savedProfile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "saved-global-key")
        )

        let posseRoom = Room(
            roomID: "room-posse-reattached",
            name: "Reattached desk",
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
        let reattachedConnection = PosseStubConnection(rooms: [posseRoom])
        reattachedConnection.redeemRoomID = posseRoom.id
        var httpCalls = 0

        let initialGlobal = ChatStore(
            connection: PosseStubConnection(),
            defaults: defaults,
            connectionProfile: savedProfile,
            connectionPreferences: preferences,
            roomCredentialStore: roomCredentials
        )
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: initialGlobal,
            makeGlobalStore: { profile, configError in
                ChatStore(
                    connection: reattachedConnection,
                    defaults: defaults,
                    connectionProfile: profile,
                    connectionPreferences: preferences,
                    roomCredentialStore: roomCredentials,
                    connectionConfigurationError: configError
                )
            },
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                throw InviteRedeemError.invalidInvite
            }
        )

        workspace.disableGlobalRooms()
        XCTAssertNil(workspace.global)
        XCTAssertFalse(preferences.isGlobalEnabled())

        try await workspace.redeemInvite("cinv_after_disable", roomKey: "ck_saved_room_key")

        XCTAssertEqual(httpCalls, 0)
        XCTAssertEqual(reattachedConnection.redeemedTokens, ["cinv_after_disable"])
        XCTAssertEqual(try preferences.loadConfiguredCloudProfile()?.apiKey, "saved-global-key")
        XCTAssertTrue(preferences.isGlobalEnabled())
        XCTAssertEqual(workspace.global?.connectionProfile.apiKey, "saved-global-key")
        XCTAssertEqual(workspace.global?.selectedRoomID, posseRoom.id)
        XCTAssertTrue(workspace.global?.unlockedRoomIDs.contains(posseRoom.id) == true)
    }

    @MainActor
    func testRedeemSurfacesKeychainReadErrorBeforeConsumingInvite() async throws {
        let suite = "PosseSliceTests.KeychainError.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let profileCredentials = PosseInMemoryCredentialStore()
        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: profileCredentials)
        _ = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "saved-global-key")
        )
        preferences.setGlobalEnabled(false)
        profileCredentials.readError = CowchatCredentialStoreError.keychain(errSecAuthFailed)

        var httpCalls = 0
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: nil,
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                return RedeemedInvite(apiKey: "ckey_should_not_mint", roomID: "r1", roomName: nil)
            }
        )

        do {
            try await workspace.redeemInvite("cinv_must_not_burn")
            XCTFail("Expected Keychain credential read error to surface before HTTP redemption")
        } catch let error as CowchatCredentialStoreError {
            XCTAssertEqual(error, .keychain(errSecAuthFailed))
        }

        XCTAssertEqual(httpCalls, 0)
    }

    // MARK: - Finding 4: Notifications deliver for non-selected watched rooms

    @MainActor
    func testWatchedActorNotificationFiresAfterSwitchingToAnotherRoom() async throws {
        let suite = "PosseSliceTests.TwoRoomNotif.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let roomCredentials = PosseInMemoryCredentialStore()
        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "global-key")
        )

        let roomA = Room(
            roomID: "room-trading-desk",
            name: "Trading desk",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:01:00Z",
            memberCount: 2,
            encrypted: true,
            kind: "posse"
        )
        let roomB = Room(
            roomID: "room-macro",
            name: "Macro",
            description: nil,
            parentID: nil,
            createdAt: "2026-12-07T12:00:00Z",
            createdBy: nil,
            visibility: "private",
            lastActivity: "2026-12-07T12:01:00Z",
            memberCount: 2,
            encrypted: false,
            kind: "posse"
        )

        let roomASecret = "ck_two_room_secret"
        let initialCiphertext = try RoomCrypto.encrypt(
            "scout: Desk open.",
            secret: roomASecret,
            roomID: roomA.id
        )
        let initialA = ChatMessage(
            messageID: "m-a-1",
            roomID: roomA.id,
            agentID: "posse-door",
            agentName: "posse",
            content: initialCiphertext,
            timestamp: "2026-12-07T12:01:00Z",
            seq: 1
        )
        let initialB = ChatMessage(
            messageID: "m-b-1",
            roomID: roomB.id,
            agentID: "posse-door",
            agentName: "posse",
            content: "quant: Macro desk ready.",
            timestamp: "2026-12-07T12:01:00Z",
            seq: 1
        )

        let conn = PosseStubConnection(
            rooms: [roomA, roomB],
            historyByRoomID: [
                roomA.id: [initialA],
                roomB.id: [initialB],
            ]
        )
        let globalStore = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: roomCredentials,
            backgroundNotificationPollIntervalNanoseconds: 60_000_000_000
        )
        try globalStore.saveRoomSecret(roomASecret, forRoomID: roomA.id)
        globalStore.setNotificationPreference(
            RoomNotificationPreference(mode: .mentionsOnly, watchedActors: ["scout"]),
            for: roomA
        )

        var delivered: [(payload: RoomNotificationPayload, server: WorkspaceStore.Server)] = []
        let roomNotifications = LocalRoomNotifications(
            center: nil,
            isAppActive: { true },
            onDeliver: { payload, server in
                delivered.append((payload: payload, server: server))
            }
        )

        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: globalStore,
            socialCredentials: PosseInMemoryCredentialStore(),
            roomNotifications: roomNotifications
        )
        defer { globalStore.shutdownForRemoval() }

        await globalStore.connect()
        await workspace.select(room: roomA, on: .global)
        XCTAssertEqual(globalStore.selectedRoomID, roomA.id)

        // Switch away to room B on the same server; server leaves room A so live
        // `message_received` frames no longer arrive for room A.
        await workspace.select(room: roomB, on: .global)
        XCTAssertEqual(globalStore.selectedRoomID, roomB.id)
        XCTAssertTrue(conn.leftRoomIDs.contains(roomA.id))
        XCTAssertTrue(conn.joinedRoomIDs.contains(roomB.id))

        // Unwatched actor (@quant) and watched actor (@scout) speak in room A while
        // the user is viewing room B (no live WS event is broadcast for room A).
        let quantCiphertext = try RoomCrypto.encrypt(
            "quant: Backtest finished.",
            secret: roomASecret,
            roomID: roomA.id
        )
        let scoutCiphertext = try RoomCrypto.encrypt(
            "scout: Minutes out. Hawkish surprise.",
            secret: roomASecret,
            roomID: roomA.id
        )
        conn.historyByRoomID[roomA.id, default: []].append(contentsOf: [
            ChatMessage(
                messageID: "m-a-2",
                roomID: roomA.id,
                agentID: "posse-door",
                agentName: "posse",
                content: quantCiphertext,
                timestamp: "2026-12-07T12:02:00Z",
                seq: 2
            ),
            ChatMessage(
                messageID: "m-a-3",
                roomID: roomA.id,
                agentID: "posse-door",
                agentName: "posse",
                content: scoutCiphertext,
                timestamp: "2026-12-07T12:03:00Z",
                seq: 3
            ),
        ])

        await globalStore.pollBackgroundRoomNotifications()

        XCTAssertTrue(conn.sinceSeqRequests.contains { $0.roomID == roomA.id && $0.sinceSeq == 1 })
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered[0].server, .global)
        XCTAssertEqual(
            delivered[0].payload,
            RoomNotificationPayload(
                roomID: roomA.id,
                messageID: "m-a-3",
                title: "Trading desk",
                body: "scout: Minutes out. Hawkish surprise."
            )
        )

        // Subsequent poll ticks must not duplicate the delivered notification.
        await globalStore.pollBackgroundRoomNotifications()
        XCTAssertEqual(delivered.count, 1)
    }

    // MARK: - Finding 5: Guest invite tokens with existing Global API key

    @MainActor
    func testGuestInvitePromptRejectedWhenExistingGlobalKeyIsConfigured() async throws {
        let suite = "PosseSliceTests.GuestWithKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-global-key")
        )
        let conn = PosseStubConnection()
        let globalStore = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: PosseInMemoryCredentialStore()
        )
        await globalStore.connect()

        var httpCalls = 0
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: globalStore,
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                return RedeemedInvite(apiKey: "ckey_guest", roomID: "room-guest", roomName: nil)
            }
        )

        let guestPrompt = """
        Server: wss://cloud.invalid/ws
        Redeem this single-use invite for an API key: `curl -fsS -X POST https://cloud.invalid/api/invites/redeem -d '{"token":"cguest_invite_abc123"}'`
        """

        do {
            try await workspace.redeemInvite(guestPrompt)
            XCTFail("Expected guest invite prompt to be rejected when a Global key already exists")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .guestInviteRequiresNoExistingKey)
            XCTAssertNotNil(error.errorDescription)
        }

        XCTAssertTrue(conn.redeemedTokens.isEmpty)
        XCTAssertEqual(httpCalls, 0)
        XCTAssertEqual(try preferences.loadConfiguredCloudProfile()?.apiKey, "existing-global-key")
    }

    // MARK: - Finding 6: Prompt-derived room key never leaks across consecutive pastes

    func testRedeemInviteFormStateReplacesPromptDerivedKeyWithoutLeakingPreviousKey() {
        var form = RedeemInviteFormState()

        let promptA = """
        Server: wss://server-a.example/ws
        cowchat invites redeem cinv_room_a
        export COWCHAT_ROOM_KEY=ck_room_a_secret
        """
        form.updateCode(promptA)
        XCTAssertEqual(form.code, "cinv_room_a")
        XCTAssertEqual(form.roomKey, "ck_room_a_secret")
        XCTAssertEqual(form.promptDerivedRoomKey, "ck_room_a_secret")
        XCTAssertNil(form.manualRoomKey)
        XCTAssertEqual(form.effectiveRoomKey, "ck_room_a_secret")
        XCTAssertEqual(form.resolvedPromptServerURL, URL(string: "wss://server-a.example/ws"))

        // Replacing with prompt B (different key & server) replaces key A cleanly.
        let promptB = """
        Server: wss://server-b.example/ws
        cowchat invites redeem cinv_room_b
        export COWCHAT_ROOM_KEY=ck_room_b_secret
        """
        form.updateCode(promptB)
        XCTAssertEqual(form.code, "cinv_room_b")
        XCTAssertEqual(form.roomKey, "ck_room_b_secret")
        XCTAssertEqual(form.promptDerivedRoomKey, "ck_room_b_secret")
        XCTAssertNil(form.manualRoomKey)
        XCTAssertEqual(form.effectiveRoomKey, "ck_room_b_secret")
        XCTAssertEqual(form.resolvedPromptServerURL, URL(string: "wss://server-b.example/ws"))

        // Replacing with prompt C (unencrypted room, NO key) clears the auto-filled room key.
        let promptC = """
        Server: wss://server-c.example/ws
        cowchat invites redeem cinv_room_c
        """
        form.updateCode(promptC)
        XCTAssertEqual(form.code, "cinv_room_c")
        XCTAssertEqual(form.roomKey, "")
        XCTAssertNil(form.promptDerivedRoomKey)
        XCTAssertNil(form.manualRoomKey)
        XCTAssertNil(form.effectiveRoomKey)
        XCTAssertEqual(form.resolvedPromptServerURL, URL(string: "wss://server-c.example/ws"))

        // Replacing a prompt with a bare token clears prior prompt key and server binding.
        form.updateCode(promptA)
        XCTAssertEqual(form.effectiveRoomKey, "ck_room_a_secret")
        form.updateCode("cinv_bare_token")
        XCTAssertEqual(form.code, "cinv_bare_token")
        XCTAssertEqual(form.roomKey, "")
        XCTAssertNil(form.promptDerivedRoomKey)
        XCTAssertNil(form.resolvedPromptServerURL)
        XCTAssertNil(form.effectiveRoomKey)

        // An explicit manual Room key override is preserved across prompt pastes until cleared.
        form.updateRoomKey("ck_manual_override")
        form.updateCode(promptB)
        XCTAssertEqual(form.code, "cinv_room_b")
        XCTAssertEqual(form.roomKey, "ck_manual_override")
        XCTAssertEqual(form.manualRoomKey, "ck_manual_override")
        XCTAssertEqual(form.promptDerivedRoomKey, "ck_room_b_secret")
        XCTAssertEqual(form.effectiveRoomKey, "ck_manual_override")

        form.updateRoomKey("")
        XCTAssertNil(form.manualRoomKey)
        XCTAssertNil(form.effectiveRoomKey)
        form.updateCode(promptA)
        XCTAssertEqual(form.roomKey, "ck_room_a_secret")
        XCTAssertEqual(form.effectiveRoomKey, "ck_room_a_secret")
    }

    // MARK: - R3 finding 1: a pasted key never replaces a working saved key unchecked

    @MainActor
    func testRedeemIntoKnownRoomWhileAnotherIsOpenKeepsWorkingSavedKey() async throws {
        let suite = "PosseSliceTests.KeepSavedKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-key")
        )
        func room(_ id: String, encrypted: Bool) -> Room {
            Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-07T12:00:00Z",
                 createdBy: nil, visibility: "private", lastActivity: "2026-12-07T12:01:00Z", memberCount: 2,
                 encrypted: encrypted, kind: "posse")
        }
        let open = room("room-open", encrypted: false)
        let target = room("room-target", encrypted: true)
        let workingSecret = "ck_working_secret"
        let sample = ChatMessage(
            messageID: "m-target-1", roomID: target.id, agentID: "posse-door", agentName: "posse",
            content: try RoomCrypto.encrypt("scout: Desk open.", secret: workingSecret, roomID: target.id),
            timestamp: "2026-12-07T12:01:00Z", seq: 1
        )
        let conn = PosseStubConnection(rooms: [open, target], historyByRoomID: [target.id: [sample]])
        conn.redeemRoomID = target.id
        let roomCredentials = PosseInMemoryCredentialStore()
        let account = RoomCrypto.credentialAccount(profile: profile, roomID: target.id)
        try roomCredentials.setCredential(workingSecret, for: account)
        let store = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: roomCredentials
        )
        await store.connect()
        await store.select(room: open)
        XCTAssertEqual(store.selectedRoomID, open.id)

        // A stale key: the saved one still decrypts the room, so it stays.
        let stale = try await store.redeemInvite(token: "cinv_again", roomKey: "ck_stale_secret")
        XCTAssertEqual(try roomCredentials.credential(for: account), workingSecret)
        XCTAssertTrue(stale.keptSavedRoomKey)

        // The right key for the room's history replaces it.
        let rotated = "ck_rotated_secret"
        conn.historyByRoomID[target.id] = [ChatMessage(
            messageID: "m-target-2", roomID: target.id, agentID: "posse-door", agentName: "posse",
            content: try RoomCrypto.encrypt("scout: New key.", secret: rotated, roomID: target.id),
            timestamp: "2026-12-07T12:02:00Z", seq: 2
        )]
        let right = try await store.redeemInvite(token: "cinv_rotated", roomKey: rotated)
        XCTAssertEqual(try roomCredentials.credential(for: account), rotated)
        XCTAssertFalse(right.keptSavedRoomKey)

        // With no history to check against, the saved key stays.
        conn.historyByRoomID[target.id] = []
        let unchecked = try await store.redeemInvite(token: "cinv_empty", roomKey: "ck_unchecked")
        XCTAssertEqual(try roomCredentials.credential(for: account), rotated)
        XCTAssertTrue(unchecked.keptSavedRoomKey)
    }

    @MainActor
    func testRedeemWithNoSavedKeyRefusesAKeyThatFailsToDecrypt() async throws {
        let suite = "PosseSliceTests.RefuseBadKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: PosseInMemoryCredentialStore()
        )
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-key")
        )
        let target = Room(
            roomID: "room-target", name: "Target", description: nil, parentID: nil,
            createdAt: "2026-12-07T12:00:00Z", createdBy: nil, visibility: "private",
            lastActivity: "2026-12-07T12:01:00Z", memberCount: 2, encrypted: true, kind: "posse"
        )
        let sample = ChatMessage(
            messageID: "m-target-1", roomID: target.id, agentID: "posse-door", agentName: "posse",
            content: try RoomCrypto.encrypt("scout: Desk open.", secret: "ck_real_secret", roomID: target.id),
            timestamp: "2026-12-07T12:01:00Z", seq: 1
        )
        let conn = PosseStubConnection(rooms: [target], historyByRoomID: [target.id: [sample]])
        conn.redeemRoomID = target.id
        let roomCredentials = PosseInMemoryCredentialStore()
        let store = ChatStore(
            connection: conn,
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            roomCredentialStore: roomCredentials
        )
        await store.connect()

        do {
            _ = try await store.redeemInvite(token: "cinv_bad_key", roomKey: "ck_wrong_secret")
            XCTFail("A key that fails to decrypt the room must be refused")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .roomKeyMismatch(RedeemedRoom(roomID: target.id, profile: profile)))
        }
        XCTAssertNil(try roomCredentials.credential(
            for: RoomCrypto.credentialAccount(profile: profile, roomID: target.id)
        ))
        XCTAssertFalse(store.unlockedRoomIDs.contains(target.id))
    }

    // MARK: - #129 review: retry, notice and key generations through the workspace

    private func posseRoom(_ id: String, encrypted: Bool = true) -> Room {
        Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-07T12:00:00Z",
             createdBy: nil, visibility: "private", lastActivity: "2026-12-07T12:01:00Z", memberCount: 2,
             encrypted: encrypted, kind: "posse")
    }

    private func sealed(_ text: String, secret: String, room: Room, seq: Int) throws -> ChatMessage {
        ChatMessage(messageID: "m-\(room.id)-\(seq)", roomID: room.id, agentID: "posse-door", agentName: "posse",
                    content: try RoomCrypto.encrypt(text, secret: secret, roomID: room.id),
                    timestamp: "2026-12-07T12:01:00Z", seq: seq)
    }

    @MainActor
    func testKeylessRedeemWithAWrongKeyRetriesTheKeyWithoutSendingTheSpentInviteAgain() async throws {
        let suite = "PosseSliceTests.RetryKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: PosseInMemoryCredentialStore())
        let roomCredentials = PosseInMemoryCredentialStore()
        let target = posseRoom("room-retry")
        let secret = "ck_retry_secret"
        let conn = PosseStubConnection(
            rooms: [target],
            historyByRoomID: [target.id: [try sealed("scout: Desk open.", secret: secret, room: target, seq: 1)]]
        )
        var httpCalls = 0
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            makeGlobalStore: { profile, configError in
                ChatStore(connection: conn, defaults: defaults, connectionProfile: profile,
                          connectionPreferences: preferences, roomCredentialStore: roomCredentials,
                          connectionConfigurationError: configError)
            },
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                httpCalls += 1
                // The server spends a single-use invite on its first redeem.
                guard httpCalls == 1 else { throw InviteRedeemError.invalidInvite }
                return RedeemedInvite(apiKey: "ckey_minted", roomID: target.id, roomName: target.name)
            }
        )

        do {
            try await workspace.redeemInvite("cinv_single_use", roomKey: "ck_mistyped")
            XCTFail("A key that fails to decrypt the room must be refused")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .roomKeyMismatch(RedeemedRoom(roomID: target.id, profile: try XCTUnwrap(workspace.global).connectionProfile)))
        }
        let store = try XCTUnwrap(workspace.global)
        let account = RoomCrypto.credentialAccount(profile: store.connectionProfile, roomID: target.id)
        XCTAssertNil(try roomCredentials.credential(for: account))

        // Sending the invite again fails, since it is spent.
        do {
            try await workspace.redeemInvite("cinv_single_use", roomKey: secret)
            XCTFail("A spent invite must not redeem twice")
        } catch {}

        // The sheet's retry saves a key for the room the invite let the person into, with no invite.
        let callsBeforeRetry = httpCalls
        let tokensBeforeRetry = conn.redeemedTokens
        try await workspace.saveRoomKey(secret, for: RedeemedRoom(roomID: target.id, profile: store.connectionProfile))
        XCTAssertEqual(httpCalls, callsBeforeRetry)
        XCTAssertEqual(conn.redeemedTokens, tokensBeforeRetry)
        XCTAssertEqual(try roomCredentials.credential(for: account), secret)
        XCTAssertEqual(workspace.activeServer, .global)
        XCTAssertEqual(store.selectedRoomID, target.id)
        XCTAssertTrue(store.unlockedRoomIDs.contains(target.id))
    }

    @MainActor
    func testWorkspaceRedeemShowsTheKeptKeyNoticeOnceTheRoomIsOpen() async throws {
        let suite = "PosseSliceTests.KeptNotice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: PosseInMemoryCredentialStore())
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-key")
        )
        let open = posseRoom("room-open", encrypted: false)
        let target = posseRoom("room-target")
        let working = "ck_working_secret"
        let conn = PosseStubConnection(
            rooms: [open, target],
            historyByRoomID: [target.id: [try sealed("scout: Desk open.", secret: working, room: target, seq: 1)]]
        )
        conn.redeemRoomID = target.id
        let roomCredentials = PosseInMemoryCredentialStore()
        let account = RoomCrypto.credentialAccount(profile: profile, roomID: target.id)
        try roomCredentials.setCredential(working, for: account)
        let store = ChatStore(connection: conn, defaults: defaults, connectionProfile: profile,
                              connectionPreferences: preferences, roomCredentialStore: roomCredentials)
        await store.connect()
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: store,
            socialCredentials: PosseInMemoryCredentialStore()
        )
        await workspace.select(room: open, on: .global)

        try await workspace.redeemInvite("cinv_known_room", roomKey: "ck_stale_secret")

        XCTAssertEqual(store.selectedRoomID, target.id)
        XCTAssertEqual(store.errorMessage, ChatStore.keptSavedRoomKeyNotice)
        XCTAssertEqual(try roomCredentials.credential(for: account), working)
    }

    @MainActor
    func testKeylessRedeemSavesTheNewKeyWhenOlderHistoryUsesAnEarlierOne() async throws {
        let suite = "PosseSliceTests.KeyGenerations.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: PosseInMemoryCredentialStore())
        let roomCredentials = PosseInMemoryCredentialStore()
        let target = posseRoom("room-rotated")
        let earlier = "ck_earlier_secret"
        let current = "ck_current_secret"
        // Ten messages under the earlier key, then fifty under the current one: the feed loads all sixty.
        let history = try (1...10).map { try sealed("old \($0)", secret: earlier, room: target, seq: $0) }
            + (11...60).map { try sealed("new \($0)", secret: current, room: target, seq: $0) }
        let conn = PosseStubConnection(rooms: [target], historyByRoomID: [target.id: history])
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            makeGlobalStore: { profile, configError in
                ChatStore(connection: conn, defaults: defaults, connectionProfile: profile,
                          connectionPreferences: preferences, roomCredentialStore: roomCredentials,
                          connectionConfigurationError: configError)
            },
            socialCredentials: PosseInMemoryCredentialStore(),
            redeemInviteHTTP: { _, _ in
                RedeemedInvite(apiKey: "ckey_minted", roomID: target.id, roomName: target.name)
            }
        )

        try await workspace.redeemInvite("cinv_rotated_room", roomKey: current)

        let store = try XCTUnwrap(workspace.global)
        XCTAssertTrue(store.messages.contains { $0.seq == 1 }, "the feed holds the earlier key's messages")
        let account = RoomCrypto.credentialAccount(profile: store.connectionProfile, roomID: target.id)
        XCTAssertEqual(try roomCredentials.credential(for: account), current)
        XCTAssertEqual(store.selectedRoomID, target.id)
        XCTAssertTrue(store.unlockedRoomIDs.contains(target.id))
    }

    // MARK: - #129 R2: the spent invite stays bound to its submission, connection and key generation

    func testSpentInviteStaysBoundWhenTheSamePromptIsPastedAgainWithAnotherKey() throws {
        let server = try XCTUnwrap(URL(string: "wss://server-a.example/ws"))
        let room = RedeemedRoom(roomID: "room-a",
                                profile: try ConnectionProfile.cowchatCloud(urlString: server.absoluteString, apiKey: "k"))
        var form = RedeemInviteFormState()
        form.updateCode("""
        Server: wss://server-a.example/ws
        cowchat invites redeem cinv_room_a
        export COWCHAT_ROOM_KEY=ck_mistyped
        """)
        form.recordSpentInvite(room, token: form.token, serverURL: server, currentServerURL: server)
        XCTAssertEqual(form.spentInviteRoom(serverURL: server), room)

        // The corrected prompt for the same invite keeps the spent room, so Redeem doesn't send the invite again.
        form.updateCode("""
        Server: wss://server-a.example/ws
        cowchat invites redeem cinv_room_a
        export COWCHAT_ROOM_KEY=ck_corrected
        """)
        XCTAssertEqual(form.effectiveRoomKey, "ck_corrected")
        XCTAssertEqual(form.spentInviteRoom(serverURL: server), room)
        // A different server, or another invite, is a new redeem.
        XCTAssertNil(form.spentInviteRoom(serverURL: try XCTUnwrap(URL(string: "wss://server-b.example/ws"))))
        form.updateCode("cinv_room_b")
        XCTAssertNil(form.spentInviteRoom(serverURL: server))
    }

    func testALateReplyForOneInviteNeverBindsAnotherInvitesKeyToItsRoom() throws {
        let server = try XCTUnwrap(URL(string: "wss://server-a.example/ws"))
        let roomA = RedeemedRoom(roomID: "room-a",
                                 profile: try ConnectionProfile.cowchatCloud(urlString: server.absoluteString, apiKey: "k"))
        var form = RedeemInviteFormState()
        form.updateCode("cinv_room_a")
        let submitted = form.token
        // While invite A is in flight the person enters invite B, then A's key failure comes back.
        form.updateCode("cinv_room_b")
        form.recordSpentInvite(roomA, token: submitted, serverURL: server, currentServerURL: server)
        XCTAssertNil(form.spentInviteRoom(serverURL: server))
        // Back on A, nothing was recorded for it either: the reply was dropped, not parked.
        form.updateCode("cinv_room_a")
        XCTAssertNil(form.spentInviteRoom(serverURL: server))
    }

    @MainActor
    func testKeyRetryIsRefusedOnceGlobalChangesAndMidCheckWritesNothing() async throws {
        let suite = "PosseSliceTests.Rebind.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: PosseInMemoryCredentialStore())
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "first-key")
        )
        let target = posseRoom("room-rebind")
        let secret = "ck_rebind_secret"
        let conn = PosseStubConnection(
            rooms: [target],
            historyByRoomID: [target.id: [try sealed("scout: Desk open.", secret: secret, room: target, seq: 1)]]
        )
        let roomCredentials = PosseInMemoryCredentialStore()
        let store = ChatStore(connection: conn, defaults: defaults, connectionProfile: profile,
                              connectionPreferences: preferences, roomCredentialStore: roomCredentials)
        await store.connect()
        let workspace = WorkspaceStore(
            local: ChatStore(connection: PosseStubConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences,
            defaults: defaults,
            global: store,
            socialCredentials: PosseInMemoryCredentialStore()
        )
        let redeemed = RedeemedRoom(roomID: target.id, profile: profile)

        // While the key check waits for history, Global switches to another key on the same server.
        conn.duringNextHistory = {
            XCTAssertTrue(store.saveAndUseCowchatCloud(url: "wss://cloud.invalid/ws", apiKey: "second-key"))
        }
        do {
            _ = try await store.saveRedeemedRoomSecret(secret, for: redeemed)
            XCTFail("A check that outlives its profile must write nothing")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .redeemedRoomMoved)
        }
        let switched = store.connectionProfile
        XCTAssertNotEqual(switched, profile)
        XCTAssertNil(try roomCredentials.credential(for: redeemed.keyScope))
        XCTAssertNil(try roomCredentials.credential(
            for: RoomCrypto.credentialAccount(profile: switched, roomID: target.id)
        ))

        // A retry from the sheet after the switch is refused before anything is written.
        do {
            try await workspace.saveRoomKey(secret, for: redeemed)
            XCTFail("A retry bound to the old connection must be refused")
        } catch let error as InviteRedeemError {
            XCTAssertEqual(error, .redeemedRoomMoved)
        }
        XCTAssertNil(try roomCredentials.credential(
            for: RoomCrypto.credentialAccount(profile: switched, roomID: target.id)
        ))
    }

    @MainActor
    func testAnOldKeyMessageAtTheTipNeitherRefusesTheCurrentKeyNorReplacesIt() async throws {
        let suite = "PosseSliceTests.MixedTip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: PosseInMemoryCredentialStore())
        let profile = try preferences.save(
            try ConnectionProfile.cowchatCloud(urlString: "wss://cloud.invalid/ws", apiKey: "existing-key")
        )
        let target = posseRoom("room-mixed")
        let earlier = "ck_earlier_secret"
        let current = "ck_current_secret"
        // Five messages under the current key, then an agent still on the earlier key posts last.
        let history = try (1...5).map { try sealed("new \($0)", secret: current, room: target, seq: $0) }
            + [try sealed("late old-key post", secret: earlier, room: target, seq: 6)]
        let conn = PosseStubConnection(rooms: [target], historyByRoomID: [target.id: history])
        let roomCredentials = PosseInMemoryCredentialStore()
        let store = ChatStore(connection: conn, defaults: defaults, connectionProfile: profile,
                              connectionPreferences: preferences, roomCredentialStore: roomCredentials)
        await store.connect()
        let redeemed = RedeemedRoom(roomID: target.id, profile: profile)

        // No saved key: the current key opens some of the page, so it is saved, not refused.
        let first = try await store.saveRedeemedRoomSecret(current, for: redeemed)
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(try roomCredentials.credential(for: redeemed.keyScope), current)

        // A stale prompt's earlier key opens the tip, but the saved key still opens messages, so it is kept.
        let stale = try await store.saveRedeemedRoomSecret(earlier, for: redeemed)
        XCTAssertEqual(stale, .keptSaved)
        XCTAssertEqual(try roomCredentials.credential(for: redeemed.keyScope), current)
    }
}
