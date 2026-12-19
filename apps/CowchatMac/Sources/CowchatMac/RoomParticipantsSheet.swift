import SwiftUI
import CowchatKit

enum RoomPeople {
    static func isOffered(isLocal: Bool, apiKey: String) -> Bool {
        !isLocal && apiKey.hasPrefix("csoc_")
    }
}

struct RoomPeopleList {
    let room: SocialParticipants
    let viewerID: String?
    let bots: [SocialAgent]
    var ownAgentNames: [String: String] = [:]
    var harnesses: [String: LiveSession.Harness] = [:]
    var roomSessionID: String?
    /// Whether the room is a teammate's conversation with one session (Google teams plan, T3), where both people may
    /// only leave: no one adds or removes a session or a bot.
    var isConversation = false

    var people: [SocialAccount] {
        room.members.filter { $0.id == viewerID } + room.members.filter { $0.id != viewerID }
    }
    var agents: [SocialAgent] { room.agents }
    var admitted: Set<String> { Set(agents.map(\.id)) }

    /// Participants lists bots as discoverable and sessions as private, including before session_wakes.
    func isSession(_ agent: SocialAgent) -> Bool {
        !agent.discoverable || room.sessionWakes?[agent.id] != nil
    }

    func sessions(of person: SocialAccount) -> [SocialAgent] {
        agents.filter { $0.ownerId == person.id && isSession($0) }
    }

    var roomBots: [SocialAgent] { agents.filter { !isSession($0) } }

    func name(of agent: SocialAgent) -> String {
        if isSession(agent) { return ownAgentNames[agent.id] ?? agent.name }
        return SenderName(viewerID: viewerID, members: room.members, ownAgentNames: ownAgentNames).agent(agent)
    }

    func harness(of agent: SocialAgent) -> LiveSession.Harness? {
        room.sessionWakes?[agent.id].flatMap { LiveSession.Harness(rawValue: $0.harness) } ?? harnesses[agent.id]
    }

    static func harnesses(senders: RoomSenders, messages: [ChatMessage]) -> [String: LiveSession.Harness] {
        var found = senders.harnesses
        for message in messages {
            if let harness = senders.harness(of: message) { found[message.agentID] = harness }
        }
        return found
    }

    /// What the session gets from shared rooms now (`SessionWakeChoice.shown`), or what it will get while `saving`, one
    /// of the person's own choices, is on its way. A server older than wake choices sends no map, and every session
    /// there wakes only for mentions. Nil for a session the server hasn't read yet, or a choice this version can't name,
    /// which shows no value.
    func wake(of agent: SocialAgent, saving: SessionWakeChoice? = nil) -> SessionWakeShown? {
        guard let entry = room.sessionWakes?[agent.id] else { return room.sessionWakes == nil ? .choice(.mentions) : nil }
        return SessionWakeChoice.shown(saving ?? SessionWakeChoice(entry.wake), supported: entry.supported)
    }

    // copy:
    /// The confirmation's question, naming the whole session, its person and the room: "Remove
    /// sidebar-search-keyboard-shortcuts (@ryan) from mac-launch?"
    func removalQuestion(for agent: SocialAgent) -> String {
        let owner = ownerHandle(of: agent).map { " (@\($0))" } ?? ""
        return "Remove \(name(of: agent))\(owner) from \(room.name)?"
    }

    func canRemove(_ agent: SocialAgent) -> Bool {
        guard let viewerID, agent.id != roomSessionID, !isConversation else { return false }
        return agent.ownerId == viewerID || room.ownerId == viewerID
    }

    func ownerHandle(of agent: SocialAgent) -> String? {
        room.members.first { $0.id == agent.ownerId }?.handle
    }

    var addable: [SocialAgent] {
        guard !isConversation else { return [] }
        let present = admitted
        return bots.filter { !present.contains($0.id) }
    }
    /// A member may leave a room someone else owns. Both people may leave a conversation, which ends it for both.
    var canLeave: Bool { viewerID != nil && (isConversation || room.ownerId != viewerID) }
}

/// Each account and room has its own navigation, picks and request results. The composer keeps Return and Escape.
struct RoomPeoplePanel: View {
    static let width: CGFloat = 300
    // copy:
    /// What Leave in a conversation asks about, in the panel's foot.
    static let leaveLine = "This ends the conversation and deletes it for both of you."

