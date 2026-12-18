import AppKit
import Foundation
import CowchatKit

@MainActor
final class SocialStore: ObservableObject {
    enum Phase: Equatable { case signedOut, awaitingBrowser, signedIn }
    /// What the browser is out for: signing in, linking another Google account to the signed-in account, or Verify
    /// with Google, which refreshes a Google account the signed-in account already has.
    enum OAuthFlow: Equatable {
        case signIn
        case link(accountID: String)
        case verify(accountID: String)
    }
    @Published private(set) var phase: Phase = .signedOut
    @Published private(set) var endpoint: URL
    @Published private(set) var account: SocialAccount?
    /// Whether the server offers Google sign-in, the only sign-in the app uses.
    @Published private(set) var signInSupported = false
    @Published private(set) var serverNeedsUpdate = false
    @Published private(set) var setupSupported = false
    @Published private(set) var handleAvailabilitySupported = false
    @Published private(set) var friendLinksSupported = false
    /// Whether the account server stamps who sent each message itself (`sender_stamps`), so a room may name a message
    /// by its `sender_account_id` and `sender_harness`.
    @Published private(set) var senderStampsSupported = false
    @Published private(set) var sessionWakeSupported = false
    @Published private(set) var friendLinkState: SocialFriendLinkState = .idle
    var friendLink: SocialFriendLink? {
        if case .loaded(let link) = friendLinkState { return link }
        return nil
    }
    var friendLinkFailure: String? {
        if case .failed(let message) = friendLinkState { return message }
        return nil
    }
    private var friendLinkLoad = UUID()
    @Published private(set) var setup: SocialSetup? {
        didSet { onSetupChanged?(setup) }
    }
    @Published private(set) var setupLoaded = false
    /// The bot setup made, when its reply says it made one: the app keeps its key for the hooks, so Settings and the
    /// People panel leave it out. Nil when setup reused the person's own bot of that name, or the server doesn't say,
    /// and then the bot stays listed.
    @Published private(set) var managedBotID: String?
    /// Called when the account's setup is loaded or forgotten.
    var onSetupChanged: ((SocialSetup?) -> Void)?
    /// The account's Google sign-ins, each by its subject. A GitHub sign-in from before Google was the only one isn't
    /// listed.
    @Published private(set) var identities: [SocialMe.Identity] = []
    @Published private(set) var oauthFlow: OAuthFlow?
    /// Why Settings' last Google step, Link another Google account, Verify with Google or signing in again, failed,
    /// which the Account page shows under the sign-ins. Nil once another starts.
    @Published private(set) var googleFailure: String?
    /// Whether the server refused the saved device key at the last refresh (HTTP 401), as it does once the key's 30 days
    /// are up. Settings then offers Sign in with Google, which signs in again without signing out first.
    @Published private(set) var signInExpired = false
    @Published private(set) var friends: [SocialFriend] = []
    @Published private(set) var requests: [SocialFriendRequest] = []
    @Published private(set) var agents: [SocialAgent] = []
    /// The account's bots as Settings › Agents and the People panel's "Add an agent" list them: all but
    /// `managedBotID`.
    var listedBots: [SocialAgent] { agents.filter { $0.id != managedBotID } }
    @Published private(set) var invitations: [SocialRoomInvitation] = []
    /// The invitations the person sent that are still open, which keep an ended session's room out of Archived
    /// (navigation note, section 4.4).
    @Published private(set) var sentInvitations: [SocialRoomInvitation] = []
    @Published private(set) var rooms: [SocialRoom] = []
    @Published var errorMessage: String?
    @Published var busy = false
    @Published var issuedAgent: SocialCreatedAgent?
    /// New bot's key that couldn't be saved for the hooks, which keep the key they had.
    struct UnsavedBotKey: Equatable {
        /// The bot whose key the hooks still use, or nil when they have none or its name isn't known.
        let hooksBot: String?
    }
    /// Set when New bot's key couldn't be saved, until its key sheet closes.
    @Published private(set) var unsavedBotKey: UnsavedBotKey?
    private(set) var savedSession: SocialSession?
    private let credentials: any CowchatCredentialStore
    private let hostedCredentialFile: HostedAgentCredentialFile
    private let session: URLSession
    private var generation = UUID()
    private var roomRequest = 0
    private var lastRooms = 0
    private var loginTask: Task<Void, Never>?
    private var oauthCallback: SocialOAuthCallback?
    private enum RefreshState { case idle, running, queued }
    private var refreshState = RefreshState.idle
    private var monitoringTask: Task<Void, Never>?
    var onSessionChanged: ((SocialSession?) -> Void)?
    var onRoomsChanged: (() -> Void)?
    var onSnapshot: ((SocialNotificationSnapshot) -> Void)?
    private static let credentialAccount = SocialSession.credentialAccount

