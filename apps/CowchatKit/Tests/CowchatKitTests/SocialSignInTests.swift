import Foundation
import XCTest
@testable import CowchatKit

@MainActor
final class SocialSignInTests: XCTestCase {
    private let completion = String(repeating: "c", count: 40)

    private func api() throws -> SocialAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SignInStub.self]
        return try SocialAPI(endpoint: XCTUnwrap(URL(string: "wss://chat.example/ws")),
                             session: URLSession(configuration: configuration))
    }

    override func setUp() {
        SignInStub.requests = []
        SignInStub.authorizationURL = "https://github.com/login/oauth/authorize?state=x"
    }

    /// The browser's return to the app's local listener, as the server's callback page redirects it.
    private func returnFromBrowser() {
        let code = completion
        Task.detached {
            let start = SignInStub.requests.first { $0.path == "/auth/social/start" }
            let port = try XCTUnwrap(start?.body["callback_port"] as? Int)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/cowchat/oauth?request_id=req-1&completion_code=\(code)"))
            _ = try await URLSession(configuration: .ephemeral).data(from: url)
        }
    }

    func testASignInExchangesTheBrowsersCodeForADeviceKey() async throws {
        var opened: [URL] = []
        let result = try await SocialSignIn.run(api: api(), provider: "github", callback: SocialOAuthCallback()) { url in
            opened.append(url)
            self.returnFromBrowser()
            return true
        }
        XCTAssertEqual(result, SocialSignIn.Result(account: SocialAccount(id: "acct-1", handle: "patrick", displayName: "Patrick"),
                                                   deviceKey: "csoc_second_device"))
        XCTAssertEqual(opened.map(\.host), ["github.com"])
        let start = try XCTUnwrap(SignInStub.requests.first { $0.path == "/auth/social/start" })
        let exchange = try XCTUnwrap(SignInStub.requests.first { $0.path == "/auth/social/exchange" })
        XCTAssertNil(start.key, "A sign-in sends no key")
        XCTAssertEqual(start.body["provider"] as? String, "github")
        XCTAssertEqual(exchange.body["request_id"] as? String, "req-1")
        XCTAssertEqual(exchange.body["completion_code"] as? String, completion)
        // The verifier sent at the exchange is the one whose challenge went with the start.
        let verifier = try XCTUnwrap(exchange.body["code_verifier"] as? String)
        XCTAssertEqual(start.body["code_challenge"] as? String, SocialAPI.challenge(verifier))
    }

    func testAPageThatIsNotTheProvidersIsNeverOpened() async throws {
        SignInStub.authorizationURL = "https://github.com.example.net/login"
        var opened = false
        do {
            _ = try await SocialSignIn.run(api: api(), provider: "github", callback: SocialOAuthCallback()) { _ in
                opened = true
                return true
            }
            XCTFail("The sign-in went on")
        } catch {}
        XCTAssertFalse(opened)
        XCTAssertFalse(SignInStub.requests.contains { $0.path == "/auth/social/exchange" })
    }

    func testCancellingTheTaskEndsTheWaitForTheBrowser() async throws {
        let api = try api()
        let opened = expectation(description: "page opened")
        let signIn = Task { @MainActor in
            try await SocialSignIn.run(api: api, provider: "github", callback: SocialOAuthCallback()) { _ in
                opened.fulfill()
                return true
            }
        }
        await fulfillment(of: [opened], timeout: 5)
        let cancelled = Date()
        signIn.cancel()
        do {
            _ = try await signIn.value
            XCTFail("The sign-in finished")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 2, "The wait ended at once, not when the sign-in expired")
        XCTAssertFalse(SignInStub.requests.contains { $0.path == "/auth/social/exchange" })
    }

    func testALinkWithNoKeyIsRefusedBeforeTheServerIsAsked() async throws {
        do {
            _ = try await SocialSignIn.run(api: api(), provider: "google", callback: SocialOAuthCallback(),
                                           authenticated: true) { _ in true }
            XCTFail("The link went on without a key")
        } catch {}
        XCTAssertTrue(SignInStub.requests.isEmpty)
    }

    func testTheSignInIsKeptUnderItsOwnService() throws {
        let store = MemoryStore()
        let session = SocialSession(endpoint: try XCTUnwrap(URL(string: "wss://chat.example/ws")), deviceKey: "csoc_key",
                                    account: SocialAccount(id: "acct-1", handle: "patrick", displayName: "Patrick"))
        XCTAssertNil(try SocialSession.load(from: store))
        try session.save(to: store)
        XCTAssertEqual(try SocialSession.load(from: store), session)
        XCTAssertEqual(Array(store.values.keys), [SocialSession.credentialAccount])
        store.values[SocialSession.credentialAccount] = "not base64 %%"
        XCTAssertNil(try SocialSession.load(from: store), "As the Mac app did, an unreadable value counts as none saved")
        store.values[SocialSession.credentialAccount] = Data(#"{"endpoint":"wss://chat.example/ws","deviceKey":"master","account":{"id":"a","handle":"h","displayName":"d"},"scopeId":"x"}"#.utf8).base64EncodedString()
        XCTAssertThrowsError(try SocialSession.load(from: store), "Only a device key is a sign-in")
    }
}

private final class MemoryStore: CowchatCredentialStore {
    var values: [String: String] = [:]
    func credential(for account: String) throws -> String? { values[account] }
    func setCredential(_ credential: String?, for account: String) throws { values[account] = credential }
}

/// The account server's two sign-in steps.
final class SignInStub: URLProtocol {
    struct Seen {
        let path: String
        let key: String?
        let body: [String: Any]
    }

    static var requests: [Seen] = []
    static var authorizationURL = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let path = request.url?.path ?? ""
        Self.requests.append(Seen(path: path, key: request.value(forHTTPHeaderField: "x-cowchat-key"), body: body))
        let reply: String
        switch path {
        case "/auth/social/start":
            reply = #"{"request_id":"req-1","authorization_url":"\#(Self.authorizationURL)","expires_in":60}"#
        case "/auth/social/exchange":
            reply = #"{"status":"complete","device_key":"csoc_second_device","account":{"id":"acct-1","handle":"patrick","display_name":"Patrick"}}"#
        default:
            reply = "{}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
