import AppKit
import SwiftUI
import CowchatKit

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Settings' pages, in the list's order. Account shows only while an account is signed in.
enum SettingsPage: CaseIterable {
    case account
    case connection
    case agents
    case theme
    case notifications
    case updates

    static func pages(signedIn: Bool) -> [SettingsPage] {
        allCases.filter { signedIn || $0 != .account }
    }

    // copy:
    var title: String {
        switch self {
        case .account: return "Account"
        case .connection: return "Connection"
        case .agents: return "Agents"
        case .theme: return "Theme"
        case .notifications: return "Notifications"
        case .updates: return "Updates"
        }
    }

    /// The page's mark in the list where Gallop's set has an outline glyph for it. Notifications draws the SF bell,
    /// since Gallop's bell is filled and would stand out among the list's outline marks.
    var icon: GallopIcon? {
        switch self {
        case .connection: return .network
        case .updates: return .cloudDownload
        case .account, .agents, .theme, .notifications: return nil
        }
    }

    /// The page's mark in the list as an SF Symbol, drawn where `icon` is nil and as its fallback.
    var systemImage: String {
        switch self {
        case .account: return "person.crop.circle"
        case .connection: return "network"
        case .agents: return "terminal"
        case .theme: return "circle.lefthalf.filled"
        case .notifications: return "bell"
        case .updates: return "arrow.down.circle"
        }
    }

    #if DEBUG
    /// The page `-debugScreen settings:<page>` asks for (`DebugScreens`).
    static var debugRequested: SettingsPage? {
        switch DebugScreens.settingsPageName {
        case "account": return .account
        case "connection": return .connection
        case "agents": return .agents
        case "theme": return .theme
        case "updates": return .updates
        case "notifications": return .notifications
        default: return nil
        }
    }
    #endif
}

enum ThemePreview {
    /// Freezes an adaptive token to a concrete color under the forced
    /// appearance. NSColor(token) alone stays dynamic — converting to a
    /// concrete color space inside the forced block is what snapshots it.
    static func color(_ token: Color, dark: Bool) -> Color {
        var resolved = token
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            if let concrete = NSColor(token).usingColorSpace(.sRGB) {
                resolved = Color(nsColor: concrete)
            }
        }
        return resolved
    }
}

