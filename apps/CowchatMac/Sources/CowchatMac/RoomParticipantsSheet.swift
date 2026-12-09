import SwiftUI
import CowchatKit

/// Which rooms offer the People panel: rooms on the account's server, which signs in with a `csoc_` key, where the
/// API-key server's rooms offer Invites… instead.
enum RoomPeople {
    static func isOffered(isLocal: Bool, apiKey: String) -> Bool {
        !isLocal && apiKey.hasPrefix("csoc_")
    }
}

/// What the People panel shows for one account room (Mac redesign plan, D2): its people, its agents named and marked
/// as the room names and marks them (`SenderName`, `RoomSenders`), which of those agents the viewer may remove, and
/// which of the viewer's bots can be added.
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
}

/// One of the People panel's requests, with the account and room it was for. The panel stays open as the person
/// moves from room to room (Patrick, 8 Dec), so a request's answer is taken only by the panel showing its room for its
/// account.
struct RoomPeopleRequest: Equatable {
    enum Kind { case add, remove, leave }

    let kind: Kind
    let accountID: String?
    let roomID: String

    func isFor(roomID: String, accountID: String?) -> Bool {
        self.roomID == roomID && self.accountID == accountID
    }
}

/// The People panel at an account room's right (Patrick, 8 Dec), which the room header's people button opens and
/// closes; the panel has no close button of its own. It lists what People… listed, drawn from Add person and the Join
/// sheet: "People" with a row per member and their @handle, "Agents" with a row per agent, its Claude or Codex mark,
/// and Remove on those the viewer may take out, and "Add an agent" with a tick row per bot of the viewer's that isn't
/// in the room. The @handles, the Remove buttons and the ticks end on one right edge, and the parts scroll. At the
/// panel's foot are Leave at the left for a member who doesn't own the room, and Add at the right once a bot is
/// ticked, with a request's error in Caption and Text/Error above them; a panel with none of these has no foot.
/// Neither Escape nor Return presses them, since the message field beside the panel takes both.
///
/// Each room's panel holds its own picks and requests (`RoomPeoplePanelBody`), so nothing ticked or started in one room
/// carries to the next. Add, Remove and Leave each carry the account and room they were for (`RoomPeopleRequest`):
/// their answer reloads that room's people, by its ID, and an error shows only in that room's panel.
struct RoomPeoplePanel: View {
    static let width: CGFloat = 300

    @ObservedObject var social: SocialStore
    let roomID: String
    /// The room's people as they last loaded, or nil until they have.
    let participants: SocialParticipants?
    var ownAgentNames: [String: String] = [:]
    /// The harness of each session the room knows one for (`RoomPeopleList.harnesses(senders:messages:)`).
    var harnesses: [String: LiveSession.Harness] = [:]
    /// Loads a room's people again, by that room's ID, and gives them back, or nil when none have loaded.
    let reload: (String) async -> SocialParticipants?

    var body: some View {
        RoomPeoplePanelBody(social: social, roomID: roomID,
                            participants: participants?.roomId == roomID ? participants : nil,
                            ownAgentNames: ownAgentNames, harnesses: harnesses, reload: reload)
            .id(roomID)
            .frame(width: Self.width)
            .frame(maxHeight: .infinity)
            .background(SemanticColor.surface500)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(SemanticColor.borderDefault)
                    .frame(width: 1)
                    .accessibilityHidden(true)
            }
    }
}

/// One room's People panel, which a new room replaces with its own.
private struct RoomPeoplePanelBody: View {
    @ObservedObject var social: SocialStore
    let roomID: String
    let participants: SocialParticipants?
    let ownAgentNames: [String: String]
    let harnesses: [String: LiveSession.Harness]
    let reload: (String) async -> SocialParticipants?
    @State private var picked: Set<String> = []
    /// The request the person started here, which `social.busy`, shared with every request, can't tell apart.
    @State private var running: RoomPeopleRequest?
    /// The last request's error, with the request it came from.
    @State private var failure: (request: RoomPeopleRequest, message: String)?
    @State private var couldNotLoad = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let room = participants {
                let list = RoomPeopleList(room: room, viewerID: social.account?.id, bots: social.listedBots,
                                          ownAgentNames: ownAgentNames, harnesses: harnesses)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) { parts(list) }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 14)
                }
                .scrollIndicators(.automatic)
                foot(list)
            } else {
                Group {
                    if couldNotLoad {
                        // copy:
                        Text("Couldn't load the people in this room.")
                            .gallopText(.bodyS, color: SemanticColor.textTertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    } else {
                        GallopSpinner()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            couldNotLoad = await reload(roomID) == nil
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

    /// The request's error, then Leave at the left and Add at the right as 36 pills. With no error, no Leave and no
    /// ticked bot there is no foot, and the parts take the panel's height.
    @ViewBuilder private func foot(_ list: RoomPeopleList) -> some View {
        let ticked = !picked.isEmpty
        let adding = running?.kind == .add
        let error = failure.flatMap { $0.request.isFor(roomID: roomID, accountID: social.account?.id) ? $0.message : nil }
        if error != nil || list.canLeave || ticked {
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if list.canLeave || ticked {
                    HStack(spacing: 10) {
                        if list.canLeave {
                            // copy:
                            Button("Leave") { leave(list.room) }
                                .buttonStyle(CowchatPillButtonStyle())
                                .disabled(social.busy)
                                .macAccessibleAction(label: "Leave", isEnabled: !social.busy) { leave(list.room) }
                        }
                        Spacer(minLength: 0)
                        if ticked {
                            Button { add(to: list.room) } label: {
                                HStack(spacing: 6) {
                                    if adding {
                                        GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault)
                                            .frame(width: 16, height: 16)
                                    }
                                    // copy:
                                    Text("Add")
                                }
                            }
                            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: adding))
                            .disabled(social.busy)
                            .macAccessibleAction(label: "Add", isEnabled: !social.busy) { add(to: list.room) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func remove(_ agent: SocialAgent, from room: SocialParticipants) {
        start(.remove) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "agents", agent.id],
                                                                method: "DELETE")
        }
    }

    private func add(to room: SocialParticipants) {
        let ids = picked.sorted()
        start(.add, then: { picked = [] }) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "agents"], method: "POST",
                                                                body: ["agent_ids": ids])
        }
    }

    /// Leaving takes the room out of the account's rooms list, which `SocialStore.perform` lists again.
    private func leave(_ room: SocialParticipants) {
        start(.leave) { api in
            let _: SocialAcknowledgement = try await api.social(["rooms", room.roomId, "membership"],
                                                                method: "DELETE")
        }
    }

    /// Runs one of the panel's requests and remembers it until it ends. Its answer is for its own account and room:
    /// once the account has changed it is dropped, an error shows only in its room's panel, and Add and Remove reload
    /// its room's people by the room's ID, so the panel of a room the person has moved to never takes them.
    private func start(_ kind: RoomPeopleRequest.Kind, then succeeded: @escaping () -> Void = {},
                       _ operation: @escaping (SocialAPI) async throws -> Void) {
        guard running == nil else { return }
        let request = RoomPeopleRequest(kind: kind, accountID: social.account?.id, roomID: roomID)
        running = request
        failure = nil
        Task {
            var message: String?
            await social.perform { api in
                do { try await operation(api) } catch {
                    message = error.localizedDescription
                    throw error
                }
            }
            running = nil
            guard social.account?.id == request.accountID else { return }
            if let message {
                failure = (request, message)
                return
            }
            succeeded()
            if kind != .leave { _ = await reload(request.roomID) }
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
