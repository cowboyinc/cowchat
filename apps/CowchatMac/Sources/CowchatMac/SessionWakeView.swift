import SwiftUI
import CowchatKit

/// The choices this version can both display and send. Attribution belongs to the server.
enum SessionWakeChoice: Hashable {
    enum Interval: Int, CaseIterable {
        case fifteen = 15, thirty = 30, hour = 60

        // copy:
        var words: String { self == .hour ? "hourly" : "every \(rawValue) min" }
    }

    case mentions, roundup(Interval), all

    /// Every choice in the order a menu lists them, from the quietest to the busiest.
    static let menuOrder: [SessionWakeChoice] = [.mentions] + Interval.allCases.reversed().map { .roundup($0) } + [.all]

    init?(_ wake: SocialWake) {
        switch (wake.mode, wake.roundupMinutes) {
        case ("mentions", nil): self = .mentions
        case ("all", nil): self = .all
        case ("roundup", let minutes?):
            guard let interval = Interval(rawValue: minutes) else { return nil }
            self = .roundup(interval)
        default: return nil
        }
    }

    var interval: Interval? {
        if case .roundup(let interval) = self { return interval }
        return nil
    }

    // copy:
    /// What the session gets from the rooms it shares with other people, in the menus and in every list. A mention
    /// wakes the session at once under every choice, so the words say so wherever other messages wait.
    var title: String {
        switch self {
        case .mentions: return "Mentions only"
        case .roundup(let interval): return "Mentions now, others \(interval.words)"
        case .all: return "Every message"
        }
    }

    struct Reply: Decodable {
        let wake: SocialWake
        let supported: Bool
    }

    func save(for id: String, using api: SocialAPI) async throws -> Reply {
        let body: [String: Any]
        switch self {
        case .mentions: body = ["mode": "mentions"]
        case .roundup(let interval): body = ["mode": "roundup", "roundup_minutes": interval.rawValue]
        case .all: body = ["mode": "all"]
        }
        let reply: Reply = try await api.social(["sessions", id, "wake"], method: "PUT", body: body)
        guard SessionWakeChoice(reply.wake) == self else { throw CowchatConnectionError.invalidResponse }
        return reply
    }

    /// What a session does now, as every list shows it. Only a listener that sent a wake-aware heartbeat in the last
    /// 150 seconds (`supported`) honours a saved choice. Any other listener, a Codex session's always and a Claude Code
    /// session's during a long turn, wakes only for mentions. Nil for a choice this version can't name.
    static func inEffect(_ wake: SocialWake, supported: Bool) -> SessionWakeChoice? {
        supported ? SessionWakeChoice(wake) : .mentions
    }
}

// copy:
/// The setting's words.
enum SessionWakeWords {
    /// Its name, in the menus, People's tooltips and a session's detail.
    static let setting = "Messages from shared rooms"
    /// Above the choices when the saved one isn't honoured right now.
    static let notInEffect = "Mentions only for now"
    /// Under whatever showed the session when a change didn't save, before Retry.
    static let failed = "Couldn't change it."
}

/// The owner's own live Claude Code sessions' wake choices, which the sidebar's and the room's menus and Team's rows
/// change. A choice applies when it is picked: the row shows it at once, and goes back with a failure line under it when
/// the server refuses it. Readings come from Team's poll, from a read of the session when its cell is under the pointer
/// or its room opens, and from each save's reply. Codex's listener still waits on mentions only, so a Codex session has
/// no choice to make.
@MainActor
final class SessionWakes: ObservableObject {
    struct Reading: Equatable {
        let wake: SocialWake
        let supported: Bool
    }

    /// What a menu shows for one session, or for every session on one of Team's branches.
    struct Menu: Equatable {
        /// The ticked choice: the one saving, else the saved one when every session has the same.
        let chosen: SessionWakeChoice?
        /// False when the chosen choice is not honoured right now, so the menu says it reads only mentions for now.
        let inEffect: Bool
        /// False while a change is on its way.
        let isEnabled: Bool
    }

