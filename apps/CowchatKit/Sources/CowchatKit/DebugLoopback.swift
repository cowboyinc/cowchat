#if DEBUG && os(macOS)
import Foundation

/// Debug builds of the Mac app only: runs the app against Cowchat servers on this Mac instead of Cowboy's, so a debug
/// build can sign in to a server built from the same branch. A release build compiles none of this, and neither does
/// iOS.
///
/// The launch environment turns it on, never a saved preference:
///
/// - `COWCHAT_DEBUG_SERVER`: the account server, `ws://127.0.0.1:<port>/ws`, `ws://[::1]:<port>/ws` or
///   `ws://localhost:<port>/ws`. Its sign-in is the server's loopback stand-in for GitHub (`COWCHAT_DEBUG_FAKE_OAUTH`
///   in `crates/cowchat-server/src/social/debug_oauth.rs`).
/// - `COWCHAT_DEBUG_FAKE_OAUTH_SECRET`: the run's secret, which the stand-in's sign-in page needs.
/// - `COWCHAT_DEBUG_LOCAL_PORT`: the TCP port of the server that stands in for the app's bundled local server, which
///   is never 9229.
/// - `HOME`: a folder that is not the person's own home, and whose `.cowchat`, `.claude` and `.codex` don't lead back
///   into the person's own. The app's files, credentials and its own settings go under it. AppKit's saved window
///   frame would still go to the debug binary's `CowchatMac` defaults domain, so the app stops AppKit saving it while
///   this is on (`DebugScreens.stopSavingWindowFrames`).
///
/// While it is on, a `ws://` address is accepted for these loopback hosts only, and its HTTP calls go over `http://`.
public enum DebugLoopback {
    public static let serverKey = "COWCHAT_DEBUG_SERVER"
    public static let localPortKey = "COWCHAT_DEBUG_LOCAL_PORT"
    public static let oauthSecretKey = "COWCHAT_DEBUG_FAKE_OAUTH_SECRET"
    /// The header the stand-in's sign-in page reads the run's secret from.
    public static let oauthSecretHeader = "x-cowchat-debug-oauth-secret"

    public struct Settings: Equatable {
        /// The account server's `ws://…/ws` address.
        public let accountEndpoint: URL
        /// The local server's TCP port.
        public let localPort: UInt16
        /// The folder that stands in for the home folder.
        public let home: URL
        /// The run's secret for the stand-in's sign-in page, when the environment gives one.
        public var oauthSecret: String?

        public init(accountEndpoint: URL, localPort: UInt16, home: URL, oauthSecret: String? = nil) {
            self.accountEndpoint = accountEndpoint
            self.localPort = localPort
            self.home = home
            self.oauthSecret = oauthSecret
        }

        /// The settings the environment asks for, nil when it doesn't name a server, or why they can't be used.
        public static func from(environment: [String: String], realHome: URL) -> Result<Settings, SettingsError>? {
            guard let server = environment[DebugLoopback.serverKey], !server.isEmpty else { return nil }
            guard let endpoint = DebugLoopback.loopbackEndpoint(server) else {
                return .failure(.server(server))
            }
            guard let portText = environment[DebugLoopback.localPortKey], let port = UInt16(portText), port != 0,
                  port != 9229 else {
                return .failure(.localPort(environment[DebugLoopback.localPortKey] ?? ""))
            }
            guard let homePath = environment["HOME"], homePath.hasPrefix("/") else { return .failure(.home("")) }
            let home = URL(fileURLWithPath: homePath, isDirectory: true).standardizedFileURL
            guard home.path != "/", !leadsIntoRealHome(home, realHome: realHome) else {
                return .failure(.home(homePath))
            }
            let secret = environment[DebugLoopback.oauthSecretKey].flatMap { $0.isEmpty ? nil : $0 }
            return .success(Settings(accountEndpoint: endpoint, localPort: port, home: home, oauthSecret: secret))
        }

        /// Whether the test home, or its `.cowchat`, `.claude` or `.codex`, resolves to the person's real home or
        /// into its `.cowchat`, `.claude` or `.codex`. Symbolic links are followed on both sides, so a real `.cowchat`
        /// that is itself a link protects where it leads.
        static func leadsIntoRealHome(_ home: URL, realHome: URL) -> Bool {
            let folders = [".cowchat", ".claude", ".codex"]
            let real = resolved(realHome)
            let protected = folders.flatMap { folder in
                [(real as NSString).appendingPathComponent(folder), resolved(realHome.appendingPathComponent(folder))]
            }
            let paths = [resolved(home)] + folders.map { resolved(home.appendingPathComponent($0)) }
            return paths.contains { path in path == real || protected.contains { inside(path, $0) } }
        }

