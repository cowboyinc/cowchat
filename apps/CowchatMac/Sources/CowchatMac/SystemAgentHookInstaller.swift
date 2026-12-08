import CryptoKit
import Foundation
import os
import Security
import CowchatKit

/// Connects the installed coding agents to the Cowchat hooks. Process arguments
/// are passed directly; neither a room credential nor user text enters a shell.
@MainActor
final class SystemAgentHookInstaller: AgentHookInstaller {
    private let home: URL
    private let systemSearchDirectories: [URL]
    /// The app's environment, which the helpers run with, and whose `CODEX_HOME` names the Codex home they use.
    private let environment: [String: String]
    /// How many seconds a run of `cowchat-codex` may take before it is killed and counts as failed.
    private let helperDeadline: TimeInterval

    init(home: URL = SystemAgentHookInstaller.defaultHome,
         systemSearchDirectories: [URL] = [URL(fileURLWithPath: "/opt/homebrew/bin"),
                                           URL(fileURLWithPath: "/usr/local/bin"),
                                           URL(fileURLWithPath: "/usr/bin")],
         environment: [String: String] = ProcessInfo.processInfo.environment,
         helperDeadline: TimeInterval = 30) {
        self.home = home
        self.environment = environment
        self.helperDeadline = helperDeadline
        #if DEBUG
        // Against servers on this Mac, Connect runs only the stand-in helpers in the test home.
        self.systemSearchDirectories = DebugLoopback.current == nil ? systemSearchDirectories : []
        #else
        self.systemSearchDirectories = systemSearchDirectories
        #endif
        try? configureAppCLI()
    }

    /// The person's home folder, or a debug build's test home while it runs against servers on this Mac.
    nonisolated static var defaultHome: URL {
        #if DEBUG
        if let home = DebugLoopback.current?.home { return home }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
    }

    func state(of harness: LiveSession.Harness) async -> AgentHookState {
        guard executable(for: harness) != nil else { return .notInstalled }
        switch harness {
        case .claudeCode:
            let manifest = home.appendingPathComponent(".claude/plugins/installed_plugins.json")
            guard let data = try? Data(contentsOf: manifest),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let plugins = root["plugins"] as? [String: Any],
                  plugins["cowchat@cowchat"] != nil else { return .notConnected }
            let settings = home.appendingPathComponent(".claude/settings.json")
            if let data = try? Data(contentsOf: settings),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let enabled = root["enabledPlugins"] as? [String: Bool],
               enabled["cowchat@cowchat"] == false { return .notConnected }
            return .connected
        case .codex:
            // Codex's own listing says whether it trusts Cowchat's hooks, which it may stop doing at any time, as when
            // a person's hook moves Cowchat's to another index. The record of what Connect trusted stands in only
            // while nothing answers at Codex's app-server socket (exit 2), never for an error Codex answered with.
            guard let bridge = executable(named: "cowchat-codex") else { return .notConnected }
            switch try? await exitStatus(bridge, ["trust", "--check"], deadline: helperDeadline) {
            case 0?: return .connected
            case 1?:
                // Codex answered that it doesn't trust them, so the record of an earlier Connect stands for nothing.
                try? FileManager.default.removeItem(at: trustRecord)
                return .notConnected
            case 2?: return recordedTrust() ? .connected : .notConnected
            default: return .notConnected
            }
        }
    }

    /// Install's five Codex events, which `cowchat-codex trust` records once Codex trusts each.
    nonisolated static let codexHookEvents: Set<String> = [
        "SessionStart", "UserPromptSubmit", "PermissionRequest", "Stop", "SessionEnd",
    ]

    private var trustRecord: URL { home.appendingPathComponent(".cowchat/codex-hook/trusted.json") }
    /// The script every one of Cowchat's Codex hooks runs, which `cowchat-codex install` writes.
    private var hookScript: URL { home.appendingPathComponent(".cowchat/codex-hook/session.py") }

    /// The Codex home the helpers use: `CODEX_HOME` in the environment they run with, or `~/.codex`.
    nonisolated static func codexHome(home: URL, environment: [String: String]) -> URL {
        let environment = childEnvironment(environment) ?? environment
        guard let directory = environment["CODEX_HOME"], !directory.isEmpty else {
            return home.appendingPathComponent(".codex")
        }
        return URL(fileURLWithPath: directory)
    }