    init(endpoint: URL, credentials: any CowchatCredentialStore = KeychainCowchatCredentialStore(), session: URLSession = SocialAPI.secureSession, hostedCredentialFile: HostedAgentCredentialFile = HostedAgentCredentialFile()) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.session = session
        self.hostedCredentialFile = hostedCredentialFile
        do {
            if let saved = try SocialSession.load(from: credentials, account: Self.credentialAccount) {
                guard saved.endpoint == endpoint else { return }
                savedSession = saved
                account = saved.account
                phase = .signedIn
            }
        } catch { errorMessage = "Your saved account could not be loaded. \(error.localizedDescription)" }
    }

    func configureEndpoint(_ endpoint: URL) {
        guard savedSession == nil, endpoint != self.endpoint else { return }
        cancelSignIn()
        self.endpoint = endpoint
        signInSupported = false
        serverNeedsUpdate = false
        setupSupported = false
        senderStampsSupported = false
        sessionWakeSupported = false
        errorMessage = nil
    }

    /// Whether a link waits for the browser.
    var isLinking: Bool {
        if case .link = oauthFlow { return true }
        return false
    }

    /// Whether Verify with Google waits for the browser.
    var isVerifying: Bool {
        if case .verify = oauthFlow { return true }
        return false
    }

    private func boundAPI() throws -> SocialAPI { try SocialAPI(endpoint: endpoint, key: savedSession?.deviceKey, session: session) }

    func refresh() async {
        guard refreshState == .idle else { refreshState = .queued; return }
        defer { refreshState = .idle }
        repeat {
            refreshState = .running
            await refreshOnce()
        } while refreshState == .queued && !Task.isCancelled
    }

    /// Refreshes the account every `interval` while the app runs. A handover a renewal couldn't finish is retried
    /// every `handoverRetry`, and at once when a refresh reaches the server again after one that couldn't. The keys
    /// New bot or a sign-out couldn't revoke are revoked again after each refresh that succeeds, and when the server
    /// comes back.
    func startMonitoring(interval: Duration = .seconds(30), handoverRetry: Duration = .seconds(600)) {
        guard monitoringTask == nil else { return }
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.savedSession != nil, !self.busy {
                    let reachedBefore = self.reachedServer
                    await self.refresh()
                    let serverCameBack = !reachedBefore && self.reachedServer
                    if serverCameBack || self.refreshSucceeded { await self.retryRevocations() }
                    await self.retryHandovers(every: handoverRetry, serverCameBack: serverCameBack)
                }
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }
    }

    func stopMonitoring() {
        monitoringTask?.cancel()
        monitoringTask = nil
    }

    deinit { monitoringTask?.cancel() }

    private func refreshOnce() async {
        refreshSucceeded = false
        guard oauthFlow == nil, !Task.isCancelled else { return }
        let ticket = generation
        let accountAtStart = account
        do {
            let boundAPI = try boundAPI()
            let capabilities: SocialCapabilities = try await boundAPI.social(["capabilities"])
            reachedServer = true
            guard ticket == generation, !Task.isCancelled else { return }
            serverNeedsUpdate = false
            setupSupported = capabilities.setupVersion == 1
            handleAvailabilitySupported = capabilities.handleAvailability == true && capabilities.setupHandle == true
            friendLinksSupported = capabilities.friendLinks == true
            senderStampsSupported = capabilities.senderStamps == true
            sessionWakeSupported = capabilities.sessionWake == 1
            signInSupported = capabilities.providers.contains(SocialSignIn.provider)
            errorMessage = nil
            guard savedSession != nil else { return }
            let me: SocialMe = try await boundAPI.social(["me"])
            guard ticket == generation, !Task.isCancelled else { return }
            let friendList: SocialFriends = try await boundAPI.social(["friends"])
            guard ticket == generation, !Task.isCancelled else { return }
            let requestList: SocialRequests = try await boundAPI.social(["friend-requests"])
            guard ticket == generation, !Task.isCancelled else { return }
            let agentList: SocialAgents = try await boundAPI.social(["agents"])
            guard ticket == generation, !Task.isCancelled else { return }
            let invitationList: SocialInvitations = try await boundAPI.social(["room-invitations"])
            guard ticket == generation, !Task.isCancelled else { return }
            roomRequest += 1
            let number = roomRequest
            let roomList: SocialRooms = try await boundAPI.social(["rooms"])
            guard ticket == generation, !Task.isCancelled else { return }
            var loadedSetup: SetupReply?
            if setupSupported, !setupLoaded {
                loadedSetup = try await boundAPI.social(["setup"])
                guard ticket == generation, !Task.isCancelled else { return }
            }
            if account == accountAtStart { try saveAccount(me.account) }
            identities = me.identities.filter { $0.provider == SocialSignIn.provider }
            friends = friendList.friends
            requests = requestList.requests.filter { $0.status == "pending" }
            agents = agentList.agents
            invitations = invitationList.invitations.filter { $0.status == "pending" && $0.to.id == me.account.id }
            sentInvitations = invitationList.invitations.filter { $0.status == "pending" && $0.from.id == me.account.id }
            applyRooms(roomList, request: number)
            if let loadedSetup {
                setup = loadedSetup.setup
                managedBotID = loadedSetup.managedBotID
                setupLoaded = true
            }
            errorMessage = nil
            signInExpired = false
            refreshSucceeded = true
            if let savedSession {
                onSnapshot?(SocialNotificationSnapshot(session: savedSession, requests: requestList.requests, invitations: invitationList.invitations))
            }
        } catch {
            if case SocialAPIError.friendsUnavailable = error { reachedServer = true }
            else { reachedServer = SocialAPI.httpStatus(of: error) != nil }
            guard ticket == generation, !Task.isCancelled else { return }
            if case SocialAPIError.friendsUnavailable = error {
                serverNeedsUpdate = true
                senderStampsSupported = false
                sessionWakeSupported = false
                signInSupported = false
                errorMessage = nil
                return
            }
            if savedSession != nil, SocialAPI.httpStatus(of: error) == 401 { signInExpired = true }
            errorMessage = error.localizedDescription
        }
    }

    /// Continue with Google, signed out, or Sign in with Google in Settings once the saved device key has expired
    /// (`signInExpired`). The second needs no sign-out first. When the same account comes back, its new device key
    /// replaces the old one and the hooks' keys stay. When another account comes back, the old one signs out as Sign
    /// out does, and the new one signs in.
    @discardableResult
    func signIn(open: @escaping (URL) -> Bool = SocialStore.openSignInPage) -> Task<Void, Never>? {
        guard signInSupported,
              phase == .signedOut || (phase == .signedIn && signInExpired && !busy && oauthFlow == nil) else { return nil }
        return startOAuth(flow: .signIn, open: open)
    }

    /// Whether Sign in with Google, over an expired sign-in, waits for the browser.
    var isSigningInAgain: Bool { oauthFlow == .signIn && phase == .signedIn }

    /// Link another Google account in Settings: the Google account the person picks joins the signed-in account, which
    /// is how a person signed in with a personal account adds their work one. It gives a new device key for the same
    /// account, and the hooks' keys stay.
    @discardableResult
    func linkGoogle(open: @escaping (URL) -> Bool = SocialStore.openSignInPage) -> Task<Void, Never>? {
        guard phase == .signedIn, !busy, oauthFlow == nil, signInSupported, let savedSession else { return nil }
        return startOAuth(flow: .link(accountID: savedSession.account.id), open: open)
    }

    /// Verify with Google in Settings: Google is asked again about a Google account the signed-in account already has,
    /// so the server records its email and Workspace domain afresh. Nothing on this Mac changes: the device key and the
    /// hooks' keys stay. A Google account the signed-in account doesn't have is refused, and nothing changes.
    @discardableResult
    func verifyGoogle(open: @escaping (URL) -> Bool = SocialStore.openSignInPage) -> Task<Void, Never>? {
        guard phase == .signedIn, !busy, oauthFlow == nil, signInSupported, let savedSession else { return nil }
        return startOAuth(flow: .verify(accountID: savedSession.account.id), open: open)
    }

    // copy:
    /// The line Settings shows when Verify with Google comes back with a Google account the signed-in account doesn't
    /// have (HTTP 409 `identity_not_linked`).
    static let notLinkedLine = "That Google account isn't linked to this Cowchat account."
    // copy:
    /// The line for a server from before Verify with Google, which doesn't know its route.
    static let verifyUnsupportedLine = "This server needs an update before you can verify with Google."

    /// What Settings says when its Google step failed.
    private static func googleFailureLine(_ error: Error, flow: OAuthFlow) -> String {
        let status = SocialAPI.httpStatus(of: error)
        if case .verify = flow {
            if status == 409, error.localizedDescription == "identity_not_linked" { return notLinkedLine }
            if status == 404 { return verifyUnsupportedLine }
        }
        return error.localizedDescription
    }

    private func startOAuth(flow: OAuthFlow, open: @escaping (URL) -> Bool) -> Task<Void, Never> {
        cancelSignIn()
        let started = generation
        let previousSession = savedSession
        oauthFlow = flow
        // Signing in over an expired sign-in keeps the account's pages until the new sign-in comes back.
        if previousSession == nil { phase = .awaitingBrowser }
        errorMessage = nil
        googleFailure = nil
        let task = Task {
            var ticket = started
            // The old account, once an account switch has signed it out of this Mac, for the server's half of that.
            var left: LeftAccount?
            do {
                let boundAPI = try boundAPI()
                let callback = SocialOAuthCallback()
                oauthCallback = callback
                defer { callback.cancel(); if oauthCallback === callback { oauthCallback = nil } }
                let intent: SocialSignIn.Intent
                switch flow {
                case .signIn: intent = .signIn
                case .link: intent = .link
                case .verify: intent = .verify
                }
                let result = try await SocialSignIn.run(
                    api: boundAPI, intent: intent, callback: callback,
                    allowsPage: { [weak self] url in self?.isProviderPage(url) ?? false }, open: open)
                guard ticket == generation, !Task.isCancelled else { return }
                let account = result.account
                if case .verify(let accountID) = flow {
                    // The server checked the Google account is this account's own; nothing on this Mac changes.
                    guard account.id == accountID else { throw CowchatConnectionError.invalidResponse }
                    oauthFlow = nil
                    await refresh()
                    return
                }
                guard let key = result.deviceKey else { throw CowchatConnectionError.invalidResponse }
                if case .link(let accountID) = flow, account.id != accountID {
                    throw CowchatConnectionError.transport("The linked provider returned a different Cowchat account. Your current sign-in was kept.")
                }
                if let previousSession, previousSession.account.id != account.id {
                    // Another account over an expired sign-in switches accounts as Sign out and then signing in do: the
                    // old account's work stops and its keys leave this Mac first. The server is asked to revoke them
                    // once the new account is signed in, so the window never shows the signed-out page meanwhile.
                    stopWork(keepingSetup: false)
                    ticket = generation
                    left = try leaveThisMac()
                }
                // The same account keeps the hooks' keys, which are its own, and its scope, so the Mac keeps its state
                // for the account, its connection and drafts included.
                let scopeID = previousSession.flatMap { $0.account.id == account.id ? $0.scopeId : nil }
                    ?? UUID().uuidString.lowercased()
                let saved = SocialSession(endpoint: endpoint, deviceKey: key, account: account, scopeId: scopeID)
                try saved.save(to: credentials, account: Self.credentialAccount)
                savedSession = saved
                self.account = account
                phase = .signedIn
                oauthFlow = nil
                signInExpired = false
                onSessionChanged?(saved)
                if let left { await revokeLeftKeys(left) }
                await refresh()
            } catch {
                guard ticket == generation, !Task.isCancelled else { return }
                phase = savedSession == nil ? .signedOut : .signedIn
                oauthFlow = nil
                // First run shows a sign-in's failure; Settings shows its own steps'.
                if previousSession == nil { errorMessage = error.localizedDescription }
                else { googleFailure = Self.googleFailureLine(error, flow: flow) }
                if let left { await revokeLeftKeys(left) }
            }
        }
        loginTask = task
        return task
    }

    /// Whether the server sent sign-in to Google's own page over https. A debug build against servers on this Mac
    /// (`DebugLoopback`) also takes the server's stand-in for Google, over plain http on the loopback server given at
    /// launch only, whatever server Settings names now.
    nonisolated func isProviderPage(_ url: URL) -> Bool {
        #if DEBUG
        if url.user == nil, url.password == nil, DebugLoopback.current != nil,
           DebugLoopback.allowsSignInPage(url), DebugLoopback.isLaunchServer(url), url.path == "/debug/oauth/authorize" {
            return true
        }
        #endif
        return SocialSignIn.isProviderPage(url)
    }

    /// Opens a provider's sign-in page in the browser. A debug build against servers on this Mac opens no browser: the
    /// stand-in's page is followed to the app's callback after a pause, so the person's browser and focus are untouched.
    nonisolated static func openSignInPage(_ url: URL) -> Bool {
        #if DEBUG
        if DebugLoopback.current != nil {
            DebugLoopback.followSignInPage(url)
            return true
        }
        #endif
        return NSWorkspace.shared.open(url)
    }

    func cancelSignIn() { cancel(keepingSetup: false) }

    func closeFriends() { cancel(keepingSetup: phase == .signedIn) }

    /// Settings › Account's Cancel, or the page closing while a link, Verify with Google or signing in again is under
    /// way: cancels it, and keeps a signed-in account's setup.
    func cancelLink() { cancel(keepingSetup: phase == .signedIn) }

    /// First run closing on the session's room or the Inbox: the same as cancelling a link, so the setup it made stays.
    func closeOnboarding() { cancel(keepingSetup: phase == .signedIn) }

    private func cancel(keepingSetup: Bool) {
        stopWork(keepingSetup: keepingSetup)
        oauthCallback?.cancel()
        oauthCallback = nil
        loginTask?.cancel()
        loginTask = nil
        oauthFlow = nil
        if phase == .awaitingBrowser { phase = .signedOut }
    }

    /// Stops the work under way, a sign-in's browser step aside: a new generation, so nothing started before it changes
    /// anything, and with `keepingSetup` false the account's setup is forgotten.
    private func stopWork(keepingSetup: Bool) {
        generation = UUID()
        busy = false
        if !keepingSetup {
            setup = nil
            managedBotID = nil
            setupLoaded = false
        }
        friendLinkState = .idle
        friendLinkLoad = UUID()
    }

    /// Sign out. The account's credentials leave this Mac first: the Keychain item, then the hooks' keys and session
    /// files. Only then is the server asked to revoke the hooks' keys, a renewed key's previous ones included, when the
    /// key file is this account's from this server, and then the device key. So a server that can't be reached, or that
    /// no longer knows a key, never keeps the person signed in. The keys are read before the files go, so they are
    /// revoked even when the files can't be deleted.
    /// A hooks' key the server couldn't revoke waits in `hosted-bot-revoke.json` until this account's next signed-in
    /// launch or refresh on this server (`retryRevocations`). One line then says what happened to the keys
    /// (`signOutLine`).
    func signOut() async {
        cancelSignIn()
        let left: LeftAccount
        do { left = try leaveThisMac() } catch { errorMessage = error.localizedDescription; return }
        await revokeLeftKeys(left)
    }

    /// What Sign out took off this Mac, for its half on the server: the old sign-in's API and server, its account, and
    /// the hooks' keys it took.
    private struct LeftAccount {
        let api: SocialAPI?
        let endpoint: URL
        let accountID: String?
        let taken: TakenCredential?
    }

    /// Sign out's half on this Mac: the Keychain item goes, then the hooks' keys and session files, then the account's
    /// state, and the workspace hears the account is gone. It throws, and nothing changes, when the Keychain item can't
    /// be removed.
    private func leaveThisMac() throws -> LeftAccount {
        busy = false
        let oldAPI = try? boundAPI()
        let oldEndpoint = endpoint
        let accountID = savedSession?.account.id ?? account?.id
        try credentials.setCredential(nil, for: Self.credentialAccount)
        let taken = accountID.map(takeHostedCredential(accountID:))
        savedSession = nil
        sessionWakeSupported = false
        account = nil
        identities = []
        googleFailure = nil
        signInExpired = false
        friends = []; requests = []; agents = []; invitations = []; sentInvitations = []; rooms = []; issuedAgent = nil
        unsavedBotKey = nil
        lastHandover = nil
        phase = .signedOut
        onSessionChanged?(nil)
        errorMessage = nil
        return LeftAccount(api: oldAPI, endpoint: oldEndpoint, accountID: accountID, taken: taken)
    }

    /// Sign out's half on the server, with the old sign-in: the hooks' keys it took are revoked, a key the server
    /// couldn't revoke is kept for the retry, one line says what happened to them, and then the device key is revoked.
    private func revokeLeftKeys(_ left: LeftAccount) async {
        let ticket = generation
        let botKeys = left.taken?.keys ?? []
        var unrevoked = botKeys
        if let oldAPI = left.api {
            unrevoked = []
            for key in botKeys {
                do { try await revokeOnServer(key, using: oldAPI) } catch { unrevoked.append(key) }
            }
        }
        var kept = false
        if !unrevoked.isEmpty, let accountID = left.accountID {
            kept = (try? hostedCredentialFile.keepSignedOutKeys(unrevoked, endpoint: left.endpoint,
                                                                accountID: accountID)) != nil
        }
        if ticket == generation, let taken = left.taken {
            errorMessage = Self.signOutLine(taken, unrevoked: unrevoked, kept: kept)
        }
        guard let oldAPI = left.api else { return }
        do { let _: SocialAcknowledgement = try await oldAPI.social(["logout"], method: "POST") }
        catch { if ticket == generation, errorMessage == nil { errorMessage = "Signed out on this Mac. The server could not confirm session revocation. \(error.localizedDescription)" } }
    }

    var canPerform: Bool { !busy && phase == .signedIn && oauthFlow == nil }

    /// A pane that owns its error keeps it out of the account's shared error message. A rejected selection needs
    /// a fresh live list before the buttons are enabled again, since the server validates the whole batch.
    @discardableResult
    func perform(refreshSessionsOnFailure: Bool = false, onFailure: ((String) -> Void)? = nil,
                 _ operation: (SocialAPI) async throws -> Void) async -> Bool {
        guard canPerform else { return false }
        let ticket = generation
        busy = true
        errorMessage = nil
        defer { if ticket == generation { busy = false } }
        do {
            try await operation(try boundAPI())
            guard ticket == generation else { return false }
            await refresh()
            guard ticket == generation else { return false }
            onRoomsChanged?()
            return true
        } catch {
            guard ticket == generation else { return false }
            if refreshSessionsOnFailure { await refreshRooms() }
            guard ticket == generation else { return false }
            if let onFailure { onFailure(error.localizedDescription) } else { errorMessage = error.localizedDescription }
            return false
        }
    }

    /// Lists the account's rooms again on their own, as a `session_state` that names a room not yet listed asks, so a
    /// new session's cell appears at once (navigation note, section 4.1).
    func refreshRooms() async {
        guard phase == .signedIn, savedSession != nil else { return }
        let ticket = generation
        roomRequest += 1
        let number = roomRequest
        guard let list: SocialRooms = try? await boundAPI().social(["rooms"]), ticket == generation else { return }
        applyRooms(list, request: number)
    }

    /// A room the server returned on its own, as Message returns its conversation room, listed at once with the state
    /// the server gave it, so the Mac knows what it is before the next list arrives. A list asked for before it can't
    /// take it out again, and one asked for after it says what the room holds now.
    func receive(_ room: SocialRoom) {
        guard phase == .signedIn, savedSession != nil else { return }
        lastRooms = roomRequest
        guard !rooms.contains(where: { $0.roomId == room.roomId }) else { return }
        rooms.append(room)
    }

    /// A room the server destroyed, taken off the list at once. A list asked for before can't put it back.
    func forget(roomID: String) {
        lastRooms = roomRequest
        rooms.removeAll { $0.roomId == roomID }
    }

    /// An earlier account poll must not put a session back after a failed Add or Join refreshed the list.
    private func applyRooms(_ list: SocialRooms, request: Int) {
        guard request > lastRooms else { return }
        lastRooms = request
        rooms = list.rooms
    }

    /// The signed-in account's social API, for the Inbox's and Team's reads, which poll with the friends, and for the
    /// small writes that don't hold up the account's other buttons: the Inbox's read and done, and a session's wake
    /// choice. It throws when no account is signed in.
    func readingAPI() throws -> SocialAPI {
        guard phase == .signedIn, savedSession != nil else { throw CowchatConnectionError.notConnected }
        return try boundAPI()
    }

    private func saveAccount(_ account: SocialAccount) throws {
        guard let old = savedSession, old.account != account else { return }
        let saved = SocialSession(endpoint: old.endpoint, deviceKey: old.deviceKey, account: account, scopeId: old.scopeId)
        try credentials.setCredential(try JSONEncoder().encode(saved).base64EncodedString(), for: Self.credentialAccount)
        savedSession = saved
        self.account = account
    }

    func loadSetup() async {
        let ticket = generation
        do {
            let api = try boundAPI()
            let capabilities: SocialCapabilities = try await api.social(["capabilities"])
            guard ticket == generation, !Task.isCancelled else { return }
            setupSupported = capabilities.setupVersion == 1
            handleAvailabilitySupported = capabilities.handleAvailability == true && capabilities.setupHandle == true
            friendLinksSupported = capabilities.friendLinks == true
            senderStampsSupported = capabilities.senderStamps == true
            sessionWakeSupported = capabilities.sessionWake == 1
            serverNeedsUpdate = false
            signInSupported = capabilities.providers.contains(SocialSignIn.provider)
            guard phase == .signedIn, setupSupported else { return }
            let result: SetupReply = try await api.social(["setup"])
            guard ticket == generation, !Task.isCancelled else { return }
            let me: SocialMe = try await api.social(["me"])
            guard ticket == generation, !Task.isCancelled else { return }
            try saveAccount(me.account)
            setup = result.setup
            managedBotID = result.managedBotID
            setupLoaded = true
            errorMessage = nil
        } catch {
            guard ticket == generation, !Task.isCancelled else { return }
            if case SocialAPIError.friendsUnavailable = error {
                serverNeedsUpdate = true
                setupSupported = false
                senderStampsSupported = false
                sessionWakeSupported = false
            } else { errorMessage = error.localizedDescription }
        }
    }

    func establishSetup(displayName: String, handle: String? = nil) async -> Bool {
        guard setupSupported else { return false }
        let ticket = generation
        var succeeded = false
        await perform { api in
            var body: [String: Any] = ["display_name": displayName]
            if let handle { body["handle"] = SocialAPI.normalizedHandle(handle) }
            let reply: SetupReply = try await api.social(["setup"], method: "POST", body: body)
            guard ticket == self.generation else { return }
            let me: SocialMe = try await api.social(["me"])
            guard ticket == self.generation else { return }
            try self.saveAccount(me.account)
            self.setup = reply.setup
            self.managedBotID = reply.managedBotID
            self.setupLoaded = true
            succeeded = reply.setup != nil
        }
        // The setup made the account's bot: the hooks get its key now, so the first session can register.
        if succeeded, ticket == generation { _ = try? await ensureHostedBotKey() }
        return succeeded && ticket == generation
    }

    func checkHandle(_ handle: String) async throws -> SocialHandleAvailability {
        let ticket = generation
        guard phase == .signedIn, handleAvailabilitySupported else { throw CowchatConnectionError.invalidResponse }
        let reply: SocialHandleAvailability = try await boundAPI().social(["handles", "availability"], method: "POST", body: ["handle": handle])
        guard ticket == generation, !Task.isCancelled else { throw CancellationError() }
        return reply
    }

    func loadFriendLink() async {
        let ticket = generation
        guard phase == .signedIn, friendLinksSupported, friendLink == nil else { return }
        let load = UUID()
        friendLinkLoad = load
        friendLinkState = .loading
        do {
            let link: SocialFriendLink = try await boundAPI().social(["me", "friend-link"], method: "POST")
            guard ticket == generation, load == friendLinkLoad, !Task.isCancelled else { return }
            guard let route = FriendInvitationRoute.parse(link.url), route.matches(endpoint), route.slug == link.slug else {
                throw CowchatConnectionError.invalidResponse
            }
            friendLinkState = .loaded(link)
        } catch {
            if ticket == generation, load == friendLinkLoad, !Task.isCancelled {
                friendLinkState = .failed(error.localizedDescription)
            }
        }
    }

    func previewFriend(_ invitation: FriendInvitationRoute) async throws -> SocialFriendLinkPreview {
        let ticket = generation
        guard phase == .signedIn, invitation.matches(endpoint) else { throw CowchatConnectionError.invalidResponse }
        let reply: SocialFriendLinkPreview = try await boundAPI().social(["friend-links", invitation.slug])
        guard ticket == generation, !Task.isCancelled else { throw CancellationError() }
        return reply
    }

    func requestFriend(confirmation: FriendInvitationConfirmationSnapshot) async -> Bool {
        guard confirmation.scopeID == savedSession?.scopeId,
              confirmation.preview.relationship == .none else { return false }
        return await requestFriend(invitation: confirmation.invitation, expectedScope: confirmation.scopeID)
    }

    func requestFriend(invitation: FriendInvitationRoute, expectedScope: String? = nil) async -> Bool {
        guard invitation.matches(endpoint), expectedScope == nil || expectedScope == savedSession?.scopeId else { return false }
        let ticket = generation
        var succeeded = false
        await perform { api in
            guard ticket == self.generation, expectedScope == nil || expectedScope == self.savedSession?.scopeId else { return }
            struct Reply: Decodable { let request: SocialFriendRequest }
            let _: Reply = try await api.social(["friend-links", invitation.slug, "request"], method: "POST")
            succeeded = ticket == self.generation
        }
        return succeeded && ticket == generation
    }

    func requestFriend(handle: String) async -> Bool {
        let ticket = generation
        var succeeded = false
        await perform { api in
            struct Reply: Decodable { let request: SocialFriendRequest }
            let _: Reply = try await api.social(["friend-requests"], method: "POST", body: ["handle": SocialAPI.normalizedHandle(handle)])
            succeeded = ticket == self.generation
        }
        return succeeded && ticket == generation
    }

    /// Accept or Decline on a friend request sent to the person.
    func answerFriendRequest(_ id: String, accept: Bool) async {
        await perform { api in
            let _: SocialAcknowledgement = try await api.social(["friend-requests", id, accept ? "accept" : "decline"],
                                                                method: "POST")
        }
    }

    /// Remove friend. Rooms already approved stay; the person leaves them separately.
    func removeFriend(_ id: String) async {
        await perform { api in
            let _: SocialAcknowledgement = try await api.social(["friends", id], method: "DELETE")
        }
    }

    /// Revoke on a bot: its credentials stop working and it leaves the account.
    func revokeAgent(_ id: String) async {
        await perform { api in
            let _: SocialAcknowledgement = try await api.social(["agents", id], method: "DELETE")
        }
    }

    /// Save on Settings' Account page: the person's display name and handle.
    @discardableResult
    func saveProfile(displayName: String, handle: String) async -> Bool {
        let ticket = generation
        var saved = false
        await perform { api in
            let me: SocialMe = try await api.social(["me"], method: "PATCH", body: [
                "display_name": displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                "handle": SocialAPI.normalizedHandle(handle),
            ])
            guard ticket == self.generation else { return }
            try self.saveAccount(me.account)
            saved = true
        }
        return saved && ticket == generation
    }

    /// Connect on a bot in Settings: a new mint-only key for the bot goes into `hosted-bot.json` and its sheet shows
    /// it. When the saved key is already this bot's, it is renewed as `ensureHostedBotKey` renews it: the old key
    /// stays in the file until its sessions are handed over to the new one, so they keep running and can still
    /// resume. Any other saved key of this account from this server is revoked first, which ends its sessions; a key
    /// the server no longer knows counts as revoked. It waits for a renewal under way and starts from the key that
    /// renewal wrote. `warned` is what the person was shown (`hooksKeyChange`): when the key file by then holds a key
    /// it would replace that they weren't warned about, as one setup saved meanwhile, nothing changes and that change
    /// comes back for the sheet to show.
    @discardableResult
    func connectAgent(_ id: String, warned: HooksKeyChange) async -> HooksKeyChange? {
        let ticket = generation
        var unwarned: HooksKeyChange?
        await perform { api in
            guard let accountID = self.account?.id else { throw CowchatConnectionError.invalidResponse }
            _ = try await self.oneKeyChangeAtATime(ticket) {
                unwarned = self.unwarnedChange(connecting: id, warned: warned)
                guard unwarned == nil else { return }
                if self.savedBotKey(accountID: accountID)?.agentID != id {
                    try await self.revokeHostedCredential(using: api, accountID: accountID, ticket: ticket)
                    guard ticket == self.generation else { return }
                }
                let created = try await self.mintKey(api, bot: id)
                guard ticket == self.generation else { return }
                try self.saveRenewal(created, bot: id, accountID: accountID)
                self.issuedAgent = created
                await self.handOverPreviousKeys(using: api, accountID: accountID)
            }
        }
        return ticket == generation ? unwarned : nil
    }

    /// New bot in Settings. Its key becomes the hooks' key, and since a session can't move from one bot to another, the
    /// keys it replaces are revoked, which ends their sessions. The bot is made first, then its key is saved with the
    /// keys it replaces listed under `revoke`, and only then are they revoked. So a name the server refuses changes
    /// nothing, and a key that can't be saved leaves the saved one as it was, while the key sheet still shows the new
    /// one. A key whose revoke fails stays listed, and is revoked again on the next signed-in launch, after the next
    /// refresh that succeeds, when the server answers again, and at the next key check (`ensureHostedBotKey`); the
    /// server limits keys per bot, not per account. Like Connect, it changes nothing when the key it would replace
    /// isn't the one the person was warned about (`warned`), and gives back the change to show.
    @discardableResult
    func createAgent(name: String, warned: HooksKeyChange) async -> HooksKeyChange? {
        let ticket = generation
        var unwarned: HooksKeyChange?
        await perform { api in
            guard let accountID = self.account?.id else { throw CowchatConnectionError.invalidResponse }
            _ = try await self.oneKeyChangeAtATime(ticket) {
                unwarned = self.unwarnedChange(connecting: nil, warned: warned)
                guard unwarned == nil else { return }
                let replaced = try self.replaceableKeys(accountID: accountID)
                let created: SocialCreatedAgent = try await api.social(["agents"], method: "POST",
                                                                         body: ["name": name, "mint_only": true])
                guard ticket == self.generation else { return }
                self.issuedAgent = created
                do {
                    try self.hostedCredentialFile.save(apiKey: created.apiKey, endpoint: self.endpoint,
                                                       accountID: accountID, agentID: created.agent.id,
                                                       expiresAt: created.expiresAt, revoke: replaced)
                } catch {
                    self.unsavedBotKey = UnsavedBotKey(hooksBot: self.hooksBotName(accountID: accountID))
                    throw error
                }
                try self.hostedCredentialFile.removeSessions()
                await self.revokeReplacedKeys(using: api, accountID: accountID)
            }
        }
        return ticket == generation ? unwarned : nil
    }

    // MARK: The hooks' key

    /// How long a saved key must still last to be kept.
    static let hostedKeyRenewal: TimeInterval = 7 * 86_400

    /// The run of `ensureHostedBotKey` under way, with the generation it started in. A caller after a sign-out or an
    /// account switch starts its own run rather than waiting for one that will stop.
    private var hostedKeyTask: (generation: UUID, task: Task<Bool, Error>)?

    /// The last change to the key file queued in this generation. Renewals, handovers, Connect and New bot each wait
    /// for the one before, so none writes the file from a read another has made stale. A later generation, after a
    /// sign-out or an account switch, doesn't wait: the earlier one's work stops at its generation check.
    private var keyChanges: (generation: UUID, task: Task<Void, Never>)?

    /// When a handover was last tried, whether the last refresh reached the server, and whether it loaded the whole
    /// signed-in account.
    private var lastHandover: ContinuousClock.Instant?
    private var reachedServer = true
    private var refreshSucceeded = false

    /// Runs `change` after the key change queued before it in the generation `ticket`, which the caller took when it
    /// asked. Returns nil without running it when the generation moved on meanwhile, as at a sign-out.
    private func oneKeyChangeAtATime<T: Sendable>(_ ticket: UUID,
                                                  _ change: @escaping () async throws -> T) async throws -> T? {
        let earlier = keyChanges?.generation == ticket ? keyChanges?.task : nil
        let task = Task { () async throws -> T? in
            await earlier?.value
            guard ticket == self.generation else { return nil }
            return try await change()
        }
        if ticket == generation { keyChanges = (ticket, Task { _ = try? await task.value }) }
        return try await task.value
    }

    /// Makes sure this Mac has a working mint-only key for the account's bot in `~/.cowchat/hosted-bot.json`, which
    /// the Claude Code and Codex hooks register sessions with. It runs on Connect, after setup, and on a signed-in
    /// launch with the hooks installed, and is the one place that writes the file for them.
    ///
    /// First it hands any previous keys' sessions over to the saved key. A saved key for this account, server and an
    /// active bot with more than 7 days left then stays. Otherwise a key is minted for that bot, the setup's bot, or
    /// any active bot. A new key for the same bot keeps the old one in the file as `previous` and asks the server to
    /// hand the old key's sessions over; until that succeeds, it is tried again on each run. It never revokes a key
    /// and never shows one. Returns false when signed out or when the account has no active bot.
    @discardableResult
    func ensureHostedBotKey() async throws -> Bool {
        let ticket = generation
        if let running = hostedKeyTask, running.generation == ticket { return try await running.task.value }
        let task = Task {
            try await self.oneKeyChangeAtATime(ticket) { try await self.ensureHostedBotKeyOnce(ticket, now: Date()) } ?? false
        }
        hostedKeyTask = (ticket, task)
        defer { if hostedKeyTask?.task == task { hostedKeyTask = nil } }
        return try await task.value
    }

    private func ensureHostedBotKeyOnce(_ ticket: UUID, now: Date) async throws -> Bool {
        guard ticket == generation, phase == .signedIn, let session = savedSession else { return false }
        let accountID = session.account.id
        let api = try boundAPI()
        await revokeReplacedKeys(using: api, accountID: accountID)
        guard ticket == generation else { return false }
        let list: SocialAgents = try await api.social(["agents"])
        guard ticket == generation else { return false }
        let active = Set(list.agents.map(\.id))
        var saved = savedBotKey(accountID: accountID)
        if let bot = saved?.agentID, active.contains(bot) {
            await handOverPreviousKeys(using: api, accountID: accountID)
            guard ticket == generation else { return false }
            saved = savedBotKey(accountID: accountID)
            if let saved, saved.agentID == bot, let expiry = hostedCredentialFile.expiry(of: saved),
               expiry.timeIntervalSince(now) > Self.hostedKeyRenewal {
                return true
            }
        }
        var setupBot = setup?.agentId
        if !setupLoaded, let reply: SetupReply = try? await api.social(["setup"]) { setupBot = reply.setup?.agentId }
        guard ticket == generation else { return false }
        guard let bot = [saved?.agentID, setupBot, list.agents.first?.id].compactMap({ $0 }).first(where: active.contains)
        else { return false }
        let created = try await mintKey(api, bot: bot)
        guard ticket == generation, savedSession?.account.id == accountID else { return false }
        try saveRenewal(created, bot: bot, accountID: accountID)
        await handOverPreviousKeys(using: api, accountID: accountID)
        return true
    }

    /// What New bot, or Connect on a bot, does to the key this Mac's sessions use.
    enum HooksKeyChange: Equatable {
        /// No key is saved, or one New bot and Connect refuse to touch: another account's, or one that can't be read.
        case none
        /// Connect on the bot whose key is saved: the key is renewed and its sessions keep running.
        case keeps
        /// The saved key `key` is replaced, which disconnects its sessions. The name of its bot, when it is known.
        case replaces(bot: String?, key: String)
    }

    /// What New bot (`connecting` nil) or Connect on the bot `connecting` would do to the saved key, read from the key
    /// file as `createAgent` and `connectAgent` read it, so it holds when the bot's name isn't known.
    func hooksKeyChange(connecting bot: String? = nil) -> HooksKeyChange {
        guard let accountID = account?.id, let saved = try? hostedCredentialFile.load() else { return .none }
        if let owner = saved.accountID, owner != accountID { return .none }
        if let bot, savedBotKey(accountID: accountID)?.agentID == bot { return .keeps }
        return .replaces(bot: hooksBotName(accountID: accountID), key: saved.apiKey)
    }

    /// What New bot or Connect would do to the key file now, inside the key change, when it replaces a key other than
    /// the one `warned` named; nil when the person was warned about it, or nothing is replaced.
    private func unwarnedChange(connecting bot: String?, warned: HooksKeyChange) -> HooksKeyChange? {
        let change = hooksKeyChange(connecting: bot)
        guard case .replaces(_, let key) = change else { return nil }
        if case .replaces(_, key) = warned { return nil }
        return change
    }

    /// The name of the bot this Mac's sessions use, when a key is saved for it and its name is known.
    var hooksBot: String? { account.flatMap { hooksBotName(accountID: $0.id) } }

    /// The name of the bot whose key the hooks hold for this account, when it is known.
    private func hooksBotName(accountID: String) -> String? {
        guard let bot = savedBotKey(accountID: accountID)?.agentID else { return nil }
        return agents.first { $0.id == bot }?.name ?? (setup?.agentId == bot ? setup?.agentName : nil)
    }

    /// The saved key when it is a mint-only key of this account on this server.
    private func savedBotKey(accountID: String) -> HostedAgentCredentialFile.Record? {
        guard let saved = try? hostedCredentialFile.load(), saved.accountID == accountID,
              saved.url == endpoint.absoluteString, saved.kind == "mint_only" else { return nil }
        return saved
    }

    private func mintKey(_ api: SocialAPI, bot: String) async throws -> SocialCreatedAgent {
        try await api.social(["agents", bot, "credentials"], method: "POST", body: ["mint_only": true])
    }

    /// Writes a new key for `bot`, reading the file again first. The key it holds for the same bot, and any older
    /// keys still waiting for their handover, stay in it as `previous`, and keys still waiting to be revoked stay in
    /// `revoke`.
    private func saveRenewal(_ created: SocialCreatedAgent, bot: String, accountID: String) throws {
        let saved = savedBotKey(accountID: accountID)
        let old = saved.flatMap { $0.agentID == bot ? $0 : nil }
        let previous = old.map { $0.previousKeys + [$0.apiKey] } ?? []
        try hostedCredentialFile.save(apiKey: created.apiKey, endpoint: endpoint, accountID: accountID, agentID: bot,
                                      expiresAt: created.expiresAt, previous: previous, revoke: saved?.revokeKeys ?? [])
    }

    /// Asks the server to hand each previous key's sessions over to the saved key (`POST credentials/handover`), and
    /// drops each key it took from the file. A key whose handover fails, for any reason, stays for the next try, and
    /// is never revoked here.
    private func handOverPreviousKeys(using api: SocialAPI, accountID: String) async {
        guard let saved = savedBotKey(accountID: accountID), !saved.previousKeys.isEmpty else { return }
        let ticket = generation
        lastHandover = .now
        var handed: Set<String> = []
        for old in saved.previousKeys {
            let reply: SocialAcknowledgement? = try? await api.social(["credentials", "handover"], method: "POST",
                                                                       body: ["from": old, "to": saved.apiKey])
            guard ticket == generation else { return }
            if reply != nil { handed.insert(old) }
        }
        if !handed.isEmpty { try? hostedCredentialFile.drop(previous: handed, heldBy: saved.apiKey) }
    }

    /// Revokes the keys a new bot's key replaced (`revoke` in the key file), and drops from the file each the server
    /// revoked or no longer knows. A key whose revoke fails stays for the next key check.
    private func revokeReplacedKeys(using api: SocialAPI, accountID: String) async {
        guard let saved = savedBotKey(accountID: accountID), !saved.revokeKeys.isEmpty else { return }
        let ticket = generation
        var revoked: Set<String> = []
        for key in saved.revokeKeys {
            if (try? await revokeOnServer(key, using: api)) != nil { revoked.insert(key) }
            guard ticket == generation else { return }
        }
        if !revoked.isEmpty { try? hostedCredentialFile.drop(revoked: revoked, heldBy: saved.apiKey) }
    }

    /// New bot and Connect on another bot leave another account's key file alone. That account's sign-out removes it
    /// (`takeHostedCredential`).
    // copy:
    private static let anotherAccountsKey = "Your agents' key on this Mac belongs to another Cowchat account. Sign in as "
        + "that account and sign out to remove it."

    /// The keys in the key file that New bot's key replaces and revokes (`revocableKeys`). Another account's file is an
    /// error, since it isn't this account's to replace.
    private func replaceableKeys(accountID: String) throws -> [String] {
        guard let saved = try hostedCredentialFile.load() else { return [] }
        if let owner = saved.accountID, owner != accountID {
            throw CowchatConnectionError.transport(Self.anotherAccountsKey)
        }
        return revocableKeys(in: saved, accountID: accountID, endpoint: endpoint)
    }

    /// The keys of a key file that may be sent to `endpoint` with `accountID`'s sign-in to be revoked: all of them when
    /// the file is that account's from that server, which issued them. A file that names no account, another account's,
    /// or one from another server gives none. Sign-out, an account switch, Connect on another bot and New bot all take
    /// their keys from here.
    private func revocableKeys(in saved: HostedAgentCredentialFile.Record, accountID: String, endpoint: URL) -> [String] {
        guard saved.accountID == accountID, saved.url == endpoint.absoluteString else { return [] }
        return saved.allKeys
    }

    /// Revokes the keys New bot replaced that are still listed under `revoke`, and the keys a sign-out of this account
    /// on this server couldn't revoke, whether or not any hooks are connected: on a signed-in launch, after each
    /// refresh that succeeds while the app runs, and when the server answers again.
    func retryRevocations() async {
        let ticket = generation
        let endpoint = endpoint
        guard phase == .signedIn, let accountID = savedSession?.account.id,
              savedBotKey(accountID: accountID)?.revokeKeys.isEmpty == false
                || !hostedCredentialFile.signedOutKeys(endpoint: endpoint, accountID: accountID).isEmpty,
              let api = try? boundAPI() else { return }
        _ = try? await oneKeyChangeAtATime(ticket) {
            await self.revokeReplacedKeys(using: api, accountID: accountID)
            await self.revokeSignedOutKeys(using: api, endpoint: endpoint, accountID: accountID)
        }
    }

    /// Revokes the keys a sign-out of `accountID` on `endpoint` couldn't revoke, and drops each the server revoked or no
    /// longer knows. The file goes once none is left; a key whose revoke fails stays for the next try.
    private func revokeSignedOutKeys(using api: SocialAPI, endpoint: URL, accountID: String) async {
        let ticket = generation
        var revoked: Set<String> = []
        for key in hostedCredentialFile.signedOutKeys(endpoint: endpoint, accountID: accountID) {
            guard ticket == generation else { break }
            if (try? await revokeOnServer(key, using: api)) != nil { revoked.insert(key) }
        }
        if !revoked.isEmpty { try? hostedCredentialFile.dropSignedOutKeys(revoked, endpoint: endpoint, accountID: accountID) }
    }

    /// Tries the handovers a renewal left in `previous` again while the app runs: once `interval` has passed since
    /// the last try, or at once when the server is reachable again.
    private func retryHandovers(every interval: Duration, serverCameBack: Bool) async {
        let ticket = generation
        guard phase == .signedIn, let accountID = savedSession?.account.id,
              savedBotKey(accountID: accountID)?.previousKeys.isEmpty == false,
              serverCameBack || lastHandover.map({ $0.duration(to: .now) >= interval }) ?? true,
              let api = try? boundAPI() else { return }
        _ = try? await oneKeyChangeAtATime(ticket) { await self.handOverPreviousKeys(using: api, accountID: accountID) }
    }

    /// A room New room made, with the friends after the first whose invitations failed, in the order picked.
    struct CreatedRoom: Equatable {
        let roomID: String
        let uninvited: [String]
    }

    /// Makes an account room from New room's draft and invites the people picked. They are friends, or people of the
    /// company room it is made inside, whom the server lets the person invite (a question for Chad beside his task 4).
    /// One failed invitation doesn't stop the rest.
    func createRoom(_ draft: SocialRoomDraft) async -> CreatedRoom? {
        let ticket = generation
        var made: CreatedRoom?
        let others = Array(draft.friendIDs.dropFirst())
        let first = friends.first { $0.id == draft.friendID }
        let body = !others.isEmpty ? first.map(draft.requestBody(inviting:)) ?? draft.requestBody : draft.requestBody
        await perform { api in
            struct Reply: Decodable { let roomId: String }
            let reply: Reply = try await api.social(["rooms"], method: "POST", body: body)
            guard ticket == self.generation else { return }
            // Room creation invites one person; the rest go through the room's invitations (Chad's plan, task 4).
            var uninvited: [String] = []
            for id in others where ticket == self.generation {
                let invitation = self.friends.first { $0.id == id }.map(draft.invitationBody(for:))
                    ?? ["friend_id": id, "proposed_agent_ids": [String]()]
                do {
                    let _: SocialRoomInvitation = try await api.social(["rooms", reply.roomId, "invitations"],
                                                                       method: "POST", body: invitation)
                } catch {
                    uninvited.append(id)
                }
            }
            made = CreatedRoom(roomID: reply.roomId, uninvited: uninvited)
        }
        return ticket == generation ? made : nil
    }

    func dismissAgentCredential() {
        issuedAgent = nil
        unsavedBotKey = nil
    }

    /// Revokes the saved keys `revocableKeys` allows at `api`'s server and removes the key and session files, for
    /// Connect on another bot. Another account's file is an error, and nothing is removed once the generation `ticket`
    /// has passed.
    private func revokeHostedCredential(using api: SocialAPI, accountID: String, ticket: UUID) async throws {
        guard let saved = try hostedCredentialFile.load() else { return }
        if let owner = saved.accountID, owner != accountID {
            throw CowchatConnectionError.transport(Self.anotherAccountsKey)
        }
        for key in revocableKeys(in: saved, accountID: accountID, endpoint: api.endpoint) {
            try await revokeOnServer(key, using: api)
        }
        guard ticket == generation else { return }
        try hostedCredentialFile.remove()
        try hostedCredentialFile.removeSessions()
    }

    /// What `takeHostedCredential` took: the keys this server may be asked to revoke, whether `hosted-bot.json` was
    /// there but couldn't be read or decoded, so its keys are unknown, and the first file it couldn't delete, by the
    /// path a person knows it by, with the system's reason.
    private struct TakenCredential {
        let keys: [String]
        let unreadable: Bool
        let removalFailure: (path: String, error: Error)?
    }

    /// Reads the keys this server may be asked to revoke (`revocableKeys`) from `hosted-bot.json`, then removes it and
    /// the session files when the saved key is this account's, names no account, or can't be read, since the hooks
    /// must stop. The keys come back whether or not the files could be deleted. Another account's file stays, since it
    /// isn't this account's to remove.
    private func takeHostedCredential(accountID: String) -> TakenCredential {
        let saved: HostedAgentCredentialFile.Record?
        var unreadable = false
        do { saved = try hostedCredentialFile.load() } catch { saved = nil; unreadable = true }
        if let owner = saved?.accountID, owner != accountID {
            return TakenCredential(keys: [], unreadable: false, removalFailure: nil)
        }
        let keys = saved.map { revocableKeys(in: $0, accountID: accountID, endpoint: endpoint) } ?? []
        var failure: (path: String, error: Error)?
        do { try hostedCredentialFile.remove() } catch { failure = ("~/.cowchat/hosted-bot.json", error) }
        do { try hostedCredentialFile.removeSessions() } catch { failure = failure ?? ("~/.cowchat/sessions", error) }
        return TakenCredential(keys: keys, unreadable: unreadable, removalFailure: failure)
    }

    /// Sign-out's one line about the hooks' keys, from what happened to them together, the most serious first. A key
    /// may still work when its file couldn't be read, so its keys are unknown, when a file stayed with its key not
    /// revoked, or when the server couldn't revoke it and the retry couldn't be saved. Then comes a key the server will
    /// be asked to revoke again at the next sign-in, and last a file that stayed although its key was revoked. The keys
    /// are mint-only, which the server lets live 30 days from when it made them
    /// (`HostedAgentCredentialFile.mintOnlyLifetime`).
    private static func signOutLine(_ taken: TakenCredential, unrevoked: [String], kept: Bool) -> String? {
        // copy:
        let mayStillWork = "It may still work, but it stops working within 30 days."
        if taken.unreadable {
            // copy:
            return "Signed out on this Mac, but couldn't read your agents' key to revoke it. \(mayStillWork)"
        }
        // With no key sent to the server, nothing in a file that stayed was revoked.
        if let path = taken.removalFailure?.path, !unrevoked.isEmpty || taken.keys.isEmpty {
            // copy:
            return "Signed out on this Mac, but couldn't delete \(path) or revoke your agents' key. \(mayStillWork)"
        }
        if !unrevoked.isEmpty {
            return kept
                // copy:
                ? "Signed out on this Mac. The server couldn't revoke your agents' key yet, so Cowchat will try again when you sign in."
                // copy:
                : "Signed out on this Mac, but the server couldn't revoke your agents' key. \(mayStillWork)"
        }
        if let path = taken.removalFailure?.path {
            // copy:
            return "Signed out on this Mac, but couldn't delete \(path). Your agents' key was revoked, so nothing more is needed."
        }
        return nil
    }

    /// Revokes a hooks' key on the server. A key the server no longer knows (HTTP 404) is already revoked.
    private func revokeOnServer(_ key: String, using api: SocialAPI) async throws {
        do {
            let _: SocialAcknowledgement = try await api.social(["credentials"], method: "DELETE", body: ["api_key": key])
        } catch let error where SocialAPI.httpStatus(of: error) == 404 {}
    }
}

