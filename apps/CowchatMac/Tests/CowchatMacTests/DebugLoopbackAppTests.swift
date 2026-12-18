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

        // Signed out, Settings can point the store at another server. Its plain http page is never the stand-in's.
        let remote = store(endpoint: "wss://chat.example:19231/ws")
        XCTAssertFalse(remote.isProviderPage(URL(string: "http://chat.example:19231/debug/oauth/authorize")!,
                                             provider: "github"))
        XCTAssertTrue(remote.isProviderPage(github, provider: "github"))

        // Nor is a second server on this Mac chosen in Settings: only the one given at launch gets the secret.
        let other = store(endpoint: "ws://127.0.0.1:19999/ws")
        XCTAssertFalse(other.isProviderPage(URL(string: "http://127.0.0.1:19999/debug/oauth/authorize")!,
                                            provider: "github"))
        XCTAssertTrue(other.isProviderPage(standIn, provider: "github"))
    }

    func testCaptureArgumentsNeedTheTestHome() {
        let arguments = ["CowchatMac", "-debugScreen", "allMessages:mac-launch", "-debugNoActivate"]
        XCTAssertNil(DebugScreens.screen(in: arguments, loopbackIsOn: false))
        XCTAssertFalse(DebugScreens.isCapturing(arguments, loopbackIsOn: false))
        XCTAssertNil(DebugScreens.screen)
        XCTAssertFalse(DebugScreens.isCapturing)
        XCTAssertFalse(DebugScreens.keepsInBackground)
        XCTAssertNil(DebugScreens.settingsPageName)

        XCTAssertEqual(DebugScreens.screen(in: arguments, loopbackIsOn: true), "allMessages:mac-launch")
        XCTAssertTrue(DebugScreens.isCapturing(arguments, loopbackIsOn: true))
        XCTAssertFalse(DebugScreens.isCapturing(["CowchatMac"], loopbackIsOn: true))

        XCTAssertNil(DebugScreens.appearance(in: ["CowchatMac", "-debugAppearance", "light"], loopbackIsOn: false))
        XCTAssertEqual(DebugScreens.appearance(in: ["CowchatMac", "-debugAppearance", "light"], loopbackIsOn: true),
                       .aqua)
        XCTAssertEqual(DebugScreens.appearance(in: ["CowchatMac", "-debugAppearance", "dark"], loopbackIsOn: true),
                       .darkAqua)
        XCTAssertNil(DebugScreens.appearance(in: ["CowchatMac", "-debugAppearance", "sepia"], loopbackIsOn: true))
        XCTAssertNil(DebugScreens.appearance(in: ["CowchatMac"], loopbackIsOn: true))
    }

    func testTheDebugSignInFollowsNoRedirectOffLoopback() {
        let redirects = DebugLoopback.LoopbackRedirects()
        let task = URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:1/")!)
        let response = HTTPURLResponse(url: URL(string: "http://127.0.0.1:19231/debug/oauth/authorize")!,
                                       statusCode: 303, httpVersion: nil, headerFields: nil)!
        func follow(_ destination: String) -> URLRequest? {
            var request = URLRequest(url: URL(string: destination)!)
            request.setValue("s3cret", forHTTPHeaderField: DebugLoopback.oauthSecretHeader)
            var followed: URLRequest?
            redirects.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                                 newRequest: request) { followed = $0 }
            return followed
        }
        let callback = follow("http://127.0.0.1:19231/auth/social/github/callback?state=s&code=c")
        XCTAssertNotNil(callback)
        XCTAssertNil(callback?.value(forHTTPHeaderField: DebugLoopback.oauthSecretHeader))
        XCTAssertNil(follow("http://attacker.example/steal"))
        XCTAssertNil(follow("https://github.com/login/oauth/authorize"))
    }

    @MainActor
    func testWhileOnNothingRealIsLaunched() async throws {
        XCTAssertNotNil(WorkspaceStore.localServerSupervisor(devFallbackServerPaths: []))
        let folders = ["CLAUDE_CONFIG_DIR": "/Users/someone/.claude", "CODEX_HOME": "/Users/someone/.codex"]
        XCTAssertEqual(SystemAgentHookInstaller.childEnvironment(folders), folders)

        turnOn()
        XCTAssertNil(WorkspaceStore.localServerSupervisor(devFallbackServerPaths: ["/opt/homebrew/bin/cowchat-server"]))
        let environment = SystemAgentHookInstaller.childEnvironment(
            ["CLAUDE_CONFIG_DIR": "/Users/someone/.claude", "CODEX_HOME": "/Users/someone/.codex",
             "COWCHAT_HOME": "/Users/someone/.cowchat", "HOME": home.path, "PATH": "/usr/bin"])
        XCTAssertEqual(environment, ["HOME": home.path, "PATH": "/usr/bin"])

        // A system folder that holds `claude` is not searched; only the test home's own helpers count.
        let system = home.appendingPathComponent("system-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        let claude = system.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 0\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        let installer = SystemAgentHookInstaller(home: home, systemSearchDirectories: [system])
        let notInstalled = await installer.state(of: .claudeCode)
        XCTAssertEqual(notInstalled, .notInstalled)
        let local = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: claude, to: local.appendingPathComponent("claude"))
        let found = await installer.state(of: .claudeCode)
        XCTAssertEqual(found, .notConnected)
    }

    func testTheAppsSettingsAreInTheTestHomeOnlyWhileOn() throws {
        XCTAssertTrue(AppDefaults.store(for: nil) === UserDefaults.standard)
        let settings = DebugLoopback.Settings(accountEndpoint: URL(string: "ws://127.0.0.1:19231/ws")!,
                                              localPort: 19232, home: home)
        let defaults = AppDefaults.store(for: settings)
        XCTAssertFalse(defaults === UserDefaults.standard)
        let key = "CowchatMac.debugLoopbackTest.\(UUID().uuidString)"
        defaults.set("here", forKey: key)
        XCTAssertTrue(defaults.synchronize())
        let file = home.appendingPathComponent(".cowchat/debug-settings.plist")
        let saved = try XCTUnwrap(NSDictionary(contentsOf: file))
        XCTAssertEqual(saved[key] as? String, "here")
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
        defaults.removePersistentDomain(forName: file.deletingPathExtension().path)
    }

    func testTheHooksKeyFileTakesALoopbackAddressOnlyWhileOn() throws {
        let file = HostedAgentCredentialFile(directory: home)
        let loopback = URL(string: "ws://127.0.0.1:19231/ws")!
        XCTAssertThrowsError(try file.save(apiKey: "csoc_key", endpoint: loopback, accountID: "a", agentID: "b"))
        // As before, only a lowercase wss address is taken.
        XCTAssertThrowsError(try file.save(apiKey: "csoc_key", endpoint: URL(string: "WSS://chat.example/ws")!,
                                           accountID: "a", agentID: "b"))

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

    /// `-debugScreen inbox:<room>` picks the newest message from the room, whatever the list's order, and only when
    /// the room has none, the open invitation to it. An answered invitation is never picked.
    func testTheInboxScreenPicksTheRoomsNewestMessageOrItsOpenInvitation() {
        let arguments = ["CowchatMac", "-debugScreen", "inbox:mac-launch"]
        XCTAssertEqual(DebugScreens.screen(in: arguments, loopbackIsOn: true), "inbox:mac-launch")
        XCTAssertNil(DebugScreens.screen(in: arguments, loopbackIsOn: false))

        func item(_ id: String, _ room: String, minutesAgo: Double, invitation: Bool = false,
                  open: Bool = false) -> InboxItem {
            InboxItem(id: id, sender: .person("Ryan Chan"), roomID: "\(room)-id", roomName: room, server: .accountGlobal,
                      at: Date(timeIntervalSince1970: 1_800_000_000 - minutesAgo * 60), message: "",
                      invitationID: invitation ? id : nil, isOpen: open)
        }
        let items = [
            item("invitation.open", "pricing-page", minutesAgo: 16, invitation: true, open: true),
            item("invitation.answered", "standup", minutesAgo: 30, invitation: true),
            item("invitation.launch", "mac-launch", minutesAgo: 1, invitation: true, open: true),
            item("message.older", "mac-launch", minutesAgo: 41),
            item("message.newest", "mac-launch", minutesAgo: 6),
            item("message.other", "inbox-badges", minutesAgo: 2),
        ]
        XCTAssertEqual(DebugScreens.inboxItem(inRoom: "mac-launch", among: items)?.id, "message.newest",
                       "A message before the room's open invitation, and the newest, not the first listed")
        XCTAssertEqual(DebugScreens.inboxItem(inRoom: "pricing-page", among: items)?.id, "invitation.open")
        XCTAssertEqual(DebugScreens.inboxItem(inRoom: "mac-launch", among: items, invitationOnly: true)?.id,
                       "invitation.launch")
        XCTAssertNil(DebugScreens.inboxItem(inRoom: "standup", among: items), "An answered invitation isn't picked")
        XCTAssertNil(DebugScreens.inboxItem(inRoom: "nowhere", among: items))
    }

    func testFeedScenesRecreateTheirOwnSelectionOnEveryLaunch() {
        let sessions = (0..<30).map { index in
            LiveSession(id: "id-\(index)", harness: .codex, folder: index < 3 ? "billing" : "cowchat",
                        branch: "chad/fix-\(index)", startedAt: .distantPast)
        }
        let ended = SocialRoom(roomId: "old", name: "mail-drafts", ownerId: "me", kind: "session",
                               session: .init(agentId: "expired", harness: "codex", folder: "cowchat",
                                              branch: "mail-drafts", startedAt: "", endedAt: "2026-12-14T04:00:00Z"))
        XCTAssertEqual(DebugScreens.FeedScene.allCases.filter(\.pending), [.joinNone, .joinMany, .joinError])
        XCTAssertEqual(DebugScreens.FeedScene.allCases.count, 24)
        let choosing = DebugScreens.FeedScene.allCases.filter { $0.wakeChoice != nil }
        XCTAssertEqual(choosing.map { "\($0.rawValue):\($0.room)" },
                       ["wake-mentions:inbox-badges", "wake-roundup:inbox-badges", "wake-all:inbox-badges",
                        "wake-error:inbox-badges", "wake-team-error:team", "wake-team-partial:team",
                        "wake-paused-pick:changelog", "wake-sidebar-error:inbox-badges", "wake-longest:mac-launch"])
        XCTAssertEqual(choosing.map(\.wakeChoice), [.mentions, .roundup(.thirty), .all] + Array(repeating: .roundup(.thirty), count: 6))
        XCTAssertEqual(DebugScreens.FeedScene.codex.room, "fix-reconnect")
        XCTAssertEqual(DebugScreens.FeedScene.paused.room, "changelog")
        XCTAssertEqual(DebugScreens.FeedScene.orca.room, "tokens-sync", "The session whose record names Orca")
        XCTAssertTrue(DebugScreens.FeedScene.orca.showsPeople)
        XCTAssertFalse(DebugScreens.FeedScene.header.showsPeople)
        var selection = SessionSelection()
        for _ in 0..<2 {
            for scene in DebugScreens.FeedScene.allCases {
                let args = ["CowchatMac", "-debugScreen", "\(scene.rawValue):\(scene.room)"]
                XCTAssertNil(DebugScreens.screen(in: args, loopbackIsOn: false))
                let live = scene == .joinNone ? [] : sessions
                scene.prepare(&selection, sessions: live, names: [:], rooms: [ended])
                switch scene {
                case .joinError, .error:
                    XCTAssertTrue(scene.hasEndedPick(selection, among: live))
                    selection.reconcile(live: Set(live.map(\.id)))
                    XCTAssertEqual(selection.endedMessage, "mail-drafts ended.")
                    XCTAssertEqual(selection.ids.count, 3)
                case .filtered:
                    XCTAssertEqual(selection.rows(live, names: [:]).count, 3)
                    XCTAssertEqual(selection.ids.count, 4)
                case .many, .joinMany:
                    XCTAssertEqual(selection.ids, ["id-0", "id-2", "id-4"])
                    XCTAssertEqual(selection.query, "")
                default:
                    XCTAssertTrue(selection.ids.isEmpty)
                    XCTAssertNil(selection.endedMessage)
                }
            }
        }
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
