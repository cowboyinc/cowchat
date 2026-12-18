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
        case .roundup(let interval): return "Mentions now, rest \(interval.words)"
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

    /// What a session gets now, as People and the room's header show it. Only a listener that sent a wake-aware
    /// heartbeat in the last 150 seconds (`supported`) honours a saved choice. Codex's listener never does and waits on
    /// mentions only, which is all it ever gets. A Claude Code session's listener stops honouring it during a long turn
    /// or when it is an older one, and then a saved choice other than mentions shows as mentions only for now, so it
    /// doesn't look lost. Nil for a choice this version can't name.
    static func shown(_ choice: SessionWakeChoice?, supported: Bool,
                      harness: LiveSession.Harness?) -> SessionWakeShown? {
        guard let choice else { return nil }
        if supported || choice == .mentions { return .choice(choice) }
        return harness == .codex ? .choice(.mentions) : .mentionsForNow
    }
}

/// What a session gets now: a choice, or mentions only while its saved choice waits for its listener.
enum SessionWakeShown: Equatable {
    case choice(SessionWakeChoice)
    case mentionsForNow

    var title: String {
        switch self {
        case .choice(let choice): return choice.title
        case .mentionsForNow: return SessionWakeWords.notInEffect
        }
    }
}

// copy:
/// The setting's words.
enum SessionWakeWords {
    /// Its name, in the menus and People's tooltips.
    static let setting = "Messages from shared rooms"
    /// What a Claude Code session gets while its saved choice isn't honoured, in its menu above the choices and in
    /// People and the room's header.
    static let notInEffect = "Mentions only for now"
    /// Above the choices when the sessions a Team row changes have different choices.
    static let different = "Different settings"

    /// The menu's title for `count` sessions: "Messages from shared rooms (3 sessions)" for more than one.
    static func setting(count: Int) -> String { count > 1 ? "\(setting) (\(count) sessions)" : setting }
}

/// The owner's own live Claude Code sessions' wake choices, which the room header's pop-up, the room's and the sidebar
/// cell's menus and Team's rows change. A choice applies when it is picked: everything showing the session shows it at
/// once, and goes back when the server refuses it, with the failure shown once, where the pick was made, until a retry
/// succeeds or another pick is made. Readings come from Team's poll, from People's, from a read of the session when its
/// cell is under the pointer or its room opens, and from each save's reply. A read that started before a save of the
/// same session finished is dropped, so it can't put the old choice back. Codex's listener still waits on mentions only,
/// so a Codex session has no choice to make.
@MainActor
final class SessionWakes: ObservableObject {
    struct Reading: Equatable {
        let wake: SocialWake
        let supported: Bool
    }

    /// Where a pick was made, which is where its failure shows: the session's room (its header's pop-up and its ⋯
    /// menu), its sidebar cell, or one of Team's rows, by its branch's ID.
    enum Origin: Hashable {
        case room(String), sidebar(String), team(String)
    }

    /// A pick the server refused for some or all of its sessions.
    struct Failure: Equatable {
        let choice: SessionWakeChoice
        let attempted: Int
        /// The sessions it didn't change, which Retry picks again.
        let failed: [String]

        // copy:
        /// "Didn't change.", or "Changed 2 of 3." when some did.
        var words: String {
            failed.count < attempted ? "Changed \(attempted - failed.count) of \(attempted)." : "Didn't change."
        }
    }

    /// What a menu shows for one session, or for every session on one of Team's branches.
    struct Menu: Equatable {
        /// The ticked choice: the one saving, else the saved one when every session has the same.
        let chosen: SessionWakeChoice?
        /// False when the chosen choice is not honoured right now, so the menu says it gets mentions only for now.
        let inEffect: Bool
        /// False while a change is on its way.
        let isEnabled: Bool
        /// How many sessions a pick changes.
        var count = 1
        /// True when those sessions' saved choices differ, so none is ticked.
        var differs = false
    }

    @Published private(set) var readings: [String: Reading] = [:]
    /// The choice each session is changing to, until the server answers.
    @Published private(set) var saving: [String: SessionWakeChoice] = [:]
    @Published private(set) var failures: [Origin: Failure] = [:]
    /// Runs before each save. A debug capture fails its first save with it, as tests do.
    var beforeSave: ((String) async throws -> Void)?
    private var readAt: [String: Date] = [:]
    private var loading: Set<String> = []
    /// Counts the saves that succeeded. A read takes the count when it starts, and a session saved since then keeps
    /// its saved choice.
    private var writes = 0
    private var lastWrite: [String: Int] = [:]
    private var generation = 0

    /// The menu for `ids`, or nil when none of them can take a choice: the server is older than wake choices, or none
    /// of the sessions is the person's own live Claude Code session.
    func menu(for ids: [String], social: SocialStore) -> Menu? {
        guard social.sessionWakeSupported, !ids.isEmpty else { return nil }
        let chosen = ids.map { saving[$0] ?? readings[$0].flatMap { SessionWakeChoice($0.wake) } }
        let known = chosen.compactMap { $0 }
        let common = known.count == ids.count && Set(known).count == 1 ? known[0] : nil
        let supported = ids.allSatisfy { readings[$0]?.supported ?? true }
        return Menu(chosen: common, inEffect: supported || common == .mentions || common == nil,
                    isEnabled: ids.allSatisfy { saving[$0] == nil }, count: ids.count, differs: Set(known).count > 1)
    }

