import Foundation
import CowchatKit

extension TeamSession {
    /// The session as `LiveSession` holds one, for its name, harness and state. An older server sends no harness.
    var live: LiveSession {
        LiveSession(id: id, harness: harness.flatMap(LiveSession.Harness.init(rawValue:)) ?? .claudeCode,
                    folder: folder, branch: branch, state: LiveSession.State(presence: state),
                    startedAt: startedAt.cowchatDate ?? .distantPast)
    }
}

/// One row of the Team page: one live session, by its ID, with its harness. Sessions on one branch keep their own rows,
/// so Claude Code and Codex on one branch are two rows, each of which a teammate can message (Google teams plan, T3).
struct TeamSessionRow: Identifiable, Equatable {
    /// The session's agent ID, which a conversation with it and a mention of it name.
    let id: String
    /// The session as it is named: its branch without its person's prefix, or the folder on main. Never numbered.
    let name: String
    let folder: String
    let branch: String
    var harness: LiveSession.Harness = .claudeCode
    let state: LiveSession.State
    /// When the session started, which orders the person's rows.
    let startedAt: Date
    /// The session's room, when the person can enter it. The server leaves out a room the person can't enter, so with
    /// none the row opens nothing.
    let room: TeamSession.RoomRef?
    /// The newest pull request the session posted where the person can read it.
    let pullRequest: MessagePullRequest?
    /// Its folder's repository, "owner/name", when the server sent one.
    var repository: String?
    /// Whether a teammate may ask to talk to the session: its CLI reads from its admission's sequence on reconnect.
    var takesConversations = false

    /// The repo a row shows under its name: the folder, or nothing when the name already is the folder.
    var repo: String { name == folder ? "" : folder }

    /// Where the name links on GitHub (navigation note, section 9.3): the pull request's page, else the branch's page
    /// in the repository, or the repository's page with no branch, else nowhere.
    var gitHubURL: URL? {
        if let url = pullRequest?.url { return url }
        guard let repository, !repository.isEmpty else { return nil }
        var address = "https://github.com/\(repository)"
        if !branch.isEmpty {
            let segments = branch.split(separator: "/", omittingEmptySubsequences: false).map {
                $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? String($0)
            }
            address += "/tree/" + segments.joined(separator: "/")
        }
        return URL(string: address)
    }
}

/// One person on the Team page, with their sessions newest first.
struct TeamGroup: Identifiable, Equatable {
    let person: SocialAccount
    let isViewer: Bool
    let sessions: [TeamSessionRow]

    var id: String { person.id }
}

/// What the Team page makes of the server's reply: one row per session, people in order, five rows each and a row for
/// the rest, the search and its count.
enum TeamList {
    /// How many rows a person shows before their more row.
    static let limit = 5

    /// The rows a person shows before their more row: the waiting ones first, then the newest of the rest, five in
    /// all, in the list's own order.
    static func firstRows(of rows: [TeamSessionRow]) -> [TeamSessionRow] {
        let waiting = rows.filter { $0.state == .prompt }
        let kept = Set((waiting + rows.filter { $0.state != .prompt }).prefix(limit).map(\.id))
        return rows.filter { kept.contains($0.id) }
    }

    /// One group per person with live work: teammates in order of their display names, then the person's own last.
    static func groups(from people: [TeamPerson], viewer: String) -> [TeamGroup] {
        people.map { person in
            TeamGroup(person: person.account, isViewer: person.account.id == viewer, sessions: rows(of: person.sessions))
        }
        .filter { !$0.sessions.isEmpty }
        .sorted { lhs, rhs in
            if lhs.isViewer != rhs.isViewer { return rhs.isViewer }
            return lhs.person.displayName.localizedStandardCompare(rhs.person.displayName) == .orderedAscending
        }
    }

    /// A person's sessions as one row each, newest first by start, so the order does not change with what the sessions
    /// are doing.
    static func rows(of sessions: [TeamSession]) -> [TeamSessionRow] {
        sessions.map { session in
            let live = session.live
            return TeamSessionRow(id: session.id, name: live.baseName, folder: session.folder, branch: session.branch,
                                  harness: live.harness, state: live.state, startedAt: live.startedAt,
                                  room: session.room, pullRequest: session.pullRequest,
                                  repository: session.repository,
                                  takesConversations: session.readsAdmittedSeq == true)
        }
        .sorted { ($0.startedAt, $0.id) > ($1.startedAt, $1.id) }
    }

