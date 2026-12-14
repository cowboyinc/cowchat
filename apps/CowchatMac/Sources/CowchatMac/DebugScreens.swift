#if DEBUG
import AppKit
import SwiftUI
import CowchatKit

/// Debug builds only: launch arguments that size the window and open one screen, so a script can capture every screen
/// of the app without driving its window.
///
/// - `-debugWindowSize <width>x<height>` sets the window's content size. While the app runs, the distributed
///   notification `CowchatMac.debugWindowSize` with a size such as `900x740` as its object sets it again, so a
///   step of first run can be captured at two widths.
/// - `-debugNoActivate` keeps the app from bringing itself forward when it launches, so a capture run never takes the
///   person's focus, and keeps the window from taking pointer events.
/// - `-debugScreen <screen>` opens one screen. Pending invitations need no joined rooms.
///   `inbox`, `inbox:<room>` (the Inbox
///   with the newest message from that room selected, or else the open invitation to it), `team`, `friends`,
///   `room:<name>`, `allMessages:<room>` (the room with Show all messages on), `people:<room>`, `invites:<room>`,
///   `addPerson:<room>`, `newRoom`, `joinWithCode`,
///   `newMenu`, or `settings:<page>` for the pages `account`, `connection`, `agents`, `theme`,
///   `notifications` and `updates`. `FeedScene` lists the People, invitation and wake choice captures.
/// - `-debugAppearance light|dark` draws the whole app, first run included, in that appearance whatever the system's
///   is, so a run at night still captures the light screens. The Theme setting still applies inside the main window.
///
/// Every one of them is ignored unless the app runs against servers on this Mac (`DebugLoopback`), with its test home,
/// so a capture argument on an ordinary debug launch never selects a real room or changes real settings.
enum DebugScreens {
    static let screenArgument = "-debugScreen"
    static let windowSizeArgument = "-debugWindowSize"
    static let noActivateArgument = "-debugNoActivate"
    static let appearanceArgument = "-debugAppearance"
    static let resizeNotification = Notification.Name("CowchatMac.debugWindowSize")

    static func value(after flag: String, in arguments: [String] = ProcessInfo.processInfo.arguments) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// Whether the app runs against servers on this Mac, which every capture argument needs.
    static var loopbackIsOn: Bool { DebugLoopback.current != nil }

    static var screen: String? { screen(in: ProcessInfo.processInfo.arguments, loopbackIsOn: loopbackIsOn) }

    static func screen(in arguments: [String], loopbackIsOn: Bool) -> String? {
        loopbackIsOn ? value(after: screenArgument, in: arguments) : nil
    }

    static var keepsInBackground: Bool {
        loopbackIsOn && ProcessInfo.processInfo.arguments.contains(noActivateArgument)
    }

    /// Whether a capture run launched the app: any of the arguments above, with servers on this Mac.
    static var isCapturing: Bool { isCapturing(ProcessInfo.processInfo.arguments, loopbackIsOn: loopbackIsOn) }

    static func isCapturing(_ arguments: [String], loopbackIsOn: Bool) -> Bool {
        loopbackIsOn && [screenArgument, windowSizeArgument, noActivateArgument, appearanceArgument].contains(where: arguments.contains)
    }

    static func appearance(in arguments: [String], loopbackIsOn: Bool) -> NSAppearance.Name? {
        guard loopbackIsOn else { return nil }
        switch value(after: appearanceArgument, in: arguments) {
        case "light": return .aqua
        case "dark": return .darkAqua
        default: return nil
        }
    }

