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

    /// The shipped listeners only wait for mentions. A saved faster choice needs a recent versioned heartbeat.
    func wake(of agent: SocialAgent) -> String {
        guard let entry = room.sessionWakes?[agent.id], entry.supported else { return "Mentions" }
        switch (entry.wake.mode, entry.wake.roundupMinutes) {
        case ("mentions", nil): return "Mentions"
        case ("roundup", 15): return "Mentions + 15m"
        case ("roundup", 30): return "Mentions + 30m"
        case ("roundup", 60): return "Mentions + 1h"
        case ("all", nil): return "Every message"
        default: return "Unavailable"
        }
    }

    func canRemove(_ agent: SocialAgent) -> Bool {
        viewerID != nil && (agent.ownerId == viewerID || room.ownerId == viewerID)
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
    let participants: SocialParticipants?
    var sessions: [LiveSession] = []
    var ownAgentNames: [String: String] = [:]
    var roomSessionID: String?
    var harnesses: [String: LiveSession.Harness] = [:]
    var refreshInterval: Duration = .seconds(30)
    let reload: (String) async -> SocialParticipants?

    var body: some View {
        RoomPeoplePanelBody(social: social, roomID: roomID,
                            participants: participants?.roomId == roomID ? participants : nil,
                            sessions: sessions, ownAgentNames: ownAgentNames, roomSessionID: roomSessionID,
                            harnesses: harnesses, refreshInterval: refreshInterval, reload: reload)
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
    let participants: SocialParticipants?
    let sessions: [LiveSession]
    let ownAgentNames: [String: String]
    let roomSessionID: String?
    let harnesses: [String: LiveSession.Harness]
    let refreshInterval: Duration
    let reload: (String) async -> SocialParticipants?

    private enum Page: Equatable { case people, add, detail(String) }
    private enum Request { case bots, sessions, remove, leave }
    @State private var page = Page.people
    @State private var bots: Set<String> = []
    @State private var selection = SessionSelection()
    @State private var running: Request?
    @State private var failure: String?
    @State private var couldNotLoad = false
    @State private var retry = 0

    private var busy: Bool { running != nil || !social.canPerform }
    private var liveIDs: Set<String> { Set(sessions.map(\.id)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let room = participants {
                let list = RoomPeopleList(room: room, viewerID: social.account?.id, bots: social.listedBots,
                                          ownAgentNames: ownAgentNames, harnesses: harnesses)
                let admitted = list.admitted
                let available = sessions.filter { !admitted.contains($0.id) }
                content(list, available: available)
                    .onChange(of: liveIDs) { selection.reconcile(live: $0, admitted: admitted) }
                    .onChange(of: failure) { message in
                        if message != nil, page == .add {
                            selection.reconcile(live: liveIDs, admitted: admitted)
                            if selection.ended > 0 { failure = nil }
                        }
                    }
                    .onChange(of: list.admitted) { admitted in
                        if case .detail(let id) = page, !admitted.contains(id) { back() }
                        selection.reconcile(live: liveIDs, admitted: admitted)
                        bots.subtract(admitted)
                    }
                    #if DEBUG
                    .task { restoreCapture(list, available: available) }
                    #endif
            } else {
                VStack(spacing: 12) {
                    if couldNotLoad {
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
                let result = await reload(roomID)
                guard !Task.isCancelled else { return }
                couldNotLoad = result == nil
                do { try await Task.sleep(for: refreshInterval) } catch { return }
            }
        }
    }

    private func retryLoad() {
        couldNotLoad = false
        retry += 1
    }

    #if DEBUG
    private func restoreCapture(_ list: RoomPeopleList, available: [LiveSession]) {
        guard let scene = DebugScreens.feedScene, scene.room == list.room.name else { return }
        switch scene {
        case .peer:
            if let peer = list.agents.first(where: { $0.ownerId != list.viewerID && $0.name == "sidebar-search" }) {
                showDetail(peer)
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
        switch page {
        case .add:
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    backButton
                    Text("Add sessions").gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                }
                if !available.isEmpty {
                    SessionPicker(sessions: available, names: ownAgentNames, selection: $selection, busy: busy)
                } else if selection.ended == 0 {
                    SheetEmptyRow(text: "No sessions to add")
                }
                Spacer(minLength: 0)
                errorLine(selection.endedMessage ?? failure)
                HStack {
                    Spacer()
                    SessionSubmitButton(title: "Add", enabled: selection.canSubmit(joining: false, busy: busy),
                                        running: running == .sessions, submit: addSessions)
                }
            }
            .padding(12)
        case .detail(let id):
            if let agent = list.agents.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 10) {
                        backButton
                        AgentAvatar(name: list.name(of: agent), harness: list.harness(of: agent), size: 24)
                        if agent.id != roomSessionID {
                            Text(list.name(of: agent))
                                .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                                .lineLimit(1)
                        }
                    }
                    SheetGroup(label: "Wake in shared rooms") {
                        Text(list.wake(of: agent)).gallopText(.bodyM, color: SemanticColor.textPrimary)
                    }
                    if list.canRemove(agent) {
                        PageRowSeam()
                        Button("Remove") { remove(agent) }
                            .buttonStyle(CowchatPillButtonStyle())
                            .disabled(busy)
                            .macAccessibleAction(label: "Remove", isEnabled: !busy) { remove(agent) }
                    }
                    errorLine(failure)
                    Spacer(minLength: 0)
                }
                .padding(16)
            }
        case .people:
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
                    ForEach(list.people) { person in
                        member(person, in: list)
                    }
                    botGroups(list)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
            foot(list)
        }
    }

    private func member(_ person: SocialAccount, in list: RoomPeopleList) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetChoiceRow(name: person.displayName, fact: "@\(person.handle)") {
                SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
            }
            .endingAtEdge()
            ForEach(list.sessions(of: person)) { agent in
                PageRowSeam()
                let bound = agent.id == roomSessionID
                let name = list.name(of: agent)
                let wake = list.wake(of: agent)
                Button { showDetail(agent) } label: {
                    // The header already names this room's own session.
                    if bound {
                        SheetGroup(label: "Wake in shared rooms") {
                            SheetChoiceRow(name: wake) {
                                AgentAvatar(name: name, harness: list.harness(of: agent), size: 24)
                            }.endingAtEdge()
                        }
                    } else {
                        SheetChoiceRow(name: name, fact: wake) {
                            AgentAvatar(name: name, harness: list.harness(of: agent), size: 24)
                        }.endingAtEdge().fittingFact()
                    }
                }
                .buttonStyle(PageRowButtonStyle())
                .focusable(false)
                .disabled(busy)
                .macAccessibleAction(label: bound ? "Wake in shared rooms" : name,
                                     value: bound ? wake : "Wake in shared rooms, \(wake)", takesSpace: true,
                                     isEnabled: !busy) { showDetail(agent) }
            }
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
        start(.bots) { try await $0.admit(ids, to: roomID) }
    }

    private func addSessions() {
        guard selection.canSubmit(joining: false, busy: busy) else { return }
        let ids = selection.ids
        selection.beginRequest()
        start(.sessions) { try await $0.admit(ids, to: roomID) }
    }

    private func leave() {
        start(.leave) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", roomID, "membership"], method: "DELETE")
        }
    }

    private func start(_ kind: Request, _ operation: @escaping (SocialAPI) async throws -> Void) {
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
                if kind != .leave { _ = await reload(roomID) }
                back()
            } else {
                failure = message
            }
            running = nil
        }
    }
}

private struct BotMark: View {
    var body: some View {
        GallopIconView(icon: .chatbot, fallbackSystemName: "cpu", size: 20)
            .foregroundStyle(SemanticColor.iconSecondary)
    }
}
