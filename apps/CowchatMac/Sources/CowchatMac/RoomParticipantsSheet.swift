import SwiftUI
import CowchatKit

/// Who may use People… in a room's menu: rooms on the account's server, which signs in with a `csoc_` key, where the
/// API-key server's rooms offer Invites… instead.
enum RoomPeople {
    static func isOffered(isLocal: Bool, apiKey: String) -> Bool {
        !isLocal && apiKey.hasPrefix("csoc_")
    }
}

/// What People… shows for one account room (Mac redesign plan, D2): its people, its agents named and marked as the room
/// names and marks them (`SenderName`, `RoomSenders`), which of those agents the viewer may remove, and which of the
/// viewer's bots can be added.
struct RoomPeopleList {
    let room: SocialParticipants
    let viewerID: String?
    /// The viewer's bots as Settings lists them (`SocialStore.listedBots`).
    let bots: [SocialAgent]
    /// The viewer's own sessions' names by agent ID, as their rooms name them.
    var ownAgentNames: [String: String] = [:]
    /// The harness of each session the room knows one for, by agent ID (`harnesses(senders:messages:)`).
    var harnesses: [String: LiveSession.Harness] = [:]

    var people: [SocialAccount] { room.members }
    var agents: [SocialAgent] { room.agents }

    func name(of agent: SocialAgent) -> String {
        SenderName(viewerID: viewerID, members: room.members, ownAgentNames: ownAgentNames).agent(agent)
    }

    /// The harness whose mark an agent's row draws, as the room draws the agent's messages (C3). Nil for a bot, or for
    /// a session the room has no harness for, which draws its first letter as the room does.
    func harness(of agent: SocialAgent) -> LiveSession.Harness? { harnesses[agent.id] }

    /// The harnesses the room draws its senders' marks with: the viewer's live sessions, and each agent whose loaded
    /// messages carry one (`RoomSenders.harness(of:)`), the newest message winning.
    static func harnesses(senders: RoomSenders, messages: [ChatMessage]) -> [String: LiveSession.Harness] {
        var found = senders.harnesses
        for message in messages {
            if let harness = senders.harness(of: message) { found[message.agentID] = harness }
        }
        return found
    }

    /// Remove shows on an agent the viewer owns, and on every agent in a room the viewer owns, as the server allows.
    func canRemove(_ agent: SocialAgent) -> Bool {
        viewerID != nil && (agent.ownerId == viewerID || room.ownerId == viewerID)
    }

    /// The viewer's bots that aren't in the room.
    var addable: [SocialAgent] { bots.filter { bot in !room.agents.contains { $0.id == bot.id } } }

    /// Leave is for a member who doesn't own the room.
    var canLeave: Bool { viewerID != nil && room.ownerId != viewerID }

    /// How many rows each part holds: People, then Agents and Add an agent when they have any.
    var groups: [Int] { [people.count] + [agents.count, addable.count].filter { $0 > 0 } }

    /// The parts' height: each a Caption label, 4, and its 44 rows with 8 seams between them, 20 apart. The sheet's
    /// parts scroll within it when the window is too short for them.
    var height: CGFloat {
        let parts = groups.map { rows in PageLayout.captionLine + 4 + CGFloat(rows) * 44 + CGFloat(max(rows - 1, 0)) * 8 }
        return parts.reduce(0, +) + CGFloat(max(parts.count - 1, 0)) * 20
    }
}

/// People… in an account room's menu, drawn from Add person and the Join sheet: the room's name, then "People" with a
/// row per member and their @handle, "Agents" with a row per agent, its Claude or Codex mark, and Remove on those the
/// viewer may take out, and "Add an agent" with a tick row per bot of the viewer's that isn't in the room. The
/// @handles, the Remove buttons and the ticks end on one right edge. Leave sits at the left for a member who doesn't
/// own the room, and Done, and Add once a bot is ticked, at the right.
struct RoomParticipantsSheet: View {
    @ObservedObject var social: SocialStore
    @Binding var participants: SocialParticipants?
    var ownAgentNames: [String: String] = [:]
    /// The harness of each session the room knows one for (`RoomPeopleList.harnesses(senders:messages:)`).
    var harnesses: [String: LiveSession.Harness] = [:]
    @State private var picked: Set<String> = []
    /// The request the person started here, which `social.busy`, shared with every request, can't tell apart.
    @State private var running: Request?

