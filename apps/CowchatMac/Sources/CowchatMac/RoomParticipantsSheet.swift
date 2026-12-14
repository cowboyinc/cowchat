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

    /// What the session reads in shared rooms now (`SessionWakeChoice.inEffect`). A server older than wake choices
    /// sends no map, and every session there wakes only for mentions. Nil for a session the server hasn't read yet, or
    /// a choice this version can't name, which shows no value.
    func wake(of agent: SocialAgent) -> SessionWakeChoice? {
        guard let entry = room.sessionWakes?[agent.id] else { return room.sessionWakes == nil ? .mentions : nil }
        return SessionWakeChoice.inEffect(entry.wake, supported: entry.supported)
    }

    /// Only Remove from room opens a session's detail. The choice is changed on the session itself.
    func offersDetail(_ agent: SocialAgent) -> Bool { canRemove(agent) }

    func canRemove(_ agent: SocialAgent) -> Bool {
        guard let viewerID, agent.id != roomSessionID else { return false }
        return agent.ownerId == viewerID || room.ownerId == viewerID
    }

    func ownerHandle(of agent: SocialAgent) -> String? {
        room.members.first { $0.id == agent.ownerId }?.handle
    }

    var addable: [SocialAgent] {
        let present = admitted
        return bots.filter { !present.contains($0.id) }
    }
    var canLeave: Bool { viewerID != nil && room.ownerId != viewerID }
}

/// Each account and room has its own navigation, picks and request results. The composer keeps Return and Escape.
struct RoomPeoplePanel: View {
    static let width: CGFloat = 300

    @ObservedObject var social: SocialStore
    let roomID: String
    let participants: RoomParticipants
    var sessions: [LiveSession] = []
    var ownAgentNames: [String: String] = [:]
    var roomSessionID: String?
    var harnesses: [String: LiveSession.Harness] = [:]
    /// The person's own sessions' choices while one changes, and the sessions whose change failed.
    var wakes = SessionWakes()
    var refreshInterval: Duration = .seconds(30)