    /// Whether a row offers Message: a teammate's session whose CLI reads from its admission's sequence, so the first
    /// message after its owner approves reaches it. The person's own sessions don't.
    static func offersMessage(_ row: TeamSessionRow, in group: TeamGroup) -> Bool {
        !group.isViewer && row.takesConversations
    }

    /// Whether a row matches the search: its person's name, its branch, its repo, or its pull request's number or
    /// title. Case is ignored, and a number may be written with or without its #.
    static func matches(_ row: TeamSessionRow, of person: SocialAccount, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        var fields = [person.displayName, person.handle, row.name, row.branch, row.folder]
        if let pullRequest = row.pullRequest {
            fields += ["#\(pullRequest.number)", "\(pullRequest.number)", pullRequest.title]
        }
        return fields.contains { $0.lowercased().contains(query) }
    }

    /// The groups the search leaves: each person with a matching row, holding only those rows.
    static func filtered(_ groups: [TeamGroup], query: String) -> [TeamGroup] {
        guard isSearching(query) else { return groups }
        return groups.compactMap { group in
            let rows = group.sessions.filter { matches($0, of: group.person, query: query) }
            return rows.isEmpty ? nil : TeamGroup(person: group.person, isViewer: group.isViewer, sessions: rows)
        }
    }

    static func isSearching(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // copy:
    /// The count under the title, as `listCount` writes one: "50 sessions", or "4 of 50 sessions" while the search
    /// narrows the list.
    static func count(shown: Int, total: Int, narrowed: Bool) -> String {
        let noun = total == 1 ? "session" : "sessions"
        return narrowed ? "\(shown) of \(total) \(noun)" : "\(total) \(noun)"
    }

    /// A row opens a room when the person is in the room it works in, on their account.
    static func opensRoom(_ row: TeamSessionRow, accountRoomIDs: Set<String>) -> Bool {
        row.room.map { accountRoomIDs.contains($0.roomId) } ?? false
    }

    // copy:
    /// The word beside a row's state dot.
    static func stateWord(_ state: LiveSession.State) -> String {
        switch state {
        case .working: return "Working"
        case .prompt: return "Waiting"
        case .idle: return "Idle"
        }
    }

    // copy:
    /// The line under a row's name: its repo and its pull request, "dashboard · #1806", either alone, or nothing when
    /// it has neither.
    static func detail(of row: TeamSessionRow) -> String? {
        let parts = [row.repo.isEmpty ? nil : row.repo, row.pullRequest.map { "#\($0.number)" }]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // copy:
    /// A row's accessible label, naming what it shows: "fee-ledger, Codex, repo dashboard, pull request 1806, checks
    /// passed, working". The harness tells two sessions on one branch apart.
    static func accessibilityLabel(for row: TeamSessionRow) -> String {
        [row.name, row.harness.appName, row.repo.isEmpty ? nil : "repo \(row.repo)",
         row.pullRequest.map { "pull request \($0.number)" }, row.pullRequest?.checksLabel?.lowercased(),
         stateWord(row.state).lowercased()]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    // copy:
    /// Message's accessible label: "Message fee-ledger, Codex".
    static func messageLabel(for row: TeamSessionRow) -> String {
        "Message \(row.name), \(row.harness.appName)"
    }

    // copy:
    /// The name link's help: "Open #1806 on GitHub", or "Open fee-ledger on GitHub" with no pull request.
    static func gitHubHelp(for row: TeamSessionRow) -> String {
        "Open \(row.pullRequest.map { "#\($0.number)" } ?? row.name) on GitHub"
    }

    // copy:
    /// The help on a row's pull request: "dashboard #1806, Fee ledger from saved hire prices, checks passed".
    static func help(for pullRequest: MessagePullRequest) -> String {
        ([pullRequest.name, pullRequest.title] + [pullRequest.checksLabel.map { $0.lowercased() }].compactMap { $0 })
            .joined(separator: ", ")
    }
}

/// The Team page's state: the teammates' work from the server, polled with the friends, the search, each person's open
/// more row, and whether the person shares their own work.
@MainActor
final class TeamStore: ObservableObject {
    @Published private(set) var groups: [TeamGroup] = []
    /// False until the first poll answers.
    @Published private(set) var isLoaded = false
    /// Whether the person's own work is on Team, once the server has said.
    @Published private(set) var sharing: Bool?
    /// The team the page shows, from a server with Workspace teams, whose ID a conversation with one of its sessions
    /// names.
    @Published private(set) var team: TeamReply.Team?
    /// Every member of the team with their role, for an admin (Google teams plan, T2). Nil for an ordinary member, who
    /// gets no Members list, and on a server without teams.
    @Published private(set) var members: [TeamReply.Member]?
    /// The people an admin removed, whom Readmit lets back. Nil for an ordinary member.
    @Published private(set) var removed: [SocialAccount]?
    /// Whether the server has Workspace teams, so a page with no team says the person is on none.
    @Published private(set) var hasTeams = false
    /// Whether the team the page asked for answered 404, as it does once the person is no longer on it. Its sessions
    /// and roster are gone from the page.
    @Published private(set) var lostTeam = false
    /// Why the last Remove, Make admin, Remove admin or Readmit failed, under the list's head, until the next one.
    @Published private(set) var memberFailure: String?
    @Published var query = ""
    /// The people whose more row is open. It is not kept across launches.
    @Published var expanded: Set<String> = []

    private var accountID: String?
    /// The team chosen in the Team page's team field, or nil for the server's choice when the account has no teams.
    private(set) var teamID: String?
    private var generation = 0
    /// The server's last reply's people, sessions and all.
    private(set) var people: [TeamPerson] = []

    /// Starts over for the account signed in, with no search.
    func use(accountID: String?) {
        guard accountID != self.accountID else { return }
        self.accountID = accountID
        teamID = nil
        query = ""
        startOver()
    }

    /// Starts over for the team chosen in the Team page's team field. The typed search stays, so the caption's count is
    /// the new team's (navigation round 2, section 4.3).
    func use(teamID: String?) {
        guard teamID != self.teamID else { return }
        self.teamID = teamID
        startOver()
    }

    private func startOver() {
        generation += 1
        groups = []
        people = []
        isLoaded = false
        sharing = nil
        team = nil
        members = nil
        removed = nil
        hasTeams = false
        lostTeam = false
        memberFailure = nil
        expanded = []
    }

    /// Asks the server for the chosen team's work. A server without the route leaves the page as it was. A chosen team
    /// that answers 404, which the person is no longer on, takes its sessions and roster off the page (`lostTeam`).
    /// True when a reply for this account and team arrived.
    @discardableResult
    func refresh(social: SocialStore) async -> Bool {
        guard let accountID, social.savedSession?.account.id == accountID else { return false }
        let ticket = generation
        let query = teamID.map { [URLQueryItem(name: "team_id", value: $0)] } ?? []
        do {
            let reply: TeamReply = try await social.readingAPI().social(["team"], query: query)
            guard ticket == generation else { return false }
            receive(reply)
            return true
        } catch {
            guard ticket == generation, teamID != nil, SocialAPI.httpStatus(of: error) == 404 else { return false }
            loseTeam()
            return false
        }
    }

    func receive(_ reply: TeamReply) {
        people = reply.people
        let fresh = TeamList.groups(from: reply.people, viewer: accountID ?? "")
        if fresh != groups { groups = fresh }
        if sharing != reply.sharing { sharing = reply.sharing }
        if team != reply.team { team = reply.team }
        if members != reply.members { members = reply.members }
        if removed != reply.removed { removed = reply.removed }
        if hasTeams != reply.hasTeams { hasTeams = reply.hasTeams }
        if lostTeam { lostTeam = false }
        isLoaded = true
    }

    /// The team the page showed is gone for the person: its sessions, members and removed people leave the page, which
    /// says the person is on no team until the account's teams are read again.
    private func loseTeam() {
        people = []
        groups = []
        team = nil
        members = nil
        removed = nil
        hasTeams = true
        lostTeam = true
        expanded = []
        isLoaded = true
    }

    /// What an admin does to someone from the Members or Removed list.
    enum MemberAction {
        /// `DELETE /social/v1/teams/{id}/members/{account}`, which keeps them out until an admin lets them back and
        /// ends their conversations. The server refuses it for an admin, who is made a member first.
        case remove
        /// `POST /social/v1/teams/{id}/members/{account}/admin`.
        case makeAdmin
        /// `DELETE /social/v1/teams/{id}/members/{account}/admin`, which makes an admin a member again. The server
        /// refuses it for the last admin.
        case removeAdmin
        /// `DELETE /social/v1/teams/{id}/exclusions/{account}`, which lets a removed person back.
        case readmit
    }

    /// Removes a member, makes them an admin or a member again, or readmits a person removed, then reads the page again
    /// for the roster and roles the server now holds. A refusal, such as one for a person who is no longer an admin,
    /// says why under the list's head.
    func perform(_ action: MemberAction, on person: SocialAccount, social: SocialStore) async {
        guard let teamID = team?.id else { return }
        memberFailure = nil
        var failure: String?
        let done = await social.perform(onFailure: { failure = $0 }) { api in
            let path: [String], method: String
            switch action {
            case .remove: (path, method) = (["members", person.id], "DELETE")
            case .makeAdmin: (path, method) = (["members", person.id, "admin"], "POST")
            case .removeAdmin: (path, method) = (["members", person.id, "admin"], "DELETE")
            case .readmit: (path, method) = (["exclusions", person.id], "DELETE")
            }
            let _: SocialAcknowledgement = try await api.social(["teams", teamID] + path, method: method, body: [:])
        }
        // copy:
        if !done, let failure {
            let name = person.displayName
            let what: String
            switch action {
            case .remove: what = "remove \(name)"
            case .makeAdmin: what = "make \(name) an admin"
            case .removeAdmin: what = "make \(name) a member"
            case .readmit: what = "readmit \(name)"
            }
            memberFailure = "Couldn't \(what). \(failure)"
        }
        await refresh(social: social)
    }

    /// The team the person joined with their sharing off, which the Team page says they've joined, with the switch
    /// that shows their sessions there. Nil once they share, and with no team.
    var joinedTeam: TeamReply.Team? { sharing == false ? team : nil }

    /// Turns the person's own work on or off on Team, then asks again. Off ends teammates' conversations with the
    /// person's sessions, so the switch asks first (`TeamSharingSwitch`).
    func setSharing(_ on: Bool, social: SocialStore) async {
        await social.perform { api in
            let _: SocialAcknowledgement = try await api.social(["team", "sharing"], method: "PUT", body: ["sharing": on])
        }
        await refresh(social: social)
    }

    // MARK: The page

    var total: Int { groups.reduce(0) { $0 + $1.sessions.count } }

    var isSearching: Bool { TeamList.isSearching(query) }

    /// The people the page shows: everyone, or while searching, those with a matching row.
    var shownGroups: [TeamGroup] { TeamList.filtered(groups, query: query) }

    /// The Members list an admin sees: every member, or while searching, those whose name or handle matches. Nil for
    /// anyone else.
    var shownMembers: [TeamReply.Member]? {
        guard isSearching else { return members }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return members?.filter {
            $0.account.displayName.lowercased().contains(typed) || $0.account.handle.lowercased().contains(typed)
        }
    }

    // copy:
    /// The page's one line in place of its list, or nil when it shows the list: on no team, on a team where no one
    /// shares and the person does, or a search that matches nothing. A person who joined and doesn't share sees the
    /// list, which starts by saying so.
    var emptyLine: String? {
        let shows = !groups.isEmpty || members != nil || joinedTeam != nil
        if !shows {
            if hasTeams && team == nil { return "You're not on a team." }
            if let name = team?.name { return "No one on \(name) is sharing live sessions." }
            return "No one on your team is sharing live sessions."
        }
        if isSearching, shownGroups.isEmpty, (shownMembers ?? []).isEmpty, (shownRemoved ?? []).isEmpty {
            return "Nothing matches."
        }
        return nil
    }

    /// The Removed list an admin sees: everyone removed, or while searching, those whose name or handle matches.
    var shownRemoved: [SocialAccount]? {
        guard isSearching else { return removed }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return removed?.filter { $0.displayName.lowercased().contains(typed) || $0.handle.lowercased().contains(typed) }
    }

    var countLine: String {
        TeamList.count(shown: shownGroups.reduce(0) { $0 + $1.sessions.count }, total: total, narrowed: isSearching)
    }

    /// A person's rows: every match while searching, or else five, waiting ones first, until their more row is open.
    func rows(of group: TeamGroup) -> [TeamSessionRow] {
        isSearching || expanded.contains(group.id) ? group.sessions : TeamList.firstRows(of: group.sessions)
    }

    /// How many rows the five leave out; the more row shows only when it is more than none and nobody is searching.
    func hiddenCount(of group: TeamGroup) -> Int {
        isSearching ? 0 : max(0, group.sessions.count - TeamList.limit)
    }

    // copy:
    func moreTitle(of group: TeamGroup) -> String {
        expanded.contains(group.id) ? "Hide \(hiddenCount(of: group))" : "Show \(hiddenCount(of: group)) more"
    }

    func toggleMore(of group: TeamGroup) {
        if expanded.contains(group.id) { expanded.remove(group.id) } else { expanded.insert(group.id) }
    }

    /// Whose a session is, from its folder and branch, among the people sharing their work.
    func owner(of session: LiveSession) -> SocialAccount? {
        people.first { person in
            person.sessions.contains { $0.folder == session.folder && $0.branch == session.branch }
        }?.account
    }
}
