import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// An admin's Members list on the Team page, on a fake account server with the T2 report's routes (Google teams plan,
/// T3): every member with Remove and Make admin, and nothing of it for an ordinary member.
@MainActor
final class TeamMembersTests: XCTestCase {
    private let patrick = SocialAccount(id: "patrick", handle: "patrick", displayName: "Patrick Mandia")
    private let nico = SocialAccount(id: "nico", handle: "nico", displayName: "Nico Park")
    private let adrian = SocialAccount(id: "adrian", handle: "adrian", displayName: "Adrian Kenny")
    private let theo = SocialAccount(id: "theo", handle: "theo", displayName: "Theo Lane")
    private var server: AccountServer!
    /// Patrick's role, and every member with theirs, as the Team route sends them.
    private let role = Shared("admin")
    private let roster = Shared<[(id: String, role: String)]>([("patrick", "admin"), ("nico", "member"),
                                                               ("adrian", "admin")])
    /// The people an admin removed, as the Team route sends them to an admin.
    private let removed = Shared<[String]>([])

    override func setUp() async throws {
        server = AccountServer()
    }

    override func tearDown() async throws { server.close() }

    nonisolated private func json(_ account: SocialAccount) -> String {
        #"{"id":"\#(account.id)","handle":"\#(account.handle)","display_name":"\#(account.displayName)"}"#
    }

