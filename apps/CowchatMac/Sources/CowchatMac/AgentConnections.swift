import SwiftUI
import CowchatKit

/// Where Cowchat's hook into one of the person's coding agents stands. An agent this Mac doesn't have is installed
/// first. Codex is connected only while it trusts Cowchat's hooks, which Connect approves in Codex itself.
enum AgentHookState: Equatable {
    case notInstalled, notConnected, connecting, connected
}

extension LiveSession.Harness {
    /// The command that starts the agent in a terminal, which is also its executable's name.
    var command: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }

    /// Where a person gets the agent when this Mac doesn't have it. Chad confirms these with task 13.
    var installPage: URL {
        switch self {
        case .claudeCode: return URL(string: "https://claude.com/product/claude-code")!
        case .codex: return URL(string: "https://developers.openai.com/codex")!
        }
    }
}

/// Installs Cowchat's hooks into the person's coding agents and says where each stands: the Claude Code plugin, and
/// Codex's session hooks, which Connect also approves in Codex. First run and Settings go through it and nothing else.
/// The real app fills it from task 13 of `docs/plans/cowchat-server-for-chad.md`, with the plugin and hooks of tasks 6
/// and 7.
@MainActor
protocol AgentHookInstaller: AnyObject {
    /// Where the agent's hook stands now.
    func state(of harness: LiveSession.Harness) async -> AgentHookState
    /// Installs the agent's hook and returns where it stands afterwards.
    func connect(_ harness: LiveSession.Harness) async throws -> AgentHookState
}

/// Stands in until task 13 lands: nothing is connected, and Connect says so.
@MainActor
final class UnavailableAgentHookInstaller: AgentHookInstaller {
    func state(of harness: LiveSession.Harness) async -> AgentHookState { .notConnected }

    func connect(_ harness: LiveSession.Harness) async throws -> AgentHookState {
        // copy:
        throw CowchatConnectionError.transport("This version of Cowchat can't connect \(harness.appName) yet.")
    }
}

/// The person's agents as first run and Settings show them: each one's state, kept from the installer, and Connect.
@MainActor
final class AgentConnections: ObservableObject {
    static let harnesses: [LiveSession.Harness] = [.claudeCode, .codex]

    @Published private(set) var states: [LiveSession.Harness: AgentHookState] = [:]
    @Published private(set) var errorMessage: String?
    /// Set when the app is made; the prototype puts its own in.
    var installer: any AgentHookInstaller
    /// Called after Connect installs an agent's hooks, to give them the account's key. It throws what went wrong.
    var onConnected: (() async throws -> Void)?

    init(installer: (any AgentHookInstaller)? = nil) {
        self.installer = installer ?? SystemAgentHookInstaller()
    }

    func state(of harness: LiveSession.Harness) -> AgentHookState { states[harness] ?? .notConnected }

    /// Whether an agent is connected, so first run can go on to wait for its first session.
    var hasConnected: Bool { Self.harnesses.contains { state(of: $0) == .connected } }

    /// Reads every agent's state from the installer again.
    func refresh() async {
        for harness in Self.harnesses where state(of: harness) != .connecting {
            let state = await installer.state(of: harness)
            if self.state(of: harness) != .connecting { states[harness] = state }
        }
    }

    /// Connects one agent, as its row's Connect does.
    func connect(_ harness: LiveSession.Harness) async {
        guard state(of: harness) == .notConnected else { return }
        states[harness] = .connecting
        errorMessage = nil
        do {
            states[harness] = try await installer.connect(harness)
        } catch {
            states[harness] = .notConnected
            errorMessage = error.localizedDescription
            return
        }
        do { try await onConnected?() } catch {
            // copy:
            errorMessage = "\(harness.appName) is connected, but its sessions have no Cowchat key yet. \(error.localizedDescription)"
        }
    }
}

/// Claude Code and Codex, each on a 60 row with its 24 mark and name, and at the row's end either where it stands or
/// the button that moves it on: Install, Connect, a spinner while it connects, or a tick and Connected. A hairline sits
/// between rows. First run puts the list in its card and Settings in its own.
struct AgentHookList: View {
    @ObservedObject var connections: AgentConnections

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(AgentConnections.harnesses.enumerated()), id: \.element) { index, harness in
                if index > 0 { AgentHookSeparator() }
                AgentHookRow(harness: harness, state: connections.state(of: harness)) {
                    Task { await connections.connect(harness) }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// The hairline between the agents' rows, in Surface/Glass/Border/Shadow.
struct AgentHookSeparator: View {
    var body: some View {
        Rectangle().fill(SemanticColor.surfaceGlassBorderShadow).frame(height: 1)
    }
}

/// Connect's error, under Settings' agents. First run puts it above the button under its card.
struct AgentHookError: View {
    @ObservedObject var connections: AgentConnections

    var body: some View {
        if let error = connections.errorMessage {
            Text(error)
                .gallopText(.bodyS, color: SemanticColor.textError)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A done mark at 16 in Notification/Success/Icon/Primary. Gallop's set here has no tick, so the system's is drawn.
struct SuccessTick: View {
    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .bold))
            .frame(width: 16, height: 16)
            .foregroundStyle(SemanticColor.notificationSuccessIconPrimary)
            .accessibilityHidden(true)
    }
}

/// One agent's row: 12 above and below a 36 line holding the mark, 12, the name in Body M, and the row's end, which
/// holds words or a button, not both. Until Codex is connected, a meta line under its name says what Connect does
/// there, since it does more than install hooks.
private struct AgentHookRow: View {
    let harness: LiveSession.Harness
    let state: AgentHookState
    let connect: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HarnessMark(harness: harness, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(harness.appName).gallopText(.bodyM, color: SemanticColor.textPrimary).lineLimit(1)
                if let meta {
                    Text(meta).gallopText(.bodyS, color: SemanticColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            end
        }
        .frame(minHeight: 36)
        .padding(.vertical, 12)
    }

    /// What Connect does in Codex, while it hasn't, in one line: it approves Cowchat's hooks there and starts Codex's
    /// background service, whose copy of Codex takes about 400 MB of disk (411 MB with Codex 0.174).
    private var meta: String? {
        guard harness == .codex, state == .notConnected || state == .connecting else { return nil }
        // copy:
        return "Approves Cowchat's hooks and starts a 400 MB service"
    }

    @ViewBuilder private var end: some View {
        switch state {
        case .notInstalled:
            // copy:
            Button("Install") { NSWorkspace.shared.open(harness.installPage) }
                .buttonStyle(CowchatPillButtonStyle())
                .fixedSize()
                .macAccessibleAction(label: "Install \(harness.appName)") { NSWorkspace.shared.open(harness.installPage) }
        case .notConnected:
            // copy:
            Button("Connect", action: connect)
                .buttonStyle(CowchatPillButtonStyle(prominent: true))
                .fixedSize()
                .macAccessibleAction(label: "Connect \(harness.appName)", action: connect)
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).frame(width: 16, height: 16)
                // copy:
                Text("Connecting").gallopText(.bodyS, color: SemanticColor.textTertiary)
            }
        case .connected:
            HStack(spacing: 6) {
                SuccessTick()
                // copy:
                Text("Connected").gallopText(.bodyS, color: SemanticColor.textSecondary)
            }
        }
    }
}
