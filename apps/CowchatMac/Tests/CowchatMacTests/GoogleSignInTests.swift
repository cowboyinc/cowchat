import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Google is the only sign-in (Google teams plan, T1): first run, a friend's invitation and Settings offer Google alone,
/// even on a server that still lists GitHub.
@MainActor
final class GoogleSignInTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!

    override func setUp() async throws {
        server = AccountServer()
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github","google"],"setup_version":1}"#) }
    }

    override func tearDown() async throws {
        server.close()
    }

    private func signedOutStore() -> SocialStore {
        SocialStore(endpoint: server.endpoint, credentials: AccountCredentials(), session: server.session,
                    hostedCredentialFile: .temporary())
    }

    /// `me` signed in, with `identities` as the server lists them.
    private func signedInStore(identities: String) async throws -> SocialStore {
        let account = #"{"id":"me","handle":"chad","display_name":"Chad DePue"}"#
        server.routes["GET /social/v1/me"] = { _ in (200, #"{"account":\#(account),"identities":[\#(identities)]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations",
                     "rooms": "rooms", "agents": "agents"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/setup"] = { _ in (200, #"{"setup":null}"#) }
        let social = SocialStore(endpoint: server.endpoint, credentials: try AccountCredentials.signedIn(me, endpoint: server.endpoint),
                                 session: server.session, hostedCredentialFile: .temporary())
        await social.refresh()
        return social
    }

    private let github = #"{"provider":"github","subject":"github-1","label":"chadd"}"#
    private let personal = #"{"provider":"google","subject":"google-personal","label":"Chad DePue"}"#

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
        let social = try await signedInStore(identities: github)
        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(social.identities, [], "The GitHub sign-in isn't listed")
        let settings = SheetHost(AccountSettings(social: social, signOut: {}), size: CGSize(width: 700, height: 520))
        XCTAssertFalse(settings.labels.contains { $0.contains("GitHub") }, "\(settings.labels)")
        XCTAssertTrue(settings.labels.contains { $0.contains("Google") }, "\(settings.labels)")

        let linked = try await signedInStore(identities: [github, personal].joined(separator: ","))
        XCTAssertNil(linked.errorMessage)
        XCTAssertEqual(linked.identities.map(\.provider), ["google"])
        let linkedSettings = SheetHost(AccountSettings(social: linked, signOut: {}), size: CGSize(width: 700, height: 520))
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
}