    /// The person's sessions a menu changes: their own live Claude Code sessions among `ids`.
    static func editable(_ ids: [String], live: [LiveSession]) -> [String] {
        let claude = Set(live.filter { $0.harness == .claudeCode }.map(\.id))
        return ids.filter(claude.contains)
    }

    /// What one of the person's sessions gets now, for the room's header: the choice saving, or else the one read, as
    /// it is honoured right now. Nil until it has been read.
    func shown(_ id: String) -> SessionWakeShown? {
        guard let reading = readings[id] else { return nil }
        return SessionWakeChoice.shown(saving[id] ?? SessionWakeChoice(reading.wake), supported: reading.supported,
                                       harness: .claudeCode)
    }

    func failure(at origin: Origin) -> Failure? { failures[origin] }

    /// The choice a list shows for one of the person's own sessions while it saves, else nil.
    func savingChoice(for id: String) -> SessionWakeChoice? { saving[id] }

    /// The count of saves so far, which a read takes when it starts.
    var readTicket: Int { writes }

    /// Keeps a reading, unless a save of the session finished after the read that brought it started.
    func record(_ wake: SocialWake, supported: Bool, for id: String, readSince ticket: Int? = nil, at date: Date = Date()) {
        if let ticket, lastWrite[id, default: -1] > ticket { return }
        if ticket != nil, saving[id] != nil { return }
        let reading = Reading(wake: wake, supported: supported)
        if readings[id] != reading { readings[id] = reading }
        readAt[id] = date
    }

    /// Takes the person's own sessions from a Team reply that succeeded. Teammates' sessions are read-only, so they are
    /// not kept.
    func receive(team people: [TeamPerson], viewer: String?, readSince ticket: Int) {
        guard let mine = people.first(where: { $0.account.id == viewer }) else { return }
        for session in mine.sessions {
            if let wake = session.wake, let supported = session.supported {
                record(wake, supported: supported, for: session.id, readSince: ticket)
            }
        }
    }

    /// Takes the person's own sessions from a People read that succeeded.
    func receive(participants room: SocialParticipants, viewer: String?, readSince ticket: Int) {
        guard let viewer else { return }
        for agent in room.agents where agent.ownerId == viewer {
            if let entry = room.sessionWakes?[agent.id] {
                record(entry.wake, supported: entry.supported, for: agent.id, readSince: ticket)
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
        let since = writes
        loading.insert(id)
        defer { if ticket == generation { loading.remove(id) } }
        guard let reply: SessionWakeChoice.Reply = try? await api.social(["sessions", id, "wake"]),
              ticket == generation else { return }
        record(reply.wake, supported: reply.supported, for: id, readSince: since)
    }

    /// Saves `choice` for each of `ids` that isn't already saving, one after another, as a pick in a menu does. Every
    /// row shows the choice at once. A confirmed choice goes into each room's participants, so People shows it without
    /// waiting for its poll. The sessions the server refused go back, and the pick's failure shows at `origin`. A new
    /// pick of any of those sessions takes them out of an earlier failure. A retry keeps the count its pick `attempted`.
    func choose(_ choice: SessionWakeChoice, for ids: [String], from origin: Origin, social: SocialStore,
                participants: RoomParticipants? = nil, attempted: Int? = nil) async {
        let ids = ids.filter { saving[$0] == nil }
        guard social.sessionWakeSupported, !ids.isEmpty, let scope = social.savedSession?.scopeId else { return }
        let ticket = generation
        if failures[origin] != nil { failures[origin] = nil }
        forgetFailed(Set(ids))
        for id in ids { saving[id] = choice }
        var failed: [String] = []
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
                writes += 1
                lastWrite[id] = writes
                record(reply.wake, supported: reply.supported, for: id)
                for roomID in participants?.byRoom.keys.sorted() ?? [] {
                    participants?.recordWake(reply.wake, supported: reply.supported, for: id, in: roomID)
                }
            } else {
                failed.append(id)
            }
        }
        if !failed.isEmpty { failures[origin] = Failure(choice: choice, attempted: attempted ?? ids.count, failed: failed) }
    }

    /// Takes `ids` out of every failure, which then counts only the sessions it still names. One naming none goes.
    private func forgetFailed(_ ids: Set<String>) {
        for (key, failure) in failures {
            let failed = failure.failed.filter { !ids.contains($0) }
            guard failed.count < failure.failed.count else { continue }
            failures[key] = failed.isEmpty ? nil : Failure(
                choice: failure.choice, attempted: failure.attempted - (failure.failed.count - failed.count),
                failed: failed)
        }
    }

    /// Forgets the failures of sessions that are no longer the person's live Claude Code sessions, which a retry
    /// couldn't change.
    func keepFailures(live: [LiveSession]) {
        let failed = failures.values.flatMap(\.failed)
        forgetFailed(Set(failed).subtracting(Self.editable(failed, live: live)))
    }

