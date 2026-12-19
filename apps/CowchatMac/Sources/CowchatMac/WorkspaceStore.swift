import Combine
import Foundation
import CowchatKit

enum GlobalSignupError: LocalizedError, Equatable {
    case signupClosed
    case rateLimited
    case malformedResponse
    case serverError(Int)

    var errorDescription: String? {
        switch self {
        case .signupClosed:
            return "This server doesn't hand out keys automatically. Paste an API key instead."
        case .rateLimited:
            return "The server is limiting new keys from your network. Try again later or paste an existing API key."
        case .malformedResponse:
            return "The server's signup reply was malformed."
        case let .serverError(status):
            return "The server could not create an API key (HTTP \(status))."
        }
    }
}

struct RedeemedInvite: Equatable {
    let apiKey: String
    let roomID: String
    let roomName: String?
}

/// A room an invite let the person into, bound to the connection that redeemed it: `keyScope` is the room key's
/// Keychain account on that connection (`RoomCrypto.credentialAccount`), which names its server and identity. A key
/// for the room is saved only while the Global connection still has that scope.
struct RedeemedRoom: Equatable, Sendable {
    let roomID: String
    let keyScope: String

    init(roomID: String, profile: ConnectionProfile) {
        self.roomID = roomID
        keyScope = RoomCrypto.credentialAccount(profile: profile, roomID: roomID)
    }
}

enum InviteRedeemError: LocalizedError, Equatable {
    case invalidInvite
    case rateLimited
    case malformedResponse
    case serverMismatch
    case promptServerMismatch(inviteOrigin: String, configuredOrigin: String)
    case redirectRefused(Int)
    case guestInviteRequiresNoExistingKey
    /// The invite let the person into the room, but the pasted room key doesn't open its messages. The invite is
    /// spent, so a retry saves a key for this room without sending the invite again.
    case roomKeyMismatch(RedeemedRoom)
    /// The invite let the person into the room, but its key could not be checked or saved.
    case roomKeyNotSaved(RedeemedRoom)
    /// Global's server or key changed after the invite let the person into the room, so no key is saved for it.
    case redeemedRoomMoved
    case serverError(Int, String?)

    var errorDescription: String? {
        switch self {
        case .invalidInvite:
            return "That invite didn't work. Check the code or ask for a new one."
        case .rateLimited:
            return "Too many invite attempts from this network. Try again in a few minutes."
        case .malformedResponse:
            return "The server's invite reply was malformed."
        case .serverMismatch:
            return "Sign out of your Cowchat account before redeeming an invite on another server."
        case let .promptServerMismatch(inviteOrigin, configuredOrigin):
            return "This invite is for \(inviteOrigin), but this Mac uses \(configuredOrigin)."
        case let .redirectRefused(status):
            return "The server tried to send the invite somewhere else (HTTP \(status)), so Cowchat stopped."
        case .roomKeyMismatch:
            return "You joined the room, but that room key doesn't open its messages. Check the key and try again."
        case .roomKeyNotSaved:
            return "You joined the room, but its key couldn't be saved. Try again."
        case .redeemedRoomMoved:
            return "This Mac's server or key changed after you joined, so the room key wasn't saved."
        case .guestInviteRequiresNoExistingKey:
            return "This is a guest invite for an agent. Paste it into your agent instead."
        case let .serverError(status, detail):
            if let detail, !detail.isEmpty {
                return "Could not redeem invite (\(detail))."
            }
            return "Could not redeem invite (HTTP \(status))."
        }
    }
}

final class InviteRedeemHTTPDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Keeps local, shared global, and account global connections independent.
/// Room identifiers are scoped to the store that owns them.
@MainActor
final class WorkspaceStore: ObservableObject {
    enum Server: String, CaseIterable, Identifiable {
        case local
        case global
        case accountGlobal

        var id: String { rawValue }

        var label: String {
            switch self {
            case .local: return "Local"
            case .global: return "Global rooms · API key"
            case .accountGlobal: return "Global rooms · account"
            }
        }
    }

    /// What the window's main area shows instead of a room: the Inbox or the Team page, chosen from the sidebar, or the
    /// Friends page, from the toolbar's people button.
    enum Page: Equatable {
        case inbox
        case team
        case friends
    }

    let local: ChatStore
    let notifications: SocialNotifications
    let roomNotifications: LocalRoomNotifications
    /// The person's live sessions, each with its room, read from the account's rooms and `session_state`.
    let liveSessions = LiveSessions()
    let inbox: InboxStore
    let team = TeamStore()
    /// The page the main area shows, or nil while it shows the open room.
    @Published private(set) var page: Page? {
        didSet {
            if oldValue != page { invitationContextChanged() }
            showSelectedRooms()
        }
    }
    /// Where first run stands, and its wait for the first session to register.
    lazy var firstRun: FirstRun = {
        let firstRun = FirstRun(sessions: liveSessions, defaults: defaults)
        firstRun.onFirstSession = { [weak self] session in Task { await self?.finishFirstRun(opening: session) } }
        return firstRun
    }()
    /// Claude Code's plugin and Codex's hooks, as first run and Settings show them.
    let agentConnections: AgentConnections
    /// The account's teams and the one chosen in the Team page's team field, which picks the team the Team page shows.
    lazy var teams: TeamChoice = {
        let teams = TeamChoice(defaults: defaults)
        teams.onChoiceChanged = { [weak self] in
            guard let self else { return }
            self.team.use(teamID: teams.chosen?.id)
            // Only the Team page reads the team. The teams load as the account signs in, before its friends have, and
            // an Inbox read then would keep community senders' short names (navigation round 2, section 4.1).
            Task { await self.team.refresh(social: self.social) }
        }
        return teams
    }()
    /// The sheet that starts something, from the New menu, the File menu, a cell's right-click menu, a room's ⋯ menu
    /// or a friend's row on the Friends page (navigation note, section 7).
    @Published var starting: StartSheet?
    /// Whether an account room shows its People panel at its right (Patrick, 8 Dec). It stays as it is from room to
    /// room, and is kept on this Mac.
    @Published private(set) var showsRoomPeople = false
    private static let showsRoomPeopleKey = "CowchatMac.showsRoomPeople"
    /// The session rooms the archive rule is asking the server about now, so a room is asked about once at a time.
    private var sessionRoomArchiveChecks: Set<String> = []
    private var sessionRoomArchiveScheduled = false
    private var watchingAccount: Set<AnyCancellable> = []
    @Published private(set) var global: ChatStore? { didSet { showSelectedRooms() } }
    @Published private(set) var accountGlobal: ChatStore? { didSet { showSelectedRooms() } }
    @Published private(set) var activeServer: Server = .local { didSet { showSelectedRooms() } }

    /// Tells each connection whether the window shows its selected room: only the active server's, and only while no
    /// page covers it or the Inbox shows it beside its list. A room selected out of sight stays unread, so the archive
    /// rule doesn't take it.
    private func showSelectedRooms() {
        for server in Server.allCases {
            store(for: server)?.isOnScreen = showsSelectedRoom(of: server)
        }
    }

    /// Whether the window shows `server`'s selected room: in the main area with no page over it, or on the Inbox's
    /// right side as the room of its selected message.
    func showsSelectedRoom(of server: Server) -> Bool {
        guard activeServer == server else { return false }
        switch page {
        case nil:
            return true
        case .inbox:
            guard let item = inbox.selected, item.opensRoom, item.server == server else { return false }
            return store(for: server)?.selectedRoomID == item.roomID
        case .team, .friends:
            return false
        }
    }
    /// Inline error for the global-server settings card. Connection failures
    /// live on the store; this only carries save/enable problems.
    @Published var globalSetupError: String?
    /// The sidebar's filter. It is not kept, so the app starts on All, and it goes back to All on sign out when the
    /// signed-out sidebar does not offer it.
    @Published var sidebarFilter = SidebarFilter.all
    @Published var searchText = "" {
        didSet {
            local.searchText = searchText
            global?.searchText = searchText
            accountGlobal?.searchText = searchText
        }
    }

    private let preferences: ConnectionProfilePreferences
    private let socialCredentials: any CowchatCredentialStore
    private let socialSession: URLSession
    private let hostedCredentialFile: HostedAgentCredentialFile
    private let defaults: UserDefaults
    private let requestAPIKey: (URL) async throws -> String
    private let redeemInviteHTTP: (URL, String) async throws -> RedeemedInvite
    private let makeGlobalStore: (ConnectionProfile, Error?) -> ChatStore
    private let makeAccountStore: (ConnectionProfile) -> ChatStore

    lazy var social: SocialStore = {
        #if DEBUG
        let configured = DebugLoopback.current?.accountEndpoint.absoluteString ?? configuredGlobalValues().url
        #else
        let configured = configuredGlobalValues().url
        #endif
        let endpoint = URL(string: configured) ?? URL(string: ConnectionProfile.defaultGlobalURLString)!
        let social = SocialStore(endpoint: endpoint, credentials: socialCredentials, session: socialSession,
                                 hostedCredentialFile: hostedCredentialFile)
        social.onSessionChanged = { [weak self] session in
            guard let self else { return }
            // Signed out, first run starts over at its sign-in step, whether Sign out did it or another account
            // signing in over an expired sign-in. That account then picks up first run where its setup stands.
            if session == nil {
                self.firstRun.reset()
                self.firstRun.recordOnboarding(done: false)
            }
            self.notifications.setSession(session)
            self.useSocialSession(session)
            if session != nil { Task { await self.ensureHostedBotKeyIfHooksInstalled() } }
        }
        social.onSnapshot = { [weak self] snapshot in
            self?.notifications.receive(snapshot)
            Task { await self?.refreshPages() }
        }
        social.onRoomsChanged = { [weak self] in
            guard let self, self.social.savedSession != nil else { return }
            Task { try? await self.accountGlobal?.refreshRooms() }
        }
        social.$rooms.dropFirst().sink { [weak self] rooms in
            guard let self else { return }
            self.liveSessions.update(from: rooms, viewerID: self.social.account?.id)
            self.scheduleSessionRoomArchive()
            let conversations = Dictionary(
                rooms.filter { $0.isConversation && !self.endedConversationIDs.contains($0.roomId) }
                    .map { ($0.roomId, ConversationRoom(ownerID: $0.ownerId, conversation: $0.conversation)) },
                uniquingKeysWith: { first, _ in first })
            if conversations != self.conversations { self.conversations = conversations }
            let known = Set(rooms.map(\.roomId))
            if known != self.knownAccountRoomIDs { self.knownAccountRoomIDs = known }
        }
        .store(in: &self.watchingSocial)
        return social
    }()

