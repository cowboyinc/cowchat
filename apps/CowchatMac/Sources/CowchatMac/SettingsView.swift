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

#if DEBUG
private extension SettingsPage {
    /// The page `-debugScreen settings:<page>` asks for (`DebugScreens`).
    static var debugRequested: SettingsPage? {
        switch DebugScreens.settingsPageName {
        case "account": return .account
        case "connection": return .connection
        case "agents": return .agents
        case "theme": return .theme
        case "roomIcons": return .roomIcons
        case "updates": return .updates
        case "notifications": return .notifications
        case "whatsNew": return .whatsNew
        default: return nil
        }
    }
}
#endif

private enum SettingsPage {
    case account
    case connection
    case agents
    case theme
    case roomIcons
    case updates
    case notifications
    case whatsNew

    var title: String {
        switch self {
        // copy:
        case .account: return "Account"
        case .connection: return "Connection"
        case .agents: return "Agents" // copy:
        case .theme: return "Theme"
        case .roomIcons: return "Room icons"
        case .updates: return "Updates"
        case .notifications: return "Notifications"
        case .whatsNew: return "What’s new"
        }
    }

    /// The line under the title. Account has none.
    var subtitle: String? {
        switch self {
        case .account: return nil
        case .connection: return "Choose where Cowchat stores and syncs your rooms."
        // copy:
        case .agents: return "Connect Claude Code and Codex to Cowchat."
        case .theme: return "Choose how Cowchat appears on this Mac."
        case .roomIcons: return "Every room gets the same icon on every Mac — it is drawn from the room name."
        case .updates: return "Keep Cowchat up to date."
        case .notifications: return "Choose what gets your attention on this Mac."
        case .whatsNew: return "The latest improvements to Cowchat."
        }
    }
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

struct SettingsView: View {
    @EnvironmentObject private var softwareUpdater: SoftwareUpdater
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var store: ChatStore
    @Binding var isPresented: Bool
    let onShowOnboarding: () -> Void
    @AppStorage("CowchatMac.appearance") private var appearance = AppAppearance.system.rawValue
    @AppStorage(RoomIconStyle.storageKey) private var roomIconStyle = RoomIconStyle.fallback.rawValue
    /// The page chosen in the list, or nil for the first: Account while an account is signed in, else Connection.
    @State private var chosenPage: SettingsPage?
    @State private var cloudURL = ""
    @State private var cloudAPIKey = ""
    @State private var isConnectingGlobal = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Preferences")
                    .gallopText(.caption, color: SemanticColor.textTertiary)
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                if isSignedIn {
                    // copy:
                    settingsNavigationRow(
                        "Account",
                        systemName: "person.crop.circle",
                        page: .account
                    )
                }
                settingsNavigationRow(
                    "Connection",
                    systemName: "network",
                    page: .connection
                )
                settingsNavigationRow(
                    "Agents",
                    systemName: "terminal",
                    page: .agents
                )
                settingsNavigationRow(
                    "Theme",
                    systemName: "circle.lefthalf.filled",
                    page: .theme
                )
                settingsNavigationRow(
                    "Room icons",
                    systemName: "circle.grid.2x2",
                    page: .roomIcons
                )
                settingsNavigationRow(
                    "Notifications",
                    systemName: "bell",
                    page: .notifications
                )
                settingsNavigationRow(
                    "Updates",
                    systemName: "arrow.down.circle",
                    page: .updates
                )
                settingsNavigationRow(
                    "What’s new",
                    systemName: "sparkles",
                    page: .whatsNew
                )
                Spacer()
            }
            .frame(width: 230)
            .background(SemanticColor.surface400)

            Rectangle().fill(SemanticColor.borderDefault).frame(width: 1)

