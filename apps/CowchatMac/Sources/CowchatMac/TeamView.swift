import SwiftUI
import CowchatKit

/// The Team page: the header with the count under the title and the team field and the search at its end, then one
/// group per person who shares their work, each with a head, up to five rows with the Inbox's seams between them and a
/// row for the rest, in one column of 600 whose rows end where the search ends. A person on a team who doesn't share
/// sees first that they've joined it, with the switch that shows their sessions. An admin also sees the team's
/// Members, with Remove, Make admin and Remove admin, and the people removed, with Readmit (Google teams plan, T3 and
/// fix round 1). Remove asks first in the member's row, which opens to say what it does (Patrick's 18 Dec notes).
struct TeamPage: View {
    /// The column's width: narrower than the message column's 760, so a row's state sits near its session's name.
    static let columnWidth: CGFloat = 600
    /// The space between two sections, such as two people's groups or Members and Removed: a section's last line of
    /// text sits 32 over the next head's title, as the header's sits over the list's (`PageLayout.headerGap`). So it is
    /// the 32 less a row's 16 under its text and the head's inset above its title.
    static var sectionSpacing: CGFloat { PageLayout.headerGap - 16 - TeamGroupHead.textInset }

    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var team: TeamStore
    /// The account's rooms, which say which rows open a room.
    @ObservedObject var account: ChatStore
    @FocusState private var isSearchFocused: Bool
    /// The rows' width with their insets, which the header takes.
    @State private var rowsWidth: CGFloat?
    /// The member whose row is open to confirm their removal.
    @State private var removing: TeamReply.Member?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: "Team", caption: caption,
                       rowsWidth: rowsWidth ?? Self.columnWidth + PageLayout.listInset * 2) {
                HStack(spacing: 8) {
                    // Switching keeps the typed search, so the caption's count is the new team's.
                    TeamMenuField(teams: workspace.teams)
                    // copy: the spec's "Search people, branches or repos" does not fit the 240 capsule in Body M.
                    SearchCapsule(placeholder: "Search people or branches", text: $team.query,
                                  isFocused: $isSearchFocused, clearLabel: "Clear team search", width: 240)
                }
            }
            if team.isLoaded {
                if let line = team.emptyLine {
                    emptyLine(line)
                } else {
                    list
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onPreferenceChange(PageRowsWidthKey.self) { rowsWidth = $0 }
    }

    // copy:
    /// The removal's one sentence, saying what happens: "This removes Nico Park from Cowboy and ends their
    /// conversations."
    static func removalLine(for member: TeamReply.Member, team: TeamReply.Team?) -> String {
        "This removes \(member.account.displayName) from \(team?.name ?? "the team") and ends their conversations."
    }

    /// The count once the server has answered and someone shares their work, or the person is an admin, whose page
    /// lists the members; an empty page says so in its line.
    private var caption: String? {
        team.isLoaded && (!team.groups.isEmpty || team.members != nil) ? team.countLine : nil
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .gallopText(.bodyM, color: SemanticColor.textTertiary)
            .padding(.leading, PageLayout.emptyLeading)
            .padding(.top, PageLayout.emptyTop)
    }

    private var list: some View {
        let roomIDs = Set(account.rooms.map(\.id))
        let states = Set(team.shownGroups.flatMap { team.rows(of: $0) }.map(\.state))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Self.sectionSpacing) {
                if let joined = team.joinedTeam, !team.isSearching {
                    TeamJoinedHead(team: joined, store: team, social: workspace.social)
                }
                ForEach(team.shownGroups) { group in
                    VStack(alignment: .leading, spacing: 0) {
                        TeamGroupHead(person: group.person)
                        ForEach(Array(team.rows(of: group).enumerated()), id: \.element.id) { index, row in
                            if index > 0 { PageRowSeam() }
                            // Only the person's own rows take a wake choice, for their live sessions.
                            let wakeIDs = group.isViewer ? [row.id] : []
                            let origin = SessionWakes.Origin.team(row.id)
                            TeamRow(row: row,
                                    opens: TeamList.opensRoom(row, accountRoomIDs: roomIDs),
                                    shownStates: states,
                                    wakeMenu: workspace.wakeMenu(for: wakeIDs),
                                    chooseWake: { workspace.chooseWake($0, for: wakeIDs, from: origin) },
                                    wakeFailure: wakeIDs.isEmpty ? nil : workspace.sessionWakes.failure(at: origin),
                                    retryWake: { workspace.retryWake(at: origin) },
                                    message: TeamList.offersMessage(row, in: group)
                                        ? { Task { await workspace.message(row) } } : nil,
                                    canMessage: workspace.messagingSessionID == nil && workspace.social.canPerform) {
                                Task { await workspace.open(row) }
                            }
                        }
                        if team.hiddenCount(of: group) > 0 {
                            SessionsMoreRow(title: team.moreTitle(of: group), indent: TeamRow.leading,
                                            surface: .page) {
                                team.toggleMore(of: group)
                            }
                            // The more row's text sits 6 over its end, where a session row's sits 16, so the next
                            // section keeps its 32 (`sectionSpacing`).
                            .padding(.bottom, 10)
                        }
                    }
                }
                if let members = team.shownMembers, !members.isEmpty || team.memberFailure != nil {
                    membersList(members)
                }
                if let removed = team.shownRemoved, !removed.isEmpty {
                    removedList(removed)
                }
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            // The list starts with a head, as Friends' does, and the header with its count ends a little under it.
            .padding(.top, PageLayout.listTop(firstTextInset: TeamGroupHead.textInset,
                                              belowLastText: PageLayout.belowLastText(hasCaption: true)))
            .padding(.bottom, 16)
            .padding(.horizontal, PageLayout.listInset)
            .reportsPageRowsWidth()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }

    /// An admin's Members list: its head, the line saying why the last Remove or Make admin failed, and each member's
    /// row, with the ⋯ for what the person may do to them.
    private func membersList(_ members: [TeamReply.Member]) -> some View {
        let social = workspace.social
        return VStack(alignment: .leading, spacing: 0) {
            // copy:
            TeamGroupHead(title: "Members")
            if let failure = team.memberFailure {
                Text(failure)
                    .gallopText(.bodyS, color: SemanticColor.textError)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                if index > 0 { PageRowSeam() }
                let confirming = removing?.id == member.id
                TeamMemberRow(member: member, isViewer: member.id == social.account?.id, isEnabled: social.canPerform,
                              removalLine: confirming ? Self.removalLine(for: member, team: team.team) : nil,
                              cancelRemoval: { removing = nil },
                              confirmRemoval: {
                                  removing = nil
                                  Task { await team.perform(.remove, on: member.account, social: social) }
                              }) { action in
                    // Remove ends the person's conversations, so the row opens to ask first.
                    if action == .remove {
                        removing = member
                    } else {
                        Task { await team.perform(action, on: member.account, social: social) }
                    }
                }
            }
        }
    }

    /// An admin's Removed list: its head, and each person removed with Readmit at the row's end, which lets them back.
    private func removedList(_ removed: [SocialAccount]) -> some View {
        let social = workspace.social
        return VStack(alignment: .leading, spacing: 0) {
            // copy:
            TeamGroupHead(title: "Removed")
            ForEach(Array(removed.enumerated()), id: \.element.id) { index, person in
                if index > 0 { PageRowSeam() }
                TeamPersonRow(person: person) {
                    // copy:
                    Button("Readmit") { readmit(person) }
                        .buttonStyle(CowchatPillButtonStyle())
                        .disabled(!social.canPerform)
                        .macAccessibleAction(label: "Readmit \(person.displayName)", isEnabled: social.canPerform) {
                            readmit(person)
                        }
                }
            }
        }
    }
}

