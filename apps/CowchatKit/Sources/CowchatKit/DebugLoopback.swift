#if DEBUG
import Foundation

/// Debug builds only: runs the app against Cowchat servers on this Mac instead of Cowboy's, so a debug build can sign
/// in to a server built from the same branch. A release build compiles none of this.
///
/// The launch environment turns it on, never a saved preference:
///
/// - `COWCHAT_DEBUG_SERVER`: the account server, `ws://127.0.0.1:<port>/ws`, `ws://[::1]:<port>/ws` or
///   `ws://localhost:<port>/ws`. Its sign-in is the server's loopback stand-in for GitHub (`COWCHAT_DEBUG_FAKE_OAUTH`
///   in `crates/cowchat-server/src/social/debug_oauth.rs`).
/// - `COWCHAT_DEBUG_LOCAL_PORT`: the TCP port of the server that stands in for the app's bundled local server, which
///   is never 9229.
/// - `HOME`: a folder that is not the person's own home. The app's files, credentials and settings go under it, and
///   nothing is written to the person's `~/.cowchat`, `~/.claude`, `~/.codex`, Keychain or app settings.
///
/// While it is on, a `ws://` address is accepted for these loopback hosts only, and its HTTP calls go over `http://`.
public enum DebugLoopback {
    public static let serverKey = "COWCHAT_DEBUG_SERVER"
    public static let localPortKey = "COWCHAT_DEBUG_LOCAL_PORT"

    public struct Settings: Equatable {
        /// The account server's `ws://…/ws` address.
        public let accountEndpoint: URL
        /// The local server's TCP port.
        public let localPort: UInt16
        /// The folder that stands in for the home folder.
        public let home: URL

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
            let real = realHome.standardizedFileURL
            guard home.path != real.path, home.path != "/" else { return .failure(.home(homePath)) }
            return .success(Settings(accountEndpoint: endpoint, localPort: port, home: home))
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
                return "HOME must be a test folder, not your home folder (\(value))."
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

    /// The browser's part of sign-in, for a page on the loopback server: after a pause in which the page would show,
    /// the page's redirects are followed to the app's own callback, as a browser does once the person approves.
    public static func followSignInPage(_ url: URL, after delay: Duration = .seconds(5)) {
        Task.detached {
            try? await Task.sleep(for: delay)
            _ = try? await URLSession(configuration: .ephemeral).data(from: url)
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