    var body: some View {
        RoomPeoplePanelBody(social: social, roomID: roomID, participants: participants,
                            sessions: sessions, ownAgentNames: ownAgentNames, roomSessionID: roomSessionID,
                            harnesses: harnesses, wakes: wakes, refreshInterval: refreshInterval)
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
    let refreshInterval: Duration

    private enum Page: Equatable { case people, add, detail(String) }
    private enum Request { case bots, sessions, remove, leave }
    @State private var page = Page.people
    @State private var bots: Set<String> = []
    @State private var selection = SessionSelection()
    @State private var running: Request?
    @State private var failure: String?
    /// The kept list can still be read while the first poll is pending or after a poll fails.
    @State private var loadedPeople: Bool?
    @State private var retry = 0
    #if DEBUG
    @Environment(\.debugFeedScene) private var scene
    #endif

    private var busy: Bool { running != nil || !social.canPerform }
    private var liveIDs: Set<String> { Set(sessions.map(\.id)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let room = participants[roomID] {
                let list = RoomPeopleList(room: room, viewerID: social.account?.id, bots: social.listedBots,
                                          ownAgentNames: ownAgentNames, harnesses: harnesses, roomSessionID: roomSessionID)
                let admitted = list.admitted
                let available = sessions.filter { !admitted.contains($0.id) }
                let detail = detailSession(in: list)
                content(list, available: available, detail: detail)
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
                    .onChange(of: detail?.id) { id in
                        if id == nil, case .detail = page { back() }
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
        let result = await participants.refresh(roomID, requireFresh: true)
        guard !Task.isCancelled else { return }
        loadedPeople = result != nil
    }

    private func retryLoad() {
        loadedPeople = nil
        retry += 1
    }

    private func detailSession(in list: RoomPeopleList) -> SocialAgent? {
        guard case .detail(let id) = page else { return nil }
        return list.agents.first { $0.id == id && list.offersDetail($0) }
    }

    #if DEBUG
    private func restoreCapture(_ list: RoomPeopleList, available: [LiveSession]) {
        guard let scene, scene.room == list.room.name else { return }
        switch scene {
        case .peer:
            if let peer = list.agents.first(where: { list.isSession($0) && $0.ownerId != list.viewerID && $0.name.count >= 30 }),
               list.canRemove(peer) {
                showDetail(peer)
            }
        case .ownDetail:
            if let own = list.agents.first(where: { list.isSession($0) && list.name(of: $0) == "inbox-badges" }),
               list.canRemove(own) {
                showDetail(own)
            }
        case .add, .many, .filtered, .error:
            openPicker()
            scene.prepare(&selection, sessions: available, names: ownAgentNames, rooms: social.rooms)
            if scene == .error, scene.hasEndedPick(selection, among: available) { addSessions() }
        default: break
        }
    }
    #endif

    @ViewBuilder private func content(_ list: RoomPeopleList, available: [LiveSession], detail: SocialAgent?) -> some View {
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
        } else if let agent = detail {
            let name = list.name(of: agent)
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 10) {
                    backButton
                    AgentAvatar(name: name, harness: list.harness(of: agent), size: 24)
                    heading(name, handle: list.ownerHandle(of: agent))
                }
                if let wake = shownWake(of: agent, in: list) {
                    SheetGroup(label: SessionWakeWords.setting) {
                        Text(wake.title)
                            .gallopText(.bodyM, color: SemanticColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            // copy:
                            .help(agent.ownerId == social.account?.id
                                  ? "Right-click \(name) in the sidebar to change it." : "")
                    }
                }
                // copy:
                Button("Remove from room") { remove(agent) }
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(busy)
                    .macAccessibleAction(label: "Remove from room", isEnabled: !busy) { remove(agent) }
                errorLine(failure)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("People").gallopText(.caption, color: SemanticColor.textTertiary)
                        Spacer()
                        if !available.isEmpty {
                            Button("Add sessions", action: openPicker)
                                .buttonStyle(CowchatPillButtonStyle())
                                .disabled(busy)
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
                .padding(.vertical, 14)
            }
            foot(list)
        }
    }

    /// The choice a row shows: the person's own session's while it saves, else what the session does now.
    private func shownWake(of agent: SocialAgent, in list: RoomPeopleList) -> SessionWakeChoice? {
        if agent.ownerId == social.account?.id, let saving = wakes.savingChoice(for: agent.id) { return saving }
        return list.wake(of: agent)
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
            ForEach(list.sessions(of: person)) { agent in
                sessionRow(agent, in: list)
                    .padding(.leading, agent.id == roomSessionID ? 0 : 8)
            }
        }
    }

    @ViewBuilder private func sessionRow(_ agent: SocialAgent, in list: RoomPeopleList) -> some View {
        let choice = shownWake(of: agent, in: list)
        let wake = choice?.summary
        let ownRoom = agent.id == roomSessionID
        let label = ownRoom ? SessionWakeWords.setting : list.name(of: agent)
        // copy:
        let value = ownRoom ? wake : wake.map { "\(SessionWakeWords.setting): \($0)" }
        let opensDetail = list.offersDetail(agent)
        let failed = agent.ownerId == social.account?.id && wakes.hasFailed([agent.id])
        // The tooltip gives the menu's whole words, which the value column shortens.
        let row = RoomSessionWakeRow(wake: wake, name: ownRoom ? nil : label, harness: list.harness(of: agent),
                                     opensDetail: opensDetail, failed: failed)
            // copy:
            .help(choice.map { "\(SessionWakeWords.setting): \($0.title)" } ?? "")
        if opensDetail {
            Button { showDetail(agent) } label: {
                row.contentShape(Rectangle())
            }
            .buttonStyle(PageRowButtonStyle())
            .focusable(false)
            .disabled(busy)
            .macAccessibleAction(label: label, value: value, takesSpace: true,
                                 isEnabled: !busy) { showDetail(agent) }
        } else {
            row.accessibilityLabel(label).accessibilityValue(value ?? "")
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

    @ViewBuilder private func foot(_ list: RoomPeopleList) -> some View {
        if failure != nil || list.canLeave || !bots.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                errorLine(failure)
                if list.canLeave || !bots.isEmpty {
                    HStack(spacing: 10) {
                        if list.canLeave {
                            Button("Leave", action: leave)
                                .buttonStyle(CowchatPillButtonStyle())
                                .disabled(busy)
                                .macAccessibleAction(label: "Leave", isEnabled: !busy, action: leave)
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

    private func showDetail(_ agent: SocialAgent) {
        guard page != .detail(agent.id) else { return }
        failure = nil
        page = .detail(agent.id)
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

/// A session's row in People, read-only: its mark and name with what it reads in shared rooms at the end. In the
/// session's own room the header already names it, so the row is the setting's name and the value. A change of the
/// person's own session that didn't save puts the failure line under the row, under the name's start.
struct RoomSessionWakeRow: View {
    let wake: String?
    var name: String?
    var harness: LiveSession.Harness?
    var opensDetail = false
    var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            line
            if failed {
                // 4 under the row's text, which sits centred in its 44.
                SessionWakeFailureLine()
                    .padding(.leading, name == nil ? 12 : SheetChoiceRow<EmptyView>.nameLeading)
                    .padding(.top, -8)
                    .padding(.bottom, 8)
            }
        }
    }

    private var line: some View {
        Group {
            if let name {
                SheetChoiceRow(name: name, fact: wake) {
                    AgentAvatar(name: name, harness: harness, size: 24)
                }.endingAtEdge().fittingFact()
            } else {
                // The room header already names the session.
                HStack(spacing: 0) {
                    Text(SessionWakeWords.setting).gallopText(.bodyS, color: SemanticColor.textPrimary)
                    Spacer(minLength: 8)
                    if let wake {
                        Text(wake).gallopText(.bodyS, color: SemanticColor.textTertiary)
                    }
                }
                .lineLimit(1)
                .padding(.leading, 12)
                .padding(.trailing, 16)
                .frame(height: 44)
                .accessibilityElement(children: .combine)
            }
        }
        .overlay(alignment: .trailing) {
            // Both rows already leave 16 points after the value.
            if opensDetail {
                GallopIconView(icon: .chevronRightExtraSmall, fallbackSystemName: "chevron.right", size: 12)
                    .foregroundStyle(SemanticColor.iconTertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct BotMark: View {
    var body: some View {
        GallopIconView(icon: .chatbot, fallbackSystemName: "cpu", size: 20)
            .foregroundStyle(SemanticColor.iconSecondary)
    }
}
