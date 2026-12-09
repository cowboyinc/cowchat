import AppKit
import SwiftUI
import CowchatKit

/// The Inbox page, as Linear's inbox works: the list on the left, and the selected item on the right. The list is 340
/// wide and narrows with the window down to 260, so the right side keeps room for a feed in the narrowest window.
/// The list's header has Clear all, and its rows are open invitations first and then everything else, newest first.
/// Selecting a message shows its room on the right and reads it, so the header has no Mark all read; selecting an open
/// invitation shows its Join and Decline. Before the first poll answers the list draws only its header.
///
/// After Done, E or Clear all, a quiet line at the foot of the list says what left it, with Undo, for 8 seconds or until
/// the next Done.
///
/// While the list has the keyboard, up and down move the selection, Return opens the selected message's room in the
/// main window, E marks it done, and Command-Z undoes the last Done. The room's message field keeps its own keys.
struct InboxPage: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var inbox: InboxStore
    @ObservedObject var sessions: LiveSessions
    @ObservedObject var social: SocialStore
    @Binding var isSidebarVisible: Bool
    @StateObject private var listKeys = InboxListKeys.Focus()

    /// The list's column, its rows and the even margins at both sides, at its widest and at its narrowest.
    static let listColumnMaxWidth: CGFloat = 340
    static let listColumnMinWidth: CGFloat = 260
    /// How wide the right side stays while the list can still narrow: what it has at the default window.
    static let detailKeptWidth: CGFloat = 440
    /// The margin at each side of the rows.
    static let listMargin: CGFloat = 8

    /// The list's width on a page `width` wide. The list gives up width before the right side does: the right side
    /// keeps 440 until the list is down to 260, and then takes the rest. At the narrowest window, whose page is 612
    /// beside the sidebar, the list is 260 and the right side about 350.
    static func listColumnWidth(page width: CGFloat) -> CGFloat {
        min(listColumnMaxWidth, max(listColumnMinWidth, width - detailKeptWidth))
    }

    var body: some View {
        GeometryReader { page in
            HStack(spacing: 0) {
                listColumn
                    .frame(width: Self.listColumnWidth(page: page.size.width))
                    .frame(maxHeight: .infinity, alignment: .top)
                Rectangle()
                    .fill(SemanticColor.borderDefault)
                    .frame(width: 0.5)
                    .accessibilityHidden(true)
                InboxDetailPane(inbox: inbox, sessions: sessions, isSidebarVisible: $isSidebarVisible)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            // copy:
            PageHeader(title: "Inbox") {
                // copy:
                Button("Clear all") { Task { await workspace.clearInbox() } }
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(!inbox.hasClearable)
                    .macAccessibleAction(label: "Clear all", isEnabled: inbox.hasClearable) {
                        Task { await workspace.clearInbox() }
                    }
            }
            if inbox.isLoaded {
                if inbox.items.isEmpty {
                    // copy:
                    Text("You're all caught up.")
                        .gallopText(.bodyM, color: SemanticColor.textTertiary)
                        .padding(.leading, PageLayout.emptyLeading)
                        .padding(.top, PageLayout.emptyTop)
                } else {
                    list
                }
            }
            Spacer(minLength: 0)
            if let done = inbox.lastDone {
                InboxUndoLine(text: undoLine(for: done)) { inbox.undoDone() }
                    .id(done.id)
            }
        }
        .background(InboxListKeys(focus: listKeys, canUndo: { [inbox] in inbox.lastDone != nil }, perform: perform))
        .onAppear { listKeys.take() }
    }

    // copy:
    /// What the undo line says the last Done took out of the list: "Done: Renzo Bianchi" for one item, by its title,
    /// and "4 items done" for more. Short, so the narrow list shows a name whole beside Undo.
    private func undoLine(for done: InboxStore.DoneItems) -> String {
        guard done.items.count == 1, let item = done.items.first else { return "\(done.items.count) items done" }
        return "Done: \(title(of: item))"
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                TimelineView(.periodic(from: .now, by: 60)) { timeline in
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(inbox.items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { PageRowSeam() }
                            row(item, now: timeline.date)
                                .id(item.id)
                        }
                    }
                    // The header ends under its buttons, which reach past the title's line.
                    .padding(.top, PageLayout.listTop(
                        firstTextInset: InboxRow.textInset,
                        belowLastText: PageLayout.belowLastText(hasCaption: false,
                                                                accessoryHeight: CowchatPillButtonStyle.height)))
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, Self.listMargin)
            }
            .scrollIndicators(.automatic)
            .onChange(of: inbox.selectedID) { id in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }

    private func row(_ item: InboxItem, now: Date) -> some View {
        InboxRow(item: item, title: title(of: item), room: item.roomColumn(rooms: social.rooms),
                 isUnread: inbox.isUnread(item), isSelected: inbox.selectedID == item.id, now: now,
                 select: { select(item) },
                 toggleRead: { toggleRead(item) },
                 done: item.isOpenInvitation ? nil : { done(item) },
                 decline: item.isOpenInvitation ? { decline(item) } : nil)
    }

    private func title(of item: InboxItem) -> String {
        item.title { workspace.ownSessionName(of: $0) }
    }

    /// A row's press: the item is selected, and the list takes the keyboard.
    private func select(_ item: InboxItem) {
        listKeys.take()
        Task { await workspace.selectInInbox(item) }
    }

    private func perform(_ key: InboxListKeys.Key) {
        switch key {
        case .up, .down:
            guard let next = inbox.item(movingBy: key == .up ? -1 : 1) else { return }
            Task { await workspace.selectInInbox(next) }
        case .open:
            Task { await workspace.openInboxSelection() }
        case .done:
            guard let item = inbox.selected, !item.isOpenInvitation else { return }
            Task { await workspace.markInboxDone([item]) }
        case .undo:
            inbox.undoDone()
        }
    }

    private func toggleRead(_ item: InboxItem) {
        if inbox.isUnread(item) { inbox.markRead(item) } else { inbox.markUnread(item) }
    }

    private func done(_ item: InboxItem) {
        Task { await workspace.markInboxDone([item]) }
    }

    private func decline(_ item: InboxItem) {
        Task { await workspace.decline(item) }
    }
}

