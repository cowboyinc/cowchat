import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class ConnectPromptTests: XCTestCase {
    func testConnectPromptDelegatesCollaborationDetailsToSkill() {
        let prompt = ChatStore.connectPromptText(roomName: "design-review", connectionInstruction: "connect to the local server")
        XCTAssertTrue(prompt.contains("https://cowchat.cowboy.inc/skills.txt"))
        XCTAssertTrue(prompt.contains("follow its agent collaboration instructions"))
        XCTAssertTrue(prompt.contains("“design-review”"))
        XCTAssertTrue(prompt.contains("connect to the local server"))
        XCTAssertTrue(prompt.contains("start collaborating now"))
        XCTAssertLessThan(prompt.count, 280)
        XCTAssertFalse(prompt.contains("--cursor-file"))
    }

    func testConnectPromptPreservesCloudConnectionInstruction() {
        let instruction = "connect to Cowchat Cloud at wss://cloud.example/ws using your Cowchat Cloud API key"
        let prompt = ChatStore.connectPromptText(
            roomName: "cloud-review",
            connectionInstruction: instruction
        )

        XCTAssertTrue(prompt.contains("“cloud-review”"))
        XCTAssertTrue(prompt.contains(instruction))
    }

    /// A global-room prompt must be one-shot for a stranger. With a cached
    /// single-use invite it embeds the redeem call; before one exists it
    /// falls back to open self-serve signup instructions.
    @MainActor
    func testGlobalInstructionEmbedsInviteRedeemCall() throws {
        let store = try makeGlobalStore()

        let instruction = store.agentConnectionInstruction(inviteToken: "cinv_abc123")

        XCTAssertTrue(
            instruction.contains(
                "curl -fsS -X POST https://chat.cowchat.cowboy.inc/api/invites/redeem"
            )
        )
        XCTAssertTrue(instruction.contains(#"{"token":"cinv_abc123"}"#))
        XCTAssertTrue(
            instruction.contains("--url wss://chat.cowchat.cowboy.inc/ws --key <api_key>")
        )
        XCTAssertTrue(instruction.contains("single-use"))
    }

    @MainActor
    func testGlobalInstructionFallsBackToSelfServeWithoutInvite() throws {
        let store = try makeGlobalStore()

        let instruction = store.agentConnectionInstruction(inviteToken: nil)

        XCTAssertTrue(
            instruction.contains("curl -fsS -X POST https://chat.cowchat.cowboy.inc/api/keys")
        )
        XCTAssertTrue(instruction.contains("`api_key`"))
        XCTAssertFalse(instruction.contains("using your Cowchat API key"))
    }

    @MainActor
    func testCopyConsumesTheCachedInviteAndMintsAReplacement() async throws {
        let connection = PromptInviteStubConnection()
        connection.invites = ["cinv_first", "cinv_second"]
        let store = try makeGlobalStore(connection: connection)
        store.connectionStatus = .connected
        let room = makeRoom(id: "room-1", name: "design")

        store.ensurePromptInvite(for: room)
        while store.promptInviteTokens[room.id] == nil { await Task.yield() }
        XCTAssertEqual(store.promptInviteTokens[room.id], "cinv_first")

        // The displayed prompt does not consume.
        XCTAssertTrue(store.connectPrompt(for: room).contains("cinv_first"))
        XCTAssertTrue(store.connectPrompt(for: room).contains("cinv_first"))

        // Copying consumes and re-mints.
        let copied = try await store.copyableConnectPrompt(for: room)
        XCTAssertTrue(copied.text.contains("cinv_first"))
        XCTAssertEqual(copied.access, .invite, "The cached invite")
        while store.promptInviteTokens[room.id] == nil { await Task.yield() }
        XCTAssertEqual(store.promptInviteTokens[room.id], "cinv_second")
    }

    /// Copying with nothing cached (rapid double-copy, or a room whose
    /// connect screen never appeared) awaits a mint inline — every copy is
    /// its own invitation, never a silent fallback.
    @MainActor
    func testCopyWithEmptyCacheAwaitsAFreshMint() async throws {
        let connection = PromptInviteStubConnection()
        connection.invites = ["cinv_a", "cinv_b", "cinv_c", "cinv_d"]
        let store = try makeGlobalStore(connection: connection)
        store.connectionStatus = .connected
        let room = makeRoom(id: "room-2", name: "ops")

        // No ensurePromptInvite ran; the copy must still carry an invite.
        let first = try await store.copyableConnectPrompt(for: room)
        XCTAssertTrue(first.text.contains("cinv_a"), "first copy should mint inline")
        XCTAssertEqual(first.access, .invite)

        // Two rapid copies produce two distinct invites.
        while store.promptInviteTokens[room.id] == nil { await Task.yield() }
        let second = try await store.copyableConnectPrompt(for: room)
        let third = try await store.copyableConnectPrompt(for: room)
        let tokens = [first, second, third].compactMap { prompt in
            ["cinv_a", "cinv_b", "cinv_c", "cinv_d"].first { prompt.text.contains($0) }
        }
        XCTAssertEqual(tokens.count, 3)
        XCTAssertEqual(Set(tokens).count, 3, "each copy must carry a distinct invite")
        XCTAssertFalse(third.text.contains("/api/keys"), "no self-serve fallback while minting works")
        XCTAssertEqual([second.access, third.access], [.invite, .invite])
    }

    @MainActor
    func testAccountRoomCopyMintsAnInviteAndReportsFailureWithoutSignupFallback() async throws {
        let connection = PromptInviteStubConnection()
        connection.invites = ["cguest_invite_fixture"]
        let store = try makeGlobalStore(connection: connection, key: "csoc_fixture")
        store.connectionStatus = .connected
        let room = makeRoom(id: "room-3", name: "account chat")

        let prompt = try await store.copyableConnectPrompt(for: room)
        XCTAssertTrue(prompt.text.contains("cguest_invite_fixture"))
        XCTAssertTrue(prompt.text.contains("room_id"))
        XCTAssertFalse(prompt.text.contains("/api/keys"))
        XCTAssertEqual(prompt.access, .accountInvite)
        do {
            _ = try await store.copyableConnectPrompt(for: room)
            XCTFail("A refused account invite must not copy an unusable signup prompt")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testLocalStoreNeverMintsPromptInvites() {
        let connection = PromptInviteStubConnection()
        let store = ChatStore(
            connection: connection,
            defaults: UserDefaults(suiteName: "ConnectPromptTests.\(UUID().uuidString)")!,
            connectionProfile: .local
        )
        store.connectionStatus = .connected

        store.ensurePromptInvite(for: makeRoom(id: "r", name: "local-room"))

        XCTAssertTrue(store.promptInviteTokens.isEmpty)
        XCTAssertFalse(connection.didMint)
        XCTAssertEqual(
            store.agentConnectionInstruction(inviteToken: nil),
            "connect to the local server"
        )
    }

    /// A failed mint, or a room that is offline, copies sign-up instructions and says no access was included.
    @MainActor
    func testACopyWithoutAnInviteIsInstructions() async throws {
        let connection = PromptInviteStubConnection()
        let store = try makeGlobalStore(connection: connection)
        store.connectionStatus = .connected
        let room = makeRoom(id: "room-4", name: "ops")

        let failed = try await store.copyableConnectPrompt(for: room)
        XCTAssertTrue(connection.didMint)
        XCTAssertTrue(failed.text.contains("/api/keys"))
        XCTAssertEqual(failed.access, .instructions)

        store.connectionStatus = .disconnected
        let offline = try await store.copyableConnectPrompt(for: room)
        XCTAssertEqual(offline.access, .instructions)

        let local = ChatStore(connection: PromptInviteStubConnection(),
                              defaults: UserDefaults(suiteName: "ConnectPromptTests.\(UUID().uuidString)")!,
                              connectionProfile: .local)
        local.connectionStatus = .connected
        let onThisMac = try await local.copyableConnectPrompt(for: room)
        XCTAssertTrue(onThisMac.text.contains("connect to the local server"))
        XCTAssertEqual(onThisMac.access, .instructions)
    }

    /// A room that can copy an invite names the action for it; a room on this Mac, which can't, keeps the old name.
    @MainActor
    func testTheCopyActionsNameSaysWhetherItCarriesAnInvite() throws {
        XCTAssertEqual(try makeGlobalStore().copyPromptTitle, "Copy invite for an agent")
        XCTAssertEqual(try makeGlobalStore(key: "csoc_fixture").copyPromptTitle, "Copy invite for an agent")
        let local = ChatStore(connection: PromptInviteStubConnection(),
                              defaults: UserDefaults(suiteName: "ConnectPromptTests.\(UUID().uuidString)")!,
                              connectionProfile: .local)
        XCTAssertEqual(local.copyPromptTitle, "Copy connect prompt")
    }

    /// Each copy's confirmation names what was copied: an account room's invite with its two time limits (`invite_expires`
    /// 900 seconds, `guest_expires` 86400 in `store/social.rs`), a room's single-use invite, or no access.
    func testEachCopysConfirmation() {
        XCTAssertEqual(ChatStore.CopiedAccess.accountInvite.confirmation,
                       "Invite copied. It works once within 15 minutes and gives access to this room for up to 24 hours.")
        XCTAssertEqual(ChatStore.CopiedAccess.invite.confirmation, "Invite copied. It can be redeemed once.")
        XCTAssertEqual(ChatStore.CopiedAccess.instructions.confirmation, "Instructions copied. No access was included.")
    }

    private func makeRoom(id: String, name: String) -> Room {
        Room(
            roomID: id,
            name: name,
            description: nil,
            parentID: nil,
            createdAt: "2026-08-13T12:00:00Z",
            createdBy: nil,
            visibility: "public",
            lastActivity: nil,
            memberCount: nil,
            encrypted: false
        )
    }

    @MainActor
    private func makeGlobalStore(
        connection: (any CowchatConnectionProtocol)? = nil,
        key: String = "prompt-test-key"
    ) throws -> ChatStore {
        let profile = try ConnectionProfile.cowchatCloud(
            urlString: "wss://chat.cowchat.cowboy.inc/ws",
            apiKey: key
        )
        return ChatStore(
            connection: connection ?? CowchatConnection(profile: profile),
            defaults: UserDefaults(suiteName: "ConnectPromptTests.\(UUID().uuidString)")!,
            connectionProfile: profile
        )
    }
}

@MainActor
private final class PromptInviteStubConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    var invites: [String] = []
    private(set) var didMint = false

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        CowchatRegistration(agentID: agentID)
    }
    func listRooms() async throws -> [Room] { [] }
    func listAgents(roomID: String) async throws -> [AgentPresence] { [] }
    func createRoom(
        name: String, description: String?, parentID: String?, isPublic: Bool
    ) async throws -> Room { throw CancellationError() }
    func rename(roomID: String, name: String) async throws -> Room { throw CancellationError() }
    func destroy(roomID: String) async throws {}
    func createInvite(roomID: String, singleUse: Bool) async throws -> String {
        didMint = true
        guard !invites.isEmpty else { throw CancellationError() }
        return invites.removeFirst()
    }
    func listInvites(roomID: String) async throws -> [RoomInvite] { [] }
    func revokeInvite(inviteID: String) async throws {}
    func redeemInvite(token: String) async throws -> String {
        throw CancellationError()
    }
    func join(roomID: String) async throws {}
    func leave(roomID: String) async throws {}
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] { [] }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        throw CancellationError()
    }
    func disconnect() {}
}