private extension TeamPage {
    func readmit(_ person: SocialAccount) {
        Task { await team.perform(.readmit, on: person, social: workspace.social) }
    }
}

/// The head of the Team page for a person on a team who doesn't share: the team's head saying they've joined it, and
/// the switch that shows their live sessions on Team, at the rows' insets.
struct TeamJoinedHead: View {
    let team: TeamReply.Team
    @ObservedObject var store: TeamStore
    @ObservedObject var social: SocialStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // copy:
            TeamGroupHead(title: "You've joined \(team.name)")
            TeamSharingSwitch(team: store, social: social)
                .padding(.horizontal, 16)
        }
    }
}

/// A person in an admin's Members or Removed list, drawn as a session row is (`TeamRow`): their 24 avatar in the column
/// under the heads' avatars, level with their name, then at 51 the name in Body M, Text/Primary, with "Admin" 8 after
/// it in Caption, Text/Tertiary, for an admin, over the @handle in Caption, Text/Tertiary. The end, centred on the
/// row's 70, ends 16 from the row's end, where the search field ends.
struct TeamPersonRow<End: View>: View {
    let person: SocialAccount
    var isAdmin = false
    @ViewBuilder let end: () -> End

    var body: some View {
        HStack(spacing: 16) {
            HStack(alignment: .top, spacing: TeamRow.leading - 16 - 24) {
                SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
                    .frame(width: 24, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(person.displayName)
                            .gallopText(.bodyM, color: SemanticColor.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isAdmin {
                            // copy:
                            Text("Admin")
                                .gallopText(.caption, color: SemanticColor.textTertiary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .frame(height: 20)
                    Text(verbatim: "@\(person.handle)")
                        .gallopText(.caption, color: SemanticColor.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(height: 16)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            end()
        }
        .padding(.horizontal, 16)
        .frame(height: TeamRow.height)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One member in an admin's Members list (`TeamPersonRow`): not a button and with no hover fill, with the 24 ⋯ at its
/// end while the pointer is over the row, holding Make admin for a member and Remove for anyone but the person, the
/// same items in its right-click menu. Remove opens the row to the sentence saying what it does, with Cancel and
/// Remove, from the text's 51 to the row's end. Its accessible element reads the name, handle and role, with the items
/// as its actions.
struct TeamMemberRow: View {
    let member: TeamReply.Member
    let isViewer: Bool
    let isEnabled: Bool
    /// Remove's sentence while the row is open to confirm it, or nil.
    var removalLine: String?
    var cancelRemoval: () -> Void = {}
    var confirmRemoval: () -> Void = {}
    let act: (TeamStore.MemberAction) -> Void
    @State private var isHovering = false

    /// Nothing on the person's own row. Another admin can only be made a member again, since the server refuses to
    /// remove an admin; a member can be made an admin or removed.
    private var actions: [TeamStore.MemberAction] {
        guard !isViewer else { return [] }
        return member.isAdmin ? [.removeAdmin] : [.makeAdmin, .remove]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TeamPersonRow(person: member.account, isAdmin: member.isAdmin) {
                if !actions.isEmpty {
                    // copy:
                    PageRowMoreMenu(isVisible: isHovering,
                                    accessibilityLabel: "Actions for \(member.account.displayName)") { items }
                }
            }
            .contentShape(Rectangle())
            .contextMenu { if !actions.isEmpty { items } }
            .onHover { isHovering = $0 }
            // The row does nothing when pressed, so its element's press does nothing either.
            .macAccessibleAction(label: Self.label(for: member),
                                 namedActions: isEnabled ? actions.map { action in
                                     MacNamedAction(name: Self.title(of: action)) { act(action) }
                                 } : []) {}
            if let removalLine {
                // copy:
                InlineConfirmation(text: removalLine, act: "Remove",
                                   actAccessibilityLabel: "Remove \(member.account.displayName)", isEnabled: isEnabled,
                                   cancel: cancelRemoval, confirm: confirmRemoval)
                    .padding(.leading, TeamRow.leading)
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
            }
        }
    }

    @ViewBuilder private var items: some View {
        ForEach(actions, id: \.self) { action in
            Button(Self.title(of: action), role: action == .remove ? .destructive : nil) { act(action) }
                .disabled(!isEnabled)
        }
    }

    // copy:
    static func title(of action: TeamStore.MemberAction) -> String {
        switch action {
        case .makeAdmin: return "Make admin"
        case .removeAdmin: return "Remove admin"
        case .remove: return "Remove"
        case .readmit: return "Readmit"
        }
    }

    // copy:
    /// "Nico Park, @nico", with ", admin" for an admin.
    static func label(for member: TeamReply.Member) -> String {
        "\(member.account.displayName), @\(member.account.handle)" + (member.isAdmin ? ", admin" : "")
    }
}

/// A person's head on the Team page, the message row's sender line: 16 in, their 24 avatar, 11, and their name in
/// Body M Strong, 32 tall. It is not a button. Friends heads its groups with the same line without the avatar.
struct TeamGroupHead: View {
    let title: String
    let person: SocialAccount?

    static let height: CGFloat = 32
    /// How far under the head's top its title's line of 20 starts, centred in the head.
    static var textInset: CGFloat { (height - 20) / 2 }

    init(person: SocialAccount) {
        title = person.displayName
        self.person = person
    }

    init(title: String) {
        self.title = title
        person = nil
    }

    var body: some View {
        HStack(spacing: 11) {
            if let person { SocialPersonAvatar(name: person.displayName, size: 24, letters: 1) }
            Text(title)
                .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.leading, 16)
        .frame(height: Self.height)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One session on the Team page, drawn as an Inbox row is: its harness's 16 mark under its person's avatar, then the
/// session's name in Body M, Text/Primary, starting under its person's name at 51, over its repo and pull request in
/// Caption, Text/Tertiary, with the pull request's checks mark after them. A session with neither centres its name. At
/// the end, centred on the row's height, a teammate's session that takes conversations has Message, then the state as
/// a 7 dot and its word in Body S, as wide as the widest word on the page so every dot sits on one edge, then on a row
/// that opens a room the chevron. The last of them ends 16 from the row's end, as the Inbox's last column does, which
/// is where the search field ends. The text keeps the Inbox row's 16 above and below it, so the row is 70 tall.
///
/// Only a row that opens a room (`TeamList.opensRoom`) is a button, with the page row's hover and press and the
/// chevron. The name links to GitHub when the session has somewhere to go there, and a press on the rest of the row
/// still opens the room.
///
/// The person's own row takes the session's wake choice in its right-click menu, as the session's cell in the sidebar
/// does (`SessionWakeMenuItems`). When a pick made here doesn't save, its words and Retry take the place of the repo
/// and pull request line until a retry succeeds or another pick is made. Retry, Message and the name's link lie over
/// the row outside its button.
struct TeamRow: View {
    let row: TeamSessionRow
    let opens: Bool
    /// The states of the rows the page shows, whose widest word the state takes.
    var shownStates: Set<LiveSession.State> = []
    var wakeMenu: SessionWakes.Menu?
    var chooseWake: (SessionWakeChoice) -> Void = { _ in }
    /// A pick made on this row that the server refused.
    var wakeFailure: SessionWakes.Failure?
    var retryWake: () -> Void = {}
    /// Message, on a teammate's session that takes conversations (`TeamList.offersMessage`).
    var message: (() -> Void)?
    /// Whether Message can be pressed now: no other Message is waiting for the server, and the account is free.
    var canMessage = true
    let press: () -> Void

    /// The head's 16, its 24 avatar and the 11 after it.
    static let leading: CGFloat = 16 + 24 + 11
    /// The harness mark's size, in the 24 column under the person's avatar.
    static let markSize: CGFloat = 16
    /// The name's line of 20, 2, and the caption's line of 16, with 16 above and below.
    static let height: CGFloat = 16 + 20 + 2 + 16 + 16

    var body: some View {
        if let wakeMenu {
            rowBody.contextMenu { SessionWakeMenuItems(menu: wakeMenu, choose: chooseWake) }
        } else {
            rowBody
        }
    }

    @ViewBuilder private var rowBody: some View {
        if opens, let room = row.room {
            Button(action: press) { label }
                .buttonStyle(PageRowButtonStyle())
                // copy:
                .help("Open \(room.name)")
                .overlay { nameLink }
                .overlay { retryLink }
                .overlay { messageLink }
                .macAccessibleAction(label: TeamList.accessibilityLabel(for: row), namedActions: namedActions,
                                     action: press)
        } else if wakeMenu != nil || wakeFailure != nil || message != nil {
            label
                .overlay { nameLink }
                .overlay { retryLink }
                .overlay { messageLink }
                // The row does nothing when pressed, so its element's press does nothing either.
                .macAccessibleAction(label: TeamList.accessibilityLabel(for: row), namedActions: namedActions) {}
        } else {
            label
                .overlay { nameLink }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(TeamList.accessibilityLabel(for: row))
                .accessibilityActions {
                    if let url = row.gitHubURL {
                        // copy:
                        Button("Open on GitHub") { MessageLinks.open(url) }
                    }
                }
        }
    }

    private var namedActions: [MacNamedAction] {
        // copy:
        (row.gitHubURL.map { url in [MacNamedAction(name: "Open on GitHub") { MessageLinks.open(url) }] } ?? [])
            // copy:
            + (message.flatMap { message in canMessage ? [MacNamedAction(name: "Message", action: message)] : nil } ?? [])
            + SessionWakeMenuItems.namedActions(wakeMenu, choose: chooseWake)
            // copy:
            + (wakeFailure.map { [MacNamedAction(name: "Retry: \($0.words)", action: retryWake)] } ?? [])
    }

    private var label: some View {
        layout(showsMark: true) {
            Text(row.name)
                .gallopText(.bodyM, color: SemanticColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .opacity(row.gitHubURL == nil ? 1 : 0)
        } detail: {
            detail
        } end: {
            end()
        }
        .contentShape(Rectangle())
    }

    /// The name as a link over the row, outside its button, pressed only on the text itself. The rest of the row is
    /// laid out again unseen, so the link sits on the name, and lets presses through to the row.
    @ViewBuilder private var nameLink: some View {
        if let url = row.gitHubURL {
            layout {
                TextLink(title: row.name, style: .bodyM, color: SemanticColor.textPrimary) { MessageLinks.open(url) }
                    .help(TeamList.gitHubHelp(for: row))
            } detail: {
                detail.hidden().allowsHitTesting(false)
            } end: {
                end().hidden().allowsHitTesting(false)
            }
        }
    }

    /// The failure line with a live Retry over the row, the rest laid out again unseen, as `nameLink` is.
    @ViewBuilder private var retryLink: some View {
        if let wakeFailure {
            layout {
                Color.clear.allowsHitTesting(false)
            } detail: {
                SessionWakeFailureLine(failure: wakeFailure, retry: retryWake)
            } end: {
                end().hidden().allowsHitTesting(false)
            }
        }
    }

    /// Message, live over the row, the rest laid out again unseen, as `nameLink` is.
    @ViewBuilder private var messageLink: some View {
        if message != nil {
            layout {
                Color.clear.allowsHitTesting(false)
            } detail: {
                detail.hidden().allowsHitTesting(false)
            } end: {
                end(liveMessage: true)
            }
        }
    }

    /// The row's line: the harness's mark in the 24 column under the person's avatar, 11, the name over the detail at
    /// 51, then 16, and the end, 16 from the row's end. The mark sits level with the name.
    private func layout<Name: View, Detail: View, End: View>(showsMark: Bool = false,
                                                             @ViewBuilder name: () -> Name,
                                                             @ViewBuilder detail: () -> Detail,
                                                             @ViewBuilder end: () -> End) -> some View {
        HStack(spacing: 16) {
            HStack(alignment: .top, spacing: Self.leading - 16 - 24) {
                ZStack {
                    if showsMark {
                        HarnessMark(harness: row.harness, size: Self.markSize)
                            .help(row.harness.appName)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 24, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    name()
                        .frame(height: 20)
                    detail()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            end()
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The repo and the pull request, then 4 and the pull request's checks mark when its checks are done. A wake
    /// change that didn't save shows its failure line here instead.
    @ViewBuilder private var detail: some View {
        if wakeFailure != nil {
            // `retryLink` draws the line over the row, where its Retry can be pressed.
            Color.clear.frame(height: 16)
        } else if let line = TeamList.detail(of: row) {
            let text = HStack(spacing: 4) {
                Text(line)
                    .gallopText(.caption, color: SemanticColor.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let pullRequest = row.pullRequest {
                    PullRequestChecksMark(checks: pullRequest.checks, showsRunning: false)
                }
            }
            .frame(height: 16)
            if let pullRequest = row.pullRequest {
                text.help(TeamList.help(for: pullRequest))
            } else {
                text
            }
        }
    }

    /// Message's place, then 16, the state, then on a row that opens a room 16 and the chevron. `liveMessage` draws
    /// Message alone, live, with the rest unseen, for `messageLink`; otherwise Message's place is kept empty, so
    /// `messageLink` can lie over it.
    private func end(liveMessage: Bool = false) -> some View {
        HStack(spacing: 16) {
            if let message {
                if liveMessage {
                    // copy:
                    Button("Message", action: message)
                        .buttonStyle(CowchatPillButtonStyle())
                        .disabled(!canMessage)
                        .macAccessibleAction(label: TeamList.messageLabel(for: row), isEnabled: canMessage,
                                             action: message)
                } else {
                    Button("Message") {}
                        .buttonStyle(CowchatPillButtonStyle())
                        .hidden()
                        .allowsHitTesting(false)
                }
            }
            HStack(spacing: 16) {
                // The widest word the page shows holds the width, unseen, so the dots line up and the widest ends at
                // the row's end.
                ZStack(alignment: .leading) {
                    ForEach(Array(shownStates.subtracting([row.state])), id: \.self) { state in
                        stateLabel(state).hidden()
                    }
                    stateLabel(row.state)
                }
                if opens {
                    GallopIconView(icon: .chevronRightSmall, fallbackSystemName: "chevron.right", size: 16)
                        .foregroundStyle(SemanticColor.iconTertiary)
                        .frame(width: 16, height: 16)
                }
            }
            .opacity(liveMessage ? 0 : 1)
            .allowsHitTesting(!liveMessage)
        }
    }

    /// A state's 7 dot, 6, and its word in Body S.
    private func stateLabel(_ state: LiveSession.State) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Self.dotColor(state))
                .frame(width: 7, height: 7)
            Text(TeamList.stateWord(state))
                .gallopText(.bodyS, color: state == .idle ? SemanticColor.textTertiary : SemanticColor.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// The state's dot: green while working, the sidebar's waiting colour at a prompt, and Icon/Tertiary when idle.
    private static func dotColor(_ state: LiveSession.State) -> Color {
        switch state {
        case .working: return SemanticColor.notificationSuccessIconPrimary
        case .prompt: return SemanticColor.notificationErrorTextDefault
        case .idle: return SemanticColor.iconTertiary
        }
    }
}

/// The switch that shows the person's live sessions on their teammates' Team pages, a Settings switch row. It waits for
/// the server to say where the person stands. Turning it off ends teammates' conversations with the person's sessions,
/// so it asks first, under the switch, which stays on until Turn off is pressed and the server has answered.
struct TeamSharingSwitch: View {
    @ObservedObject var team: TeamStore
    @ObservedObject var social: SocialStore
    @State private var isConfirmingOff = false

    // copy:
    static let title = "Show my live sessions on Team"
    // copy:
    static let offLine = "This ends any conversations teammates have with your sessions."

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(title: Self.title, isOn: Binding(
                get: { team.sharing ?? false },
                set: { on in
                    if on { Task { await team.setSharing(true, social: social) } } else { isConfirmingOff = true }
                }
            ), isEnabled: team.sharing != nil && !social.busy)
            if isConfirmingOff {
                // copy:
                InlineConfirmation(text: Self.offLine, act: "Turn off", isEnabled: !social.busy,
                                   cancel: { isConfirmingOff = false }) {
                    isConfirmingOff = false
                    Task { await team.setSharing(false, social: social) }
                }
            }
        }
    }
}

/// Settings › Agents' switch that takes the person's live sessions off their teammates' Team pages: a switch row on its
/// own under the Bots card, its title and switch lined up with the card's edges, as the approved Agents page draws its
/// checkbox with no card.
struct TeamSharingSettings: View {
    @ObservedObject var team: TeamStore
    @ObservedObject var social: SocialStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TeamSharingSwitch(team: team, social: social)
            if let error = social.errorMessage {
                Text(error).gallopText(.bodyS, color: SemanticColor.notificationErrorTextDefault)
            }
        }
        .task { await team.refresh(social: social) }
    }
}
