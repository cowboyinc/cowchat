#if DEBUG
import Foundation
import XCTest
@testable import CowchatMac
@testable import CowchatKit

private final class MemoryCredentials: CowchatCredentialStore {
    func credential(for account: String) throws -> String? { nil }
    func setCredential(_ credential: String?, for account: String) throws {}
}

/// The app's side of the debug-only allowance for servers on this Mac (`DebugLoopback`): sign-in takes the server's
/// own loopback stand-in for GitHub only while it is on, and the hooks' key file takes a loopback `ws://` address only
/// then. While it is off, both judge as a release build does.
final class DebugLoopbackAppTests: XCTestCase {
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

    private func turnOn() {
        DebugLoopback.current = DebugLoopback.Settings(accountEndpoint: URL(string: "ws://127.0.0.1:19231/ws")!,
                                                       localPort: 19232, home: home)
    }

    @MainActor
    private func store(endpoint: String) -> SocialStore {
        SocialStore(endpoint: URL(string: endpoint)!, credentials: MemoryCredentials(),
                    hostedCredentialFile: HostedAgentCredentialFile(directory: home))
    }

    @MainActor
    func testSignInTakesTheLoopbackStandInOnlyWhileOn() {
        let standIn = URL(string: "http://127.0.0.1:19231/debug/oauth/authorize?client_id=cowchat-debug")!
        let github = URL(string: "https://github.com/login/oauth/authorize?client_id=x")!

        let release = store(endpoint: "wss://chat.example/ws")
        XCTAssertTrue(release.isProviderPage(github, provider: "github"))
        XCTAssertFalse(release.isProviderPage(standIn, provider: "github"))
        XCTAssertFalse(release.isProviderPage(URL(string: "http://github.com/login/oauth/authorize")!, provider: "github"))
        XCTAssertFalse(release.isProviderPage(github, provider: "google"))

        turnOn()
        let loopback = store(endpoint: "ws://127.0.0.1:19231/ws")
        XCTAssertTrue(loopback.isProviderPage(standIn, provider: "github"))
        XCTAssertTrue(loopback.isProviderPage(github, provider: "github"))
        XCTAssertFalse(loopback.isProviderPage(standIn, provider: "google"))
        XCTAssertFalse(loopback.isProviderPage(URL(string: "http://127.0.0.1:19999/debug/oauth/authorize")!,
                                               provider: "github"))
        XCTAssertFalse(loopback.isProviderPage(URL(string: "http://10.0.0.5:19231/debug/oauth/authorize")!,
                                               provider: "github"))
        XCTAssertFalse(loopback.isProviderPage(URL(string: "http://127.0.0.1:19231/elsewhere")!, provider: "github"))
    }

    func testTheHooksKeyFileTakesALoopbackAddressOnlyWhileOn() throws {
        let file = HostedAgentCredentialFile(directory: home)
        let loopback = URL(string: "ws://127.0.0.1:19231/ws")!
        XCTAssertThrowsError(try file.save(apiKey: "csoc_key", endpoint: loopback, accountID: "a", agentID: "b"))

        turnOn()
        try file.save(apiKey: "csoc_key", endpoint: loopback, accountID: "a", agentID: "b")
        XCTAssertEqual(try file.load()?.url, loopback.absoluteString)
        XCTAssertThrowsError(try file.save(apiKey: "csoc_key", endpoint: URL(string: "ws://10.0.0.5:19231/ws")!,
                                           accountID: "a", agentID: "b"))
    }

    func testTheHooksHomeIsTheTestHomeOnlyWhileOn() {
        XCTAssertEqual(SystemAgentHookInstaller.defaultHome, FileManager.default.homeDirectoryForCurrentUser)
        turnOn()
        XCTAssertEqual(SystemAgentHookInstaller.defaultHome, home)
    }

    func testScreenArgumentsAreRead() {
        let arguments = ["CowchatMac", "-debugScreen", "settings:agents", "-debugWindowSize", "900x740"]
        XCTAssertEqual(DebugScreens.value(after: "-debugScreen", in: arguments), "settings:agents")
        XCTAssertEqual(DebugScreens.windowSize(DebugScreens.value(after: "-debugWindowSize", in: arguments)),
                       CGSize(width: 900, height: 740))
        XCTAssertNil(DebugScreens.value(after: "-debugNoActivate", in: arguments))
        XCTAssertNil(DebugScreens.windowSize("wide"))
        XCTAssertNil(DebugScreens.windowSize("0x740"))
    }
}
#endif
