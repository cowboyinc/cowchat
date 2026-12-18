import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

private final class SocialMemoryCredentials: CowchatCredentialStore {
    var value: String?
    func credential(for account: String) throws -> String? { value }
    func setCredential(_ credential: String?, for account: String) throws { value = credential }
}
private final class SocialFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, String))!
    static var contentType = "application/json"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw CancellationError() }
            let (status, body) = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": Self.contentType])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class SocialTests: XCTestCase {
    func testFriendInvitationRoutesRejectSpoofedAndMalformedLinks() throws {
        let production = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "cowchat://friend/Chad-DePue")!))
        XCTAssertEqual(production.slug, "Chad-DePue")
        XCTAssertTrue(production.matches(URL(string: ConnectionProfile.defaultGlobalURLString)!))
        XCTAssertEqual(FriendInvitationRoute.parse(URL(string: "https://chat.cowchat.cowboy.inc/friends/Chad-DePue")!), production)
        for value in ["cowchat://friend/a", "cowchat://friend/Chad/extra", "cowchat://friend/Chad#fragment", "cowchat://friend/Chad?token=secret", "cowchat://friend/Chad?server=wss://one/ws&server=wss://two/ws", "cowchat://user@friend/Chad", "cowchat://friend:443/Chad", "cowchat://friend/Chad?server=http://evil.test/ws", "https://user@chat.cowchat.cowboy.inc/friends/Chad", "https://chat.cowchat.cowboy.inc/friends/Chad?foo=bar", "https://chat.cowchat.cowboy.inc/friends/Chad/", "http://chat.cowchat.cowboy.inc/friends/Chad", "cowchat://friend/Chad%2FDePue"] {
            XCTAssertNil(FriendInvitationRoute.parse(try XCTUnwrap(URL(string: value))), value)
        }
        let foreign = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "https://evil.test/friends/Chad")!))
        XCTAssertFalse(foreign.matches(production.endpoint))
        let custom = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "cowchat://friend/Chad?server=wss%3A%2F%2Fcustom.test%3A9443%2Fws")!))
        XCTAssertTrue(custom.matches(URL(string: "wss://custom.test:9443/ws")!))
        XCTAssertFalse(custom.matches(URL(string: "wss://custom.test/ws")!))
    }

    @MainActor
    func testWizardAvailabilityLinksAndExplicitFriendRequestAreSessionFenced() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let store = fixture.store()
        await store.loadSetup()
        XCTAssertTrue(store.handleAvailabilitySupported)
        let available = try await store.checkHandle("Chad-DePue")
        XCTAssertTrue(available.available)
        await store.loadFriendLink()
        let link = try XCTUnwrap(store.friendLink)
        XCTAssertEqual(link.url.absoluteString, "https://fixture.example/friends/chad")
        let invitation = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "https://fixture.example/friends/Friend")!))
        let preview = try await store.previewFriend(invitation)
        XCTAssertEqual(preview.account.id, "friend")
        let snapshot = FriendInvitationConfirmationSnapshot(invitation: invitation, scopeID: try XCTUnwrap(store.savedSession?.scopeId), preview: preview)
        XCTAssertTrue(snapshot.matches(invitation: invitation, scopeID: store.savedSession?.scopeId))
        let replacement = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "https://fixture.example/friends/Another")!))
        XCTAssertFalse(snapshot.matches(invitation: replacement, scopeID: store.savedSession?.scopeId))
        XCTAssertFalse(snapshot.matches(invitation: invitation, scopeID: "new-account-session"))
        let stale = FriendInvitationConfirmationSnapshot(invitation: invitation, scopeID: "old-account-session", preview: preview)
        let staleSent = await store.requestFriend(confirmation: stale)
        XCTAssertFalse(staleSent)
        XCTAssertEqual(fixture.friendPosts, 0)
        let foreign = try XCTUnwrap(FriendInvitationRoute.parse(URL(string: "https://foreign.test/friends/Friend")!))
        do { _ = try await store.previewFriend(foreign); XCTFail("Foreign endpoint was accepted") } catch {}
        let foreignSent = await store.requestFriend(invitation: foreign)
        XCTAssertFalse(foreignSent)
        XCTAssertEqual(fixture.friendPosts, 0)
        let sent = await store.requestFriend(confirmation: snapshot)
        XCTAssertTrue(sent)
        XCTAssertEqual(fixture.friendPosts, 1)
        let received = expectation(description: "Availability started")
        let release = DispatchSemaphore(value: 0)
        fixture.beforeAvailability = { received.fulfill(); _ = release.wait(timeout: .now() + 3) }
        let check = Task { try await store.checkHandle("Another") }
        await fulfillment(of: [received], timeout: 2)
        store.cancelSignIn()
        release.signal()
        do { _ = try await check.value; XCTFail("Stale session response accepted") } catch {}
        XCTAssertNil(store.friendLink)
        fixture.beforeAvailability = nil
        await store.loadFriendLink()
        try render(FriendInvitationConfirmation(social: store, invitation: invitation, onDismiss: {}), name: "mac-wizard-friend-confirmation")
    }

    @MainActor
    func testFriendLinkFailureSurvivesBackgroundRefreshAndCanRetry() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let store = fixture.store()
        await store.loadSetup()
        fixture.failLink = true
        await store.loadFriendLink()
        let failure = try XCTUnwrap(store.friendLinkFailure)
        XCTAssertNil(store.friendLink)
        await store.refresh()
        XCTAssertEqual(store.friendLinkFailure, failure)
        fixture.failLink = false
        await store.loadFriendLink()
        XCTAssertNotNil(store.friendLink)
        XCTAssertNil(store.friendLinkFailure)
    }

    @MainActor
    func testSetupRecoveryProfilePersistenceAndExplicitCredential() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let store = fixture.store()
        await store.loadSetup()
        XCTAssertTrue(store.setupLoaded)
        XCTAssertNil(store.setup)
        XCTAssertTrue(store.setupSupported)
        fixture.loseNextSetupReply = true
        let lost = await store.establishSetup(displayName: "Chad DePue")
        XCTAssertFalse(lost)
        XCTAssertNil(store.setup)
        await store.loadSetup()
        XCTAssertEqual(store.setup?.agentId, "starter-agent")
        XCTAssertEqual(store.setup?.agentName, "Chad_DePue_bot")
        XCTAssertEqual(store.account?.displayName, "Chad DePue")
        XCTAssertEqual(store.savedSession?.account, store.account)
        let restored = fixture.store()
        XCTAssertEqual(restored.account?.displayName, "Chad DePue")
        await restored.loadSetup()
        XCTAssertEqual(restored.setup?.agentId, store.setup?.agentId)
        XCTAssertEqual(fixture.setupPosts, 1)
        XCTAssertEqual(fixture.credentialPosts, 0)
        await store.connectAgent("starter-agent", warned: store.hooksKeyChange(connecting: "starter-agent"))
        XCTAssertEqual(store.issuedAgent?.apiKey, "csoc_agent_fixture")
        XCTAssertEqual(fixture.credentialPosts, 1)
        let savedBot = try Data(contentsOf: fixture.credentialDirectory.appendingPathComponent("hosted-bot.json"))
        let botValues = try JSONSerialization.jsonObject(with: savedBot) as! [String: String]
        XCTAssertEqual(botValues["url"], "wss://fixture.example/ws")
        try render(CowchatSetupWizard(social: restored, initialStep: .name, name: "Chad DePue", onLocal: {}, onOpenStarter: { _ in false }), name: "mac-wizard-name")
        try render(CowchatSetupWizard(social: restored, initialStep: .agents, onLocal: {}, onOpenStarter: { _ in false }), name: "mac-wizard-agents")
        try render(CowchatSetupWizard(social: restored, initialStep: .ready, onLocal: {}, onOpenStarter: { _ in false }), name: "mac-wizard-ready")
    }

    @MainActor
    func testSetupLoadsDuringColdStartRefresh() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let store = fixture.store()
        let received = expectation(description: "Cold refresh capability request")
        let release = DispatchSemaphore(value: 0)
        fixture.beforeFirstCapabilitiesReply = { received.fulfill(); _ = release.wait(timeout: .now() + 3) }
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [received], timeout: 2)
        let load = Task { await store.loadSetup() }
        try await Task.sleep(nanoseconds: 10_000_000)
        release.signal()
        await refresh.value
        await load.value
        XCTAssertTrue(store.setupSupported)
        XCTAssertTrue(store.setupLoaded)
        XCTAssertNil(store.setup)
    }

    @MainActor
    func testSetupUnsupportedHasNoProvisioningFallbackAndCancellationDiscardsReply() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        fixture.supported = false
        let store = fixture.store()
        await store.loadSetup()
        XCTAssertFalse(store.setupSupported)
        let created = await store.establishSetup(displayName: "Chad")
        XCTAssertFalse(created)
        XCTAssertEqual(fixture.setupPosts, 0)
        fixture.supported = true
        await store.loadSetup()
        let received = expectation(description: "Setup request started")
        let release = DispatchSemaphore(value: 0)
        fixture.beforeSetupReply = { received.fulfill(); _ = release.wait(timeout: .now() + 3) }
        let pending = Task { await store.establishSetup(displayName: "Chad DePue") }
        await fulfillment(of: [received], timeout: 2)
        store.cancelSignIn()
        release.signal()
        let late = await pending.value
        XCTAssertFalse(late)
        XCTAssertNil(store.setup)
        XCTAssertFalse(store.setupLoaded)
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.issuedAgent)
        fixture.beforeSetupReply = nil
        await store.loadSetup()
        let next = await store.establishSetup(displayName: "Chad DePue")
        XCTAssertTrue(next)
        fixture.supported = false
        let unsupported = fixture.store()
        await unsupported.loadSetup()
        try render(CowchatSetupWizard(social: unsupported, onLocal: {}, onOpenStarter: { _ in false }), name: "mac-wizard-unsupported")
        let signedOut = SocialStore(endpoint: fixture.endpoint, credentials: SocialMemoryCredentials(), session: fixture.session, hostedCredentialFile: .temporary())
        await signedOut.refresh()
        try render(CowchatSetupWizard(social: signedOut, onLocal: {}, onOpenStarter: { _ in false }), name: "mac-wizard-welcome")
    }

    @MainActor
    func testCancellingALinkKeepsTheSetup() async throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        fixture.established = true
        let store = fixture.store()
        await store.loadSetup()
        XCTAssertEqual(store.setup?.agentId, "starter-agent")
        store.cancelLink()
        XCTAssertEqual(store.setup?.agentId, "starter-agent")
        XCTAssertTrue(store.setupLoaded)
        store.cancelSignIn()
        XCTAssertNil(store.setup)
        XCTAssertFalse(store.setupLoaded)
    }

    private final class SetupFixture {
        let endpoint = URL(string: "wss://fixture.example/ws")!
        let credentialDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let credentials = SocialMemoryCredentials()
        let session: URLSession
        var established = false
        var friendPosts = 0
        var failLink = false
        var beforeAvailability: (() -> Void)?
        var supported = true
        var setupPosts = 0
        var credentialPosts = 0
        var loseNextSetupReply = false
        var beforeSetupReply: (() -> Void)?
        var beforeFirstCapabilitiesReply: (() -> Void)?
        var capabilityReads = 0
        let agent = #"{"id":"starter-agent","owner_id":"me","name":"Chad_DePue_bot","discoverable":false}"#
        var setupJSON: String {
            established ? "{\"setup\":{\"agent_id\":\"starter-agent\",\"agent_name\":\"Chad_DePue_bot\",\"agent\":\(agent),\"bot_admitted\":true}}" : "{\"setup\":null}"
        }
        init() throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SocialFixtureProtocol.self]
            session = URLSession(configuration: config)
            let account = SocialAccount(id: "me", handle: "chad", displayName: "Chad")
            credentials.value = try JSONEncoder().encode(SocialSession(endpoint: endpoint, deviceKey: "csoc_setup_fixture", account: account)).base64EncodedString()
            SocialFixtureProtocol.handler = { request in
                switch request.url!.lastPathComponent {
                case "capabilities":
                    self.capabilityReads += 1
                    if self.capabilityReads == 1 { self.beforeFirstCapabilitiesReply?() }
                    return (200, self.supported ? #"{"providers":["google"],"setup_version":1,"handle_availability":true,"setup_handle":true,"friend_links":true}"# : #"{"providers":["google"]}"#)
                case "availability":
                    self.beforeAvailability?()
                    return (200, #"{"handle":"Chad-DePue","available":true,"valid":true}"#)
                case "friend-link":
                    if self.failLink { throw URLError(.networkConnectionLost) }
                    return (200, #"{"slug":"chad","url":"https://fixture.example/friends/chad"}"#)
                case "Friend": return (200, #"{"account":{"id":"friend","handle":"Friend","display_name":"Your Friend"},"relationship":"none"}"#)
                case "request":
                    self.friendPosts += 1
                    return (200, #"{"request":{"id":"request","from":{"id":"me","handle":"chad","display_name":"Chad"},"to":{"id":"friend","handle":"Friend","display_name":"Your Friend"},"status":"pending"}}"#)
                case "setup":
                    if request.httpMethod == "POST" {
                        XCTAssertEqual(try SocialTests.body(request)["display_name"] as? String, "Chad DePue")
                        self.setupPosts += 1
                        self.established = true
                        self.beforeSetupReply?()
                        if self.loseNextSetupReply { self.loseNextSetupReply = false; throw URLError(.networkConnectionLost) }
                    }
                    return (200, self.setupJSON)
                case "credentials":
                    XCTAssertEqual(request.url!.path, "/social/v1/agents/starter-agent/credentials")
                    self.credentialPosts += 1
                    return (200, "{\"agent\":\(self.agent),\"api_key\":\"csoc_agent_fixture\"}")
                case "me": return (200, "{\"account\":{\"id\":\"me\",\"handle\":\"chad\",\"display_name\":\"\(self.established ? "Chad DePue" : "Chad")\"},\"identities\":[]}")
                default:
                    let path = request.url!.lastPathComponent
                    let key = path == "friend-requests" ? "requests" : path == "room-invitations" ? "invitations" : path
                    return (200, "{\"\(key)\":[]}")
                }
            }
        }
        @MainActor func store() -> SocialStore { SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: HostedAgentCredentialFile(directory: credentialDirectory)) }
        func close() { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil; try? FileManager.default.removeItem(at: credentialDirectory) }
    }

    @MainActor
    func testRoomCreationSupportsSoloAndFriendInvitesAndPreservesFailures() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
        let credentials = SocialMemoryCredentials()
        let endpoint = URL(string: "wss://fixture.example/ws")!
        let account = SocialAccount(id: "me", handle: "chad", displayName: "Chad")
        credentials.value = try JSONEncoder().encode(SocialSession(endpoint: endpoint, deviceKey: "csoc_fixture", account: account)).base64EncodedString()
        var postCount = 0
        var roomList: [[String: String]] = []
        SocialFixtureProtocol.handler = { request in
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.path, "/social/v1/rooms")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-cowchat-key"), "csoc_fixture")
                let body = try Self.body(request)
                postCount += 1
                if postCount == 3 { return (500, #"{"error":"Room creation unavailable"}"#) }
                if postCount == 1 {
                    XCTAssertNil(body["friend_id"])
                    XCTAssertEqual(body["name"] as? String, "Solo room")
                    XCTAssertEqual(body["agent_ids"] as? [String], ["mine"])
                    XCTAssertEqual(body["proposed_agent_ids"] as? [String], [])
                } else {
                    XCTAssertEqual(body["friend_id"] as? String, "friend")
                    XCTAssertEqual(body["proposed_agent_ids"] as? [String], ["theirs"])
                }
                let id = "room-\(postCount)"
                roomList.append(["room_id": id, "name": body["name"] as! String, "owner_id": "me"])
                let invitation = postCount == 1 ? "null" : "{\"id\":\"invite\"}"
                return (200, "{\"room_id\":\"\(id)\",\"invitation\":\(invitation)}")
            }
            switch request.url!.lastPathComponent {
            case "capabilities": return (200, #"{"providers":["google"]}"#)
            case "me": return (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad"},"identities":[]}"#)
            case "friends": return (200, #"{"friends":[{"account":{"id":"friend","handle":"renzo","display_name":"Renzo"},"agents":[]}] }"#)
            case "friend-requests": return (200, #"{"requests":[]}"#)
            case "agents": return (200, #"{"agents":[]}"#)
            case "room-invitations": return (200, #"{"invitations":[]}"#)
            case "rooms": return (200, String(data: try JSONSerialization.data(withJSONObject: ["rooms": roomList]), encoding: .utf8)!)
            default: throw CowchatConnectionError.invalidResponse
            }
        }
        let store = SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: .temporary())
        await store.refresh()
        var changes = 0
        store.onRoomsChanged = { changes += 1 }
        var draft = SocialRoomDraft(name: "  Solo room  ", agentIDs: ["mine"])
        let soloCreated = await store.createRoom(draft)
        XCTAssertEqual(soloCreated?.roomID, "room-1")
        XCTAssertEqual(store.rooms.first?.id, "room-1")
        draft.name = "Shared room"
        draft.friendID = "friend"
        draft.proposedAgentIDs = ["theirs"]
        let sharedCreated = await store.createRoom(draft)
        XCTAssertEqual(sharedCreated?.roomID, "room-2")
        XCTAssertEqual(store.rooms.count, 2)
        let failed = await store.createRoom(draft)
        XCTAssertNil(failed)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(store.rooms.count, 2)
        XCTAssertTrue(store.errorMessage?.contains("Room creation unavailable") == true)
    }

    @MainActor
    func testNativeNotificationSettingsRendering() throws {
        let suite = "CowchatNotificationSettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = SocialNotifications(defaults: defaults)
        try render(VStack(alignment: .leading, spacing: 24) {
            Text("Notifications").gallopText(.h3)
            SocialNotificationSettings(notifications: notifications)
            Spacer()
        }.padding(28).background(SemanticColor.surface600), name: "mac-notification-settings")
    }

    @MainActor
    func testAppMonitoringPublishesAcceptedRequestsWithoutOpeningFriendsAndStops() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
        let credentials = SocialMemoryCredentials()
        let endpoint = URL(string: "wss://fixture.example/ws")!
        let account = SocialAccount(id: "me", handle: "chad", displayName: "Chad")
        credentials.value = try JSONEncoder().encode(SocialSession(endpoint: endpoint, deviceKey: "csoc_fixture", account: account)).base64EncodedString()
        SocialFixtureProtocol.handler = { request in
            let body: String
            switch request.url!.lastPathComponent {
            case "capabilities": body = #"{"providers":["google"]}"#
            case "me": body = #"{"account":{"id":"me","handle":"chad","display_name":"Chad"},"identities":[]}"#
            case "friends": body = #"{"friends":[]}"#
            case "friend-requests": body = #"{"requests":[{"id":"accepted","from":{"id":"me","handle":"chad","display_name":"Chad"},"to":{"id":"peer","handle":"renzo","display_name":"Renzo"},"status":"accepted"}]}"#
            case "agents": body = #"{"agents":[]}"#
            case "room-invitations": body = #"{"invitations":[]}"#
            case "rooms": body = #"{"rooms":[]}"#
            default: throw CowchatConnectionError.invalidResponse
            }
            return (200, body)
        }
        let store = SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: .temporary())
        let polled = expectation(description: "App lifetime polling emits complete snapshots")
        var snapshots = 0
        store.onSnapshot = { snapshot in
            snapshots += 1
            XCTAssertEqual(snapshot.requests.first?.status, "accepted")
            XCTAssertEqual(snapshot.session.account.id, "me")
            if snapshots == 2 { polled.fulfill() }
        }
        store.startMonitoring(interval: .milliseconds(10))
        store.startMonitoring(interval: .milliseconds(10))
        await fulfillment(of: [polled], timeout: 2)
        store.stopMonitoring()
        let stoppedAt = snapshots
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(snapshots, stoppedAt)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertNil(store.errorMessage)
        let resumed = expectation(description: "Polling can restart after cancellation")
        store.onSnapshot = { _ in resumed.fulfill(); store.stopMonitoring() }
        store.startMonitoring(interval: .milliseconds(10))
        await fulfillment(of: [resumed], timeout: 2)
    }

    @MainActor
    func testOlderServerWebsiteFallbackShowsUpdateRequiredAndRecovers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            SocialFixtureProtocol.handler = nil
            SocialFixtureProtocol.contentType = "application/json"
        }
        let store = SocialStore(endpoint: URL(string: "wss://fixture.example/ws")!, credentials: SocialMemoryCredentials(), session: session, hostedCredentialFile: .temporary())
        SocialFixtureProtocol.contentType = "text/html; charset=utf-8"
        for status in [200, 404] {
            SocialFixtureProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/social/v1/capabilities")
                return (status, "<!doctype html><html><title>Cowchat | AI Agent Coordination</title></html>")
            }
            await store.refresh()
            XCTAssertTrue(store.serverNeedsUpdate)
            XCTAssertFalse(store.signInSupported)
            XCTAssertNil(store.errorMessage)
        }
        SocialFixtureProtocol.contentType = "application/json"
        SocialFixtureProtocol.handler = { _ in (200, #"{"providers":[]}"#) }
        await store.refresh()
        XCTAssertFalse(store.serverNeedsUpdate)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.signInSupported)

        SocialFixtureProtocol.handler = { _ in (200, #"{"providers":["github"]}"#) }
        await store.refresh()
        XCTAssertFalse(store.signInSupported, "GitHub is no sign-in of the app's")

        SocialFixtureProtocol.handler = { _ in (200, #"{"providers":["google"]}"#) }
        await store.refresh()
        XCTAssertFalse(store.serverNeedsUpdate)
        XCTAssertTrue(store.signInSupported)

        SocialFixtureProtocol.handler = { _ in (500, #"{"error":"Temporarily unavailable"}"#) }
        await store.refresh()
        XCTAssertFalse(store.serverNeedsUpdate)
        XCTAssertTrue(store.errorMessage?.contains("Temporarily unavailable") == true)

        SocialFixtureProtocol.contentType = "text/html"
        SocialFixtureProtocol.handler = { _ in (200, "<!doctype html><html>Cowchat</html>") }
        await store.refresh()
        try render(FriendsPage(social: store, sessions: [], addToSession: { _, _ in true }, signIn: {}), name: "mac-friends-server-update")
    }

    func testCopiedHandleCanBePastedIntoFriendRequest() {
        XCTAssertEqual(SocialAPI.normalizedHandle(" @renzo "), "renzo")
        XCTAssertEqual(SocialAPI.normalizedHandle("renzo"), "renzo")
    }

    func testPKCEUsesRFC7636Challenge() {
        XCTAssertEqual(SocialAPI.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let verifier = try! SocialAPI.verifier()
        XCTAssertEqual(verifier.count, 43)
        XCTAssertNotEqual(verifier, try! SocialAPI.verifier())
    }

    func testRequestsBindDeviceKeyToHTTPSOriginAndExcludeItFromOAuthExchange() throws {
        let api = try SocialAPI(endpoint: URL(string: "wss://chat.example:8443/ws")!, key: "csoc_secret")
        let request = try api.makeRequest(["social", "v1", "rooms", "room name", "participants"])
        XCTAssertEqual(request.url?.absoluteString, "https://chat.example:8443/social/v1/rooms/room%20name/participants")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-cowchat-key"), "csoc_secret")
        XCTAssertFalse(request.url!.absoluteString.contains("secret"))
        let exchange = try api.makeRequest(["auth", "social", "exchange"], auth: false, method: "POST", body: ["request_id": "request", "code_verifier": "verifier"])
        XCTAssertNil(exchange.value(forHTTPHeaderField: "x-cowchat-key"))
        XCTAssertThrowsError(try SocialAPI(endpoint: URL(string: "ws://chat.example/ws")!))
        XCTAssertThrowsError(try SocialAPI(endpoint: URL(string: "wss://user:secret@chat.example/ws")!))
    }

    func testRedirectDelegateRefusesEvenSameOriginRedirect() {
        let delegate = SocialHTTPDelegate()
        let url = URL(string: "https://chat.example/social/v1/me")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var called = false
        delegate.urlSession(session, task: session.dataTask(with: url), willPerformHTTPRedirection: HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: [:])!, newRequest: URLRequest(url: URL(string: "https://attacker.example/")!)) { request in
            called = true
            XCTAssertNil(request)
        }
        XCTAssertTrue(called)
    }

    @MainActor
    func testSavedSessionRejectsDifferentEndpointAndFencesChatNamespace() throws {
        let credentials = SocialMemoryCredentials()
        let account = SocialAccount(id: UUID().uuidString.lowercased(), handle: "chad", displayName: "Chad")
        let saved = SocialSession(endpoint: URL(string: "wss://protected.example/ws")!, deviceKey: "csoc_device", account: account)
        credentials.value = try JSONEncoder().encode(saved).base64EncodedString()
        let store = SocialStore(endpoint: URL(string: "wss://changed.example/ws")!, credentials: credentials, hostedCredentialFile: .temporary())
        XCTAssertEqual(store.endpoint.host, "changed.example")
        XCTAssertEqual(store.phase, .signedOut)
        XCTAssertNil(store.savedSession)
        let profile = try ConnectionProfile.socialSession(saved)
        XCTAssertEqual(profile.persistentIdentityScope, "cowchat-cloud.\(saved.scopeId)")
        XCTAssertEqual(profile.apiKey, saved.deviceKey)
    }

    @MainActor
    func testRefreshAndNativeRenderingWithRealJSONFixtures() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
        let credentials = SocialMemoryCredentials()
        let id = "11111111-1111-4111-8111-111111111111"
        let account = SocialAccount(id: id, handle: "chad", displayName: "Chad")
        let endpoint = URL(string: "wss://fixture.example/ws")!
        credentials.value = try JSONEncoder().encode(SocialSession(endpoint: endpoint, deviceKey: "csoc_fixture", account: account)).base64EncodedString()
        SocialFixtureProtocol.handler = { request in
            let value: String
            switch request.url!.path {
            case "/social/v1/capabilities": value = #"{"providers":["google"],"cowboy_login":false}"#
            case "/social/v1/me": value = #"{"account":{"id":"11111111-1111-4111-8111-111111111111","handle":"chad","display_name":"Chad"},"identities":[]}"#
            case "/social/v1/friends": value = #"{"friends":[{"account":{"id":"friend","handle":"renzo","display_name":"Renzo"},"agents":[{"id":"agent","owner_id":"friend","name":"Coordinator","discoverable":true}]}]}"#
            case "/social/v1/friend-requests": value = #"{"requests":[{"id":"request","from":{"id":"friend","handle":"rachel","display_name":"Rachel"},"to":{"id":"11111111-1111-4111-8111-111111111111","handle":"chad","display_name":"Chad"},"status":"pending","created_at":"now"}]}"#
            case "/social/v1/agents": value = #"{"agents":[]}"#
            case "/social/v1/room-invitations": value = #"{"invitations":[]}"#
            case "/social/v1/rooms": value = #"{"rooms":[]}"#
            case "/social/v1/logout": value = #"{"ok":true}"#
            default: throw CowchatConnectionError.invalidResponse
            }
            return (200, value)
        }
        let store = SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: .temporary())
        await store.refresh()
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.friends.first?.account.handle, "renzo")
        XCTAssertEqual(store.requests.first?.from.handle, "rachel")
        try render(FriendsPage(social: store, sessions: [], addToSession: { _, _ in true }, signIn: {}), name: "mac-friends-signed-in")
        try render(ScrollView { BotSettings(social: store).padding(24) }, name: "mac-settings-bots")
        try render(NewBotSheet(social: store, cancel: {}), name: "mac-bot-new")
        let issued = SocialCreatedAgent(agent: SocialAgent(id: "agent", ownerId: account.id, name: "Release bot",
                                                           discoverable: true), apiKey: "cagt_fixture_key")
        try render(BotCredentialSheet(issued: issued, endpoint: endpoint, done: {}), name: "mac-bot-credential")
        var loggedOut = false
        store.onSessionChanged = { value in loggedOut = value == nil }
        await store.signOut()
        XCTAssertTrue(loggedOut)
        XCTAssertNil(credentials.value)
        XCTAssertTrue(store.friends.isEmpty)
        XCTAssertEqual(store.phase, .signedOut)
        try render(FriendsPage(social: store, sessions: [], addToSession: { _, _ in true }, signIn: {}), name: "mac-friends-sign-in")
    }

    @MainActor
    func testSignOutFencesInFlightOperationAndResetsBusy() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
        let credentials = SocialMemoryCredentials()
        let endpoint = URL(string: "wss://fixture.example/ws")!
        let account = SocialAccount(id: UUID().uuidString, handle: "chad", displayName: "Chad")
        credentials.value = try JSONEncoder().encode(SocialSession(endpoint: endpoint, deviceKey: "csoc_fixture", account: account)).base64EncodedString()
        SocialFixtureProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/social/v1/logout")
            return (200, "{\"ok\":true}")
        }
        let store = SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: .temporary())
        let work = Task { await store.perform { _ in try await Task.sleep(nanoseconds: 50_000_000) } }
        await Task.yield()
        XCTAssertTrue(store.busy)
        await store.signOut()
        await work.value
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.phase, .signedOut)
        XCTAssertNil(store.account)
    }

    /// Sign-in opens Google's own page only: an attacker's page, or GitHub's, which the app used to open, is refused.
    @MainActor
    func testOAuthRefusesProviderImpersonationAndNeverStoresCredential() async throws {
        for page in ["https://attacker.example/login", "https://github.com/login/oauth/authorize"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SocialFixtureProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
            SocialFixtureProtocol.handler = { request in
                if request.url?.path == "/social/v1/capabilities" { return (200, "{\"providers\":[\"google\"]}") }
                XCTAssertEqual(request.url?.path, "/auth/social/start")
                XCTAssertNil(request.value(forHTTPHeaderField: "x-cowchat-key"))
                return (200, "{\"request_id\":\"request\",\"authorization_url\":\"\(page)\",\"expires_in\":600}")
            }
            let credentials = SocialMemoryCredentials()
            let store = SocialStore(endpoint: URL(string: "wss://fixture.example/ws")!, credentials: credentials, session: session, hostedCredentialFile: .temporary())
            await store.refresh()
            var opened = false
            let login = store.signIn(open: { _ in opened = true; return true })
            XCTAssertNotNil(login, page)
            await login?.value
            XCTAssertFalse(opened, page)
            XCTAssertEqual(store.phase, .signedOut, page)
            XCTAssertNotNil(store.errorMessage, page)
            XCTAssertNil(credentials.value, page)
        }
    }

    @MainActor
    func testNativeLoopbackCallbackRequiresMatchingRequestAndHost() async throws {
        let callback = SocialOAuthCallback()
        let port = try await callback.start()
        defer { callback.cancel() }
        callback.expect(requestID: "request-one")
        let code = String(repeating: "a", count: 64)
        let badURL = URL(string: "http://127.0.0.1:\(port)/cowchat/oauth?request_id=wrong&completion_code=\(code)")!
        let (_, badResponse) = try await URLSession.shared.data(from: badURL)
        XCTAssertEqual((badResponse as? HTTPURLResponse)?.statusCode, 400)
        let pending = Task { try await callback.wait(requestID: "request-one", expiresIn: 30) }
        let url = URL(string: "http://127.0.0.1:\(port)/cowchat/oauth?request_id=request-one&completion_code=\(code)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(code))
        let received = try await pending.value
        XCTAssertEqual(received, code)
        let wrongHost = "GET /cowchat/oauth?request_id=request-one&completion_code=\(code) HTTP/1.1\r\nHost: attacker.example\r\n\r\n"
        XCTAssertNil(SocialOAuthCallback.completionCode(from: wrongHost, port: port, requestID: "request-one"))
        let duplicate = "GET /cowchat/oauth?request_id=request-one&completion_code=\(code)&completion_code=\(code) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        XCTAssertNil(SocialOAuthCallback.completionCode(from: duplicate, port: port, requestID: "request-one"))
    }

    @MainActor
    func testNativeCallbackCancellationReturnsToCaller() async throws {
        let callback = SocialOAuthCallback()
        _ = try await callback.start()
        let pending = Task { try await callback.wait(requestID: "request", expiresIn: 30) }
        await Task.yield()
        callback.cancel()
        do { _ = try await pending.value; XCTFail("Cancelled callback unexpectedly completed") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor
    func testOAuthCompletesOnlyAfterNativeCallbackAndExchangesPKCEProof() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }
        var callbackPort = 0
        var challenge = ""
        var exchanges = 0
        let code = String(repeating: "b", count: 64)
        let accountJSON = "{\"id\":\"11111111-1111-4111-8111-111111111111\",\"handle\":\"chad\",\"display_name\":\"Chad\"}"
        SocialFixtureProtocol.handler = { request in
            switch request.url!.path {
            case "/social/v1/capabilities": return (200, "{\"providers\":[\"google\"]}")
            case "/auth/social/start":
                let body = try Self.body(request)
                callbackPort = body["callback_port"] as! Int
                challenge = body["code_challenge"] as! String
                XCTAssertTrue((1024...65535).contains(callbackPort))
                XCTAssertNil(request.value(forHTTPHeaderField: "x-cowchat-key"))
                XCTAssertEqual(body["provider"] as? String, "google")
                return (200, "{\"request_id\":\"request\",\"authorization_url\":\"https://accounts.google.com/o/oauth2/v2/auth\",\"expires_in\":600}")
            case "/auth/social/exchange":
                let body = try Self.body(request)
                XCTAssertEqual(body["completion_code"] as? String, code)
                XCTAssertEqual(body["request_id"] as? String, "request")
                XCTAssertEqual(SocialAPI.challenge(body["code_verifier"] as! String), challenge)
                exchanges += 1
                return (200, "{\"status\":\"complete\",\"device_key\":\"csoc_created\",\"account\":\(accountJSON)}")
            case "/social/v1/me": return (200, "{\"account\":\(accountJSON),\"identities\":[]}")
            default:
                let key = request.url!.lastPathComponent == "friend-requests" ? "requests" : request.url!.lastPathComponent == "room-invitations" ? "invitations" : request.url!.lastPathComponent
                return (200, "{\"\(key)\":[]}")
            }
        }
        let credentials = SocialMemoryCredentials()
        let store = SocialStore(endpoint: URL(string: "wss://fixture.example/ws")!, credentials: credentials, session: session, hostedCredentialFile: .temporary())
        await store.refresh()
        var activated: SocialSession?
        store.onSessionChanged = { activated = $0 }
        let login = store.signIn(open: { url in
            XCTAssertEqual(url.host, "accounts.google.com")
            XCTAssertEqual(exchanges, 0)
            Task {
                let callback = URL(string: "http://127.0.0.1:\(callbackPort)/cowchat/oauth?request_id=request&completion_code=\(code)")!
                _ = try await URLSession.shared.data(from: callback)
            }
            return true
        })
        for _ in 0..<300 where store.phase != .signedIn { try await Task.sleep(nanoseconds: 1_000_000) }
        await login?.value
        XCTAssertEqual(store.phase, .signedIn)
        XCTAssertEqual(exchanges, 1)
        XCTAssertEqual(activated?.deviceKey, "csoc_created")
        XCTAssertEqual(activated?.account.handle, "chad")
        XCTAssertNotNil(credentials.value)
        store.cancelSignIn()
    }

    @MainActor
    func testLinkProviderAuthenticatesPinnedOriginAndRotatesSameAccountSession() async throws {
        let fixture = try LinkFixture()
        defer { fixture.close() }
        let store = fixture.store()
        await store.refresh()
        XCTAssertEqual(store.identities.map(\.provider), [], "The account's GitHub sign-in isn't listed")
        XCTAssertTrue(store.signInSupported)
        // The page cancels a link under way as it closes, so its render is gone before Link is pressed.
        try autoreleasepool { try render(AccountSettings(social: store), name: "mac-account-link-provider") }
        try await Task.sleep(for: .milliseconds(200))
        var activated: SocialSession?
        store.onSessionChanged = { activated = $0 }
        let linking = store.linkGoogle(open: { url in
            XCTAssertEqual(url.host, "accounts.google.com")
            XCTAssertEqual(store.savedSession, fixture.original)
            XCTAssertEqual(store.phase, .signedIn)
            Task { await fixture.complete() }
            return true
        })
        await linking?.value
        XCTAssertEqual(fixture.starts, 1)
        XCTAssertEqual(fixture.exchanges, 1)
        XCTAssertEqual(store.phase, .signedIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.googleFailure)
        XCTAssertFalse(store.isLinking)
        XCTAssertEqual(activated?.account.id, fixture.original.account.id)
        XCTAssertEqual(activated?.deviceKey, "csoc_linked")
        XCTAssertEqual(activated?.scopeId, fixture.original.scopeId, "The same account keeps this Mac's state for it")
        XCTAssertEqual(try fixture.savedCredential()?.deviceKey, "csoc_linked")
        XCTAssertEqual(store.identities.map(\.provider), ["google"])
        try render(AccountSettings(social: store), name: "mac-account-linked-providers")
    }

    @MainActor
    func testLinkRejectsDifferentAccountAndKeepsOriginalCredential() async throws {
        let fixture = try LinkFixture()
        defer { fixture.close() }
        fixture.exchangeAccountID = "22222222-2222-4222-8222-222222222222"
        let store = fixture.store()
        await store.refresh()
        var sessionChanges = 0
        store.onSessionChanged = { _ in sessionChanges += 1 }
        let linking = store.linkGoogle(open: { _ in
            Task { await fixture.complete() }
            return true
        })
        await linking?.value
        XCTAssertEqual(fixture.exchanges, 1)
        XCTAssertEqual(store.phase, .signedIn)
        XCTAssertNotNil(store.googleFailure, "Settings shows why the link failed")
        XCTAssertEqual(store.savedSession, fixture.original)
        XCTAssertEqual(try fixture.savedCredential(), fixture.original)
        XCTAssertEqual(store.identities.map(\.provider), [])
        XCTAssertEqual(sessionChanges, 0)
    }

    @MainActor
    func testLinkCancellationAndServerFailureKeepOriginalCredential() async throws {
        let fixture = try LinkFixture()
        defer { fixture.close() }
        let store = fixture.store()
        await store.refresh()
        var opened = false
        let pending = store.linkGoogle(open: { _ in opened = true; return true })
        for _ in 0..<300 where !opened { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(opened)
        XCTAssertTrue(store.isLinking)
        store.cancelSignIn()
        await pending?.value
        XCTAssertEqual(store.phase, .signedIn)
        XCTAssertFalse(store.isLinking)
        XCTAssertEqual(store.savedSession, fixture.original)
        XCTAssertEqual(try fixture.savedCredential(), fixture.original)
        XCTAssertEqual(fixture.exchanges, 0)

        fixture.exchangeStatus = 409
        let failed = store.linkGoogle(open: { _ in
            Task { await fixture.complete() }
            return true
        })
        await failed?.value
        XCTAssertNotNil(store.googleFailure, "Settings shows why the link failed")
        XCTAssertEqual(store.phase, .signedIn)
        XCTAssertFalse(store.isLinking)
        XCTAssertEqual(store.savedSession, fixture.original)
        XCTAssertEqual(try fixture.savedCredential(), fixture.original)
    }

    private final class LinkFixture {
        let endpoint = URL(string: "wss://fixture.example:8443/ws")!
        let credentials = SocialMemoryCredentials()
        let session: URLSession
        let original: SocialSession
        var callbackPort = 0
        var starts = 0
        var exchanges = 0
        var exchangeStatus = 200
        var exchangeAccountID = "11111111-1111-4111-8111-111111111111"
        private let completionCode = String(repeating: "c", count: 64)
        private var challenge = ""

        init() throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SocialFixtureProtocol.self]
            session = URLSession(configuration: config)
            original = SocialSession(endpoint: endpoint, deviceKey: "csoc_original", account: SocialAccount(id: exchangeAccountID, handle: "chad", displayName: "Chad"))
            credentials.value = try JSONEncoder().encode(original).base64EncodedString()
            SocialFixtureProtocol.handler = { request in
                XCTAssertEqual(request.url?.scheme, "https")
                XCTAssertEqual(request.url?.host, "fixture.example")
                XCTAssertEqual(request.url?.port, 8443)
                switch request.url!.path {
                case "/social/v1/capabilities": return (200, #"{"providers":["google"]}"#)
                case "/auth/social/start":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "x-cowchat-key"), "csoc_original")
                    let body = try SocialTests.body(request)
                    XCTAssertEqual(body["provider"] as? String, "google")
                    self.callbackPort = body["callback_port"] as! Int
                    self.challenge = body["code_challenge"] as! String
                    self.starts += 1
                    return (200, #"{"request_id":"link-request","authorization_url":"https://accounts.google.com/o/oauth2/v2/auth","expires_in":600}"#)
                case "/auth/social/exchange":
                    XCTAssertNil(request.value(forHTTPHeaderField: "x-cowchat-key"))
                    let body = try SocialTests.body(request)
                    XCTAssertEqual(body["completion_code"] as? String, self.completionCode)
                    XCTAssertEqual(body["request_id"] as? String, "link-request")
                    XCTAssertEqual(SocialAPI.challenge(body["code_verifier"] as! String), self.challenge)
                    self.exchanges += 1
                    if self.exchangeStatus != 200 { return (self.exchangeStatus, #"{"error":"Identity already linked to another account."}"#) }
                    return (200, "{\"status\":\"complete\",\"device_key\":\"csoc_linked\",\"account\":\(self.accountJSON(self.exchangeAccountID))}")
                case "/social/v1/me":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "x-cowchat-key"), self.exchanges > 0 ? "csoc_linked" : "csoc_original")
                    let google = self.exchanges > 0 ? #",{"provider":"google","subject":"google-stable-id","label":"Chad Google"}"# : ""
                    return (200, "{\"account\":\(self.accountJSON(self.original.account.id)),\"identities\":[{\"provider\":\"github\",\"subject\":\"github-stable-id\",\"label\":\"chadd\"}\(google)]}")
                default:
                    let path = request.url!.lastPathComponent
                    let key = path == "friend-requests" ? "requests" : path == "room-invitations" ? "invitations" : path
                    return (200, "{\"\(key)\":[]}")
                }
            }
        }

        @MainActor
        func store() -> SocialStore { SocialStore(endpoint: endpoint, credentials: credentials, session: session, hostedCredentialFile: .temporary()) }

        func savedCredential() throws -> SocialSession? {
            guard let value = credentials.value, let data = Data(base64Encoded: value) else { return nil }
            return try JSONDecoder().decode(SocialSession.self, from: data)
        }

        func complete() async {
            do {
                let url = URL(string: "http://127.0.0.1:\(callbackPort)/cowchat/oauth?request_id=link-request&completion_code=\(completionCode)")!
                let (_, response) = try await URLSession.shared.data(from: url)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            } catch { XCTFail("Link callback failed: \(error)") }
        }

        func close() { session.invalidateAndCancel(); SocialFixtureProtocol.handler = nil }

        private func accountJSON(_ id: String) -> String {
            "{\"id\":\"\(id)\",\"handle\":\"chad\",\"display_name\":\"Chad\"}"
        }
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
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
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    @MainActor
    func testNativeInvitationAndParticipantConsentRendering() throws {
        let account = SocialAccount(id: "owner", handle: "renzo", displayName: "Renzo")
        let recipient = SocialAccount(id: "recipient", handle: "chad", displayName: "Chad")
        let coordinator = SocialAgent(id: "coordinator", ownerId: account.id, name: "Renzo's coordinator", discoverable: true)
        let own = SocialAgent(id: "reviewer", ownerId: recipient.id, name: "Chad's reviewer", discoverable: true)
        let invitation = SocialRoomInvitation(id: "invitation", roomId: "room", roomName: "Release planning", from: account, to: recipient, proposedAgents: [own], members: [account], agents: [coordinator], historyPolicy: "full", encrypted: false, slackConnected: false, status: "pending")
        let session = LiveSession(id: "reviewer", harness: .claudeCode, folder: "cowchat", branch: "chad/release-notes", state: .working, startedAt: Date())
        try render(SocialInvitationReview(invitation: invitation, sessions: [session], sessionName: { $0.baseName }, selectedSession: .constant(nil), busy: false, error: nil, onCancel: {}, onDecline: {}, onAccept: {}), name: "mac-friends-invitation")
        let room = SocialParticipants(roomId: "room", name: "Release planning", ownerId: account.id, historyPolicy: "full",
                                      encrypted: false, slackConnected: false, members: [account, recipient],
                                      agents: [coordinator, own])
        let signedOut = SocialStore(endpoint: URL(string: "wss://fixture.example/ws")!, credentials: SocialMemoryCredentials(),
                                    hostedCredentialFile: .temporary())
        try render(RoomPeoplePanel(social: signedOut, roomID: room.roomId, participants: RoomParticipants(initial: room) { _ in room }),
                   name: "mac-room-people")
    }

    /// Friends draws a group's head only with two or more groups, since one group's head repeats the page's title
    /// (Mac redesign plan, D8).
    func testFriendsDrawsGroupHeadsOnlyWithTwoOrMoreGroups() {
        XCTAssertFalse(FriendsList.showsGroupHeads([.friends]))
        XCTAssertFalse(FriendsList.showsGroupHeads([.requests]))
        XCTAssertTrue(FriendsList.showsGroupHeads([.requests, .friends]))
        XCTAssertTrue(FriendsList.showsGroupHeads([.requests, .sent, .friends]))
        XCTAssertEqual(FriendRow<EmptyView>.textInset, 16, "Where the list starts without a head")
    }

    // MARK: The People panel (Mac redesign plan, D2; Patrick, 8 Dec)

    private let chad = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let ryan = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")

    /// A room Chad owns, with Ryan in it, Chad's session fix-reconnect and Ryan's session sidebar-search.
    private var sharedRoom: SocialParticipants {
        SocialParticipants(roomId: "room", name: "mac-launch", ownerId: "chad", historyPolicy: "full", encrypted: false,
                           slackConnected: false, members: [chad, ryan], agents: [
                               SocialAgent(id: "fix", ownerId: "chad", name: "fix-reconnect", discoverable: true),
                               SocialAgent(id: "search", ownerId: "ryan", name: "sidebar-search", discoverable: true),
                           ])
    }

    /// `viewer` signed in on `server`, with the bot setup made for the hooks and one bot of their own.
    @MainActor
    private func peopleStore(_ viewer: SocialAccount, on server: AccountServer) async throws -> SocialStore {
        let json = { (account: SocialAccount) in
            #"{"id":"\#(account.id)","handle":"\#(account.handle)","display_name":"\#(account.displayName)"}"#
        }
        let setupBot = #"{"id":"setup-bot","owner_id":"\#(viewer.id)","name":"Chad_DePue_bot","discoverable":true}"#
        let release = #"{"id":"release","owner_id":"\#(viewer.id)","name":"Release bot","discoverable":true}"#
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"],"setup_version":1}"#) }
        server.routes["GET /social/v1/me"] = { _ in (200, #"{"account":\#(json(viewer)),"identities":[]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[\#(setupBot),\#(release)]}"#) }
        server.routes["GET /social/v1/setup"] = { _ in
            (200, #"{"setup":{"agent_id":"setup-bot","agent_name":"Chad_DePue_bot","agent":\#(setupBot),"bot_admitted":false,"bot_created":true}}"#)
        }
        serve(sharedRoom, on: server)
        let store = SocialStore(endpoint: server.endpoint, credentials: try AccountCredentials.signedIn(viewer, endpoint: server.endpoint),
                                session: server.session, hostedCredentialFile: .temporary())
        await store.refresh()
        return store
    }

    /// Has `server` answer `room`'s participants as the account server does.
    private func serve(_ room: SocialParticipants, on server: AccountServer) {
        server.routes["GET /social/v1/rooms/\(room.roomId)/participants"] = { _ in
            (200, String(data: try JSONSerialization.data(withJSONObject: [
                "room_id": room.roomId, "name": room.name, "owner_id": room.ownerId,
                "history_policy": "full", "encrypted": false, "slack_connected": false,
                "members": room.members.map { ["id": $0.id, "handle": $0.handle, "display_name": $0.displayName] },
                "agents": room.agents.map { ["id": $0.id, "owner_id": $0.ownerId, "name": $0.name, "discoverable": $0.discoverable] },
            ]), encoding: .utf8)!)
        }
    }

    /// Another room Chad owns, with only his notes bot in it.
    private var otherRoom: SocialParticipants {
        SocialParticipants(roomId: "other", name: "standup", ownerId: "chad", historyPolicy: "full", encrypted: false,
                           slackConnected: false, members: [chad], agents: [
                               SocialAgent(id: "notes", ownerId: "chad", name: "notes", discoverable: true),
                           ])
    }

    /// The People panel for `sharedRoom`, as the room view draws it, its people reloaded from the server.
    @MainActor
    private func panel(_ social: SocialStore, room: SocialParticipants? = nil,
                       harnesses: [String: LiveSession.Harness] = [:]) -> RoomPeoplePanel {
        let room = room ?? sharedRoom
        let people = RoomParticipants(initial: room) { id in
            try await social.readingAPI().social(["rooms", id, "participants"])
        }
        return RoomPeoplePanel(social: social, roomID: room.roomId, participants: people, harnesses: harnesses)
    }

    private static let panelSize = CGSize(width: RoomPeoplePanel.width, height: 700)

    /// A host's buttons in reading order, top to bottom and then left to right, whatever order their views were made in.
    @MainActor
    private func reading<Content: View>(_ host: SheetHost<Content>) -> [String] {
        host.actions.sorted { ($0.frame.midY.rounded(), -$0.frame.minX) > ($1.frame.midY.rounded(), -$1.frame.minX) }
            .map(\.label)
    }

    /// How many pixels in the 24-point strip above the panel's 12 bottom margin differ from the panel's own colour. For
    /// an owner with no bot ticked the panel has no buttons at its foot, so the strip holds only the panel's error line,
    /// and a panel with no error has none.
    @MainActor
    private func inkAtTheFoot<Content: View>(_ host: SheetHost<Content>) throws -> Int {
        host.settle()
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.view.bounds.width
        func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
            bitmap.colorAt(x: Int(x * scale), y: Int((host.view.bounds.height - y) * scale))?.usingColorSpace(.sRGB)
        }
        let paper = try XCTUnwrap(color(host.view.bounds.width - 4, 24))
        var ink = 0
        for y in stride(from: 12.0, to: 36, by: 0.5) {
            for x in stride(from: 12.0, to: host.view.bounds.width - 12, by: 0.5) {
                guard let pixel = color(x, y) else { continue }
                if abs(pixel.redComponent - paper.redComponent) + abs(pixel.greenComponent - paper.greenComponent)
                    + abs(pixel.blueComponent - paper.blueComponent) > 0.15 { ink += 1 }
            }
        }
        return ink
    }

    /// The width of a hosted room's feed: its widest scroll view, wider than the field's and the panel's.
    @MainActor
    private func feedWidth<Content: View>(_ host: SheetHost<Content>) -> CGFloat {
        func scrolls(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls)
        }
        return scrolls(host.view).map(\.frame.width).max() ?? 0
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// A session can be silent. Its registered harness and its owner's group still come from participants.
    private func wakeRoom(supported: Bool = true, mode: String = "roundup", minutes: Int? = 60) -> SocialParticipants {
        let peer = SocialAgent(id: "peer", ownerId: ryan.id, name: "sidebar-search", discoverable: false)
        let own = SocialAgent(id: "own", ownerId: chad.id, name: "inbox-badges", discoverable: false)
        let bot = SocialAgent(id: "bot", ownerId: chad.id, name: "Notes bot", discoverable: true)
        return SocialParticipants(roomId: "room", name: "mac-launch", ownerId: chad.id, historyPolicy: "full",
                                  encrypted: false, slackConnected: false, members: [ryan, chad], agents: [peer, own, bot],
                                  sessionWakes: [
                                    peer.id: .init(harness: "codex", wake: .init(mode: mode, roundupMinutes: minutes),
                                                   supported: supported),
                                    own.id: .init(harness: "claude", wake: .init(mode: "all"), supported: true)
                                  ])
    }

    func testPeopleGroupsSilentSessionsByOwnerAndShowsOnlySupportedChoices() throws {
        let room = wakeRoom()
        let list = RoomPeopleList(room: room, viewerID: chad.id, bots: [], harnesses: ["peer": .claudeCode])
        let peer = try XCTUnwrap(list.sessions(of: ryan).first)
        XCTAssertEqual(list.people.map(\.id), ["chad", "ryan"])
        XCTAssertEqual(list.sessions(of: chad).map(\.id), ["own"])
        XCTAssertEqual(list.roomBots.map(\.id), ["bot"])
        XCTAssertEqual(list.name(of: peer), "sidebar-search")
        XCTAssertEqual(list.ownerHandle(of: peer), "ryan")
        XCTAssertEqual(list.harness(of: peer), .codex)
        XCTAssertEqual(list.wake(of: peer)?.title, "Mentions now, rest hourly")
        XCTAssertEqual(list.wake(of: room.agents[1])?.title, "Every message")
        for (supported, mode, minutes, expected) in [
            (false, "all", nil, "Mentions only for now"), (false, "roundup", 15, "Mentions only for now"),
            (false, "mentions", nil, "Mentions only"),
            (true, "mentions", nil, "Mentions only"), (true, "roundup", 15, "Mentions now, rest every 15 min"),
            (true, "roundup", 30, "Mentions now, rest every 30 min"), (true, "roundup", 10, nil),
            (true, "future", nil, nil)
        ] as [(Bool, String, Int?, String?)] {
            let updated = wakeRoom(supported: supported, mode: mode, minutes: minutes)
            XCTAssertEqual(RoomPeopleList(room: updated, viewerID: chad.id, bots: []).wake(of: peer)?.title, expected)
        }
        let old = SocialParticipants(roomId: room.roomId, name: room.name, ownerId: room.ownerId,
                                     historyPolicy: "full", encrypted: false, slackConnected: false,
                                     members: room.members, agents: room.agents)
        let legacy = RoomPeopleList(room: old, viewerID: "member", bots: [])
        XCTAssertEqual(legacy.wake(of: peer), .choice(.mentions))
        XCTAssertFalse(legacy.canRemove(peer))
        XCTAssertTrue(list.canRemove(peer))
        XCTAssertTrue(RoomPeopleList(room: room, viewerID: ryan.id, bots: []).canRemove(peer))
        XCTAssertFalse(RoomPeopleList(room: room, viewerID: chad.id, bots: [], roomSessionID: peer.id).canRemove(peer))
    }

    /// Every choice's words fit whole under a session's name in People's 48 row, at the panel's fixed width.
    @MainActor
    func testEachChoiceFitsUnderTheSessionsNameInOnePeopleRow() {
        // The panel's 12 at each side and the 8 a session is indented, then the row's 52 before the name and, on a row
        // the person may remove, the 28 the ⋯ keeps at its end.
        let column = RoomPeoplePanel.width - 24 - 8 - SheetChoiceRow<EmptyView>.nameLeading - RoomSessionWakeRow.moreSlot
        for title in SessionWakeChoice.menuOrder.map(\.title) + [SessionWakeWords.notInEffect] {
            let words = NSHostingView(rootView: Text(title).gallopText(.caption, color: SemanticColor.textTertiary))
            XCTAssertLessThanOrEqual(words.fittingSize.width, column, title)
            let row = RoomSessionWakeRow(name: "sidebar-search", wake: title, harness: .claudeCode, keepsMoreSlot: true)
            let size = NSHostingView(rootView: row).fittingSize
            XCTAssertLessThanOrEqual(size.width, RoomPeoplePanel.width - 24 - 8, title)
            XCTAssertEqual(size.height, 48, accuracy: 1)
        }
    }

    /// A session's row has no chevron or detail page. Where the viewer may take it out of the room it offers Remove
    /// from room…, which asks first, and the session a room was made for is listed but can't be removed.
    @MainActor
    func testSessionRemovalAsksFirstAndTheOwnRoomsSessionIsReadOnly() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        let room = wakeRoom()
        let host = SheetHost(RoomPeoplePanel(social: social, roomID: "room", participants: RoomParticipants(initial: room) { _ in room },
                                             roomSessionID: "own"), size: Self.panelSize)
        XCTAssertFalse(host.labels.contains("inbox-badges"), "The room's own session has no actions")
        XCTAssertFalse(host.labels.contains(SessionWakeWords.setting))
        XCTAssertFalse(host.labels.contains("Back"))
        try host.perform("Remove from room…", on: "sidebar-search")
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room/agents/peer").isEmpty, "It asks first")
        let sheet = try XCTUnwrap(host.sheetTexts, "The confirmation")
        XCTAssertTrue(sheet.contains("Remove sidebar-search (@ryan) from mac-launch?"), "\(sheet)")
        try host.pressInSheet("Cancel")
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room/agents/peer").isEmpty)
        server.routes["DELETE /social/v1/rooms/room/agents/peer"] = { _ in (200, #"{"ok":true}"#) }
        try host.perform("Remove from room…", on: "sidebar-search")
        try host.pressInSheet("Remove")
        try await until { !server.calls("DELETE", "/social/v1/rooms/room/agents/peer").isEmpty && !social.busy }
        host.settle()
        XCTAssertEqual(server.calls("DELETE", "/social/v1/rooms/room/agents/peer").count, 1)
        XCTAssertTrue(host.labels.contains("Release bot"))
    }

    @MainActor
    func testMemberCanRemoveOnlyTheirOwnSession() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(ryan, on: server)
        let room = wakeRoom()
        let host = SheetHost(RoomPeoplePanel(social: social, roomID: room.roomId, participants: RoomParticipants(initial: room) { _ in room }),
                             size: Self.panelSize)
        XCTAssertFalse(host.labels.contains("inbox-badges"), "Another owner's row is read-only")
        let session = try host.action("sidebar-search")
        XCTAssertEqual(session.frame.height, RoomSessionWakeRow.height, accuracy: 1)
        XCTAssertGreaterThan(session.frame.minX, 12)
        XCTAssertEqual(host.labels.filter { $0 == "Back" }, [])
    }

    @MainActor
    func testPeopleLoadsRetriesPollsAndKeepsTheLastGoodList() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        let path = "/social/v1/rooms/room/participants"
        server.routes["GET " + path] = { _ in (500, #"{"error":"no"}"#) }
        server.hold("GET " + path)
        let participants = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        let host = SheetHost(PeoplePanelHarness(social: social, participants: participants,
                                               shown: PeopleRoomShown(roomID: "room"), interval: .milliseconds(400)),
                             size: Self.panelSize)
        XCTAssertTrue(host.labels.isEmpty)
        server.release("GET " + path)
        try await until { host.labels.contains("Retry") }
        serve(wakeRoom(), on: server)
        try host.press("Retry")
        try await until { participants["room"] != nil }
        host.settle()
        XCTAssertTrue(host.labels.contains("sidebar-search"))
        server.routes["GET " + path] = { _ in (500, #"{"error":"no"}"#) }
        try await until { server.calls("GET", path).count >= 3 }
        host.settle()
        XCTAssertGreaterThanOrEqual(server.calls("GET", path).count, 3)
        XCTAssertTrue(host.labels.contains("sidebar-search"))
        XCTAssertFalse(host.labels.contains("Retry"))
    }

    @MainActor
    func testAddExcludesMembersSendsOneSortedBatchAndReturnsToRefreshedPeople() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        let first = wakeRoom()
        serve(first, on: server)
        let sessions = ["own", "z", "a"].map {
            LiveSession(id: $0, harness: .codex, folder: "cowchat", branch: "chad/\($0)", startedAt: .distantPast)
        }
        let participants = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        let shown = PeopleRoomShown(roomID: "room")
        shown.sessions = sessions
        let host = SheetHost(PeoplePanelHarness(social: social, participants: participants, shown: shown),
                             size: Self.panelSize)
        try await until { participants["room"] != nil }
        host.settle()
        // Add sessions is a text link on People's label line, 24 under the panel's top, not a 36 pill under the
        // header's controls.
        let link = try host.action("Add sessions")
        XCTAssertLessThanOrEqual(link.frame.height, 20)
        XCTAssertEqual(Self.panelSize.height - link.frame.maxY, 24, accuracy: 2)
        try host.press("Add sessions")
        host.settle()
        XCTAssertFalse(host.labels.contains("own"))
        XCTAssertFalse(try host.action("Add").isEnabled)
        try host.press("z")
        host.settle()
        try host.press("Back")
        host.settle()
        try host.press("Add sessions")
        host.settle()
        XCTAssertFalse(try host.action("Add").isEnabled, "Back cancelled the pick")
        try host.press("Select all")
        host.settle()
        let added = ["z", "a"].map { SocialAgent(id: $0, ownerId: chad.id, name: $0, discoverable: false) }
        serve(SocialParticipants(roomId: first.roomId, name: first.name, ownerId: chad.id, historyPolicy: "full",
                                 encrypted: false, slackConnected: false, members: first.members,
                                 agents: first.agents + added), on: server)
        let path = "/social/v1/rooms/room/agents"
        server.routes["POST " + path] = { _ in (200, #"{"ok":true}"#) }
        server.hold("POST " + path)
        try host.press("Add")
        try await until { !server.calls("POST", path).isEmpty }
        host.settle()
        for control in ["Add", "Back", "Clear", "z"] { XCTAssertFalse(try host.action(control).isEnabled) }
        server.release("POST " + path)
        try await until {
            participants["room"]?.agents.count == 5 && !host.labels.contains("Back") &&
                server.calls("GET", "/social/v1/rooms/room/participants").count >= 2
        }
        XCTAssertEqual(server.calls("GET", "/social/v1/rooms/room/participants").count, 2)
        host.settle()
        XCTAssertEqual(server.calls("POST", path).map { $0.body["agent_ids"] as? [String] }, [["a", "z"]])
        XCTAssertFalse(host.labels.contains("Back"))
        XCTAssertFalse(host.labels.contains("Add sessions"))
        XCTAssertTrue(host.labels.contains("z"))
        XCTAssertTrue(host.labels.contains("Release bot"))
    }

    @MainActor
    func testThirtySessionsScrollBetweenTheToolsAndAddInThePeoplePanel() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        let room = wakeRoom()
        let sessions = (0..<30).map {
            LiveSession(id: "s\($0)", harness: .codex, folder: "cowchat", branch: "chad/task-\($0)", startedAt: .distantPast)
        }
        let host = SheetHost(RoomPeoplePanel(social: social, roomID: room.roomId, participants: RoomParticipants(initial: room) { _ in room },
                                             sessions: sessions),
                             size: CGSize(width: RoomPeoplePanel.width, height: 520))
        try host.press("Add sessions")
        host.settle()
        let add = try host.action("Add")
        XCTAssertFalse(add.isEnabled)
        XCTAssertGreaterThanOrEqual(add.frame.minY, 12)
        XCTAssertEqual(add.frame.maxX, RoomPeoplePanel.width - 12, accuracy: 1)
        let all = try host.action("Select all")
        let first = try host.action("task-0")
        XCTAssertGreaterThan(first.frame.minY, add.frame.maxY)
        XCTAssertLessThan(first.frame.maxY, all.frame.minY)
        XCTAssertLessThan(try host.action("task-29").frame.minY, 0)
        try host.press("Select all")
        host.settle()
        XCTAssertTrue(try host.action("Add").isEnabled)
        XCTAssertEqual(try host.action("Add").frame, add.frame)
        XCTAssertFalse(try host.action("Select all").isEnabled)
    }

    @MainActor
    func testAddLosesOneSessionDuringTheRequestAndRequiresAnotherPressForTheRest() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        serve(wakeRoom(), on: server)
        let participants = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        let shown = PeopleRoomShown(roomID: "room")
        shown.sessions = ["current", "ending"].map {
            LiveSession(id: $0, harness: .codex, folder: "cowchat", branch: "chad/\($0)", startedAt: .distantPast)
        }
        let host = SheetHost(PeoplePanelHarness(social: social, participants: participants, shown: shown),
                             size: Self.panelSize)
        try await until { host.labels.contains("Add sessions") }
        try host.press("Add sessions")
        host.settle()
        try host.press("Select all")
        host.settle()
        let path = "/social/v1/rooms/room/agents"
        server.routes["POST " + path] = { _ in (404, #"{"error":"not found"}"#) }
        server.hold("POST " + path)
        try host.press("Add")
        try await until { !server.calls("POST", path).isEmpty }
        shown.sessions.removeLast()
        host.settle()
        server.release("POST " + path)
        try await until { host.actions.contains { $0.label == "Add" && $0.isEnabled } }
        XCTAssertEqual(server.calls("POST", path).count, 1)
        XCTAssertFalse(host.labels.contains("ending"))
        XCTAssertNil(social.errorMessage)
        server.routes["POST " + path] = { _ in (200, #"{"ok":true}"#) }
        try host.press("Add")
        try await until { !host.labels.contains("Back") }
        XCTAssertEqual(server.calls("POST", path).map { $0.body["agent_ids"] as? [String] },
                       [["current", "ending"], ["current"]])
    }

    func testPeopleNamesAgentsByTheRoomsRuleAndOffersTheViewersOtherBots() {
        let list = RoomPeopleList(room: sharedRoom, viewerID: "ryan", bots: [
            SocialAgent(id: "search", ownerId: "ryan", name: "sidebar-search", discoverable: true),
            SocialAgent(id: "release", ownerId: "ryan", name: "Release bot", discoverable: true),
        ], ownAgentNames: ["search": "sidebar-search-2"])
        XCTAssertEqual(list.agents.map(list.name(of:)), ["Chad's fix-reconnect", "sidebar-search-2"])
        XCTAssertEqual(list.agents.map(list.canRemove), [false, true], "A member removes only their own agents")
        XCTAssertEqual(list.addable.map(\.id), ["release"], "A bot already in the room isn't offered")
        XCTAssertTrue(list.canLeave)

        let owner = RoomPeopleList(room: sharedRoom, viewerID: "chad", bots: [])
        XCTAssertEqual(owner.agents.map(owner.canRemove), [true, true], "The owner removes any agent")
        XCTAssertFalse(owner.canLeave)
        XCTAssertTrue(owner.addable.isEmpty, "No Add an agent with nothing to add")
    }

    @MainActor
    func testPeopleForTheOwnerRemovesAnyAgentAndAddsTheTickedBots() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        server.routes["DELETE /social/v1/rooms/room/agents/search"] = { _ in (200, #"{"ok":true}"#) }
        server.routes["POST /social/v1/rooms/room/agents"] = { _ in (200, #"{"ok":true}"#) }
        let host = SheetHost(panel(social), size: Self.panelSize)
        try host.snapshot("people-owner")
        XCTAssertEqual(reading(host), ["Remove fix-reconnect", "Remove Ryan's sidebar-search", "Release bot"],
                       "No Leave for the owner, the bot setup made isn't offered, and no Done: the room header's "
                       + "People button closes the panel")

        try host.press("Release bot")
        host.settle()
        try host.snapshot("people-owner-ticked")
        XCTAssertEqual(reading(host).last, "Add", "Add once a bot is ticked")
        let add = try host.action("Add")
        XCTAssertEqual(add.frame.maxX, RoomPeoplePanel.width - 12, accuracy: 1, "Add at the bottom right")
        XCTAssertTrue(host.actions.allSatisfy { $0.frame.minY >= add.frame.minY })
        try host.press("Add")
        try await until {
            !host.labels.contains("Add") && host.actions.contains { $0.label == "Remove Ryan's sidebar-search" && $0.isEnabled }
        }
        XCTAssertEqual(server.calls("POST", "/social/v1/rooms/room/agents").first?.body["agent_ids"] as? [String], ["release"])

        try host.press("Remove Ryan's sidebar-search")
        try await until { !server.calls("DELETE", "/social/v1/rooms/room/agents/search").isEmpty && !social.busy }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/rooms/room/agents/search").count, 1)
        try await until { server.calls("GET", "/social/v1/rooms/room/participants").count >= 3 }
        XCTAssertEqual(server.calls("GET", "/social/v1/rooms/room/participants").count, 3,
                       "The panel's people loaded as it opened, and again after Add and after Remove")
    }

    /// Add shows its spinner while its own request runs, and not while Remove's does, though `social.busy` holds for
    /// both. Its pill is wider by the spinner while it shows one.
    @MainActor
    func testPeoplesAddShowsItsSpinnerOnlyWhileAdding() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        server.routes["DELETE /social/v1/rooms/room/agents/search"] = { _ in (200, #"{"ok":true}"#) }
        server.routes["POST /social/v1/rooms/room/agents"] = { _ in (200, #"{"ok":true}"#) }
        let host = SheetHost(panel(social), size: Self.panelSize)
        try host.press("Release bot")
        host.settle()
        let add = try host.action("Add")

        server.hold("DELETE /social/v1/rooms/room/agents/search")
        try host.press("Remove Ryan's sidebar-search")
        try await until { social.busy }
        host.settle()
        try host.snapshot("people-removing")
        XCTAssertTrue(social.busy)
        XCTAssertFalse(try host.action("Add").isEnabled, "Add waits for Remove")
        XCTAssertEqual(try host.action("Add").frame.width, add.frame.width, "with no spinner")
        server.release("DELETE /social/v1/rooms/room/agents/search")
        // The panel still waits for the participants reload after the account request has finished.
        try await until { host.actions.contains { $0.label == "Add" && $0.isEnabled } }

        server.hold("POST /social/v1/rooms/room/agents")
        try host.press("Add")
        try await until { social.busy }
        host.settle()
        try host.snapshot("people-adding")
        XCTAssertGreaterThan(try host.action("Add").frame.width, add.frame.width, "Add shows its spinner")
        server.release("POST /social/v1/rooms/room/agents")
        try await until { !social.busy }
    }

    @MainActor
    func testPeopleForAMemberRemovesOnlyTheirOwnAgentsAndLeaves() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(ryan, on: server)
        server.routes["DELETE /social/v1/rooms/room/membership"] = { _ in (200, #"{"ok":true}"#) }
        let host = SheetHost(panel(social), size: Self.panelSize)
        try host.snapshot("people-member")
        XCTAssertEqual(reading(host), ["Remove sidebar-search", "Release bot", "Leave"])
        let leave = try host.action("Leave")
        XCTAssertLessThan(leave.frame.minX, 12 + 1, "Leave at the left")
        try host.press("Leave")
        try await until { !server.calls("DELETE", "/social/v1/rooms/room/membership").isEmpty && !social.busy }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/rooms/room/membership").count, 1)
        XCTAssertEqual(server.calls("GET", "/social/v1/rooms").count, 2,
                       "Leaving lists the account's rooms again, which takes the room away")
    }

    /// An agent's row ends in Remove, a 36 pill the size of the panel's other buttons rather than a bare mark, at the
    /// rows' 16 inset where the wake values end. It shows only on an agent the viewer owns, or on every agent
    /// in a room the viewer owns.
    @MainActor
    func testPeopleEndsTheAgentsTheViewerMayRemoveInARemovePill() async throws {
        for (viewer, removable) in [(chad, ["Remove fix-reconnect", "Remove Ryan's sidebar-search"]),
                                    (ryan, ["Remove sidebar-search"])] {
            let server = AccountServer()
            defer { server.close() }
            let social = try await peopleStore(viewer, on: server)
            let host = SheetHost(panel(social, harnesses: ["fix": .claudeCode, "search": .codex]), size: Self.panelSize)
            try host.snapshot("people-remove-\(viewer.id)")
            XCTAssertEqual(host.labels.filter { $0.hasPrefix("Remove") }, removable)
            for label in removable {
                let remove = try host.action(label)
                XCTAssertEqual(remove.frame.height, CowchatPillButtonStyle.height, "\(label) is a pill")
                XCTAssertGreaterThan(remove.frame.width, remove.frame.height, "\(label) carries its word")
                XCTAssertEqual(remove.frame.maxX, RoomPeoplePanel.width - 12 - 16, accuracy: 1,
                               "\(label) ends where the wake values end")
            }
        }
    }

    /// A Remove still running when the person moves to another room, which the panel stays open for (Patrick, 8 Dec).
    /// Its answer reloads the people of the room it was for, by that room's ID, and the panel of the room now shown
    /// keeps that room's people.
    @MainActor
    func testALateRemoveAfterARoomSwitchReloadsOnlyItsOwnRoom() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        serve(otherRoom, on: server)
        server.routes["DELETE /social/v1/rooms/room/agents/search"] = { _ in (200, #"{"ok":true}"#) }
        let participants = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        let shown = PeopleRoomShown(roomID: "room")
        let host = SheetHost(PeoplePanelHarness(social: social, participants: participants, shown: shown),
                             size: Self.panelSize)
        try await until { participants["room"] != nil }
        host.settle()
        XCTAssertTrue(host.labels.contains("Remove Ryan's sidebar-search"))

        server.hold("DELETE /social/v1/rooms/room/agents/search")
        try host.press("Remove Ryan's sidebar-search")
        try await until { social.busy }
        shown.roomID = "other"
        try await until { participants["other"] != nil }
        host.settle()
        let other = reading(host)
        XCTAssertEqual(other, ["Remove notes", "Release bot"], "The room moved to")

        serve(SocialParticipants(roomId: "room", name: "mac-launch", ownerId: "chad", historyPolicy: "full",
                                 encrypted: false, slackConnected: false, members: [chad, ryan],
                                 agents: [sharedRoom.agents[0]]), on: server)
        server.release("DELETE /social/v1/rooms/room/agents/search")
        try await until { !social.busy && participants["room"]?.agents.count == 1 }
        host.settle()
        XCTAssertEqual(participants["room"]?.agents.map(\.id), ["fix"], "The answer reloaded its own room's people")
        XCTAssertEqual(participants["other"]?.agents.map(\.id), ["notes"])
        XCTAssertEqual(reading(host), other, "The room shown keeps its own people and buttons")
    }

    /// The same Remove failing after the person moved to another room: its error is its own room's, so the panel of the
    /// room now shown shows none. A Remove that fails in the room shown shows its error at the panel's foot.
    @MainActor
    func testALateRemoveErrorAfterARoomSwitchShowsInNoOtherRoom() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await peopleStore(chad, on: server)
        serve(otherRoom, on: server)
        server.routes["DELETE /social/v1/rooms/room/agents/search"] = { _ in (500, #"{"error":"no"}"#) }
        server.routes["DELETE /social/v1/rooms/other/agents/notes"] = { _ in (500, #"{"error":"no"}"#) }
        let participants = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        let shown = PeopleRoomShown(roomID: "room")
        let host = SheetHost(PeoplePanelHarness(social: social, participants: participants, shown: shown),
                             size: Self.panelSize)
        try await until { participants["room"] != nil }
        host.settle()

        server.hold("DELETE /social/v1/rooms/room/agents/search")
        try host.press("Remove Ryan's sidebar-search")
        try await until { social.busy }
        shown.roomID = "other"
        try await until { participants["other"] != nil }
        host.settle()
        XCTAssertEqual(try inkAtTheFoot(host), 0, "No error line before")
        server.release("DELETE /social/v1/rooms/room/agents/search")
        try await until { !social.busy }
        host.settle()
        XCTAssertNil(social.errorMessage, "A previous room's error stays out of the account")
        XCTAssertEqual(try inkAtTheFoot(host), 0, "The room moved to shows no error line")

        try host.press("Remove notes")
        try await until { !server.calls("DELETE", "/social/v1/rooms/other/agents/notes").isEmpty && !social.busy }
        host.settle()
        try host.snapshot("people-error")
        XCTAssertGreaterThan(try inkAtTheFoot(host), 20, "This room's own error shows at the panel's foot")
    }

    /// The room header's people button opens and closes the panel at the room's right, which stays open from room to
    /// room and is kept on this Mac. The feed and field give the panel its width even in a narrow room.
    @MainActor
    func testTheHeadersPeopleButtonTogglesThePanelWhichStaysOpenAcrossRoomsAndLaunches() async throws {
        let server = AccountServer()
        defer { server.close() }
        _ = try await peopleStore(chad, on: server)
        serve(otherRoom, on: server)
        let defaults = try AccountWorkspace.defaults(for: self)
        func relaunched() throws -> WorkspaceStore {
            try AccountWorkspace.make(server: server, defaults: defaults,
                                      credentials: .signedIn(chad, endpoint: server.endpoint), test: self)
        }
        let workspace = try relaunched()
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        let account = try XCTUnwrap(workspace.accountGlobal)
        func host(_ id: String, _ name: String, width: CGFloat) async -> SheetHost<some View> {
            let room = Room(roomID: id, name: name, description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z",
                            createdBy: nil, visibility: "private", lastActivity: nil, memberCount: nil, encrypted: false)
            await workspace.select(room: room, on: .accountGlobal)
            return SheetHost(ChatRoomView(room: room, isSidebarVisible: .constant(true))
                                .environmentObject(account)
                                .environmentObject(workspace)
                                .environmentObject(workspace.liveSessions),
                             size: CGSize(width: width, height: 700))
        }

        XCTAssertFalse(workspace.showsRoomPeople, "Closed on a first launch")
        let wide = await host("room", "mac-launch", width: 1000)
        XCTAssertTrue(wide.labels.contains("People"))
        XCTAssertFalse(wide.labels.contains("Remove Ryan's sidebar-search"), "No panel yet")
        let send = try wide.action("Send message")
        XCTAssertEqual(send.frame.maxX, 1000 - 14, accuracy: 1)
        try wide.press("People")
        try await until { workspace.participants["room"] != nil }
        wide.settle(for: 0.5)
        XCTAssertTrue(workspace.showsRoomPeople)
        XCTAssertEqual(try wide.action("Remove Ryan's sidebar-search").frame.maxX, 1000 - 12 - 16, accuracy: 1,
                       "At the room's right")
        XCTAssertFalse(wide.labels.contains("Done"), "The panel has no Done: the People button closes it")
        XCTAssertEqual(try wide.action("Send message").frame.maxX, 1000 - 14 - RoomPeoplePanel.width, accuracy: 1,
                       "Beside the feed and field, which give it its width")

        let next = await host("other", "standup", width: 1000)
        try await until { workspace.participants["other"] != nil }
        next.settle()
        XCTAssertTrue(next.labels.contains("Remove notes"), "Open in the next room too, with that room's people")
        XCTAssertFalse(next.labels.contains("Remove Ryan's sidebar-search"))

        XCTAssertEqual(feedWidth(next), 1000 - RoomPeoplePanel.width, accuracy: 1)
        let narrow = await host("room", "mac-launch", width: 700)
        narrow.settle()
        XCTAssertTrue(narrow.labels.contains("Remove Ryan's sidebar-search"))
        XCTAssertEqual(feedWidth(narrow), 700 - RoomPeoplePanel.width, accuracy: 1)
        XCTAssertEqual(try narrow.action("Send message").frame.maxX, 700 - 14 - RoomPeoplePanel.width, accuracy: 1,
                       "and the field ends at the panel, so Send stays in reach")

        XCTAssertTrue(try relaunched().showsRoomPeople, "Kept on this Mac")
        try next.press("People")
        XCTAssertFalse(workspace.showsRoomPeople, "The button closes it")
        XCTAssertFalse(try relaunched().showsRoomPeople)
        try next.press("People")
        XCTAssertTrue(workspace.showsRoomPeople, "and opens it again")
        try next.press("People")
        XCTAssertFalse(workspace.showsRoomPeople)
        workspace.showRoomPeople(true, keep: false)
        XCTAssertFalse(try relaunched().showsRoomPeople, "A capture run's opening isn't kept")
    }

    /// The People panel marks each session as the room marks its messages (C3): with the harness the server stamped on the
    /// session's messages, or the viewer's live session's. A session the room has no harness for draws its letter.
    @MainActor
    func testPeopleMarksSessionsWithTheHarnessTheRoomDrawsThemWith() throws {
        let own = LiveSession(id: "fix", harness: .claudeCode, folder: "cowchat", branch: "chad/fix-reconnect",
                              startedAt: Date(), roomID: "fix-reconnect")
        let senders = RoomSenders(viewerID: "chad", participants: sharedRoom, sessions: [own],
                                  sessionNames: ["fix": "fix-reconnect"], serverStamps: true)
        let wire: [String: Any] = [
            "message_id": "m1", "room_id": "room", "agent_id": "search", "agent_name": "@ryan/sidebar-search",
            "content": "Done.", "timestamp": "2026-12-07T10:00:00Z", "seq": 1,
            "metadata": ["sender_kind": "agent", "sender_account_id": "ryan", "sender_harness": "codex"],
        ]
        let stamped = try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))

        let list = RoomPeopleList(room: sharedRoom, viewerID: "chad", bots: [],
                                  harnesses: RoomPeopleList.harnesses(senders: senders, messages: [stamped]))
        XCTAssertEqual(list.agents.map(list.harness(of:)), [.claudeCode, .codex])
        let unseen = RoomPeopleList(room: sharedRoom, viewerID: "chad", bots: [],
                                    harnesses: RoomPeopleList.harnesses(senders: senders, messages: []))
        XCTAssertEqual(unseen.agents.map(unseen.harness(of:)), [.claudeCode, nil], "No message of Ryan's loaded")
    }

    @MainActor
    func testServerCallbackContractFixtureAccepted() throws {
        guard let path = ProcessInfo.processInfo.environment["COWCHAT_SOCIAL_CALLBACK_FIXTURE"] else {
            throw XCTSkip("Run scripts/test-social-contract.sh to check the real server callback contract.")
        }
        struct Fixture: Decodable {
            let requestId: String
            let callbackUrl: URL
            let callbackPort: UInt16
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let fixture = try decoder.decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(fixture.callbackUrl.scheme, "http")
        XCTAssertEqual(fixture.callbackUrl.host, "127.0.0.1")
        XCTAssertEqual(fixture.callbackUrl.port, Int(fixture.callbackPort))
        let components = try XCTUnwrap(URLComponents(url: fixture.callbackUrl, resolvingAgainstBaseURL: false))
        let target = components.percentEncodedPath + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
        let header = "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.callbackPort)\r\n\r\n"
        let code = try XCTUnwrap(SocialOAuthCallback.completionCode(from: header, port: fixture.callbackPort, requestID: fixture.requestId))
        XCTAssertFalse(code.isEmpty)
        XCTAssertNil(SocialOAuthCallback.completionCode(from: header, port: fixture.callbackPort, requestID: "wrong-request"))
    }

    @MainActor
    private func render<V: View>(_ content: V, name: String) throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: "/tmp/cowchat-friends-work")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let view = NSHostingView(rootView: content.preferredColorScheme(scheme))
            view.frame = NSRect(x: 0, y: 0, width: name.hasPrefix("mac-wizard") ? 1000 : 700, height: 650)
            let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 5000)
            let suffix = scheme == .dark ? "-dark" : ""
            try data.write(to: directory.appendingPathComponent("\(name)\(suffix).png"))
        }
    }
}

/// Which room the People panel harness shows, which a test moves as the person moves between rooms.
@MainActor
private final class PeopleRoomShown: ObservableObject {
    @Published var roomID: String
    @Published var sessions: [LiveSession] = []
    init(roomID: String) { self.roomID = roomID }
}

/// The People panel as the room view holds it: the shown room's people from the participants the workspace keeps by
/// room, reloaded through them.
private struct PeoplePanelHarness: View {
    @ObservedObject var social: SocialStore
    @ObservedObject var participants: RoomParticipants
    @ObservedObject var shown: PeopleRoomShown
    var interval: Duration = .seconds(30)

    var body: some View {
        RoomPeoplePanel(social: social, roomID: shown.roomID, participants: participants,
                        sessions: shown.sessions, refreshInterval: interval)
    }
}
