#if DEBUG
import Foundation
import XCTest
@testable import CowchatKit

/// The debug-only allowance for servers on this Mac (`DebugLoopback`): it takes loopback hosts only, needs a test home
/// and a local port off 9229, and while it is off every address is judged as a release build judges it.
final class DebugLoopbackTests: XCTestCase {
    private let realHome = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
    private var saved: DebugLoopback.Settings?
    private var home: URL!

    override func setUpWithError() throws {
        saved = DebugLoopback.current
        DebugLoopback.current = nil
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        DebugLoopback.current = saved
        try? FileManager.default.removeItem(at: home)
    }

    private func environment(server: String, port: String = "19232", home: String? = nil) -> [String: String] {
        [DebugLoopback.serverKey: server, DebugLoopback.localPortKey: port, "HOME": home ?? self.home.path]
    }

    private func turnOn() {
        DebugLoopback.current = DebugLoopback.Settings(accountEndpoint: URL(string: "ws://127.0.0.1:19231/ws")!,
                                                       localPort: 19232, home: home)
    }

    func testEnvironmentTakesLoopbackServersOnly() throws {
        for server in ["ws://127.0.0.1:19231/ws", "ws://[::1]:19231/ws", "ws://localhost:19231/ws",
                       "ws://LOCALHOST:19231/ws"] {
            guard case .success(let settings)? = DebugLoopback.Settings.from(environment: environment(server: server),
                                                                             realHome: realHome) else {
                return XCTFail("\(server) should be allowed")
            }
            XCTAssertEqual(settings.localPort, 19232)
            XCTAssertEqual(settings.home.path, home.standardizedFileURL.path)
        }
        for server in ["ws://10.0.0.5:19231/ws", "ws://192.168.1.20:19231/ws", "ws://127.0.0.2:19231/ws",
                       "ws://chat.cowchat.cowboy.inc/ws", "ws://localhost.example.com:19231/ws",
                       "wss://127.0.0.1:19231/ws", "http://127.0.0.1:19231/ws", "ws://127.0.0.1/ws",
                       "ws://127.0.0.1:19231/", "ws://user@127.0.0.1:19231/ws", "ws://127.0.0.1:19231/ws?x=1"] {
            XCTAssertEqual(DebugLoopback.Settings.from(environment: environment(server: server), realHome: realHome),
                           .failure(.server(server)), server)
        }
    }

    func testEnvironmentNeedsALocalPortOff9229AndATestHome() {
        let server = "ws://127.0.0.1:19231/ws"
        XCTAssertNil(DebugLoopback.Settings.from(environment: ["HOME": home.path], realHome: realHome))
        XCTAssertEqual(DebugLoopback.Settings.from(environment: environment(server: server, port: "9229"),
                                                   realHome: realHome), .failure(.localPort("9229")))
        XCTAssertEqual(DebugLoopback.Settings.from(environment: [DebugLoopback.serverKey: server, "HOME": home.path],
                                                   realHome: realHome), .failure(.localPort("")))
        XCTAssertEqual(DebugLoopback.Settings.from(environment: environment(server: server, home: realHome.path),
                                                   realHome: realHome), .failure(.home(realHome.path)))
        XCTAssertEqual(DebugLoopback.Settings.from(environment: environment(server: server, home: realHome.path + "/"),
                                                   realHome: realHome), .failure(.home(realHome.path + "/")))
    }

    func testWhileOnLoopbackWebSocketAddressesAreAcceptedAndOthersRefused() throws {
        turnOn()
        for url in ["ws://127.0.0.1:19231/ws", "ws://[::1]:19231/ws", "ws://localhost:19231/ws"] {
            let profile = try ConnectionProfile.cowchatCloud(urlString: url, apiKey: "csoc_key")
            XCTAssertEqual(profile.endpointURL?.scheme, "ws", url)
            XCTAssertEqual(ConnectionProfile.httpScheme(for: profile.endpointURL!), "http", url)
        }
        for url in ["ws://10.0.0.5:19231/ws", "ws://chat.cowchat.cowboy.inc/ws", "ws://127.0.0.2:19231/ws"] {
            XCTAssertThrowsError(try ConnectionProfile.cowchatCloud(urlString: url, apiKey: "csoc_key"), url) {
                XCTAssertEqual($0 as? ConnectionProfileError, .insecureCloudURL)
            }
            XCTAssertThrowsError(try SocialAPI(endpoint: URL(string: url)!), url)
        }
        let secure = try ConnectionProfile.cowchatCloud(urlString: "wss://chat.example/ws", apiKey: "csoc_key")
        XCTAssertEqual(ConnectionProfile.httpScheme(for: secure.endpointURL!), "https")

        let api = try SocialAPI(endpoint: URL(string: "ws://127.0.0.1:19231/ws")!, key: "csoc_key")
        XCTAssertEqual(try api.makeRequest(["social", "v1", "me"]).url?.absoluteString,
                       "http://127.0.0.1:19231/social/v1/me")
    }

    func testWhileOffEveryAddressIsJudgedAsInARelease() throws {
        for url in ["ws://127.0.0.1:19231/ws", "ws://localhost:19231/ws", "ws://[::1]:19231/ws"] {
            XCTAssertThrowsError(try ConnectionProfile.cowchatCloud(urlString: url, apiKey: "csoc_key"), url) {
                XCTAssertEqual($0 as? ConnectionProfileError, .insecureCloudURL)
            }
            XCTAssertThrowsError(try SocialAPI(endpoint: URL(string: url)!), url)
            XCTAssertFalse(ConnectionProfile.isAccountServerScheme("ws", host: URL(string: url)?.host))
            XCTAssertEqual(ConnectionProfile.httpScheme(for: URL(string: url)!), "https")
        }
        let profile = try ConnectionProfile.cowchatCloud(urlString: "WSS://Chat.Example:443/ws", apiKey: "csoc_key")
        XCTAssertEqual(profile.endpointURL?.absoluteString, "wss://chat.example/ws")
        let api = try SocialAPI(endpoint: profile.endpointURL!, key: "csoc_key")
        XCTAssertEqual(try api.makeRequest(["social", "v1", "me"]).url?.absoluteString,
                       "https://chat.example/social/v1/me")
        XCTAssertEqual(ConnectionProfile.local.localPort, 9229)
        XCTAssertNil(DebugLoopback.credentialStore)
    }

    func testWhileOnCredentialsGoToAPrivateFileInTheTestHome() throws {
        turnOn()
        let store = KeychainCowchatCredentialStore()
        try store.setCredential("secret", for: "cowchat-social-session-v1")
        XCTAssertEqual(try store.credential(for: "cowchat-social-session-v1"), "secret")

        let file = home.appendingPathComponent(".cowchat/debug-credentials.json")
        let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        XCTAssertEqual(saved, ["inc.cowboy.cowchat.credentials/cowchat-social-session-v1": "secret"])
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try store.setCredential(nil, for: "cowchat-social-session-v1")
        XCTAssertNil(try store.credential(for: "cowchat-social-session-v1"))
    }

    func testWhileOnTheLocalKeyIsReadFromTheTestHome() {
        turnOn()
        XCTAssertEqual(CowchatLocalAPIKey.defaultURL.path, home.appendingPathComponent(".cowchat/auth.key").path)
    }
}
#endif