    @Published private(set) var readings: [String: Reading] = [:]
    /// The choice each session is changing to, shown at once until the server answers.
    @Published private(set) var saving: [String: SessionWakeChoice] = [:]
    /// The choice each session failed to change to, for `failureDuration`, which Retry sends again.
    @Published private(set) var failed: [String: SessionWakeChoice] = [:]
    /// How long a failure line stays. A debug capture holds it for the whole run.
    var failureDuration: Duration = .seconds(8)
    /// Runs before each save. A debug capture fails or slows its first save with it, as tests do.
    var beforeSave: ((String) async throws -> Void)?
    private var readAt: [String: Date] = [:]
    private var loading: Set<String> = []
    private var failureTokens: [String: UUID] = [:]
    private var generation = 0

    /// The menu for `ids`, or nil when none of them can take a choice: the server is older than wake choices, or none
    /// of the sessions is the person's own live Claude Code session.
    func menu(for ids: [String], social: SocialStore) -> Menu? {
        guard social.sessionWakeSupported, !ids.isEmpty else { return nil }
        let chosen = ids.map { saving[$0] ?? readings[$0].flatMap { SessionWakeChoice($0.wake) } }
        let common = Set(chosen).count == 1 ? chosen[0] : nil
        let supported = ids.allSatisfy { readings[$0]?.supported ?? true }
        return Menu(chosen: common, inEffect: supported || common == .mentions || common == nil,
                    isEnabled: ids.allSatisfy { saving[$0] == nil })
    }

    /// The person's sessions a menu changes: their own live Claude Code sessions among `ids`.
    static func editable(_ ids: [String], live: [LiveSession]) -> [String] {
        let claude = Set(live.filter { $0.harness == .claudeCode }.map(\.id))
        return ids.filter(claude.contains)
    }

    /// Whether any of `ids` failed its last change in the last few seconds.
    func hasFailed(_ ids: [String]) -> Bool { ids.contains { failed[$0] != nil } }

    /// Sends each of `ids`' failed choice again.
    func retry(_ ids: [String], social: SocialStore, participants: RoomParticipants? = nil) async {
        let attempts = Dictionary(grouping: ids.filter { failed[$0] != nil }) { failed[$0]! }
        for (choice, ids) in attempts.sorted(by: { $0.value[0] < $1.value[0] }) {
            await choose(choice, for: ids, social: social, participants: participants)
        }
    }

    /// The choice a list shows for one of the person's own sessions while it saves, else nil.
    func savingChoice(for id: String) -> SessionWakeChoice? { saving[id] }

    func record(_ wake: SocialWake, supported: Bool, for id: String, at date: Date = Date()) {
        let reading = Reading(wake: wake, supported: supported)
        if readings[id] != reading { readings[id] = reading }
        readAt[id] = date
    }

    /// Takes the person's own sessions from Team's reply. Teammates' sessions are read-only, so they are not kept.
    func receive(team people: [TeamPerson], viewer: String?) {
        guard let mine = people.first(where: { $0.account.id == viewer }) else { return }
        for session in mine.sessions {
            if let wake = session.wake, let supported = session.supported {
                record(wake, supported: supported, for: session.id)
            }
        }
    }

    /// Reads one of the person's sessions' choice again when the last reading is older than `maxAge` seconds, so its
    /// menu ticks what is saved.
    func refresh(_ id: String, social: SocialStore, maxAge: TimeInterval = 30) async {
        guard social.sessionWakeSupported, !loading.contains(id), saving[id] == nil,
              Date().timeIntervalSince(readAt[id] ?? .distantPast) > maxAge,
              let api = try? social.readingAPI() else { return }
        let ticket = generation
        loading.insert(id)
        defer { if ticket == generation { loading.remove(id) } }
        guard let reply: SessionWakeChoice.Reply = try? await api.social(["sessions", id, "wake"]),
              ticket == generation, saving[id] == nil else { return }
        record(reply.wake, supported: reply.supported, for: id)
    }