    /// Picks a failed choice again, for the sessions it didn't change.
    func retry(_ origin: Origin, social: SocialStore, participants: RoomParticipants? = nil) async {
        guard let failure = failures[origin] else { return }
        await choose(failure.choice, for: failure.failed, from: origin, social: social, participants: participants,
                     attempted: failure.attempted)
    }

    /// Sign out, or into another account: nothing carries over.
    func clear() {
        generation += 1
        readings = [:]
        saving = [:]
        failures = [:]
        readAt = [:]
        loading = []
        lastWrite = [:]
    }
}

/// The choices under the setting's name: "Mentions only for now" when the chosen one isn't honoured, or "Different
/// settings" when a Team row's sessions differ, greyed above a divider, then the five choices as toggles, so the menu
/// ticks the chosen one, as the team field's menu does. Picking one applies it at once.
struct SessionWakeChoiceItems: View {
    let menu: SessionWakes.Menu
    let choose: (SessionWakeChoice) -> Void

    var body: some View {
        if menu.differs {
            Text(SessionWakeWords.different)
            Divider()
        } else if !menu.inEffect {
            Text(SessionWakeWords.notInEffect)
            Divider()
        }
        ForEach(SessionWakeChoice.menuOrder, id: \.self) { choice in
            Toggle(choice.title, isOn: Binding(get: { menu.chosen == choice }, set: { _ in choose(choice) }))
                .disabled(!menu.isEnabled)
        }
    }
}

/// The choices as a submenu, "Messages from shared rooms ▸", with the count of sessions when a Team row changes more
/// than one, in the sidebar cell's right-click menu, the session room's ⋯ menu and the right-click menu of the person's
/// own rows on Team.
struct SessionWakeMenuItems: View {
    let menu: SessionWakes.Menu
    let choose: (SessionWakeChoice) -> Void

    var body: some View {
        Menu(SessionWakeWords.setting(count: menu.count)) {
            SessionWakeChoiceItems(menu: menu, choose: choose)
        }
    }

    /// The same choices as a screen reader's named actions, "Messages from shared rooms: Every message", with the
    /// chosen one marked.
    static func namedActions(_ menu: SessionWakes.Menu?,
                             choose: @escaping (SessionWakeChoice) -> Void) -> [MacNamedAction] {
        guard let menu, menu.isEnabled else { return [] }
        return SessionWakeChoice.menuOrder.map { choice in
            // copy:
            MacNamedAction(name: "\(SessionWakeWords.setting(count: menu.count)): \(choice.title)"
                           + (menu.chosen == choice ? ", chosen" : "")) {
                choose(choice)
            }
        }
    }
}

/// A refused pick's words in Caption, Text/Error, as every pane's error line is, then Retry as a text link in
/// Text/Primary, which picks the same choice again for the sessions it didn't change.
struct SessionWakeFailureLine: View {
    let failure: SessionWakes.Failure
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(failure.words)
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

/// The session room's header pop-up, for the person's own live Claude Code session, drawn as a pop-up in a Mac toolbar
/// is: what the session gets now in Body S, Text/Secondary, then 4 and Gallop's `chevronDown` at 14 in Icon/Tertiary,
/// with no fill or edge at rest, so the People button stays the header's one filled control. It is 36 tall, as People
/// is, 12 in at its start and 10 at its end, and takes People's hover, Button/Ghost/Hover in a capsule. Its menu holds
/// the choices under the setting's name. A pick made here or in the room's ⋯ menu that the server refused shows its
/// failure and Retry 8 before it, 20 from the pop-up's words.
struct SessionWakeHeaderControl: View {
    /// The widest the shown choice gets before it is cut, so the header keeps its title at 900 wide.
    static let titleMaxWidth: CGFloat = 220

    let menu: SessionWakes.Menu
    let shown: SessionWakeShown?
    let failure: SessionWakes.Failure?
    let choose: (SessionWakeChoice) -> Void
    let retry: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            if let failure {
                // Whole, so the room's title gives way first.
                SessionWakeFailureLine(failure: failure, retry: retry)
                    .fixedSize()
            }
            Menu {
                Text(SessionWakeWords.setting)
                Divider()
                SessionWakeChoiceItems(menu: menu, choose: choose)
            } label: {
                HStack(spacing: 4) {
                    Text(title)
                        .gallopText(.bodyS, color: shown == nil ? SemanticColor.textTertiary : SemanticColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: Self.titleMaxWidth, alignment: .leading)
                    GallopIconView(icon: .chevronDown, fallbackSystemName: "chevron.down", size: 14)
                        .foregroundStyle(SemanticColor.iconTertiary)
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .frame(height: 36)
                .background(isHovering ? SemanticColor.buttonGhostHover : Color.clear, in: Capsule())
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .onHover { isHovering = $0 }
            .help(SessionWakeWords.setting)
            .accessibilityLabel("\(SessionWakeWords.setting), \(title)")
            .fixedSize()
        }
    }

    private var title: String { shown?.title ?? SessionWakeWords.setting }
}
