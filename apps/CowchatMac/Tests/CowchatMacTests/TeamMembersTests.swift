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
    private var server: AccountServer!
    /// Patrick's role, and every member with theirs, as the Team route sends them.
    private let role = Shared("admin")
    private let roster = Shared<[(id: String, role: String)]>([("patrick", "admin"), ("nico", "member"),
                                                               ("adrian", "admin")])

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
        let accounts = [patrick, nico, adrian]
        server.routes["GET /social/v1/team"] = { [json, nico, role, roster] _ in
            let members = roster.value.compactMap { entry in
                accounts.first { $0.id == entry.id }.map { #"{"account":\#(json($0)),"role":"\#(entry.role)"}"# }
            }
            let admin = role.value == "admin" ? #","members":[\#(members.joined(separator: ","))],"removed":[]"# : ""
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

    /// An admin sees every member under the sessions: Make admin for a member, Remove for anyone but himself, and his
    /// own row with neither. Each goes to its T2 route with his key, and the list shows what the server then holds.
    func testAnAdminSeesTheMembersWithRemoveAndMakeAdmin() async throws {
        server.routes["POST /social/v1/teams/team-id/members/nico/admin"] = { [roster] _ in
            roster.value = roster.value.map { $0.id == "nico" ? ("nico", "admin") : $0 }
            return (200, #"{"ok":true}"#)
        }
        server.routes["DELETE /social/v1/teams/team-id/members/adrian"] = { [roster] _ in
            roster.value.removeAll { $0.id == "adrian" }
            return (200, #"{"ok":true}"#)
        }
        let workspace = try await signedIn()
        XCTAssertEqual(workspace.team.members?.map(\.id), ["patrick", "nico", "adrian"])
        let host = try page(workspace)
        XCTAssertTrue(host.labels.contains("Message fee-ledger, Codex"), "The sessions stay: \(host.labels)")
        XCTAssertEqual(try namedActions("Patrick Mandia, @patrick, admin", in: host), [], "Nothing on his own row")
        XCTAssertEqual(try namedActions("Nico Park, @nico", in: host), ["Make admin", "Remove"])
        XCTAssertEqual(try namedActions("Adrian Kenny, @adrian, admin", in: host), ["Remove"])
        try host.snapshot("team-admin")

        try host.perform("Make admin", on: "Nico Park, @nico")
        try await until { workspace.team.members?.first { $0.id == "nico" }?.isAdmin == true }
        XCTAssertEqual(server.calls("POST", "/social/v1/teams/team-id/members/nico/admin").map(\.key), ["csoc_device"])
        host.settle()
        XCTAssertEqual(try namedActions("Nico Park, @nico, admin", in: host), ["Remove"])

        try host.perform("Remove", on: "Adrian Kenny, @adrian, admin")
        try await until { workspace.team.members?.count == 2 }
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/members/adrian").map(\.key), ["csoc_device"])
        XCTAssertNil(workspace.team.memberFailure)
        host.settle()
        XCTAssertFalse(host.labels.contains { $0.hasPrefix("Adrian Kenny") })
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
        await workspace.team.perform(.remove, on: nicoMember, social: workspace.social)
        XCTAssertEqual(server.calls("DELETE", "/social/v1/teams/team-id/members/nico").count, 1)
        XCTAssertEqual(workspace.team.memberFailure, "Couldn't remove Nico Park. forbidden")
        XCTAssertNil(workspace.team.members, "No longer an admin, so no list")
    }
}