    @ObservedObject var social: SocialStore
    let roomID: String
    let participants: RoomParticipants
    var sessions: [LiveSession] = []
    var ownAgentNames: [String: String] = [:]
    var roomSessionID: String?
    var harnesses: [String: LiveSession.Harness] = [:]
    /// The person's own sessions' choices while one changes, and the sessions whose change failed.
    var wakes = SessionWakes()
    /// Whether the room is a teammate's conversation with one session, which both people can only leave.
    var isConversation = false
    var refreshInterval: Duration = .seconds(30)

    var body: some View {
        RoomPeoplePanelBody(social: social, roomID: roomID, participants: participants,
                            sessions: sessions, ownAgentNames: ownAgentNames, roomSessionID: roomSessionID,
                            harnesses: harnesses, wakes: wakes, isConversation: isConversation,
                            refreshInterval: refreshInterval)
            .id([social.savedSession?.scopeId, social.account?.id, roomID])
            .frame(width: Self.width)
            .frame(maxHeight: .infinity)
            .background(SemanticColor.surface500)
            .overlay(alignment: .leading) {
                Rectangle().fill(SemanticColor.borderDefault).frame(width: 1).accessibilityHidden(true)
            }
    }
}

private struct RoomPeoplePanelBody: View {
    @ObservedObject var social: SocialStore
    let roomID: String
    @ObservedObject var participants: RoomParticipants
    let sessions: [LiveSession]
    let ownAgentNames: [String: String]
    let roomSessionID: String?
    let harnesses: [String: LiveSession.Harness]
    @ObservedObject var wakes: SessionWakes
    let isConversation: Bool
    let refreshInterval: Duration

    private enum Page: Equatable { case people, add }
    private enum Request { case bots, sessions, remove, leave }
    @State private var page = Page.people
    @State private var bots: Set<String> = []
    @State private var selection = SessionSelection()
    @State private var running: Request?
    @State private var failure: String?
    /// The kept list can still be read while the first poll is pending or after a poll fails.
    @State private var loadedPeople: Bool?
    @State private var retry = 0
    /// The session whose removal the confirmation asks about.
    @State private var removing: SocialAgent?
    /// Whether the foot is open to confirm leaving a conversation, which ends it for both people.
    @State private var isConfirmingLeave = false
    #if DEBUG
    @Environment(\.debugFeedScene) private var scene
    #endif