/// Setup's reply as `SocialStore` reads it: CowchatKit's `SocialSetup`, and `setup.bot_created`, which says whether
/// setup made the account's bot (true) or reused the person's own bot of that name (false). A server from before it, or
/// a setup recorded before it, sends none.
private struct SetupReply: Decodable {
    let setup: SocialSetup?
    let botCreated: Bool?

    /// The bot the lists leave out: the one setup made. A reused bot, or one the reply says nothing about, stays.
    var managedBotID: String? { botCreated == true ? setup?.agentId : nil }

    private enum Keys: String, CodingKey { case setup, botCreated }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        setup = try container.decodeIfPresent(SocialSetup.self, forKey: .setup)
        let fields = setup == nil ? nil : try? container.nestedContainer(keyedBy: Keys.self, forKey: .setup)
        botCreated = (try? fields?.decodeIfPresent(Bool.self, forKey: .botCreated)) ?? nil
    }
}

extension SocialAPI {
    /// Both admission routes validate every ID before writing. Keep reapproval idempotent on older servers too.
    func admit(_ ids: Set<String>, to roomID: String, invitationID: String? = nil) async throws {
        guard ids.count <= SessionSelection.limit else { throw CowchatConnectionError.invalidResponse }
        let body = ["agent_ids": ids.sorted()]
        if let invitationID {
            struct Reply: Decodable { let roomId: String }
            let reply: Reply = try await social(["room-invitations", invitationID, "accept"], method: "POST", body: body)
            guard reply.roomId == roomID else { throw CowchatConnectionError.invalidResponse }
        } else {
            guard !ids.isEmpty else { throw CowchatConnectionError.invalidResponse }
            let reply: SocialAcknowledgement = try await social(["rooms", roomID, "agents"], method: "POST", body: body)
            guard reply.ok else { throw CowchatConnectionError.invalidResponse }
        }
    }
}
