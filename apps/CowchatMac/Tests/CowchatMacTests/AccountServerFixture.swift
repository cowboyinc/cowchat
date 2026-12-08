import Foundation
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Hands each request to the `AccountServer` whose host it names. A request that outlives its test finds no server
/// and fails as an unreachable host does.
final class AccountServerProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var servers: [String: AccountServer] = [:]

    static func register(_ server: AccountServer, host: String) { lock.withLock { servers[host] = server } }
    static func unregister(host: String) { lock.withLock { servers[host] = nil } }
    private static func server(for request: URLRequest) -> AccountServer? {
        lock.withLock { request.url?.host.flatMap { servers[$0] } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let server = Self.server(for: request)
        let answer = Result { () throws -> (Int, Data) in
            guard let server else { throw URLError(.cannotConnectToHost) }
            return try server.answer(request)
        }
        let deliver = { [self] in
            switch answer {
            case .success(let (status, body)):
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                                      headerFields: ["Content-Type": "application/json"])!,
                                    cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        // A held reply is delivered later on this loading thread's run loop, where the client expects it.
        let runLoop = CFRunLoopGetCurrent()
        let later = {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, deliver)
            CFRunLoopWakeUp(runLoop)
        }
        if server?.holdsReply(to: request, deliver: later) == true { return }
        deliver()
    }
    override func stopLoading() {}
}

/// A fake account server for the social API, on a host of its own: each route answers from `routes`, keyed
/// "METHOD /path", and every call is kept. A route that isn't set answers 404, as a server without it does.
final class AccountServer {
    struct Call {
        let method: String
        let path: String
        let body: [String: Any]
        let key: String?
    }

    let host = "fixture-\(UUID().uuidString.lowercased()).example"
    var endpoint: URL { URL(string: "wss://\(host)/ws")! }
    let session: URLSession
    var routes: [String: ([String: Any]) throws -> (Int, String)] = [:]
    /// Bytes `GET` answers with, by path, such as a blob's.
    var files: [String: Data] = [:]
    private let lock = NSLock()
    private var recorded: [Call] = []
    /// Routes whose next reply waits for `release`, as a slow server's does, and the replies waiting.
    private var holding: Set<String> = []
    private var waiting: [String: [() -> Void]] = [:]

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountServerProtocol.self]
        session = URLSession(configuration: configuration, delegate: SocialHTTPDelegate(), delegateQueue: nil)
        AccountServerProtocol.register(self, host: host)
    }

    var calls: [Call] { lock.withLock { recorded } }

    func calls(_ method: String, _ path: String) -> [Call] {
        calls.filter { $0.method == method && $0.path == path }
    }

    /// Stops answering, and lets any held reply go. The session stays valid, since work a test started may still be
    /// running.
    func close() {
        AccountServerProtocol.unregister(host: host)
        for route in lock.withLock({ Array(waiting.keys) }) { release(route) }
    }

    /// Holds the reply to the next request to `route` ("METHOD /path") until `release(route)`. The request is
    /// answered, and kept in `calls`, as it arrives.
    func hold(_ route: String) { lock.withLock { _ = holding.insert(route) } }

    func release(_ route: String) {
        let replies = lock.withLock {
            holding.remove(route)
            return waiting.removeValue(forKey: route) ?? []
        }
        replies.forEach { $0() }
    }

    fileprivate func holdsReply(to request: URLRequest, deliver: @escaping () -> Void) -> Bool {
        let route = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        return lock.withLock {
            guard holding.remove(route) != nil else { return false }
            waiting[route, default: []].append(deliver)
            return true
        }
    }

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let body = Self.body(request)
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let call = Call(method: method, path: path, body: body, key: request.value(forHTTPHeaderField: "x-cowchat-key"))
        lock.withLock { recorded.append(call) }
        if method == "GET", let file = lock.withLock({ files[path] }) { return (200, file) }
        guard let route = routes["\(method) \(path)"] else { return (404, Data(#"{"error":"not found"}"#.utf8)) }
        let (status, text) = try route(body)
        return (status, Data(text.utf8))
    }

    private static func body(_ request: URLRequest) -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// A Keychain stand-in. With `failsToForget`, clearing a credential throws, as a locked Keychain does.
final class AccountCredentials: CowchatCredentialStore {
    var values: [String: String] = [:]
    var failsToForget = false

    func credential(for account: String) throws -> String? { values[account] }

    func setCredential(_ credential: String?, for account: String) throws {
        if credential == nil, failsToForget { throw CowchatConnectionError.transport("The Keychain is locked.") }
        values[account] = credential
    }

    /// Credentials holding a signed-in session for `account` on `endpoint`.
    static func signedIn(_ account: SocialAccount, endpoint: URL) throws -> AccountCredentials {
        let credentials = AccountCredentials()
        let session = SocialSession(endpoint: endpoint, deviceKey: "csoc_device", account: account)
        credentials.values["cowchat-social-session-v1"] = try JSONEncoder().encode(session).base64EncodedString()
        return credentials
    }
}

/// An installer whose Connect always installs, and which reports the hooks as `installed` says.
@MainActor
final class FixtureAgentHookInstaller: AgentHookInstaller {
    var installed: Set<LiveSession.Harness> = []

    func state(of harness: LiveSession.Harness) async -> AgentHookState {
        installed.contains(harness) ? .connected : .notConnected
    }

    func connect(_ harness: LiveSession.Harness) async throws -> AgentHookState {
        installed.insert(harness)
        return .connected
    }
}

/// A workspace on an `AccountServer`, with the hooks' key in `keyFile` and the agents' hooks from `installer`.
@MainActor
enum AccountWorkspace {
    static func make(server: AccountServer, keyFile: HostedAgentCredentialFile = .temporary(),
                     installer: (any AgentHookInstaller)? = nil,
                     credentials: AccountCredentials, test: XCTestCase) throws -> WorkspaceStore {
        let suite = "AccountWorkspace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        test.addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: AccountCredentials())
        let profile = try ConnectionProfile.cowchatCloud(urlString: server.endpoint.absoluteString, apiKey: "cagt_shared")
        _ = try preferences.save(profile)
        return WorkspaceStore(
            local: ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences, defaults: defaults,
            makeAccountStore: { ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: $0) },
            socialCredentials: credentials, socialSession: server.session, hostedCredentialFile: keyFile,
            agentConnections: AgentConnections(installer: installer ?? UnavailableAgentHookInstaller()))
    }
}

/// RFC 3339 as the server writes it.
enum RFC3339 {
    static func string(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// A connection that connects and lists nothing, for stores whose rooms a test doesn't need.
@MainActor
final class QuietConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    var rooms: [Room] = []

    func connect() async throws {}
    func register(name: String, agentID: String) async throws -> CowchatRegistration { CowchatRegistration(agentID: agentID) }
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
    func redeemInvite(token: String) async throws -> String { throw CancellationError() }
    func join(roomID: String) async throws {}
    func leave(roomID: String) async throws {}
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] { [] }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage { throw CancellationError() }
    func disconnect() {}
}
