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
        SignInStub.authorizationURL = "https://accounts.google.com/o/oauth2/v2/auth?state=x"
        SignInStub.exchange = (200, SignInStub.signedIn)
    }

    private func api(key: String) throws -> SocialAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SignInStub.self]
        return try SocialAPI(endpoint: XCTUnwrap(URL(string: "wss://chat.example/ws")), key: key,
                             session: URLSession(configuration: configuration))
    }

    /// The browser's return to the app's local listener, as the server's callback page redirects it.
    private func returnFromBrowser() {
        let code = completion
        Task.detached {
            let start = SignInStub.requests.first { $0.path.hasSuffix("/start") }
            let port = try XCTUnwrap(start?.body["callback_port"] as? Int)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/cowchat/oauth?request_id=req-1&completion_code=\(code)"))
            _ = try await URLSession(configuration: .ephemeral).data(from: url)
        }
    }

    func testASignInExchangesTheBrowsersCodeForADeviceKey() async throws {
        var opened: [URL] = []
        let result = try await SocialSignIn.run(api: api(), callback: SocialOAuthCallback()) { url in
            opened.append(url)
            self.returnFromBrowser()
            return true
        }
        XCTAssertEqual(result, SocialSignIn.Result(account: SocialAccount(id: "acct-1", handle: "patrick", displayName: "Patrick"),
                                                   deviceKey: "csoc_second_device"))
        XCTAssertEqual(opened.map(\.host), ["accounts.google.com"])
        let start = try XCTUnwrap(SignInStub.requests.first { $0.path == "/auth/social/start" })
        let exchange = try XCTUnwrap(SignInStub.requests.first { $0.path == "/auth/social/exchange" })
        XCTAssertNil(start.key, "A sign-in sends no key")
        XCTAssertEqual(start.body["provider"] as? String, "google")
        XCTAssertEqual(exchange.body["request_id"] as? String, "req-1")
        XCTAssertEqual(exchange.body["completion_code"] as? String, completion)
        // The verifier sent at the exchange is the one whose challenge went with the start.
        let verifier = try XCTUnwrap(exchange.body["code_verifier"] as? String)
        XCTAssertEqual(start.body["code_challenge"] as? String, SocialAPI.challenge(verifier))
    }

    func testAPageThatIsNotTheProvidersIsNeverOpened() async throws {
        for page in ["https://accounts.google.com.example.net/o/oauth2/v2/auth",
                     "https://github.com/login/oauth/authorize?state=x"] {
            SignInStub.requests = []
            SignInStub.authorizationURL = page
            var opened = false
            do {
                _ = try await SocialSignIn.run(api: api(), callback: SocialOAuthCallback()) { _ in
                    opened = true
                    return true
                }
                XCTFail("The sign-in went on to \(page)")
            } catch {}
            XCTAssertFalse(opened, page)
            XCTAssertFalse(SignInStub.requests.contains { $0.path == "/auth/social/exchange" }, page)
        }
    }

    /// Google's own page is the only one the browser check takes: GitHub's, which the apps used to take, is refused.
    func testTheBrowserCheckTakesOnlyGooglesPage() throws {
        for page in ["https://accounts.google.com/o/oauth2/v2/auth?state=x", "https://accounts.google.com:443/x"] {
            XCTAssertTrue(SocialSignIn.isProviderPage(try XCTUnwrap(URL(string: page))), page)
        }
        for page in ["https://github.com/login/oauth/authorize", "http://accounts.google.com/o/oauth2/v2/auth",
                     "https://user@accounts.google.com/x", "https://accounts.google.com:8443/x",
                     "https://accounts.google.com.example.net/x", "https://google.com/x"] {
            XCTAssertFalse(SocialSignIn.isProviderPage(try XCTUnwrap(URL(string: page))), page)
        }
    }

    /// Verify with Google starts at its own route with the device key, and its exchange gives the account and no key.
    func testVerifyStartsAtItsOwnRouteWithTheKeyAndGivesNoKey() async throws {
        SignInStub.exchange = (200, #"{"status":"complete","account":{"id":"acct-1","handle":"patrick","display_name":"Patrick"}}"#)
        let result = try await SocialSignIn.run(api: api(key: "csoc_saved"), intent: .verify,
                                                callback: SocialOAuthCallback()) { _ in
            self.returnFromBrowser()
            return true
        }
        XCTAssertEqual(result, SocialSignIn.Result(account: SocialAccount(id: "acct-1", handle: "patrick", displayName: "Patrick"),
                                                   deviceKey: nil))
        XCTAssertEqual(SignInStub.requests.map(\.path), ["/auth/social/verify/start", "/auth/social/exchange"],
                       "Never the ordinary start route")
        XCTAssertEqual(SignInStub.requests.first?.key, "csoc_saved")
        XCTAssertEqual(SignInStub.requests.first?.body["provider"] as? String, "google")
        XCTAssertNil(SignInStub.requests.last?.key, "The exchange sends no key")
    }

    /// A Verify the server refuses, as it does a Google account the signed-in account doesn't have, is the server's
    /// error with its status, and is never tried again as a link.
    func testARefusedVerifyIsNotTriedAgainAsALink() async throws {
        SignInStub.exchange = (409, #"{"error":"identity_not_linked"}"#)
        do {
            _ = try await SocialSignIn.run(api: api(key: "csoc_saved"), intent: .verify,
                                           callback: SocialOAuthCallback()) { _ in
                self.returnFromBrowser()
                return true
            }
            XCTFail("The Verify went on")
        } catch {
            XCTAssertEqual(SocialAPI.httpStatus(of: error), 409)
            XCTAssertEqual(error.localizedDescription, "identity_not_linked")
        }
        XCTAssertFalse(SignInStub.requests.contains { $0.path == "/auth/social/start" })
    }

    func testCancellingTheTaskEndsTheWaitForTheBrowser() async throws {
        let api = try api()
        let opened = expectation(description: "page opened")
        let signIn = Task { @MainActor in
            try await SocialSignIn.run(api: api, callback: SocialOAuthCallback()) { _ in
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

    func testALinkOrVerifyWithNoKeyIsRefusedBeforeTheServerIsAsked() async throws {
        for intent in [SocialSignIn.Intent.link, .verify] {
            do {
                _ = try await SocialSignIn.run(api: api(), intent: intent, callback: SocialOAuthCallback()) { _ in true }
                XCTFail("\(intent) went on without a key")
            } catch {}
            XCTAssertTrue(SignInStub.requests.isEmpty, "\(intent)")
        }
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
    static let signedIn = #"{"status":"complete","device_key":"csoc_second_device","account":{"id":"acct-1","handle":"patrick","display_name":"Patrick"}}"#
    /// The exchange's status and body.
    static var exchange = (200, signedIn)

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
        var status = 200
        switch path {
        case "/auth/social/start", "/auth/social/verify/start":
            reply = #"{"request_id":"req-1","authorization_url":"\#(Self.authorizationURL)","expires_in":60}"#
        case "/auth/social/exchange":
            (status, reply) = Self.exchange
        default:
            reply = "{}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