    /// Whether `~/.cowchat/codex-hook/trusted.json` records all five of Cowchat's Codex hooks as trusted, in the
    /// `hooks.json` of the Codex home the helpers use now, with the same SHA-256 it had when Codex trusted them, and
    /// the script they run is still there.
    private func recordedTrust() -> Bool {
        guard FileManager.default.fileExists(atPath: hookScript.path),
              let data = try? Data(contentsOf: trustRecord),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [[String: Any]],
              let recordedPath = root["hooks_path"] as? String,
              let recordedHash = root["hooks_sha256"] as? String else { return false }
        let hooksFile = Self.codexHome(home: home, environment: environment).appendingPathComponent("hooks.json")
        let resolved = { (url: URL) in url.standardizedFileURL.resolvingSymlinksInPath().path }
        guard resolved(URL(fileURLWithPath: recordedPath)) == resolved(hooksFile),
              let current = try? Data(contentsOf: hooksFile),
              Self.sha256(current) == recordedHash else { return false }
        return Self.codexHookEvents.isSubset(of: Set(hooks.compactMap { $0["event"] as? String }))
    }

    /// SHA-256 in lowercase hex, as `cowchat-codex trust` records it.
    nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func connect(_ harness: LiveSession.Harness) async throws -> AgentHookState {
        try configureAppCLI()
        guard let binary = executable(for: harness) else {
            throw CowchatConnectionError.transport("Install \(harness.appName) before connecting it.")
        }
        let arguments: [String]
        switch harness {
        case .claudeCode:
            arguments = ["plugin", "install", "cowchat", "--marketplace", "cowboyinc/cowchat", "--json"]
        case .codex:
            guard let bridge = executable(named: "cowchat-codex") else {
                throw CowchatConnectionError.transport("Install the Cowchat Codex bridge before connecting Codex.")
            }
            // Install the hooks, start Codex's background service, whose socket the bridge reaches Codex through,
            // and approve the hooks in Codex, which checks that Codex then lists all five trusted. Install only writes
            // files and asks Codex nothing, so its line for running out of time names the step rather than Codex.
            // copy:
            let installLate = "Installing Cowchat's Codex hooks didn't finish in time. Try Connect again."
            // copy:
            let trustLate = "Codex didn't respond in time. Restart Codex and try Connect again."
            try await run(bridge, ["install"], deadline: (helperDeadline, installLate))
            try await run(binary, ["app-server", "daemon", "start"])
            // copy:
            try await run(bridge, ["trust"], failure: "Couldn't connect Codex.", deadline: (helperDeadline, trustLate))
            return .connected
        }
        try await run(binary, arguments)
        return await state(of: harness)
    }

    private func executable(for harness: LiveSession.Harness) -> URL? {
        executable(named: harness.command)
    }