    private var watchingSocial: Set<AnyCancellable> = []

    /// The participants of the account rooms the person opens, which mentions and their marks are read from.
    lazy var participants: RoomParticipants = {
        let participants = RoomParticipants { [weak self] roomID in
            guard let self else { throw CancellationError() }
            return try await self.social.readingAPI().social(["rooms", roomID, "participants"])
        }
        participants.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watchingSocial)
        return participants
    }()
    /// The person's own sessions' wake choices, which the sidebar's, the room's and Team's menus change.
    lazy var sessionWakes: SessionWakes = {
        let wakes = SessionWakes()
        wakes.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watchingSocial)
        return wakes
    }()

    /// The menu for the person's own live sessions among `ids`, on a server that keeps wake choices.
    func wakeMenu(for ids: [String]) -> SessionWakes.Menu? {
        sessionWakes.menu(for: SessionWakes.editable(ids, live: liveSessions.sessions), social: social)
    }

    /// Applies a menu's choice to the person's own sessions among `ids`, with its failure shown at `origin`.
    func chooseWake(_ choice: SessionWakeChoice, for ids: [String], from origin: SessionWakes.Origin) {
        let editable = SessionWakes.editable(ids, live: liveSessions.sessions)
        Task { await sessionWakes.choose(choice, for: editable, from: origin, social: social, participants: participants) }
    }

    /// Picks the choice that failed at `origin` again, as its Retry does.
    func retryWake(at origin: SessionWakes.Origin) {
        Task { await sessionWakes.retry(origin, social: social, participants: participants) }
    }

    /// Reads one of the person's sessions' choice again when the last reading is old, as its cell comes under the
    /// pointer or its room opens, so its menu ticks what is saved.
    func refreshWake(of session: LiveSession) {
        guard social.sessionWakeSupported else { return }
        Task { await sessionWakes.refresh(session.id, social: social) }
    }

    /// The account's teams loading, cancelled when another account signs in.
    private var loadingTeams: Task<Void, Never>?

    @Published private(set) var pendingFriendInvitation: FriendInvitationRoute?
    private static let pendingFriendInvitationKey = "CowchatMac.pendingFriendInvitation"

    func receiveFriendInvitation(_ url: URL) {
        guard let invitation = FriendInvitationRoute.parse(url) else { return }
        pendingFriendInvitation = invitation
        defaults.set(try? JSONEncoder().encode(invitation), forKey: Self.pendingFriendInvitationKey)
    }

    func clearFriendInvitation(_ invitation: FriendInvitationRoute) {
        guard pendingFriendInvitation == invitation else { return }
        pendingFriendInvitation = nil
        defaults.removeObject(forKey: Self.pendingFriendInvitationKey)
    }

    /// The sign-in the account's pages and connection were set up for.
    private var usedSession: SocialSession?

    func useSocialSession(_ session: SocialSession?) {
        if let session, let used = usedSession, let store = accountGlobal, used.account.id == session.account.id,
           used.scopeId == session.scopeId, used.endpoint == session.endpoint,
           let profile = try? ConnectionProfile.socialSession(session) {
            // The same account signing in again over an expired sign-in, or linking another Google account: only its
            // key is new. Its connection, rooms and drafts, its pages and what they show stay, and the connection
            // starts again with the new key.
            usedSession = session
            store.renewKey(profile)
            return
        }
        usedSession = session
        endedConversationIDs = []
        endedConversationID = nil
        accountGlobal?.shutdownForRemoval()
        accountGlobal = nil
        watchingAccount = []
        liveSessions.clear()
        participants.clear()
        sessionWakes.clear()
        invitationContextChanged()
        inbox.use(account: session?.account, scope: session.map(Self.accountScope))
        team.use(accountID: session?.account.id)
        // The teams load as the account signs in. Waiting for the Team page would load the default team first and then
        // the chosen one (navigation round 2, section 4.1).
        loadingTeams?.cancel()
        loadingTeams = Task { [teams, social] in
            await teams.load(for: session, using: session == nil ? nil : try? social.readingAPI())
        }
        // Signed in, the app opens on the Inbox, which gathers what needs the person across rooms (Patrick, 2
        // November). The account store still selects a room underneath, which shows when its cell is pressed.
        page = session == nil ? nil : .inbox
        if !SidebarFilter.offered(signedIn: session != nil).contains(sidebarFilter) { sidebarFilter = .all }
        if let session, let profile = try? ConnectionProfile.socialSession(session) {
            let store = makeAccountStore(profile)
            store.searchText = searchText
            accountGlobal = store
            watchSessions(on: store)
            store.start()
            liveSessions.update(from: social.rooms, viewerID: session.account.id)
        }
        if activeServer == .accountGlobal, accountGlobal == nil {
            // Signed out, the window opens on this Mac's lobby, whose chat the sidebar lists. A hosted lobby is hidden.
            activeServer = .local
        }
    }

    // MARK: Mentions

    /// The mentions a draft in an account room makes, resolved against the room's participants. When the room's list
    /// hasn't loaded and the draft has an @, it waits for the list.
    func mentions(in text: String, inAccountRoom roomID: String) async -> [String] {
        guard text.contains("@") else { return [] }
        let list = await participants.load(roomID)
        return mentionResolver(for: roomID, participants: list).mentions(in: text)
    }

    /// Sends the draft of an account room, with its @ words as mentions of the room's people, sessions and bots. When
    /// the room's participants haven't loaded and the draft has an @, it waits for them, then reads the mentions from
    /// the draft as it is when sent, so an edit made meanwhile goes out with its own mentions. A conversation room's
    /// draft goes as `sendConversationDraft` sends it. A room the account's list doesn't name yet may be a
    /// conversation, whose message must mention its session, so the list is read again first, and nothing goes while
    /// it still doesn't name the room.
    func sendAccountDraft(in store: ChatStore, roomID: String) async {
        if !knowsAccountRoom(roomID) {
            await social.refreshRooms()
            guard store.selectedRoomID == roomID, knowsAccountRoom(roomID) else { return }
        }
        if isConversation(roomID, on: .accountGlobal) {
            sendConversationDraft(in: store, roomID: roomID)
            return
        }
        var list = participants[roomID]
        if list == nil, store.draft.contains("@") {
            list = await participants.load(roomID)
            guard store.selectedRoomID == roomID else { return }
        }
        store.sendDraft(mentions: mentionResolver(for: roomID, participants: list).mentions(in: store.draft))
    }

    /// The resolver for an account room: its participants, and the live session the room was made for, which is
    /// always admitted to it even where a 0.9.16 server leaves sessions out of the list.
    func mentionResolver(for roomID: String, participants list: SocialParticipants?) -> MentionResolver {
        MentionResolver(participants: list, viewerID: social.account?.id, roomSession: roomSession(of: roomID))
    }

    /// The live session an account room was made for, as an agent named by the room.
    func roomSession(of roomID: String) -> SocialAgent? {
        guard let room = social.rooms.first(where: { $0.roomId == roomID }), let session = room.session,
              !liveSessions.hasEnded(session) else { return nil }
        return SocialAgent(id: session.agentId, ownerId: room.ownerId, name: room.name, discoverable: false)
    }

    // MARK: Conversations with a teammate's session

    /// An account room that is a teammate's conversation with one session (Google teams plan, T3): the session's owner,
    /// and the conversation's record, as the account's room list last gave them.
    struct ConversationRoom: Equatable {
        let ownerID: String
        let conversation: SocialRoom.Conversation?
    }

    /// The account's conversation rooms by room ID, published apart from the room list and only when one changes, so a
    /// room view redraws when its owner approves.
    @Published private(set) var conversations: [String: ConversationRoom] = [:]
    /// Every room the account's room list names, published only when the set changes. The connection can list a room
    /// first, and until the account's list names it the Mac doesn't know whether it is a conversation.
    @Published private(set) var knownAccountRoomIDs: Set<String> = []
    /// The conversation rooms the server ended while this account was signed in, which stay out of `conversations`
    /// should an older room list still name them.
    private(set) var endedConversationIDs: Set<String> = []

    /// Whether the account's room list names an account room, so the Mac knows whether it is a conversation, whose
    /// messages must mention its session. Until then the room takes no message.
    func knowsAccountRoom(_ roomID: String) -> Bool {
        knownAccountRoomIDs.contains(roomID)
    }

    /// The conversation an account room holds: who asked, the session, and whether its owner has approved. Nil for
    /// any other room.
    func conversation(inRoom roomID: String) -> SocialRoom.Conversation? {
        conversations[roomID]?.conversation
    }

    /// Whether a room is a teammate's conversation with one session, which both people can only leave: the server
    /// refuses invitations, guest links, renaming, deleting and removing either person or the session there.
    func isConversation(_ roomID: String, on server: Server) -> Bool {
        server == .accountGlobal && conversations[roomID] != nil
    }

    // copy:
    /// What a conversation room says over its field until its owner approves, when the server refuses every message
    /// in it: "Waiting for Nico to approve" to the person who asked, by the owner's first name once the room's people or
    /// the Team page have named him, and to the owner where they answer. Nil once approved, and in any other room.
    func conversationWaitingLine(roomID: String) -> String? {
        guard let room = conversations[roomID], room.conversation?.isApproved != true else { return nil }
        if room.ownerID == social.account?.id { return "Waiting for your approval in the Inbox" }
        let owner = participants[roomID]?.members.first { $0.id == room.ownerID }
            ?? team.people.first { $0.account.id == room.ownerID }?.account
        return owner.map { "Waiting for \(InboxItem.firstName(of: $0.displayName)) to approve" } ?? "Waiting for approval"
    }

    /// The conversation room the server ended while it was open, whose place in the main area says so until another
    /// room opens.
    @Published private(set) var endedConversationID: String?

    // copy:
    static let conversationEndedLine = "This conversation ended."

    /// A conversation room the server destroyed (`room_destroyed`), as it does when either person leaves, the owner
    /// declines, sharing stops or a membership ends: it is no longer a conversation the Mac can send to, and it leaves
    /// the account's room list as it leaves the connection's. Where it was open, in the main area or beside the Inbox,
    /// its place says the conversation ended. True when it was the connection's selected room, which then stays empty.
    /// Any other room is left to the connection.
    @discardableResult
    func conversationEnded(_ roomID: String, wasSelected: Bool) -> Bool {
        guard social.rooms.contains(where: { $0.roomId == roomID && $0.isConversation }) else { return false }
        endedConversationIDs.insert(roomID)
        social.forget(roomID: roomID)
        if let item = inbox.selected, item.roomID == roomID, page == .inbox {
            inboxRoomProblem = InboxRoomProblem(itemID: item.id, message: Self.conversationEndedLine)
        }
        guard wasSelected else { return false }
        endedConversationID = roomID
        return true
    }

    // copy:
    /// The line a conversation room shows over its field while it takes no message: that its session has ended, whose
    /// history stays readable, or that it waits for its owner's approval. Nil in any other room.
    func conversationLine(roomID: String) -> String? {
        if conversations[roomID]?.conversation?.hasEnded == true { return "This session has ended." }
        return conversationWaitingLine(roomID: roomID)
    }

    /// Sends a conversation room's draft once its owner has approved, with the session's ID as its mention, put there
    /// directly. The typed text is never resolved for it, since an @ word can name a person's handle before a session
    /// and stops at a space. Until approval, and once the session has ended, nothing goes and the draft stays. True
    /// when the draft went.
    @discardableResult
    func sendConversationDraft(in store: ChatStore, roomID: String) -> Bool {
        guard store.selectedRoomID == roomID, let conversation = conversation(inRoom: roomID),
              conversation.isApproved, !conversation.hasEnded else { return false }
        store.sendDraft(mentions: [conversation.sessionId])
        return true
    }

    // MARK: Sessions and their rooms

    /// The account room made for one of the person's live sessions, once the account's rooms list it.
    func room(of session: LiveSession) -> Room? {
        accountGlobal?.rooms.first { $0.id == session.roomID }
    }

    /// The name of one of the person's own sessions, live or ended: its room's name, which the Inbox's titles use.
    func ownSessionName(of agentID: String) -> String? {
        guard let viewer = social.account?.id else { return nil }
        return social.rooms.first { $0.ownerId == viewer && $0.session?.agentId == agentID }?.name
    }

    /// Opens a session's room in the main area, as Add person and Add to session do once the invitation is sent, unless
    /// it fills the main area already. The Inbox showing it beside its list doesn't count. Nothing is drafted.
    func openSession(_ session: LiveSession) async {
        guard let store = accountGlobal else { return }
        if !store.rooms.contains(where: { $0.id == session.roomID }) { try? await store.refreshRooms() }
        guard accountGlobal === store, let room = store.rooms.first(where: { $0.id == session.roomID }) else { return }
        if !highlightsInSidebar(room, on: .accountGlobal) { await select(room: room, on: .accountGlobal) }
    }

    /// Hands the account store's `session_state` frames to the live sessions, lists the rooms again when one names a
    /// room the account has not listed, and runs the archive rule on each frame and when the rooms change.
    private func watchSessions(on store: ChatStore) {
        store.onSessionState = { [weak self, weak store] event in
            guard let self, let store, self.accountGlobal === store else { return }
            let isNew = !self.liveSessions.apply(event)
            if isNew { Task { await self.social.refreshRooms() } }
            // A session that starts or ends joins or leaves the open room's participants.
            if isNew || event.state == .ended, let open = store.selectedRoomID, self.participants[open] != nil {
                Task { await self.participants.refresh(open) }
            }
            // An ended session's room may archive, and a resumed one's may come back.
            self.scheduleSessionRoomArchive()
        }
        // First run's wait tries the first session's room again once the account's connection is back.
        store.onConnected = { [weak self, weak store] in
            guard let self, let store, self.accountGlobal === store else { return }
            self.firstRun.reconnected()
        }
        store.onRoomPeopleChanged = { [weak self, weak store] roomID in
            guard let self, let store, self.accountGlobal === store, self.participants[roomID] != nil else { return }
            Task { await self.participants.refresh(roomID) }
        }
        store.onRoomDestroyed = { [weak self, weak store] roomID, wasSelected in
            guard let self, let store, self.accountGlobal === store else { return false }
            return self.conversationEnded(roomID, wasSelected: wasSelected)
        }
        // Another room opening takes the ended conversation's place.
        store.$selectedRoomID.sink { [weak self] roomID in
            if roomID != nil, self?.endedConversationID != nil { self?.endedConversationID = nil }
        }
        .store(in: &watchingAccount)
        store.$rooms.map(\.count).removeDuplicates().sink { [weak self] _ in self?.scheduleSessionRoomArchive() }
            .store(in: &watchingAccount)
    }

    /// Runs the archive rule on the next turn, once however many changes ask for it.
    func scheduleSessionRoomArchive() {
        guard !sessionRoomArchiveScheduled else { return }
        sessionRoomArchiveScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.sessionRoomArchiveScheduled = false
            await self.applySessionRoomArchive()
        }
    }

    /// The archive rule for ended sessions (`SessionRoomArchive`): a resumed session's room comes back, and each ended
    /// session's room the rule has not handled, or that waits to be read, is checked against its participants. A
    /// failed participants call leaves the room for the next run.
    func applySessionRoomArchive() async {
        guard let store = accountGlobal, store.connectionStatus.isConnected, let viewer = social.account?.id else { return }
        let outcomes = store.sessionRoomArchiveOutcomes
        for roomID in SessionRoomArchive.resumed(social.rooms, viewerID: viewer, hasEnded: liveSessions.hasEnded,
                                                 outcomes: outcomes) {
            if outcomes[roomID] == .archived, let room = store.rooms.first(where: { $0.id == roomID }) {
                store.unarchive(room)
            }
            store.recordSessionRoomArchive(nil, roomID: roomID)
        }
        let candidates = SessionRoomArchive.roomsToCheck(social.rooms, viewerID: viewer, hasEnded: liveSessions.hasEnded,
                                                         outcomes: store.sessionRoomArchiveOutcomes)
        for candidate in candidates where !sessionRoomArchiveChecks.contains(candidate.roomId) {
            guard let room = store.rooms.first(where: { $0.id == candidate.roomId }) else { continue }
            if store.isArchived(room) {
                store.recordSessionRoomArchive(.archived, roomID: room.id)
                continue
            }
            if store.sessionRoomArchiveOutcomes[room.id] == .waiting,
               !SessionRoomArchive.isReady(isUnread: store.isUnread(room), isOpen: isSelected(room, on: .accountGlobal)) {
                continue
            }
            sessionRoomArchiveChecks.insert(room.id)
            defer { sessionRoomArchiveChecks.remove(room.id) }
            guard let api = try? social.readingAPI(),
                  let participants: SocialParticipants = try? await api.social(["rooms", room.id, "participants"]),
                  accountGlobal === store, social.account?.id == viewer else { continue }
            let decision = SessionRoomArchive.decide(
                hasSomeoneElse: SessionRoomArchive.hasSomeoneElse(members: participants.members, viewerID: viewer,
                                                                  roomID: room.id,
                                                                  sentInvitations: social.sentInvitations),
                isUnread: store.isUnread(room), isOpen: isSelected(room, on: .accountGlobal))
            switch decision {
            case .keep: store.recordSessionRoomArchive(.kept, roomID: room.id)
            case .wait: store.recordSessionRoomArchive(.waiting, roomID: room.id)
            case .archive:
                await store.archive(room)
                store.recordSessionRoomArchive(.archived, roomID: room.id)
            }
        }
    }

    var activeStore: ChatStore {
        switch activeServer {
        case .local: return local
        case .global: return global ?? local
        case .accountGlobal: return accountGlobal ?? local
        }
    }

    /// First run's Skip, which ends first run without waiting for the first session: the account's rooms are listed
    /// again and the Inbox shows. A list that fails still shows the Inbox, which then shows the account offline itself.
    /// Returns false only when the account changed meanwhile.
    func openStarter(session: SocialSession) async -> Bool {
        func isCurrent() -> Bool {
            social.savedSession?.scopeId == session.scopeId && social.savedSession?.deviceKey == session.deviceKey
        }
        guard isCurrent() else { return false }
        try? await accountGlobal?.refreshRooms()
        guard isCurrent() else { return false }
        await social.refreshRooms()
        guard isCurrent() else { return false }
        show(.inbox)
        // A session that registers later doesn't pull the person out of the Inbox into its room.
        firstRun.endWait()
        return true
    }

    func openCreatedSocialRoom(roomID: String) async -> Bool {
        guard let store = accountGlobal else { return false }
        do { try await store.refreshRooms() } catch { return false }
        guard let room = store.rooms.first(where: { $0.id == roomID }) else { return false }
        await select(room: room, on: .accountGlobal)
        return true
    }

    var isGlobalEnabled: Bool { global != nil }

    init(
        local: ChatStore,
        preferences: ConnectionProfilePreferences,
        defaults: UserDefaults = .standard,
        global: ChatStore? = nil,
        accountGlobal: ChatStore? = nil,
        makeGlobalStore: ((ConnectionProfile, Error?) -> ChatStore)? = nil,
        makeAccountStore: ((ConnectionProfile) -> ChatStore)? = nil,
        socialCredentials: any CowchatCredentialStore = KeychainCowchatCredentialStore(),
        socialSession: URLSession = SocialAPI.secureSession,
        hostedCredentialFile: HostedAgentCredentialFile = HostedAgentCredentialFile(),
        agentConnections: AgentConnections? = nil,
        roomNotifications: LocalRoomNotifications? = nil,
        requestAPIKey: @escaping (URL) async throws -> String = WorkspaceStore.requestAPIKeyOverHTTP,
        redeemInviteHTTP: @escaping (URL, String) async throws -> RedeemedInvite = {
            try await WorkspaceStore.redeemInviteOverHTTP($0, token: $1)
        }
    ) {
        self.local = local
        self.socialSession = socialSession
        self.hostedCredentialFile = hostedCredentialFile
        self.agentConnections = agentConnections ?? AgentConnections()
        self.notifications = SocialNotifications(defaults: defaults)
        self.roomNotifications = roomNotifications ?? LocalRoomNotifications()
        self.inbox = InboxStore(defaults: defaults)
        self.preferences = preferences
        self.socialCredentials = socialCredentials
        self.defaults = defaults
        showsRoomPeople = defaults.bool(forKey: Self.showsRoomPeopleKey)
        if let data = defaults.data(forKey: Self.pendingFriendInvitationKey),
           let pending = try? JSONDecoder().decode(FriendInvitationRoute.self, from: data),
           FriendInvitationRoute.validSlug(pending.slug), FriendInvitationRoute.normalizeEndpoint(pending.endpoint) != nil {
            pendingFriendInvitation = pending
        }
        self.global = global
        self.accountGlobal = accountGlobal
        self.makeGlobalStore = makeGlobalStore ?? { profile, configurationError in
            ChatStore(
                connection: CowchatConnection(profile: profile),
                defaults: defaults,
                connectionProfile: profile,
                connectionPreferences: preferences,
                connectionConfigurationError: configurationError
            )
        }
        self.makeAccountStore = makeAccountStore ?? { profile in
            ChatStore(connection: CowchatConnection(profile: profile), defaults: defaults, connectionProfile: profile)
        }
        self.requestAPIKey = requestAPIKey
        self.redeemInviteHTTP = redeemInviteHTTP
        if let global {
            wireRoomNotifications(on: global, server: .global)
        }
        showSelectedRooms()
        inbox.onSelectionChanged = { [weak self] in self?.showSelectedRooms() }
        // Read and done go to the account the Inbox shows, and to no other.
        inbox.api = { [weak self] in
            guard let self, let account = self.inbox.account, self.social.savedSession?.account.id == account.id else {
                throw CowchatConnectionError.notConnected
            }
            return try self.social.readingAPI()
        }
        // Connect while signed in gives the hooks the account's key. Signed out, it only installs them.
        self.agentConnections.onConnected = { [weak self] in _ = try await self?.social.ensureHostedBotKey() }
    }

    convenience init() {
        let defaults = AppDefaults.store
        let preferences = ConnectionProfilePreferences(
            defaults: defaults,
            credentialStore: KeychainCowchatCredentialStore()
        )
        #if DEBUG
        // Dev builds run as a bare `swift build` binary with no
        // Contents/Helpers, so allow the fixed Homebrew install locations as
        // helper fallbacks. Deliberately empty in release: the shipped app
        // only ever spawns the helper it was signed with.
        let devFallbackServerPaths = [
            "/opt/homebrew/bin/cowchat-server",
            "/usr/local/bin/cowchat-server",
        ]
        #else
        let devFallbackServerPaths: [String] = []
        #endif
        let local = ChatStore(
            connection: CowchatConnection(profile: .local),
            defaults: defaults,
            connectionProfile: .local,
            localServerSupervisor: Self.localServerSupervisor(devFallbackServerPaths: devFallbackServerPaths)
        )
        var global: ChatStore?
        if preferences.isGlobalEnabled() {
            global = Self.makeGlobalStore(preferences: preferences, defaults: defaults)
            if global == nil {
                // Enabled but nothing stored at all: an interrupted first-time
                // setup. Fall back to off rather than showing a broken server.
                preferences.setGlobalEnabled(false)
            }
        }
        self.init(local: local, preferences: preferences, defaults: defaults, global: global)
    }

    /// What starts the local server when it isn't running: the bundled one, or in a debug build one of the fallback
    /// paths. A debug build against servers on this Mac (`DebugLoopback`) starts none, so a stopped stand-in for the
    /// local server is never replaced by a server on the person's own port and files.
    static func localServerSupervisor(devFallbackServerPaths: [String]) -> LocalServerSupervisor? {
        #if DEBUG
        if DebugLoopback.current != nil { return nil }
        #endif
        return LocalServerSupervisor(devFallbackServerPaths: devFallbackServerPaths)
    }

    func start() {
        local.start()
        notifications.onOpenInboxItem = { [weak self] id in Task { await self?.openInboxItem(id: id) } }
        notifications.onOpenRoom = { [weak self] roomID, serverRaw in
            guard let server = Server(rawValue: serverRaw) else { return }
            Task { await self?.openRoom(id: roomID, on: server) }
        }
        notifications.setSession(social.savedSession)
        social.startMonitoring()
        global?.start()
        if let session = social.savedSession {
            useSocialSession(session)
            Task {
                // Keys New bot or a sign-out couldn't revoke are tried again whatever the hooks' state, so none
                // outlives a failure.
                await social.retryRevocations()
                await ensureHostedBotKeyIfHooksInstalled()
            }
        }
    }

    /// A signed-in launch, or a sign-in, with Claude Code's or Codex's hooks already installed: the hooks get a working
    /// key for the account's bot, as Connect would give them. Nothing is shown when it fails; Connect says why.
    func ensureHostedBotKeyIfHooksInstalled() async {
        await agentConnections.refresh()
        guard social.savedSession != nil, agentConnections.hasConnected else { return }
        _ = try? await social.ensureHostedBotKey()
    }

    func openRoom(id roomID: String, on server: Server) async {
        guard let store = store(for: server) else { return }
        if !store.rooms.contains(where: { $0.id == roomID }) {
            try? await store.refreshRooms(selectFallbackForMissingSelection: false)
        }
        guard let room = store.rooms.first(where: { $0.id == roomID }) else { return }
        await select(room: room, on: server)
    }

    func shutdownForAppTermination() async {
        social.stopMonitoring()
        await local.shutdownOwnedLocalServerForAppTermination()
    }

    func store(for server: Server) -> ChatStore? {
        switch server {
        case .local: return local
        case .global: return global
        case .accountGlobal: return accountGlobal
        }
    }

    func isSelected(_ room: Room, on server: Server) -> Bool {
        showsSelectedRoom(of: server) && store(for: server)?.selectedRoomID == room.id
    }

    /// Whether the sidebar highlights a room's cell: only while the room fills the main area with no page over it.
    /// While the Inbox shows its selected message's room beside its list, the Inbox's row is the one highlighted.
    func highlightsInSidebar(_ room: Room, on server: Server) -> Bool {
        page == nil && isSelected(room, on: server)
    }

    /// Makes a server's selection the one the chat pane shows (e.g. after
    /// creating a room on the non-active server).
    func activate(server: Server) {
        guard store(for: server) != nil else { return }
        activeServer = server
    }

    /// Opens a room in the main area: at its newest message, as the sidebar opens it, or at `messageID`, as an Inbox
    /// item opens it.
    func select(room: Room, on server: Server, focusing messageID: String? = nil) async {
        guard let store = store(for: server) else { return }
        page = nil
        activeServer = server
        if let messageID {
            await store.select(room: room, focusing: messageID)
        } else {
            awaitingRead = nil
            store.clearFocus()
            await store.select(room: room)
        }
        // The room that was open may be an ended session's, which archives once something else opens.
        scheduleSessionRoomArchive()
    }

    // MARK: The sidebar

    /// Every room of the three connections as the sidebar's list holds them, each with its live session and, for a
    /// room made for a session, that session's harness, live or ended.
    var sidebarRooms: [SidebarRoom] {
        Server.allCases.flatMap { server -> [SidebarRoom] in
            guard let store = store(for: server) else { return [] }
            let harnesses = server == .accountGlobal ? sessionHarnesses : [:]
            return RoomSidebarPresentation.listedRooms(store.rooms, on: server).map { room in
                SidebarRoom(server: server, room: store.roomAsShown(room),
                            session: server == .accountGlobal ? liveSessions.session(inRoom: room.id) : nil,
                            harness: harnesses[room.id],
                            isArchived: store.isArchived(room), isUnread: store.isUnread(room),
                            matchesMessages: store.messageSearchRoomIDs.contains(room.id),
                            hasPosseDoor: store.isPosse(room))
            }
        }
    }

    /// The harness of the session each account room was made for, live or ended, by room ID, as the account's room
    /// list gives it.
    private var sessionHarnesses: [String: LiveSession.Harness] {
        var harnesses: [String: LiveSession.Harness] = [:]
        for room in social.rooms {
            if let harness = room.session.flatMap({ LiveSession.Harness(rawValue: $0.harness) }) {
                harnesses[room.roomId] = harness
            }
        }
        return harnesses
    }

    /// The rooms the sidebar's search offers under To join: the Inbox's open invitations, and the rooms the API key may
    /// join and the person is not in.
    var sidebarJoinable: [SidebarJoinable] {
        let invitations = inbox.items.filter(\.isOpenInvitation).map {
            SidebarJoinable(name: $0.roomName, server: $0.server, at: $0.at, source: .invitation(itemID: $0.id))
        }
        let rooms = (global?.joinableRooms ?? []).map {
            SidebarJoinable(name: $0.name, description: $0.description, server: .global, at: $0.activityDate,
                            source: .room($0))
        }
        return invitations + rooms
    }

    /// Opens a room the API key may join and the person is not in, from the sidebar search's To join group. Opening it
    /// joins it.
    func openJoinable(_ room: Room) async {
        guard let store = global else { return }
        page = nil
        activeServer = .global
        await store.openJoinable(room)
        scheduleSessionRoomArchive()
    }

    /// Shows an open invitation from the sidebar search's To join group: the Inbox, with the invitation selected and
    /// its Join and Decline beside the list.
    func openInvitation(itemID: String) async {
        guard let item = inbox.items.first(where: { $0.id == itemID && $0.isOpenInvitation }) else { return }
        show(.inbox)
        await selectInInbox(item)
    }

    // MARK: The Inbox and Team

    /// Shows a page in the main area in place of the room, which stays open under it. The Inbox shows its selected
    /// message's room again at the message, which another room, or the same room opened at its newest, may have
    /// replaced in its store since. That waits its turn, and a selection made meanwhile, such as an invitation chosen
    /// from the sidebar's search, drops it.
    func show(_ page: Page) {
        self.page = page
        scheduleSessionRoomArchive()
        if page == .inbox, let item = inbox.selected, item.opensRoom,
           !showsSelectedRoom(of: item.server) || !focuses(item) {
            let selection = inbox.selectionCount
            Task { [weak self] in
                guard let self, self.inbox.selectionCount == selection else { return }
                await self.selectInInbox(item)
            }
        }
    }

    // MARK: The Inbox's selection

    /// Whether the store of an Inbox message's room holds the feed at that message, as showing the item left it.
    private func focuses(_ item: InboxItem) -> Bool {
        guard let messageID = item.messageID else { return true }
        let focus = store(for: item.server)?.focus
        return focus?.roomID == item.roomID && focus?.messageID == messageID
    }

    /// What the Inbox's right side shows for its selected item.
    enum InboxDetail: Equatable {
        case nothing
        /// An open invitation: who invited, the sessions to join with, Join and Decline. Not the room, which the person
        /// may not be able to open yet.
        case invitation(InboxItem)
        /// A teammate's request to talk to one of the person's sessions, with Approve and Decline.
        case conversationRequest(InboxItem)
        /// The owner's decline of the person's request, said on its own, since its room is gone.
        case notice(InboxItem)
        /// A message's room, selected in the store of its server, whose feed, field and Send the right side uses.
        case room(InboxItem, Server, roomID: String)
        /// The room while its store selects it.
        case loading(InboxItem)
        /// A room that can't be shown, with the reason.
        case unavailable(InboxItem, String)
    }

    /// Why the selected Inbox message's room can't be shown, for the item it was found for.
    private struct InboxRoomProblem {
        let itemID: String
        let message: String
    }

    @Published private var inboxRoomProblem: InboxRoomProblem?

    var inboxDetail: InboxDetail {
        guard let item = inbox.selected else { return .nothing }
        if item.isOpenInvitation { return .invitation(item) }
        if item.conversationRequest != nil { return .conversationRequest(item) }
        if item.isDeclineNotice { return .notice(item) }
        if let problem = inboxRoomProblem, problem.itemID == item.id { return .unavailable(item, problem.message) }
        guard showsSelectedRoom(of: item.server) else { return .loading(item) }
        return .room(item, item.server, roomID: item.roomID)
    }

    /// Selects an Inbox item for the right side. A message's room is selected in its own store, as opening it does, so
    /// the right side's feed, field and Send all use that room and nothing goes to a room that isn't shown, with its
    /// feed at the item's message, and the item is read once that message is on screen (`focusedMessageShown`). An
    /// answered invitation, which has no message, is read at once. An open invitation shows its answer instead, and
    /// stays unread until it is answered.
    func selectInInbox(_ item: InboxItem?) async {
        // A successful Join removes its own row on the next poll. Only navigation cancels opening the room.
        if item?.id != inbox.selectedID { invitationContextChanged() }
        inbox.select(item)
        inboxRoomProblem = nil
        awaitingRead = nil
        guard let item, !item.awaitsAnswer else { return }
        if item.messageID == nil { inbox.markRead(item) }
        // A decline notice's room is gone, so there is nothing to open.
        guard !item.isDeclineNotice else { return }
        guard let store = store(for: item.server) else {
            // copy:
            inboxRoomProblem = InboxRoomProblem(itemID: item.id, message: "Reconnect before opening this room.")
            return
        }
        if !store.rooms.contains(where: { $0.id == item.roomID }) { try? await store.refreshRooms() }
        guard inbox.selectedID == item.id, page == .inbox, self.store(for: item.server) === store else { return }
        guard let room = store.rooms.first(where: { $0.id == item.roomID }) else {
            // copy:
            inboxRoomProblem = InboxRoomProblem(itemID: item.id,
                                                message: "Can't open this room. You may no longer be in it.")
            return
        }
        activeServer = item.server
        if let messageID = item.messageID {
            awaitingRead = AwaitingRead(itemID: item.id, store: ObjectIdentifier(store), roomID: room.id,
                                        messageID: messageID)
            await store.focus(on: messageID, in: room)
        } else if store.selectedRoomID != room.id {
            await store.select(room: room)
        }
        showSelectedRooms()
        // The room that was shown may be an ended session's, which archives once something else opens.
        scheduleSessionRoomArchive()
    }

    /// Return in the Inbox's list: the selected message's room opens in the main window.
    func openInboxSelection() async {
        guard let item = inbox.selected, item.opensRoom else { return }
        await open(item)
    }

    /// Done, from a row, its menu or E: the items leave the list. When the selected one goes, the item after it is
    /// selected, or the one before it at the end.
    func markInboxDone(_ items: [InboxItem]) async {
        let next = inbox.selection(afterDone: items)
        let selectedGoes = items.contains { $0.id == inbox.selectedID && !$0.awaitsAnswer }
        inbox.markDone(items)
        if selectedGoes { await selectInInbox(next) }
    }

    /// Clear all: every item on screen is done, except the open invitations, which wait for an answer. A selected
    /// message goes with the rest, and nothing is selected after it.
    func clearInbox() async {
        let selectedGoes = inbox.selected.map { !$0.awaitsAnswer } ?? false
        inbox.markDone(inbox.items)
        if selectedGoes { await selectInInbox(nil) }
    }

    /// The scope the Inbox keeps its read state under: the server and the account, as the social notifications'.
    nonisolated static func accountScope(of session: SocialSession) -> String {
        SocialNotificationSnapshot(session: session, requests: [], invitations: []).accountScope
    }

    /// Polls the Team page's and the Inbox's endpoints, as the friends are polled, then hands the Inbox's new items to
    /// the Mac's notifications. Team goes first, since it says whose a community room's session is. The account's teams
    /// are read again first, so a team joined since appears in the team field and one left goes; a chosen team that
    /// answers 404 sends the page to the account's teams as they are now.
    func refreshPages() async {
        guard let session = social.savedSession else { return }
        await teams.load(for: session, using: try? social.readingAPI())
        guard social.savedSession?.account.id == session.account.id else { return }
        team.use(teamID: teams.chosen?.id)
        // Only a Team reply that arrived now says what is saved. One from before a save can't undo it.
        let readSince = sessionWakes.readTicket
        var answered = await team.refresh(social: social)
        if team.lostTeam {
            await teams.load(for: session, using: try? social.readingAPI())
            team.use(teamID: teams.chosen?.id)
            answered = await team.refresh(social: social)
        }
        if answered {
            sessionWakes.receive(team: team.people, viewer: session.account.id, readSince: readSince)
        }
        let people = social.friends.map(\.account) + [session.account]
        await inbox.refresh(social: social, community: global, people: people) { [team] in team.owner(of: $0) }
        guard social.savedSession?.account.id == session.account.id, inbox.isLoaded else { return }
        notifications.receiveInbox(inbox.items, session: session) { [weak self] item in
            item.title { id in self?.ownSessionName(of: id) }
        }
    }

    /// Pressing an Inbox message, or an answered invitation: its room opens in the main area, at the message, which is
    /// read once its feed shows it on screen (`focusedMessageShown`), or at its latest messages for an answered
    /// invitation, which is read once the room is selected. When the room cannot be opened, or the message can't be
    /// found, the item stays unread, and for a room the window's alert says so, as it does for the app's other failures.
    func open(_ item: InboxItem) async {
        guard let store = store(for: item.server) else {
            // copy:
            activeStore.errorMessage = "Reconnect before opening this room."
            return
        }
        if !store.rooms.contains(where: { $0.id == item.roomID }) { try? await store.refreshRooms() }
        guard let room = store.rooms.first(where: { $0.id == item.roomID }) else {
            // copy:
            activeStore.errorMessage = "Can't open this room. You may no longer be in it."
            return
        }
        guard let messageID = item.messageID else {
            await select(room: room, on: item.server)
            if isSelected(room, on: item.server) { inbox.markRead(item) }
            return
        }
        awaitingRead = AwaitingRead(itemID: item.id, store: ObjectIdentifier(store), roomID: room.id, messageID: messageID)
        await select(room: room, on: item.server, focusing: messageID)
    }

    /// The Inbox item opened last at its message, which is read once a feed shows that message on screen.
    private struct AwaitingRead {
        let itemID: String
        let store: ObjectIdentifier
        let roomID: String
        let messageID: String
    }

    /// One per opening, so a Mark as unread after the message showed sticks while it stays on screen.
    private var awaitingRead: AwaitingRead?

    /// A room's feed shows its focused message on screen: the Inbox item opened at it is read, once, and the store
    /// stops keeping the message past its trim.
    func focusedMessageShown(_ focus: ChatStore.MessageFocus, in store: ChatStore) {
        guard store.focus?.ticket == focus.ticket else { return }
        defer { store.endFocusHold(focus) }
        guard let awaiting = awaitingRead, awaiting.store == ObjectIdentifier(store), awaiting.roomID == focus.roomID,
              awaiting.messageID == focus.messageID else { return }
        awaitingRead = nil
        guard let item = inbox.items.first(where: { $0.id == awaiting.itemID }) else { return }
        inbox.markRead(item)
    }

    /// A click on an Inbox message's notification: the message's room opens in the main window. An open invitation, a
    /// conversation request or a decline notice opens the Inbox with it selected, and an item the Inbox no longer
    /// holds opens the Inbox.
    func openInboxItem(id: String) async {
        guard let item = inbox.items.first(where: { $0.id == id }), item.opensRoom else {
            show(.inbox)
            if let item = inbox.items.first(where: { $0.id == id }) { await selectInInbox(item) }
            return
        }
        await open(item)
    }

    /// A Join or Decline that failed, with what the server said, which the invitation pane shows for its item alone.
    /// Every account request shares `social.errorMessage`, People's Remove among them, so the pane doesn't read that.
    struct InvitationFailure: Equatable {
        let itemID: String
        let message: String
    }

    @Published private(set) var invitationFailure: InvitationFailure?

    private var invitationContext = UUID()

    private func invitationContextChanged() {
        invitationContext = UUID()
        if invitationFailure != nil { invitationFailure = nil }
    }

    /// A selection can move away and back while the request is out. A new visit has its own picks and error.
    private func answer(_ item: InboxItem, with ids: Set<String> = [],
                        _ request: (SocialAPI) async throws -> Void) async -> Bool {
        guard let scope = social.savedSession?.scopeId, item.awaitsAnswer, social.canPerform else { return false }
        let context = invitationContext
        invitationFailure = nil
        var failure: String?
        let success = await social.perform(refreshSessionsOnFailure: !ids.isEmpty, onFailure: { failure = $0 }, request)
        guard social.savedSession?.scopeId == scope, context == invitationContext else { return false }
        // The picker reports ended sessions itself. Clearing that message must not reveal a second, generic error.
        if let failure, inbox.selectedID == item.id, ids.isSubset(of: liveSessions.sessions.map(\.id)) {
            invitationFailure = InvitationFailure(itemID: item.id, message: failure)
        }
        return success
    }

    /// Join is allowed with no sessions. Never filter the selection down to an empty request here.
    @discardableResult
    func accept(_ item: InboxItem, with ids: Set<String>) async -> Bool {
        guard page == .inbox, inbox.selectedID == item.id, let invitationID = item.invitationID,
              let invitation = inbox.invitation(for: item), invitation.to.id == social.account?.id,
              invitation.roomId == item.roomID, let store = accountGlobal else { return false }
        let context = invitationContext
        let accepted = await answer(item, with: ids) { api in
            try await api.admit(ids, to: item.roomID, invitationID: invitationID)
        }
        guard accepted else { return false }
        inbox.markRead(item)
        await refreshPages()
        guard context == invitationContext, accountGlobal === store else { return false }
        if !store.rooms.contains(where: { $0.id == item.roomID }) { try? await store.refreshRooms() }
        guard context == invitationContext, accountGlobal === store else { return false }
        guard let room = store.rooms.first(where: { $0.id == item.roomID }) else {
            activeStore.errorMessage = "Can't open this room. You may no longer be in it."
            return false
        }
        if !ids.isEmpty { showRoomPeople(true, keep: false) }
        await select(room: room, on: .accountGlobal)
        return true
    }

    /// Approve on a teammate's conversation request (Google teams plan, T3): the requested session is admitted to the
    /// conversation room through `POST rooms/{id}/agents`, as adding a session to a room is, which marks the request
    /// approved. The request leaves the Inbox.
    @discardableResult
    func approve(_ item: InboxItem) async -> Bool {
        guard let request = item.conversationRequest else { return false }
        let approved = await answer(item) { api in try await api.admit([request.sessionID], to: item.roomID) }
        guard approved else { return false }
        inbox.remove(item)
        await refreshPages()
        return true
    }

    /// Decline, beside the list or in the row's menu: the invitation is declined, or a conversation request with
    /// `POST rooms/{id}/conversation/decline`, which ends that room, and the row leaves the Inbox.
    @discardableResult
    func decline(_ item: InboxItem) async -> Bool {
        if item.conversationRequest != nil {
            let declined = await answer(item) { api in
                let _: SocialAcknowledgement = try await api.social(["rooms", item.roomID, "conversation", "decline"],
                                                                    method: "POST", body: [:])
            }
            guard declined else { return false }
            inbox.remove(item)
            await refreshPages()
            return true
        }
        guard let invitationID = item.invitationID, let invitation = inbox.invitation(for: item),
              invitation.to.id == social.account?.id, invitation.roomId == item.roomID else { return false }
        let declined = await answer(item) { api in
            let _: SocialAcknowledgement = try await api.social(["room-invitations", invitationID, "decline"],
                                                                method: "POST")
        }
        guard declined else { return false }
        inbox.remove(item)
        await refreshPages()
        return true
    }

    // MARK: Starting things

    /// "New room…" in the New menu and the File menu. Rooms are made with no parent, since the app shows no folders
    /// (navigation round 2, section 3.7).
    func presentNewRoom() {
        starting = .newRoom(NewRoomRequest())
    }

    /// "Redeem invite…" (formerly "Join with invite code…"): works both when an
    /// API-key connection is already connected AND when no `.global` API key exists yet.
    func presentRedeemInvite() {
        guard canRedeemInvite else { return }
        starting = .joinWithCode
    }

    /// Redeeming an invite is always available: keyless HTTP mints a fresh API key when
    /// no `.global` API key is configured yet.
    var canRedeemInvite: Bool { true }

    /// Whether a room offers its copy action (`ChatStore.copyPromptTitle`): every room but an account room someone
    /// else owns, since only an account room's owner can mint the guest invite the prompt carries, and a conversation
    /// with a teammate's session, which takes no guests.
    func offersConnectPrompt(roomID: String, on server: Server) -> Bool {
        guard server == .accountGlobal else { return true }
        guard let viewer = social.account?.id, !isConversation(roomID, on: server) else { return false }
        return social.rooms.first { $0.roomId == roomID }?.ownerId == viewer
    }

    /// "Add person…" on one of the person's live sessions' rooms.
    func presentAddPerson(to session: LiveSession) {
        starting = .addPerson(session)
    }

    struct InviteDestination: Equatable, Sendable {
        let serverURL: URL
        let displayOrigin: String
        let mismatchMessage: String?
    }

    /// Resolves the destination server origin for display in the Redeem Invite sheet
    /// without touching Keychain, and reports any cross-server conflict before submission.
    func resolvedInviteDestination(promptServerURL: URL?) -> InviteDestination {
        let normalizedPrompt = promptServerURL.flatMap(ParsedInvite.normalizeServerURL)
        let configuredGlobalURL = global?.connectionProfile.endpointURL
            ?? preferences.loadSavedCloudURL().flatMap(URL.init(string:))

        if let configuredGlobalURL {
            if let normalizedPrompt, !ParsedInvite.sameOrigin(normalizedPrompt, configuredGlobalURL) {
                let inviteOrigin = ParsedInvite.displayOrigin(for: normalizedPrompt)
                let configuredOrigin = ParsedInvite.displayOrigin(for: configuredGlobalURL)
                return InviteDestination(
                    serverURL: normalizedPrompt,
                    displayOrigin: inviteOrigin,
                    mismatchMessage: InviteRedeemError.promptServerMismatch(
                        inviteOrigin: inviteOrigin,
                        configuredOrigin: configuredOrigin
                    ).errorDescription
                )
            }
            return InviteDestination(
                serverURL: configuredGlobalURL,
                displayOrigin: ParsedInvite.displayOrigin(for: configuredGlobalURL),
                mismatchMessage: nil
            )
        }

        if let sessionEndpoint = social.savedSession?.endpoint {
            if let normalizedPrompt, !ParsedInvite.sameOrigin(normalizedPrompt, sessionEndpoint) {
                return InviteDestination(
                    serverURL: normalizedPrompt,
                    displayOrigin: ParsedInvite.displayOrigin(for: normalizedPrompt),
                    mismatchMessage: InviteRedeemError.serverMismatch.errorDescription
                )
            }
            return InviteDestination(
                serverURL: sessionEndpoint,
                displayOrigin: ParsedInvite.displayOrigin(for: sessionEndpoint),
                mismatchMessage: nil
            )
        }

        let targetURL = normalizedPrompt
            ?? URL(string: ConnectionProfile.defaultGlobalURLString)!
        return InviteDestination(
            serverURL: targetURL,
            displayOrigin: ParsedInvite.displayOrigin(for: targetURL),
            mismatchMessage: nil
        )
    }

    /// Redeems an invite token or multi-line posse prompt snippet (with optional room key).
    /// - When `.global` already holds a connectable API key (or a saved Global profile exists
    ///   in preferences/Keychain even if Global was temporarily disabled), validates server
    ///   binding and redeems over the authenticated connection so the existing key is preserved.
    /// - When no Global profile exists yet, validates any prompt server URL against the signed-in
    ///   account session (if any), calls `POST <server>/api/invites/redeem` (without following
    ///   redirects) to mint a room-scoped key, stores it in Keychain, saves any parsed/provided
    ///   room key, connects, and opens the redeemed room.
    func redeemInvite(
        _ input: String,
        roomKey explicitRoomKey: String? = nil,
        serverURL explicitServerURL: URL? = nil
    ) async throws {
        guard let parsed = ParsedInvite.parse(
            input,
            explicitRoomKey: explicitRoomKey,
            explicitServerURL: explicitServerURL
        ) else {
            throw InviteRedeemError.invalidInvite
        }

        if let store = global, store.connectionProfile.isConnectable {
            try validateInviteForExistingGlobalProfile(
                parsed,
                configuredEndpoint: store.connectionProfile.endpointURL
            )
            try await redeemInviteAuthenticated(parsed, on: store)
            return
        }

        // Before choosing keyless HTTP redemption, check persisted preferences / Keychain for
        // an existing saved Global profile (for example when Global was disabled in memory or
        // Keychain was locked at launch). Any credential read error must surface before
        // consuming the invite so we never wipe or retire the user's saved Global key.
        if let persistedProfile = try preferences.loadConfiguredCloudProfile() {
            try validateInviteForExistingGlobalProfile(
                parsed,
                configuredEndpoint: persistedProfile.endpointURL
            )
            preferences.setGlobalEnabled(true)
            global?.shutdownForRemoval()
            attachGlobalStore(profile: persistedProfile, configurationError: nil, autoStart: false)
            guard let store = global else { return }
            try await redeemInviteAuthenticated(parsed, on: store)
            return
        }

        let targetServerURL: URL
        if let promptServerURL = parsed.serverURL {
            if let session = social.savedSession,
               !ParsedInvite.sameOrigin(promptServerURL, session.endpoint) {
                throw InviteRedeemError.serverMismatch
            }
            targetServerURL = promptServerURL
        } else {
            let fallbackURLString = social.savedSession?.endpoint.absoluteString ?? savedOrDefaultGlobalURL()
            guard let fallbackURL = URL(string: fallbackURLString) else {
                throw ConnectionProfileError.invalidCloudURL
            }
            targetServerURL = fallbackURL
        }

        guard let redeemURL = Self.inviteRedeemURL(forCloudURLString: targetServerURL.absoluteString) else {
            throw ConnectionProfileError.invalidCloudURL
        }
        let redeemed = try await redeemInviteHTTP(redeemURL, parsed.token)
        let candidate = try ConnectionProfile.cowchatCloud(
            urlString: targetServerURL.absoluteString,
            apiKey: redeemed.apiKey
        )
        if let session = social.savedSession,
           let candidateEndpoint = candidate.endpointURL,
           !ParsedInvite.sameOrigin(candidateEndpoint, session.endpoint) {
            throw InviteRedeemError.serverMismatch
        }
        let saved = try preferences.save(candidate)
        global?.shutdownForRemoval()
        attachGlobalStore(profile: saved, configurationError: nil, autoStart: false)
        social.configureEndpoint(saved.endpointURL!)
        guard let store = global else { return }
        store.selectedRoomID = redeemed.roomID
        await store.connect()
        guard global === store else { return }
        // The pasted key is checked against the room's history, so it is saved once connected.
        try await saveRoomKey(parsed.roomKey, for: RedeemedRoom(roomID: redeemed.roomID, profile: store.connectionProfile))
    }

    /// Saves the room key for a room an invite already let the person into, then opens the room. The invite is not
    /// sent again, since redeeming spends a single-use one: the Redeem invite sheet calls this when the key failed after
    /// the invite went through. A kept saved key is said once the room is open.
    /// A retry is refused once Global's server or key has changed, before any key is written.
    func saveRoomKey(_ roomKey: String?, for redeemed: RedeemedRoom) async throws {
        let roomID = redeemed.roomID
        guard let store = global,
              RedeemedRoom(roomID: roomID, profile: store.connectionProfile) == redeemed else {
            throw InviteRedeemError.redeemedRoomMoved
        }
        if !store.connectionStatus.isConnected {
            await store.connect()
            guard global === store, store.connectionStatus.isConnected else {
                throw InviteRedeemError.roomKeyNotSaved(redeemed)
            }
        }
        var kept = false
        if let roomKey = ParsedInvite.normalizeRoomKey(roomKey) {
            kept = try await store.saveRedeemedRoomSecret(roomKey, for: redeemed) == .keptSaved
        }
        guard global === store else { return }
        if !store.rooms.contains(where: { $0.id == roomID }) {
            try? await store.refreshRooms(selectFallbackForMissingSelection: false)
            guard global === store else { return }
        }
        guard let room = store.rooms.first(where: { $0.id == roomID }) else { return }
        await openRedeemed(room, on: store, keptSavedRoomKey: kept)
    }

    /// Opens a room an invite let the person into, and then tells them if its saved key was kept over the pasted one.
    /// Opening a room clears the store's message, so the notice is set after.
    private func openRedeemed(_ room: Room, on store: ChatStore, keptSavedRoomKey: Bool) async {
        await select(room: room, on: .global)
        if keptSavedRoomKey { store.errorMessage = ChatStore.keptSavedRoomKeyNotice }
    }

    private func validateInviteForExistingGlobalProfile(
        _ parsed: ParsedInvite,
        configuredEndpoint: URL?
    ) throws {
        if let promptServerURL = parsed.serverURL,
           let configuredEndpoint,
           !ParsedInvite.sameOrigin(promptServerURL, configuredEndpoint) {
            throw InviteRedeemError.promptServerMismatch(
                inviteOrigin: ParsedInvite.displayOrigin(for: promptServerURL),
                configuredOrigin: ParsedInvite.displayOrigin(for: configuredEndpoint)
            )
        }
        if parsed.isGuestInvite {
            throw InviteRedeemError.guestInviteRequiresNoExistingKey
        }
    }

    private func redeemInviteAuthenticated(
        _ parsed: ParsedInvite,
        on store: ChatStore
    ) async throws {
        if !store.connectionStatus.isConnected {
            await store.connect()
            guard global === store, store.connectionStatus.isConnected else {
                throw CowchatConnectionError.notConnected
            }
        }
        let redemption = try await store.redeemInvite(token: parsed.token, roomKey: parsed.roomKey)
        guard let room = redemption.room, global === store else { return }
        await openRedeemed(room, on: store, keptSavedRoomKey: redemption.keptSavedRoomKey)
    }

    /// The people of an account room other than the viewer.
    func people(of roomID: String) async -> [SocialAccount] {
        guard let api = try? social.readingAPI(),
              let participants: SocialParticipants = try? await api.social(["rooms", roomID, "participants"])
        else { return [] }
        return participants.members.filter { $0.id != social.account?.id }
    }

    /// New room's Create (add-new-company note, section 3b). An account room is made through `SocialStore.createRoom`
    /// with the draft, with no parent and with the people picked invited. A room on this Mac or the API key is made
    /// through `ChatStore.createRoom`. A taken name opens the room of that name when the person can see it. The new room
    /// opens on its connection.
    func createRoom(_ kind: NewRoomKind, name: String, draft: SocialRoomDraft) async -> NewRoomOutcome {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .account else {
            var draft = draft
            draft.name = name
            // copy:
            guard let made = await social.createRoom(draft) else {
                return .failed(social.errorMessage ?? "The room could not be made.")
            }
            _ = await openCreatedSocialRoom(roomID: made.roomID)
            if !made.uninvited.isEmpty {
                let names = made.uninvited.map { id in social.friends.first { $0.id == id }?.account.displayName ?? id }
                // copy:
                accountGlobal?.errorMessage = "The room was made, but \(ListFormatter.localizedString(byJoining: names)) could not be invited."
            }
            return .opened
        }
        // copy:
        guard let store = store(for: kind.server) else { return .failed("That connection isn't set up.") }
        switch await store.createRoom(name: name, description: "", isPublic: false) {
        case .created:
            page = nil
            activate(server: kind.server)
            scheduleSessionRoomArchive()
            return .opened
        case .nameTaken:
            if let existing = store.rooms.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                // The room already exists and the person can see it, so it opens.
                await select(room: existing, on: kind.server)
                return .opened
            }
            // copy:
            return .failed("A room named \u{201C}\(name)\u{201D} already exists on this server, but it isn't visible to you. Choose another name.")
        case let .failed(message):
            return .failed(message)
        }
    }

    /// Add person's Add (navigation note, section 7.4): each picked friend is invited to the session's own room through
    /// the room's invitations (Chad's plan, task 4). No room is made and nothing is posted, since the session already
    /// listens in its room. The room stays open, or opens when it wasn't. Returns the friends who could not be
    /// invited, in the order they were picked.
    func addPeople(_ friendIDs: [String], to session: LiveSession) async -> [String] {
        guard let api = try? social.readingAPI() else { return friendIDs }
        var failed: [String] = []
        for id in friendIDs {
            do {
                let _: SocialRoomInvitation = try await api.social(
                    ["rooms", session.roomID, "invitations"], method: "POST",
                    body: ["friend_id": id, "proposed_agent_ids": [String]()])
            } catch {
                failed.append(id)
            }
        }
        await social.refresh()
        if failed.count < friendIDs.count { await openSession(session) }
        return failed
    }

    /// A friend's "Add to session" on the Friends page (navigation round 2, section 6.1): the friend is invited to the
    /// session's room through `addPeople`, as Add person invites them, and the room opens. A friend already in the room
    /// or invited to it is sent nothing, and the room opens. False when the invitation failed.
    func addFriend(_ friendID: String, to session: LiveSession) async -> Bool {
        let invited = social.sentInvitations.contains {
            $0.roomId == session.roomID && $0.status == "pending" && $0.to.id == friendID
        }
        let isMember = await people(of: session.roomID).contains { $0.id == friendID }
        guard !invited, !isMember else {
            await openSession(session)
            return true
        }
        return await addPeople([friendID], to: session).isEmpty
    }

    /// Opens or closes the People panel, from the room header's people button or the panel's Done, and keeps the choice
    /// on this Mac unless `keep` is false, as a capture run's opening isn't, so its later screens open without it.
    func showRoomPeople(_ shown: Bool, keep: Bool = true) {
        showsRoomPeople = shown
        if keep { defaults.set(shown, forKey: Self.showsRoomPeopleKey) }
    }

    /// Pressing a Team row that opens a room: the room its session works in, on the account.
    func open(_ row: TeamSessionRow) async {
        guard let roomID = row.room?.roomId, let store = accountGlobal else { return }
        if !store.rooms.contains(where: { $0.id == roomID }) { try? await store.refreshRooms() }
        guard let room = store.rooms.first(where: { $0.id == roomID }) else { return }
        await select(room: room, on: .accountGlobal)
    }

    /// The session whose Message waits for the server, which keeps every Message from being pressed again meanwhile.
    @Published private(set) var messagingSessionID: String?

    /// Message on a teammate's session (Google teams plan, T3): the server returns the one conversation room kept for
    /// the person and that session, made and sent to its owner's Inbox as a request the first time, on the team the
    /// page shows. The room it returns, with its conversation's state, goes on the account's room list at once, so the
    /// room is known as a conversation even when the list's own refresh is still out or failed. The room opens, listed
    /// on the connection first. A refusal, such as a session that has ended or an owner who stopped sharing, says so in
    /// the window's alert.
    func message(_ row: TeamSessionRow) async {
        guard messagingSessionID == nil, let store = accountGlobal else { return }
        messagingSessionID = row.id
        defer { messagingSessionID = nil }
        let body: [String: Any] = team.team.map { ["team_id": $0.id] } ?? [:]
        var returned: SocialRoom?
        var failure: String?
        let opened = await social.perform(onFailure: { failure = $0 }) { api in
            let room: SocialRoom = try await api.social(["team", "sessions", row.id, "conversation"], method: "POST",
                                                        body: body)
            returned = room
        }
        guard accountGlobal === store else { return }
        guard opened, let returned else {
            // copy:
            if let failure { activeStore.errorMessage = "Couldn't message \(row.name). \(failure)" }
            return
        }
        social.receive(returned)
        let roomID = returned.roomId
        if !store.rooms.contains(where: { $0.id == roomID }) { try? await store.refreshRooms() }
        guard accountGlobal === store, let room = store.rooms.first(where: { $0.id == roomID }) else { return }
        await select(room: room, on: .accountGlobal)
    }

    /// Saved global config for prefilling the settings fields. Falls back to
    /// Cowboy's well-known server when nothing is configured yet.
    func configuredGlobalValues() -> (url: String, apiKey: String) {
        do {
            guard let profile = try preferences.loadConfiguredCloudProfile() else {
                return (savedOrDefaultGlobalURL(), "")
            }
            return (profile.endpointURL?.absoluteString ?? savedOrDefaultGlobalURL(), profile.apiKey)
        } catch {
            return (savedOrDefaultGlobalURL(), "")
        }
    }

    /// Connects to a global server, minting an API key from its self-serve
    /// signup endpoint when the user left the key field empty.
    @discardableResult
    func connectToGlobal(url: String, apiKey: String) async -> Bool {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedKey.isEmpty else {
            return saveGlobalConfiguration(url: url, apiKey: trimmedKey)
        }
        globalSetupError = nil
        guard let signupURL = Self.signupURL(forCloudURLString: url) else {
            globalSetupError = ConnectionProfileError.invalidCloudURL.localizedDescription
            return false
        }
        do {
            let mintedKey = try await requestAPIKey(signupURL)
            return saveGlobalConfiguration(url: url, apiKey: mintedKey)
        } catch {
            globalSetupError = error.localizedDescription
            return false
        }
    }

    /// `wss://host[:port]/…` → `https://host[:port]/api/keys`.
    nonisolated static func signupURL(forCloudURLString urlString: String) -> URL? {
        apiURL(forCloudURLString: urlString, path: "/api/keys")
    }

    /// `wss://host[:port]/…` → `https://host[:port]/api/invites/redeem`.
    nonisolated static func inviteRedeemURL(forCloudURLString urlString: String) -> URL? {
        apiURL(forCloudURLString: urlString, path: "/api/invites/redeem")
    }

    /// `wss://host[:port]/…` → `https://host[:port]/api/blobs/<id>`.
    nonisolated static func blobURL(forCloudURLString urlString: String, blobID: String) -> URL? {
        guard blobID.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil else {
            return nil
        }
        return apiURL(forCloudURLString: urlString, path: "/api/blobs/\(blobID)")
    }

    private nonisolated static func apiURL(
        forCloudURLString urlString: String,
        path: String
    ) -> URL? {
        guard let profile = try? ConnectionProfile.cowchatCloud(
            urlString: urlString,
            apiKey: "placeholder-for-validation"
        ), let endpointURL = profile.endpointURL,
            var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = ConnectionProfile.httpScheme(for: endpointURL)
        components.path = path
        return components.url
    }

    nonisolated static func requestAPIKeyOverHTTP(_ signupURL: URL) async throws -> String {
        var request = URLRequest(url: signupURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["label": "Cowchat Mac"])
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 201:
            guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let key = payload["api_key"] as? String, !key.isEmpty else {
                throw GlobalSignupError.malformedResponse
            }
            return key
        case 401, 403:
            throw GlobalSignupError.signupClosed
        case 429:
            throw GlobalSignupError.rateLimited
        default:
            throw GlobalSignupError.serverError(status)
        }
    }

    nonisolated static func makeInviteRedeemSession(
        configuration: URLSessionConfiguration = .ephemeral
    ) -> URLSession {
        URLSession(
            configuration: configuration,
            delegate: InviteRedeemHTTPDelegate(),
            delegateQueue: nil
        )
    }

    nonisolated static let inviteRedeemSession: URLSession = makeInviteRedeemSession()

    nonisolated static func redeemInviteOverHTTP(
        _ redeemURL: URL,
        token: String,
        session: URLSession = WorkspaceStore.inviteRedeemSession
    ) async throws -> RedeemedInvite {
        var request = URLRequest(url: redeemURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["token": token])
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch status {
        case 200, 201:
            guard let apiKey = body?["api_key"] as? String, !apiKey.isEmpty,
                  let roomID = body?["room_id"] as? String, !roomID.isEmpty else {
                throw InviteRedeemError.malformedResponse
            }
            return RedeemedInvite(
                apiKey: apiKey,
                roomID: roomID,
                roomName: body?["room_name"] as? String
            )
        case 300..<400:
            throw InviteRedeemError.redirectRefused(status)
        case 404:
            throw InviteRedeemError.invalidInvite
        case 429:
            throw InviteRedeemError.rateLimited
        default:
            throw InviteRedeemError.serverError(status, body?["error"] as? String)
        }
    }

    /// Whether connecting to `url` means leaving the signed-in account, which belongs to another server.
    func switchNeedsSignOut(url: String) -> Bool {
        guard let session = social.savedSession,
              let candidate = try? ConnectionProfile.cowchatCloud(urlString: url, apiKey: "-") else { return false }
        return candidate.endpointURL != session.endpoint
    }

    @discardableResult
    func saveGlobalConfiguration(url: String, apiKey: String) -> Bool {
        globalSetupError = nil
        do {
            let candidate = try ConnectionProfile.cowchatCloud(urlString: url, apiKey: apiKey)
            if let session = social.savedSession, candidate.endpointURL != session.endpoint {
                globalSetupError = "Sign out of your Cowchat account before switching servers. Your shared global connection is unchanged."
                return false
            }
            if let global {
                guard global.saveAndUseCowchatCloud(url: url, apiKey: apiKey) else {
                    globalSetupError = global.errorMessage
                    return false
                }
                social.configureEndpoint(candidate.endpointURL!)
                return true
            }
            let saved = try preferences.save(candidate)
            attachGlobalStore(profile: saved, configurationError: nil)
            social.configureEndpoint(saved.endpointURL!)
            return true
        } catch {
            globalSetupError = error.localizedDescription
            return false
        }
    }

    func disableGlobalRooms() {
        globalSetupError = nil
        preferences.setGlobalEnabled(false)
        if activeServer == .global { activeServer = accountGlobal == nil ? .local : .accountGlobal }
        global?.shutdownForRemoval()
        global = nil
    }

    private func attachGlobalStore(
        profile: ConnectionProfile,
        configurationError: Error?,
        autoStart: Bool = true
    ) {
        let store = makeGlobalStore(profile, configurationError)
        wireRoomNotifications(on: store, server: .global)
        global = store
        store.searchText = searchText
        if autoStart { store.start() }
    }

    private func wireRoomNotifications(on store: ChatStore, server: Server) {
        store.onIncomingMessage = { [weak self, weak store] message, decryptedText, room in
            guard let self, let store else { return }
            let viewerHandles = [
                self.social.account?.handle,
                self.social.account?.id,
            ].compactMap { $0 }
            self.roomNotifications.handleIncomingMessage(
                message,
                decryptedText: decryptedText,
                in: room,
                server: server,
                viewerAgentID: store.agentID,
                viewerHandles: viewerHandles,
                preference: store.notificationPreference(for: room),
                isRoomActive: self.isSelected(room, on: server),
                notificationsEnabled: self.notifications.enabled
            )
        }
    }

    private static func makeGlobalStore(
        preferences: ConnectionProfilePreferences,
        defaults: UserDefaults
    ) -> ChatStore? {
        let profile: ConnectionProfile
        let configurationError: Error?
        do {
            guard let loaded = try preferences.loadConfiguredCloudProfile() else { return nil }
            profile = loaded
            configurationError = nil
        } catch {
            // Keep the server visible with its saved endpoint; reconnect is
            // the user-approved point to retry the Keychain read.
            configurationError = error
            profile = .unavailableCowchatCloud(urlString: preferences.loadSavedCloudURL())
        }
        return ChatStore(
            connection: CowchatConnection(profile: profile),
            defaults: defaults,
            connectionProfile: profile,
            connectionPreferences: preferences,
            connectionConfigurationError: configurationError
        )
    }

    private func savedOrDefaultGlobalURL() -> String {
        #if DEBUG
        // Against servers on this Mac, Settings offers the account server, never Cowboy's.
        if let debug = DebugLoopback.current { return preferences.loadSavedCloudURL() ?? debug.accountEndpoint.absoluteString }
        #endif
        return preferences.loadSavedCloudURL() ?? ConnectionProfile.defaultGlobalURLString
    }

}

/// A sheet that starts something (navigation note, section 7).
enum StartSheet: Identifiable {
    case newRoom(NewRoomRequest)
    case joinWithCode
    case addPerson(LiveSession)

    var id: String {
        switch self {
        case let .newRoom(request): return "new-room/\(request.id)"
        case .joinWithCode: return "join-with-code"
        case let .addPerson(session): return "add-person/\(session.id)"
        }
    }
}
