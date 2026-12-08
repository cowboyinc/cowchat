import AppKit
import CowchatKit

/// The app each harness opens in, for a message's avatar and Open in chip, and the agent rows' Open buttons.
enum AgentAppResolver {
    struct ResolvedApp: Equatable {
        let displayName: String
        let bundleID: String
    }

    /// The app a harness opens in: Claude for a Claude Code session, Codex for a Codex one.
    static func resolvedApp(for harness: LiveSession.Harness) -> ResolvedApp {
        switch harness {
        case .claudeCode: return ResolvedApp(displayName: "Claude", bundleID: "com.anthropic.claudefordesktop")
        case .codex: return ResolvedApp(displayName: "Codex", bundleID: "com.openai.codex")
        }
    }

    /// A harness's app when it is installed on this Mac.
    @MainActor
    static func installedApp(for harness: LiveSession.Harness?) -> ResolvedApp? {
        guard let app = harness.map(resolvedApp(for:)), applicationURL(for: app) != nil else { return nil }
        return app
    }

    /// An app named in an agent's name. Settings' agent rows pass a harness's raw value; a room names a message's app
    /// from its harness instead, never from its sender's name.
    static func resolvedApp(forAgentNamed name: String) -> ResolvedApp? {
        let normalized = name.lowercased()
        if normalized.contains("claude") {
            return ResolvedApp(displayName: "Claude", bundleID: "com.anthropic.claudefordesktop")
        }
        if normalized.contains("codex") {
            return ResolvedApp(displayName: "Codex", bundleID: "com.openai.codex")
        }
        if normalized.contains("chatgpt") || normalized.contains("openai") {
            return ResolvedApp(displayName: "ChatGPT", bundleID: "com.openai.chat")
        }
        return nil
    }

    /// Finds an installed app by its bundle ID. Tests replace it, which forgets what earlier lookups found.
    @MainActor
    static var findApplication: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } {
        didSet { applicationURLCache = [:] }
    }

    /// `MessageFeedRow.body` asks for this once per row on every evaluation, so
    /// an uncached LaunchServices round trip lands on every message in the feed
    /// each pass. Memoized for the process lifetime: an app installed while
    /// Cowchat is running is picked up on the next launch.
    private static var applicationURLCache: [String: URL?] = [:]

    @MainActor
    static func applicationURL(for app: ResolvedApp) -> URL? {
        if let cached = applicationURLCache[app.bundleID] { return cached }
        let url = findApplication(app.bundleID)
        applicationURLCache[app.bundleID] = url
        return url
    }

    @MainActor
    static func open(_ app: ResolvedApp) {
        guard let url = applicationURL(for: app) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}