    private func executable(named name: String) -> URL? {
        #if DEBUG
        let usesBundledHelpers = DebugLoopback.current == nil
        #else
        let usesBundledHelpers = true
        #endif
        if name == "cowchat-codex", usesBundledHelpers {
            let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cowchat-codex")
            if FileManager.default.isExecutableFile(atPath: bundled.path), trustedBundledHelper(bundled) {
                return bundled
            }
            #if !DEBUG
            return nil
            #endif
        }
        let paths = [".local/bin", ".cargo/bin", "bin"].map { home.appendingPathComponent($0) }
            + systemSearchDirectories
        return paths.map { $0.appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func configureAppCLI() throws {
        let app = Bundle.main.bundleURL
        let cli = app.appendingPathComponent("Contents/Helpers/cowchat")
        guard FileManager.default.isExecutableFile(atPath: cli.path), trustedBundledHelper(cli) else {
            #if DEBUG
            return
            #else
            throw CowchatConnectionError.transport("The Cowchat app CLI could not be verified. Reinstall Cowchat.")
            #endif
        }
        if app.pathComponents.contains("AppTranslocation") ||
            (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true {
            throw CowchatConnectionError.transport("Move Cowchat to Applications before connecting an agent.")
        }
        let directory = home.appendingPathComponent(".cowchat", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let record = directory.appendingPathComponent("app-cli-binary")
        try cli.path.write(to: record, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
    }

    private func trustedBundledHelper(_ url: URL) -> Bool {
        var helper: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &helper) == errSecSuccess,
              let helper,
              SecStaticCodeCheckValidity(helper, SecCSFlags(), nil) == errSecSuccess else { return false }
        var ownCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &ownCode) == errSecSuccess, let ownCode else { return false }
        var ownStatic: SecStaticCode?
        guard SecCodeCopyStaticCode(ownCode, SecCSFlags(), &ownStatic) == errSecSuccess,
              let ownStatic else { return false }
        var ownInfo: CFDictionary?
        var helperInfo: CFDictionary?
        guard SecCodeCopySigningInformation(ownStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &ownInfo) == errSecSuccess,
              SecCodeCopySigningInformation(helper, SecCSFlags(rawValue: kSecCSSigningInformation), &helperInfo) == errSecSuccess,
              let ownTeam = (ownInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              let helperTeam = (helperInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !ownTeam.isEmpty else { return false }
        return helperTeam == ownTeam
    }

    /// The environment the agents' installers run with: the app's own. Against servers on this Mac, the variables
    /// that point Claude Code or Codex at a configuration folder are dropped, so `HOME`, the test home, decides.
    nonisolated static func childEnvironment(_ environment: [String: String]) -> [String: String]? {
        #if DEBUG
        guard DebugLoopback.current != nil else { return nil }
        return environment.filter { $0.key != "CLAUDE_CONFIG_DIR" && $0.key != "CODEX_HOME" }
        #else
        return nil
        #endif
    }

    /// Runs a helper and throws when it fails: with `failure`, that and the last line the helper wrote to its error
    /// output as `connectReason` words it, or `failure` and Try Connect again when it wrote none, and otherwise a
    /// general line. Only a helper that starts nothing in the background may be given `failure`, since its error output
    /// is read to the end, which a background process holding it open would delay. A helper still running at
    /// `deadline`'s seconds is killed, and fails with only `deadline`'s line, whatever else it was given.
    private func run(_ binary: URL, _ arguments: [String], failure: String? = nil,
                     deadline: (seconds: TimeInterval, line: String)? = nil) async throws {
        let (status, errorOutput, timedOut) = try await launch(binary, arguments, readsErrors: failure != nil,
                                                               deadline: deadline?.seconds)
        guard status == 0 else {
            if timedOut, let deadline { throw CowchatConnectionError.transport(deadline.line) }
            guard let failure else {
                // copy:
                throw CowchatConnectionError.transport("Could not connect the agent. Check its installation and try again.")
            }
            let reason = errorOutput.split(whereSeparator: \.isNewline).last.map { Self.connectReason(String($0)) }
            // copy:
            throw CowchatConnectionError.transport("\(failure) \(reason ?? "Try Connect again.")")
        }
    }

    /// A line `cowchat-codex trust` wrote to its error output, as Connect shows it. The bridge writes each error as
    /// whole sentences ending in what to do. Its install command becomes Connect, which runs that install first, and
    /// the backticks it puts around a command for the terminal go.
    nonisolated static func connectReason(_ line: String) -> String {
        installSteps.reduce(line) { $0.replacingOccurrences(of: $1.bridge, with: $1.mac) }
            .replacingOccurrences(of: "`", with: "")
    }

    /// The bridge's sentences that say to run its install, exactly as `crates/cowchat-codex/src/trust.rs` writes them,
    /// and what Connect says in their place.
    nonisolated static let installSteps: [(bridge: String, mac: String)] = [
        // copy:
        ("Run `cowchat-codex install` first.", "Press Connect again."),
        // copy:
        ("Run `cowchat-codex install` again.", "Press Connect again."),
        // copy:
        ("run `cowchat-codex install` again.", "press Connect again."),
    ]

    /// Runs a helper and returns its exit status, which is SIGKILL's when it was still running at `deadline` seconds.
    private func exitStatus(_ binary: URL, _ arguments: [String], deadline: TimeInterval) async throws -> Int32 {
        try await launch(binary, arguments, readsErrors: false, deadline: deadline).status
    }

    private func launch(_ binary: URL, _ arguments: [String], readsErrors: Bool,
                        deadline: TimeInterval?) async throws -> (status: Int32, errorOutput: String, timedOut: Bool) {
        let environment = Self.childEnvironment(self.environment)
        return try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            if let environment { process.environment = environment }
            process.standardOutput = FileHandle.nullDevice
            let errors = readsErrors ? Pipe() : nil
            if let errors { process.standardError = errors } else { process.standardError = FileHandle.nullDevice }
            try process.run()
            // A helper still running at the deadline is killed, which also ends its error output.
            let timedOut = OSAllocatedUnfairLock(initialState: false)
            let killer = deadline.map { seconds in
                let item = DispatchWorkItem {
                    guard process.isRunning else { return }
                    timedOut.withLock { $0 = true }
                    kill(process.processIdentifier, SIGKILL)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
                return item
            }
            // Read to the end before waiting, so a helper that writes more than the pipe holds still exits.
            let output = errors?.fileHandleForReading.readDataToEndOfFile() ?? Data()
            process.waitUntilExit()
            killer?.cancel()
            return (process.terminationStatus, String(decoding: output, as: UTF8.self), timedOut.withLock { $0 })
        }.value
    }
}
