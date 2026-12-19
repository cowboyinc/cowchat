import Foundation
import CowchatKit

private struct MessageSearchContext: Equatable {
    let query: String
    let roomVersions: [String]
}

private struct FailedDraftRestoration {
    let generation: Int
    let content: String
}

private enum MemberRefreshOutcome {
    case applied
    case failed
    case invalidated
}

/// The open room's composer text, published apart from `ChatStore` so a keystroke redraws the composer alone rather
/// than every view that watches the store.
@MainActor
final class ComposerDraft: ObservableObject {
    @Published var text = ""
}

@MainActor
final class ChatStore: ObservableObject {
    @Published var rooms: [Room] = []
    @Published var slackConnectedRoomIDs: Set<String> = []
    private var slackRefreshTask: Task<Void, Never>?
    @Published var selectedRoomID: String?
    @Published var messages: [ChatMessage] = []
    @Published var roomMembers: [AgentPresence] = []
    @Published private(set) var unlockedRoomIDs: Set<String> = []
    private var roomSecrets: [String: String] = [:]
    // Display-only plaintext; never enters history, previews, or persistence.
    private var decryptedDisplayCache: [String: (source: ChatMessage, display: ChatMessage)] = [:]
    private let roomCredentialStore: any CowchatCredentialStore
    /// Only the composer observes `composer`; reading and writing `draft` goes through it without touching the store.
    let composer = ComposerDraft()
    var draft: String {
        get { composer.text }
        set { composer.text = newValue }
    }
    @Published var searchText = "" {
        didSet { scheduleMessageSearch(restartInFlight: true) }
    }
    @Published private(set) var messageSearchRoomIDs: Set<String> = []
    @Published private(set) var archivedRoomIDs: Set<String> = []
    @Published private(set) var setupRoomIDs: Set<String> = []
    @Published private(set) var readState = RoomReadState()
    /// Rooms whose switch shows every message, agents' unmarked ones included. Kept on this Mac.
    @Published private(set) var showsAllMessagesRoomIDs: Set<String> = []
    /// Per-room local notification preferences (mode + watched actors). Kept on this Mac.
    @Published private(set) var roomNotificationPreferences: [String: RoomNotificationPreference] = [:]
    /// Rooms where a posse door presence or forwarded actor message has been observed.
    @Published private(set) var posseRoomIDs: Set<String> = []
    /// Called on every live or background-polled non-thinking/non-activity message with its decrypted text (if available) and room.
    var onIncomingMessage: ((ChatMessage, String?, Room) -> Void)? {
        didSet {
            if onIncomingMessage != nil {
                startBackgroundNotificationPolling()
            } else {
                stopBackgroundNotificationPolling()
            }
        }
    }
    @Published private var tagFilterByRoomID: [String: String] = [:]
    @Published private(set) var isSearchingMessages = false
    @Published private(set) var roomMessagePreviews: [String: String] = [:]
    @Published private(set) var lastThinkingAt: [String: [String: Date]] = [:]
    /// Latest rich thinking pulse per room → agent: the free-text `thinking`
    /// event content, or presence `status_detail`/`progress`. Freshness is
    /// judged against `at` with the same window as `lastThinkingAt`, which
    /// stays the boolean working-signal source of truth.
    @Published private(set) var thinkingPulses: [String: [String: AgentThinkingPulse]] = [:]
    @Published private(set) var recentAgentActivityAt: [String: [String: Date]] = [:]
    @Published var roomReadyNotice: Room?
    @Published var roomBeingRenamed: Room?
    @Published var connectionStatus: ConnectionStatus = .disconnected {
        didSet { followConnectionDown() }
    }
    /// Whether the connection has been down for `connectionDownDelay`, which the sidebar's cells show. It waits so that
    /// launch and a quick reconnect change no icon (navigation note, section 3.11).
    @Published private(set) var isConnectionDown = false
    var connectionDownDelay: Duration = .seconds(3)
    private var connectionDownTask: Task<Void, Never>?
    /// Rooms this connection's key may join and is not in, which the sidebar's search lists under To join. A server
    /// without the list call gives none.
    @Published private(set) var joinableRooms: [Room] = []
    @Published private(set) var connectionProfile: ConnectionProfile
    /// Cached single-use invite token per room, embedded in connect prompts
    /// for shared servers. Copying a prompt consumes the token and mints a
    /// replacement, so every invitation carries its own invite.
    @Published private(set) var promptInviteTokens: [String: String] = [:]
    @Published var errorMessage: String?
    @Published var isLoadingMessages = false
    /// The message the selected room's feed opens at in place of its newest, as an Inbox item asks (`MessageFocus`).
    @Published private(set) var focus: MessageFocus?
    private var focusTickets = 0
    /// Whether the focused message stays loaded past the 200-message trim (`append`), as it does until its message
    /// has shown and its Inbox item is read (`endFocusHold`).
    private var focusHoldsHistory = false
    /// The lowest sequence the selected room's loaded history reaches, counting the thinking pulses the feed leaves out,
    /// so a search for an older message asks for the page below it.
    private var historyFloorSeq: Int?
    /// Called with each `session_state` frame, which says one of the person's sessions registered, changed state or
    /// ended (navigation note, section 4.1).
    var onSessionState: ((SessionStateEvent) -> Void)?
    /// Called with a room an agent joined or left, whose participants change.
    var onRoomPeopleChanged: ((String) -> Void)?
    /// Called with a room the server destroyed, and whether it was the selected room, before the store drops it. True
    /// keeps nothing selected in its place, so the window can say why the room went.
    var onRoomDestroyed: ((_ roomID: String, _ wasSelected: Bool) -> Bool)?
    /// Called each time the connection comes up, once it has listed the rooms and opened one.
    var onConnected: (() -> Void)?
    /// Whether the window shows this connection's selected room. The workspace says so: a store whose server isn't
    /// the active one, or that sits under the Inbox, Team or Friends, keeps a room selected that no one sees, and that
    /// room is neither read nor counted read until it shows.
    var isOnScreen = true {
        didSet { if isOnScreen, !oldValue { markSelectedRoomRead() } }
    }
    /// What the archive rule for ended sessions did with each session room on this Mac (navigation note, section 4.4).
    @Published private(set) var sessionRoomArchiveOutcomes: [String: SessionRoomArchive.Outcome] = [:]

    private let connection: any CowchatConnectionProtocol
    private let connectionPreferences: ConnectionProfilePreferences?
    private let localServerSupervisor: (any LocalServerSupervising)?
    private let localServerRetryDelaysNanoseconds: [UInt64]
    private let memberRefreshRetryDelayNanoseconds: UInt64
    private let backgroundNotificationPollIntervalNanoseconds: UInt64
    private let defaults: UserDefaults
    private var connectionConfigurationError: Error?
    private var connectionAttemptTask: Task<Void, Never>?
    private var connectionAttemptGeneration = 0
    private var profileGeneration = 0
    private var reconnectTask: Task<Void, Never>?
    /// The latched-supervisor-error text last surfaced to the alert, tracked
    /// independently of `connectionStatus` — the real transport's own
    /// `onStatusChange` overwrites `connectionStatus` mid-attempt (`.connecting`,
    /// then `.failed(<transport message>)`) before a spawn failure is even
    /// thrown, so `connectionStatus` can never be trusted to detect a repeat.
    private var surfacedSpawnFailureDescription: String?
    private var roomRefreshTask: Task<Void, Never>?
    private var roomLoadTask: Task<Void, Never>?
    private var roomHistoryTask: Task<[ChatMessage], Error>?
    private var roomHistoryTaskGeneration: Int?
    private var messageSearchTask: Task<Void, Never>?
    private var setupReadinessTask: Task<Void, Never>?
    private var roomPreviewTask: Task<Void, Never>?
    private var backgroundNotificationTask: Task<Void, Never>?
    private var activeBackgroundNotificationPollTask: Task<Void, Never>?
    private var backgroundNotificationGeneration = 0
    private var lastSeenSeqByRoomID: [String: Int] = [:]
    private var messageSearchGeneration = 0
    private var activeMessageSearchContext: MessageSearchContext?
    private var completedMessageSearchContext: MessageSearchContext?
    private var setupReadinessGeneration = 0
    private var memberRefreshGeneration = 0
    private var lastAppliedMemberRefreshGeneration = 0
    private var memberRefreshCoordinatorGeneration = 0
    private var memberRefreshTask: Task<Void, Never>?
    private var memberRefreshRetryTask: Task<Void, Never>?
    private var memberRefreshRetryGeneration = 0
    private var memberRefreshPending = false
    private var memberRefreshDelayedRetryAvailable = false
    private var restartSetupReadinessAfterMemberRefresh = false
    private var memberCountIncludesCurrentAgentRoomIDs: Set<String> = []
    /// The room this connection has joined, which is the selected one once its join succeeds.
    private(set) var joinedRoomID: String?
    private var roomSelectionGeneration = 0
    private var roomMutationGeneration = 0
    private var roomMutationGenerationByID: [String: Int] = [:]
    private var isRefreshingRooms = false
    /// Callers waiting for the rooms list that is out now, each to list the rooms again once it is back.
    private var roomRefreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingDestructionRoomIDs: Set<String> = []
    private var confirmedDestructionRoomIDs: Set<String> = []
    private var destroyedRoomIDs: Set<String> = []
    private var draftsByRoomID: [String: String] = [:]
    private var failedDraftRestorationsByRoomID: [String: FailedDraftRestoration] = [:]
    private var sendGeneration = 0
    private var previewActivityByRoomID: [String: String] = [:]
    /// Each room's newest message its feed shows, as of the room's activity when that was read, so a hidden agent
    /// message moves the room's activity on without lighting its unread dot.
    private var shownActivityByRoomID: [String: ShownActivity] = [:]
    private var promptInviteMintsInFlight: Set<String> = []
    private(set) var agentID = ""
    let agentName = "Cowchat Mac"
    private var stableAgentID: String
    private var localPreferences: RoomLocalPreferences

    var selectedRoom: Room? {
        rooms.first { $0.roomID == selectedRoomID }
    }

    func fallbackMemberCountIncludesCurrentAgent(in roomID: String) -> Bool {
        memberCountIncludesCurrentAgentRoomIDs.contains(roomID)
    }

    /// True while the selected room should render the connect state:
    /// connected, nothing said yet, nobody else here. Keeps the 2s poll honest
    /// about who is actually in the room (spec §3 "member-truth refresh"). The
    /// lobby is an ordinary room and opens as a chat, so it is polled too.
    var selectedRoomAwaitingFirstAgent: Bool {
        guard connectionStatus.isConnected,
              selectedRoom != nil,
              messages.isEmpty, !isLoadingMessages else { return false }
        return !roomMembers.contains { $0.id != agentID }
    }

    var filteredRooms: [Room] {
        RoomSidebarPresentation.filteredRooms(
            from: rooms,
            query: searchText,
            matchingMessageRoomIDs: messageSearchRoomIDs
        )
    }

    var unarchivedRooms: [Room] {
        rooms.filter { !archivedRoomIDs.contains($0.id) }
    }

    var archivedRooms: [Room] {
        rooms.filter { archivedRoomIDs.contains($0.id) }
    }

    static func resolveAgentID(defaults: UserDefaults, scope: String? = nil) -> String {
        let key = scope.map { "CowchatMac.agentID.\($0)" } ?? "CowchatMac.agentID"
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = "cowchat-mac-\(UUID().uuidString.lowercased())"
        defaults.set(generated, forKey: key)
        return generated
    }

    private func isAgentIDTaken(_ error: CowchatConnectionError) -> Bool {
        if case .server(_, .some("agent_id_taken")) = error { return true }
        return false
    }

    /// Abandons the persisted agent ID for this profile scope and mints a
    /// replacement. Old messages stop reading as "mine", which is the price
    /// of unbricking a connection whose ID is bound to a dead key.
    private func rotateStableAgentID() -> String {
        let key = connectionProfile.persistentIdentityScope
            .map { "CowchatMac.agentID.\($0)" } ?? "CowchatMac.agentID"
        defaults.removeObject(forKey: key)
        stableAgentID = Self.resolveAgentID(
            defaults: defaults,
            scope: connectionProfile.persistentIdentityScope
        )
        return stableAgentID
    }

    init(
        connection: any CowchatConnectionProtocol,
        defaults: UserDefaults = .standard,
        connectionProfile: ConnectionProfile = .local,
        connectionPreferences: ConnectionProfilePreferences? = nil,
        roomCredentialStore: any CowchatCredentialStore = KeychainCowchatCredentialStore(),
        localServerSupervisor: (any LocalServerSupervising)? = nil,
        connectionConfigurationError: Error? = nil,
        localServerRetryDelaysNanoseconds: [UInt64] = [
            50_000_000,
            100_000_000,
            200_000_000,
            400_000_000,
            800_000_000,
            1_600_000_000,
        ],
        memberRefreshRetryDelayNanoseconds: UInt64 = 2_000_000_000,
        backgroundNotificationPollIntervalNanoseconds: UInt64 = 5_000_000_000
    ) {
        self.roomCredentialStore = roomCredentialStore
        self.connection = connection
        self.connectionProfile = connectionProfile
        self.connectionPreferences = connectionPreferences
        self.localServerSupervisor = localServerSupervisor
        self.connectionConfigurationError = connectionConfigurationError
        self.localServerRetryDelaysNanoseconds = localServerRetryDelaysNanoseconds
        self.memberRefreshRetryDelayNanoseconds = memberRefreshRetryDelayNanoseconds
        self.backgroundNotificationPollIntervalNanoseconds = backgroundNotificationPollIntervalNanoseconds
        self.defaults = defaults
        let hadExistingAgentID = !(defaults.string(forKey: "CowchatMac.agentID") ?? "").isEmpty
        CowchatOnboarding.migrateExistingUser(
            defaults: defaults,
            hadExistingAgentID: hadExistingAgentID
        )
        stableAgentID = Self.resolveAgentID(
            defaults: defaults,
            scope: connectionProfile.persistentIdentityScope
        )
        localPreferences = Self.roomPreferences(defaults: defaults, profile: connectionProfile)
        archivedRoomIDs = localPreferences.archivedRoomIDs
        sessionRoomArchiveOutcomes = localPreferences.sessionRoomArchiveOutcomes
        setupRoomIDs = localPreferences.pendingSetupRoomIDs
        readState = localPreferences.roomReadState ?? RoomReadState()
        showsAllMessagesRoomIDs = localPreferences.showsAllMessagesRoomIDs
        roomNotificationPreferences = localPreferences.roomNotifications
        // One-time cleanup: the setup-screen takeover was removed in the
        // onboarding redesign (spec 2026-08-07); stale persisted IDs would
        // otherwise sit orphaned forever.
        defaults.removeObject(forKey: RoomLocalPreferences.pendingSetupScreenRoomIDsKey)
        if let scope = connectionProfile.persistentIdentityScope {
            defaults.removeObject(
                forKey: "\(RoomLocalPreferences.pendingSetupScreenRoomIDsKey).\(scope)"
            )
        }
        connection.onEvent = { [weak self] type, payload in
            self?.handleEvent(type: type, payload: payload)
        }
        connection.onStatusChange = { [weak self] status in
            self?.handleConnectionStatus(status)
        }
        connection.reconfigure(profile: connectionProfile)
        if let connectionConfigurationError {
            let message = connectionConfigurationError.localizedDescription
            errorMessage = message
            connectionStatus = .failed(message)
        }
    }