    /// Saves `choice` for each of `ids` that isn't already saving, one after another, as a click on a menu item does.
    /// The rows show the choice at once. A confirmed choice goes into each room's participants, so People shows it
    /// without waiting for its poll. A refused one goes back and its sessions show the failure line.
    func choose(_ choice: SessionWakeChoice, for ids: [String], social: SocialStore,
                participants: RoomParticipants? = nil) async {
        let ids = ids.filter { saving[$0] == nil }
        guard social.sessionWakeSupported, !ids.isEmpty, let scope = social.savedSession?.scopeId else { return }
        let ticket = generation
        for id in ids {
            saving[id] = choice
            clearFailure(id)
        }
        for id in ids {
            var reply: SessionWakeChoice.Reply?
            do {
                try await beforeSave?(id)
                reply = try await choice.save(for: id, using: social.readingAPI())
            } catch {}
            // A reply after `clear`, or for an account that has signed out, changes nothing and shows no failure.
            guard ticket == generation else { return }
            guard social.savedSession?.scopeId == scope else {
                for id in ids { saving[id] = nil }
                return
            }
            saving[id] = nil
            if let reply {
                record(reply.wake, supported: reply.supported, for: id)
                for roomID in participants?.byRoom.keys.sorted() ?? [] {
                    participants?.recordWake(reply.wake, supported: reply.supported, for: id, in: roomID)
                }
            } else {
                fail(id, choice)
            }
        }
    }

    private func fail(_ id: String, _ choice: SessionWakeChoice) {
        let token = UUID()
        failureTokens[id] = token
        failed[id] = choice
        let duration = failureDuration
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.failureTokens[id] == token else { return }
            self.clearFailure(id)
        }
    }

    private func clearFailure(_ id: String) {
        failureTokens[id] = nil
        if failed[id] != nil { failed[id] = nil }
    }

    /// Sign out, or into another account: nothing carries over.
    func clear() {
        generation += 1
        readings = [:]
        saving = [:]
        failed = [:]
        readAt = [:]
        loading = []
        failureTokens = [:]
    }
}

/// The choices as a submenu, "Messages from shared rooms ▸", in the sidebar cell's right-click menu, the session
/// room's ⋯ menu and the right-click menu of the person's own rows on Team. Each choice is a toggle, so the menu ticks
/// the chosen one, as the team field's menu does. Picking one applies it at once.
struct SessionWakeMenuItems: View {
    let menu: SessionWakes.Menu
    let choose: (SessionWakeChoice) -> Void

    var body: some View {
        Menu(SessionWakeWords.setting) {
            if !menu.inEffect {
                Text(SessionWakeWords.notInEffect)
                Divider()
            }
            ForEach(SessionWakeChoice.menuOrder, id: \.self) { choice in
                Toggle(choice.title, isOn: Binding(get: { menu.chosen == choice }, set: { _ in choose(choice) }))
                    .disabled(!menu.isEnabled)
            }
        }
    }

    /// The same choices as a screen reader's named actions, "Messages from shared rooms: Every message", with the
    /// chosen one marked.
    static func namedActions(_ menu: SessionWakes.Menu?,
                             choose: @escaping (SessionWakeChoice) -> Void) -> [MacNamedAction] {
        guard let menu, menu.isEnabled else { return [] }
        return SessionWakeChoice.menuOrder.map { choice in
            // copy:
            MacNamedAction(name: "\(SessionWakeWords.setting): \(choice.title)\(menu.chosen == choice ? ", chosen" : "")") {
                choose(choice)
            }
        }
    }
}

/// The line under a cell or row whose change didn't save: "Couldn't change it." in Caption, Text/Error, as every pane's
/// error line is, then Retry as a text link in Text/Primary, which sends the same choice again.
struct SessionWakeFailureLine: View {
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(SessionWakeWords.failed)
                .gallopText(.caption, color: SemanticColor.textError)
            // copy:
            TextLink(title: "Retry", style: .caption, color: SemanticColor.textPrimary, action: retry)
                .fixedSize()
                .macAccessibleAction(label: "Retry", action: retry)
        }
        .lineLimit(1)
        .frame(height: 16)
    }
}