    static func windowSize(_ text: String?) -> CGSize? {
        guard let parts = text?.split(separator: "x"), parts.count == 2,
              let width = Double(parts[0]), let height = Double(parts[1]), width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The Settings page `settings:<page>` asks for.
    static var settingsPageName: String? {
        guard let screen, screen.hasPrefix("settings:") else { return nil }
        return String(screen.dropFirst("settings:".count))
    }

    /// The Inbox item `inbox:<room>` selects: the newest message from the room named `roomName`, or else the open
    /// invitation to that room. Nil when the Inbox holds neither.
    static func inboxItem(inRoom roomName: String, among items: [InboxItem], invitationOnly: Bool = false) -> InboxItem? {
        let open = items.first { $0.isOpenInvitation && $0.roomName == roomName }
        if invitationOnly { return open }
        let messages = items.filter { !$0.isInvitation && $0.roomName == roomName }
        return messages.max { $0.at < $1.at } ?? open
    }

    /// `inbox:<room>`: shows the Inbox and, once its poll has brought the item `inboxItem(inRoom:among:)` finds,
    /// selects it as a press on its row does, so a message's room shows beside the list and an open invitation's Join
    /// and Decline do. Waits up to `attempts` times 250 milliseconds, and says whether it found the item.
    @MainActor @discardableResult
    static func openInbox(selectingFrom roomName: String, in workspace: WorkspaceStore,
                          invitationOnly: Bool = false, attempts: Int = 240) async -> Bool {
        workspace.show(.inbox)
        for _ in 0..<attempts {
            if let item = inboxItem(inRoom: roomName, among: workspace.inbox.items, invitationOnly: invitationOnly) {
                await workspace.selectInInbox(item)
                return true
            }
            if Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    enum FeedScene: String, CaseIterable {
        case people = "wake-people", remove = "wake-remove", header = "wake-header", own = "wake-own"
        case add = "add-sessions", many = "add-many", filtered = "add-filtered", error = "add-error"
        case joinNone = "join-none", joinMany = "join-many", joinError = "join-error", complete = "join-complete"
        case wakeMentions = "wake-mentions", wakeRoundup = "wake-roundup", wakeAll = "wake-all", wakeError = "wake-error"
        case codex = "wake-codex", paused = "wake-paused", teamError = "wake-team-error"
        case teamPartial = "wake-team-partial", pausedPick = "wake-paused-pick", sidebarError = "wake-sidebar-error"
        case longest = "wake-longest", orca = "wake-orca"

        var pending: Bool { self == .joinNone || self == .joinMany || self == .joinError }

        /// The room the scene opens, or `team` for the Team page.
        var room: String {
            switch self {
            case .joinNone, .joinMany, .joinError, .complete: return "pricing-page"
            case .header, .own, .wakeMentions, .wakeRoundup, .wakeAll, .wakeError, .sidebarError: return "inbox-badges"
            case .codex: return "fix-reconnect"
            case .paused, .pausedPick: return "changelog"
            case .orca: return "tokens-sync"
            case .teamError, .teamPartial: return "team"
            default: return "mac-launch"
            }
        }

        /// Whether the room opens with People shown.
        var showsPeople: Bool { self != .header }

        /// The choice the scene picks once its screen is open, through the handler its menu calls.
        var wakeChoice: SessionWakeChoice? {
            switch self {
            case .wakeMentions: return .mentions
            case .wakeRoundup, .wakeError, .teamError, .teamPartial, .pausedPick, .sidebarError, .longest:
                return .roundup(.thirty)
            case .wakeAll: return .all
            default: return nil
            }
        }

        /// Whether the scene's first save fails on the loopback fixture, before it reaches the server.
        var failsFirstSave: Bool { [.wakeError, .teamError, .teamPartial, .sidebarError].contains(self) }

        func beforeWakeSave() async throws {
            if failsFirstSave { throw URLError(.notConnectedToInternet) }
        }

        /// Recreate the picks on every launch. For a rejected request include a real ended fixture in the
        /// original selection, then let the ordinary Add or Join handler reconcile it after the server's rejection.
        func prepare(_ selection: inout SessionSelection, sessions: [LiveSession], names: [String: String],
                     rooms: [SocialRoom]) {
            selection = SessionSelection()
            switch self {
            case .many, .joinMany, .error, .joinError:
                for (index, session) in sessions.prefix(5).enumerated() where index.isMultiple(of: 2) {
                    selection.toggle(session.id, name: names[session.id] ?? session.baseName)
                }
                if self == .error || self == .joinError,
                   let ended = rooms.first(where: { $0.name == "mail-drafts" && $0.session?.endedAt != nil }),
                   let id = ended.session?.agentId {
                    selection.toggle(id, name: ended.name)
                }
            case .filtered:
                selection.query = "billing"
                let matches = selection.rows(sessions, names: names)
                if let hidden = sessions.first(where: { session in !matches.contains { $0.id == session.id } }) {
                    selection.toggle(hidden.id, name: names[hidden.id] ?? hidden.baseName)
                }
                selection.selectAll(matches)
            default: break
            }
        }

        func hasEndedPick(_ selection: SessionSelection, among sessions: [LiveSession]) -> Bool {
            selection.ids.subtracting(sessions.map(\.id)).count == 1
        }
    }

    static var feedScene: FeedScene? {
        guard let screen, let scene = FeedScene.allCases.first(where: { "\($0.rawValue):\($0.room)" == screen })
        else { return nil }
        return scene
    }
}

/// Offscreen tests supply the same scene a loopback launch selects with -debugScreen.
private struct DebugFeedSceneKey: EnvironmentKey {
    static var defaultValue: DebugScreens.FeedScene? { DebugScreens.feedScene }
}

extension EnvironmentValues {
    var debugFeedScene: DebugScreens.FeedScene? {
        get { self[DebugFeedSceneKey.self] }
        set { self[DebugFeedSceneKey.self] = newValue }
    }
}

extension DebugScreens {
    /// Stops AppKit saving windows' frames, which it does in the debug binary's own `CowchatMac` defaults domain in
    /// the person's real Library, while the app runs against servers on this Mac (`DebugLoopback`). SwiftUI both sets
    /// an autosave name and calls `saveFrame(usingName:)` itself, so both become no-ops.
    @MainActor static func stopSavingWindowFrames() {
        guard DebugLoopback.current != nil, !savingStopped else { return }
        let swaps: [(Selector, Selector)] = [
            (#selector(NSWindow.setFrameAutosaveName(_:)), #selector(NSWindow.cowchatDebugSetFrameAutosaveName(_:))),
            (#selector(NSWindow.saveFrame(usingName:)), #selector(NSWindow.cowchatDebugSaveFrame(usingName:))),
        ]
        for (original, replacement) in swaps {
            guard let original = class_getInstanceMethod(NSWindow.self, original),
                  let replacement = class_getInstanceMethod(NSWindow.self, replacement) else { continue }
            method_exchangeImplementations(original, replacement)
        }
        savingStopped = true
    }

    @MainActor private static var savingStopped = false

    /// A capture run's app stays behind the person's windows even when it shows an alert, which AppKit otherwise brings
    /// forward with its app, taking the keyboard from whatever the person is typing in. Activation becomes a no-op.
    @MainActor static func stayInBackground() {
        guard keepsInBackground, !stayingInBackground else { return }
        let swaps = [("activateIgnoringOtherApps:", #selector(NSApplication.cowchatDebugActivate(ignoringOtherApps:))),
                     ("activate", #selector(NSApplication.cowchatDebugActivateNow))]
        for (name, replacement) in swaps {
            guard let original = class_getInstanceMethod(NSApplication.self, NSSelectorFromString(name)),
                  let replacement = class_getInstanceMethod(NSApplication.self, replacement) else { continue }
            method_exchangeImplementations(original, replacement)
        }
        stayingInBackground = true
    }

    @MainActor private static var stayingInBackground = false
}

extension NSApplication {
    /// Stands in for activation once `DebugScreens.stayInBackground` runs: the app stays where it is.
    @objc fileprivate func cowchatDebugActivate(ignoringOtherApps flag: Bool) {}
    @objc fileprivate func cowchatDebugActivateNow() {}
}

extension NSWindow {
    /// Stands in for `setFrameAutosaveName(_:)` once `DebugScreens.stopSavingWindowFrames` runs: the window keeps no
    /// autosave name.
    @objc fileprivate func cowchatDebugSetFrameAutosaveName(_ name: NSWindow.FrameAutosaveName) -> Bool { false }

    /// Stands in for `saveFrame(usingName:)` once `DebugScreens.stopSavingWindowFrames` runs: nothing is saved.
    @objc fileprivate func cowchatDebugSaveFrame(usingName name: NSWindow.FrameAutosaveName) {}
}

extension Notification.Name {
    /// Debug builds only: a screen the window opens itself, as `-debugScreen` asks: `invites`.
    static let cowchatDebugOpen = Notification.Name("CowchatMac.debugOpen")
}

/// Sizes the window and opens the screen the launch arguments ask for.
struct DebugScreenOpener: ViewModifier {
    @ObservedObject var workspace: WorkspaceStore

    func body(content: Content) -> some View {
        content
            .background(DebugWindowSizer(size: DebugScreens.isCapturing
                ? DebugScreens.windowSize(DebugScreens.value(after: DebugScreens.windowSizeArgument)) : nil))
            .task { await open() }
    }

    private func open() async {
        guard let screen = DebugScreens.screen else { return }
        let (kind, argument) = split(screen)
        if let scene = DebugScreens.feedScene, scene.pending {
            // A person invited to their first room may have no account rooms at all.
            if !(await DebugScreens.openInbox(selectingFrom: scene.room, in: workspace, invitationOnly: true)) {
                NSLog("Cowchat -debugScreen: no pending invitation to %@", scene.room)
            }
            return
        }
        if kind != "settings" {
            // An account screen waits for the account's rooms, and a room's screen for that room's cell. The Inbox's
            // argument names a room that may have no cell yet, such as one the person is invited to, so it waits for
            // the Inbox item instead.
            let room = kind == "inbox" || DebugScreens.feedScene?.room == "team" ? nil : argument
            for _ in 0..<240 where !isReady(for: room) { try? await Task.sleep(for: .milliseconds(250)) }
        }
        try? await Task.sleep(for: .milliseconds(500))
        if let scene = DebugScreens.feedScene {
            await open(scene)
            return
        }
        switch kind {
        case "inbox":
            if let argument {
                if !(await DebugScreens.openInbox(selectingFrom: argument, in: workspace)) {
                    NSLog("Cowchat -debugScreen: no Inbox item from %@", argument)
                }
            } else {
                workspace.show(.inbox)
            }
        case "team": workspace.show(.team)
        case "friends": workspace.show(.friends)
        case "room": await select(argument)
        case "allMessages":
            // The room's menu's Show all messages, which keeps agents' working messages in the feed.
            if let room = await select(argument), let row = workspace.sidebarRooms.first(where: { $0.room.id == room.id }) {
                workspace.store(for: row.server)?.setShowsAllMessages(true, in: room.id)
            }
        case "people":
            if await select(argument) != nil { workspace.showRoomPeople(true, keep: false) }
        case "invites":
            if await select(argument) != nil {
                try? await Task.sleep(for: .milliseconds(500))
                NotificationCenter.default.post(name: .cowchatDebugOpen, object: "invites")
            }
        case "addPerson":
            if let room = await select(argument), let session = workspace.liveSessions.session(inRoom: room.id) {
                workspace.presentAddPerson(to: session)
            }
        case "newRoom": workspace.presentNewRoom()
        case "joinWithCode":
            for _ in 0..<80 where !workspace.canJoinWithCode { try? await Task.sleep(for: .milliseconds(250)) }
            workspace.presentJoinWithCode()
        case "settings": NotificationCenter.default.post(name: .cowchatShowSettings, object: nil)
        case "newMenu": DebugNewMenu.open()
        default: NSLog("Cowchat -debugScreen: unknown screen %@", screen)
        }
    }

    /// A People or wake scene: its room with People open, or the Team page. A scene with a choice then picks it as a
    /// click on the menu does, for the session the room was made for or for the person's newest Claude Code row on
    /// Team. A failure scene's line stays for the whole capture.
    /// A People or wake scene: its room, with People open but in the header scene, or the Team page. A scene with a
    /// choice then picks it through the handler its menu calls: the room's header for the room's session, the sidebar
    /// cell's menu for the sidebar scene, the first of the person's Team rows with one Claude Code session, or with
    /// more than one for the partial failure, and for the longest words, inbox-badges from mac-launch.
    private func open(_ scene: DebugScreens.FeedScene) async {
        var failed = false
        workspace.sessionWakes.beforeSave = { _ in
            guard !failed else { return }
            failed = true
            try await scene.beforeWakeSave()
        }
        var ids: [String] = []
        var origin = SessionWakes.Origin.room("")
        if scene.room == "team" {
            workspace.show(.team)
            for _ in 0..<240 {
                let rows = workspace.team.groups.first(where: \.isViewer)?.branches ?? []
                let found = rows.lazy.map { branch in
                    (branch, SessionWakes.editable(branch.sessionIDs, live: self.workspace.liveSessions.sessions))
                }.first { scene == .teamPartial ? $0.1.count > 1 : $0.1.count == 1 }
                if let (branch, editable) = found {
                    ids = editable
                    origin = .team(branch.id)
                    // The row may be past the person's first five, so the search shows it.
                    workspace.team.query = branch.name
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        } else if let room = await select(scene.room) {
            if scene.showsPeople { workspace.showRoomPeople(true, keep: false) }
            let session = scene == .longest
                ? workspace.liveSessions.sessions.first { workspace.liveSessions.name(of: $0) == "inbox-badges" }
                : workspace.liveSessions.session(inRoom: room.id)
            if let session {
                ids = [session.id]
                origin = scene == .sidebarError ? .sidebar(session.id) : .room(session.id)
                workspace.refreshWake(of: session)
            }
        }
        guard let choice = scene.wakeChoice, !ids.isEmpty else { return }
        // Let People and the session's reading load first, so the confirmed choice goes into both.
        try? await Task.sleep(for: .seconds(1))
        await workspace.sessionWakes.choose(choice, for: SessionWakes.editable(ids, live: workspace.liveSessions.sessions),
                                            from: origin, social: workspace.social, participants: workspace.participants)
        NSLog("Cowchat -debugScreen %@: picked for %ld sessions, failure %@", scene.rawValue, ids.count,
              String(describing: workspace.sessionWakes.failure(at: origin)))
    }

    private func split(_ screen: String) -> (String, String?) {
        guard let colon = screen.firstIndex(of: ":") else { return (screen, nil) }
        return (String(screen[..<colon]), String(screen[screen.index(after: colon)...]))
    }

    private func isReady(for roomName: String?) -> Bool {
        guard let store = workspace.accountGlobal, store.connectionStatus.isConnected, !store.rooms.isEmpty,
              !workspace.social.rooms.isEmpty else { return false }
        guard let roomName else { return true }
        return workspace.sidebarRooms.contains { $0.room.name == roomName }
    }

    @discardableResult
    private func select(_ name: String?) async -> Room? {
        guard let name, let row = workspace.sidebarRooms.first(where: { $0.room.name == name }) else {
            NSLog("Cowchat -debugScreen: no room named %@", name ?? "")
            return nil
        }
        await workspace.select(room: row.room, on: row.server)
        return row.room
    }
}

/// Opens the toolbar's New menu as a click on it does, and closes it again after four seconds, so a capture run never
/// leaves a menu open over the person's screen.
enum DebugNewMenu {
    @MainActor static func open() {
        var tracked: NSMenu?
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                                           queue: nil) { tracked = $0.object as? NSMenu }
        // A capture run's window ignores the pointer. It takes this one click, and ignores the pointer again once
        // the menu has closed.
        let window = NSApp.windows.first { $0.toolbar != nil }
        let ignored = window?.ignoresMouseEvents ?? false
        window?.ignoresMouseEvents = false
        let timer = Timer(timeInterval: 4, repeats: false) { _ in
            tracked?.cancelTracking()
            NotificationCenter.default.removeObserver(token)
            window?.ignoresMouseEvents = ignored
        }
        RunLoop.main.add(timer, forMode: .common)
        press()
    }

    @MainActor private static func press() {
        // The toolbar lives in the window's frame view, above the content view.
        let roots = NSApp.windows.filter { $0.toolbar != nil }.compactMap { $0.contentView?.superview }
        let candidates = roots.flatMap(descendants(of:)).filter {
            $0.toolTip == "New" || $0.accessibilityLabel() == "New" || ($0 as? NSControl)?.toolTip == "New"
        }
        // SwiftUI draws the menu's button itself, so the window is handed a click at its centre, as the pointer
        // would give it. The click is the app's own event and never moves the person's pointer.
        guard let view = candidates.first, let window = view.window else {
            NSLog("Cowchat -debugScreen newMenu: no New button in the toolbar")
            return
        }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func click(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        if let up = click(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
        if let down = click(.leftMouseDown) { window.sendEvent(down) }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }
}

/// Sets the window's content size once the view is in its window.
private struct DebugWindowSizer: NSViewRepresentable {
    let size: CGSize?

    final class SizingView: NSView {
        var size: CGSize?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // An ordinary debug launch keeps its window as it was.
            guard let window, DebugScreens.isCapturing else { return }
            // The window's frame is not saved from here on, so one run's size never carries into the next.
            window.setFrameAutosaveName("")
            // A capture run's window sits behind the person's, where their real pointer passes over it. It takes no
            // pointer events and opens away from the pointer, so the pointer leaves no hover marks in a capture.
            if DebugScreens.keepsInBackground {
                window.ignoresMouseEvents = true
                DispatchQueue.main.async { Self.moveAwayFromPointer(window) }
            }
            if observer == nil {
                observer = DistributedNotificationCenter.default().addObserver(
                    forName: DebugScreens.resizeNotification, object: nil, queue: .main
                ) { [weak window] note in
                    guard let size = DebugScreens.windowSize(note.object as? String) else { return }
                    window?.setContentSize(size)
                }
            }
            guard let size else { return }
            self.size = nil
            DispatchQueue.main.async { window.setContentSize(size) }
        }

        deinit {
            if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        }

        /// Puts the window in a corner of its screen that the pointer is not in.
        static func moveAwayFromPointer(_ window: NSWindow) {
            let pointer = NSEvent.mouseLocation
            guard window.frame.contains(pointer), let screen = window.screen ?? NSScreen.main else { return }
            let area = screen.visibleFrame
            let size = window.frame.size
            let corners = [CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX - size.width, y: area.minY),
                           CGPoint(x: area.minX, y: area.maxY - size.height),
                           CGPoint(x: area.maxX - size.width, y: area.maxY - size.height)]
            if let origin = corners.first(where: { !CGRect(origin: $0, size: size).contains(pointer) }) {
                window.setFrameOrigin(origin)
            }
        }
    }

    func makeNSView(context: Context) -> SizingView {
        let view = SizingView()
        view.size = size
        return view
    }

    func updateNSView(_ nsView: SizingView, context: Context) {}
}
#endif