        /// The path with every symbolic link in it followed, including a last one whose target doesn't exist yet,
        /// which the app would create through the link.
        static func resolved(_ url: URL) -> String {
            var path = url.standardizedFileURL.path
            for _ in 0..<32 {
                let existing = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: existing) else {
                    return existing
                }
                let folder = (existing as NSString).deletingLastPathComponent
                path = URL(fileURLWithPath: target.hasPrefix("/") ? target
                           : (folder as NSString).appendingPathComponent(target)).standardizedFileURL.path
            }
            return path
        }

        private static func inside(_ path: String, _ folder: String) -> Bool {
            path == folder || path.hasPrefix(folder + "/")
        }
    }

    public enum SettingsError: Error, Equatable, CustomStringConvertible {
        case server(String)
        case localPort(String)
        case home(String)

        public var description: String {
            switch self {
            case .server(let value):
                return "\(DebugLoopback.serverKey) must be ws://127.0.0.1:<port>/ws, ws://[::1]:<port>/ws or "
                    + "ws://localhost:<port>/ws, not \(value)."
            case .localPort(let value):
                return "\(DebugLoopback.localPortKey) must be a TCP port other than 9229, not \(value)."
            case .home(let value):
                return "HOME must be a test folder whose .cowchat, .claude and .codex are its own, not \(value)."
            }
        }
    }

    /// What this process's environment asks for. The app stops at launch when the environment names a server it can't
    /// use, so a mistyped setting never falls back to the person's real servers and files. Tests replace it.
    public static var current: Settings? = {
        switch Settings.from(environment: ProcessInfo.processInfo.environment,
                             realHome: FileManager.default.homeDirectoryForCurrentUser) {
        case nil: return nil
        case .success(let settings): return settings
        case .failure(let error): fatalError("Cowchat debug loopback: \(error)")
        }
    }()

    /// Whether `host` is one of the loopback hosts the debug server may use.
    public static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)
    }

    /// A loopback `ws://…/ws` address, or nil for anything else.
    public static func loopbackEndpoint(_ string: String) -> URL? {
        guard let components = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "ws", isLoopbackHost(components.host),
              let port = components.port, port > 0, port <= Int(UInt16.max),
              components.path == "/ws", components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    /// Whether an account server's address is a `ws://` one this mode accepts: the mode is on and its host is loopback.
    public static func allowsInsecure(scheme: String?, host: String?) -> Bool {
        current != nil && scheme?.lowercased() == "ws" && isLoopbackHost(host)
    }

    /// The credential file that stands in for the Keychain: `.cowchat/debug-credentials.json` in the test home.
    public static var credentialStore: DebugFileCredentialStore? {
        current.map { DebugFileCredentialStore(url: $0.home.appendingPathComponent(".cowchat/debug-credentials.json")) }
    }

    /// Whether the debug sign-in may go on to a page: plain http on a loopback host. The stand-in's page sends the
    /// browser to the server's callback and then to the app's own listener, both on loopback, and nowhere else.
    public static func allowsSignInPage(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == "http" && isLoopbackHost(url?.host) && url?.user == nil && url?.password == nil
    }

    /// Whether a page is on the account server given at launch (`COWCHAT_DEBUG_SERVER`), whatever server Settings
    /// names now. Only that server gets the run's secret.
    public static func isLaunchServer(_ url: URL?) -> Bool {
        guard let current, let url else { return false }
        return url.host?.lowercased() == current.accountEndpoint.host?.lowercased()
            && url.port == current.accountEndpoint.port
    }

    /// The browser's part of sign-in, for a page on the loopback server given at launch: after a pause in which the
    /// page would show, the page is fetched with the run's secret and its redirects are followed to the app's own
    /// callback, as a browser does once the person approves. A redirect off loopback is not followed.
    public static func followSignInPage(_ url: URL, after delay: Duration = .seconds(5)) {
        guard allowsSignInPage(url), isLaunchServer(url) else { return }
        let secret = current?.oauthSecret
        Task.detached {
            try? await Task.sleep(for: delay)
            var request = URLRequest(url: url)
            request.setValue(secret, forHTTPHeaderField: oauthSecretHeader)
            let session = URLSession(configuration: .ephemeral, delegate: LoopbackRedirects(), delegateQueue: nil)
            _ = try? await session.data(for: request)
            session.finishTasksAndInvalidate()
        }
    }

    /// Follows a sign-in page's redirects only while they stay on loopback, and sends the secret to the first page
    /// alone.
    final class LoopbackRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard DebugLoopback.allowsSignInPage(request.url) else { return completionHandler(nil) }
            var next = request
            next.setValue(nil, forHTTPHeaderField: DebugLoopback.oauthSecretHeader)
            completionHandler(next)
        }
    }
}

/// Debug builds only: credentials in a private file in the test home, in place of the Keychain.
public struct DebugFileCredentialStore: CowchatCredentialStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func credential(for account: String) throws -> String? {
        try read()[account]
    }

    public func setCredential(_ credential: String?, for account: String) throws {
        var all = try read()
        all[account] = credential
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(all).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func read() throws -> [String: String] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: data)
    }
}
#endif
