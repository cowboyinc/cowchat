#if DEBUG && os(macOS)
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

    func testATestHomeThatLeadsBackIntoTheRealHomeIsRefused() throws {
        let fake = home.appendingPathComponent("someone", isDirectory: true)
        let test = home.appendingPathComponent("test-home", isDirectory: true)
        let manager = FileManager.default
        for folder in [".cowchat", ".claude", ".codex"] {
            try manager.createDirectory(at: fake.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try manager.createDirectory(at: test, withIntermediateDirectories: true)
        let server = "ws://127.0.0.1:19231/ws"
        func check(_ homePath: String) -> Result<DebugLoopback.Settings, DebugLoopback.SettingsError>? {
            DebugLoopback.Settings.from(environment: environment(server: server, home: homePath), realHome: fake)
        }
        guard case .success? = check(test.path) else { return XCTFail("a plain test home should be allowed") }

        // The test home itself is a link to the real home, or sits inside its .codex.
        let linkedHome = home.appendingPathComponent("linked-home")
        try manager.createSymbolicLink(at: linkedHome, withDestinationURL: fake)
        XCTAssertEqual(check(linkedHome.path), .failure(.home(linkedHome.path)))
        let inside = fake.appendingPathComponent(".codex/test-home")
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertEqual(check(inside.path), .failure(.home(inside.path)))

        // One of its folders is a link into the real home's.
        for (folder, target) in [(".cowchat", ".cowchat"), (".claude", ".claude/plugins"), (".codex", ".codex")] {
            let linked = home.appendingPathComponent("linked-\(folder)", isDirectory: true)
            try manager.createDirectory(at: linked, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: linked.appendingPathComponent(folder),
                                           withDestinationURL: fake.appendingPathComponent(target))
            XCTAssertEqual(check(linked.path), .failure(.home(linked.path)), folder)
        }

        // A link elsewhere is fine.
        let elsewhere = home.appendingPathComponent("elsewhere", isDirectory: true)
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: test.appendingPathComponent(".cowchat"), withDestinationURL: elsewhere)
        guard case .success? = check(test.path) else { return XCTFail("a link outside the real home should be allowed") }
    }

    func testARealFolderThatIsALinkProtectsWhereItLeads() throws {
        let manager = FileManager.default
        let fake = home.appendingPathComponent("someone", isDirectory: true)
        let elsewhere = home.appendingPathComponent("dotfiles/cowchat", isDirectory: true)
        try manager.createDirectory(at: fake, withIntermediateDirectories: true)
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        // The person's ~/.cowchat is itself a link to a folder elsewhere.
        try manager.createSymbolicLink(at: fake.appendingPathComponent(".cowchat"), withDestinationURL: elsewhere)
        let server = "ws://127.0.0.1:19231/ws"
        func check(_ test: URL) -> Result<DebugLoopback.Settings, DebugLoopback.SettingsError>? {
            DebugLoopback.Settings.from(environment: environment(server: server, home: test.path), realHome: fake)
        }

        // A test home whose .cowchat leads to that same folder, or that sits inside it, is refused.
        let linked = home.appendingPathComponent("linked", isDirectory: true)
        try manager.createDirectory(at: linked, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: linked.appendingPathComponent(".cowchat"), withDestinationURL: elsewhere)
        XCTAssertEqual(check(linked), .failure(.home(linked.path)))
        let inside = elsewhere.appendingPathComponent("test-home", isDirectory: true)
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertEqual(check(inside), .failure(.home(inside.path)))

        // A test home of its own is still fine.
        let own = home.appendingPathComponent("own", isDirectory: true)
        try manager.createDirectory(at: own, withIntermediateDirectories: true)
        guard case .success? = check(own) else { return XCTFail("a test home of its own should be allowed") }
    }

    func testTheRunsSecretIsReadFromTheEnvironment() {
        var values = environment(server: "ws://127.0.0.1:19231/ws")
        values[DebugLoopback.oauthSecretKey] = "s3cret"
        guard case .success(let settings)? = DebugLoopback.Settings.from(environment: values, realHome: realHome) else {
            return XCTFail("settings should load")
        }
        XCTAssertEqual(settings.oauthSecret, "s3cret")
    }

    /// The person this app signs in as comes from the same settings that name the server's default person, and goes
    /// to the stand-in's page as its query, so apps on one server can sign in people on one domain and a personal
    /// account.
    func testThePersonToSignInAsIsReadFromTheEnvironment() {
        var values = environment(server: "ws://127.0.0.1:19231/ws")
        guard case .success(let none)? = DebugLoopback.Settings.from(environment: values, realHome: realHome) else {
            return XCTFail("settings should load")
        }
        XCTAssertEqual(none.person, [], "Without them the server's default person signs in")

        values[DebugLoopback.personKey] = "ryan:Ryan Chan"
        values[DebugLoopback.emailKey] = "ryan+work@cowboy.inc"
        values[DebugLoopback.emailVerifiedKey] = "true"
        values[DebugLoopback.hostedDomainKey] = "cowboy.inc"
        guard case .success(let work)? = DebugLoopback.Settings.from(environment: values, realHome: realHome) else {
            return XCTFail("settings should load")
        }
        XCTAssertEqual(work.person, [URLQueryItem(name: "login", value: "ryan"), URLQueryItem(name: "name", value: "Ryan Chan"),
                                     URLQueryItem(name: "email", value: "ryan+work@cowboy.inc"),
                                     URLQueryItem(name: "email_verified", value: "true"),
                                     URLQueryItem(name: "hd", value: "cowboy.inc")])

        DebugLoopback.current = work
        let page = URL(string: "http://127.0.0.1:19231/debug/oauth/authorize?client_id=cowchat-debug&scope=openid+email")!
        XCTAssertEqual(DebugLoopback.page(page).absoluteString,
                       "http://127.0.0.1:19231/debug/oauth/authorize?client_id=cowchat-debug&scope=openid+email"
                       + "&login=ryan&name=Ryan%20Chan&email=ryan%2Bwork@cowboy.inc&email_verified=true&hd=cowboy.inc")
        DebugLoopback.current = none
        XCTAssertEqual(DebugLoopback.page(page), page)

        for (key, value) in [(DebugLoopback.personKey, "ryan"), (DebugLoopback.personKey, ":Ryan"),
                             (DebugLoopback.emailVerifiedKey, "yes")] {
            var wrong = environment(server: "ws://127.0.0.1:19231/ws")
            wrong[key] = value
            XCTAssertEqual(DebugLoopback.Settings.from(environment: wrong, realHome: realHome), .failure(.person), value)
        }
    }

    func testOnlyTheServerGivenAtLaunchIsTheLaunchServer() {
        XCTAssertFalse(DebugLoopback.isLaunchServer(URL(string: "http://127.0.0.1:19231/debug/oauth/authorize")))
        turnOn()
        XCTAssertTrue(DebugLoopback.isLaunchServer(URL(string: "http://127.0.0.1:19231/debug/oauth/authorize")))
        XCTAssertFalse(DebugLoopback.isLaunchServer(URL(string: "http://127.0.0.1:19999/debug/oauth/authorize")))
        XCTAssertFalse(DebugLoopback.isLaunchServer(URL(string: "http://localhost:19231/debug/oauth/authorize")))
        XCTAssertFalse(DebugLoopback.isLaunchServer(nil))
    }

    func testTheDebugSignInFollowsLoopbackPagesOnly() {
        for page in ["http://127.0.0.1:19231/debug/oauth/authorize", "http://localhost:50123/cowchat/oauth?x=1",
                     "http://[::1]:19231/auth/social/google/callback"] {
            XCTAssertTrue(DebugLoopback.allowsSignInPage(URL(string: page)), page)
        }
        for page in ["https://127.0.0.1:19231/debug/oauth/authorize", "http://chat.example/debug/oauth/authorize",
                     "http://10.0.0.5:19231/auth/social/google/callback", "http://user@127.0.0.1:19231/x",
                     "https://accounts.google.com/o/oauth2/v2/auth"] {
            XCTAssertFalse(DebugLoopback.allowsSignInPage(URL(string: page)), page)
        }
        XCTAssertFalse(DebugLoopback.allowsSignInPage(nil))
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
        // The account server's scheme is exactly lowercase wss, as before; only the saved address is normalised.
        XCTAssertTrue(ConnectionProfile.isAccountServerScheme("wss", host: "chat.example"))
        XCTAssertFalse(ConnectionProfile.isAccountServerScheme("WSS", host: "chat.example"))
        XCTAssertFalse(ConnectionProfile.isAccountServerScheme("Wss", host: "chat.example"))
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