    func start() {
        if let connectionConfigurationError {
            let message = connectionConfigurationError.localizedDescription
            errorMessage = message
            connectionStatus = .failed(message)
            return
        }
        guard connectionProfile.isConnectable else {
            let message = ConnectionProfileError.cloudNotConfigured.localizedDescription
            errorMessage = message
            connectionStatus = .failed(message)
            return
        }
        guard connectionAttemptTask == nil,
              connectionStatus != .connecting,
              !connectionStatus.isConnected else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionAttemptGeneration += 1
        let attemptGeneration = connectionAttemptGeneration
        let expectedProfile = connectionProfile
        let expectedProfileGeneration = profileGeneration
        let expectedAgentID = stableAgentID
        connectionAttemptTask = Task { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  profileGeneration == expectedProfileGeneration,
                  connectionProfile == expectedProfile else { return }
            await connect(
                expectedProfile: expectedProfile,
                expectedProfileGeneration: expectedProfileGeneration,
                expectedAgentID: expectedAgentID
            )
            if connectionAttemptGeneration == attemptGeneration {
                connectionAttemptTask = nil
            }
        }
    }

    func connect() async {
        await connect(
            expectedProfile: connectionProfile,
            expectedProfileGeneration: profileGeneration,
            expectedAgentID: stableAgentID
        )
    }

    private func connect(
        expectedProfile: ConnectionProfile,
        expectedProfileGeneration: Int,
        expectedAgentID: String
    ) async {
        guard !Task.isCancelled,
              expectedProfileGeneration == profileGeneration,
              connectionProfile == expectedProfile else { return }
        let enteredFromFailedState: Bool = {
            if case .failed = connectionStatus { return true }
            return false
        }()
        if enteredFromFailedState {
            // Background retry of an already-failed connection: keep any surfaced
            // error until the episode resolves (success below) or the user acts.
            // Clearing it here would auto-dismiss an alert the user hasn't
            // acknowledged, and the transition guard below would then never
            // re-show it for this failure episode. Every user-initiated path
            // (reconnect(), activate()) resets connectionStatus to .disconnected
            // before calling connect(), so .failed here always means "retry".
        } else {
            errorMessage = nil
        }
        do {
            try await connectTransport(expectedProfileGeneration: expectedProfileGeneration)
            guard expectedProfileGeneration == profileGeneration,
                  connectionProfile == expectedProfile else { return }
            let registration: CowchatRegistration
            do {
                registration = try await connection.register(
                    name: agentName,
                    agentID: expectedAgentID
                )
            } catch let error as CowchatConnectionError
                where isAgentIDTaken(error)
            {
                // The stored agent ID is bound to a stale API key on this
                // server — typically ~/.cowchat/auth.key rotated out from
                // under an old identity binding, which rejects every register
                // forever. The ID is an app-internal handle, so mint a fresh
                // one and retry once instead of bricking the connection.
                guard expectedProfileGeneration == profileGeneration,
                      connectionProfile == expectedProfile else { return }
                let rotated = rotateStableAgentID()
                registration = try await connection.register(
                    name: agentName,
                    agentID: rotated
                )
            }
            guard expectedProfileGeneration == profileGeneration,
                  connectionProfile == expectedProfile else { return }
            agentID = registration.agentID
            let desiredRoomID = selectedRoomID
            joinedRoomID = nil
            for restoredRoomID in registration.restoredRoomIDs.sorted()
                where restoredRoomID != desiredRoomID {
                guard expectedProfileGeneration == profileGeneration else { return }
                try await connection.leave(roomID: restoredRoomID)
                guard expectedProfileGeneration == profileGeneration else { return }
            }
            if let desiredRoomID,
               registration.restoredRoomIDs.contains(desiredRoomID) {
                joinedRoomID = desiredRoomID
            }
            connectionStatus = .connected
            if enteredFromFailedState {
                errorMessage = nil
                surfacedSpawnFailureDescription = nil
            }
            reconnectTask?.cancel()
            reconnectTask = nil
            try await refreshRooms(selectFallbackForMissingSelection: false)
            guard expectedProfileGeneration == profileGeneration else { return }
            if let joinedRoomID,
               !rooms.contains(where: { $0.id == joinedRoomID }) {
                self.joinedRoomID = nil
            }
            startRoomRefreshLoop()
            if let selectedRoom {
                await select(room: selectedRoom)
            } else {
                let initial = rooms.first(where: { $0.name.lowercased() == "lobby" })
                    ?? rooms.first
                if let initial { await select(room: initial) }
                else { selectedRoomID = nil }
            }
            guard expectedProfileGeneration == profileGeneration else { return }
            startSetupReadinessPolling()
            startBackgroundNotificationPolling()
            onConnected?()
        } catch {
            guard expectedProfileGeneration == profileGeneration,
                  connectionProfile == expectedProfile else { return }
            connectionStatus = .failed(error.localizedDescription)
            // Spawn/launch failures are latched (no background retry can fix
            // them) — surface them on the alert instead of a footer tooltip.
            // Only alert on the transition into this failure, not on every
            // automatic reconnect retry of the same latched error — otherwise
            // a dismissed alert reappears every ~2s until the user retries.
            // Tracked separately from connectionStatus: the real transport's
            // onStatusChange overwrites connectionStatus with its own
            // .connecting/.failed(transport message) mid-attempt before this
            // catch ever runs, so connectionStatus can't detect a repeat.
            if error is LocalServerSupervisorError,
               surfacedSpawnFailureDescription != error.localizedDescription {
                surfacedSpawnFailureDescription = error.localizedDescription
                errorMessage = error.localizedDescription
            }
            scheduleReconnect()
        }
    }

    var isLocalConnection: Bool {
        connectionProfile.kind == .local
    }

    /// The paste-into-an-agent prompt that connects an agent to a specific
    /// room. Single source of truth for the connect state, the room-actions
    /// menu, and the quiet-room call to action.
    nonisolated static func connectPromptText(roomName: String, connectionInstruction: String) -> String {
        """
        Read https://cowchat.cowboy.inc/skills.txt and follow its agent collaboration instructions.
        Join the exact room “\(roomName)” and start collaborating now.
        \(connectionInstruction)
        """
    }

    /// Prompt as displayed (connect state, previews): embeds the room's
    /// currently cached invite without consuming it.
    func connectPrompt(for room: Room) -> String {
        connectPrompt(for: room, inviteToken: promptInviteTokens[room.id])
    }

    /// What a copy of the connect prompt carried, which its confirmation names.
    enum CopiedAccess: Equatable {
        /// An account room's one-time guest invite (`store/social.rs`): it must be redeemed within 15 minutes, and
        /// the guest key it gives lasts up to 24 hours.
        case accountInvite
        /// A room's single-use invite, with no expiry, redeemed for an API key with the room's grant.
        case invite
        /// How to connect or sign up, with no access in it.
        case instructions

        // copy:
        /// The line that confirms a copy.
        var confirmation: String {
            switch self {
            case .accountInvite: return "Invite copied. It works once within 15 minutes and gives access to this room "
                + "for up to 24 hours."
            case .invite: return "Invite copied. It can be redeemed once."
            case .instructions: return "Instructions copied. No access was included."
            }
        }
    }

    /// A copy of the connect prompt and what it carried.
    struct CopiedPrompt: Equatable {
        let text: String
        let access: CopiedAccess
    }

    /// Whether a copy of the connect prompt can carry an invite, as a room on the account or on Cowchat Cloud can.
    var copiesInvites: Bool { connectionProfile.kind == .cowchatCloud }

    // copy:
    /// The copy action's name in the empty room and the ⋯ menu.
    var copyPromptTitle: String { copiesInvites ? "Copy invite for an agent" : "Copy connect prompt" }

    /// Prompt for the copy action. Every copy carries its own single-use
    /// invite: the cached one when it's ready, otherwise a mint awaited
    /// inline — so copying N times yields N distinct invitations. Only a
    /// failed mint falls back to self-serve wording.
    func copyableConnectPrompt(for room: Room) async throws -> CopiedPrompt {
        if connectionProfile.apiKey.hasPrefix("csoc_") {
            let expectedProfileGeneration = profileGeneration
            let token = try await connection.createInvite(roomID: room.roomID, singleUse: true)
            guard expectedProfileGeneration == profileGeneration else { throw CancellationError() }
            return CopiedPrompt(text: connectPrompt(for: room, inviteToken: token), access: .accountInvite)
        }
        if let token = promptInviteTokens.removeValue(forKey: room.id) {
            ensurePromptInvite(for: room)
            return CopiedPrompt(text: connectPrompt(for: room, inviteToken: token), access: .invite)
        }
        guard connectionProfile.kind == .cowchatCloud, connectionStatus.isConnected else {
            return CopiedPrompt(text: connectPrompt(for: room, inviteToken: nil), access: .instructions)
        }
        let token = try? await connection.createInvite(roomID: room.roomID, singleUse: true)
        ensurePromptInvite(for: room)
        return CopiedPrompt(text: connectPrompt(for: room, inviteToken: token),
                            access: token == nil ? .instructions : .invite)
    }

