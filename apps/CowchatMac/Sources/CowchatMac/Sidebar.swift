import AppKit
import SwiftUI
import CowchatKit

struct SidebarView: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @Binding var isSidebarVisible: Bool
    /// What a legacy scroller takes from the list's right edge, which the pinned rows give up too so they end where the
    /// cells end.
    @State private var listsScrollerWidth: CGFloat = 0
    @FocusState private var isSearchFocused: Bool
    /// Once per process: the launch-focus clear must not repeat on sidebar re-mounts.
    private static var didClearLaunchFocus = false

    // Subviews observe their ChatStore directly (@ObservedObject) so a change
    // in one store re-renders only the views that read it. The workspace
    // deliberately does NOT republish store changes — forwarding them turned
    // every message tick into a whole-window invalidation, which starved the
    // run loop during AppKit menu/hover tracking (2026-08-13 archive hang,
    // same loop signature as the 2026-08-06 freeze).
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Pinned, and never scrolled: the search field with its filter, 8 under the toolbar so its top is level
            // with the main card's, then 12 under it the Inbox, Team and the line under them, 8 in from both sides, so
            // they share one left edge with the cells (navigation round 2, section 3.1). Signed out only the search
            // field is left.
            VStack(alignment: .leading, spacing: 0) {
                SearchCapsule(placeholder: workspace.sidebarFilter.searchPlaceholder, text: $workspace.searchText,
                              isFocused: $isSearchFocused, clearLabel: "Clear search") {
                    SidebarFilterButton()
                }
                AccountNavRows(inbox: workspace.inbox)
            }
            .padding(.horizontal, 8)
            .padding(.trailing, listsScrollerWidth)

            SidebarList(
                local: workspace.local,
                globalOrLocal: workspace.global ?? workspace.local,
                accountOrLocal: workspace.accountGlobal ?? workspace.local,
                sessions: workspace.liveSessions,
                inbox: workspace.inbox,
                hasAccountGlobal: workspace.accountGlobal != nil,
                hasGlobal: workspace.global != nil
            )
            .onPreferenceChange(SidebarScrollerWidthKey.self) { listsScrollerWidth = $0 }
        }
        .padding(.top, 8)
        .onAppear {
            // The pinned search field is the window's first focusable view, so
            // AppKit hands it first-responder at launch and stray keystrokes
            // land in the filter. Clear it ONCE per process — running on every
            // sidebar re-mount would blur whatever the user is typing in
            // (e.g. the composer) each time the sidebar reopens.
            guard !Self.didClearLaunchFocus else { return }
            Self.didClearLaunchFocus = true
            DispatchQueue.main.async {
                if isSearchFocused == false {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            }
        }
    }
}