/// One Inbox row in the list's column (`InboxRowFace`), with the pointer's hover, its menu (`InboxItemMenu`), and its
/// accessible press and Done.
struct InboxRow: View {
    let item: InboxItem
    let title: String
    let room: String
    let isUnread: Bool
    let isSelected: Bool
    let now: Date
    let select: () -> Void
    let toggleRead: () -> Void
    let done: (() -> Void)?
    let decline: (() -> Void)?
    @State private var isHovering = false

    static let height: CGFloat = 74
    /// How far under the row's top its first line of text starts: the title's and the message's lines of 20, with 2
    /// between, are centred in the row.
    static var textInset: CGFloat { (height - 20 - 2 - 20) / 2 }

    var body: some View {
        InboxRowFace(item: item, title: title, room: room, isUnread: isUnread, isSelected: isSelected,
                     isHovering: isHovering, now: now, select: select, done: done)
            .onHover { isHovering = $0 }
            .contextMenu {
                InboxItemMenu(actions: InboxItemMenu.actions(for: item, isUnread: isUnread)) { action in
                    switch action {
                    case .markRead, .markUnread: toggleRead()
                    case .done: done?()
                    case .decline: decline?()
                    }
                }
            }
            .macAccessibleAction(label: accessibilityLabel, value: isUnread ? "Unread" : nil,
                                 namedActions: done.map { [MacNamedAction(name: "Done", action: $0)] } ?? [],
                                 action: select)
    }

    private var accessibilityLabel: String {
        Self.accessibilityLabel(title: title, room: room, at: item.at, now: now, message: item.message)
    }

