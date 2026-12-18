import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Google is the only sign-in (Google teams plan, T1): first run, a friend's invitation and Settings offer Google alone,
/// even on a server that still lists GitHub. Settings verifies with Google and links another Google account without
/// touching the keys this Mac holds, and once the device key expires it signs in again without signing out first.
@MainActor
final class GoogleSignInTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private let meJSON = #"{"id":"me","handle":"chad","display_name":"Chad DePue"}"#
    private var server: AccountServer!
    private var folder: URL!
    private var keyFile: HostedAgentCredentialFile!

    override func setUp() async throws {
        server = AccountServer()
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github","google"],"setup_version":1}"#) }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cowchat-google-\(UUID().uuidString)")
        keyFile = HostedAgentCredentialFile(directory: folder)
    }

    override func tearDown() async throws {
        server.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private func signedOutStore() -> SocialStore {
        SocialStore(endpoint: server.endpoint, credentials: AccountCredentials(), session: server.session,
                    hostedCredentialFile: keyFile)
    }

    /// Serves the account `account` with `identities` as the server lists them, and the lists a refresh reads.
    private func serveAccount(_ account: String? = nil, identities: String) {
        let account = account ?? meJSON
        server.routes["GET /social/v1/me"] = { _ in (200, #"{"account":\#(account),"identities":[\#(identities)]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations",
                     "rooms": "rooms", "agents": "agents"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/setup"] = { _ in (200, #"{"setup":null}"#) }
    }

    /// `me` signed in with the device key `csoc_device`, with `identities` as the server lists them.
    private func signedInStore(identities: String) async throws -> (SocialStore, AccountCredentials) {
        serveAccount(identities: identities)
        let credentials = try AccountCredentials.signedIn(me, endpoint: server.endpoint)
        let social = SocialStore(endpoint: server.endpoint, credentials: credentials, session: server.session,
                                 hostedCredentialFile: keyFile)
        await social.refresh()
        XCTAssertNil(social.errorMessage)
        return (social, credentials)
    }

    /// Settings as the window shows it, on its Account page, for `me` signed in with `identities`.
    private func settings(identities: String) async throws -> (SheetHost<some View>, SocialStore) {
        serveAccount(identities: identities)
        let workspace = try AccountWorkspace.make(server: server, keyFile: keyFile,
                                                  credentials: try .signedIn(me, endpoint: server.endpoint), test: self)
        await workspace.social.refresh()
        XCTAssertNil(workspace.social.errorMessage)
        return (settingsHost(workspace), workspace.social)
    }

    private func settingsHost(_ workspace: WorkspaceStore) -> SheetHost<some View> {
        SheetHost(SettingsView(isPresented: .constant(true))
            .environmentObject(SoftwareUpdater())
            .environmentObject(workspace)
            .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
    }

    private let github = #"{"provider":"github","subject":"github-1","label":"chadd"}"#
    private let personal = #"{"provider":"google","subject":"google-personal","label":"Chad DePue"}"#
    private let work = #"{"provider":"google","subject":"google-work","label":"Chad DePue (Cowboy)"}"#

    /// Scrolls Settings' page to its end, where Verify with Google and Sign out sit once the page is taller than the
    /// window.
    private func scrollToEnd<Content: View>(_ host: SheetHost<Content>) throws {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(host.view).first)
        let page = try XCTUnwrap(scroll.documentView).frame.height, shown = scroll.contentView.bounds.height
        scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, page - shown)))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.settle()
    }

    // MARK: Google only

    func testGitHubIsGoneFromFirstRunInvitationsAndSettings() async throws {
        let signedOut = signedOutStore()
        await signedOut.refresh()
        let wizard = SheetHost(CowchatSetupWizard(social: signedOut, onLocal: {}, onOpenStarter: { _ in false }),
                               size: CGSize(width: 900, height: 640))
        XCTAssertEqual(wizard.labels, ["Continue with Google"], "First run has one door")
        try wizard.snapshot("onboarding-sign-in")

        let invitation = FriendInvitationRoute(slug: "chad", endpoint: server.endpoint)
        let invited = SheetHost(FriendInvitationConfirmation(social: signedOut, invitation: invitation, onDismiss: {}),
                                size: CGSize(width: 500, height: 300))
        XCTAssertEqual(invited.labels, ["Continue with Google"], "An invitation has one sign-in button")

        // An account from before Google was the only sign-in still has its GitHub sign-in on the server.
        let (social, _) = try await signedInStore(identities: github)
        XCTAssertEqual(social.identities, [], "The GitHub sign-in isn't listed")
        let settings = SheetHost(AccountSettings(social: social), size: CGSize(width: 700, height: 520))
        XCTAssertFalse(settings.labels.contains { $0.contains("GitHub") }, "\(settings.labels)")
        XCTAssertTrue(settings.labels.contains { $0.contains("Google") }, "\(settings.labels)")

        let (linked, _) = try await signedInStore(identities: [github, personal].joined(separator: ","))
        XCTAssertEqual(linked.identities.map(\.provider), ["google"])
        let linkedSettings = SheetHost(AccountSettings(social: linked), size: CGSize(width: 700, height: 520))
        XCTAssertFalse(linkedSettings.labels.contains { $0.contains("GitHub") }, "\(linkedSettings.labels)")
    }

    /// A server that offers only GitHub offers no sign-in the app uses: first run says sign-in is unavailable.
    func testAServerWithOnlyGitHubOffersNoDoor() async throws {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"],"setup_version":1}"#) }
        let social = signedOutStore()
        await social.refresh()
        XCTAssertFalse(social.signInSupported)
        XCTAssertNil(social.signIn(open: { _ in true }))
        let wizard = SheetHost(CowchatSetupWizard(social: social, onLocal: {}, onOpenStarter: { _ in false }),
                               size: CGSize(width: 900, height: 640))
        XCTAssertEqual(wizard.labels, [])
        XCTAssertTrue(server.calls("POST", "/auth/social/start").isEmpty)
    }

    // MARK: The browser step

    /// Answers the browser step's start at `route` and its exchange with `exchange`, and gives the `open` that returns
    /// from the browser as Google's page does once the person picks an account.
    private func serveBrowserStep(start route: String, exchange: (Int, String)) -> (URL) -> Bool {
        let port = Locked(0)
        server.routes["POST \(route)"] = { body in
            port.value = body["callback_port"] as? Int ?? 0
            return (200, #"{"request_id":"request","authorization_url":"https://accounts.google.com/o/oauth2/v2/auth","expires_in":600}"#)
        }
        server.routes["POST /auth/social/exchange"] = { _ in exchange }
        let code = String(repeating: "b", count: 64)
        return { url in
            XCTAssertEqual(url.host, "accounts.google.com")
            Task.detached {
                let callback = URL(string: "http://127.0.0.1:\(port.value)/cowchat/oauth?request_id=request&completion_code=\(code)")!
                _ = try? await URLSession.shared.data(from: callback)
            }
            return true
        }
    }

    /// The hooks' key for `me` and a session file, as a Mac whose agents are connected has them.
    private func saveHooksKey(account: String = "me") throws {
        try keyFile.save(apiKey: "csoc_hooks", endpoint: server.endpoint, accountID: account, agentID: "bot",
                         expiresAt: "2099-01-01T00:00:00+00:00")
        let session = folder.appendingPathComponent("sessions/a.json")
        try FileManager.default.createDirectory(at: session.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: session)
    }

    /// The hooks' key and its session file are as `saveHooksKey` left them, and the server was asked to revoke nothing.
    private func assertHooksKept(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_hooks", file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("sessions/a.json").path),
                      "The sessions keep running", file: file, line: line)
        XCTAssertTrue(server.calls("DELETE", "/social/v1/credentials").isEmpty, file: file, line: line)
    }

    // MARK: Verify with Google

    /// Verify with Google starts at its own route with the device key, comes back with the account and no key, and
    /// changes nothing on this Mac: the device key, the saved sign-in and the hooks' keys stay.
    func testVerifyKeepsTheDeviceKeyAndTheHooksKeys() async throws {
        try saveHooksKey()
        let (social, credentials) = try await signedInStore(identities: personal)
        let saved = credentials.values
        let session = social.savedSession
        var changes = 0
        social.onSessionChanged = { _ in changes += 1 }
        let open = serveBrowserStep(start: "/auth/social/verify/start", exchange: (200, #"{"status":"complete","account":\#(meJSON)}"#))

        let verifying = social.verifyGoogle(open: open)
        XCTAssertTrue(social.isVerifying)
        await verifying?.value

        XCTAssertEqual(server.calls("POST", "/auth/social/verify/start").map(\.key), ["csoc_device"])
        XCTAssertEqual(server.calls("POST", "/auth/social/verify/start").first?.body["provider"] as? String, "google")
        XCTAssertTrue(server.calls("POST", "/auth/social/start").isEmpty, "Never the ordinary start route")
        XCTAssertEqual(server.calls("POST", "/auth/social/exchange").count, 1)
        XCTAssertFalse(social.isVerifying)
        XCTAssertNil(social.googleFailure)
        XCTAssertEqual(social.phase, .signedIn)
        XCTAssertEqual(social.savedSession, session, "Same device key and scope")
        XCTAssertEqual(credentials.values, saved, "The saved sign-in isn't rewritten")
        XCTAssertEqual(changes, 0)
        try assertHooksKept()
    }

    /// A Google account this Cowchat account doesn't have comes back 409 `identity_not_linked`: Settings says so in one
    /// line, nothing changes, and no link is tried.
    func testVerifyWithAGoogleAccountNotLinkedShowsTheLineAndChangesNothing() async throws {
        try saveHooksKey()
        let (host, social) = try await settings(identities: personal)
        XCTAssertTrue(host.labels.contains("Verify with Google"), "\(host.labels)")
        let session = social.savedSession
        var changes = 0
        social.onSessionChanged = { _ in changes += 1 }
        let open = serveBrowserStep(start: "/auth/social/verify/start", exchange: (409, #"{"error":"identity_not_linked"}"#))

        await social.verifyGoogle(open: open)?.value

        XCTAssertEqual(social.googleFailure, "That Google account isn't linked to this Cowchat account.")
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(server.calls("POST", "/auth/social/start").isEmpty, "Never tried again as a link")
        XCTAssertEqual(social.phase, .signedIn)
        XCTAssertEqual(social.savedSession, session)
        XCTAssertEqual(social.identities.map(\.subject), ["google-personal"])
        XCTAssertEqual(changes, 0)
        try assertHooksKept()
        host.settle()
        XCTAssertTrue(try host.action("Verify with Google").isEnabled, "Verify can be tried again")
        try host.snapshot("settings-account-not-linked")
        try scrollToEnd(host)
        try host.snapshot("settings-account-not-linked-end")
    }

    /// A server from before Verify with Google doesn't know its route: Settings says the server needs an update, and
    /// Verify never falls back to the ordinary start, which that server would take as a link.
    func testVerifyOnAnOlderServerNeverFallsBackToALink() async throws {
        let (social, _) = try await signedInStore(identities: personal)
        await social.verifyGoogle(open: { _ in XCTFail("No page opens"); return true })?.value
        XCTAssertEqual(server.calls("POST", "/auth/social/verify/start").count, 1)
        XCTAssertTrue(server.calls("POST", "/auth/social/start").isEmpty)
        XCTAssertEqual(social.googleFailure, SocialStore.verifyUnsupportedLine)
        XCTAssertEqual(social.phase, .signedIn)
    }

    // MARK: Link another Google account

    /// With a Google sign-in already, Settings still offers to link another, which is how a person signed in with a
    /// personal account adds their work one. Linking keeps the hooks' keys and lists both.
    func testLinkAnotherGoogleAccountAppearsWhenAGoogleIdentityExists() async throws {
        try saveHooksKey()
        let (host, social) = try await settings(identities: personal)
        XCTAssertEqual(host.labels.filter { ["Link another Google account", "Verify with Google", "Sign out"].contains($0) },
                       ["Link another Google account", "Verify with Google", "Sign out"])
        XCTAssertTrue(try host.action("Link another Google account").isEnabled)
        try host.snapshot("settings-account")

        let open = serveBrowserStep(start: "/auth/social/start",
                                    exchange: (200, #"{"status":"complete","device_key":"csoc_linked","account":\#(meJSON)}"#))
        serveAccount(identities: [personal, work].joined(separator: ","))
        await social.linkGoogle(open: open)?.value

        XCTAssertEqual(server.calls("POST", "/auth/social/start").map(\.key), ["csoc_device"], "A link sends the key")
        XCTAssertNil(social.googleFailure)
        XCTAssertEqual(social.savedSession?.account.id, "me")
        XCTAssertEqual(social.savedSession?.deviceKey, "csoc_linked")
        XCTAssertEqual(social.identities.map(\.subject), ["google-personal", "google-work"], "One row per subject")
        try assertHooksKept()
        host.settle()
        XCTAssertTrue(host.labels.contains("Link another Google account"), "Still offered with two")
        try assertShownWithoutScrolling(["Verify with Google", "Sign out"], in: host)
        try host.snapshot("settings-account-two-google")
    }

    /// Each button labelled in `labels` shows at Settings' size as it opens, unscrolled: outside the page's scroll view,
    /// or inside its visible part.
    private func assertShownWithoutScrolling<Content: View>(_ labels: [String], in host: SheetHost<Content>,
                                                            file: StaticString = #filePath, line: UInt = #line) throws {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(host.view).first, file: file, line: line)
        let document = try XCTUnwrap(scroll.documentView, file: file, line: line)
        for label in labels {
            let button = try XCTUnwrap(SheetHost<Content>.actionViews(in: host.view).first { $0.label == label },
                                       "No \(label)", file: file, line: line)
            XCTAssertTrue(host.view.bounds.contains(button.convert(button.bounds, to: host.view)), label,
                          file: file, line: line)
            if button.isDescendant(of: document) {
                XCTAssertTrue(scroll.documentVisibleRect.contains(button.convert(button.bounds, to: document)),
                              "\(label) is below the fold", file: file, line: line)
            }
        }
    }

    /// Two Google sign-ins with the same name, a personal and a work account, are told apart by the email `GET
    /// /social/v1/me` now gives each (commit ec4c86f). One the server has no email for still shows its name.
    func testEachGoogleSignInShowsItsEmail() async throws {
        let personal = #"{"provider":"google","subject":"google-personal","label":"Chad DePue","email":"chad@gmail.example","hosted_domain":null}"#
        let work = #"{"provider":"google","subject":"google-work","label":"Chad DePue","email":"chad@cowboy.example","hosted_domain":"cowboy.example"}"#
        let (host, social) = try await settings(identities: [personal, work].joined(separator: ","))
        XCTAssertEqual(social.identities.map(AccountSettings.detail(of:)), ["chad@gmail.example", "chad@cowboy.example"])
        XCTAssertEqual(AccountSettings.detail(of: SocialMe.Identity(provider: "google", subject: "old", label: "Chad DePue")),
                       "Chad DePue", "No email from an older server")
        XCTAssertTrue(host.labels.contains("Link another Google account"), "\(host.labels)")
        try assertShownWithoutScrolling(["Verify with Google", "Sign out"], in: host)
        try host.snapshot("settings-account-emails")
    }

    /// An account with no Google sign-in yet, as one from before Google was the only sign-in, links a Google account
    /// and has nothing to verify.
    func testAnAccountWithoutGoogleLinksOneAndHasNothingToVerify() async throws {
        let (host, _) = try await settings(identities: github)
        XCTAssertTrue(host.labels.contains("Link a Google account"), "\(host.labels)")
        XCTAssertFalse(host.labels.contains("Verify with Google"))
        XCTAssertFalse(host.labels.contains("Link another Google account"))
    }

    // MARK: Signing in after the device key expires

    /// `me` signed in on a workspace that has finished first run, whose server now refuses the device key as it does
    /// once the key's 30 days are up.
    private func expiredWorkspace(defaults: UserDefaults,
                                  connection: QuietConnection? = nil) async throws -> WorkspaceStore {
        serveAccount(identities: personal)
        server.routes["GET /social/v1/me"] = { _ in (401, #"{"error":"unauthorized"}"#) }
        let workspace = try AccountWorkspace.make(server: server, keyFile: keyFile, accountConnection: connection,
                                                  defaults: defaults,
                                                  credentials: try .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        workspace.firstRun.setUp()
        workspace.firstRun.recordOnboarding(done: true)
        await workspace.social.refresh()
        XCTAssertTrue(workspace.social.signInExpired)
        XCTAssertEqual(workspace.social.phase, .signedIn)
        return workspace
    }

    /// The same account signing in again over an expired sign-in, from Settings and with no sign-out: its new device key
    /// replaces the old one, and the hooks' key and their sessions stay, since they are this account's.
    func testASignInAfterExpiryKeepsTheHooksKeysForTheSameAccount() async throws {
        try saveHooksKey()
        let defaults = try AccountWorkspace.defaults(for: self)
        let workspace = try await expiredWorkspace(defaults: defaults)
        let social = workspace.social
        let host = settingsHost(workspace)
        XCTAssertTrue(host.labels.contains("Sign in with Google"), "\(host.labels)")
        XCTAssertFalse(host.labels.contains("Verify with Google"))
        XCTAssertFalse(host.labels.contains("Link another Google account"), "A link needs a working key")
        try host.snapshot("settings-account-expired")

        let open = serveBrowserStep(start: "/auth/social/start",
                                    exchange: (200, #"{"status":"complete","device_key":"csoc_renewed","account":\#(meJSON)}"#))
        serveAccount(identities: personal)
        let signingIn = social.signIn(open: open)
        XCTAssertNotNil(signingIn, "No sign-out first")
        XCTAssertEqual(social.phase, .signedIn, "The account's pages stay while the browser is out")
        XCTAssertTrue(social.isSigningInAgain)
        await signingIn?.value

        XCTAssertEqual(server.calls("POST", "/auth/social/start").map(\.key), [nil], "A sign-in sends no key")
        XCTAssertEqual(social.savedSession?.account.id, "me")
        XCTAssertEqual(social.savedSession?.deviceKey, "csoc_renewed")
        XCTAssertFalse(social.signInExpired)
        XCTAssertNil(social.googleFailure)
        XCTAssertEqual(social.phase, .signedIn)
        try assertHooksKept()
        XCTAssertTrue(server.calls("POST", "/social/v1/logout").isEmpty)
        XCTAssertEqual(workspace.firstRun.step, .agents, "First run stays where it was")
        XCTAssertEqual(defaults.integer(forKey: CowchatOnboarding.completedVersionKey), CowchatOnboarding.currentVersion)
        host.settle()
        XCTAssertTrue(host.labels.contains("Verify with Google"), "\(host.labels)")
    }

    /// An account connection that lists two of the account's rooms.
    private func twoRooms() -> QuietConnection {
        let connection = QuietConnection()
        connection.rooms = ["waiting-room", "design"].map { id in
            Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-18T15:00:00Z",
                 createdBy: nil, visibility: "private", lastActivity: nil, memberCount: nil, encrypted: false)
        }
        return connection
    }

    /// The account's two rooms, the second open with a draft and the first holding one.
    private func draftInTwoRooms(_ store: ChatStore) async throws {
        for _ in 0..<400 where store.rooms.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let rooms = store.rooms.sorted { $0.id > $1.id }
        XCTAssertEqual(rooms.map(\.id), ["waiting-room", "design"])
        await store.select(room: rooms[0])
        store.draft = "Can you check the build on fee-ledger?"
        await store.select(room: rooms[1])
        store.draft = "Half a thought"
    }

    /// The drafts `draftInTwoRooms` left are where it left them.
    private func assertDraftsKept(_ store: ChatStore, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !store.connectionStatus.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(store.connectionStatus.isConnected, "Connected again with the new key", file: file, line: line)
        XCTAssertEqual(store.selectedRoomID, "design", file: file, line: line)
        XCTAssertEqual(store.draft, "Half a thought", file: file, line: line)
        guard let other = store.rooms.first(where: { $0.id == "waiting-room" }) else {
            return XCTFail("The rooms stay", file: file, line: line)
        }
        await store.select(room: other)
        XCTAssertEqual(store.draft, "Can you check the build on fee-ledger?", file: file, line: line)
    }

    /// Drafts typed before the sign-in expired, such as one waiting for a teammate's approval, survive signing in again
    /// as the same account: the account's connection, its rooms and its drafts stay, and only its key is new.
    func testASignInAfterExpiryKeepsTheAccountsConnectionAndDrafts() async throws {
        let workspace = try await expiredWorkspace(defaults: try AccountWorkspace.defaults(for: self),
                                                   connection: twoRooms())
        let social = workspace.social
        let store = try XCTUnwrap(workspace.accountGlobal)
        let scope = social.savedSession?.scopeId
        try await draftInTwoRooms(store)
        workspace.show(.team)

        let open = serveBrowserStep(start: "/auth/social/start",
                                    exchange: (200, #"{"status":"complete","device_key":"csoc_renewed","account":\#(meJSON)}"#))
        serveAccount(identities: personal)
        await social.signIn(open: open)?.value

        XCTAssertEqual(social.savedSession?.deviceKey, "csoc_renewed")
        XCTAssertEqual(social.savedSession?.scopeId, scope, "The same account keeps its scope")
        XCTAssertTrue(workspace.accountGlobal === store, "The account's connection stays")
        XCTAssertEqual(store.connectionProfile.apiKey, "csoc_renewed", "It uses the new key")
        XCTAssertEqual(workspace.page, .team, "The page stays")
        try await assertDraftsKept(store)
    }

    /// Linking another Google account gives the same account a new key, and keeps its connection and drafts too.
    func testLinkingAnotherGoogleAccountKeepsTheAccountsDrafts() async throws {
        serveAccount(identities: personal)
        let workspace = try AccountWorkspace.make(server: server, keyFile: keyFile, accountConnection: twoRooms(),
                                                  credentials: try .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        let store = try XCTUnwrap(workspace.accountGlobal)
        try await draftInTwoRooms(store)

        let open = serveBrowserStep(start: "/auth/social/start",
                                    exchange: (200, #"{"status":"complete","device_key":"csoc_linked","account":\#(meJSON)}"#))
        serveAccount(identities: [personal, work].joined(separator: ","))
        await workspace.social.linkGoogle(open: open)?.value

        XCTAssertEqual(workspace.social.savedSession?.deviceKey, "csoc_linked")
        XCTAssertTrue(workspace.accountGlobal === store, "The account's connection stays")
        XCTAssertEqual(store.connectionProfile.apiKey, "csoc_linked")
        try await assertDraftsKept(store)
    }

    /// Another account signing in over an expired sign-in switches accounts as Sign out and then signing in do: the old
    /// account's hooks' key and sessions leave this Mac, the server is asked with the old sign-in to revoke the key, a
    /// key it can't revoke is kept for the retry, and first run starts over.
    func testASignInAfterExpiryAsAnotherAccountSwitchesAccounts() async throws {
        try saveHooksKey()
        let defaults = try AccountWorkspace.defaults(for: self)
        let workspace = try await expiredWorkspace(defaults: defaults)
        let social = workspace.social
        // The old device key has expired, so the server refuses what it asks, as it would after Sign out.
        server.routes["DELETE /social/v1/credentials"] = { _ in (401, #"{"error":"unauthorized"}"#) }
        server.routes["POST /social/v1/logout"] = { _ in (401, #"{"error":"unauthorized"}"#) }
        let other = #"{"id":"other","handle":"renzo","display_name":"Renzo Bianchi"}"#
        let open = serveBrowserStep(start: "/auth/social/start",
                                    exchange: (200, #"{"status":"complete","device_key":"csoc_other","account":\#(other)}"#))
        serveAccount(other, identities: work)
        let oldStore = try XCTUnwrap(workspace.accountGlobal)
        let oldScope = social.savedSession?.scopeId

        await social.signIn(open: open)?.value

        XCTAssertFalse(workspace.accountGlobal === oldStore, "Another account gets a connection of its own")
        XCTAssertNotEqual(social.savedSession?.scopeId, oldScope)
        XCTAssertEqual(social.savedSession?.account.id, "other")
        XCTAssertEqual(social.savedSession?.deviceKey, "csoc_other")
        XCTAssertEqual(social.phase, .signedIn)
        XCTAssertFalse(social.signInExpired)
        XCTAssertNil(try keyFile.load(), "The old account's hooks' key left this Mac")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("sessions/a.json").path))
        let revokes = server.calls("DELETE", "/social/v1/credentials")
        XCTAssertEqual(revokes.map { $0.body["api_key"] as? String }, ["csoc_hooks"])
        XCTAssertEqual(revokes.map(\.key), ["csoc_device"], "Asked with the old sign-in, as Sign out asks")
        XCTAssertEqual(keyFile.signedOutKeys(endpoint: server.endpoint, accountID: "me"), ["csoc_hooks"],
                       "Kept for the retry, as Sign out keeps it")
        XCTAssertEqual(server.calls("POST", "/social/v1/logout").map(\.key), ["csoc_device"])
        XCTAssertEqual(workspace.firstRun.step, .login, "First run starts over, as after Sign out")
        XCTAssertEqual(defaults.integer(forKey: CowchatOnboarding.completedVersionKey), 0)
    }

    /// Signed in with a key that still works, Settings offers Verify, not a sign-in, and a sign-in can't start.
    func testASignedInAccountWhoseKeyWorksCannotSignInAgain() async throws {
        let (social, _) = try await signedInStore(identities: personal)
        XCTAssertFalse(social.signInExpired)
        XCTAssertNil(social.signIn(open: { _ in XCTFail("No page opens"); return true }))
        XCTAssertTrue(server.calls("POST", "/auth/social/start").isEmpty)
    }
}

/// A value read and written from the account server's thread and the test's.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