/// Settings, a sheet from the app menu on ⌘, (Mac redesign plan, D5): the list of pages on Surface/400, and the page
/// with its title in Heading 4 and nothing under it, its cards and rows drawn as the Account and Agents pages draw
/// theirs, and Done at the bottom right.
struct SettingsView: View {
    @EnvironmentObject private var softwareUpdater: SoftwareUpdater
    @EnvironmentObject private var workspace: WorkspaceStore
    @Binding var isPresented: Bool
    @AppStorage("CowchatMac.appearance") private var appearance = AppAppearance.system.rawValue
    /// The page chosen in the list, or nil for the first: Account while an account is signed in, else Connection.
    @State private var chosenPage: SettingsPage?
    @State private var cloudURL = ""
    @State private var cloudAPIKey = ""
    @State private var isConnectingGlobal = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // copy:
                Text("Settings")
                    .gallopText(.caption, color: SemanticColor.textTertiary)
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                ForEach(SettingsPage.pages(signedIn: isSignedIn), id: \.self) { page in
                    settingsNavigationRow(page)
                }
                Spacer()
            }
            .frame(width: 230)
            .background(SemanticColor.surface400)

            Rectangle().fill(SemanticColor.borderDefault).frame(width: 1)

            VStack(alignment: .leading, spacing: 24) {
                Text(selectedPage.title)
                    .gallopText(.h4, color: SemanticColor.textPrimary)
                ScrollView {
                    page
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 0) {
                    // The Account page's acts on the whole sign-in stay in sight however many sign-ins it lists.
                    if selectedPage == .account {
                        AccountSettingsActions(social: workspace.social, signOut: signOut)
                    }
                    Spacer(minLength: 0)
                    SheetDoneButton(prominent: false) { isPresented = false }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SemanticColor.surface600)
        }
        .frame(width: 780, height: 580)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(SemanticColor.borderDefault, lineWidth: 1)
        }
        .background(NoInitialFocus())
        .onAppear(perform: loadCloudConfiguration)
        #if DEBUG
        .onAppear { if let page = SettingsPage.debugRequested { chosenPage = page } }
        #endif
    }

    @ViewBuilder private var page: some View {
        switch selectedPage {
        case .account:
            AccountSettings(social: workspace.social)
        case .connection: connectionSettings
        case .agents: agentSettings
        case .theme: themeSettings
        case .notifications: SocialNotificationSettings(notifications: workspace.notifications)
        case .updates: updateSettings
        }
    }

    private func signOut() {
        isPresented = false
        Task { await workspace.signOut() }
    }

    private var isSignedIn: Bool { workspace.social.phase == .signedIn }

    private var selectedPage: SettingsPage {
        let page = chosenPage ?? (isSignedIn ? .account : .connection)
        return page == .account && !isSignedIn ? .connection : page
    }

    // MARK: Connection

    /// One card with a row per connection, each ending in its state, then the API key server's two fields with Connect,
    /// and Disconnect while it is on.
    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(spacing: 0) {
                // copy:
                SettingsRow(title: "This Mac") {
                    PlaceMark(thisMac: true)
                } end: {
                    ConnectionState(store: workspace.local)
                }
                AgentHookSeparator()
                // copy:
                SettingsRow(title: "Account") {
                    PlaceMark(thisMac: false)
                } end: {
                    if let account = workspace.accountGlobal {
                        ConnectionState(store: account)
                    } else {
                        // copy:
                        SettingsStateText(text: "Signed out")
                    }
                }
                AgentHookSeparator()
                // copy:
                SettingsRow(title: "API key") {
                    PlaceMark(thisMac: false)
                } end: {
                    if let global = workspace.global {
                        ConnectionState(store: global)
                    } else {
                        // copy:
                        SettingsStateText(text: "Off")
                    }
                }
            }
            .gallopCard(cornerRadius: 14)

            VStack(alignment: .leading, spacing: 4) {
                // copy:
                SettingsListHead(title: "API key server")
                VStack(alignment: .leading, spacing: 12) {
                    CapsuleField(placeholder: ConnectionProfile.defaultGlobalURLString, text: $cloudURL,
                                 onSubmit: saveCloudConfiguration)
                    // copy:
                    CapsuleField(placeholder: "API key", text: $cloudAPIKey, isSecure: true,
                                 onSubmit: saveCloudConfiguration)
                    GlobalServerNotice(store: workspace.global ?? workspace.local, hasGlobal: workspace.global != nil)
                    if switchNeedsSignOut {
                        // copy:
                        Text("Your account is on another server. Connecting here signs you out of it first.")
                            .gallopText(.caption, color: SemanticColor.textSecondary)
                    }
                    HStack(spacing: 10) {
                        Button(action: saveCloudConfiguration) {
                            HStack(spacing: 6) {
                                if isConnectingGlobal {
                                    GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault)
                                        .frame(width: 16, height: 16)
                                }
                                // copy:
                                Text(switchNeedsSignOut ? "Sign out and connect" : "Connect")
                            }
                        }
                        .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: isConnectingGlobal))
                        .disabled(!canSaveCloudConfiguration)
                        .macAccessibleAction(label: switchNeedsSignOut ? "Sign out and connect" : "Connect",
                                             isEnabled: canSaveCloudConfiguration, action: saveCloudConfiguration)
                        if workspace.isGlobalEnabled {
                            // copy:
                            Button("Disconnect") { workspace.disableGlobalRooms() }
                                .buttonStyle(CowchatPillButtonStyle())
                                .disabled(isConnectingGlobal)
                                .macAccessibleAction(label: "Disconnect", isEnabled: !isConnectingGlobal) {
                                    workspace.disableGlobalRooms()
                                }
                        }
                    }
                }
            }
        }
    }

    private var canSaveCloudConfiguration: Bool {
        !cloudURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isConnectingGlobal
    }

    private var switchNeedsSignOut: Bool { workspace.switchNeedsSignOut(url: cloudURL) }

    private func loadCloudConfiguration() {
        let configured = workspace.configuredGlobalValues()
        cloudURL = configured.url
        cloudAPIKey = configured.apiKey
    }

    private func saveCloudConfiguration() {
        guard canSaveCloudConfiguration else { return }
        isConnectingGlobal = true
        Task {
            if switchNeedsSignOut { await workspace.signOut() }
            if await workspace.connectToGlobal(url: cloudURL, apiKey: cloudAPIKey) {
                loadCloudConfiguration()
            }
            isConnectingGlobal = false
        }
    }

    // MARK: Agents

    /// Claude Code and Codex with where each stands, and Connect on one that isn't connected, for a person who
    /// skipped them in first run. A signed-in account's bots follow in a list of their own, then the switch that shows
    /// the person's live sessions on Team.
    private var agentSettings: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                AgentHookList(connections: workspace.agentConnections).gallopCard(cornerRadius: 14)
                AgentHookError(connections: workspace.agentConnections)
            }
            if isSignedIn {
                BotSettings(social: workspace.social)
            }
            if workspace.accountGlobal != nil {
                TeamSharingSettings(team: workspace.team, social: workspace.social)
            }
        }
        .task { await workspace.agentConnections.refresh() }
    }

    // MARK: Theme

    /// System, Light and Dark as tick rows in one card.
    private var themeSettings: some View {
        VStack(spacing: 0) {
            ForEach(Array(AppAppearance.allCases.enumerated()), id: \.element) { index, option in
                if index > 0 { AgentHookSeparator() }
                SettingsTickRow(title: option.label, isChosen: (AppAppearance(rawValue: appearance) ?? .system) == option) {
                    appearance = option.rawValue
                }
            }
        }
        .gallopCard(cornerRadius: 14)
    }

    // MARK: Updates

    /// The version with Check, then the two switches, in one card.
    private var updateSettings: some View {
        VStack(spacing: 0) {
            SettingsRow(title: Self.versionTitle) {
                // copy:
                Button("Check") { softwareUpdater.checkForUpdates() }
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(!softwareUpdater.canCheckForUpdates)
                    .macAccessibleAction(label: "Check for updates", isEnabled: softwareUpdater.canCheckForUpdates) {
                        softwareUpdater.checkForUpdates()
                    }
            }
            AgentHookSeparator()
            // copy:
            SettingsSwitchRow(title: "Check for updates automatically", isOn: Binding(
                get: { softwareUpdater.automaticallyChecksForUpdates },
                set: { softwareUpdater.setAutomaticallyChecksForUpdates($0) }
            ), isEnabled: softwareUpdater.isAvailable)
            AgentHookSeparator()
            // copy:
            SettingsSwitchRow(title: "Download and install automatically", isOn: Binding(
                get: { softwareUpdater.automaticallyDownloadsUpdates },
                set: { softwareUpdater.setAutomaticallyDownloadsUpdates($0) }
            ), isEnabled: softwareUpdater.isAvailable && softwareUpdater.automaticallyChecksForUpdates)
        }
        .gallopCard(cornerRadius: 14)
    }

    // copy:
    /// "Cowchat 0.9.16", or "Cowchat" in a build without a version.
    static var versionTitle: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return version.isEmpty ? "Cowchat" : "Cowchat \(version)"
    }

    // MARK: The list

    private func settingsNavigationRow(_ page: SettingsPage) -> some View {
        Button { chosenPage = page } label: {
            HStack(spacing: 9) {
                Group {
                    if let icon = page.icon {
                        GallopIconView(icon: icon, fallbackSystemName: page.systemImage, size: 16)
                    } else {
                        Image(systemName: page.systemImage)
                            .font(.system(size: 13, weight: .medium))
                    }
                }
                .frame(width: 16)
                Text(page.title)
                    .gallopText(.bodyM)
                    .lineLimit(1)
                Spacer()
            }
            .foregroundStyle(
                selectedPage == page
                    ? SemanticColor.textPrimary
                    : SemanticColor.textSecondary
            )
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                selectedPage == page ? SemanticColor.surfaceGlassOnDefault : Color.clear,
                in: RoundedRectangle(cornerRadius: 10)
            )
            // Unselected rows have a clear background, which plain buttons
            // exclude from hit-testing — without this only the ink is tappable.
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 8)
        }
        .buttonStyle(.plain)
        .macAccessibleAction(label: page.title, value: selectedPage == page ? "selected" : nil) { chosenPage = page }
    }
}

