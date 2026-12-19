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

    /// A request's JSON body, or for a GET its query's items, such as the Team page's `team_id`.
    private static func body(_ request: URLRequest) -> [String: Any] {
        if request.httpMethod ?? "GET" == "GET" {
            let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") as (String, Any) }, uniquingKeysWith: { _, last in last })
        }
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

/// A workspace on an `AccountServer`, with the hooks' key in `keyFile` and the agents' hooks from `installer`. The
/// account store talks over `accountConnection` when one is given, and otherwise lists nothing. The API key's
/// community store is `global`, when given. The workspace keeps its settings in `defaults` when given.
@MainActor
enum AccountWorkspace {
    /// Profile saves synchronize their settings. Keep even the persisted suite inside this test's temporary folder.
    static func defaults(for test: XCTestCase) throws -> UserDefaults {
        let suite = FileManager.default.temporaryDirectory.appendingPathComponent("AccountWorkspace.\(UUID())").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        test.addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    static func make(server: AccountServer, keyFile: HostedAgentCredentialFile = .temporary(),
                     installer: (any AgentHookInstaller)? = nil,
                     accountConnection: (any CowchatConnectionProtocol)? = nil, global: ChatStore? = nil,
                     defaults: UserDefaults? = nil,
                     credentials: AccountCredentials, test: XCTestCase) throws -> WorkspaceStore {
        let defaults = try defaults ?? Self.defaults(for: test)
        let preferences = ConnectionProfilePreferences(defaults: defaults, credentialStore: AccountCredentials())
        let profile = try ConnectionProfile.cowchatCloud(urlString: server.endpoint.absoluteString, apiKey: "cagt_shared")
        _ = try preferences.save(profile)
        return WorkspaceStore(
            local: ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: .local),
            preferences: preferences, defaults: defaults, global: global,
            makeAccountStore: {
                ChatStore(connection: accountConnection ?? QuietConnection(), defaults: defaults, connectionProfile: $0)
            },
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

/// A room connection whose calls a test records, holds and fails, for the room stores of `RoomTransitionTests` and
/// the account store of a first run.
@MainActor
final class MockRoomConnection: CowchatConnectionProtocol {
    var onEvent: ((String, [String: Any]) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?
    var operations: [String] = []
    var blockedRoomID: String?
    var agentsByRoom: [String: [AgentPresence]] = [:]
    var historiesByRoom: [String: [ChatMessage]] = [:]
    var historyRequests: [(roomID: String, limit: Int, before: String?)] = []
    var listedRooms: [Room] = []
    var roomToCreate: Room?
    var blocksCreate = false
    var registration = CowchatRegistration(agentID: "")
    var registeredAgentIDs: [String] = []
    var blocksNextRegistration = false
    var destroyedRoomIDs: [String] = []
    var blocksDestroy = false
    var emitsDestroyEventBeforeReply = false
    var destroyShouldFailAfterEvent = false
    var renamedRooms: [(String, String)] = []
    var blocksListRooms = false
    var blocksListAgents = false
    var capturesListAgentRequests = false
    var listAgentRequests: [String] = []
    var capturesHistoryRequests = false
    var blockedHistoryLimit: Int?
    var blocksSend = false
    var sendShouldFail = false
    var connectCallCount = 0
    var connectFailuresRemaining = 0
    var blocksConnect = false
    var registrationError: Error?
    var createRoomError: Error?
    private var connectContinuation: CheckedContinuation<Void, Never>?
    private var registrationContinuation: CheckedContinuation<Void, Never>?
    private var createContinuation: CheckedContinuation<Void, Never>?
    private var destroyContinuation: CheckedContinuation<Void, Never>?
    private var joinContinuation: CheckedContinuation<Void, Never>?
    private var listRoomsContinuation: CheckedContinuation<Void, Never>?
    private var listAgentsContinuation: CheckedContinuation<Void, Never>?
    private var capturedListAgentContinuations: [Int: CheckedContinuation<[AgentPresence], Error>] = [:]
    private var capturedHistoryContinuations: [Int: CheckedContinuation<[ChatMessage], Error>] = [:]
    private var historyContinuation: CheckedContinuation<Void, Never>?
    private var sendContinuations: [String: CheckedContinuation<Void, Never>] = [:]

    func connect() async throws {
        connectCallCount += 1
        // Production-faithful: CowchatConnection.connect() emits .connecting at
        // entry, then .failed(<transport message>) on a failed attempt, before
        // any local-server-supervisor error is ever thrown (CowchatConnection.swift:136,
        // failConnection). ChatStore must not infer "already surfaced" from
        // connectionStatus, since this overwrites it mid-attempt.
        onStatusChange?(.connecting)
        if blocksConnect {
            await withCheckedContinuation { connectContinuation = $0 }
        }
        if connectFailuresRemaining > 0 {
            connectFailuresRemaining -= 1
            let error = CowchatConnectionError.transport("Connection refused")
            onStatusChange?(.failed(error.localizedDescription))
            throw error
        }
    }
    var registrationErrors: [Error] = []
    func register(name: String, agentID: String) async throws -> CowchatRegistration {
        registeredAgentIDs.append(agentID)
        if blocksNextRegistration {
            blocksNextRegistration = false
            await withCheckedContinuation { registrationContinuation = $0 }
        }
        if !registrationErrors.isEmpty { throw registrationErrors.removeFirst() }
        if let registrationError { throw registrationError }
        return CowchatRegistration(
            agentID: registration.agentID.isEmpty ? agentID : registration.agentID,
            restoredRoomIDs: registration.restoredRoomIDs
        )
    }
    func listRooms() async throws -> [Room] {
        operations.append("listRooms")
        if blocksListRooms {
            await withCheckedContinuation { listRoomsContinuation = $0 }
        }
        return listedRooms
    }
    func listAgents(roomID: String) async throws -> [AgentPresence] {
        listAgentRequests.append(roomID)
        let requestNumber = listAgentRequests.count
        if capturesListAgentRequests {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        capturedListAgentContinuations[requestNumber] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.capturedListAgentContinuations
                        .removeValue(forKey: requestNumber)?
                        .resume(throwing: CancellationError())
                }
            }
        }
        if blocksListAgents {
            await withCheckedContinuation { listAgentsContinuation = $0 }
        }
        return agentsByRoom[roomID] ?? []
    }
    func createRoom(
        name: String,
        description: String?,
        parentID: String?,
        isPublic: Bool
    ) async throws -> Room {
        operations.append("create:\(name)")
        if let createRoomError { throw createRoomError }
        if blocksCreate {
            await withCheckedContinuation { createContinuation = $0 }
        }
        guard let roomToCreate else { fatalError("set roomToCreate before creating") }
        return roomToCreate
    }
    var invitesToVend: [String] = []
    var listedInvites: [RoomInvite] = []
    var revokedInviteIDs: [String] = []
    func createInvite(roomID: String, singleUse: Bool) async throws -> String {
        operations.append("invite:\(roomID):\(singleUse ? "single" : "open")")
        guard !invitesToVend.isEmpty else { throw CancellationError() }
        return invitesToVend.removeFirst()
    }
    func listInvites(roomID: String) async throws -> [RoomInvite] {
        operations.append("invites-list:\(roomID)")
        return listedInvites
    }
    func revokeInvite(inviteID: String) async throws {
        operations.append("invite-revoke:\(inviteID)")
        revokedInviteIDs.append(inviteID)
    }
    var redeemedRoomID: String?
    func redeemInvite(token: String) async throws -> String {
        operations.append("invite-redeem:\(token)")
        guard let redeemedRoomID else { throw CancellationError() }
        return redeemedRoomID
    }
    func destroy(roomID: String) async throws {
        operations.append("destroy:\(roomID)")
        destroyedRoomIDs.append(roomID)
        if blocksDestroy {
            await withCheckedContinuation { destroyContinuation = $0 }
        }
        if emitsDestroyEventBeforeReply {
            onEvent?("room_destroyed", ["room_id": roomID])
        }
        if destroyShouldFailAfterEvent {
            throw NSError(domain: "MockRoomConnection.destroy", code: 1)
        }
    }
    func rename(roomID: String, name: String) async throws -> Room {
        operations.append("rename:\(roomID):\(name)")
        renamedRooms.append((roomID, name))
        guard let room = listedRooms.first(where: { $0.id == roomID }) else {
            fatalError("set listedRooms before renaming")
        }
        return Room(
            roomID: room.roomID,
            name: name,
            description: room.description,
            parentID: room.parentID,
            createdAt: room.createdAt,
            createdBy: room.createdBy,
            visibility: room.visibility,
            lastActivity: room.lastActivity,
            memberCount: room.memberCount,
            encrypted: room.encrypted
        )
    }
    /// What every join throws while it is set.
    var joinError: Error?
    func join(roomID: String) async throws {
        operations.append("join:\(roomID)")
        if roomID == blockedRoomID {
            await withCheckedContinuation { joinContinuation = $0 }
        }
        if let joinError { throw joinError }
    }
    func leave(roomID: String) async throws { operations.append("leave:\(roomID)") }
    /// What every history request throws while it is set, as a server that can't answer does.
    var historyError: Error?
    /// Each history-by-sequence request: its room and the sequence it pages below.
    var historyBySequenceRequests: [(roomID: String, beforeSeq: Int?)] = []
    /// What a history-by-sequence request throws while it is set, when the first page loaded and a later one fails.
    var historyBySequenceError: Error?
    /// Holds each history-by-sequence request until it is cancelled, as a slow server's reply is.
    var holdsHistoryBySequence = false
    /// A page of a room's messages below `beforeSeq`, oldest first, as the server pages by sequence.
    func history(roomID: String, limit: Int, beforeSeq: Int?, kinds: [String]) async throws -> [ChatMessage] {
        historyBySequenceRequests.append((roomID, beforeSeq))
        if let historyError { throw historyError }
        if let historyBySequenceError { throw historyBySequenceError }
        if holdsHistoryBySequence {
            let held = historyBySequenceRequests.count
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        heldHistoryBySequence[held] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.heldHistoryBySequence.removeValue(forKey: held)?.resume(throwing: CancellationError())
                }
            }
        }
        let messages = (historiesByRoom[roomID] ?? []).filter { message in beforeSeq.map { message.seq < $0 } ?? true }
        return Array(messages.suffix(limit))
    }
    private var heldHistoryBySequence: [Int: CheckedContinuation<[ChatMessage], Error>] = [:]
    /// How many history-by-sequence requests are held.
    var heldHistoryBySequenceCount: Int { heldHistoryBySequence.count }
    /// Ends every held history-by-sequence request as a cancelled one, so nothing waits on it after a test.
    func releaseHeldHistoryBySequence() {
        holdsHistoryBySequence = false
        let held = heldHistoryBySequence.values
        heldHistoryBySequence = [:]
        held.forEach { $0.resume(throwing: CancellationError()) }
    }
    func history(roomID: String, limit: Int, before: String?) async throws -> [ChatMessage] {
        historyRequests.append((roomID, limit, before))
        if let historyError { throw historyError }
        let requestNumber = historyRequests.count
        if capturesHistoryRequests {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        capturedHistoryContinuations[requestNumber] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.capturedHistoryContinuations
                        .removeValue(forKey: requestNumber)?
                        .resume(throwing: CancellationError())
                }
            }
        }
        if blockedHistoryLimit == limit {
            blockedHistoryLimit = nil
            await withCheckedContinuation { historyContinuation = $0 }
        }
        let messages = historiesByRoom[roomID] ?? []
        let eligible: ArraySlice<ChatMessage>
        if let before,
           let cutoff = messages.firstIndex(where: { $0.timestamp == before }) {
            eligible = messages[..<cutoff]
        } else {
            eligible = messages[...]
        }
        return Array(eligible.suffix(limit))
    }
    func send(roomID: String, content: String, mentions: [String]) async throws -> ChatMessage {
        operations.append("send:\(roomID):\(content)")
        if blocksSend {
            await withCheckedContinuation { sendContinuations[content] = $0 }
        }
        if sendShouldFail {
            throw NSError(domain: "MockRoomConnection", code: 1)
        }
        guard let message = historiesByRoom[roomID]?.last else {
            fatalError("set a response message before sending successfully")
        }
        return message
    }
    func disconnect() {}

    func resumeBlockedJoin() {
        blockedRoomID = nil
        joinContinuation?.resume()
        joinContinuation = nil
    }

    func resumeBlockedConnect() {
        blocksConnect = false
        connectContinuation?.resume()
        connectContinuation = nil
    }

    func resumeBlockedRegistration() {
        registrationContinuation?.resume()
        registrationContinuation = nil
    }

    func resumeBlockedCreate() {
        blocksCreate = false
        createContinuation?.resume()
        createContinuation = nil
    }

    func resumeBlockedDestroy() {
        blocksDestroy = false
        destroyContinuation?.resume()
        destroyContinuation = nil
    }

    func resumeBlockedListRooms() {
        blocksListRooms = false
        listRoomsContinuation?.resume()
        listRoomsContinuation = nil
    }

    func resumeBlockedListAgents() {
        blocksListAgents = false
        listAgentsContinuation?.resume()
        listAgentsContinuation = nil
    }

    func completeListAgentRequest(
        _ requestNumber: Int,
        with result: Result<[AgentPresence], Error>
    ) {
        capturedListAgentContinuations.removeValue(forKey: requestNumber)?.resume(with: result)
    }

    func completeHistoryRequest(
        _ requestNumber: Int,
        with result: Result<[ChatMessage], Error>
    ) {
        capturedHistoryContinuations.removeValue(forKey: requestNumber)?.resume(with: result)
    }

    func resumeBlockedHistory() {
        blockedHistoryLimit = nil
        historyContinuation?.resume()
        historyContinuation = nil
    }

    func resumeBlockedSend(content: String? = nil) {
        if let content, let continuation = sendContinuations.removeValue(forKey: content) {
            continuation.resume()
            return
        }
        blocksSend = false
        let continuations = sendContinuations.values
        sendContinuations.removeAll()
        for continuation in continuations { continuation.resume() }
    }
}