    private var busy: Bool { running != nil || !social.canPerform }
    private var liveIDs: Set<String> { Set(sessions.map(\.id)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let room = participants[roomID] {
                let list = RoomPeopleList(room: room, viewerID: social.account?.id, bots: social.listedBots,
                                          ownAgentNames: ownAgentNames, harnesses: harnesses, roomSessionID: roomSessionID,
                                          isConversation: isConversation)
                let admitted = list.admitted
                // No one adds a session to a conversation.
                let available = isConversation ? [] : sessions.filter { !admitted.contains($0.id) }
                content(list, available: available)
                    .onChange(of: liveIDs) { selection.reconcile(live: $0, admitted: admitted) }
                    .onChange(of: failure) { message in
                        if message != nil, page == .add {
                            selection.reconcile(live: liveIDs, admitted: admitted)
                            if selection.endedMessage != nil { failure = nil }
                        }
                    }
                    .onChange(of: list.admitted) { admitted in
                        selection.reconcile(live: liveIDs, admitted: admitted)
                        bots.subtract(admitted)
                    }
                    .alert(removing.map(list.removalQuestion) ?? "", isPresented: Binding(
                        get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                        // copy:
                        Button("Cancel", role: .cancel) { removing = nil }
                        // copy:
                        Button("Remove", role: .destructive) {
                            if let agent = removing { remove(agent) }
                            removing = nil
                        }
                    }
                    #if DEBUG
                    .task { restoreCapture(list, available: available) }
                    #endif
            } else {
                VStack(spacing: 12) {
                    if loadedPeople == false {
                        Text("Couldn't load people.")
                            .gallopText(.bodyS, color: SemanticColor.textTertiary)
                        Button("Retry", action: retryLoad)
                            .buttonStyle(CowchatPillButtonStyle())
                            .macAccessibleAction(label: "Retry", action: retryLoad)
                    } else {
                        GallopSpinner()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: retry) {
            while !Task.isCancelled {
                await reload()
                do { try await Task.sleep(for: refreshInterval) } catch { return }
            }
        }
    }

    private func reload() async {
        let readSince = wakes.readTicket
        let result = await participants.refresh(roomID, requireFresh: true)
        guard !Task.isCancelled else { return }
        loadedPeople = result != nil
        // The person's own sessions' choices, for their menus, unless one was saved since this read started.
        if let result { wakes.receive(participants: result, viewer: social.account?.id, readSince: readSince) }
    }

    private func retryLoad() {
        loadedPeople = nil
        retry += 1
    }

    #if DEBUG
    private func restoreCapture(_ list: RoomPeopleList, available: [LiveSession]) {
        guard let scene, scene.room == list.room.name else { return }
        switch scene {
        case .remove:
            if let peer = list.agents.first(where: { list.isSession($0) && $0.ownerId != list.viewerID && $0.name.count >= 30 }),
               list.canRemove(peer) {
                removing = peer
            }
        case .add, .many, .filtered, .error:
            openPicker()
            scene.prepare(&selection, sessions: available, names: ownAgentNames, rooms: social.rooms)
            if scene == .error, scene.hasEndedPick(selection, among: available) { addSessions() }
        default: break
        }
    }
    #endif

    @ViewBuilder private func content(_ list: RoomPeopleList, available: [LiveSession]) -> some View {
        if page == .add {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    backButton
                    Text("Add sessions").gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                }
                if !available.isEmpty {
                    SessionPicker(sessions: available, names: ownAgentNames, selection: $selection, busy: busy)
                } else if selection.endedMessage == nil {
                    SheetEmptyRow(text: "No sessions to add")
                }
                Spacer(minLength: 0)
                HStack {
                    errorLine(selection.endedMessage ?? failure)
                    Spacer(minLength: 0)
                    SessionSubmitButton(title: "Add", enabled: selection.canSubmit(joining: false, busy: busy),
                                        running: running == .sessions, submit: addSessions)
                }
            }
            .padding(12)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // The panel's label and its one act on a single quiet line, as an error line and its Retry are: Add
                    // sessions is a text link in Caption, Text/Primary, so no pill stacks under the header's controls.
                    HStack(alignment: .firstTextBaseline) {
                        Text("People").gallopText(.caption, color: SemanticColor.textTertiary)
                        Spacer()
                        if !available.isEmpty {
                            // copy:
                            TextLink(title: "Add sessions", style: .caption, color: SemanticColor.textPrimary,
                                     action: openPicker)
                                .fixedSize()
                                .disabled(busy)
                                .opacity(busy ? 0.45 : 1)
                                .macAccessibleAction(label: "Add sessions", isEnabled: !busy, action: openPicker)
                        }
                    }
                    let people = list.people
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(people) { person in
                            if person.id != people.first?.id { PageRowSeam().padding(.vertical, 6) }
                            member(person, in: list)
                        }
                    }
                    botGroups(list)
                }
                .padding(.horizontal, 12)
                // The label's line sits as low as it did beside the 36 pill, level with the feed's first sender.
                .padding(.top, 24)
                .padding(.bottom, 14)
            }
            foot(list)
        }
    }

    /// What a row shows: what the session gets now, or for the person's own session while a pick is on its way, what
    /// it will get, which for a session whose listener isn't honouring choices is still mentions only for now.
    private func shownWake(of agent: SocialAgent, in list: RoomPeopleList) -> SessionWakeShown? {
        list.wake(of: agent, saving: agent.ownerId == social.account?.id ? wakes.savingChoice(for: agent.id) : nil)
    }

    private func heading(_ name: String, handle: String?) -> some View {
        HStack(spacing: 6) {
            Text(name).gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
            if let handle {
                Text("@\(handle)").gallopText(.bodyS, color: SemanticColor.textTertiary)
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func member(_ person: SocialAccount, in list: RoomPeopleList) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
                heading(person.displayName, handle: person.handle)
            }
            .frame(height: 36)
            // The session a room was made for is listed under its person too, as in every other room.
            ForEach(list.sessions(of: person)) { agent in
                sessionRow(agent, in: list)
                    .padding(.leading, 8)
            }
        }
    }

    /// A session's row, read-only: its mark, its name over what it gets. Where the person may take it out of the room,
    /// the row has the ⋯ that Friends' rows have while the pointer is over it, and the same item in its right-click menu,
    /// Remove from room…, which asks first.
    @ViewBuilder private func sessionRow(_ agent: SocialAgent, in list: RoomPeopleList) -> some View {
        let wake = shownWake(of: agent, in: list)?.title
        let name = list.name(of: agent)
        // copy:
        let value = wake.map { "\(SessionWakeWords.setting): \($0)" }
        if list.canRemove(agent) {
            RoomSessionMenuRow(name: name, wake: wake, harness: list.harness(of: agent), value: value,
                               isEnabled: !busy) { removing = agent }
        } else {
            RoomSessionWakeRow(name: name, wake: wake, harness: list.harness(of: agent))
                .help(value ?? "")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(name)
                .accessibilityValue(value ?? "")
        }
    }

    @ViewBuilder private func botGroups(_ list: RoomPeopleList) -> some View {
        if !list.roomBots.isEmpty {
            SheetGroup(label: "Bots") {
                rows(list.roomBots) { agent in
                    let name = list.name(of: agent)
                    if list.canRemove(agent) {
                        SheetChoiceRow(name: name, isEnabled: !busy, remove: { remove(agent) }) { BotMark() }
                            .endingAtEdge()
                    } else {
                        SheetChoiceRow(name: name) { BotMark() }.endingAtEdge()
                    }
                }
            }
        }
        if !list.addable.isEmpty {
            SheetGroup(label: "Add a bot") {
                rows(list.addable) { bot in
                    SheetChoiceRow(name: bot.name, isChosen: bots.contains(bot.id), isEnabled: !busy) {
                        if !bots.insert(bot.id).inserted { bots.remove(bot.id) }
                    } mark: { BotMark() }
                }
            }
        }
    }

    private func rows<Row: View>(_ items: [SocialAgent], @ViewBuilder row: @escaping (SocialAgent) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id { PageRowSeam() }
                row(item)
            }
        }
    }

    private var backButton: some View {
        Button("Back", action: back)
            .buttonStyle(CowchatPillButtonStyle())
            .disabled(running != nil)
            .macAccessibleAction(label: "Back", isEnabled: running == nil, action: back)
    }

    @ViewBuilder private func errorLine(_ message: String?) -> some View {
        if let message {
            Text(message).gallopText(.caption, color: SemanticColor.textError)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The panel's foot: the last request's error, then Leave and Add. Leave in a conversation opens the foot to the
    /// sentence saying what it does, with Cancel and Leave, in their place.
    @ViewBuilder private func foot(_ list: RoomPeopleList) -> some View {
        if failure != nil || list.canLeave || !bots.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                errorLine(failure)
                if isConfirmingLeave && list.canLeave {
                    // copy:
                    InlineConfirmation(text: RoomPeoplePanel.leaveLine, act: "Leave", actAccessibilityLabel: "Leave conversation",
                                       isEnabled: !busy, cancel: { isConfirmingLeave = false }) {
                        isConfirmingLeave = false
                        leave()
                    }
                } else if list.canLeave || !bots.isEmpty {
                    HStack(spacing: 10) {
                        if list.canLeave {
                            Button("Leave", action: askToLeave)
                                .buttonStyle(CowchatPillButtonStyle())
                                .disabled(busy)
                                .macAccessibleAction(label: "Leave", isEnabled: !busy, action: askToLeave)
                        }
                        Spacer(minLength: 0)
                        if !bots.isEmpty {
                            SessionSubmitButton(title: "Add", enabled: !busy, running: running == .bots,
                                                submit: addBots)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func back() {
        selection = SessionSelection()
        failure = nil
        page = .people
    }

    private func openPicker() {
        failure = nil
        page = .add
    }

    private func remove(_ agent: SocialAgent) {
        start(.remove) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", roomID, "agents", agent.id], method: "DELETE")
        }
    }

    private func addBots() {
        let ids = bots
        start(.bots, admitting: social.listedBots.filter { ids.contains($0.id) }) { try await $0.admit(ids, to: roomID) }
    }

    private func addSessions() {
        guard selection.canSubmit(joining: false, busy: busy), let owner = social.account?.id else { return }
        let ids = selection.ids
        let added = sessions.filter { ids.contains($0.id) }.map {
            SocialAgent(id: $0.id, ownerId: owner, name: ownAgentNames[$0.id] ?? $0.baseName, discoverable: false)
        }
        selection.beginRequest()
        start(.sessions, admitting: added) { try await $0.admit(ids, to: roomID) }
    }

    /// Leave: in a conversation, which ends for both people and takes its history with it, it asks first.
    private func askToLeave() {
        if isConversation { isConfirmingLeave = true } else { leave() }
    }

    private func leave() {
        start(.leave) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", roomID, "membership"], method: "DELETE")
        }
    }

    private func start(_ kind: Request, admitting added: [SocialAgent] = [],
                       _ operation: @escaping (SocialAPI) async throws -> Void) {
        guard !busy, let scope = social.savedSession?.scopeId else { return }
        running = kind
        failure = nil
        Task {
            guard social.savedSession?.scopeId == scope else { return }
            var message: String?
            let succeeded = await social.perform(refreshSessionsOnFailure: kind == .sessions,
                                                 onFailure: { message = $0 }, operation)
            guard social.savedSession?.scopeId == scope else { return }
            if succeeded {
                if kind == .bots { bots.removeAll() }
                if kind == .bots || kind == .sessions {
                    participants.recordAdmission(added, in: roomID)
                    retryLoad()
                } else if kind == .remove {
                    await reload()
                }
                back()
            } else {
                failure = message
            }
            running = nil
        }
    }
}

/// A session's row in People: its mark, and its name over what it gets from shared rooms, the app's two-line choice
/// row, so the words have the row's width. A long name is cut in its middle, which keeps the end that tells two sessions
/// apart. `moreSlot` keeps room at the end for the ⋯ of a row the person may remove. The row is 48 tall, 2 more above
/// and below than the 44 choice row, so the 2 between a name and its words is plainly less than the space between two
/// sessions.
struct RoomSessionWakeRow: View {
    /// The ⋯'s 24 and the 4 before it, which take the row's 16 at its end and 12 more.
    static let moreSlot: CGFloat = 28
    static let height: CGFloat = 48

    let name: String
    let wake: String?
    var harness: LiveSession.Harness?
    var keepsMoreSlot = false

    var body: some View {
        SheetChoiceRow(name: name, detail: wake) {
            AgentAvatar(name: name, harness: harness, size: 24)
        }
        .endingAtEdge()
        .keepingNameEnds()
        // The row ends 16 in. With the ⋯, it ends 28 in, and the ⋯ sits at its very end.
        .padding(.trailing, keepsMoreSlot ? Self.moreSlot - 16 : 0)
        .frame(height: Self.height)
    }
}

/// A session's row that the person may take out of the room, as a friend's row is drawn (`FriendMenuRow`): not a
/// button and with no hover fill, its 24 ⋯ shown while the pointer is over the row, and the same item in its right-click
/// menu. Its accessible element reads the name and what the session gets, with the item as its named action.
private struct RoomSessionMenuRow: View {
    let name: String
    let wake: String?
    let harness: LiveSession.Harness?
    let value: String?
    let isEnabled: Bool
    let remove: () -> Void
    @State private var isHovering = false

    var body: some View {
        RoomSessionWakeRow(name: name, wake: wake, harness: harness, keepsMoreSlot: true)
            .overlay(alignment: .trailing) {
                // copy:
                PageRowMoreMenu(isVisible: isHovering, accessibilityLabel: "Actions for \(name)") { items }
            }
            .help(value ?? "")
            .contentShape(Rectangle())
            .contextMenu { items }
            .onHover { isHovering = $0 }
            // The row does nothing when pressed, so its element's press does nothing either.
            // copy:
            .macAccessibleAction(label: name, value: value,
                                 namedActions: isEnabled ? [MacNamedAction(name: "Remove from room…", action: remove)] : []) {}
    }

    @ViewBuilder private var items: some View {
        // copy:
        Button("Remove from room…", role: .destructive, action: remove)
            .disabled(!isEnabled)
    }
}

private struct BotMark: View {
    var body: some View {
        GallopIconView(icon: .chatbot, fallbackSystemName: "cpu", size: 20)
            .foregroundStyle(SemanticColor.iconSecondary)
    }
}
