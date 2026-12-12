import Combine
import Foundation
import CowchatKit

/// Where first run stands. The workspace keeps it, so the wizard picks up where it was, and the wait on its last step
/// runs whether or not the wizard is drawn. The steps run in the app's order: sign in, the name (which sets up the
/// account's bot), the agents, and then ready, which waits for the person's first session to register and opens its
/// room when it does. An account that signs in already set up skips the rest, and the wizard shows the Inbox.
@MainActor
final class FirstRun: ObservableObject {
    @Published var step: WizardStep
    /// Whether the last step waits for the first session, until the account has joined its room.
    @Published private(set) var waitsForFirstSession = false
    /// Why the first session's room didn't open, which the last step shows under its card until the room opens.
    @Published private(set) var errorMessage: String?
    /// The first session to register while the last step waits, until its room opens.
    private(set) var firstSession: LiveSession?
    /// Called with the first session while the last step waits, and again on the next session update or reconnect
    /// until its room opens. The workspace answers with `opened(_:)` or `couldNotOpen(_:because:)`.
    var onFirstSession: ((LiveSession) -> Void)?
    private weak var sessions: LiveSessions?
    private var seen: Set<String> = []
    private var opening = false
    private var watching: AnyCancellable?
    /// Where the app's window reads whether first run is done, to show the wizard or the rooms.
    private let defaults: UserDefaults?

    init(step: WizardStep = .login, sessions: LiveSessions? = nil, defaults: UserDefaults? = nil) {
        self.step = step
        self.defaults = defaults
        if let sessions { watch(sessions) }
    }

    /// Follows the live sessions, for the last step's wait.
    func watch(_ sessions: LiveSessions) {
        self.sessions = sessions
        // The publisher sends on the main actor as the list changes, with the list about to be shown.
        watching = sessions.$sessions.sink { [weak self] list in self?.sessionsChanged(list) }
    }

    // MARK: Steps

    /// Back to the sign-in step, as signing out or into another account does.
    func reset() {
        step = .login
        endWait()
    }

    /// The account's setup has loaded: the name step when it is not set up yet, and otherwise the step it was on. An
    /// account that comes back on the sign-in or name step already set up skips first run, which this says by
    /// returning true, and the wizard then shows the Inbox.
    @discardableResult
    func recovered(hasSetup: Bool) -> Bool {
        guard hasSetup else {
            step = .name
            return false
        }
        return step == .login || step == .name
    }

    /// The name step set up the account's bot.
    func setUp() { step = .agents }

    /// Continue on the agents step, once an agent is connected: the last step, which waits for a session that
    /// registers from now on. Skip there, with nothing connected, ends first run on the Inbox instead.
    func agentsDone() {
        seen = Set(sessions?.sessions.map(\.id) ?? [])
        endWait()
        waitsForFirstSession = true
        step = .ready
    }

    /// Stops waiting for the first session, as Skip on the last step does, so a session that registers later opens
    /// nothing.
    func endWait() {
        waitsForFirstSession = false
        firstSession = nil
        opening = false
        errorMessage = nil
    }

    /// Records first run as done, which gives the wizard's place to the rooms, or as not done, which brings it back.
    func recordOnboarding(done: Bool) {
        defaults?.set(done ? CowchatOnboarding.currentVersion : 0, forKey: CowchatOnboarding.completedVersionKey)
    }

    // MARK: The first session

    /// The live sessions as they change. The first new one while the last step waits is the one whose room opens; each
    /// change until it has opened tries again.
    func sessionsChanged(_ list: [LiveSession]) {
        let new = list.filter { !seen.contains($0.id) }
        seen.formUnion(list.map(\.id))
        guard step == .ready, waitsForFirstSession else { return }
        if firstSession == nil { firstSession = new.first }
        openFirstSession()
    }

    /// The account's connection came back: the first session's room is tried again.
    func reconnected() { openFirstSession() }

    private func openFirstSession() {
        guard step == .ready, waitsForFirstSession, !opening, let session = firstSession else { return }
        opening = true
        onFirstSession?(session)
    }

    /// Whether the last step still waits for `session`'s room. Skip, or anything else that ends the wait, makes it false.
    func isWaiting(for session: LiveSession) -> Bool { waitsForFirstSession && firstSession?.id == session.id }

    /// The account has joined the first session's room, which shows: first run is done.
    func opened(_ session: LiveSession) {
        guard waitsForFirstSession, firstSession?.id == session.id else { return }
        endWait()
        recordOnboarding(done: true)
    }

    /// The first session's room did not open. The last step keeps waiting, with the reason when there is one, and
    /// tries again on the next session update or reconnect.
    func couldNotOpen(_ session: LiveSession, because message: String?) {
        guard waitsForFirstSession, firstSession?.id == session.id else { return }
        opening = false
        errorMessage = message
    }
}

extension WorkspaceStore {
    /// What the last step says when the first session's room didn't open, before the server's reason when there is
    /// one. The wait goes on, and the session's next update or a reconnect tries the room again.
    // copy:
    private static let roomDidNotOpen = "Couldn't open your session's room. Cowchat will try again, or you can press Skip."

    /// First run ends on the first session's room as the session registers: the room opens with nothing drafted, and
    /// the wizard gives way to the window (Patrick, 2 November). It ends only once the account has joined the room. A
    /// failed list or join keeps the last step waiting with its error, and a room not listed yet keeps it waiting.
    func finishFirstRun(opening session: LiveSession) async {
        guard let store = accountGlobal else {
            firstRun.couldNotOpen(session, because: nil)
            return
        }
        if !store.rooms.contains(where: { $0.id == session.roomID }) {
            do { try await store.refreshRooms() } catch {
                firstRun.couldNotOpen(session, because: "\(Self.roomDidNotOpen) \(error.localizedDescription)")
                return
            }
        }
        guard accountGlobal === store, let room = store.rooms.first(where: { $0.id == session.roomID }) else {
            firstRun.couldNotOpen(session, because: nil)
            return
        }
        // Skip may have ended the wait since this was queued, and then the Inbox it showed stays.
        guard firstRun.isWaiting(for: session) else { return }
        if !isSelected(room, on: .accountGlobal) || store.joinedRoomID != room.id {
            await select(room: room, on: .accountGlobal)
        }
        guard accountGlobal === store, isSelected(room, on: .accountGlobal), store.joinedRoomID == room.id else {
            // The join's error is the wizard's to show, not an alert waiting behind it.
            let reason = store.errorMessage
            store.errorMessage = nil
            firstRun.couldNotOpen(session, because: [Self.roomDidNotOpen, reason].compactMap { $0 }.joined(separator: " "))
            return
        }
        firstRun.opened(session)
    }

    /// Sign out from the account menu: the account goes, and the window shows the signed-out page, which is first
    /// run's sign-in step.
    func signOut() async {
        await social.signOut()
        // A sign-out that could not finish keeps the person signed in, and in the app.
        guard social.phase == .signedOut else { return }
        firstRun.reset()
        firstRun.recordOnboarding(done: false)
    }
}