/// The sidebar's filter as Gallop's IconButton at size XS inside the search field: a 28 circle with the 16
/// Settings.Slider glyph that opens the filter's menu (navigation round 2, section 3.4). At All it is the ghost button;
/// at any other value it takes the Primary button's fill, the on recipe of the Gallop Chip it replaces. Signed out the
/// menu offers All and Archived only. A SwiftUI menu doesn't tell its label when it is pressed, so the button draws
/// hover and not press, and pressing it leaves the search's text unfocused.
private struct SidebarFilterButton: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @State private var isHovering = false

    var body: some View {
        let filter = workspace.sidebarFilter
        Menu {
            ForEach(SidebarFilter.offered(signedIn: workspace.accountGlobal != nil)) { value in
                Toggle(value.title, isOn: Binding(get: { value == workspace.sidebarFilter },
                                                  set: { if $0 { workspace.sidebarFilter = value } }))
            }
        } label: {
            GallopIconView(icon: .settingsSlider, fallbackSystemName: "slider.horizontal.3", size: 16)
                .foregroundStyle(glyph(isOn: filter != .all))
                .frame(width: 28, height: 28)
                .background(fill(isOn: filter != .all), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        // copy:
        .help("Filter")
        // copy:
        .accessibilityLabel("Filter, \(filter.title)")
    }

    private func fill(isOn: Bool) -> Color {
        if isOn { return isHovering ? SemanticColor.buttonPrimaryHover : SemanticColor.buttonPrimaryDefault }
        return isHovering ? SemanticColor.buttonGhostHover : Color.clear
    }

    private func glyph(isOn: Bool) -> Color {
        if isOn { return SemanticColor.buttonPrimaryIconDefault }
        return isHovering ? SemanticColor.buttonGhostIconHover : SemanticColor.buttonGhostIconDefault
    }
}

/// A row above the list: its glyph at 18, 10 before the title in Body S Strong, 10 at the sides, 36 tall, on the
/// sidebar's row fill. The Inbox, Team and the account's offline row draw it. A count sits at the row's end in Caption,
/// Text/Tertiary, and nothing at zero.
private struct SidebarNavRow: View {
    let title: String
    var icon = GallopIcon.sunrise
    var fallbackSystemName = "sunrise"
    /// The glyph's colour while the row is not selected.
    var iconColor = SemanticColor.iconSecondary
    /// The small spinner in the glyph's place.
    var isBusy = false
    var count = 0
    /// The row's accessible name, "Open <title>" unless it says otherwise.
    var accessibilityLabel: String?
    /// The row's accessible value, its count and selection unless it says otherwise.
    var accessibilityStatus: String?
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isBusy {
                    GallopSpinner().frame(width: 18, height: 18)
                } else {
                    GallopIconView(icon: icon, fallbackSystemName: fallbackSystemName, size: 18)
                        .foregroundStyle(isSelected ? SemanticColor.surfaceGlassOnIconDefault : iconColor)
                }
                Text(title)
                    .gallopText(.bodySStrong, color: SemanticColor.textPrimary)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .gallopText(.caption, color: SemanticColor.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(
                SidebarRowBackground(
                    state: .init(isSelected: isSelected, isHovering: isHovering)
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .macAccessibleAction(
            label: accessibilityLabel ?? "Open \(title)",
            value: accessibilityStatus ?? accessibilityValue,
            action: action
        )
    }

    // copy:
    private var accessibilityValue: String? {
        let parts = [count > 0 ? "\(count) unread" : nil, isSelected ? "selected" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// The Inbox and Team, 12 under the search field and 2 apart, then the account's offline row while its connection is
/// down, and the line under them with 8 above it, once the person is signed in. The Inbox's count is every unread
/// item, open invitations included, and it shows nothing at zero. The line is 1 point of
/// Border/Default at the rows' padding. The note's Surface/Glass/Border/Shadow is the dark sidebar's own colour, so the
/// line could not be seen in dark mode.
private struct AccountNavRows: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var inbox: InboxStore

    var body: some View {
        if workspace.accountGlobal != nil {
            VStack(spacing: 0) {
                // copy:
                SidebarNavRow(title: "Inbox", icon: .incoming, fallbackSystemName: "tray.and.arrow.down",
                              count: inbox.unreadCount, isSelected: workspace.page == .inbox) {
                    workspace.show(.inbox)
                }
                // copy:
                SidebarNavRow(title: "Team", icon: .posse, fallbackSystemName: "person.2",
                              isSelected: workspace.page == .team) {
                    workspace.show(.team)
                }
                .padding(.top, 2)
                if let account = workspace.accountGlobal {
                    AccountConnectionRow(account: account)
                }
                Rectangle()
                    .fill(SemanticColor.borderDefault)
                    .frame(height: 1)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .accessibilityHidden(true)
            }
            .padding(.top, 12)
        }
    }
}

/// The row under Team while the account's connection is down (`SidebarAccountRow`, Mac redesign plan E2): "Offline"
/// with the network-error glyph in Notification/Error/Text, through the store's own retries. Pressing it reconnects the
/// account, and it shows "Connecting…" with the small spinner until that attempt connects or fails. The account's cells
/// keep their place icon, time and Reconnect item meanwhile.
private struct AccountConnectionRow: View {
    @ObservedObject var account: ChatStore
    @State private var press = SidebarReconnectPress()

    var body: some View {
        // A stack, which stays in the view tree with no row in it, so it keeps following the store.
        VStack(spacing: 0) {
            if let row = SidebarAccountRow(connection: SidebarConnection(of: account), press: press) {
                // copy:
                SidebarNavRow(title: row.title, icon: .networkError, fallbackSystemName: "wifi.exclamationmark",
                              iconColor: SemanticColor.notificationErrorTextDefault, isBusy: row == .connecting,
                              accessibilityLabel: "Reconnect", accessibilityStatus: row.title, isSelected: false) {
                    press.press()
                    account.reconnect()
                }
                // copy:
                .help("Reconnect")
                .padding(.top, 2)
            }
        }
        // Every status the store publishes, so an attempt that fails before the next redraw still ends the press.
        .onReceive(account.$connectionStatus) { press.follow($0) }
    }
}

/// The harness a session runs in, as a rounded square: Claude Code's
/// asterisk on its clay, or Codex's code glyph on Bison/900. Gallop has no
/// token for Claude's clay, so it is written here. In dark mode Codex's mark
/// turns to Bison/50 so it keeps 3:1 on every dark surface.
///
/// At 24, as avatars and the sheets draw it, the glyph is bold at 0.56 of the
/// square. Below 20, as the sidebar's place slot draws it at 16, the glyph is
/// heavy and larger, the asterisk at 0.68 and the wider code glyph at 0.6, so
/// its strokes stay thick enough to read.
struct HarnessMark: View {
    let harness: LiveSession.Harness
    var size: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(background)
            .overlay {
                Image(systemName: harness == .claudeCode ? "asterisk" : "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: size * glyphScale, weight: size < 20 ? .heavy : .bold))
                    .foregroundStyle(glyph)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var glyphScale: CGFloat {
        guard size < 20 else { return 0.56 }
        return harness == .claudeCode ? 0.68 : 0.6
    }

    private var background: Color {
        switch harness {
        case .claudeCode: return HexColor.adaptive(light: "#D97757", dark: "#D97757")
        case .codex: return colorScheme == .dark ? Palette.bison50 : Palette.bison900
        }
    }

    private var glyph: Color {
        switch harness {
        case .claudeCode: return Palette.white
        case .codex: return colorScheme == .dark ? Palette.bison900 : Palette.white
        }
    }
}

/// A working session's mark: Dash Chat's live-task glyph, which a room row
/// draws while its agents work, turning once a second as Gallop's spinner
/// does. At 20 its arc has the 10-point spinner's radius and stroke, in
/// Icon/Tertiary so it stays quiet beside the names.
struct SessionWorkingMark: View {
    @State private var turning = false

    var body: some View {
        GallopIconView(icon: .thinking, fallbackSystemName: "circle.dotted", size: 20)
            .foregroundStyle(SemanticColor.iconTertiary)
            .frame(width: 10, height: 10)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turning)
            .onAppear { turning = true }
            .accessibilityHidden(true)
    }
}

/// The row after the first five sessions when more are live: how many more in Body S, Text/Secondary at the names'
/// indent with no icon, 32 tall, with the row hover of the surface it sits on. Pressing it shows every row, and it then
/// says how many it hides again. Home's sessions in the sidebar and each person on the Team page draw it.
struct SessionsMoreRow: View {
    enum Surface { case sidebar, page }

    let title: String
    let indent: CGFloat
    var surface = Surface.sidebar
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Group {
            switch surface {
            case .sidebar:
                Button(action: action) {
                    label.background(SidebarRowBackground(state: .init(isSelected: false, isHovering: isHovering)))
                }
                .buttonStyle(.plain)
                .onHover { isHovering = $0 }
            case .page:
                Button(action: action) { label }
                    .buttonStyle(PageRowButtonStyle())
            }
        }
        .macAccessibleAction(label: title, action: action)
    }

    private var label: some View {
        Text(title)
            .gallopText(.bodyS, color: SemanticColor.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, indent)
            .padding(.trailing, 6)
            .frame(height: 32)
            .contentShape(Rectangle())
    }
}

/// What a legacy scroller takes from the room lists' width: the lists' width less their content's, or none.
private struct SidebarScrollerWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The room lists' content width, measured inside their scroll view.
private struct SidebarListsContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The scrolling list under the sidebar's line: the rows the list model gives for the filter and the search
/// (`RoomSidebarPresentation`), with the cells of all three connections in one order. The order holds while the pointer
/// is over the list and re-sorts when it leaves, so a busy room never moves a cell under a press. The list never
/// scrolls by itself. Its scroll view takes its identity from the filter and from whether the search is empty, so it
/// starts from its top when either changes and at no other time (navigation note, section 3.6).
private struct SidebarList: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var local: ChatStore
    @ObservedObject var globalOrLocal: ChatStore
    @ObservedObject var accountOrLocal: ChatStore
    @ObservedObject var sessions: LiveSessions
    @ObservedObject var inbox: InboxStore
    let hasAccountGlobal: Bool
    let hasGlobal: Bool
    /// Each room's time as the pointer came over the list, which orders the list until the pointer leaves. A room
    /// listed after that orders by its own time (`RoomSidebarPresentation.orderingActivity`).
    @State private var frozenActivity: [String: Date]?
    /// The list's width and its content's, whose difference is what a legacy scroller takes.
    @State private var listsWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: anyAgentsThinking ? 10 : 60)) { timeline in
            let rows = rows
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if rows.isEmpty, let line = emptyLine {
                        Text(line)
                            .gallopText(.bodyS, color: SemanticColor.textTertiary)
                            .padding(.leading, 10)
                            .padding(.top, 4)
                    }
                    ForEach(rows) { row in
                        self.row(row, now: timeline.date)
                    }
                }
                .padding(.horizontal, 8)
                // The cells start 8 under the line, or 12 under the search field when there is no line.
                .padding(.top, hasAccountGlobal ? 8 : 12)
                .padding(.bottom, 12)
                .background {
                    GeometryReader { content in
                        Color.clear.preference(key: SidebarListsContentWidthKey.self, value: content.size.width)
                    }
                }
            }
            .id(scrollIdentity)
            .background {
                GeometryReader { viewport in
                    Color.clear
                        .onAppear { listsWidth = viewport.size.width }
                        .onChange(of: viewport.size.width) { listsWidth = $0 }
                }
            }
            .onPreferenceChange(SidebarListsContentWidthKey.self) { contentWidth = $0 }
            .preference(key: SidebarScrollerWidthKey.self,
                        value: contentWidth > 0 ? max(0, listsWidth - contentWidth) : 0)
            .scrollIndicators(.hidden)
            .onHover { frozenActivity = $0 ? liveActivity : nil }
        }
    }

    /// The filter, and whether a search is typed. A new value of either is a new list, shown from its top.
    private var scrollIdentity: String {
        "\(workspace.sidebarFilter.rawValue)/\(workspace.searchText.isEmpty)"
    }

    private var isSearching: Bool {
        !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var rows: [SidebarRow] {
        let rooms = workspace.sidebarRooms
        let activity = RoomSidebarPresentation.orderingActivity(frozen: frozenActivity)
        if isSearching {
            return RoomSidebarPresentation.searchRows(query: workspace.searchText, filter: workspace.sidebarFilter,
                                                      rooms: rooms, joinable: workspace.sidebarJoinable,
                                                      activity: activity)
        }
        return RoomSidebarPresentation.rows(for: workspace.sidebarFilter, rooms: rooms, activity: activity)
    }

    private var emptyLine: String? {
        RoomSidebarPresentation.emptyLine(filter: workspace.sidebarFilter, isSearching: isSearching,
                                          isSearchingMessages: isSearchingMessages)
    }

    private var stores: [(WorkspaceStore.Server, ChatStore)] {
        [(.local, local)] + (hasGlobal ? [(.global, globalOrLocal)] : [])
            + (hasAccountGlobal ? [(.accountGlobal, accountOrLocal)] : [])
    }

    private func store(for server: WorkspaceStore.Server) -> ChatStore {
        switch server {
        case .local: return local
        case .global: return globalOrLocal
        case .accountGlobal: return accountOrLocal
        }
    }

    private var liveActivity: [String: Date] {
        Dictionary(workspace.sidebarRooms.map { ($0.id, $0.activity) }, uniquingKeysWith: { max($0, $1) })
    }

    private var anyAgentsThinking: Bool {
        stores.contains { !$0.1.lastThinkingAt.isEmpty }
    }

    private var isSearchingMessages: Bool {
        stores.contains { $0.1.isSearchingMessages }
    }

    /// What the cells of a connection show of it: down once it has been down for a while.
    private func connection(of server: WorkspaceStore.Server) -> SidebarConnection {
        SidebarConnection(of: store(for: server))
    }

    @ViewBuilder
    private func row(_ row: SidebarRow, now: Date) -> some View {
        switch row {
        case let .cell(room):
            cell(room, now: now)
        case let .label(title):
            Text(title)
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .padding(.leading, 10)
                // With the rows' 2 between, 8 under the group before and 4 over the group after.
                .padding(.top, 6)
                .padding(.bottom, 2)
        case let .joinable(item):
            let connection = connection(of: item.server)
            let kind: SidebarRoomKind = {
                if case let .room(joinableRoom) = item.source, joinableRoom.isPosse { return .posse }
                return .people
            }()
            SidebarCell(name: item.name,
                        placeIcon: SidebarPlaceIcon.icon(kind: kind, server: item.server, connection: connection),
                        connection: connection, time: item.at?.cowchatShortTime(relativeTo: now) ?? "",
                        isSelected: false) {
                switch item.source {
                case let .invitation(itemID): Task { await workspace.openInvitation(itemID: itemID) }
                case let .room(room): Task { await workspace.openJoinable(room) }
                }
            }
        }
    }

    private func cell(_ room: SidebarRoom, now: Date) -> some View {
        let store = store(for: room.server)
        let connection = connection(of: room.server)
        let placeIcon = SidebarPlaceIcon.icon(kind: room.kind, server: room.server, connection: connection)
        let mark: SidebarMark? = room.session.flatMap { session in
            switch session.state {
            case .working: return .working
            case .prompt: return .waiting(session.harness.appName)
            case .idle: return nil
            }
        }
        let wakeIDs = room.isArchived ? [] : room.session.map { [$0.id] } ?? []
        let wakeMenu = workspace.wakeMenu(for: wakeIDs)
        let origin = SessionWakes.Origin.sidebar(room.session?.id ?? "")
        let chooseWake: (SessionWakeChoice) -> Void = { workspace.chooseWake($0, for: wakeIDs, from: origin) }
        return SidebarCell(
            name: room.room.name, placeIcon: placeIcon, connection: connection, mark: mark,
            time: room.time(relativeTo: now), isUnread: room.isUnread,
            isSelected: workspace.highlightsInSidebar(room.room, on: room.server),
            open: { Task { await workspace.select(room: room.room, on: room.server) } },
            addPerson: room.session.map { session in { workspace.presentAddPerson(to: session) } },
            namedActions: SessionWakeMenuItems.namedActions(wakeMenu, choose: chooseWake),
            retryFailed: !wakeIDs.isEmpty && workspace.sessionWakes.failure(at: origin) != nil
                ? { workspace.retryWake(at: origin) } : nil,
            hovered: room.session.map { session in { workspace.refreshWake(of: session) } }
        ) {
            if room.isArchived {
                Button("Unarchive") { store.unarchive(room.room) }
            } else {
                if let session = room.session {
                    // copy:
                    Button("Add person…") { workspace.presentAddPerson(to: session) }
                }
                if let wakeMenu {
                    SessionWakeMenuItems(menu: wakeMenu, choose: chooseWake)
                }
                // A conversation with a teammate's session takes no rename.
                if !workspace.isConversation(room.room.id, on: room.server) {
                    Button("Rename") { store.presentRename(room.room) }
                        .disabled(!store.canRename(room.room))
                }
                if room.room.name.localizedCaseInsensitiveCompare("lobby") != .orderedSame {
                    Button("Archive") {
                        Task { await store.archive(room.room) }
                    }
                }
            }
            if connection.offersReconnect(on: room.server) {
                // copy:
                Button("Reconnect") { reconnect() }
            }
        }
    }

    /// Reconnects every connection that is down, as the sidebar footer's Reconnect button did.
    private func reconnect() {
        for (_, store) in stores where !store.connectionStatus.isConnected {
            store.reconnect()
        }
    }
}

enum SidebarRowState {
    case normal, selected, hover
    init(isSelected: Bool, isHovering: Bool) {
        self = isSelected ? .selected : (isHovering ? .hover : .normal)
    }
}

/// Cowboy's SidebarRowPill recipe, a capsule, which on the sidebar's 36 rows is Cowboy's pill. Every row in the sidebar
/// takes it: the Inbox, Team and every cell. The toolbar's buttons take its hover, as a circle at 36.
struct SidebarRowBackground: View {
    let state: SidebarRowState
    private var shape: Capsule { Capsule(style: .continuous) }

    var body: some View {
        switch state {
        case .normal:
            shape.fill(Color.clear)
        case .selected:
            // On the surface400 sidebar shell the lighter surface600 is what
            // reads as "lifted"; surface400 would vanish into the background.
            shape.fill(SemanticColor.surface600)
        case .hover:
            shape.fill(SemanticColor.surface500)
                .overlay(shape.strokeBorder(Palette.black.opacity(0.08), lineWidth: 0.5))
                .shadow(color: Palette.black.opacity(0.04), radius: 1.5, x: 0, y: 1)
        }
    }
}
