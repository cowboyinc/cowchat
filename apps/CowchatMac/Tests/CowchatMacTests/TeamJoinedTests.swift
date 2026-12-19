import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The Team page as the person's teams change (Google teams plan, fix round 1): a person who joined with sharing off
/// sees that they've joined and the switch, a person on no team sees a line of their own, the team field follows the
/// teams the person is on, and a team the person is taken off clears the page.
@MainActor
final class TeamJoinedTests: XCTestCase {
    private let patrick = SocialAccount(id: "patrick", handle: "patrick", displayName: "Patrick Mandia")
    private let nico = SocialAccount(id: "nico", handle: "nico", displayName: "Nico Park")
    private var server: AccountServer!
    /// The teams Patrick is on, by ID and name, as `GET /social/v1/teams` lists them.
    private let teams = Shared<[(id: String, name: String)]>([("cowboy", "Cowboy")])
    /// Patrick's own sharing, as the Team route says it.
    private let sharing = Shared(false)
    /// Whether Nico shares a session on each team.
    private let nicoShares = Shared(true)

    override func setUp() async throws {
        server = AccountServer()
    }

    override func tearDown() async throws { server.close() }

    nonisolated private func json(_ account: SocialAccount) -> String {
        #"{"id":"\#(account.id)","handle":"\#(account.handle)","display_name":"\#(account.displayName)"}"#
    }

