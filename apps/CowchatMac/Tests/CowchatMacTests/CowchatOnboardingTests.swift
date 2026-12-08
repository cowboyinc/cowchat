import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class CowchatOnboardingTests: XCTestCase {
    func testExistingUserIsNotInterruptedByUpgrade() throws {
        let (defaults, suiteName) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CowchatOnboarding.migrateExistingUser(defaults: defaults, hadExistingAgentID: true)

        XCTAssertEqual(
            defaults.integer(forKey: CowchatOnboarding.completedVersionKey),
            CowchatOnboarding.currentVersion
        )
        XCTAssertTrue(defaults.bool(forKey: CowchatOnboarding.migrationAttemptedKey))
    }

    func testFreshUserStillReceivesOnboarding() throws {
        let (defaults, suiteName) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CowchatOnboarding.migrateExistingUser(defaults: defaults, hadExistingAgentID: false)

        XCTAssertNil(defaults.object(forKey: CowchatOnboarding.completedVersionKey))
        XCTAssertTrue(defaults.bool(forKey: CowchatOnboarding.migrationAttemptedKey))
    }

    func testFreshUserWhoQuitsBeforeCompletionIsNotMigratedOnSecondLaunch() throws {
        let (defaults, suiteName) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CowchatOnboarding.migrateExistingUser(defaults: defaults, hadExistingAgentID: false)
        defaults.set("cowchat-mac-generated", forKey: "CowchatMac.agentID")
        CowchatOnboarding.migrateExistingUser(defaults: defaults, hadExistingAgentID: true)

        XCTAssertNil(defaults.object(forKey: CowchatOnboarding.completedVersionKey))
    }

    func testExplicitReplayChoiceIsNotOverridden() throws {
        let (defaults, suiteName) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(0, forKey: CowchatOnboarding.completedVersionKey)

        CowchatOnboarding.migrateExistingUser(defaults: defaults, hadExistingAgentID: true)

        XCTAssertEqual(defaults.integer(forKey: CowchatOnboarding.completedVersionKey), 0)
    }

    func testStarterNamePreviewsPreserveUnicodeAndBoundSuffixes() {
        XCTAssertEqual(SocialStarterNames.bot("Chad DePue"), "Chad_DePue_bot")
        XCTAssertEqual(SocialStarterNames.bot("  Renée • 李  "), "Renée_李_bot")
        XCTAssertEqual(SocialStarterNames.bot("🐄"), "Cowboy_bot")
        XCTAssertEqual(SocialStarterNames.bot(String(repeating: "é", count: 100)), String(repeating: "é", count: 70) + "_bot")
    }

    // MARK: The wait for the first session (plan B4)

    func testTheWaitNamesTheCommandOfEachConnectedAgent() {
        XCTAssertEqual(CowchatOnboarding.startLine(connected: [.claudeCode]), "Run claude in a project folder.")
        XCTAssertEqual(CowchatOnboarding.startLine(connected: [.codex]), "Run codex in a project folder.")
        XCTAssertEqual(CowchatOnboarding.startLine(connected: [.codex, .claudeCode]),
                       "Run claude or codex in a project folder.", "In the agents' order")
        XCTAssertNil(CowchatOnboarding.startLine(connected: []))
    }

    /// Skip on the agents step with nothing connected doesn't go on to wait for a session that can't come: first run
    /// ends on the Inbox.
    @MainActor
    func testSkipWithNoAgentConnectedEndsFirstRunOnTheInbox() async throws {
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        let server = AccountServer()
        defer { server.close() }
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"],"setup_version":1}"#) }
        server.routes["GET /social/v1/setup"] = { _ in
            (200, #"{"setup":{"agent_id":"bot","agent_name":"Chad_DePue_bot","agent":\#(bot),"bot_admitted":false}}"#)
        }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[]}"#) }
        let workspace = try AccountWorkspace.make(server: server, installer: FixtureAgentHookInstaller(),
                                                  credentials: .signedIn(me, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.loadSetup()
        XCTAssertNotNil(workspace.social.setup)
        // A room is open under the wizard, so the Inbox has to be shown for the test to see it.
        await workspace.select(room: Room(roomID: "r-old", name: "old", description: nil, parentID: nil,
                                          createdAt: "2026-12-07T10:00:00Z", createdBy: "me", visibility: "private",
                                          lastActivity: nil, memberCount: nil, encrypted: false),
                               on: .accountGlobal)
        XCTAssertNil(workspace.page)
        workspace.firstRun.setUp()
        XCTAssertEqual(workspace.firstRun.step, .agents)

        var completed = false
        let view = NSHostingView(rootView: CowchatOnboardingView { completed = true }.environmentObject(workspace))
        view.frame = NSRect(x: 0, y: 0, width: 1080, height: 740)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let deadline = Date().addingTimeInterval(3)
        var pressed = false
        while !pressed, Date() < deadline {
            view.layoutSubtreeIfNeeded()
            pressed = Self.press("Skip", in: view)
            if !pressed { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(pressed, "The agents step offers Skip while nothing is connected")
        while !completed, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }

        XCTAssertTrue(completed, "First run ends")
        XCTAssertEqual(workspace.page, .inbox)
        XCTAssertEqual(workspace.firstRun.step, .agents, "It never goes on to wait for a session")
        XCTAssertFalse(workspace.firstRun.waitsForFirstSession)
    }

    /// Presses the accessible button labelled `label` in `view`'s tree, as VoiceOver would.
    @MainActor
    private static func press(_ label: String, in view: NSView) -> Bool {
        if let button = view as? AccessibleActionOverlay.ActionView, button.label == label {
            return button.accessibilityPerformPress()
        }
        return view.subviews.contains { press(label, in: $0) }
    }

    private func freshDefaults() -> (UserDefaults, String) {
        let suiteName = "CowchatOnboardingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}
