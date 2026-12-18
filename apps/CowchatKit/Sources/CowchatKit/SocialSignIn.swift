import Foundation

/// Signing a person in to a Cowchat account server through Google in their browser. Each sign-in gets its own device
/// key from the server; signing in from a second app leaves the first app's key working.
public enum SocialSignIn {
    /// The one sign-in provider, as the server names it.
    public static let provider = "google"

    /// What the browser step is for.
    public enum Intent: Equatable {
        /// Sign in, with no key: the account the Google account belongs to, or a new one.
        case signIn
        /// Link the Google account the person picks to the signed-in account (`POST auth/social/start` with the key).
        case link
        /// Verify with Google: refresh what Google says about a Google account already linked to the signed-in account
        /// (`POST auth/social/verify/start` with the key). It never links one, and it gives no new device key.
        case verify
    }

    /// What a finished browser step gives: the account, and for a sign-in or a link the device key (`csoc_`) that acts
    /// for it from this app. Verify gives no key, since the one it ran with stays.
    public struct Result: Equatable {
        public let account: SocialAccount
        public let deviceKey: String?

        public init(account: SocialAccount, deviceKey: String?) {
            self.account = account
            self.deviceKey = deviceKey
        }
    }

    /// Runs the browser step. It listens on a local port for the browser's return, makes a PKCE verifier, asks the
    /// server to start with the challenge and the port, and opens Google's page only when `allowsPage` accepts it.
    /// When the browser comes back with the completion code, it exchanges it with the verifier
    /// (`POST auth/social/exchange`).
    ///
    /// - Parameters:
    ///   - api: the account server. A sign-in needs no key. A link or Verify needs the signed-in account's device key.
    ///   - callback: the listener for the browser's return. Keep it to cancel the sign-in: `callback.cancel()` ends
    ///     the wait, as cancelling the task does.
    ///   - allowsPage: whether the page the server named may be opened. The default takes only Google's own page over
    ///     https (`isProviderPage`).
    ///   - open: opens the page in the browser, and says whether it did.
    @MainActor
    public static func run(api: SocialAPI, intent: Intent = .signIn, callback: SocialOAuthCallback,
                           allowsPage: ((URL) -> Bool)? = nil, open: (URL) -> Bool) async throws -> Result {
        // Without the key the server would take a link as a new sign-in, and could sign in to another account.
        guard intent == .signIn || api.key != nil else {
            throw CowchatConnectionError.transport("Sign in before linking another account.")
        }
        defer { callback.cancel() }
        return try await withTaskCancellationHandler {
            try await steps(api: api, intent: intent, callback: callback, allowsPage: allowsPage, open: open)
        } onCancel: {
            Task { @MainActor in callback.cancel() }
        }
    }

    @MainActor
    private static func steps(api: SocialAPI, intent: Intent, callback: SocialOAuthCallback,
                              allowsPage: ((URL) -> Bool)?, open: (URL) -> Bool) async throws -> Result {
        let port = try await callback.start()
        let verifier = try SocialAPI.verifier()
        // Verify has a route of its own and never falls back to the ordinary one, which an older server would take
        // as a link.
        let start: SocialOAuthStart = try await api.request(
            intent == .verify ? ["auth", "social", "verify", "start"] : ["auth", "social", "start"],
            auth: intent != .signIn, method: "POST",
            body: ["provider": provider, "code_challenge": SocialAPI.challenge(verifier), "callback_port": Int(port)])
        try Task.checkCancellation()
        callback.expect(requestID: start.requestId)
        let allowed = allowsPage?(start.authorizationUrl) ?? isProviderPage(start.authorizationUrl)
        guard allowed, open(start.authorizationUrl) else {
            throw CowchatConnectionError.transport("Could not open secure browser sign-in.")
        }
        let completionCode = try await callback.wait(requestID: start.requestId, expiresIn: start.expiresIn)
        try Task.checkCancellation()
        let result: SocialOAuthExchange = try await api.request(
            ["auth", "social", "exchange"], auth: false, method: "POST",
            body: ["request_id": start.requestId, "code_verifier": verifier, "completion_code": completionCode])
        guard result.status == "complete", let account = result.account else {
            throw CowchatConnectionError.invalidResponse
        }
        if intent == .verify { return Result(account: account, deviceKey: nil) }
        guard let key = result.deviceKey, key.hasPrefix("csoc_") else { throw CowchatConnectionError.invalidResponse }
        return Result(account: account, deviceKey: key)
    }

    /// Whether a page is Google's own sign-in page: `accounts.google.com` over https, with no user name or password in
    /// the address.
    public static func isProviderPage(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil else { return false }
        return url.scheme == "https" && url.host == "accounts.google.com" && (url.port == nil || url.port == 443)
    }
}

extension SocialSession {
    /// The credential store account the Cowchat Mac app keeps its sign-in under. Another app should keep its own
    /// sign-in in its own Keychain service, as `KeychainCowchatCredentialStore(service:)` allows.
    public static let credentialAccount = "cowchat-social-session-v1"

    /// The saved sign-in, or nil when none is saved or the saved value isn't base64. It throws when the store can't be
    /// read, or the saved value isn't a sign-in.
    public static func load(from store: any CowchatCredentialStore,
                            account: String = credentialAccount) throws -> SocialSession? {
        guard let encoded = try store.credential(for: account), let data = Data(base64Encoded: encoded) else { return nil }
        let saved = try JSONDecoder().decode(SocialSession.self, from: data)
        _ = try SocialAPI(endpoint: saved.endpoint, key: saved.deviceKey)
        guard saved.deviceKey.hasPrefix("csoc_"), UUID(uuidString: saved.scopeId) != nil else {
            throw CowchatConnectionError.invalidResponse
        }
        return saved
    }

    /// Saves the sign-in, replacing any saved one.
    public func save(to store: any CowchatCredentialStore, account: String = SocialSession.credentialAccount) throws {
        try store.setCredential(try JSONEncoder().encode(self).base64EncodedString(), for: account)
    }
}