    /// Patrick signed in. The Team route answers for the team its `team_id` names, or the first team, with Nico's one
    /// session named after the team when he shares, and 404 for a team Patrick isn't on.
    private func signedIn() async throws -> WorkspaceStore {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"]}"#) }
        server.routes["GET /social/v1/me"] = { [json, patrick] _ in
            (200, #"{"account":\#(json(patrick)),"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/inbox"] = { _ in (200, #"{"items":[],"next_cursor":null}"#) }
        server.routes["GET /social/v1/teams"] = { [teams] _ in
            let listed = teams.value.map {
                #"{"id":"\#($0.id)","name":"\#($0.name)","domain":"\#($0.id).example","role":"member"}"#
            }
            return (200, #"{"teams":[\#(listed.joined(separator: ","))],"left":[]}"#)
        }
        server.routes["GET /social/v1/team"] = { [json, nico, teams, sharing, nicoShares] query in
            let asked = query["team_id"] as? String
            guard let shown = asked.map({ id in teams.value.first { $0.id == id } }) ?? teams.value.first else {
                return asked == nil ? (200, #"{"team":null,"sharing":\#(sharing.value),"people":[]}"#)
                                    : (404, #"{"error":"not found"}"#)
            }
            let people = nicoShares.value ? #"""
                {"account":\#(json(nico)),"sessions":[{"id":"session:\#(shown.id)","harness":"codex",
                 "reads_admitted_seq":true,"folder":"\#(shown.id)","branch":"nico/\#(shown.id)-work","state":"idle",
                 "started_at":"2026-12-18T15:00:00+00:00","room":null,"pull_request":null,"pull_request_at":null,
                 "repository":null}]}
                """# : ""
            return (200, #"""
            {"team":{"id":"\#(shown.id)","name":"\#(shown.name)","domain":"\#(shown.id).example","role":"member"},
             "sharing":\#(sharing.value),"people":[\#(people)]}
            """#)
        }
        server.routes["PUT /social/v1/team/sharing"] = { [sharing] body in
            sharing.value = body["sharing"] as? Bool ?? sharing.value
            return (200, #"{"ok":true}"#)
        }
        let workspace = try AccountWorkspace.make(server: server,
                                                  credentials: .signedIn(patrick, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        await workspace.refreshPages()
        return workspace
    }

    private func page(_ workspace: WorkspaceStore) throws -> SheetHost<some View> {
        let host = SheetHost(TeamPage(team: workspace.team, account: try XCTUnwrap(workspace.accountGlobal))
            .environmentObject(workspace)
            .background(SemanticColor.surface500), size: CGSize(width: 1080 - 288, height: 480))
        host.settle(for: 0.2)
        return host
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    // MARK: Joined, and no team

    /// Patrick joined Cowboy, which turned his sharing off: the page says he's joined Cowboy and has the switch, above
    /// Nico's session. Turning it on asks nothing, and the head goes once he shares.
    func testAPersonWhoJoinedWithSharingOffSeesTheTeamAndTheSwitch() async throws {
        let workspace = try await signedIn()
        XCTAssertEqual(workspace.team.joinedTeam?.name, "Cowboy")
        XCTAssertNil(workspace.team.emptyLine)
        let host = try page(workspace)
        XCTAssertTrue(host.labels.contains(TeamSharingSwitch.title), "\(host.labels)")
        XCTAssertTrue(host.labels.contains("Message cowboy-work, Codex"), "Nico's session stays: \(host.labels)")
        try host.snapshot("team-joined")

        try host.press(TeamSharingSwitch.title)
        host.settle()
        XCTAssertNil(host.sheetTexts, "Turning it on asks nothing")
        XCTAssertFalse(host.labels.contains("Turn off"), "Nor in place")
        try await until { workspace.team.sharing == true }
        XCTAssertEqual(server.calls("PUT", "/social/v1/team/sharing").map { $0.body["sharing"] as? Bool }, [true])
        XCTAssertNil(workspace.team.joinedTeam)
        // The open page's accessibility list can keep a removed row for a while after it stops drawing it,
        // so the page is drawn afresh: it has no head once he shares.
        let fresh = try page(workspace)
        XCTAssertFalse(fresh.labels.contains(TeamSharingSwitch.title), "The head goes once he shares: \(fresh.labels)")
        XCTAssertTrue(fresh.labels.contains("Message cowboy-work, Codex"), "Nico's session stays: \(fresh.labels)")
    }

    /// With no one sharing, a person who joined still sees the head and the switch, a person who shares sees that no
    /// one on the team shares, and a person on no team sees that, a different line.
    func testNoTeamSaysSoApartFromATeamWhereNoOneShares() async throws {
        nicoShares.value = false
        let workspace = try await signedIn()
        XCTAssertNil(workspace.team.emptyLine, "The joined head shows")
        let joined = try page(workspace)
        XCTAssertTrue(joined.labels.contains(TeamSharingSwitch.title))
        try joined.snapshot("team-joined-empty")

        sharing.value = true
        await workspace.refreshPages()
        XCTAssertEqual(workspace.team.emptyLine, "No one on Cowboy is sharing live sessions.")

        teams.value = []
        await workspace.refreshPages()
        XCTAssertEqual(workspace.team.emptyLine, "You're not on a team.")
        let none = try page(workspace)
        try none.snapshot("team-no-team")
    }

    /// Turning the switch off in Settings › Agents asks first, under the switch, in one sentence saying it ends
    /// teammates' conversations with Patrick's sessions, with Cancel and Turn off. The switch stays on meanwhile. Cancel
    /// leaves it on and asks the server nothing; Turn off turns it off.
    func testTurningSharingOffAsksFirstUnderTheSwitch() async throws {
        sharing.value = true
        let workspace = try await signedIn()
        let host = SheetHost(SettingsView(isPresented: .constant(true))
            .environmentObject(SoftwareUpdater())
            .environmentObject(workspace)
            .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
        try host.press("Agents")
        host.settle()
        try host.press(TeamSharingSwitch.title)
        host.settle()
        XCTAssertNil(host.sheetTexts, "Under the switch, not an alert")
        XCTAssertTrue(host.labels.contains("Turn off"), "\(host.labels)")
        XCTAssertEqual(TeamSharingSwitch.offLine, "This ends any conversations teammates have with your sessions.")
        XCTAssertEqual(try switchValue(in: host), 1, "Still on while it asks")
        try host.press("Cancel")
        host.settle()
        XCTAssertTrue(server.calls("PUT", "/social/v1/team/sharing").isEmpty)
        XCTAssertEqual(workspace.team.sharing, true)
        XCTAssertEqual(try switchValue(in: host), 1)
        XCTAssertFalse(host.labels.contains("Turn off"), "Closed: \(host.labels)")

        try host.press(TeamSharingSwitch.title)
        host.settle(for: 0.2)
        // It opens under the fold of the page's scroll view, and scrolls itself into sight.
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(host.view).first)
        let document = try XCTUnwrap(scroll.documentView)
        for label in ["Cancel", "Turn off"] {
            let button = try XCTUnwrap(SheetHost<AnyView>.actionViews(in: host.view).first { $0.label == label })
            XCTAssertTrue(scroll.documentVisibleRect.contains(button.convert(button.bounds, to: document)),
                          "\(label) is below the fold")
        }
        try host.snapshot("settings-sharing-off-confirm")
        try host.press("Turn off")
        try await until { workspace.team.sharing == false }
        XCTAssertEqual(server.calls("PUT", "/social/v1/team/sharing").map { $0.body["sharing"] as? Bool }, [false])
    }

    /// The sharing switch's value as a screen reader reads it: 1 while on.
    private func switchValue<Content: View>(in host: SheetHost<Content>) throws -> NSNumber? {
        let element = try XCTUnwrap(SheetHost<Content>.actionViews(in: host.view).first { $0.label == TeamSharingSwitch.title })
        return element.accessibilityValue() as? NSNumber
    }

    // MARK: The team field

    /// A second team Patrick joins appears in the team field at the next poll. Taken off the team the page shows, its
    /// 404 clears that team's sessions at once, and the next poll shows the team he's still on.
    func testTheTeamsStayCurrentAndATeamThatGoesClearsThePage() async throws {
        sharing.value = true
        let workspace = try await signedIn()
        XCTAssertEqual(workspace.teams.teams.map(\.id), ["cowboy"])
        XCTAssertFalse(workspace.teams.hasChoice)

        teams.value = [("cowboy", "Cowboy"), ("district", "District")]
        await workspace.refreshPages()
        XCTAssertEqual(workspace.teams.teams.map(\.id), ["cowboy", "district"], "The new team is in the field")
        XCTAssertTrue(workspace.teams.hasChoice)

        workspace.teams.choose(try XCTUnwrap(workspace.teams.teams.last))
        try await until { workspace.team.team?.id == "district" }
        XCTAssertEqual(workspace.team.groups.flatMap(\.sessions).map(\.id), ["session:district"])

        // Taken off District while the page shows it.
        teams.value = [("cowboy", "Cowboy")]
        await workspace.team.refresh(social: workspace.social)
        XCTAssertTrue(workspace.team.groups.isEmpty, "District's sessions are gone")
        XCTAssertNil(workspace.team.team)
        XCTAssertNil(workspace.team.members)
        XCTAssertEqual(workspace.team.emptyLine, "You're not on a team.")

        await workspace.refreshPages()
        XCTAssertEqual(workspace.teams.teams.map(\.id), ["cowboy"])
        XCTAssertEqual(workspace.team.team?.id, "cowboy")
        XCTAssertEqual(workspace.team.groups.flatMap(\.sessions).map(\.id), ["session:cowboy"])
    }
}
