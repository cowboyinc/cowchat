#if os(macOS)
import Foundation
import XCTest
@testable import CowchatKit

final class SessionRecordsTests: XCTestCase {
    private var folder: URL!
    private let sessionID = "0199f3a2-7b4c-7d10-9e21-5a6b7c8d9e0f"
    private let indexKey = Data(0..<32)
    /// Both hooks' `private_mapping` give this name for `sessionID` and `indexKey`.
    private let hookName = "5494c7d4c107853294e6e85d716e052cc07f966e7bc0020793f07c86c9755fa3.json"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(".cowchat")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    private var records: CowchatSessionRecords { CowchatSessionRecords(cowchatFolder: folder) }

    @discardableResult
    private func write(_ harness: CowchatSessionRecord.Harness, _ record: [String: Any], mode: Int = 0o600,
                       keyMode: Int = 0o600) throws -> URL {
        let directory = folder.appendingPathComponent(harness.folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = directory.appendingPathComponent(".index-key")
        if !FileManager.default.fileExists(atPath: key.path) {
            XCTAssertTrue(FileManager.default.createFile(atPath: key.path, contents: indexKey,
                                                         attributes: [.posixPermissions: keyMode]))
        }
        let url = directory.appendingPathComponent(hookName)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: try JSONSerialization.data(withJSONObject: record),
                                                     attributes: [.posixPermissions: mode]))
        return url
    }

    private func claudeRecord(ended: Bool = false, handle: String = "term_9c317829-d035-4cda") -> [String: Any] {
        ["id": "session:11111111-2222-3333-4444-555555555555", "room_id": "room-claude", "ended": ended,
         "started_at": 1_797_483_250.5, "session_file": "/never/opened", "terminal": ["orca_handle": handle, "app": "com.stablyai.orca"]]
    }

    func testTheFileNameMatchesTheHooks() throws {
        let name = CowchatSessionRecords.recordName(sessionID: try XCTUnwrap(UUID(uuidString: sessionID)), indexKey: indexKey)
        XCTAssertEqual(name, hookName)
    }

    func testAClaudeRecordGivesTheAgentRoomAndTerminal() throws {
        try write(.claude, claudeRecord())
        let record = try XCTUnwrap(records.record(harness: .claude, sessionID: sessionID.uppercased()))
        XCTAssertEqual(record, CowchatSessionRecord(
            harness: .claude, agentID: "session:11111111-2222-3333-4444-555555555555", roomID: "room-claude",
            orcaHandle: "term_9c317829-d035-4cda", app: "com.stablyai.orca",
            startedAt: Date(timeIntervalSince1970: 1_797_483_250.5)))
        XCTAssertNil(records.record(harness: .codex, sessionID: sessionID), "Each harness keeps its own folder")
    }

    func testAnEndedRecordIsSkipped() throws {
        try write(.claude, claudeRecord(ended: true))
        XCTAssertNil(records.record(harness: .claude, sessionID: sessionID))
    }

    func testACodexRecordFromAnOlderHookHasNoRoom() throws {
        // What the 0.9.16 hook writes: no room, no ended flag and no terminal.
        try write(.codex, ["thread_id": sessionID, "id": "session:aaaaaaaa-2222-3333-4444-555555555555",
                           "session_file": "/never/opened", "parent_pid": 4, "parent_started": "Wed Dec 16 23:53:53 2026"])
        let record = try XCTUnwrap(records.record(harness: .codex, sessionID: sessionID))
        XCTAssertEqual(record.agentID, "session:aaaaaaaa-2222-3333-4444-555555555555")
        XCTAssertNil(record.roomID)
        XCTAssertNil(record.orcaHandle)
    }

    func testACodexRecordForAnotherThreadIsRefused() throws {
        try write(.codex, ["thread_id": UUID().uuidString.lowercased(), "id": "session:aaaaaaaa-2222-3333-4444-555555555555",
                           "room_id": "room-codex"])
        XCTAssertNil(records.record(harness: .codex, sessionID: sessionID))
    }

    func testAHandleNotInOrcasFormIsLeftOut() throws {
        try write(.claude, claudeRecord(handle: "term_; rm -rf ~"))
        let record = try XCTUnwrap(records.record(harness: .claude, sessionID: sessionID))
        XCTAssertNil(record.orcaHandle)
        XCTAssertEqual(record.roomID, "room-claude")
    }

    func testRecordsAndKeysOthersCanReachAreRefused() throws {
        try write(.claude, claudeRecord(), mode: 0o644)
        XCTAssertNil(records.record(harness: .claude, sessionID: sessionID))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("claude-sessions"))
        try write(.claude, claudeRecord(), keyMode: 0o644)
        XCTAssertNil(records.record(harness: .claude, sessionID: sessionID))
    }

    func testALinkedRecordIsRefused() throws {
        let real = try write(.claude, claudeRecord())
        let moved = folder.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: real, to: moved)
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: moved)
        XCTAssertNil(records.record(harness: .claude, sessionID: sessionID))
    }

    func testASessionIDThatIsNotAUUIDFindsNothing() throws {
        try write(.claude, claudeRecord())
        XCTAssertNil(records.record(harness: .claude, sessionID: "not-a-session"))
    }

    func testTheRoomIsLookedUpWhenTheRecordHasNone() async throws {
        try write(.codex, ["thread_id": sessionID, "id": "session:aaaaaaaa-2222-3333-4444-555555555555"])
        RoomsStub.body = """
        {"rooms":[
          {"room_id":"room-other","name":"other","owner_id":"acct","kind":"session","session":{"agent_id":"session:bbbbbbbb-2222-3333-4444-555555555555","name":"Codex · x","harness":"codex","folder":"x","branch":"main","started_at":1,"last_seen":1,"ended_at":null}},
          {"room_id":"room-codex","name":"codex","owner_id":"acct","kind":"session","session":{"agent_id":"session:aaaaaaaa-2222-3333-4444-555555555555","name":"Codex · codex","harness":"codex","folder":"codex","branch":"main","started_at":1797483250,"last_seen":1797483260,"ended_at":null}}
        ]}
        """
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoomsStub.self]
        let api = try SocialAPI(endpoint: XCTUnwrap(URL(string: "wss://chat.example/ws")), key: "csoc_test",
                                session: URLSession(configuration: configuration))
        let record = try await records.sessionRoom(harness: .codex, sessionID: sessionID, api: api)
        XCTAssertEqual(record?.roomID, "room-codex")
        XCTAssertEqual(RoomsStub.lastPath, "/social/v1/rooms")
        XCTAssertEqual(RoomsStub.lastKey, "csoc_test")
    }

    func testAnEndedSessionsRoomIsNotGiven() async throws {
        // A 0.9.16 Codex record has no ended flag, so a Codex that was killed leaves it looking live.
        try write(.codex, ["thread_id": sessionID, "id": "session:aaaaaaaa-2222-3333-4444-555555555555"])
        RoomsStub.body = """
        {"rooms":[{"room_id":"room-codex","name":"codex","owner_id":"acct","kind":"session","session":{"agent_id":"session:aaaaaaaa-2222-3333-4444-555555555555","name":"Codex · codex","harness":"codex","folder":"codex","branch":"main","started_at":1797483250,"last_seen":1797483260,"ended_at":1797483560}}]}
        """
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoomsStub.self]
        let api = try SocialAPI(endpoint: XCTUnwrap(URL(string: "wss://chat.example/ws")), key: "csoc_test",
                                session: URLSession(configuration: configuration))
        let record = try await records.sessionRoom(harness: .codex, sessionID: sessionID, api: api)
        XCTAssertNil(record)
    }

    func testARecordWithARoomNeedsNoLookup() async throws {
        try write(.claude, claudeRecord())
        RoomsStub.lastPath = nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoomsStub.self]
        let api = try SocialAPI(endpoint: XCTUnwrap(URL(string: "wss://chat.example/ws")), key: "csoc_test",
                                session: URLSession(configuration: configuration))
        let record = try await records.sessionRoom(harness: .claude, sessionID: sessionID, api: api)
        XCTAssertEqual(record?.roomID, "room-claude")
        XCTAssertNil(RoomsStub.lastPath)
    }
}

/// Answers every request with `body`, and keeps the last request's path and key.
final class RoomsStub: URLProtocol {
    static var body = "{}"
    static var lastPath: String?
    static var lastKey: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastPath = request.url?.path
        Self.lastKey = request.value(forHTTPHeaderField: "x-cowchat-key")
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