            VStack(alignment: .leading, spacing: 24) {
                settingsHeader

                switch selectedPage {
                case .account:
                    ScrollView {
                        AccountSettings(social: workspace.social) {
                            isPresented = false
                            Task { await workspace.signOut() }
                        }
                    }
                case .connection:
                    ScrollView {
                        connectionSettings
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .agents:
                    agentSettings
                case .theme:
                    themeSettings
                case .roomIcons:
                    roomIconSettings
                case .updates:
                    updateSettings
                case .notifications:
                    SocialNotificationSettings(notifications: workspace.notifications)
                case .whatsNew:
                    ScrollView { WhatsNewContent() }
                }

                Spacer()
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
        .onAppear(perform: loadCloudConfiguration)
        #if DEBUG
        .onAppear { if let page = SettingsPage.debugRequested { chosenPage = page } }
        #endif
    }

    private var updateSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Cowchat \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .gallopText(.bodyMStrong)
            Toggle("Automatically check for updates", isOn: Binding(
                get: { softwareUpdater.automaticallyChecksForUpdates },
                set: { softwareUpdater.setAutomaticallyChecksForUpdates($0) }
            ))
            .disabled(!softwareUpdater.isAvailable)
            Toggle("Download and install updates automatically", isOn: Binding(
                get: { softwareUpdater.automaticallyDownloadsUpdates },
                set: { softwareUpdater.setAutomaticallyDownloadsUpdates($0) }
            ))
            .disabled(!softwareUpdater.isAvailable || !softwareUpdater.automaticallyChecksForUpdates)
            Text("Updates include the app and its bundled server. Cowchat waits until you quit or choose to relaunch before installing.")
                .gallopText(.bodyS, color: SemanticColor.textSecondary)
            Button("Check for Updates…") { softwareUpdater.checkForUpdates() }
                .buttonStyle(CowchatPillButtonStyle(prominent: true))
                .disabled(!softwareUpdater.canCheckForUpdates)
            if !softwareUpdater.isAvailable {
                Text("Automatic updates are available in installed release builds.")
                    .gallopText(.caption, color: SemanticColor.textTertiary)
            }
            Text("Standalone command-line tools and separately running servers update through Homebrew or your package manager.")
                .gallopText(.caption, color: SemanticColor.textTertiary)
        }
    }

    private var isSignedIn: Bool { workspace.social.phase == .signedIn }

    private var selectedPage: SettingsPage {
        let page = chosenPage ?? (isSignedIn ? .account : .connection)
        return page == .account && !isSignedIn ? .connection : page
    }

    private var settingsHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(selectedPage.title)
                    .gallopText(.h4, color: SemanticColor.textPrimary)
                if let subtitle = selectedPage.subtitle {
                    Text(subtitle)
                        .gallopText(.bodyM, color: SemanticColor.textTertiary)
                }
            }
            Spacer()
            Button("Close") { isPresented = false }
                .buttonStyle(.plain)
                .gallopText(.bodySStrong, color: SemanticColor.buttonSecondaryTextDefault)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(SemanticColor.buttonSecondaryDefault, in: Capsule())
                .overlay {
                    Capsule().stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                }
                .macAccessibleAction(label: "Close settings") { isPresented = false }
        }
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Local server")
                        .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                    Spacer()
                    ServerStatusBadge(store: workspace.local)
                }
                Text("Always on. Cowchat starts its bundled server when needed, and your room database stays on this Mac.")
                    .gallopText(.bodyM, color: SemanticColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .background(SemanticColor.surface500, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(SemanticColor.borderDefault, lineWidth: 1)
            }

            if let accountGlobal = workspace.accountGlobal {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Global rooms · account").gallopText(.bodyMStrong)
                        Spacer()
                        ServerStatusBadge(store: accountGlobal)
                    }
                    Text("Your sessions' rooms and rooms shared with friends. Only invited people and approved agents can join.")
                        .gallopText(.bodyM, color: SemanticColor.textTertiary)
                }.gallopCard(cornerRadius: 14)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Global rooms · API key")
                        .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                    Spacer()
                    if let global = workspace.global {
                        ServerStatusBadge(store: global)
                    }
                }
                Text("Find global rooms you can access, such as cowboy-junction, from the sidebar. Manage this connection's server and API key here.")
                    .gallopText(.bodyM, color: SemanticColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(ConnectionProfile.defaultGlobalURLString, text: $cloudURL)
                    .textFieldStyle(.plain)
                    .gallopText(.bodyM, color: SemanticColor.textPrimary)
                    .padding(.horizontal, 13)
                    .frame(height: 40)
                    .background(SemanticColor.textfieldDefault, in: Capsule())
                    .overlay {
                        Capsule().stroke(SemanticColor.borderDefault, lineWidth: 1)
                    }
                SecureField("API key (optional — created automatically)", text: $cloudAPIKey)
                    .textFieldStyle(.plain)
                    .gallopText(.bodyM, color: SemanticColor.textPrimary)
                    .padding(.horizontal, 13)
                    .frame(height: 40)
                    .background(SemanticColor.textfieldDefault, in: Capsule())
                    .overlay {
                        Capsule().stroke(SemanticColor.borderDefault, lineWidth: 1)
                    }
                GlobalServerNotice(
                    store: workspace.global ?? workspace.local,
                    hasGlobal: workspace.global != nil
                )
                HStack(spacing: 10) {
                    Spacer()
                    if workspace.isGlobalEnabled {
                        Button("Disconnect community rooms") { workspace.disableGlobalRooms() }
                            .buttonStyle(.plain)
                            .gallopText(.bodyMStrong, color: SemanticColor.buttonSecondaryTextDefault)
                            .padding(.horizontal, 20)
                            .frame(height: 42)
                            .background(SemanticColor.buttonSecondaryDefault, in: Capsule())
                            .overlay {
                                Capsule().stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                            }
                            .fixedSize()
                            .macAccessibleAction(label: "Disconnect community rooms") {
                                workspace.disableGlobalRooms()
                            }
                    }
                    Button(connectButtonTitle, action: saveCloudConfiguration)
                        .buttonStyle(.plain)
                        .gallopText(.bodyMStrong, color: SemanticColor.buttonPrimaryTextDefault)
                        .padding(.horizontal, 20)
                        .frame(height: 42)
                        .background(SemanticColor.buttonPrimaryDefault, in: Capsule())
                        .disabled(!canSaveCloudConfiguration)
                        .opacity(canSaveCloudConfiguration ? 1 : 0.45)
                        .fixedSize()
                        .macAccessibleAction(
                            label: connectButtonTitle,
                            isEnabled: canSaveCloudConfiguration,
                            action: saveCloudConfiguration
                        )
                }
            }
            .padding(16)
            .background(SemanticColor.surface500, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(SemanticColor.borderDefault, lineWidth: 1)
            }
        }
    }


    /// Claude Code and Codex with where each stands, and Connect on one that isn't connected, for a person who
    /// skipped them in first run. A signed-in account's bots follow in a list of their own, then the switch that shows
    /// the person's live sessions on Team.
    private var agentSettings: some View {
        ScrollView {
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
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await workspace.agentConnections.refresh() }
    }

    private var themeSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            HStack(spacing: 12) {
                themePreview(title: "Light", dark: false)
                themePreview(title: "Dark", dark: true)
            }

            Button("Show onboarding again") {
                isPresented = false
                onShowOnboarding()
            }
            .buttonStyle(.plain)
            .gallopText(.bodyMStrong, color: SemanticColor.buttonSecondaryTextDefault)
            .padding(.horizontal, 16)
            .frame(height: 38)
            .background(SemanticColor.buttonSecondaryDefault, in: Capsule())
            .overlay {
                Capsule().stroke(SemanticColor.borderDefault, lineWidth: 0.5)
            }
            .macAccessibleAction(label: "Show onboarding again") {
                isPresented = false
                onShowOnboarding()
            }
        }
    }

    private var roomIconSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(RoomIconStyle.allCases) { style in
                    roomIconChoice(style)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func roomIconChoice(_ style: RoomIconStyle) -> some View {
        let selected = (RoomIconStyle(rawValue: roomIconStyle) ?? .fallback) == style
        return Button { roomIconStyle = style.rawValue } label: {
            HStack(spacing: 14) {
                roomIconSamples(style)
                VStack(alignment: .leading, spacing: 2) {
                    Text(style.label).gallopText(.bodyMStrong)
                    Text(style.blurb).gallopText(.caption)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(
                        selected ? SemanticColor.buttonPrimaryDefault : SemanticColor.iconSubtle
                    )
            }
            .foregroundStyle(SemanticColor.textSecondary)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: 74)
            .background(
                selected ? SemanticColor.surfaceGlassOnDefault : SemanticColor.surface500,
                in: RoundedRectangle(cornerRadius: 14)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(
                        selected ? SemanticColor.buttonPrimaryDefault : SemanticColor.borderDefault,
                        lineWidth: 1
                    )
            }
        }
        .buttonStyle(.plain)
        .macAccessibleAction(label: "Use \(style.label) room icons") {
            roomIconStyle = style.rawValue
        }
    }

    private func roomIconSamples(_ style: RoomIconStyle) -> some View {
        HStack(spacing: -8) {
            ForEach(iconSampleNames, id: \.self) { name in
                RoomAvatar(name: name, size: 44, accented: false, styleOverride: style)
                    .overlay {
                        Circle().stroke(SemanticColor.surface500, lineWidth: 2)
                    }
            }
        }
    }

    /// Previews use this Mac's own rooms so the choice is made against the
    /// names that will actually sit in the sidebar.
    private var iconSampleNames: [String] {
        let live = (workspace.local.rooms + (workspace.global?.rooms ?? []) + (workspace.accountGlobal?.rooms ?? []))
            .map(\.name).prefix(3)
        return live.isEmpty ? ["Lobby", "harness-signing", "canyon-deploy"] : Array(live)
    }

    private func settingsNavigationRow(
        _ title: String,
        systemName: String,
        page: SettingsPage
    ) -> some View {
        Button { chosenPage = page } label: {
            HStack(spacing: 9) {
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 16)
                Text(title)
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
        .macAccessibleAction(label: title, value: selectedPage == page ? "selected" : nil) { chosenPage = page }
    }

    private var canSaveCloudConfiguration: Bool {
        !cloudURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isConnectingGlobal
    }

    private var connectButtonTitle: String {
        if isConnectingGlobal { return "Connecting…" }
        return workspace.isGlobalEnabled ? "Save and reconnect" : "Connect"
    }

    private func loadCloudConfiguration() {
        let configured = workspace.configuredGlobalValues()
        cloudURL = configured.url
        cloudAPIKey = configured.apiKey
    }

    private func saveCloudConfiguration() {
        guard canSaveCloudConfiguration else { return }
        isConnectingGlobal = true
        Task {
            if await workspace.connectToGlobal(url: cloudURL, apiKey: cloudAPIKey) {
                loadCloudConfiguration()
            }
            isConnectingGlobal = false
        }
    }

    private func themePreview(title: String, dark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 9)
                .fill(ThemePreview.color(SemanticColor.surface500, dark: dark))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(ThemePreview.color(SemanticColor.surface700, dark: dark))
                        .frame(width: 42)
                        .padding(6)
                }
                .frame(height: 90)
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(SemanticColor.borderDefault, lineWidth: 1)
                }
            Text(title)
                .gallopText(.bodySStrong, color: SemanticColor.textSecondary)
        }
        .frame(maxWidth: 190)
    }
}

private struct ServerStatusBadge: View {
    @ObservedObject var store: ChatStore

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(store.connectionStatus.label)
                .gallopText(.caption, color: SemanticColor.textTertiary)
        }
    }

    private var statusColor: Color {
        switch store.connectionStatus {
        case .connected: return SemanticColor.success
        case .connecting: return SemanticColor.warning
        case .disconnected, .failed: return SemanticColor.textError
        }
    }
}

/// Inline warning in the Global settings card: setup problems from the
/// workspace, or the global store's own connection failure.
private struct GlobalServerNotice: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @ObservedObject var store: ChatStore
    let hasGlobal: Bool

    var body: some View {
        if let message = noticeMessage {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SemanticColor.warning)
                Text(message)
                    .gallopText(.bodyS, color: SemanticColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                SemanticColor.surfaceGlassOnDefault,
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(SemanticColor.borderDefault, lineWidth: 1)
            }
        }
    }

    private var noticeMessage: String? {
        workspace.globalSetupError
            ?? (hasGlobal ? store.connectionStatus.failureMessage : nil)
    }
}
