import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The Team page as it is drawn (note 10 of Patrick's 8 Dec feedback): one column of 600 with no column labels, each
/// person's name over their rows, and rows as tall as the Inbox's text needs, with its seams.
@MainActor
final class TeamPageTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(json.utf8))
    }

    private func session(_ id: String, _ folder: String, _ branch: String, started: String, state: String = "idle",
                         room: String? = nil, pullRequest: (Int, String)? = nil, harness: String? = nil,
                         reads: Bool? = nil) -> String {
        var fields = [#""id":"\#(id)""#, #""folder":"\#(folder)""#, #""branch":"\#(branch)""#,
                      #""state":"\#(state)""#, #""started_at":"2026-12-08T\#(started):00.000Z""#,
                      #""repository":"cowboyinc/\#(folder)""#]
        if let room { fields.append(#""room":{"room_id":"\#(room)","name":"\#(room)"}"#) }
        if let harness { fields.append(#""harness":"\#(harness)""#) }
        if let reads { fields.append(#""reads_admitted_seq":\#(reads)"#) }
        if let (number, checks) = pullRequest {
            fields.append(#"""
            "pull_request":{"repository":"cowboyinc/\#(folder)","number":\#(number),"title":"Change \#(number)",
             "checks":"\#(checks)","additions":1,"deletions":1,"address":"https://github.com/cowboyinc/\#(folder)/pull/\#(number)"},
            "pull_request_at":"2026-12-08T\#(started):30.000Z"
            """#)
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func person(_ id: String, _ name: String, _ sessions: [String]) -> String {
        #"{"account":{"id":"\#(id)","handle":"\#(id)","display_name":"\#(name)"},"sessions":[\#(sessions.joined(separator: ","))]}"#
    }

    /// Three people: Adrian with one branch and a pull request, Nico with seven branches in every state, one with a
    /// long name, one on main with no repo or pull request, and Patrick, the viewer, whose two rows are in his rooms.
    private func reply() throws -> TeamReply {
        let adrian = person("adrian", "Adrian Kenny", [
            session("a1", "prototype-site", "adrian/onboarding", started: "15:50", pullRequest: (480, "passing")),
        ])
        let nico = person("nico", "Nico", [
            session("n1", "dashboard", "nico/fee-ledger", started: "16:50", state: "working", room: "fee-ledger",
                    pullRequest: (1806, "running")),
            session("n2", "cowboy", "nico/store-feed", started: "18:40", state: "prompt"),
            session("n3", "cowboy", "main", started: "15:00"),
            session("n4", "infra", "nico/reconcile-hosted-actor-payments-after-retries-and-backoff-in-the-runner",
                    started: "17:30", state: "working", pullRequest: (2210, "failing")),
        ] + (0..<3).map { session("nx\($0)", "infra", "nico/extra-\($0)", started: "14:0\($0)") })
        let patrick = person("patrick", "Patrick Mandia", [
            session("p1", "cowchat", "pmandia/unread-counts", started: "17:10", state: "working",
                    room: "session-unread-counts"),
            session("p2", "cowchat", "pmandia/team-page", started: "16:10", state: "prompt", room: "session-team-page",
                    pullRequest: (131, "passing")),
        ])
        return try decode(TeamReply.self,
                          #"{"sharing":true,"people":[\#([patrick, nico, adrian].joined(separator: ","))]}"#)
    }

    private func room(_ id: String) -> Room {
        Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-08T08:00:00Z", createdBy: nil,
             visibility: "private", lastActivity: "2026-12-08T10:00:00Z", memberCount: nil, encrypted: false)
    }

    /// The page on the window's card, with the account in Patrick's two session rooms and nothing of Nico's.
    private func host(width: CGFloat, query: String = "", reply given: TeamReply? = nil) throws
        -> (SheetHost<some View>, TeamStore) {
        let suite = "TeamPageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let workspace = WorkspaceStore(
            local: ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: .local),
            preferences: ConnectionProfilePreferences(defaults: defaults, credentialStore: AccountCredentials()),
            defaults: defaults, socialCredentials: AccountCredentials(), hostedCredentialFile: .temporary(),
            agentConnections: AgentConnections(installer: UnavailableAgentHookInstaller()))
        let account = ChatStore(connection: QuietConnection(), defaults: defaults, connectionProfile: .local)
        account.rooms = [room("session-unread-counts"), room("session-team-page")]
        let team = TeamStore()
        team.use(accountID: "patrick")
        team.receive(try given ?? reply())
        team.query = query
        let page = TeamPage(team: team, account: account)
            .environmentObject(workspace)
            .background(SemanticColor.surface500)
        return (SheetHost(page, size: CGSize(width: width, height: 1040)), team)
    }

    /// Only a row in one of the person's rooms is a button, as `TeamList.opensRoom` decides. It spans Team's column of
    /// 600, so its state sits near its name, 4 in from the card, is 70 tall for its name over its repo and pull
    /// request, and is 8 from the next row, where the Inbox's seam sits.
    func testOnlyRowsInThePersonsRoomsAreButtonsAndTheyAreInboxRows() throws {
        let (host, team) = try host(width: 1000)
        let patrick = try XCTUnwrap(team.groups.last)
        let rows = patrick.sessions.map(TeamList.accessibilityLabel(for:))
        XCTAssertEqual(rows, ["unread-counts, Claude Code, repo cowchat, working",
                              "team-page, Claude Code, repo cowchat, pull request 131, checks passed, waiting"])
        XCTAssertEqual(host.labels.filter { $0 != "Show 2 more" }, rows, "No row of Nico's or Adrian's opens")
        let first = try host.action(rows[0]).frame
        let second = try host.action(rows[1]).frame
        XCTAssertEqual(first.minX, PageLayout.listInset)
        XCTAssertEqual(first.width, 600, "Team's column, narrower than the message column")
        XCTAssertEqual(first.height, 70, "The name's 20, 2 and the caption's 16, with 16 above and below")
        XCTAssertEqual(second.height, 70)
        XCTAssertEqual(first.minY - second.maxY, 8, "The seam's 8 between two rows")
    }

    /// The line under a row's name holds its repo and pull request, either alone, and a row with neither has none.
    func testTheLineUnderARowsNameIsItsRepoAndPullRequest() throws {
        let groups = TeamList.groups(from: try reply().people, viewer: "patrick")
        let rows = Dictionary(uniqueKeysWithValues: groups.flatMap(\.sessions).map { ($0.name, $0) })
        XCTAssertEqual(TeamList.detail(of: try XCTUnwrap(rows["fee-ledger"])), "dashboard · #1806")
        XCTAssertEqual(TeamList.detail(of: try XCTUnwrap(rows["store-feed"])), "cowboy", "No pull request")
        XCTAssertNil(TeamList.detail(of: try XCTUnwrap(rows["cowboy"])), "On main the name is the folder")
        let onMain = try XCTUnwrap(rows["cowboy"])
        let withPullRequest = TeamSessionRow(id: onMain.id, name: onMain.name, folder: onMain.folder,
                                             branch: onMain.branch, state: .idle, startedAt: .distantPast, room: nil,
                                             pullRequest: rows["fee-ledger"]?.pullRequest)
        XCTAssertEqual(TeamList.detail(of: withPullRequest), "#1806", "No repo")
    }

    /// The name's GitHub link lies over the row with the rest of the row laid out unseen under it, so a press on the
    /// empty middle, on the repo and pull request, or on the state still opens the room.
    func testAPressAnywhereButTheNameOpensTheRoom() throws {
        let groups = TeamList.groups(from: try reply().people, viewer: "patrick")
        let ledger = try XCTUnwrap(groups.flatMap(\.sessions).first { $0.name == "fee-ledger" })
        XCTAssertNotNil(ledger.gitHubURL, "The name is a link")
        var presses = 0
        let host = SheetHost(TeamRow(row: ledger, opens: true) { presses += 1 }
            .frame(width: TeamPage.columnWidth, height: TeamRow.height)
            .background(SemanticColor.surface500),
                             size: CGSize(width: TeamPage.columnWidth, height: TeamRow.height))
        // The window's origin is at its bottom left, and the detail line's 16 starts 38 under the row's top.
        host.click(at: CGPoint(x: 300, y: 35))
        XCTAssertEqual(presses, 1, "The empty middle")
        host.click(at: CGPoint(x: TeamRow.leading + 20, y: TeamRow.height - 46))
        XCTAssertEqual(presses, 2, "The repo and pull request")
        // The state's word ends 16 before the chevron, which ends 16 from the row's end.
        host.click(at: CGPoint(x: TeamPage.columnWidth - 16 - 16 - 16 - 10, y: 35))
        XCTAssertEqual(presses, 3, "The state's word")
    }

    /// A person with more than five rows ends with the more row, which still opens the rest.
    func testTheMoreRowOpensTheRest() throws {
        let (host, team) = try host(width: 1000)
        let nico = try XCTUnwrap(team.groups.first { $0.person.id == "nico" })
        XCTAssertEqual(team.rows(of: nico).count, 5)
        try host.press("Show 2 more")
        host.settle()
        XCTAssertEqual(team.rows(of: nico).count, 7)
        XCTAssertTrue(host.labels.contains("Hide 2"))
    }

    /// Renders the page in light and dark when `COWCHAT_SHEET_SNAPSHOTS` names a folder, on the card of a 1080 window
    /// and of a 900 one, which is the window less the sidebar's 280 and the card's gutter of 8, and narrowed by a
    /// search.
    func testRenders() throws {
        try host(width: 1080 - 288).0.snapshot("team-1080")
        try host(width: 900 - 288).0.snapshot("team-900")
        try host(width: 1080 - 288, query: "cowchat").0.snapshot("team-search")
    }

    /// Patrick's team-page branch has a session waiting in its room and a newer one working in another: they are two
    /// rows, each saying its own state and opening its own room (Google teams plan, T3).
    func testAWaitingAndAWorkingSessionOnOneBranchAreTwoRows() throws {
        let patrick = person("patrick", "Patrick Mandia", [
            session("p2", "cowchat", "pmandia/team-page", started: "16:10", state: "prompt", room: "session-team-page",
                    pullRequest: (131, "passing")),
            session("p3", "cowchat", "pmandia/team-page", started: "17:40", state: "working",
                    room: "session-unread-counts"),
        ])
        let reply = try decode(TeamReply.self, #"{"sharing":true,"people":[\#(patrick)]}"#)
        let (host, team) = try host(width: 1080 - 288, reply: reply)
        let rows = try XCTUnwrap(team.groups.first?.sessions)
        XCTAssertEqual(rows.map(\.room?.roomId), ["session-unread-counts", "session-team-page"])
        XCTAssertEqual(host.labels, ["team-page, Claude Code, repo cowchat, working",
                                     "team-page, Claude Code, repo cowchat, pull request 131, checks passed, waiting"])
        try host.snapshot("team-waiting-and-working")
    }

    /// Message shows only on a teammate's session whose CLI reads from its admission's sequence, so the first message
    /// after approval reaches it: on both of Nico's sessions on fee-ledger, Codex and Claude Code, and not on his
    /// session from an older CLI, one that says it doesn't, or Patrick's own (Google teams plan, T3).
    func testMessageIsOfferedOnlyOnATeammatesSessionThatReadsItsAdmission() throws {
        let nico = person("nico", "Nico", [
            session("session:codex", "dashboard", "nico/fee-ledger", started: "16:50", harness: "codex", reads: true),
            session("session:claude", "dashboard", "nico/fee-ledger", started: "16:40", state: "working",
                    harness: "claude-code", reads: true),
            session("session:old", "cowboy", "nico/store-feed", started: "15:00", state: "prompt"),
            session("session:refuses", "infra", "nico/reconcile", started: "14:00", harness: "codex", reads: false),
        ])
        let patrick = person("patrick", "Patrick Mandia", [
            session("session:own", "cowchat", "pmandia/unread-counts", started: "17:10", state: "working",
                    room: "session-unread-counts", harness: "claude-code", reads: true),
        ])
        let reply = try decode(TeamReply.self, #"{"sharing":true,"people":[\#(patrick),\#(nico)]}"#)
        let (host, team) = try host(width: 1080 - 288, reply: reply)
        XCTAssertEqual(host.labels.filter { $0.hasPrefix("Message") },
                       ["Message fee-ledger, Codex", "Message fee-ledger, Claude Code"])
        let rows = try XCTUnwrap(team.groups.first?.sessions)
        XCTAssertEqual(rows.map(\.takesConversations), [true, true, false, false])
        XCTAssertTrue(TeamList.offersMessage(rows[0], in: try XCTUnwrap(team.groups.first)))
        XCTAssertFalse(TeamList.offersMessage(try XCTUnwrap(team.groups.last?.sessions.first),
                                              in: try XCTUnwrap(team.groups.last)), "Patrick's own")
        XCTAssertTrue(host.labels.contains(TeamList.accessibilityLabel(for: rows[0])), "\(host.labels)")
    }

    /// Nico has six branches, and the oldest, store-feed, waits: it shows among his five, in its place by start, and
    /// the oldest of the working ones goes under the more row (Mac fixes, F5).
    func testAWaitingBranchWinsAPlaceAmongTheFive() throws {
        let names = ["store-feed", "fee-ledger", "reconcile-payments", "hosted-actor", "runner-backoff", "audit-log"]
        let nico = person("nico", "Nico", names.enumerated().map { index, name in
            session("n\(index)", "cowboy", "nico/\(name)", started: "1\(index):00", state: index == 0 ? "prompt" : "working")
        })
        let reply = try decode(TeamReply.self, #"{"sharing":true,"people":[\#(nico)]}"#)
        let (host, team) = try host(width: 1080 - 288, reply: reply)
        let group = try XCTUnwrap(team.groups.first)
        XCTAssertEqual(group.sessions.last?.name, "store-feed", "Sixth by start")
        XCTAssertEqual(team.rows(of: group).map(\.name),
                       ["audit-log", "runner-backoff", "hosted-actor", "reconcile-payments", "store-feed"])
        XCTAssertTrue(host.labels.contains("Show 1 more"), "\(host.labels)")
        try host.snapshot("team-waiting-wins-a-place")
    }
}