    private enum Request { case add, remove, leave }

    var body: some View {
        if let room = participants {
            let list = RoomPeopleList(room: room, viewerID: social.account?.id, bots: social.listedBots,
                                      ownAgentNames: ownAgentNames, harnesses: harnesses)
            SheetFrame(title: room.name, error: social.errorMessage) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) { parts(list) }
                }
                .scrollIndicators(.automatic)
                .frame(minHeight: 44, idealHeight: list.height, maxHeight: list.height, alignment: .top)
            } buttons: {
                buttons(list)
            }
        }
    }

    @ViewBuilder private func parts(_ list: RoomPeopleList) -> some View {
        // copy:
        SheetGroup(label: "People") {
            rows(list.people) { person in
                SheetChoiceRow(name: person.displayName, fact: "@\(person.handle)") {
                    SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
                }
                .endingAtEdge()
            }
        }
        if !list.agents.isEmpty {
            // copy:
            SheetGroup(label: "Agents") {
                rows(list.agents) { agent in
                    let name = list.name(of: agent)
                    let harness = list.harness(of: agent)
                    if list.canRemove(agent) {
                        SheetChoiceRow(name: name, isEnabled: !social.busy) {
                            remove(agent, from: list.room)
                        } mark: {
                            AgentAvatar(name: name, harness: harness, size: 24)
                        }
                        .endingAtEdge()
                    } else {
                        SheetChoiceRow(name: name) { AgentAvatar(name: name, harness: harness, size: 24) }
                            .endingAtEdge()
                    }
                }
            }
        }
        if !list.addable.isEmpty {
            // copy:
            SheetGroup(label: "Add an agent") {
                rows(list.addable) { bot in
                    SheetChoiceRow(name: bot.name, isChosen: picked.contains(bot.id), isEnabled: !social.busy) {
                        if picked.contains(bot.id) { picked.remove(bot.id) } else { picked.insert(bot.id) }
                    } mark: {
                        BotMark()
                    }
                }
            }
        }
    }

    private func rows<Item: Identifiable, Row: View>(_ items: [Item],
                                                     @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { PageRowSeam() }
                row(item)
            }
        }
    }

    private func buttons(_ list: RoomPeopleList) -> some View {
        let ticked = !picked.isEmpty
        let adding = running == .add
        return HStack(spacing: 10) {
            if list.canLeave {
                // copy:
                Button("Leave") { leave(list.room) }
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(social.busy)
                    .macAccessibleAction(label: "Leave", isEnabled: !social.busy) { leave(list.room) }
            }
            Spacer(minLength: 0)
            SheetDoneButton(prominent: !ticked) { participants = nil }
            if ticked {
                Button { add(to: list.room) } label: {
                    HStack(spacing: 6) {
                        if adding { GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16) }
                        // copy:
                        Text("Add")
                    }
                }
                .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: adding))
                .keyboardShortcut(.defaultAction)
                .disabled(social.busy)
                .macAccessibleAction(label: "Add", isEnabled: !social.busy) { add(to: list.room) }
            }
        }
    }

    private func remove(_ agent: SocialAgent, from room: SocialParticipants) {
        start(.remove) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "agents", agent.id],
                                                                method: "DELETE")
            participants = try await api.social(["rooms", room.roomId, "participants"])
        }
    }

    private func add(to room: SocialParticipants) {
        let ids = picked.sorted()
        start(.add) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "agents"], method: "POST",
                                                                body: ["agent_ids": ids])
            picked = []
            participants = try await api.social(["rooms", room.roomId, "participants"])
        }
    }

    private func leave(_ room: SocialParticipants) {
        start(.leave) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "membership"],
                                                                method: "DELETE")
            participants = nil
        }
    }

    /// Runs one of the sheet's requests, and remembers which until it ends.
    private func start(_ request: Request, _ operation: @escaping (SocialAPI) async throws -> Void) {
        guard running == nil else { return }
        running = request
        Task {
            await social.perform(operation)
            running = nil
        }
    }
}

/// A bot's mark in Add an agent's rows: Gallop's 20 chatbot glyph in Icon/Secondary, as Settings' bot rows draw it.
private struct BotMark: View {
    var body: some View {
        GallopIconView(icon: .chatbot, fallbackSystemName: "cpu", size: 20)
            .foregroundStyle(SemanticColor.iconSecondary)
    }
}