    // copy:
    /// "Logan's sign-in-field, in cowboy-junction, 39 minutes ago, could you review…": the time spelled out, since
    /// VoiceOver can read the row's "39m" as metres.
    static func accessibilityLabel(title: String, room: String, at: Date, now: Date, message: String) -> String {
        [title, room.isEmpty ? "" : "in \(room)", InboxTime.spoken(at, now: now), message].filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

/// What an Inbox row draws, given apart from the pointer so its hover can be drawn on its own: 74 tall with 12 in at
/// both sides, the unread dot centred in a 20 box on the title line, 8, then the title and the room, with the time at
/// the end, over the message line. Under the pointer a message's row shows Done in place of the time, and its lines end
/// before it. The row takes the page row's hover, and Button/Ghost/Pressed while it is selected.
struct InboxRowFace: View {
    let item: InboxItem
    let title: String
    let room: String
    let isUnread: Bool
    let isSelected: Bool
    let isHovering: Bool
    let now: Date
    let select: () -> Void
    let done: (() -> Void)?

    static let inset: CGFloat = 12

    var body: some View {
        HStack(spacing: 8) {
            Button(action: select) {
                HStack(alignment: .top, spacing: 8) {
                    InboxUnreadDot(isUnread: isUnread)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            InboxTitleLine(title: title, isUnread: isUnread)
                                .layoutPriority(1)
                            if !room.isEmpty {
                                Text(room)
                                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer(minLength: 0)
                            if !showsDone {
                                Text(InboxTime.relative(item.at, now: now))
                                    .gallopText(.bodyS, color: SemanticColor.textSecondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        InboxMessageLine(message: item.message)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsDone, let done {
                // copy:
                Button("Done", action: done)
                    .buttonStyle(CowchatPillButtonStyle())
            }
        }
        .padding(.horizontal, Self.inset)
        .frame(height: InboxRow.height)
        .background(PageRowBackground(isHovering: isHovering && !isSelected, isPressed: isSelected))
    }

    private var showsDone: Bool { isHovering && done != nil }
}

/// The Inbox row's right-click menu (`actions(for:isUnread:)`).
struct InboxItemMenu: View {
    enum Action: Hashable { case markRead, markUnread, done, decline }

    let actions: [Action]
    let perform: (Action) -> Void

    /// What an item's menu offers: Mark as read or Mark as unread and Mark as done on a message, and Decline alone on an
    /// open invitation, which counts as unread until it is answered.
    static func actions(for item: InboxItem, isUnread: Bool) -> [Action] {
        item.isOpenInvitation ? [.decline] : [isUnread ? .markRead : .markUnread, .done]
    }

    var body: some View {
        ForEach(actions, id: \.self) { action in
            switch action {
            case .markRead:
                // copy:
                Button("Mark as read") { perform(action) }
            case .markUnread:
                // copy:
                Button("Mark as unread") { perform(action) }
            case .done:
                // copy:
                Button("Mark as done") { perform(action) }
            case .decline:
                // copy:
                Button("Decline", role: .destructive) { perform(action) }
            }
        }
    }
}

/// The quiet line at the foot of the Inbox's list after a Done, under the rows' seam: what left the list in Body S and
/// Text/Tertiary, and Undo at its end, a 36 pill as the list's other buttons are, at the rows' insets.
struct InboxUndoLine: View {
    let text: String
    let undo: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PageRowSeam()
            HStack(spacing: 12) {
                Text(text)
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                // copy:
                Button("Undo", action: undo)
                    .buttonStyle(CowchatPillButtonStyle())
                    .macAccessibleAction(label: "Undo", action: undo)
            }
            .padding(.horizontal, InboxRowFace.inset)
            .padding(.vertical, 12)
        }
        .padding(.horizontal, InboxPage.listMargin)
    }
}

/// The room row's unread dot, 7 across in Nugget/500, centred in a 20 box on the title line. A read row keeps the box
/// empty so every title starts on the same edge.
struct InboxUnreadDot: View {
    let isUnread: Bool

    var body: some View {
        ZStack {
            if isUnread {
                Circle()
                    .fill(Palette.nugget500)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}

/// Who sent an item, on one line in Text/Primary: Body M Strong while unread and Body M once read.
struct InboxTitleLine: View {
    let title: String
    let isUnread: Bool

    var body: some View {
        Text(title)
            .gallopText(isUnread ? .bodyMStrong : .bodyM, color: SemanticColor.textPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: 20)
    }
}

/// An item's one line of what it says, in Body S, Text/Tertiary.
struct InboxMessageLine: View {
    let message: String

    var body: some View {
        Text(message)
            .gallopText(.bodyS, color: SemanticColor.textTertiary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: 20)
    }
}

/// The relative time the sidebar's rows show, "39m ago", for an item's date.
enum InboxTime {
    static func relative(_ date: Date, now: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date).cowchatRelativeTime(relativeTo: now)
    }

    /// The same time for VoiceOver, spelled out: "39 minutes ago", and "now" under a second.
    static func spoken(_ date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 1 else { return "now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .numeric
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

// MARK: The right side

/// The Inbox's right side (`WorkspaceStore.InboxDetail`): the selected message's room, or an open invitation's Join and
/// Decline, or one quiet line.
struct InboxDetailPane: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var inbox: InboxStore
    @ObservedObject var sessions: LiveSessions
    @Binding var isSidebarVisible: Bool

    var body: some View {
        switch workspace.inboxDetail {
        case .nothing:
            // copy:
            quietLine(inbox.items.isEmpty ? "" : "Nothing selected")
        case let .invitation(item):
            if let invitation = inbox.invitation(for: item) {
                InboxInvitationPane(item: item, invitation: invitation, sessions: sessions, social: workspace.social)
                    .id(item.id)
            } else {
                quietLine("")
            }
        case let .room(item, _, _), let .loading(item):
            if let store = workspace.store(for: item.server) {
                InboxRoomPane(item: item, store: store, isSidebarVisible: $isSidebarVisible)
            }
        case let .unavailable(_, message):
            quietLine(message)
        }
    }

    private func quietLine(_ text: String) -> some View {
        Text(text)
            .gallopText(.bodyS, color: SemanticColor.textTertiary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A message's room on the Inbox's right side: the room view, on the store of the room's server, once that store has
/// the room selected, so its feed, field and Send are that room's. Until then, the spinner. The field waits for a click
/// before it takes the keyboard, so the list keeps its keys, and the room has no People button or panel, which would
/// cover most of this narrow side; the room keeps them when it is opened from the sidebar.
private struct InboxRoomPane: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    let item: InboxItem
    @ObservedObject var store: ChatStore
    @Binding var isSidebarVisible: Bool

    var body: some View {
        if case let .room(_, server, roomID) = workspace.inboxDetail, let room = store.selectedRoom, room.id == roomID {
            ChatRoomView(room: room, isSidebarVisible: $isSidebarVisible)
                .environmentObject(store)
                .environment(\.composerFocusesOnAppear, false)
                .environment(\.roomOffersPeople, false)
                .id("\(server.rawValue).\(room.id)")
        } else {
            GallopSpinner()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// An open invitation on the Inbox's right side: the room's name with who invited under it, the person's live
/// sessions to join with, and Decline and Join. No session is picked at first; pressing a session picks it and pressing
/// it again unpicks it, and Join works with none picked. The room itself isn't shown, since the person may not be able
/// to open it before they join. While everything fits, Decline and Join sit under the sessions. When the sessions run
/// past the pane's height, as after Show more, they scroll between the heading and the buttons, which stay at the
/// pane's foot.
struct InboxInvitationPane: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    let item: InboxItem
    let invitation: SocialRoomInvitation
    @ObservedObject var sessions: LiveSessions
    /// The account's requests, which Join and Decline wait for, since only one runs at a time.
    @ObservedObject var social: SocialStore
    @State private var session: String?
    @State private var showsAllSessions = false
    /// The request the person started here, which `busy`, shared with every request, can't tell apart.
    @State private var running: Request?

    private enum Request { case accept, decline }

    /// The column's width, the Join sheet's.
    static let width: CGFloat = 480

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 20) {
                heading
                if !sessions.sessions.isEmpty { sessionChoice }
                foot
            }
            VStack(alignment: .leading, spacing: 20) {
                heading
                ScrollView {
                    sessionChoice
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.automatic)
                foot
            }
        }
        .frame(maxWidth: Self.width, alignment: .leading)
        .padding(.top, PageLayout.titleTop)
        .padding(.bottom, 20)
        // Where a room's header puts its title, beside the list.
        .padding(.leading, 18)
        .padding(.trailing, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// This invitation's own Join or Decline error, then Decline and Join.
    private var foot: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = workspace.invitationFailure, failure.itemID == item.id {
                Text(failure.message)
                    .gallopText(.caption, color: SemanticColor.textError)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            buttons
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(invitation.roomName)
                .gallopText(.h4, color: SemanticColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            // copy:
            Text("Invited by \(invitation.from.displayName)")
                .gallopText(.bodyM, color: SemanticColor.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            if invitation.slackConnected {
                // copy:
                Text("Messages here also go to Slack")
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
            }
        }
    }

    private var sessionChoice: some View {
        let all = sessions.sessions
        let picked = LiveSessions.pick(from: all)
        let hidden = all.count - picked.count
        return VStack(alignment: .leading, spacing: 4) {
            // copy:
            Text("Add a session")
                .gallopText(.caption, color: SemanticColor.textTertiary)
            VStack(spacing: 0) {
                ForEach(Array((showsAllSessions ? all : picked).enumerated()), id: \.element.id) { index, live in
                    if index > 0 { PageRowSeam() }
                    SheetChoiceRow(name: sessions.name(of: live), fact: live.place, isChosen: session == live.id) {
                        session = session == live.id ? nil : live.id
                    } mark: {
                        HarnessMark(harness: live.harness, size: 24)
                    }
                    .namingFirst()
                }
                if hidden > 0 {
                    SessionsMoreRow(title: LiveSessions.moreTitle(hidden: hidden, showsAll: showsAllSessions),
                                    indent: SheetChoiceRow<EmptyView>.nameLeading, surface: .page) {
                        showsAllSessions.toggle()
                    }
                }
            }
        }
    }

    /// Decline at the left and Join at the right, 36 pills. While the person's Join runs, Join shows a spinner before
    /// its label. While either runs, or another account request does, both are disabled.
    private var buttons: some View {
        let accepting = running == .accept
        let unavailable = social.busy || running != nil
        return HStack(spacing: 10) {
            // copy:
            Button("Decline") { start(.decline) { _ = await workspace.decline(item) } }
                .macAccessibleAction(label: "Decline", isEnabled: !unavailable) {
                    start(.decline) { _ = await workspace.decline(item) }
                }
            Spacer(minLength: 0)
            Button { start(.accept, accept) } label: {
                HStack(spacing: 6) {
                    if accepting {
                        GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16)
                    }
                    // copy:
                    Text("Join")
                }
            }
            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: accepting))
            .macAccessibleAction(label: "Join", isEnabled: !unavailable) { start(.accept, accept) }
        }
        .buttonStyle(CowchatPillButtonStyle())
        .disabled(unavailable)
    }

    private func accept() async {
        let chosen = sessions.sessions.first { $0.id == session }
        _ = await workspace.accept(item, with: chosen)
    }

    /// Runs Join's or Decline's request, and remembers which until it ends.
    private func start(_ request: Request, _ perform: @escaping () async -> Void) {
        guard running == nil, !social.busy else { return }
        running = request
        Task {
            await perform()
            running = nil
        }
    }
}

private struct RoomOffersPeopleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether a room view offers its People button and panel, as it does in the main window. The Inbox's right side
    /// turns them off, whatever the saved People choice is.
    var roomOffersPeople: Bool {
        get { self[RoomOffersPeopleKey.self] }
        set { self[RoomOffersPeopleKey.self] = newValue }
    }
}

// MARK: The list's keys

/// The Inbox list's keys, from a view behind the list that takes the keyboard when a row is pressed or the page
/// appears: up and down, Return, E, and Command-Z while there is a Done to undo. Only that view hears them, so a key
/// typed in the room's message field, which then has the keyboard, never reaches the list.
struct InboxListKeys: NSViewRepresentable {
    enum Key: Equatable { case up, down, open, done, undo }

    /// Gives the keyboard to the list's view, at once or as soon as the view is in a window.
    final class Focus: ObservableObject {
        fileprivate weak var view: KeyView?
        fileprivate var isWanted = false

        func take() {
            guard let view, let window = view.window else {
                isWanted = true
                return
            }
            isWanted = false
            window.makeFirstResponder(view)
        }
    }

    let focus: Focus
    /// Whether Command-Z has a Done to undo, asked as the key comes. Without one the key goes on to the app's Undo.
    var canUndo: () -> Bool = { false }
    let perform: (Key) -> Void

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.perform = perform
        view.canUndo = canUndo
        view.focus = focus
        focus.view = view
    }

    /// The key a key-down event names for the list: Command-Z, or a key with no modifier. Nil for any other.
    static func key(for event: NSEvent) -> Key? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "z" { return .undo }
        guard modifiers.isEmpty else { return nil }
        switch event.keyCode {
        case 126: return .up
        case 125: return .down
        case 36, 76: return .open
        default: return event.charactersIgnoringModifiers?.lowercased() == "e" ? .done : nil
        }
    }

    final class KeyView: NSView {
        var perform: (Key) -> Void = { _ in }
        var canUndo: () -> Bool = { false }
        fileprivate weak var focus: Focus?

        override var acceptsFirstResponder: Bool { true }

        /// Command-Z, which the window offers its views before the menu bar, while the list has the keyboard.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, canUndo(), InboxListKeys.key(for: event) == .undo else {
                return super.performKeyEquivalent(with: event)
            }
            perform(.undo)
            return true
        }

        /// Edit > Undo, should the menu bar take Command-Z first, or the person choose it there, while the list has
        /// the keyboard. With no Done to undo the view doesn't answer to it, so the window's own Undo does.
        @objc func undo(_ sender: Any?) {
            guard canUndo() else { return }
            perform(.undo)
        }

        override func responds(to selector: Selector!) -> Bool {
            selector == #selector(undo(_:)) ? canUndo() : super.responds(to: selector)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Takes the keyboard the list asked for before the view was in a window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, focus?.isWanted == true else { return }
            DispatchQueue.main.async { [weak self] in self?.focus?.take() }
        }

        override func keyDown(with event: NSEvent) {
            guard let key = InboxListKeys.key(for: event), key != .undo else {
                super.keyDown(with: event)
                return
            }
            perform(key)
        }
    }
}
