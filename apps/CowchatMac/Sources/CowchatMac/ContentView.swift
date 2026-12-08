import AppKit
import SwiftUI
import CowchatKit

struct ContentView: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var store: ChatStore
    let onShowOnboarding: () -> Void
    @AppStorage("CowchatMac.appearance") private var appearance = AppAppearance.system.rawValue
    @State private var isSidebarVisible = true
    @State private var isSettingsPresented = false
    @State private var isWhatsNewPresented = false
    /// The height under the toolbar, which a starting sheet keeps within.
    @State private var contentHeight: CGFloat?
    @Environment(\.controlActiveState) private var controlActiveState

    init(onShowOnboarding: @escaping () -> Void = {}) {
        self.onShowOnboarding = onShowOnboarding
    }

    var body: some View {
        HStack(spacing: 0) {
            if isSidebarVisible {
                SidebarView(isSidebarVisible: $isSidebarVisible)
                .frame(width: 280)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            Group {
                switch MainArea.content(page: workspace.page, selectedRoom: store.selectedRoom) {
                case .page(.inbox):
                    InboxPage(inbox: workspace.inbox, sessions: workspace.liveSessions, social: workspace.social)
                case .page(.team):
                    TeamPage(team: workspace.team, account: workspace.accountGlobal ?? workspace.local)
                case .page(.friends):
                    FriendsPage(social: workspace.social, sessions: FriendsList.sessions(workspace.sidebarRooms),
                                addToSession: { await workspace.addFriend($0.id, to: $1) }, signIn: onShowOnboarding)
                case .chat(let room):
                    ChatRoomView(room: room, isSidebarVisible: $isSidebarVisible)
                        .id(room.id)
                case .empty:
                    EmptyChatView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Dash "Page" card: surface500 content panel on the surface400
            // shell, radius 16, hairline border, 8pt gutter (Figma 4605:27623).
            .background(SemanticColor.surface500)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .padding([.top, .trailing, .bottom], 8)
            .padding(.leading, isSidebarVisible ? 0 : 8)
        }
        .background(SemanticColor.surface400)
        .background {
            GeometryReader { content in
                Color.clear
                    .onAppear { contentHeight = content.size.height }
                    .onChange(of: content.size.height) { contentHeight = $0 }
            }
        }
        .environmentObject(workspace.liveSessions)
        // The unified toolbar otherwise paints its own system strip; tint it
        // with the same surface400 shell so the nav reads as one tan surface.
        .toolbarBackground(SemanticColor.surface400, for: .windowToolbar)
        .navigationTitle(windowTitle)
        .toolbar {
            // The three buttons are one set: a 20 glyph in Icon/Secondary in a 36 circle that is clear at rest and takes
            // a sidebar row's hover under the pointer (navigation round 2, section 2).
            ToolbarItem(placement: .primaryAction) {
                ToolbarCircleHover { isHovering in
                    Button { workspace.show(.friends) } label: {
                        // Gallop has no outline person glyph (@cowboyinc/gallop-foundations 0.7.0 has only the filled
                        // Posse), so this is SF Symbol person.2. At 14 semibold its stroke is about 1.4, close to Add's
                        // and Sidebar.Expanded's beside it.
                        ToolbarCircleLabel(isHovering: isHovering) {
                            Image(systemName: "person.2")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    // copy:
                    .help("Friends")
                    .macAccessibleAction(label: "Open Friends") { workspace.show(.friends) }
                }
            }
            ToolbarItem(placement: .navigation) {
                ToolbarCircleHover { isHovering in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isSidebarVisible.toggle() }
                    } label: {
                        // Gallop's Sidebar.Expanded while the sidebar shows and Sidebar.Collapsed while it is hidden,
                        // as the prototype site's rail swaps them.
                        ToolbarCircleLabel(isHovering: isHovering) {
                            GallopIconView(icon: isSidebarVisible ? .sidebarExpanded : .sidebarCollapsed,
                                           fallbackSystemName: "sidebar.left", size: 20)
                        }
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(isSidebarVisible ? "Hide sidebar" : "Show sidebar")
                    .macAccessibleAction(label: "Toggle sidebar") {
                        withAnimation(.easeInOut(duration: 0.2)) { isSidebarVisible.toggle() }
                    }
                }
            }
            ToolbarItem(placement: .navigation) {
                // The New menu holds every way to start something (navigation note, section 7.1). It stays in reach
                // while the sidebar is hidden.
                ToolbarCircleHover { isHovering in
                    Menu {
                        NewMenuItems(workspace: workspace)
                    } label: {
                        ToolbarCircleLabel(isHovering: isHovering) {
                            GallopIconView(icon: .add, fallbackSystemName: "plus", size: 20)
                        }
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    // copy:
                    .help("New")
                    .accessibilityLabel("New")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cowchatToggleSidebar)) { _ in
            guard controlActiveState == .key || controlActiveState == .active else { return }
            withAnimation(.easeInOut(duration: 0.2)) { isSidebarVisible.toggle() }
        }
        .frame(minWidth: 900, minHeight: 600)
        .animation(.easeInOut(duration: 0.2), value: isSidebarVisible)
        .preferredColorScheme(AppAppearance(rawValue: appearance)?.colorScheme)
        // A social notification's click: a friend request opens the Friends page, and a room invitation the Inbox.
        .onReceive(workspace.notifications.$destination.receive(on: RunLoop.main)) { destination in
            guard let destination, workspace.notifications.consumeDestination(destination) else { return }
            isSettingsPresented = false
            isWhatsNewPresented = false
            store.roomBeingRenamed = nil
            workspace.starting = nil
            workspace.roomPeople = nil
            workspace.show(destination.page)
        }
        .onReceive(NotificationCenter.default.publisher(for: .cowchatShowFriends)) { _ in
            workspace.show(.friends)
        }
        .sheet(item: $workspace.starting) { sheet in
            Group {
                switch sheet {
                case let .newRoom(request): NewRoomSheet(workspace: workspace, request: request)
                case .joinWithCode: JoinWithCodeSheet(workspace: workspace)
                case let .addPerson(session): AddPersonSheet(workspace: workspace, session: session)
                }
            }
            // 12 clear above and below the sheet.
            .environment(\.sheetHeightLimit, contentHeight.map { $0 - 24 })
        }
        .sheet(isPresented: Binding(get: { workspace.roomPeople != nil },
                                    set: { if !$0 { workspace.roomPeople = nil } })) {
            RoomParticipantsSheet(social: workspace.social, participants: $workspace.roomPeople)
        }
        .onReceive(NotificationCenter.default.publisher(for: .cowchatShowSettings)) { _ in
            // The app menu's command reaches the key window. A post while the app is in the background, which only
            // the prototype's director makes, reaches the window too.
            guard controlActiveState == .key || controlActiveState == .active || !NSApp.isActive else { return }
            isSettingsPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .cowchatShowWhatsNew)) { _ in
            guard controlActiveState == .key || controlActiveState == .active else { return }
            isWhatsNewPresented = true
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .cowchatDebugOpen)) { note in
            if note.object as? String == "whatsNew" { isWhatsNewPresented = true }
        }
        #endif
        .sheet(isPresented: $isWhatsNewPresented) { WhatsNewView() }
        .sheet(item: $store.roomBeingRenamed) { room in
            RenameRoomView(room: room)
                .environmentObject(store)
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView(
                isPresented: $isSettingsPresented,
                onShowOnboarding: onShowOnboarding
            )
                .environmentObject(store)
        }
        .alert("Cowchat", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .overlay(alignment: .bottomTrailing) {
            if let room = store.roomReadyNotice {
                RoomReadyNotice(room: room)
                    .environmentObject(store)
                    .padding(18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.roomReadyNotice?.id)
    }

    // copy:
    /// The window's title: the page's, or the open room's.
    private var windowTitle: String {
        switch workspace.page {
        case .inbox: return "Inbox"
        case .team: return "Team"
        case .friends: return "Friends"
        case nil: return store.selectedRoom?.name ?? "Cowchat"
        }
    }
}

/// A toolbar button's label (navigation round 2, section 2): its 20 glyph in Icon/Secondary, centred in a 36 circle
/// that is clear at rest and takes a sidebar row's hover under the pointer, whose capsule is a circle at 36. It has no
/// pressed state, since a SwiftUI menu can't show one and the three buttons must look alike.
private struct ToolbarCircleLabel<Glyph: View>: View {
    let isHovering: Bool
    @ViewBuilder let glyph: () -> Glyph

    var body: some View {
        glyph()
            .foregroundStyle(SemanticColor.iconSecondary)
            .frame(width: 20, height: 20)
            .frame(width: 36, height: 36)
            .background(SidebarRowBackground(state: .init(isSelected: false, isHovering: isHovering)))
            .contentShape(Circle())
    }
}

/// A toolbar button's hover, taken on the button or the menu itself, as the sidebar's filter button and
/// `SheetMenuField` take theirs, so the three toolbar buttons take it the same way.
private struct ToolbarCircleHover<Control: View>: View {
    @ViewBuilder let control: (_ isHovering: Bool) -> Control
    @State private var isHovering = false

    var body: some View {
        control(isHovering)
            .onHover { isHovering = $0 }
    }
}

private struct RoomReadyNotice: View {
    @EnvironmentObject private var store: ChatStore
    let room: Room

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(room.name) is ready")
                    .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                Text("You can now begin chatting with your collaborator.")
                    .gallopText(.caption, color: SemanticColor.textTertiary)
            }
            Button {
                Task { await store.openRoomReadyNotice() }
            } label: {
                // Chrome inside the label: the whole capsule is the hit area.
                Text("Open Room")
                    .gallopText(.bodySStrong, color: SemanticColor.buttonPrimaryTextDefault)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(SemanticColor.buttonPrimaryDefault, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .macAccessibleAction(label: "Open \(room.name)") {
                Task { await store.openRoomReadyNotice() }
            }
            Button {
                store.roomReadyNotice = nil
            } label: {
                GallopIconView(icon: .dismiss, fallbackSystemName: "xmark", size: 11)
                    .foregroundStyle(SemanticColor.iconTertiary)
            }
            .buttonStyle(.plain)
            .macAccessibleAction(label: "Dismiss room notice") {
                store.roomReadyNotice = nil
            }
        }
        .padding(14)
        .background {
            // Cowboy AppStatusBar glass recipe, kept at this notice's own
            // rounded-rectangle shape (it isn't a capsule) per the controller
            // amendment to Task 14 Step 2.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(SemanticColor.surfaceGlass500)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(SemanticColor.surfaceGlassBorderHighlight, lineWidth: 1)
                }
        }
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        .shadow(color: .black.opacity(0.04), radius: 0, y: 0.5)
    }
}

struct RoomAvatar: View {
    let name: String
    let size: CGFloat
    let accented: Bool
    /// Settings previews pin a style instead of following the stored one.
    var styleOverride: RoomIconStyle?
    @AppStorage(RoomIconStyle.storageKey) private var iconStyle = RoomIconStyle.fallback.rawValue

    var body: some View {
        let style = styleOverride ?? RoomIconStyle(rawValue: iconStyle) ?? .fallback
        Group {
            if style == .initials {
                lettered
            } else {
                // Procedural styles carry their own colour, so selection reads
                // as a ring rather than a fill that would erase the icon.
                RoomIconView(name: name, style: style, size: size)
                    .clipShape(Circle())
                    .overlay {
                        Circle().stroke(
                            accented
                                ? SemanticColor.buttonPrimaryDefault
                                : SemanticColor.borderDefault.opacity(0.8),
                            lineWidth: accented ? 2 : 0.5
                        )
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(name)
    }

    private var lettered: some View {
        Circle()
            .fill(accented ? SemanticColor.buttonPrimaryDefault : avatarFill)
            .overlay {
                Text(initials)
                    .font(.system(size: size * 0.31, weight: .bold, design: .rounded))
                    .foregroundStyle(
                        accented
                            ? SemanticColor.buttonPrimaryTextDefault
                            : SemanticColor.textSecondary
                    )
            }
            .overlay {
                Circle().stroke(SemanticColor.borderDefault.opacity(0.8), lineWidth: 0.5)
            }
    }

    private var avatarFill: Color {
        let values = [
            SemanticColor.buttonSecondaryDefault,
            SemanticColor.surface400,
            SemanticColor.surface600,
            SemanticColor.surfaceGlassOnDefault,
        ]
        return values[index]
    }

    private var index: Int {
        abs(name.unicodeScalars.reduce(0) { $0 + Int($1.value) }) % 4
    }

    private var initials: String {
        let words = name.split(separator: " ").prefix(2)
        let value = words.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "#" : value.uppercased()
    }
}

private struct CircleIconButton: View {
    let icon: GallopIcon?
    let fallbackSystemName: String
    let help: String
    var isEnabled = true
    let action: () -> Void
    @State private var isHovering = false

    init(
        icon: GallopIcon?,
        fallbackSystemName: String,
        help: String,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.icon = icon
        self.fallbackSystemName = fallbackSystemName
        self.help = help
        self.isEnabled = isEnabled
        self.action = action
    }

    /// Pre-Gallop call sites keep compiling unchanged.
    init(
        systemName: String,
        help: String,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.init(
            icon: nil,
            fallbackSystemName: systemName,
            help: help,
            isEnabled: isEnabled,
            action: action
        )
    }

    var body: some View {
        Button(action: action) {
            iconView
                .foregroundStyle(
                    isEnabled
                        ? SemanticColor.buttonSecondaryIconDefault
                        : SemanticColor.iconSubtle
                )
                .frame(width: 32, height: 32)
                .background(Circle().fill(backgroundFill))
                .overlay {
                    Circle().stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(help)
        .onHover { isHovering = $0 }
        .macAccessibleAction(label: help, isEnabled: isEnabled, action: action)
    }

    private var backgroundFill: Color {
        isHovering ? SemanticColor.buttonGhostHover : .clear
    }

    @ViewBuilder
    private var iconView: some View {
        if let icon {
            GallopIconView(icon: icon, fallbackSystemName: fallbackSystemName, size: 15)
        } else {
            Label(help, systemImage: fallbackSystemName)
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
        }
    }
}

/// What the window's main area draws: a page chosen from the sidebar, the selected room's chat, or the empty state.
/// The lobby is an ordinary room and opens as a chat (Patrick removed the Lobby page, 2 November).
enum MainArea: Equatable {
    case page(WorkspaceStore.Page)
    case chat(Room)
    case empty

    static func content(page: WorkspaceStore.Page?, selectedRoom: Room?) -> MainArea {
        if let page { return .page(page) }
        if let selectedRoom { return .chat(selectedRoom) }
        return .empty
    }
}

private struct EmptyChatView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var workspace: WorkspaceStore

    var body: some View {
        Group {
            if store.rooms.isEmpty, case .failed = store.connectionStatus {
                connectionFailedState
            } else {
                // The quiet room's icon and title with no line under them (Patrick removed the Lobby page and its
                // welcome, 2 November). With no rooms, New room sits under the title.
                VStack(spacing: 10) {
                    GallopIconView(icon: .message, fallbackSystemName: "bubble.left", size: 24)
                        .foregroundStyle(SemanticColor.iconTertiary)
                    // copy:
                    Text(store.rooms.isEmpty ? "No rooms yet" : "No room open")
                        .gallopText(.h5, color: SemanticColor.textPrimary)

                    if store.rooms.isEmpty {
                        // copy:
                        Button("New room") { workspace.presentNewRoom() }
                            .buttonStyle(CowchatPillButtonStyle(prominent: true))
                            .keyboardShortcut(.defaultAction)
                            .padding(.top, 6)
                            .macAccessibleAction(label: "Create room") { workspace.presentNewRoom() }
                    }
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(SemanticColor.surface500)
    }

    private var connectionFailedState: some View {
        VStack(spacing: 18) {
            GallopIconView(icon: .retry, fallbackSystemName: "wifi.slash", size: 24)
                .foregroundStyle(SemanticColor.iconTertiary)
            Text("Can't reach the local server")
                .gallopText(.h5, color: SemanticColor.textPrimary)
            Text(store.connectionStatus.failureMessage ?? "Connection failed")
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .multilineTextAlignment(.center)

            Button {
                store.reconnect()
            } label: {
                Text("Reconnect")
                    .gallopText(.bodyMStrong, color: SemanticColor.buttonPrimaryTextDefault)
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(SemanticColor.buttonPrimaryDefault, in: Capsule())
            }
            .buttonStyle(.plain)
            .macAccessibleAction(label: "Reconnect", action: store.reconnect)

            ConnectTroubleshootingView()
                .frame(maxWidth: 420)
                .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RenameRoomView: View {
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    let room: Room
    @State private var name: String
    @State private var isRenaming = false

    init(room: Room) {
        self.room = room
        _name = State(initialValue: room.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Rename room")
                        .gallopText(.h4, color: SemanticColor.textPrimary)
                    Text("The new name is shared with everyone who can see this room.")
                        .gallopText(.bodyM, color: SemanticColor.textTertiary)
                }
                Spacer()
                CircleIconButton(icon: .dismiss, fallbackSystemName: "xmark", help: "Close", action: cancel)
            }

            CapsuleField(placeholder: "Room name", text: $name, onSubmit: renameRoom)

            if let validationMessage {
                Text(validationMessage)
                    .gallopText(.caption, color: SemanticColor.textError)
            }

            Spacer()

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain)
                    .gallopText(.bodyMStrong, color: SemanticColor.textSecondary)
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(SemanticColor.buttonSecondaryDefault, in: Capsule())
                    .macAccessibleAction(label: "Cancel", action: cancel)

                Button(isRenaming ? "Renaming…" : "Rename", action: renameRoom)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.plain)
                    .gallopText(
                        .bodyMStrong,
                        color: canRename ? SemanticColor.buttonPrimaryTextDefault : SemanticColor.textDisabled
                    )
                    .padding(.horizontal, 18)
                    .frame(height: 38)
                    .background(
                        canRename ? SemanticColor.buttonPrimaryDefault : SemanticColor.buttonSecondaryDefault,
                        in: Capsule()
                    )
                    .disabled(!canRename)
                    .macAccessibleAction(
                        label: "Rename room",
                        isEnabled: canRename,
                        action: renameRoom
                    )
            }
        }
        .padding(26)
        .frame(width: 480, height: 260)
        .background(SemanticColor.surface600)
        .interactiveDismissDisabled(isRenaming)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canRename: Bool {
        validationMessage == nil
            && trimmedName != room.name
            && !isRenaming
            && store.connectionStatus.isConnected
    }

    private var validationMessage: String? {
        if trimmedName.isEmpty { return "Enter a room name." }
        if trimmedName.unicodeScalars.count > 100 {
            return "Room names can contain at most 100 characters."
        }
        if trimmedName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return "Room names cannot contain control characters."
        }
        return nil
    }

    private func renameRoom() {
        guard canRename else { return }
        isRenaming = true
        Task {
            if await store.rename(room, to: trimmedName) { dismiss() }
            isRenaming = false
        }
    }

    private func cancel() {
        guard !isRenaming else { return }
        store.roomBeingRenamed = nil
        dismiss()
    }
}