    /// Patrick signed in, whose team page lists Nico's one session, and every member when Patrick is an admin.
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
        let accounts = [patrick, nico, adrian, theo]
        server.routes["GET /social/v1/team"] = { [json, nico, role, roster, removed] _ in
            let members = roster.value.compactMap { entry in
                accounts.first { $0.id == entry.id }.map { #"{"account":\#(json($0)),"role":"\#(entry.role)"}"# }
            }
            let gone = removed.value.compactMap { id in accounts.first { $0.id == id }.map(json) }
            let admin = role.value == "admin"
                ? #","members":[\#(members.joined(separator: ","))],"removed":[\#(gone.joined(separator: ","))]"# : ""
            return (200, #"""
            {"team":{"id":"team-id","name":"Cowboy","domain":"cowboy.example","role":"\#(role.value)"},"sharing":true,
             "people":[{"account":\#(json(nico)),"sessions":[{"id":"session:codex","harness":"codex",
               "reads_admitted_seq":true,"folder":"dashboard","branch":"nico/fee-ledger","state":"idle",
               "started_at":"2026-12-18T15:00:00+00:00","room":null,"pull_request":null,"pull_request_at":null,
               "repository":null}]}]\#(admin)}
            """#)
        }
        let workspace = try AccountWorkspace.make(server: server, credentials: .signedIn(patrick, endpoint: server.endpoint),
                                                  test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        await workspace.team.refresh(social: workspace.social)
        return workspace
    }

    private func page(_ workspace: WorkspaceStore) throws -> SheetHost<some View> {
        let host = SheetHost(TeamPage(team: workspace.team, account: try XCTUnwrap(workspace.accountGlobal))
            .environmentObject(workspace)
            .background(SemanticColor.surface500), size: CGSize(width: 1080 - 288, height: 560))
        host.settle(for: 0.2)
        return host
    }

    /// The named actions of the element labelled `label`, its right-click menu's items for a screen reader.
    private func namedActions<Content: View>(_ label: String, in host: SheetHost<Content>) throws -> [String] {
        let view = try XCTUnwrap(SheetHost<Content>.actionViews(in: host.view).first { $0.label == label },
                                 "No \(label) in \(host.labels)")
        return view.accessibilityCustomActions()?.map(\.name) ?? []
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    /// An admin sees every member under the sessions: Make admin and Remove for a member, Remove admin and not Remove for
    /// another admin, since the server refuses to remove one, and nothing on his own row. Each goes to its route with
    /// his key, and the list shows what the server then holds.
    func testAnAdminSeesMakeAdminAndRemoveForAMemberAndRemoveAdminForAnAdmin() async throws {
        server.routes["POST /social/v1/teams/team-id/members/nico/admin"] = { [roster] _ in
            roster.value = roster.value.map { $0.id == "nico" ? ("nico", "admin") : $0 }
            return (200, #"{"ok":true}"#)
        }
        server.routes["DELETE /social/v1/teams/team-id/members/adrian/admin"] = { [roster] _ in
            roster.value = roster.value.map { $0.id == "adrian" ? ("adrian", "member") : $0 }
            return (200, #"{"ok":true}"#)
        }
        let workspace = try await signedIn()
        XCTAssertEqual(workspace.team.members?.map(\.id), ["patrick", "nico", "adrian"])
        let host = try page(workspace)
        XCTAssertTrue(host.labels.contains("Message fee-ledger, Codex"), "The sessions stay: \(host.labels)")
        XCTAssertEqual(try namedActions("Patrick Mandia, @patrick, admin", in: host), [], "Nothing on his own row")
        XCTAssertEqual(try namedActions("Nico Park, @nico", in: host), ["Make admin", "Remove"])
        XCTAssertEqual(try namedActions("Adrian Kenny, @adrian, admin", in: host), ["Remove admin"])

        try host.perform("Make admin", on: "Nico Park, @nico")
        try await until { workspace.team.members?.first { $0.id == "nico" }?.isAdmin == true }
        XCTAssertEqual(server.calls("POST", "/social/v1/teams/team-id/members/nico/admin").map(\.key), ["csoc_device"])
        host.settle()
        XCTAssertEqual(try namedActions("Nico Park, @nico, admin", in: host), ["Remove admin"])

        try host.perform("Remove admin", on: "Adrian Kenny, @adrian, admin")
        try await until { workspace.team.members?.first { $0.id == "adrian" }?.isAdmin == false }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian/admin").map(\.key),
                       ["csoc_device"])
        XCTAssertTrue(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian").isEmpty)
        XCTAssertNil(workspace.team.memberFailure)
        host.settle()
        XCTAssertEqual(try namedActions("Adrian Kenny, @adrian", in: host), ["Make admin", "Remove"])
    }

    /// Remove asks first, in the member's row, which opens to one sentence saying it removes the person and ends their
    /// conversations, with Cancel and Remove. Cancel closes it and removes no one. Once removed, the person is on the
    /// admin's Removed list, whose Readmit lets them back.
    func testRemoveAsksFirstInTheRowAndTheRemovedListReadmits() async throws {
        roster.value = [("patrick", "admin"), ("nico", "member"), ("adrian", "member")]
        removed.value = ["theo"]
        server.routes["DELETE /social/v1/teams/team-id/members/adrian"] = { [roster, removed] _ in
            roster.value.removeAll { $0.id == "adrian" }
            removed.value.append("adrian")
            return (200, #"{"ok":true}"#)
        }
        server.routes["DELETE /social/v1/teams/team-id/exclusions/theo"] = { [roster, removed] _ in
            removed.value.removeAll { $0 == "theo" }
            roster.value.append(("theo", "member"))
            return (200, #"{"ok":true}"#)
        }
        let workspace = try await signedIn()
        XCTAssertEqual(workspace.team.removed?.map(\.id), ["theo"])
        let host = try page(workspace)
        XCTAssertTrue(host.labels.contains("Readmit Theo Lane"), "\(host.labels)")
        try host.snapshot("team-admin")

        try host.perform("Remove", on: "Adrian Kenny, @adrian")
        XCTAssertTrue(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian").isEmpty, "It asks first")
        XCTAssertNil(host.sheetTexts, "In the row, not an alert")
        XCTAssertTrue(host.labels.contains("Remove Adrian Kenny"), "\(host.labels)")
        let adrianMember = try XCTUnwrap(workspace.team.members?.first { $0.id == "adrian" })
        XCTAssertEqual(TeamPage.removalLine(for: adrianMember, team: workspace.team.team),
                       "This removes Adrian Kenny from Cowboy and ends their conversations.")
        try host.press("Cancel")
        host.settle()
        XCTAssertTrue(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian").isEmpty)
        XCTAssertEqual(workspace.team.members?.map(\.id), ["patrick", "nico", "adrian"], "Everyone stays")
        XCTAssertFalse(host.labels.contains("Remove Adrian Kenny"), "The row is closed: \(host.labels)")
        XCTAssertFalse(host.labels.contains("Cancel"))

        try host.perform("Remove", on: "Adrian Kenny, @adrian")
        try host.snapshot("team-remove-confirm")
        try host.press("Remove Adrian Kenny")
        try await until { workspace.team.removed?.map(\.id) == ["theo", "adrian"] }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian").map(\.key), ["csoc_device"])
        host.settle()
        XCTAssertFalse(host.labels.contains { $0.hasPrefix("Adrian Kenny, @adrian") })
        XCTAssertTrue(host.labels.contains("Readmit Adrian Kenny"))

        try host.press("Readmit Theo Lane")
        try await until { workspace.team.removed?.map(\.id) == ["adrian"] }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/exclusions/theo").map(\.key), ["csoc_device"])
        XCTAssertEqual(workspace.team.members?.map(\.id), ["patrick", "nico", "theo"])
        host.settle()
        try host.snapshot("team-removed")
    }

    /// Every row ends where the search field ends, 16 in from the end of the column of 600: Message and the state on a
    /// session row, and Readmit on a removed person's, whose row a member's is, with its ⋯ in Readmit's place. A
    /// section's last line of text sits 32 over the next head's title, as the header's sits over the list's.
    func testTheRowsEndWhereTheSearchEndsAndSectionsAreSpacedAsTheHeaderIs() async throws {
        removed.value = ["theo"]
        let workspace = try await signedIn()
        let host = try page(workspace)
        let end = PageLayout.listInset + TeamPage.columnWidth - 16
        // The header spans the rows and their insets, and its search ends 20 in from that.
        XCTAssertEqual(end, PageLayout.listInset * 2 + TeamPage.columnWidth - 20)
        XCTAssertEqual(try host.action("Readmit Theo Lane").frame.maxX, end, accuracy: 0.5)
        // Nico's one session is idle, so the state is as wide as its own word, and Message sits 16 before it.
        let idle = NSHostingView(rootView: Text("Idle").gallopText(.bodyS, color: SemanticColor.textTertiary))
            .fittingSize.width
        XCTAssertEqual(try host.action("Message fee-ledger, Codex").frame.maxX, end - (7 + 6 + idle) - 16, accuracy: 1)

        let session = try host.action("fee-ledger, Codex, repo dashboard, idle").frame
        let firstMember = try host.action("Patrick Mandia, @patrick, admin").frame
        XCTAssertEqual(firstMember.height, TeamRow.height, "Drawn as a session row is")
        XCTAssertEqual(TeamPage.sectionSpacing, 32 - 16 - TeamGroupHead.textInset)
        XCTAssertEqual(session.minY - firstMember.maxY, TeamPage.sectionSpacing + TeamGroupHead.height, accuracy: 0.5)
    }

    /// An ordinary member's page has no Members list, since the server sends no members. An admin whose role went
    /// meanwhile has Remove refused: the line says why, and the list goes with the next read.
    func testAMemberSeesNoMembersListAndARefusedActionSaysWhy() async throws {
        role.value = "member"
        let workspace = try await signedIn()
        XCTAssertNil(workspace.team.members)
        let member = try page(workspace)
        XCTAssertFalse(member.labels.contains { $0.contains(", @") }, "No member rows: \(member.labels)")
        XCTAssertTrue(member.labels.contains("Message fee-ledger, Codex"))
        try member.snapshot("team-member")

        role.value = "admin"
        await workspace.team.refresh(social: workspace.social)
        XCTAssertEqual(workspace.team.members?.count, 3)
        server.routes["DELETE /social/v1/teams/team-id/members/nico"] = { [role] _ in
            role.value = "member"
            return (403, #"{"error":"forbidden"}"#)
        }
        let nicoMember = try XCTUnwrap(workspace.team.members?.first { $0.id == "nico" })
        await workspace.team.perform(.remove, on: nicoMember.account, social: workspace.social)
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/members/nico").count, 1)
        XCTAssertEqual(workspace.team.memberFailure, "Couldn't remove Nico Park. forbidden")
        XCTAssertNil(workspace.team.members, "No longer an admin, so no list")
    }
}