/// Leaves Settings with nothing focused as it opens, so the Account page's name isn't selected in its field (Mac
/// redesign plan, D8). AppKit puts the first field in focus when the sheet's window is ordered in, whether or not the
/// window is key, as it is when the app is in the background. From the moment the sheet is in its window this watches
/// the window's first responder, takes the first field to get focus out of focus, once, and stops watching, so a field
/// the person clicks keeps its focus.
struct NoInitialFocus: NSViewRepresentable {
    final class Clearer: NSView {
        private var watch: NSKeyValueObservation?
        private var hasCleared = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            watch = nil
            guard let window, !hasCleared, !clearField(in: window) else { return }
            watch = window.observe(\.firstResponder) { [weak self] window, _ in
                // KVO calls back from inside makeFirstResponder, so the clear waits for it to return.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { _ = self?.clearField(in: window) }
                }
            }
        }

        /// Takes a field out of focus the first time one has it, and again once SwiftUI has finished opening the
        /// window. False while no field has focus.
        private func clearField(in window: NSWindow) -> Bool {
            guard !hasCleared, window.firstResponder is NSText else { return false }
            hasCleared = true
            watch = nil
            window.makeFirstResponder(nil)
            DispatchQueue.main.async {
                if window.firstResponder is NSText { window.makeFirstResponder(nil) }
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Clearer { Clearer() }
    func updateNSView(_ nsView: Clearer, context: Context) {}
}

/// One row of a Settings card, drawn as the Account and Agents pages' rows are: 12 above and below a 36 line holding an
/// optional 24 mark, 12, the title in Body M, and the row's end, a state, a switch, a tick or a button.
struct SettingsRow<Mark: View, End: View>: View {
    let title: String
    @ViewBuilder let mark: () -> Mark
    @ViewBuilder let end: () -> End
    private var hasMark = true
    private var isTitleDimmed = false
    private var titleAction: (() -> Void)?

    init(title: String, @ViewBuilder mark: @escaping () -> Mark, @ViewBuilder end: @escaping () -> End) {
        self.title = title
        self.mark = mark
        self.end = end
    }

    var body: some View {
        HStack(spacing: 12) {
            if hasMark {
                mark().frame(width: 24, height: 24)
            }
            titleText
            Spacer(minLength: 12)
            end()
        }
        .frame(height: 36)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var titleText: some View {
        let text = Text(title).gallopText(.bodyM, color: SemanticColor.textPrimary).lineLimit(1).truncationMode(.tail)
            .opacity(isTitleDimmed ? 0.45 : 1)
        if let titleAction {
            text.contentShape(Rectangle()).onTapGesture(perform: titleAction)
        } else {
            text
        }
    }

    /// The row with its title at 0.45, as a disabled row's, while its end draws its own disabled state.
    func dimmingTitle(_ dims: Bool) -> Self {
        var row = self
        row.isTitleDimmed = dims
        return row
    }

    /// The row with a click on its title doing `action`, as a click on a system toggle's label flips it.
    func titleClicked(_ action: @escaping () -> Void) -> Self {
        var row = self
        row.titleAction = action
        return row
    }
}

extension SettingsRow where Mark == EmptyView {
    /// A row with no mark, its title at the card's edge.
    init(title: String, @ViewBuilder end: @escaping () -> End) {
        self.init(title: title, mark: { EmptyView() }, end: end)
        hasMark = false
    }
}

/// A Settings row ending in Gallop's switch. A click on the title flips it, as a click on a system toggle's label does.
/// Disabled, its title dims, the switch draws Toggle/Disabled, and neither takes a click. The whole row is one
/// accessible switch, which flips it.
struct SettingsSwitchRow: View {
    let title: String
    @Binding var isOn: Bool
    var isEnabled = true

    var body: some View {
        SettingsRow(title: title) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(GallopSwitchStyle())
        }
        .dimmingTitle(!isEnabled)
        .titleClicked { if isEnabled { isOn.toggle() } }
        .disabled(!isEnabled)
        .macAccessibleSwitch(label: title, isOn: isOn, isEnabled: isEnabled) { isOn.toggle() }
    }
}

/// A Settings row that is a choice, ending in Gallop's 16 tick in Icon/Primary while chosen.
struct SettingsTickRow: View {
    let title: String
    let isChosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            SettingsRow(title: title) {
                if isChosen {
                    GallopIconView(icon: .checkmark, fallbackSystemName: "checkmark", size: 16)
                        .foregroundStyle(SemanticColor.iconPrimary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .macAccessibleAction(label: title, value: isChosen ? "chosen" : nil, action: choose)
    }
}

/// A row's state at its end, in Body S Text/Tertiary, as the Account page writes a sign-in's address.
struct SettingsStateText: View {
    let text: String
    var isError = false

    var body: some View {
        Text(text)
            .gallopText(.bodyS, color: isError ? SemanticColor.textError : SemanticColor.textTertiary)
            .lineLimit(1)
    }
}

/// A connection's state, "Connected", "Connecting…", "Offline" or "Connection failed".
private struct ConnectionState: View {
    @ObservedObject var store: ChatStore

    var body: some View {
        SettingsStateText(text: store.connectionStatus.label, isError: store.connectionStatus.failureMessage != nil)
    }
}

/// A connection's mark, as the sidebar's cells draw where a room lives: the laptop for this Mac, the network glyph
/// for a server, at 20 in Icon/Secondary.
private struct PlaceMark: View {
    let thisMac: Bool

    var body: some View {
        Group {
            if thisMac {
                Image(systemName: "laptopcomputer").font(.system(size: 15, weight: .medium))
            } else {
                GallopIconView(icon: .network, fallbackSystemName: "globe", size: 20)
            }
        }
        .foregroundStyle(SemanticColor.iconSecondary)
    }
}

/// The API key server's error under its fields, one Caption line in Text/Error: setup's problem, or the connection's
/// failure.
private struct GlobalServerNotice: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var store: ChatStore
    let hasGlobal: Bool

    var body: some View {
        if let message = workspace.globalSetupError ?? (hasGlobal ? store.connectionStatus.failureMessage : nil) {
            Text(message)
                .gallopText(.caption, color: SemanticColor.textError)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(message)
        }
    }
}