    enum AttachmentError: LocalizedError {
        case unavailableLocally
        case encryptedRoom
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .encryptedRoom:
                return "Attachments are not supported in encrypted rooms yet."
            case .unavailableLocally:
                return "Attachments download over the global server's HTTP endpoint; this room's server doesn't expose one."
            case let .httpStatus(status):
                return "The server refused the download (HTTP \(status))."
            }
        }
    }

    /// Downloads a blob attachment to ~/Downloads (unique-suffixed on name
    /// collisions) and returns the saved location.
    func downloadAttachment(_ attachment: FileAttachment) async throws -> URL {
        guard selectedRoom?.encrypted != true else { throw AttachmentError.encryptedRoom }
        guard connectionProfile.kind == .cowchatCloud,
              let url = WorkspaceStore.blobURL(
                  forCloudURLString: connectionProfile.endpointDescription,
                  blobID: attachment.blobID
              )
        else { throw AttachmentError.unavailableLocally }
        var request = URLRequest(url: url)
        request.setValue(connectionProfile.apiKey, forHTTPHeaderField: "x-cowchat-key")
        request.timeoutInterval = 60
        let (data, response) = try await Self.attachmentSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw AttachmentError.httpStatus(status) }

        let safeName = attachment.name
            .components(separatedBy: "/").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "attachment"
        let downloads = FileManager.default.urls(
            for: .downloadsDirectory, in: .userDomainMask
        )[0]
        var destination = downloads.appendingPathComponent(
            safeName.isEmpty ? "attachment" : safeName
        )
        let base = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension
        var counter = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            let candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            destination = downloads.appendingPathComponent(candidate)
            counter += 1
        }
        try data.write(to: destination)
        return destination
    }

    // MARK: Invite management (Invites… sheet)

    func invites(for room: Room) async throws -> [RoomInvite] {
        try await connection.listInvites(roomID: room.roomID)
    }

    /// Mints an invite and returns its token — shown once, never recoverable
    /// from the server afterwards.
    func mintInvite(for room: Room, singleUse: Bool) async throws -> String {
        try await connection.createInvite(roomID: room.roomID, singleUse: singleUse)
    }

    func revokeInvite(id: String) async throws {
        try await connection.revokeInvite(inviteID: id)
    }

    /// What an invite redeem did: the room it let the person into, the room itself once it is in the room list, and
    /// whether the room's saved key was kept over the pasted one.
    struct InviteRedemption: Equatable {
        let roomID: String
        let room: Room?
        var keptSavedRoomKey = false
    }

    /// Redeems an invite for THIS store's key, optionally saves its room key
    /// immediately so encrypted messages decrypt on first load, and returns the
    /// granted room once it lands in the refreshed room list.
    func redeemInvite(token: String, roomKey: String? = nil) async throws -> InviteRedemption {
        let roomID = try await connection.redeemInvite(
            token: token.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var kept = false
        if let roomKey = ParsedInvite.normalizeRoomKey(roomKey) {
            let redeemed = RedeemedRoom(roomID: roomID, profile: connectionProfile)
            kept = try await saveRedeemedRoomSecret(roomKey, for: redeemed) == .keptSaved
        }
        try? await refreshRooms(selectFallbackForMissingSelection: false)
        return InviteRedemption(roomID: roomID, room: rooms.first { $0.id == roomID }, keptSavedRoomKey: kept)
    }

    // copy:
    /// What the person is told when a redeem keeps the room's saved key and drops the pasted one.
    static let keptSavedRoomKeyNotice = "Kept the key already saved for this room. The pasted key wasn't used."

    enum RedeemedRoomKey: Equatable {
        case saved
        case keptSaved
    }

    /// Saves a pasted room key for a room an invite let the person into, on the connection that redeemed it. The key
    /// is checked against the encrypted messages in that room's own history, since the open room may be another one,
    /// and that one check decides: the feed check of `saveRoomSecret`, for a key typed into a room's key sheet, is not
    /// applied again. A room's history can mix keys, so the check asks which keys open any of its messages, not only the
    /// newest:
    /// - With no saved key, a pasted key that opens none of them is refused. One that opens some, or a room with nothing
    ///   encrypted yet, is saved.
    /// - A saved key is replaced only when it opens none of them and the pasted key opens some. Otherwise it is kept,
    ///   so a stale or mistyped key never locks history that could be read before. Switching keys on purpose is the
    ///   room key sheet's job.
    ///
    /// Nothing is written once the connection's profile has changed since the redeem, even mid-check. Every failure
    /// names the room, since the invite is spent by now.
    func saveRedeemedRoomSecret(_ secret: String, for redeemed: RedeemedRoom) async throws -> RedeemedRoomKey {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let roomID = redeemed.roomID
        let profile = connectionProfile
        let generation = profileGeneration
        guard RedeemedRoom(roomID: roomID, profile: profile) == redeemed else {
            throw InviteRedeemError.redeemedRoomMoved
        }
        do {
            let saved = try roomCredentialStore.credential(for: redeemed.keyScope).flatMap { $0.isEmpty ? nil : $0 }
            if saved == trimmed { return .saved }
            let history = try await connection.history(roomID: roomID, limit: 50)
            guard generation == profileGeneration, connectionProfile == profile else {
                throw InviteRedeemError.redeemedRoomMoved
            }
            let encrypted = history.filter { $0.content.hasPrefix("cow1:") }
            func opensAny(_ key: String) -> Bool {
                encrypted.contains { (try? RoomCrypto.decrypt($0.content, secret: key, roomID: roomID)) != nil }
            }
            let pastedOpens = encrypted.isEmpty || opensAny(trimmed)
            if let saved {
                guard !encrypted.isEmpty, pastedOpens, !opensAny(saved) else { return .keptSaved }
            } else if !pastedOpens {
                throw InviteRedeemError.roomKeyMismatch(redeemed)
            }
            try storeRoomSecret(trimmed, forRoomID: roomID)
            return .saved
        } catch let error as InviteRedeemError {
            throw error
        } catch {
            throw InviteRedeemError.roomKeyNotSaved(redeemed)
        }
    }

    /// Full paste-able prompt around an explicitly minted token.
    func connectPrompt(for room: Room, embedding token: String) -> String {
        connectPrompt(for: room, inviteToken: token)
    }

    private func connectPrompt(for room: Room, inviteToken: String?) -> String {
        Self.connectPromptText(
            roomName: room.name,
            connectionInstruction: agentConnectionInstruction(inviteToken: inviteToken)
                + (inviteToken?.hasPrefix("cguest_invite_") == true ? "\nUse the returned room_id to identify the room." : "")
        )
    }

    /// For global rooms the recipient has no credentials, so the prompt
    /// carries a single-use invite: redeeming it vends a fresh API key and
    /// grants the room. Until an invite exists — or if minting failed — the
    /// instruction falls back to the open self-serve signup.
    func agentConnectionInstruction(inviteToken: String?) -> String {
        if isLocalConnection { return "connect to the local server" }
        let endpoint = connectionProfile.endpointDescription
        if let inviteToken,
           let redeemURL = WorkspaceStore.inviteRedeemURL(forCloudURLString: endpoint) {
            return """
            Server: \(endpoint)
            Redeem this single-use invite for an API key: `curl -fsS -X POST \(redeemURL.absoluteString) -H 'Content-Type: application/json' -d '{"token":"\(inviteToken)"}'`
            Use `--url \(endpoint) --key <api_key>` on every command.
            """
        }
        guard let signupURL = WorkspaceStore.signupURL(forCloudURLString: endpoint) else {
            return "connect to the Cowchat server at \(endpoint) using your Cowchat API key"
        }
        return """
        Server: \(endpoint)
        Get an API key: `curl -fsS -X POST \(signupURL.absoluteString)` (if signup is closed, ask for an invite).
        Use the reply’s `api_key` with `--url \(endpoint) --key <api_key>` on every command.
        """
    }

    /// Mints the room's next single-use prompt invite. Fire-and-forget:
    /// prompts fall back to self-serve wording until it lands. Never called
    /// from a view render path — only from onAppear and copy actions.
    func ensurePromptInvite(for room: Room) {
        guard connectionProfile.kind == .cowchatCloud,
              connectionStatus.isConnected,
              !connectionProfile.apiKey.hasPrefix("csoc_"),
              promptInviteTokens[room.id] == nil,
              !promptInviteMintsInFlight.contains(room.id)
        else { return }
        let expectedProfileGeneration = profileGeneration
        promptInviteMintsInFlight.insert(room.id)
        Task { [weak self, connection] in
            let token = try? await connection.createInvite(roomID: room.roomID, singleUse: true)
            guard let self else { return }
            promptInviteMintsInFlight.remove(room.id)
            guard expectedProfileGeneration == profileGeneration else { return }
            if let token { promptInviteTokens[room.id] = token }
        }
    }

    /// Retries a user-selected connection immediately. For Local this is the
    /// explicit boundary that permits one new helper launch after a previously
    /// latched crash, while background reconnects remain unable to respawn-loop.
    func reconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionAttemptTask?.cancel()
        connectionAttemptTask = nil
        stopBackgroundNotificationPolling()
        connectionAttemptGeneration += 1
        // A manual retry starts a new transport session even when the selected
        // profile is unchanged. Fence every operation still awaiting the old
        // connection before either attempt can touch the shared transport.
        profileGeneration += 1
        // The old connection's room list may never come back: the new connection's lists don't wait for it, and the
        // callers waiting for it end.
        isRefreshingRooms = false
        resumeRoomRefreshWaiters()
        let previousProfile = connectionProfile
        connection.disconnect()
        reloadSelectedProfileForReconnectIfNeeded()
        if previousProfile.kind == .local, connectionProfile.kind != .local {
            localServerSupervisor?.stopOwnedServer()
        }
        if connectionProfile.kind == .local {
            localServerSupervisor?.prepareForExplicitRetry()
        }
        connectionStatus = .disconnected
        surfacedSpawnFailureDescription = nil
        start()
    }

    /// The same account's new key, after it signs in again over an expired sign-in or links another Google account:
    /// the connection starts again with the key, as Reconnect starts it, and the rooms, the open room, the room keys
    /// and every draft stay. A profile for another account or server changes nothing.
    func renewKey(_ profile: ConnectionProfile) {
        guard profile.kind == connectionProfile.kind, profile.endpointURL == connectionProfile.endpointURL,
              profile.persistentIdentityScope == connectionProfile.persistentIdentityScope,
              profile != connectionProfile else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionAttemptTask?.cancel()
        connectionAttemptTask = nil
        stopBackgroundNotificationPolling()
        connectionAttemptGeneration += 1
        profileGeneration += 1
        isRefreshingRooms = false
        resumeRoomRefreshWaiters()
        connection.disconnect()
        connectionProfile = profile
        connection.reconfigure(profile: profile)
        connectionStatus = .disconnected
        surfacedSpawnFailureDescription = nil
        start()
    }

    @discardableResult
    func saveAndUseCowchatCloud(url: String, apiKey: String) -> Bool {
        do {
            let profile = try ConnectionProfile.cowchatCloud(urlString: url, apiKey: apiKey)
            return activate(profile: profile)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Tears down this store's transport when the workspace drops the server
    /// (e.g. global rooms turned off). The store is discarded afterwards.
    func shutdownForRemoval() {
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionAttemptTask?.cancel()
        connectionAttemptTask = nil
        stopBackgroundNotificationPolling()
        connectionAttemptGeneration += 1
        profileGeneration += 1
        isRefreshingRooms = false
        resumeRoomRefreshWaiters()
        connection.disconnect()
        connectionStatus = .disconnected
        // A caller still holding this store must find nothing left to decrypt with.
        roomSecrets.removeAll()
        unlockedRoomIDs.removeAll()
        clearDisplayedPlaintext()
    }

    func stopOwnedLocalServer() {
        localServerSupervisor?.stopOwnedServer()
    }

    func shutdownOwnedLocalServerForAppTermination() async {
        await localServerSupervisor?.shutdownOwnedServerForAppTermination()
    }

    private func connectTransport(expectedProfileGeneration: Int) async throws {
        do {
            try await connection.connect()
            guard expectedProfileGeneration == profileGeneration else {
                throw CancellationError()
            }
            return
        } catch {
            guard expectedProfileGeneration == profileGeneration,
                  connectionProfile.kind == .local,
                  let localServerSupervisor else { throw error }

            try await localServerSupervisor.launchIfNeeded()
            var lastError = error
            for delay in localServerRetryDelaysNanoseconds {
                if delay > 0 {
                    try await Task.sleep(nanoseconds: delay)
                }
                try Task.checkCancellation()
                guard expectedProfileGeneration == profileGeneration else {
                    throw CancellationError()
                }
                do {
                    try await connection.connect()
                    guard expectedProfileGeneration == profileGeneration else {
                        throw CancellationError()
                    }
                    return
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
    }

    /// Startup can preserve a selected Cloud target while Keychain is temporarily
    /// unavailable. An explicit reconnect is the user-approved point to retry that
    /// persisted read; background reconnects keep the original fail-closed state.
    private func reloadSelectedProfileForReconnectIfNeeded() {
        guard connectionConfigurationError != nil || !connectionProfile.isConnectable,
              connectionProfile.kind == .cowchatCloud,
              let connectionPreferences else { return }
        do {
            guard let reloadedProfile = try connectionPreferences.loadConfiguredCloudProfile() else {
                throw ConnectionProfileError.cloudNotConfigured
            }
            connectionConfigurationError = nil
            errorMessage = nil
            guard reloadedProfile != connectionProfile else { return }
            roomSecrets.removeAll()
            clearDisplayedPlaintext()
            unlockedRoomIDs.removeAll()
            connectionProfile = reloadedProfile
            stableAgentID = Self.resolveAgentID(
                defaults: defaults,
                scope: reloadedProfile.persistentIdentityScope
            )
            connection.reconfigure(profile: reloadedProfile)
            resetServerBackedState(for: reloadedProfile)
        } catch {
            connectionConfigurationError = error
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func activate(profile candidate: ConnectionProfile) -> Bool {
        let profile: ConnectionProfile
        do {
            profile = try connectionPreferences?.save(candidate) ?? candidate
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        guard profile != connectionProfile || !connectionStatus.isConnected else { return true }
        let previousProfile = connectionProfile
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionAttemptTask?.cancel()
        connectionAttemptTask = nil
        stopBackgroundNotificationPolling()
        connectionAttemptGeneration += 1
        profileGeneration += 1
        connection.disconnect()
        if previousProfile.kind == .local, profile.kind != .local {
            localServerSupervisor?.stopOwnedServer()
        }
        if profile.kind == .local {
            localServerSupervisor?.prepareForExplicitRetry()
        }
        connectionConfigurationError = nil
        errorMessage = nil
        roomSecrets.removeAll()
        clearDisplayedPlaintext()
        unlockedRoomIDs.removeAll()
        connectionProfile = profile
        stableAgentID = Self.resolveAgentID(
            defaults: defaults,
            scope: profile.persistentIdentityScope
        )
        connection.reconfigure(profile: profile)
        resetServerBackedState(for: profile)
        start()
        return true
    }

    private func resetServerBackedState(for profile: ConnectionProfile) {
        promptInviteMintsInFlight = []
        promptInviteTokens = [:]
        roomRefreshTask?.cancel()
        roomRefreshTask = nil
        roomLoadTask?.cancel()
        roomLoadTask = nil
        cancelRoomHistoryLoad()
        messageSearchTask?.cancel()
        messageSearchTask = nil
        setupReadinessTask?.cancel()
        setupReadinessTask = nil
        roomPreviewTask?.cancel()
        roomPreviewTask = nil
        stopBackgroundNotificationPolling()
        lastSeenSeqByRoomID = [:]
        memberRefreshTask?.cancel()
        memberRefreshTask = nil
        cancelMemberRefreshRetry()
        memberRefreshCoordinatorGeneration += 1
        memberRefreshPending = false
        memberRefreshDelayedRetryAvailable = false
        restartSetupReadinessAfterMemberRefresh = false
        messageSearchGeneration += 1
        setupReadinessGeneration += 1
        memberRefreshGeneration += 1
        roomSelectionGeneration += 1
        roomMutationGeneration += 1

        slackRefreshTask?.cancel()
        slackRefreshTask = nil
        slackConnectedRoomIDs = []
        posseRoomIDs = []
        rooms = []
        selectedRoomID = nil
        messages = []
        historyFloorSeq = nil
        focus = nil
        roomMembers = []
        draft = ""
        searchText = ""
        messageSearchRoomIDs = []
        isSearchingMessages = false
        roomMessagePreviews = [:]
        lastThinkingAt = [:]
        thinkingPulses = [:]
        recentAgentActivityAt = [:]
        roomReadyNotice = nil
        roomBeingRenamed = nil
        isLoadingMessages = false
        joinedRoomID = nil
        memberCountIncludesCurrentAgentRoomIDs = []
        agentID = ""
        isRefreshingRooms = false
        resumeRoomRefreshWaiters()
        pendingDestructionRoomIDs = []
        confirmedDestructionRoomIDs = []
        destroyedRoomIDs = []
        draftsByRoomID = [:]
        failedDraftRestorationsByRoomID = [:]
        previewActivityByRoomID = [:]
        shownActivityByRoomID = [:]
        activeMessageSearchContext = nil
        completedMessageSearchContext = nil

        localPreferences = Self.roomPreferences(defaults: defaults, profile: profile)
        archivedRoomIDs = localPreferences.archivedRoomIDs
        sessionRoomArchiveOutcomes = localPreferences.sessionRoomArchiveOutcomes
        setupRoomIDs = localPreferences.pendingSetupRoomIDs
        readState = localPreferences.roomReadState ?? RoomReadState()
        showsAllMessagesRoomIDs = localPreferences.showsAllMessagesRoomIDs
        roomNotificationPreferences = localPreferences.roomNotifications
        connectionStatus = .disconnected
        surfacedSpawnFailureDescription = nil
    }

    private static func roomPreferences(
        defaults: UserDefaults,
        profile: ConnectionProfile
    ) -> RoomLocalPreferences {
        // Local preserves the pre-profile keys. Cloud uses its opaque account
        // identifier, so two principals on one endpoint never share UI state.
        return RoomLocalPreferences(
            defaults: defaults,
            scope: profile.persistentIdentityScope
        )
    }

    func roomLeases(roomID: String) async throws -> [RoomLease] {
        let profile = connectionProfile
        let leases = try await connection.roomLeases(roomID: roomID)
        guard profile == connectionProfile else { throw CancellationError() }
        return leases
    }

    private func refreshSlackBadges() {
        guard connectionProfile.kind == .cowchatCloud else { return }
        slackRefreshTask?.cancel()
        let profile = connectionProfile
        let generation = profileGeneration
        slackRefreshTask = Task { [weak self] in
            struct Connections: Decodable { let rooms: [String] }
            let result = try? await SlackAPI(profile: profile).request(["rooms"]) as Connections
            guard !Task.isCancelled, let self, self.profileGeneration == generation else { return }
            if let result { self.slackConnectedRoomIDs = Set(result.rooms) }
        }
    }

    func updateSlackBadge(roomID: String, connected: Bool, profile: ConnectionProfile?) {
        guard profile == connectionProfile else { return }
        if connected { slackConnectedRoomIDs.insert(roomID) }
        else { slackConnectedRoomIDs.remove(roomID) }
    }

    /// Lists the rooms again. Asked while another list is out, it waits for that one and then lists again, since the
    /// list out may have been asked for before what the caller is looking for existed, such as a new session's room.
    func refreshRooms(selectFallbackForMissingSelection: Bool = true) async throws {
        let expectedProfileGeneration = profileGeneration
        while isRefreshingRooms {
            await withCheckedContinuation { roomRefreshWaiters.append($0) }
            guard expectedProfileGeneration == profileGeneration else { throw CancellationError() }
        }
        isRefreshingRooms = true
        defer {
            if expectedProfileGeneration == profileGeneration {
                isRefreshingRooms = false
                resumeRoomRefreshWaiters()
            }
        }

        let baseline = roomMutationGeneration
        let joinedRoomIDAtRequest = joinedRoomID
        var refreshed = try await connection.listRooms()
        guard expectedProfileGeneration == profileGeneration else {
            throw CancellationError()
        }
        refreshed.removeAll { destroyedRoomIDs.contains($0.id) }
        if roomMutationGeneration != baseline {
            let currentByID = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0) })
            for (roomID, generation) in roomMutationGenerationByID where generation > baseline {
                refreshed.removeAll { $0.id == roomID }
                if let current = currentByID[roomID] { refreshed.append(current) }
            }
        }
        // The list refreshes every 30 seconds; republishing an unchanged one redraws every view that watches the store.
        let sorted = refreshed.sorted(by: roomSort)
        if sorted != rooms { rooms = sorted }
        refreshSlackBadges()
        // `list_rooms` is an authoritative server snapshot. It includes this
        // client only when the registration restored membership before the
        // request. A later fresh join deliberately clears this marker because
        // the room count then predates that join.
        memberCountIncludesCurrentAgentRoomIDs = []
        if joinedRoomIDAtRequest == joinedRoomID,
           let joinedRoomID,
           rooms.contains(where: { $0.id == joinedRoomID }) {
            memberCountIncludesCurrentAgentRoomIDs.insert(joinedRoomID)
        }
        reconcileLocalRoomPreferences()
        // The rooms the key may join follow the person's own, since a room they join leaves that list.
        Task { [weak self] in await self?.refreshJoinableRooms() }
        if !readState.hasSeeded {
            readState.seed(rooms: rooms)
            localPreferences.saveRoomReadState(readState)
        }
        let readEntryCountBeforeReconcile = readState.entries.count
        readState.reconcile(validRoomIDs: Set(rooms.map(\.id)))
        if readState.entries.count != readEntryCountBeforeReconcile {
            localPreferences.saveRoomReadState(readState)
        }
        markSelectedRoomRead()
        if selectFallbackForMissingSelection,
           let selectedRoomID,
           !rooms.contains(where: { $0.id == selectedRoomID }) {
            if joinedRoomID == selectedRoomID {
                joinedRoomID = nil
                memberCountIncludesCurrentAgentRoomIDs.remove(selectedRoomID)
            }
            await selectFallbackRoom(excluding: selectedRoomID)
            guard expectedProfileGeneration == profileGeneration else {
                throw CancellationError()
            }
        }
        scheduleRoomPreviewRefresh()
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scheduleMessageSearch(restartInFlight: false)
        }
        if selectedRoomID == joinedRoomID {
            await refreshMembers()
        }
    }

    private func resumeRoomRefreshWaiters() {
        let waiters = roomRefreshWaiters
        roomRefreshWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// The agents in a room, as the server lists them, whether or not it is open.
    func agents(in roomID: String) async throws -> [AgentPresence] {
        try await connection.listAgents(roomID: roomID)
    }

    /// A room's newest messages, oldest first, whether or not it is open. The Inbox reads the community rooms'
    /// mentions with it.
    func recentMessages(in roomID: String, limit: Int) async throws -> [ChatMessage] {
        try await connection.history(roomID: roomID, limit: limit, before: nil)
    }

    /// Selects `room` with its feed at its newest message, or at `messageID` when one is given (`focus`). Selecting the
    /// focused room again, as a reconnect does, keeps its focus, which is found again in the new history.
    func select(room: Room, focusing messageID: String? = nil) async {
        if let messageID {
            focusTickets += 1
            focus = MessageFocus(roomID: room.roomID, messageID: messageID, ticket: focusTickets, state: .searching)
            focusHoldsHistory = true
        } else if let focus, focus.roomID == room.roomID {
            self.focus?.state = .searching
        } else {
            focus = nil
        }
        loadRoomSecret(for: room)
        let expectedProfileGeneration = profileGeneration
        roomSelectionGeneration += 1
        // Keep join/leave transitions serialized, but release the previous
        // transition from a stale history request immediately. Cancelling the
        // whole transition could race a server-side join that already committed
        // and leave `joinedRoomID` out of sync with actual membership.
        cancelRoomHistoryLoad()
        memberRefreshGeneration += 1
        memberRefreshCoordinatorGeneration += 1
        memberRefreshTask?.cancel()
        memberRefreshTask = nil
        cancelMemberRefreshRetry()
        memberRefreshPending = false
        memberRefreshDelayedRetryAvailable = false
        restartSetupReadinessAfterMemberRefresh = false
        let generation = roomSelectionGeneration
        saveDraft(for: selectedRoomID)
        selectedRoomID = room.roomID
        markSelectedRoomRead()
        draft = draftsByRoomID[room.roomID] ?? ""
        messages = []
        historyFloorSeq = nil
        roomMembers = []
        guard connectionStatus.isConnected else {
            isLoadingMessages = false
            settleFocus(in: room.roomID, as: .failed)
            return
        }
        isLoadingMessages = true
        errorMessage = nil
        let previousTransition = roomLoadTask
        let transition = Task { [weak self] in
            guard let self else { return }
            await previousTransition?.value
            guard !Task.isCancelled,
                  expectedProfileGeneration == profileGeneration,
                  generation == roomSelectionGeneration else { return }
            do {
                if let joinedRoomID, joinedRoomID != room.roomID {
                    try await connection.leave(roomID: joinedRoomID)
                    guard !Task.isCancelled,
                          expectedProfileGeneration == profileGeneration else { return }
                    decrementRoomMemberCount(roomID: joinedRoomID)
                    self.joinedRoomID = nil
                }
                if joinedRoomID != room.roomID {
                    guard !Task.isCancelled,
                          expectedProfileGeneration == profileGeneration,
                          generation == roomSelectionGeneration else { return }
                    try await connection.join(roomID: room.roomID)
                    guard !Task.isCancelled,
                          expectedProfileGeneration == profileGeneration else { return }
                    self.joinedRoomID = room.roomID
                    // The room model came from before this join. Until a
                    // member/list-rooms refresh lands, its count contains only
                    // the peers and must not have this Mac subtracted from it.
                    memberCountIncludesCurrentAgentRoomIDs.remove(room.roomID)
                }
                // A newer selection may have arrived while join was in flight.
                // The next serialized transition will leave this actual joined
                // room; this stale load must not mutate the visible conversation.
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      generation == roomSelectionGeneration else { return }
                // Presence and history are independent. Start both together so
                // a slow request cannot keep the other surface stale.
                let memberRefresh = Task { [weak self] in
                    guard let self,
                          expectedProfileGeneration == profileGeneration,
                          generation == roomSelectionGeneration else { return }
                    await refreshMembers()
                }
                let rawHistory = try await loadRoomHistory(
                    roomID: room.roomID,
                    selectionGeneration: generation
                )
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      generation == roomSelectionGeneration,
                      selectedRoomID == room.roomID else { return }
                recordHistoricalAgentActivity(in: rawHistory, now: Date())
                if rawHistory.contains(where: \.isFromPosseDoor) {
                    posseRoomIDs.insert(room.roomID)
                }
                let maxSeq = rawHistory.map(\.seq).max() ?? 0
                lastSeenSeqByRoomID[room.roomID] = max(lastSeenSeqByRoomID[room.roomID] ?? 0, maxSeq)
                let history = Self.visibleMessages(in: rawHistory)
                messages = Self.merging(history: history, live: messages)
                historyFloorSeq = rawHistory.map(\.seq).min()
                if let latest = messages.last(where: showsInFeed) { updateRoomPreview(from: latest) }
                await findFocus(in: room.roomID)
                guard generation == roomSelectionGeneration, selectedRoomID == room.roomID else { return }
                isLoadingMessages = false
                await memberRefresh.value
            } catch {
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      generation == roomSelectionGeneration,
                      selectedRoomID == room.roomID else { return }
                settleFocus(in: room.roomID, as: .failed)
                present(error)
            }
            if !Task.isCancelled,
               expectedProfileGeneration == profileGeneration,
               generation == roomSelectionGeneration,
               selectedRoomID == room.roomID { isLoadingMessages = false }
        }
        roomLoadTask = transition
        await transition.value
        startSetupReadinessPolling()
    }

    // MARK: A message to open at

    /// The message a room's feed opens at in place of its newest, for an Inbox item: the feed scrolls to it, opens the
    /// run of hidden messages holding it, sets aside a tag filter that hides it, and tells the workspace once it is on
    /// screen. It stays loaded until then (`append`).
    struct MessageFocus: Equatable {
        enum State: Equatable {
            /// The room's history is loading, or earlier pages are read until the message turns up.
            case searching
            case found
            /// The pages read hold no such message: the room's start came first, or `focusPageLimit` pages did.
            case missing
            /// The room's history, or a page of it, couldn't load.
            case failed
        }

        let roomID: String
        let messageID: String
        /// Tells one focus from the next, on the same message too.
        let ticket: Int
        var state: State
    }

    /// How many pages of 100 before the loaded ones a focus reads for its message before it gives up.
    static let focusPageLimit = 5

    /// Opens the selected room's feed at `messageID`, reading earlier pages until it turns up, or selects `room` with
    /// that focus when another room is selected.
    func focus(on messageID: String, in room: Room) async {
        guard selectedRoomID == room.roomID else {
            await select(room: room, focusing: messageID)
            return
        }
        focusTickets += 1
        let ticket = focusTickets
        focus = MessageFocus(roomID: room.roomID, messageID: messageID, ticket: ticket, state: .searching)
        focusHoldsHistory = true
        // A history still loading finds the focus it holds when it lands; this one may have replaced that one since.
        if isLoadingMessages { await roomLoadTask?.value }
        guard focus?.ticket == ticket, focus?.state == .searching, selectedRoomID == room.roomID else { return }
        await findFocus(in: room.roomID)
    }

    /// Ends the focus, as opening a room any other way does, so its feed shows its newest message.
    func clearFocus() {
        focus = nil
    }

    /// The focused message has shown and its Inbox item is read: from now on history is trimmed to 200 as before, so a
    /// busy room can't grow without limit. The focus stays, with its open run and the filter it set aside.
    func endFocusHold(_ focus: MessageFocus) {
        guard self.focus?.ticket == focus.ticket else { return }
        focusHoldsHistory = false
    }

    private func settleFocus(in roomID: String, as state: MessageFocus.State) {
        guard focus?.roomID == roomID, focus?.state == .searching else { return }
        focus?.state = state
    }

    /// Finds the focused message among the loaded ones, or reads pages of 100 below the lowest sequence loaded with
    /// the history-by-sequence call until it turns up, the room's start is reached, or `focusPageLimit` pages are read.
    /// Each page goes on from the lowest sequence it held, thinking pulses included, so a page of nothing but pulses
    /// still leads to the next. A room switch cancels the page on its way, as it cancels the first load.
    private func findFocus(in roomID: String) async {
        guard let focus, focus.roomID == roomID, focus.state == .searching else { return }
        let ticket = focus.ticket
        let generation = roomSelectionGeneration
        func current() -> Bool {
            self.focus?.ticket == ticket && selectedRoomID == roomID && generation == roomSelectionGeneration
        }
        var failed = false
        for _ in 0..<Self.focusPageLimit where !messages.contains(where: { $0.id == focus.messageID }) {
            guard let before = ([historyFloorSeq] + messages.map(\.seq)).compactMap({ $0 }).min() else { break }
            let page: [ChatMessage]
            do {
                page = try await cancellableHistory(selectionGeneration: generation) { [connection] in
                    try await connection.history(roomID: roomID, limit: 100, beforeSeq: before, kinds: [])
                }
            } catch {
                failed = true
                break
            }
            guard current() else { return }
            let earlier = page.filter { $0.seq < before }
            guard !earlier.isEmpty else { break }
            messages = Self.merging(history: Self.visibleMessages(in: earlier), live: messages)
            historyFloorSeq = earlier.map(\.seq).min()
        }
        guard current() else { return }
        let found = messages.contains { $0.id == focus.messageID }
        settleFocus(in: roomID, as: found ? .found : failed ? .failed : .missing)
    }

    private func loadRoomHistory(
        roomID: String,
        selectionGeneration: Int
    ) async throws -> [ChatMessage] {
        try await cancellableHistory(selectionGeneration: selectionGeneration) { [connection] in
            try await connection.history(roomID: roomID, limit: 100)
        }
    }

    /// Runs a request for the selected room's history as the one a new selection cancels (`cancelRoomHistoryLoad`), so
    /// opening another room never waits for it.
    private func cancellableHistory(
        selectionGeneration: Int,
        _ request: @escaping () async throws -> [ChatMessage]
    ) async throws -> [ChatMessage] {
        let task = Task { try await request() }
        roomHistoryTask = task
        roomHistoryTaskGeneration = selectionGeneration
        defer {
            if roomHistoryTaskGeneration == selectionGeneration {
                roomHistoryTask = nil
                roomHistoryTaskGeneration = nil
            }
        }
        return try await task.value
    }

    private func cancelRoomHistoryLoad() {
        roomHistoryTask?.cancel()
        roomHistoryTask = nil
        roomHistoryTaskGeneration = nil
    }

    enum CreateRoomOutcome: Equatable {
        case created
        /// The server owns a room with this name that isn't necessarily
        /// visible to this key. The sheet decides whether to navigate or
        /// explain.
        case nameTaken
        case failed(String)

        var succeeded: Bool { self == .created }
    }

    /// Errors surface through the returned outcome, not `errorMessage` — the
    /// create sheet renders them inline. Routing them at the store's alert
    /// used to be silently dropped when the sheet was presented (or when the
    /// target store wasn't the active one).
    func createRoom(name: String, description: String, isPublic: Bool, parentID: String? = nil) async -> CreateRoomOutcome {
        let expectedProfileGeneration = profileGeneration
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedName.localizedCaseInsensitiveCompare("lobby") != .orderedSame else {
            return .failed(
                "\u{201C}lobby\u{201D} is reserved. Choose another name." // copy: the Lobby page is gone (2 November)
            )
        }
        do {
            let room = try await connection.createRoom(
                name: trimmedName,
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                parentID: parentID,
                isPublic: isPublic
            )
            guard expectedProfileGeneration == profileGeneration else {
                return .failed("The connection changed while creating the room.")
            }
            if !rooms.contains(where: { $0.id == room.id }) {
                rooms.append(room)
                recordRoomMutation(roomID: room.id)
            }
            rooms.sort(by: roomSort)
            setupRoomIDs.insert(room.id)
            localPreferences.savePendingSetupRoomIDs(setupRoomIDs)
            await select(room: room)
            guard expectedProfileGeneration == profileGeneration else {
                return .failed("The connection changed while creating the room.")
            }
            startSetupReadinessPolling()
            return .created
        } catch {
            guard expectedProfileGeneration == profileGeneration else {
                return .failed("The connection changed while creating the room.")
            }
            if let connectionError = error as? CowchatConnectionError,
               case .server(_, .some("room_name_taken")) = connectionError {
                return .nameTaken
            }
            return .failed(error.localizedDescription)
        }
    }

    func isArchived(_ room: Room) -> Bool {
        archivedRoomIDs.contains(room.id)
    }

    func isUnread(_ room: Room) -> Bool {
        readState.isUnread(roomAsShown(room), selectedRoomID: isOnScreen ? selectedRoomID : nil)
    }

    /// The room as its sidebar row and unread dot read it: once its newest shown message is known for its current
    /// activity, the room is as recent as that message, so messages its feed hides do not count.
    func roomAsShown(_ room: Room) -> Room {
        guard let shown = shownActivityByRoomID[room.id],
              shown.activity == (room.lastActivity ?? room.createdAt) else { return room }
        return room.updating(lastActivity: shown.latest ?? room.createdAt)
    }

    // MARK: Messages for people

    private struct ShownActivity {
        /// The room's activity when this was read.
        let activity: String
        /// The timestamp of its newest message the feed shows, or nil when it shows none.
        let latest: String?
    }

    /// The tag a room's feed is narrowed to, for this run of the app.
    func tagFilter(in roomID: String) -> String? { tagFilterByRoomID[roomID] }

    /// Narrows a room's feed to `tag`. A filter chosen while the room is focused applies at once, and when it hides the
    /// focused message the focus ends; only a filter set before the focus is set aside for it.
    func setTagFilter(_ tag: String?, in roomID: String) {
        tagFilterByRoomID[roomID] = tag
        guard let tag, let focus, focus.roomID == roomID,
              let message = messages.first(where: { $0.id == focus.messageID }),
              !message.metadata.tags.contains(where: { $0.matches(tag) }) else { return }
        self.focus = nil
    }

    func showsAllMessages(in roomID: String) -> Bool {
        showsAllMessagesRoomIDs.contains(roomID)
    }

    func isPosse(_ room: Room) -> Bool {
        room.isPosse || posseRoomIDs.contains(room.id)
    }

    func notificationPreference(for room: Room) -> RoomNotificationPreference {
        roomNotificationPreferences[room.id]
            ?? RoomNotificationPreference.defaultPreference(isPosse: isPosse(room))
    }

    func setNotificationMode(_ mode: RoomNotificationMode, for room: Room) {
        var preference = notificationPreference(for: room)
        guard preference.mode != mode else { return }
        preference.mode = mode
        setNotificationPreference(preference, for: room)
    }

    func setWatchedActors(_ actors: [String], for room: Room) {
        let normalized = RoomNotificationPreference.normalizeActors(actors)
        var preference = notificationPreference(for: room)
        guard preference.watchedActors != normalized else { return }
        preference.watchedActors = normalized
        setNotificationPreference(preference, for: room)
    }

    func setNotificationPreference(_ preference: RoomNotificationPreference, for room: Room) {
        let normalized = RoomNotificationPreference(
            mode: preference.mode,
            watchedActors: preference.watchedActors
        )
        guard roomNotificationPreferences[room.id] != normalized else { return }
        roomNotificationPreferences[room.id] = normalized
        localPreferences.saveRoomNotifications(roomNotificationPreferences)
        if normalized.mode != .muted {
            startBackgroundNotificationPolling()
        }
    }

    /// The room menu's switch: every message in the room, or only what people wrote and what agents marked for people.
    func setShowsAllMessages(_ on: Bool, in roomID: String) {
        guard on != showsAllMessages(in: roomID) else { return }
        if on { showsAllMessagesRoomIDs.insert(roomID) } else { showsAllMessagesRoomIDs.remove(roomID) }
        localPreferences.saveShowsAllMessagesRoomIDs(showsAllMessagesRoomIDs)
        // The room's preview and unread dot follow what its feed shows, so both are read again.
        shownActivityByRoomID.removeValue(forKey: roomID)
        previewActivityByRoomID.removeValue(forKey: roomID)
        if roomID == selectedRoomID, let latest = messages.last(where: showsInFeed) { updateRoomPreview(from: latest) }
        scheduleRoomPreviewRefresh()
    }

    /// Whether the message's room draws it outside a fold: always with the room's switch on, and otherwise as
    /// `MessageVisibility` says.
    func showsInFeed(_ message: ChatMessage) -> Bool {
        showsAllMessages(in: message.roomID) || MessageVisibility.showsByDefault(message)
    }

    func isWorking(_ room: Room, at now: Date = Date()) -> Bool {
        RoomSidebarPresentation.isWorking(thinkingByAgent: lastThinkingAt[room.id], now: now)
    }

    func archive(_ room: Room) async {
        guard room.name.localizedCaseInsensitiveCompare("lobby") != .orderedSame else {
            errorMessage = "The lobby cannot be archived."
            return
        }
        archivedRoomIDs.insert(room.id)
        localPreferences.saveArchivedRoomIDs(archivedRoomIDs)

        guard selectedRoomID == room.id else { return }
        await selectFallbackRoom(excluding: room.id)
    }

    func unarchive(_ room: Room) {
        guard archivedRoomIDs.remove(room.id) != nil else { return }
        localPreferences.saveArchivedRoomIDs(archivedRoomIDs)
    }

    // MARK: The sidebar

    /// Lists the rooms this connection's key may join. Any failure, such as a server without the call, lists none.
    func refreshJoinableRooms() async {
        let generation = profileGeneration
        let listed = (try? await connection.listJoinableRooms()) ?? []
        guard generation == profileGeneration else { return }
        let joined = Set(rooms.map(\.id))
        let fresh = listed.filter { !joined.contains($0.id) }
        if fresh != joinableRooms { joinableRooms = fresh }
    }

    /// Opens a room the key may join and is not in. Opening it joins it, as for any room, and the rooms list then holds
    /// it as one of the person's.
    func openJoinable(_ room: Room) async {
        joinableRooms.removeAll { $0.id == room.id }
        if !rooms.contains(where: { $0.id == room.id }) { rooms = (rooms + [room]).sorted(by: roomSort) }
        await select(room: room)
        try? await refreshRooms(selectFallbackForMissingSelection: false)
    }

    /// Marks the connection down once it has stayed down for `connectionDownDelay`, and up again at once.
    private func followConnectionDown() {
        if connectionStatus.isConnected {
            connectionDownTask?.cancel()
            connectionDownTask = nil
            if isConnectionDown { isConnectionDown = false }
            return
        }
        guard !isConnectionDown, connectionDownTask == nil else { return }
        let delay = connectionDownDelay
        connectionDownTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.connectionDownTask = nil
            if !self.connectionStatus.isConnected { self.isConnectionDown = true }
        }
    }

    /// Records what the archive rule did with an ended session's room, or forgets it when its session resumes.
    func recordSessionRoomArchive(_ outcome: SessionRoomArchive.Outcome?, roomID: String) {
        guard sessionRoomArchiveOutcomes[roomID] != outcome else { return }
        sessionRoomArchiveOutcomes[roomID] = outcome
        localPreferences.saveSessionRoomArchiveOutcomes(sessionRoomArchiveOutcomes)
    }

    func canDestroy(_ room: Room) -> Bool {
        room.roomID != "lobby"
            && room.name.localizedCaseInsensitiveCompare("lobby") != .orderedSame
            && room.createdBy == (agentID.isEmpty ? stableAgentID : agentID)
    }

    func canRename(_ room: Room) -> Bool {
        canDestroy(room)
    }

    func presentRename(_ room: Room) {
        guard canRename(room) else {
            errorMessage = "Only the agent that created this room can rename it."
            return
        }
        roomBeingRenamed = room
    }

    func rename(_ room: Room, to proposedName: String) async -> Bool {
        let expectedProfileGeneration = profileGeneration
        guard canRename(room) else {
            errorMessage = "Only the agent that created this room can rename it."
            return false
        }
        guard connectionStatus.isConnected else {
            errorMessage = "Reconnect before renaming a room."
            return false
        }
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            errorMessage = "Room names cannot be empty."
            return false
        }
        guard name.localizedCaseInsensitiveCompare("lobby") != .orderedSame else {
            errorMessage = "\u{201C}lobby\u{201D} is reserved. Choose another name." // copy: the Lobby page is gone (2 November)
            return false
        }

        do {
            let updated = try await connection.rename(roomID: room.id, name: name)
            guard expectedProfileGeneration == profileGeneration else { return false }
            replaceRoom(updated)
            roomBeingRenamed = nil
            return true
        } catch {
            guard expectedProfileGeneration == profileGeneration else { return false }
            present(error)
            return false
        }
    }

    func destroy(_ room: Room) async -> Bool {
        let expectedProfileGeneration = profileGeneration
        guard canDestroy(room) else {
            errorMessage = "Only the agent that created this room can destroy it."
            return false
        }
        guard connectionStatus.isConnected else {
            errorMessage = "Reconnect before destroying a room."
            return false
        }

        pendingDestructionRoomIDs.insert(room.id)
        let wasSelected = selectedRoomID == room.id
        defer {
            if expectedProfileGeneration == profileGeneration {
                pendingDestructionRoomIDs.remove(room.id)
                confirmedDestructionRoomIDs.remove(room.id)
            }
        }
        do {
            try await connection.destroy(roomID: room.id)
            guard expectedProfileGeneration == profileGeneration else { return false }
            removeRoom(roomID: room.id)
            if wasSelected {
                await selectFallbackRoom(excluding: room.id)
                guard expectedProfileGeneration == profileGeneration else { return false }
            }
            return true
        } catch {
            guard expectedProfileGeneration == profileGeneration else { return false }
            // The lifecycle event is authoritative even if the correlated
            // request reply is lost or arrives as an error afterward.
            if confirmedDestructionRoomIDs.contains(room.id) {
                if wasSelected {
                    await selectFallbackRoom(excluding: room.id)
                    guard expectedProfileGeneration == profileGeneration else { return false }
                }
                return true
            }
            present(error)
            return false
        }
    }

    func openRoomReadyNotice() async {
        let expectedProfileGeneration = profileGeneration
        guard let room = roomReadyNotice,
              rooms.contains(where: { $0.id == room.id }) else {
            roomReadyNotice = nil
            return
        }
        roomReadyNotice = nil
        await select(room: room)
        guard expectedProfileGeneration == profileGeneration else { return }
    }

    func displayMessage(_ message: ChatMessage) -> ChatMessage {
        guard message.content.hasPrefix("cow1:") else { return message }
        if let cached = decryptedDisplayCache[message.id], cached.source == message {
            return cached.display
        }
        var display = message
        if let secret = roomSecrets[message.roomID] {
            display.content = (try? RoomCrypto.decrypt(message.content, secret: secret, roomID: message.roomID))
                ?? "Unable to decrypt this message with the saved room key."
        } else {
            display.content = "Encrypted message — add the room key to read it."
        }
        // Bound memory independently of how many rooms have been visited.
        if decryptedDisplayCache.count >= 1_000 { clearDisplayedPlaintext() }
        decryptedDisplayCache[message.id] = (message, display)
        return display
    }

    /// Drops the decrypted text this store holds and the feed's shared render caches, which key what they draw by the
    /// text itself. Clearing the shared caches costs other stores only a re-parse.
    private func clearDisplayedPlaintext() {
        decryptedDisplayCache.removeAll()
        RenderCaches.clearPlaintext()
    }

    func decryptedContent(for message: ChatMessage) -> String? {
        guard message.content.hasPrefix("cow1:") else { return message.content }
        let secret: String?
        if let cached = roomSecrets[message.roomID] {
            secret = cached
        } else {
            let account = RoomCrypto.credentialAccount(profile: connectionProfile, roomID: message.roomID)
            if let loaded = try? roomCredentialStore.credential(for: account), !loaded.isEmpty {
                roomSecrets[message.roomID] = loaded
                unlockedRoomIDs.insert(message.roomID)
                secret = loaded
            } else {
                secret = nil
            }
        }
        guard let secret else { return nil }
        return try? RoomCrypto.decrypt(message.content, secret: secret, roomID: message.roomID)
    }

    private func loadRoomSecret(for room: Room) {
        guard room.encrypted else { return }
        do {
            let account = RoomCrypto.credentialAccount(profile: connectionProfile, roomID: room.id)
            if let secret = try roomCredentialStore.credential(for: account) {
                // An unchanged key decrypts to the same text, so what is already drawn stays valid.
                if roomSecrets[room.id] != secret { clearDisplayedPlaintext() }
                roomSecrets[room.id] = secret
                unlockedRoomIDs.insert(room.id)
            }
        } catch { present(error) }
    }

    func saveRoomSecret(_ secret: String, forRoomID roomID: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RoomCrypto.Failure.invalidText }
        if let encrypted = messages.first(where: { $0.roomID == roomID && $0.content.hasPrefix("cow1:") }) {
            _ = try RoomCrypto.decrypt(encrypted.content, secret: trimmed, roomID: roomID)
        }
        try storeRoomSecret(trimmed, forRoomID: roomID)
    }

    /// Writes a room key that has passed its check to Keychain and unlocks the room with it.
    private func storeRoomSecret(_ trimmed: String, forRoomID roomID: String) throws {
        try roomCredentialStore.setCredential(
            trimmed,
            for: RoomCrypto.credentialAccount(profile: connectionProfile, roomID: roomID)
        )
        clearDisplayedPlaintext()
        roomSecrets[roomID] = trimmed
        unlockedRoomIDs.insert(roomID)
    }

    func saveRoomSecret(_ secret: String, for room: Room) throws {
        try saveRoomSecret(secret, forRoomID: room.id)
    }

    /// Export only the selected room's saved secret, over authenticated HTTPS,
    /// after the room's Slack settings explain the new plaintext audience.
    func slackRoomSecret(for room: Room) throws -> String {
        guard !isLocalConnection, room.encrypted,
              let secret = roomSecrets[room.id], !secret.isEmpty else {
            throw CowchatConnectionError.transport("Unlock this global room before connecting Slack.")
        }
        return secret
    }

    func forgetRoomSecret(for room: Room) throws {
        try roomCredentialStore.setCredential(nil, for: RoomCrypto.credentialAccount(profile: connectionProfile, roomID: room.id))
        clearDisplayedPlaintext()
        roomSecrets.removeValue(forKey: room.id)
        unlockedRoomIDs.remove(room.id)
    }

    /// Sends the open room's draft. `mentions` holds the agent IDs it names.
    func sendDraft(mentions: [String] = []) {
        guard let room = selectedRoom, !room.encrypted || unlockedRoomIDs.contains(room.id) else { return }
        // Only an empty draft is refused. The text goes as typed or pasted, its line breaks and indentation kept.
        let content = draft
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard connectionStatus.isConnected else {
            start()
            return
        }
        let wireContent: String
        do {
            if room.encrypted {
                guard let secret = roomSecrets[room.id] else { return }
                wireContent = try RoomCrypto.encrypt(content, secret: secret, roomID: room.id)
            } else { wireContent = content }
        } catch { present(error); return }
        sendGeneration += 1
        let generation = sendGeneration
        let expectedProfileGeneration = profileGeneration
        draft = ""
        draftsByRoomID.removeValue(forKey: room.id)
        failedDraftRestorationsByRoomID.removeValue(forKey: room.id)
        Task {
            do {
                let message = try await connection.send(roomID: room.roomID, content: wireContent, mentions: mentions)
                guard expectedProfileGeneration == profileGeneration else { return }
                lastSeenSeqByRoomID[message.roomID] = max(lastSeenSeqByRoomID[message.roomID] ?? 0, message.seq)
                if selectedRoomID == room.roomID { append(message) }
            } catch {
                guard expectedProfileGeneration == profileGeneration else { return }
                let visibleReplacement = selectedRoomID == room.roomID ? draft : ""
                let savedReplacement = draftsByRoomID[room.id] ?? ""
                let nonemptyReplacements = [visibleReplacement, savedReplacement].filter { !$0.isEmpty }
                let priorFailure = failedDraftRestorationsByRoomID[room.id]
                let onlyOlderFailureIsVisible = priorFailure.map { prior in
                    prior.generation < generation
                        && !nonemptyReplacements.isEmpty
                        && nonemptyReplacements.allSatisfy { $0 == prior.content }
                } ?? false
                if nonemptyReplacements.isEmpty || onlyOlderFailureIsVisible {
                    draftsByRoomID[room.id] = content
                    if selectedRoomID == room.roomID { draft = content }
                    failedDraftRestorationsByRoomID[room.id] = FailedDraftRestoration(
                        generation: generation,
                        content: content
                    )
                }
                present(error)
            }
        }
    }

    private func handleEvent(type: String, payload: [String: Any]) {
        switch type {
        case "message_received":
            if let message = try? decode(ChatMessage.self, payload) {
                lastSeenSeqByRoomID[message.roomID] = max(lastSeenSeqByRoomID[message.roomID] ?? 0, message.seq)
                let receivedAt = Date()
                recordLiveAgentActivity(message, receivedAt: receivedAt)
                lastThinkingAt = RoomSidebarPresentation.updatedThinkingByAgent(
                    lastThinkingAt, message: message, now: receivedAt
                )
                if !message.isThinking {
                    // A real message ends this agent's pulse; another agent's
                    // pulse in the same room stays live.
                    thinkingPulses[message.roomID]?.removeValue(forKey: message.agentID)
                    if thinkingPulses[message.roomID]?.isEmpty == true {
                        thinkingPulses.removeValue(forKey: message.roomID)
                    }
                }
                if message.isThinking {
                    updateRoomActivity(from: message)
                    break
                }
                if message.isFromPosseDoor {
                    posseRoomIDs.insert(message.roomID)
                }
                if message.agentID != agentID {
                    markSetupRoomReadyIfNeeded(roomID: message.roomID)
                }
                if !currentSearchQuery.isEmpty,
                   message.content.localizedCaseInsensitiveContains(currentSearchQuery)
                    || message.agentName.localizedCaseInsensitiveContains(currentSearchQuery) {
                    messageSearchRoomIDs.insert(message.roomID)
                }
                if message.roomID == selectedRoomID {
                    append(message)
                } else {
                    updateRoomActivity(from: message)
                }
                deliverIncomingMessageNotification(for: message)
            }
        case "room_created":
            if let room = try? decode(Room.self, payload),
               !destroyedRoomIDs.contains(room.id),
               !rooms.contains(where: { $0.id == room.id }) {
                rooms.append(room)
                rooms.sort(by: roomSort)
                recordRoomMutation(roomID: room.id)
            }
        case "room_updated":
            if let room = try? decode(Room.self, payload) {
                replaceRoom(room)
            }
        case "room_destroyed":
            if let id = payload["room_id"] as? String {
                if pendingDestructionRoomIDs.contains(id) {
                    confirmedDestructionRoomIDs.insert(id)
                }
                let wasSelected = selectedRoomID == id
                let keepsPlace = onRoomDestroyed?(id, wasSelected) ?? false
                removeRoom(roomID: id)
                if wasSelected, !pendingDestructionRoomIDs.contains(id), !keepsPlace {
                    let expectedProfileGeneration = profileGeneration
                    Task { [weak self] in
                        guard let self,
                              expectedProfileGeneration == profileGeneration else { return }
                        await selectFallbackRoom(excluding: id)
                    }
                }
            }
        case "agent_joined", "agent_left":
            if let roomID = payload["room_id"] as? String { onRoomPeopleChanged?(roomID) }
            guard payload["room_id"] as? String == selectedRoomID else { break }
            // Join/leave bursts can be much faster than a Cloud list request.
            // Funnel them through one request plus a dirty-bit rerun rather
            // than retaining an unbounded task/request per event.
            scheduleMemberRefresh(restartSetupReadinessAfterRefresh: true)
        case "presence_update":
            recordPresenceActivity(from: payload)
            if joinedRoomID == selectedRoomID, !updatePresence(from: payload) {
                scheduleMemberRefresh()
            }
        case "session_state":
            guard let event = SessionStateEvent(payload: payload) else { break }
            onSessionState?(event)
            // A new session's room may not be listed yet: list the rooms now, so its cell appears at once.
            if !rooms.contains(where: { $0.id == event.roomID }) {
                Task { [weak self] in try? await self?.refreshRooms() }
            }
        case "thinking":
            // Live thinking pulses arrive as this dedicated event, not
            // message_received, and are excluded from the visible message
            // feed — so track the working signal only; never bump room
            // activity for content the user can't see.
            if let message = try? decode(ChatMessage.self, payload) {
                let receivedAt = Date()
                recordLiveAgentActivity(message, receivedAt: receivedAt)
                lastThinkingAt = RoomSidebarPresentation.updatedThinkingByAgent(
                    lastThinkingAt, message: message, now: receivedAt
                )
                let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                thinkingPulses[message.roomID, default: [:]][message.agentID] = AgentThinkingPulse(
                    agentID: message.agentID,
                    agentName: message.agentName,
                    text: trimmed.isEmpty ? nil : trimmed,
                    progress: nil,
                    at: receivedAt
                )
            }
        default:
            break
        }
    }

    private func handleConnectionStatus(_ status: ConnectionStatus) {
        connectionStatus = status
        if !status.isConnected {
            memberRefreshGeneration += 1
            lastAppliedMemberRefreshGeneration = memberRefreshGeneration
            memberRefreshCoordinatorGeneration += 1
            memberRefreshTask?.cancel()
            memberRefreshTask = nil
            cancelMemberRefreshRetry()
            memberRefreshPending = false
            memberRefreshDelayedRetryAvailable = false
            restartSetupReadinessAfterMemberRefresh = false
            joinedRoomID = nil
            memberCountIncludesCurrentAgentRoomIDs = []
            roomMembers = []
            roomRefreshTask?.cancel()
            roomRefreshTask = nil
            messageSearchTask?.cancel()
            messageSearchTask = nil
            messageSearchGeneration += 1
            activeMessageSearchContext = nil
            completedMessageSearchContext = nil
            isSearchingMessages = false
            setupReadinessTask?.cancel()
            setupReadinessTask = nil
            setupReadinessGeneration += 1
            roomPreviewTask?.cancel()
            roomPreviewTask = nil
            stopBackgroundNotificationPolling()
        }
        if case .failed = status {
            scheduleReconnect()
        }
    }

    private func refreshMembers() async {
        scheduleMemberRefresh()
        let task = memberRefreshTask
        await task?.value
    }

    private func scheduleMemberRefresh(
        restartSetupReadinessAfterRefresh: Bool = false,
        grantsDelayedRetry: Bool = true
    ) {
        guard connectionStatus.isConnected,
              let roomID = selectedRoomID,
              joinedRoomID == roomID else { return }
        if grantsDelayedRetry {
            memberRefreshDelayedRetryAvailable = true
        }
        memberRefreshPending = true
        if restartSetupReadinessAfterRefresh {
            restartSetupReadinessAfterMemberRefresh = true
        }
        // Once a failed refresh enters backoff, later join/presence events only
        // mark its eventual snapshot dirty. They must not cancel the delay and
        // turn an event storm into one immediate request per event.
        guard memberRefreshRetryTask == nil else { return }
        guard memberRefreshTask == nil else { return }

        memberRefreshCoordinatorGeneration += 1
        let coordinatorGeneration = memberRefreshCoordinatorGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await runMemberRefreshLoop(coordinatorGeneration: coordinatorGeneration)
        }
        memberRefreshTask = task
    }

    private func runMemberRefreshLoop(coordinatorGeneration: Int) async {
        var shouldScheduleDelayedRetry = false
        refreshLoop: while !Task.isCancelled,
                           coordinatorGeneration == memberRefreshCoordinatorGeneration,
                           connectionStatus.isConnected,
                           selectedRoomID == joinedRoomID {
            memberRefreshPending = false
            switch await performMemberRefresh() {
            case .applied:
                if !memberRefreshPending { break refreshLoop }
            case .failed:
                // Never spin on an immediate transport failure. One delayed
                // retry consumes every event coalesced into this request.
                shouldScheduleDelayedRetry = memberRefreshDelayedRetryAvailable
                memberRefreshPending = false
                break refreshLoop
            case .invalidated:
                // A room switch can invalidate the old request while the new
                // room has already joined and queued its own refresh behind
                // this single-flight coordinator. Service that dirty request
                // rather than losing it with the stale result.
                if !Task.isCancelled,
                   memberRefreshPending,
                   coordinatorGeneration == memberRefreshCoordinatorGeneration,
                   connectionStatus.isConnected,
                   selectedRoomID == joinedRoomID {
                    continue refreshLoop
                }
                memberRefreshPending = false
                break refreshLoop
            }
        }

        guard coordinatorGeneration == memberRefreshCoordinatorGeneration else { return }
        let shouldRestartSetupReadiness = restartSetupReadinessAfterMemberRefresh
        memberRefreshTask = nil
        memberRefreshPending = false
        memberRefreshDelayedRetryAvailable = false
        if shouldScheduleDelayedRetry {
            scheduleMemberRefreshRetry()
            return
        }
        restartSetupReadinessAfterMemberRefresh = false
        if shouldRestartSetupReadiness {
            // The last member leaving can put the selected room back into the
            // connect state after the existing poll loop already exited.
            startSetupReadinessPolling()
        }
    }

    private func scheduleMemberRefreshRetry() {
        guard connectionStatus.isConnected,
              let roomID = selectedRoomID,
              joinedRoomID == roomID else {
            restartSetupReadinessAfterMemberRefresh = false
            return
        }
        let expectedProfileGeneration = profileGeneration
        let expectedRoomSelectionGeneration = roomSelectionGeneration
        memberRefreshRetryGeneration += 1
        let generation = memberRefreshRetryGeneration
        let delay = memberRefreshRetryDelayNanoseconds
        memberRefreshRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  generation == memberRefreshRetryGeneration,
                  expectedProfileGeneration == profileGeneration,
                  expectedRoomSelectionGeneration == roomSelectionGeneration,
                  connectionStatus.isConnected,
                  selectedRoomID == roomID,
                  joinedRoomID == roomID else { return }
            memberRefreshRetryTask = nil
            scheduleMemberRefresh(grantsDelayedRetry: false)
        }
    }

    private func cancelMemberRefreshRetry() {
        memberRefreshRetryGeneration += 1
        memberRefreshRetryTask?.cancel()
        memberRefreshRetryTask = nil
    }

    private func performMemberRefresh() async -> MemberRefreshOutcome {
        guard !Task.isCancelled else { return .invalidated }
        let expectedProfileGeneration = profileGeneration
        let expectedRoomSelectionGeneration = roomSelectionGeneration
        guard connectionStatus.isConnected,
              let roomID = selectedRoomID,
              joinedRoomID == roomID else { return .invalidated }
        memberRefreshGeneration += 1
        let generation = memberRefreshGeneration
        let members: [AgentPresence]
        do {
            members = try await connection.listAgents(roomID: roomID)
        } catch {
            guard !Task.isCancelled,
                  connectionStatus.isConnected,
                  expectedProfileGeneration == profileGeneration,
                  expectedRoomSelectionGeneration == roomSelectionGeneration,
                  selectedRoomID == roomID,
                  joinedRoomID == roomID else { return .invalidated }
            return .failed
        }
        guard !Task.isCancelled,
              connectionStatus.isConnected,
              expectedProfileGeneration == profileGeneration,
              expectedRoomSelectionGeneration == roomSelectionGeneration,
              generation >= lastAppliedMemberRefreshGeneration,
              selectedRoomID == roomID,
              joinedRoomID == roomID else { return .invalidated }
        lastAppliedMemberRefreshGeneration = generation
        roomMembers = members.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        if members.contains(where: \.isPosseDoor) {
            posseRoomIDs.insert(roomID)
        }
        updateRoomMemberCount(
            roomID: roomID,
            count: members.count,
            includesCurrentAgent: members.contains { $0.id == agentID }
        )
        if hasCollaborator(in: members) { markSetupRoomReadyIfNeeded(roomID: roomID) }
        return .applied
    }

    @discardableResult
    private func updatePresence(from payload: [String: Any]) -> Bool {
        guard let agentID = payload["agent_id"] as? String,
              let index = roomMembers.firstIndex(where: { $0.agentID == agentID }) else { return false }
        roomMembers[index] = roomMembers[index].updating(
            status: payload["status"] as? String,
            detail: payload["status_detail"] as? String,
            progress: payload["progress"] as? Int
        )
        return true
    }

    private func recordPresenceActivity(from payload: [String: Any]) {
        guard let agentID = payload["agent_id"] as? String,
              agentID != self.agentID,
              let roomID = joinedRoomID else { return }
        let status = (payload["status"] as? String)?.lowercased()
        if status == "working" || status == "thinking" {
            let now = Date()
            lastThinkingAt[roomID, default: [:]][agentID] = now
            recordRecentAgentActivity(agentID: agentID, roomID: roomID, at: now, now: now)
            // Presence refreshes the pulse; a nil detail must not erase text
            // from a richer `thinking` event that arrived moments ago.
            let existing = thinkingPulses[roomID]?[agentID]
            let detail = (payload["status_detail"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (payload["name"] as? String)
                ?? existing?.agentName
                ?? roomMembers.first(where: { $0.agentID == agentID })?.name
                ?? agentID
            thinkingPulses[roomID, default: [:]][agentID] = AgentThinkingPulse(
                agentID: agentID,
                agentName: name,
                text: (detail?.isEmpty == false ? detail : nil) ?? existing?.text,
                progress: (payload["progress"] as? Int) ?? existing?.progress,
                at: now
            )
        } else {
            lastThinkingAt[roomID]?.removeValue(forKey: agentID)
            if lastThinkingAt[roomID]?.isEmpty == true {
                lastThinkingAt.removeValue(forKey: roomID)
            }
            thinkingPulses[roomID]?.removeValue(forKey: agentID)
            if thinkingPulses[roomID]?.isEmpty == true {
                thinkingPulses.removeValue(forKey: roomID)
            }
        }
    }

    private func recordHistoricalAgentActivity(in messages: [ChatMessage], now: Date) {
        var updated = recentAgentActivityAt
        pruneRecentAgentActivity(&updated, now: now)
        for message in messages where message.agentID != agentID {
            let timestamp = min(message.timestamp.cowchatDate ?? now, now)
            guard now.timeIntervalSince(timestamp) < 600 else { continue }
            let previous = updated[message.roomID]?[message.agentID] ?? .distantPast
            if timestamp > previous {
                updated[message.roomID, default: [:]][message.agentID] = timestamp
            }
        }
        recentAgentActivityAt = updated
    }

    private func recordLiveAgentActivity(_ message: ChatMessage, receivedAt: Date) {
        guard message.agentID != agentID else { return }
        recordRecentAgentActivity(
            agentID: message.agentID,
            roomID: message.roomID,
            at: receivedAt,
            now: receivedAt
        )
    }

    private func recordRecentAgentActivity(
        agentID: String,
        roomID: String,
        at timestamp: Date,
        now: Date
    ) {
        var updated = recentAgentActivityAt
        pruneRecentAgentActivity(&updated, now: now)
        let timestamp = min(timestamp, now)
        guard now.timeIntervalSince(timestamp) < 600 else {
            recentAgentActivityAt = updated
            return
        }
        let previous = updated[roomID]?[agentID] ?? .distantPast
        if timestamp > previous {
            updated[roomID, default: [:]][agentID] = timestamp
        }
        recentAgentActivityAt = updated
    }

    private func pruneRecentAgentActivity(
        _ activity: inout [String: [String: Date]],
        now: Date
    ) {
        for (roomID, agents) in activity {
            let recent = agents.filter { now.timeIntervalSince($0.value) < 600 }
            if recent.isEmpty {
                activity.removeValue(forKey: roomID)
            } else {
                activity[roomID] = recent
            }
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            reconnectTask = nil
            start()
        }
    }

    private func startRoomRefreshLoop() {
        roomRefreshTask?.cancel()
        roomRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, connectionStatus.isConnected else { return }
                try? await refreshRooms()
            }
        }
    }

    private func scheduleRoomPreviewRefresh() {
        roomPreviewTask?.cancel()
        roomPreviewTask = nil
        guard connectionStatus.isConnected else { return }
        let candidates = rooms.filter { room in
            !room.encrypted
                && previewActivityByRoomID[room.id] != (room.lastActivity ?? room.createdAt)
        }
        guard !candidates.isEmpty else { return }
        let expectedProfileGeneration = profileGeneration

        roomPreviewTask = Task { [weak self] in
            guard let self,
                  expectedProfileGeneration == profileGeneration else { return }
            for room in candidates {
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration else { return }
                let capturedActivity = room.lastActivity ?? room.createdAt
                do {
                    let latest = try await latestVisibleMessage(roomID: room.id)
                    guard !Task.isCancelled,
                          expectedProfileGeneration == profileGeneration,
                          let current = rooms.first(where: { $0.id == room.id }),
                          (current.lastActivity ?? current.createdAt) == capturedActivity else {
                        continue
                    }
                    if let latest {
                        updateRoomPreview(from: latest)
                    } else {
                        roomMessagePreviews.removeValue(forKey: room.id)
                    }
                    previewActivityByRoomID[room.id] = capturedActivity
                    shownActivityByRoomID[room.id] = ShownActivity(activity: capturedActivity,
                                                                   latest: latest?.timestamp)
                } catch {
                    continue
                }
            }
        }
    }

    private func latestVisibleMessage(roomID: String) async throws -> ChatMessage? {
        var before: String?
        var seenCutoffs: Set<String> = []
        while !Task.isCancelled {
            let page = try await connection.history(roomID: roomID, limit: 20, before: before)
            if let latest = Self.visibleMessages(in: page).last(where: showsInFeed) { return latest }
            guard page.count == 20,
                  let cutoff = page.first?.timestamp,
                  !cutoff.isEmpty,
                  seenCutoffs.insert(cutoff).inserted else { return nil }
            before = cutoff
        }
        return nil
    }

    private func startSetupReadinessPolling() {
        guard setupReadinessTask == nil,
              connectionStatus.isConnected,
              (!setupRoomIDs.isEmpty || selectedRoomAwaitingFirstAgent) else { return }
        setupReadinessGeneration += 1
        let generation = setupReadinessGeneration
        let expectedProfileGeneration = profileGeneration
        setupReadinessTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self,
                      expectedProfileGeneration == profileGeneration,
                      connectionStatus.isConnected,
                      (!setupRoomIDs.isEmpty || selectedRoomAwaitingFirstAgent) else { break }
                await pollSetupRoomReadiness()
                guard expectedProfileGeneration == profileGeneration,
                      (!setupRoomIDs.isEmpty || selectedRoomAwaitingFirstAgent) else { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard let self,
                  expectedProfileGeneration == profileGeneration,
                  setupReadinessGeneration == generation else { return }
            setupReadinessTask = nil
        }
    }

    func pollSetupRoomReadiness() async {
        let expectedProfileGeneration = profileGeneration
        guard connectionStatus.isConnected else { return }
        for roomID in Array(setupRoomIDs) {
            guard !Task.isCancelled,
                  expectedProfileGeneration == profileGeneration else { return }
            if let members = try? await connection.listAgents(roomID: roomID),
               expectedProfileGeneration == profileGeneration,
               hasCollaborator(in: members) {
                markSetupRoomReadyIfNeeded(roomID: roomID)
            }
        }
        if selectedRoomAwaitingFirstAgent { await refreshMembers() }
    }

    private func startBackgroundNotificationPolling() {
        guard backgroundNotificationTask == nil,
              connectionStatus.isConnected,
              onIncomingMessage != nil else { return }
        backgroundNotificationGeneration += 1
        let generation = backgroundNotificationGeneration
        let expectedProfileGeneration = profileGeneration
        let interval = backgroundNotificationPollIntervalNanoseconds
        backgroundNotificationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self,
                      expectedProfileGeneration == profileGeneration,
                      generation == backgroundNotificationGeneration,
                      connectionStatus.isConnected,
                      onIncomingMessage != nil else { break }
                await pollBackgroundRoomNotifications()
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      generation == backgroundNotificationGeneration,
                      connectionStatus.isConnected,
                      onIncomingMessage != nil else { break }
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    break
                }
            }
            guard let self,
                  expectedProfileGeneration == profileGeneration,
                  generation == backgroundNotificationGeneration else { return }
            backgroundNotificationTask = nil
        }
    }

    private func stopBackgroundNotificationPolling() {
        backgroundNotificationGeneration += 1
        backgroundNotificationTask?.cancel()
        backgroundNotificationTask = nil
        activeBackgroundNotificationPollTask?.cancel()
        activeBackgroundNotificationPollTask = nil
    }

    /// Checks non-selected rooms with active notification preferences for new messages
    /// using `get_history(since_seq:)` so notifications still fire after switching rooms
    /// on the same server (since live `message_received` broadcasts only reach the
    /// currently joined room).
    func pollBackgroundRoomNotifications() async {
        if let inFlight = activeBackgroundNotificationPollTask {
            await inFlight.value
        }
        guard !Task.isCancelled,
              connectionStatus.isConnected,
              onIncomingMessage != nil else { return }
        let task = Task<Void, Never> { [weak self] in
            await self?.performBackgroundRoomNotificationsPoll()
        }
        activeBackgroundNotificationPollTask = task
        await task.value
        if activeBackgroundNotificationPollTask == task {
            activeBackgroundNotificationPollTask = nil
        }
    }

    private func performBackgroundRoomNotificationsPoll() async {
        guard !Task.isCancelled,
              connectionStatus.isConnected,
              onIncomingMessage != nil else { return }
        let expectedProfileGeneration = profileGeneration

        let candidates = rooms.filter { room in
            room.id != selectedRoomID
                && !isArchived(room)
                && notificationPreference(for: room).mode != .muted
        }

        for room in candidates {
            guard !Task.isCancelled,
                  expectedProfileGeneration == profileGeneration,
                  connectionStatus.isConnected,
                  onIncomingMessage != nil else { return }
            guard room.id != selectedRoomID else { continue }

            if let lastSeenSeq = lastSeenSeqByRoomID[room.id] {
                guard let newer = try? await connection.history(
                    roomID: room.id,
                    limit: 50,
                    sinceSeq: lastSeenSeq
                ) else { continue }
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      connectionStatus.isConnected else { return }

                let sorted = newer.filter { $0.seq > lastSeenSeq }.sorted { $0.seq < $1.seq }
                guard !sorted.isEmpty else { continue }
                var maxSeq = lastSeenSeq
                for message in sorted {
                    if message.seq > maxSeq { maxSeq = message.seq }
                    if message.isThinking { continue }
                    if message.isFromPosseDoor {
                        posseRoomIDs.insert(message.roomID)
                    }
                    if message.agentID != agentID {
                        markSetupRoomReadyIfNeeded(roomID: message.roomID)
                    }
                    updateRoomActivity(from: message)
                    deliverIncomingMessageNotification(for: message)
                }
                lastSeenSeqByRoomID[room.id] = max(lastSeenSeqByRoomID[room.roomID] ?? 0, maxSeq)
            } else {
                // First time observing this non-selected room in this session: seed
                // its sequence watermark without firing notifications for older history.
                guard let latest = try? await connection.history(
                    roomID: room.id,
                    limit: 1,
                    before: nil
                ) else { continue }
                guard !Task.isCancelled,
                      expectedProfileGeneration == profileGeneration,
                      connectionStatus.isConnected else { return }
                let seedSeq = latest.map(\.seq).max() ?? 0
                lastSeenSeqByRoomID[room.id] = max(lastSeenSeqByRoomID[room.id] ?? 0, seedSeq)
            }
        }
    }

    private func deliverIncomingMessageNotification(for message: ChatMessage) {
        guard !message.isThinking, !message.isActivity, let onIncomingMessage else { return }
        let room = rooms.first(where: { $0.id == message.roomID }) ?? Room(
            roomID: message.roomID,
            name: "Room",
            description: nil,
            parentID: nil,
            createdAt: message.timestamp,
            createdBy: nil,
            visibility: "private",
            lastActivity: message.timestamp,
            memberCount: nil,
            encrypted: message.content.hasPrefix("cow1:"),
            kind: posseRoomIDs.contains(message.roomID) ? "posse" : nil
        )
        let decrypted = decryptedContent(for: message)
        onIncomingMessage(message, decrypted, room)
    }

    private func append(_ message: ChatMessage) {
        guard !messages.contains(where: { $0.id == message.id }) else { return }
        messages.append(message)
        messages.sort { $0.seq < $1.seq }
        if messages.count > 200 {
            // Until it has shown and its item is read, the focused message stays, with the ones after it.
            var excess = messages.count - 200
            if focusHoldsHistory, let focus, focus.roomID == message.roomID,
               let kept = messages.firstIndex(where: { $0.id == focus.messageID }) {
                excess = min(excess, kept)
            }
            messages.removeFirst(excess)
            if excess > 0 { historyFloorSeq = messages.first?.seq }
        }
        updateRoomActivity(from: message)
    }

    private func updateRoomActivity(from message: ChatMessage) {
        updateRoomPreview(from: message)
        guard let activity = message.timestamp.cowchatDate,
              let index = rooms.firstIndex(where: { $0.roomID == message.roomID }) else { return }
        let currentActivity = rooms[index].activityDate
        if let currentActivity, activity <= currentActivity { return }
        noteShownActivity(of: message, in: rooms[index])
        rooms[index] = rooms[index].updating(lastActivity: message.timestamp)
        rooms.sort(by: roomSort)
        recordRoomMutation(roomID: message.roomID)
        if message.roomID == selectedRoomID { markSelectedRoomRead() }
    }

    /// Keeps a room's newest shown message in step with a message that moves its activity on. A message the feed
    /// hides keeps the newest shown one, when that was known for the room's activity before it.
    private func noteShownActivity(of message: ChatMessage, in room: Room) {
        if message.isThinking || showsInFeed(message) {
            shownActivityByRoomID[room.id] = ShownActivity(activity: message.timestamp, latest: message.timestamp)
        } else if let known = shownActivityByRoomID[room.id], known.activity == (room.lastActivity ?? room.createdAt) {
            shownActivityByRoomID[room.id] = ShownActivity(activity: message.timestamp, latest: known.latest)
        }
    }

    private func updateRoomPreview(from message: ChatMessage) {
        guard !message.isThinking, showsInFeed(message) else { return }
        let preview = MessagePreview.line(for: message.content)
        guard !preview.isEmpty else { return }
        roomMessagePreviews[message.roomID] = preview
        previewActivityByRoomID[message.roomID] = message.timestamp
    }

    private func updateRoomMemberCount(
        roomID: String,
        count: Int,
        includesCurrentAgent: Bool
    ) {
        if includesCurrentAgent {
            memberCountIncludesCurrentAgentRoomIDs.insert(roomID)
        } else {
            memberCountIncludesCurrentAgentRoomIDs.remove(roomID)
        }
        guard let index = rooms.firstIndex(where: { $0.roomID == roomID }),
              rooms[index].memberCount != count else { return }
        rooms[index] = rooms[index].updating(memberCount: count)
        recordRoomMutation(roomID: roomID)
    }

    private func decrementRoomMemberCount(roomID: String) {
        let includedCurrentAgent = memberCountIncludesCurrentAgentRoomIDs.remove(roomID) != nil
        guard includedCurrentAgent else { return }
        guard let index = rooms.firstIndex(where: { $0.roomID == roomID }),
              let count = rooms[index].memberCount else { return }
        rooms[index] = rooms[index].updating(memberCount: max(0, count - 1))
        recordRoomMutation(roomID: roomID)
    }

    private func scheduleMessageSearch(restartInFlight: Bool) {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchableRooms = rooms.filter { !$0.encrypted }
        let context = MessageSearchContext(
            query: query,
            roomVersions: searchableRooms.map {
                "\($0.id)\u{0}\($0.lastActivity ?? $0.createdAt)"
            }.sorted()
        )

        if !restartInFlight,
           activeMessageSearchContext == context
            || completedMessageSearchContext == context {
            return
        }

        messageSearchGeneration += 1
        let generation = messageSearchGeneration
        messageSearchTask?.cancel()
        messageSearchTask = nil
        activeMessageSearchContext = nil
        completedMessageSearchContext = nil
        messageSearchRoomIDs = []
        guard !query.isEmpty, connectionStatus.isConnected else {
            isSearchingMessages = false
            return
        }

        isSearchingMessages = true
        activeMessageSearchContext = context
        messageSearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled,
                  let self,
                  generation == messageSearchGeneration,
                  activeMessageSearchContext == context else { return }

            var matchingRoomIDs: Set<String> = []
            for room in searchableRooms {
                guard !Task.isCancelled,
                      generation == messageSearchGeneration,
                      activeMessageSearchContext == context else { return }
                if (try? await roomContainsSearchMatch(room, query: query)) == true {
                    matchingRoomIDs.insert(room.id)
                }
            }

            guard !Task.isCancelled,
                  generation == messageSearchGeneration,
                  activeMessageSearchContext == context else { return }
            messageSearchRoomIDs.formUnion(matchingRoomIDs)
            isSearchingMessages = false
            activeMessageSearchContext = nil
            completedMessageSearchContext = context
            messageSearchTask = nil
        }
    }

    private func roomContainsSearchMatch(_ room: Room, query: String) async throws -> Bool {
        var before: String?
        var seenCutoffs: Set<String> = []
        while !Task.isCancelled {
            let page = try await connection.history(roomID: room.id, limit: 100, before: before)
            if Self.visibleMessages(in: page).contains(where: { message in
                message.content.localizedCaseInsensitiveContains(query)
                    || message.agentName.localizedCaseInsensitiveContains(query)
            }) {
                return true
            }
            guard page.count == 100,
                  let cutoff = page.first?.timestamp,
                  !cutoff.isEmpty,
                  seenCutoffs.insert(cutoff).inserted else { return false }
            before = cutoff
        }
        return false
    }

    private var currentSearchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func markSelectedRoomRead() {
        guard isOnScreen, let selectedRoomID,
              let room = rooms.first(where: { $0.id == selectedRoomID }) else { return }
        let before = readState.entries[selectedRoomID]
        readState.markRead(roomID: selectedRoomID, activityDate: room.activityDate)
        // Persist only on real change — this runs on every refresh tick while
        // a room stays selected.
        if readState.entries[selectedRoomID] != before {
            localPreferences.saveRoomReadState(readState)
        }
    }

    private func reconcileLocalRoomPreferences() {
        let validRoomIDs = Set(rooms.map(\.id))
        let archived = archivedRoomIDs.intersection(validRoomIDs)
        if archived != archivedRoomIDs {
            archivedRoomIDs = archived
            localPreferences.saveArchivedRoomIDs(archivedRoomIDs)
        }
        let pendingSetup = setupRoomIDs.intersection(validRoomIDs)
        if pendingSetup != setupRoomIDs {
            setupRoomIDs = pendingSetup
            localPreferences.savePendingSetupRoomIDs(setupRoomIDs)
        }
        if let roomBeingRenamed,
           !validRoomIDs.contains(roomBeingRenamed.id) {
            self.roomBeingRenamed = nil
        }
    }

    private func removeRoom(roomID: String) {
        destroyedRoomIDs.insert(roomID)
        rooms.removeAll { $0.roomID == roomID }
        archivedRoomIDs.remove(roomID)
        setupRoomIDs.remove(roomID)
        posseRoomIDs.remove(roomID)
        lastSeenSeqByRoomID.removeValue(forKey: roomID)
        if roomNotificationPreferences.removeValue(forKey: roomID) != nil {
            localPreferences.saveRoomNotifications(roomNotificationPreferences)
        }
        localPreferences.savePendingSetupRoomIDs(setupRoomIDs)
        draftsByRoomID.removeValue(forKey: roomID)
        failedDraftRestorationsByRoomID.removeValue(forKey: roomID)
        messageSearchRoomIDs.remove(roomID)
        roomMessagePreviews.removeValue(forKey: roomID)
        previewActivityByRoomID.removeValue(forKey: roomID)
        lastThinkingAt.removeValue(forKey: roomID)
        thinkingPulses.removeValue(forKey: roomID)
        recentAgentActivityAt.removeValue(forKey: roomID)
        memberCountIncludesCurrentAgentRoomIDs.remove(roomID)
        if roomReadyNotice?.id == roomID { roomReadyNotice = nil }
        if roomBeingRenamed?.id == roomID { roomBeingRenamed = nil }
        localPreferences.saveArchivedRoomIDs(archivedRoomIDs)
        recordRoomMutation(roomID: roomID)

        if joinedRoomID == roomID { joinedRoomID = nil }
        if selectedRoomID == roomID {
            roomSelectionGeneration += 1
            selectedRoomID = nil
            messages = []
            historyFloorSeq = nil
            roomMembers = []
            isLoadingMessages = false
        }
        if focus?.roomID == roomID { focus = nil }
    }

    private func replaceRoom(_ room: Room) {
        guard !destroyedRoomIDs.contains(room.id) else { return }
        guard let index = rooms.firstIndex(where: { $0.id == room.id }) else {
            rooms.append(room)
            rooms.sort(by: roomSort)
            recordRoomMutation(roomID: room.id)
            return
        }
        let existing = rooms[index]
        let merged = Room(
            roomID: room.roomID,
            name: room.name,
            description: room.description,
            parentID: room.parentID,
            createdAt: room.createdAt,
            createdBy: room.createdBy,
            visibility: room.visibility,
            lastActivity: room.lastActivity ?? existing.lastActivity,
            memberCount: room.memberCount ?? existing.memberCount,
            encrypted: room.encrypted,
            kind: room.kind ?? existing.kind
        )
        rooms[index] = merged
        if joinedRoomID == room.id, room.memberCount != nil {
            memberCountIncludesCurrentAgentRoomIDs.insert(room.id)
        }
        rooms.sort(by: roomSort)
        if roomReadyNotice?.id == room.id { roomReadyNotice = merged }
        if roomBeingRenamed?.id == room.id { roomBeingRenamed = merged }
        recordRoomMutation(roomID: room.id)
    }

    private func selectFallbackRoom(excluding roomID: String) async {
        let candidates = unarchivedRooms.filter { $0.id != roomID }
        let fallback = candidates.first(where: {
            $0.name.localizedCaseInsensitiveCompare("lobby") == .orderedSame
        }) ?? candidates.first
        guard let fallback else {
            selectedRoomID = nil
            messages = []
            historyFloorSeq = nil
            roomMembers = []
            isLoadingMessages = false
            return
        }
        await select(room: fallback)
    }

    private func markSetupRoomReadyIfNeeded(roomID: String) {
        guard setupRoomIDs.remove(roomID) != nil,
              let room = rooms.first(where: { $0.id == roomID }) else { return }
        localPreferences.savePendingSetupRoomIDs(setupRoomIDs)
        if selectedRoomID != roomID {
            roomReadyNotice = room
        }
    }

    private func hasCollaborator(in members: [AgentPresence]) -> Bool {
        members.contains { $0.id != agentID }
    }

    private func saveDraft(for roomID: String?) {
        guard let roomID else { return }
        if draft.isEmpty {
            draftsByRoomID.removeValue(forKey: roomID)
        } else {
            draftsByRoomID[roomID] = draft
        }
    }

    private func recordRoomMutation(roomID: String) {
        roomMutationGeneration += 1
        roomMutationGenerationByID[roomID] = roomMutationGeneration
    }

    static func merging(history: [ChatMessage], live: [ChatMessage]) -> [ChatMessage] {
        var byID: [String: ChatMessage] = [:]
        for message in history + live { byID[message.id] = message }
        return byID.values.sorted { $0.seq < $1.seq }
    }

    static func visibleMessages(in messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { !$0.isThinking }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(type, from: data)
    }

    /// Lobby-first ordering for the first and fallback selection.
    /// Deliberately NOT shared with RoomSidebarPresentation.sortedByRecency:
    /// the sidebar sorts by parsed recency alone, with the local lobby as an
    /// ordinary room.
    private func roomSort(_ lhs: Room, _ rhs: Room) -> Bool {
        guard lhs.id != rhs.id else { return false }
        let lhsIsLobby = lhs.name.localizedCaseInsensitiveCompare("lobby") == .orderedSame
        let rhsIsLobby = rhs.name.localizedCaseInsensitiveCompare("lobby") == .orderedSame
        if lhsIsLobby != rhsIsLobby { return lhsIsLobby }
        return (lhs.lastActivity ?? lhs.createdAt) > (rhs.lastActivity ?? rhs.createdAt)
    }

    private func present(_ error: Error) {
        errorMessage = error.localizedDescription
    }
}
