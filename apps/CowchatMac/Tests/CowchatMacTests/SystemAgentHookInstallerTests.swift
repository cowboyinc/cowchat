import Foundation
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class SystemAgentHookInstallerTests: XCTestCase {
    @MainActor
    func testCodexConnectStartsItsSelectedBinaryAndReportsFailure() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cowchat-connect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = home.appendingPathComponent("calls.txt")
        let bridge = bin.appendingPathComponent("cowchat-codex")
        try "#!/bin/sh\nprintf 'bridge %s\\n' \"$*\" >> '\(log.path)'\n"
            .write(to: bridge, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bridge.path)
        let codex = bin.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf 'codex %s\\n' \"$*\" >> '\(log.path)'\nexit 7\n"
            .write(to: codex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
        let installer = SystemAgentHookInstaller(home: home, systemSearchDirectories: [])
        do {
            _ = try await installer.connect(.codex)
            XCTFail("A failed daemon start must reach the user")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Could not connect"))
        }
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(calls, "bridge install\ncodex app-server daemon start\n")
    }

    @MainActor
    func testInstalledHooksAndFirstCodexSessionDriveConnectionState() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cowchat-hooks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let installer = SystemAgentHookInstaller(home: home, systemSearchDirectories: [])
        var claudeState = await installer.state(of: .claudeCode)
        var codexState = await installer.state(of: .codex)
        XCTAssertEqual(claudeState, .notInstalled)
        XCTAssertEqual(codexState, .notInstalled)
        for name in ["claude", "codex"] {
            let binary = bin.appendingPathComponent(name)
            try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        claudeState = await installer.state(of: .claudeCode)
        codexState = await installer.state(of: .codex)
        XCTAssertEqual(claudeState, .notConnected)
        XCTAssertEqual(codexState, .notConnected)

        let plugins = home.appendingPathComponent(".claude/plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try "{\"plugins\":{\"cowchat@cowchat\":[{}]}}"
            .write(to: plugins.appendingPathComponent("installed_plugins.json"), atomically: true, encoding: .utf8)
        claudeState = await installer.state(of: .claudeCode)
        XCTAssertEqual(claudeState, .connected)
        let settings = home.appendingPathComponent(".claude/settings.json")
        try "{\"enabledPlugins\":{\"cowchat@cowchat\":false}}".write(to: settings, atomically: true, encoding: .utf8)
        claudeState = await installer.state(of: .claudeCode)
        XCTAssertEqual(claudeState, .notConnected)

        // Codex's hooks are only connected once Codex lists them trusted, which a hooks.json entry alone isn't.
        let codex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try "{\"hooks\":{\"SessionStart\":[{\"hooks\":[{\"command\":\"python3 ~/.cowchat/codex-hook/session.py\"}]}]}}"
            .write(to: codex.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        codexState = await installer.state(of: .codex)
        XCTAssertEqual(codexState, .notConnected, "Without the bridge nothing can say Codex trusts them")
        let mappings = home.appendingPathComponent(".cowchat/codex-sessions")
        try FileManager.default.createDirectory(at: mappings, withIntermediateDirectories: true)
        try "{}".write(to: mappings.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
        codexState = await installer.state(of: .codex)
        XCTAssertEqual(codexState, .notConnected, "A session that once ran doesn't mean Codex trusts the hooks now")
    }

    // MARK: Codex's Connect (plan B3)

    /// A test home with stand-ins for `codex` and `cowchat-codex` that log each call. The bridge's `trust --check`
    /// exits with the number in `check-status`, or 2, as when nothing answers at Codex's app-server socket, when there
    /// is none; `trust` writes 0 there, or fails as Codex does when `trust-fails` holds a reason. While `trust-hangs`
    /// is there, both write their process ID to it and sleep 20 seconds, then succeed, and `install` does the same
    /// while `install-hangs` is there.
    private struct CodexHome {
        let home: URL
        var log: URL { home.appendingPathComponent("calls.txt") }
        var checkStatus: URL { home.appendingPathComponent("check-status") }
        var trustFails: URL { home.appendingPathComponent("trust-fails") }
        var trustHangs: URL { home.appendingPathComponent("trust-hangs") }
        var installHangs: URL { home.appendingPathComponent("install-hangs") }
        var record: URL { home.appendingPathComponent(".cowchat/codex-hook/trusted.json") }
        var script: URL { home.appendingPathComponent(".cowchat/codex-hook/session.py") }
        /// `hooks.json` in the Codex home, which is `~/.codex` here, whatever `CODEX_HOME` the tests run with.
        var hooksFile: URL { home.appendingPathComponent(".codex/hooks.json") }
        static let events = ["SessionStart", "UserPromptSubmit", "PermissionRequest", "Stop", "SessionEnd"]

        @MainActor
        func installer() -> SystemAgentHookInstaller {
            SystemAgentHookInstaller(home: home, systemSearchDirectories: [],
                                     environment: ProcessInfo.processInfo.environment.filter { $0.key != "CODEX_HOME" })
        }

        /// Writes `hooks.json` and the hook script, unless they are there, and the record `trust` writes of `events`
        /// trusted in it.
        func writeRecord(_ events: [String] = Self.events, hooksPath: String? = nil) throws {
            try FileManager.default.createDirectory(at: hooksFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: hooksFile.path) {
                try #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"python3 'x'","timeout":20}]}]}}"#
                    .write(to: hooksFile, atomically: true, encoding: .utf8)
            }
            try FileManager.default.createDirectory(at: record.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: script.path) {
                try "# the hook\n".write(to: script, atomically: true, encoding: .utf8)
            }
            let hash = SystemAgentHookInstaller.sha256(try Data(contentsOf: hooksFile))
            let hooks = events.map { #"{"event":"\#($0)","key":"k:\#($0):0:0","hash":"sha256:0"}"# }
            try #"{"hooks_path":"\#(hooksPath ?? hooksFile.path)","hooks_sha256":"\#(hash)","hooks":[\#(hooks.joined(separator: ","))]}"#
                .write(to: record, atomically: true, encoding: .utf8)
        }

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("cowchat-codex-\(UUID().uuidString)")
            let bin = home.appendingPathComponent(".local/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let bridge = """
            #!/bin/sh
            printf 'bridge %s\\n' "$*" >> '\(log.path)'
            case "$*" in
              trust*) [ -f '\(trustHangs.path)' ] && echo $$ >> '\(trustHangs.path)' && exec sleep 20 ;;
              install) [ -f '\(installHangs.path)' ] && echo $$ >> '\(installHangs.path)' && exec sleep 20 ;;
            esac
            case "$*" in
              "trust --check") [ -f '\(checkStatus.path)' ] && exit "$(cat '\(checkStatus.path)')"; exit 2 ;;
              trust)
                if [ -f '\(trustFails.path)' ]; then cat '\(trustFails.path)' >&2; exit 1; fi
                echo 0 > '\(checkStatus.path)' ;;
            esac
            exit 0

            """
            try write(bridge, to: bin.appendingPathComponent("cowchat-codex"))
            try write("#!/bin/sh\nprintf 'codex %s\\n' \"$*\" >> '\(log.path)'\n", to: bin.appendingPathComponent("codex"))
        }

        private func write(_ script: String, to url: URL) throws {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        func calls() throws -> [String] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @MainActor
    func testCodexBridgeUsesTheAppsCowchatFolderEvenWithAnOverride() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let bridge = codex.home.appendingPathComponent(".local/bin/cowchat-codex")
        let script = """
        #!/bin/sh
        [ -z "${COWCHAT_HOME+x}" ] && [ "$CODEX_HOME" = "$HOME/custom-codex" ] || exit 1
        printf 'bridge %s\\n' "$*" >> '\(codex.log.path)'
        """
        try script.write(to: bridge, atomically: false, encoding: .utf8)
        let installer = SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: [], environment: [
            "HOME": codex.home.path, "CODEX_HOME": codex.home.path + "/custom-codex",
            "COWCHAT_HOME": codex.home.path + "/elsewhere",
        ])
        _ = try await installer.connect(.codex)
        let state = await installer.state(of: .codex)
        XCTAssertEqual(state, .connected)
        XCTAssertEqual(try codex.calls(), ["bridge install", "codex app-server daemon start", "bridge trust",
                                           "bridge trust --check"])
    }

    @MainActor
    func testCodexConnectInstallsStartsTheServiceAndTrustsInThatOrderWithNoDialog() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let agents = AgentConnections(installer: SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: []))
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected)

        await agents.connect(.codex)

        XCTAssertEqual(try codex.calls(), ["bridge trust --check", "bridge install", "codex app-server daemon start",
                                           "bridge trust"])
        XCTAssertEqual(agents.state(of: .codex), .connected)
        XCTAssertNil(agents.errorMessage)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .connected, "Codex's own listing says so")
    }

    /// The error says Connect failed, then what `trust` said, without the backticks it writes around a command for the
    /// terminal, or to try again when it said nothing.
    @MainActor
    func testAFailedTrustLeavesConnectAndTheError() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        try "Codex doesn't trust Cowchat's Stop hook. Trust it with `/hooks` in Codex and try again.\n"
            .write(to: codex.trustFails, atomically: true, encoding: .utf8)
        let agents = AgentConnections(installer: SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: []))

        await agents.connect(.codex)

        XCTAssertEqual(try codex.calls(), ["bridge install", "codex app-server daemon start", "bridge trust"])
        XCTAssertEqual(agents.state(of: .codex), .notConnected, "The row offers Connect again")
        XCTAssertEqual(agents.errorMessage, "Couldn't connect Codex. Codex doesn't trust Cowchat's Stop hook. Trust it "
                       + "with /hooks in Codex and try again.")

        try "Couldn't save the trusted hooks record: denied. Check write permissions for ~/.cowchat/codex-hook and try "
            .appending("again.\n").write(to: codex.trustFails, atomically: true, encoding: .utf8)
        await agents.connect(.codex)
        XCTAssertEqual(agents.errorMessage, "Couldn't connect Codex. Couldn't save the trusted hooks record: denied. "
                       + "Check write permissions for ~/.cowchat/codex-hook and try again.",
                       "Only the record failed, and Connect still did")

        try "".write(to: codex.trustFails, atomically: true, encoding: .utf8)
        await agents.connect(.codex)
        XCTAssertEqual(agents.errorMessage, "Couldn't connect Codex. Try Connect again.")
    }

    /// When nothing answers at Codex's app-server socket, Connect's line says it failed and why once each, with none of
    /// the system's own text, then what to do. The stand-in writes the line `trust` writes for that error.
    @MainActor
    func testConnectSaysOnceThatCodexIsNotAnswering() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let crate = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../crates/cowchat-codex/src")
        let appServer = try String(contentsOf: crate.appendingPathComponent("app_server.rs"), encoding: .utf8)
        let trust = try String(contentsOf: crate.appendingPathComponent("trust.rs"), encoding: .utf8)
        XCTAssertTrue(appServer.contains(#"#[error("Codex app-server isn't answering")]"#), "UnixConnect's message")
        XCTAssertTrue(trust.contains(#"#[error("{0}. Restart Codex and try again.")]"#), "TrustError::AppServer's")
        try "Codex app-server isn't answering. Restart Codex and try again.\n"
            .write(to: codex.trustFails, atomically: true, encoding: .utf8)
        let agents = AgentConnections(installer: SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: []))

        await agents.connect(.codex)

        XCTAssertEqual(agents.errorMessage, "Couldn't connect Codex. Codex app-server isn't answering. Restart Codex and "
                       + "try again.")
    }

    /// Connect runs the bridge's install before `trust`, so an error that says to run that install says to press
    /// Connect instead, and one that says Codex approved the hooks isn't put after a line saying it didn't.
    func testConnectWordsTheBridgesErrorsForTheMac() {
        XCTAssertEqual(SystemAgentHookInstaller.connectReason(
            "Cowchat's hook script was changed. Run `cowchat-codex install` again."),
            "Cowchat's hook script was changed. Press Connect again.")
        XCTAssertEqual(SystemAgentHookInstaller.connectReason(
            "Codex lists none of Cowchat's hooks. Run `cowchat-codex install` first."),
            "Codex lists none of Cowchat's hooks. Press Connect again.")
        XCTAssertEqual(SystemAgentHookInstaller.connectReason(
            "Cowchat's Stop hook in hooks.json was changed. Remove it and run `cowchat-codex install` again."),
            "Cowchat's Stop hook in hooks.json was changed. Remove it and press Connect again.")
        XCTAssertEqual(SystemAgentHookInstaller.connectReason(
            "Couldn't save the trusted hooks record: denied. Check write permissions for ~/.cowchat/codex-hook and try again."),
            "Couldn't save the trusted hooks record: denied. Check write permissions for ~/.cowchat/codex-hook and try again.")
    }

    /// Each sentence `connectReason` rewrites is still one the bridge writes, so a reworded error in `trust.rs` fails
    /// here rather than telling people to run the install themselves. And each error in `trust.rs` that names the
    /// install comes out of `connectReason` without it, so a new one fails here until Connect words it.
    func testTheBridgeStillWritesEachSentenceConnectRewrites() throws {
        let trust = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../crates/cowchat-codex/src/trust.rs")
        let source = try String(contentsOf: trust, encoding: .utf8)
        XCTAssertEqual(SystemAgentHookInstaller.installSteps.count, 3)
        for step in SystemAgentHookInstaller.installSteps {
            XCTAssertTrue(source.contains(step.bridge), "trust.rs no longer writes \(step.bridge)")
        }

        // The string each `#[error(...)]` holds, on one line or the lines after it.
        let attribute = try NSRegularExpression(pattern: #"#\[error\(\s*"((?:[^"\\]|\\.)*)""#)
        let messages = attribute.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            Range($0.range(at: 1), in: source).map { String(source[$0]) }
        }
        let naming = messages.filter { $0.contains("cowchat-codex install") }
        XCTAssertGreaterThanOrEqual(naming.count, 4, "NoneListed, Missing, Altered and ScriptChanged at least")
        for message in naming {
            XCTAssertFalse(SystemAgentHookInstaller.connectReason(message).contains("cowchat-codex install"),
                           "Connect shows the install command from \(message)")
        }
    }

    @MainActor
    func testAHelperThatNeverFinishesIsKilledAndConnectShowsTheFailure() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        try "".write(to: codex.trustHangs, atomically: true, encoding: .utf8)
        let installer = SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: [], helperDeadline: 1)
        let agents = AgentConnections(installer: installer)
        let started = Date()

        await agents.connect(.codex)
        let state = await installer.state(of: .codex)

        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "Neither waits for the helper's 20 seconds")
        XCTAssertEqual(try codex.calls(), ["bridge install", "codex app-server daemon start", "bridge trust",
                                           "bridge trust --check"])
        XCTAssertEqual(agents.state(of: .codex), .notConnected, "The row offers Connect again")
        XCTAssertEqual(agents.errorMessage, "Codex didn't respond in time. Restart Codex and try Connect again.",
                       "The whole message, with nothing before it")
        XCTAssertEqual(state, .notConnected)
        let helpers = try String(contentsOf: codex.trustHangs, encoding: .utf8)
            .split(separator: "\n").compactMap { pid_t($0) }
        XCTAssertEqual(helpers.count, 2)
        for helper in helpers {
            XCTAssertEqual(kill(helper, 0), -1, "Helper \(helper) was killed")
        }
    }

    /// An install still running at the deadline is killed, and Connect says that step ran out of time, not that the
    /// helper may be badly installed. Install asks Codex nothing, so the line doesn't blame Codex.
    @MainActor
    func testAnInstallThatNeverFinishesIsKilledAndConnectSaysItRanOutOfTime() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        try "".write(to: codex.installHangs, atomically: true, encoding: .utf8)
        let installer = SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: [], helperDeadline: 1)
        let agents = AgentConnections(installer: installer)
        let started = Date()

        await agents.connect(.codex)

        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "It doesn't wait for the helper's 20 seconds")
        XCTAssertEqual(try codex.calls(), ["bridge install"], "Nothing runs after it")
        XCTAssertEqual(agents.state(of: .codex), .notConnected, "The row offers Connect again")
        XCTAssertEqual(agents.errorMessage, "Installing Cowchat's Codex hooks didn't finish in time. Try Connect again.")
        let helpers = try String(contentsOf: codex.installHangs, encoding: .utf8)
            .split(separator: "\n").compactMap { pid_t($0) }
        XCTAssertEqual(helpers.count, 1)
        for helper in helpers {
            XCTAssertEqual(kill(helper, 0), -1, "Helper \(helper) was killed")
        }
    }

    @MainActor
    func testTrustRevokedAfterConnectingShowsConnectAndPressingItTrustsAgain() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let agents = AgentConnections(installer: SystemAgentHookInstaller(home: codex.home, systemSearchDirectories: []))
        await agents.connect(.codex)
        XCTAssertEqual(agents.state(of: .codex), .connected)

        // A person's own SessionStart hook moved Cowchat's to the next index, so Codex lists it untrusted.
        try "1".write(to: codex.checkStatus, atomically: true, encoding: .utf8)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected, "Nothing trusts it again behind the person's back")
        XCTAssertEqual(try codex.calls().filter { $0 == "bridge trust" }.count, 1)

        await agents.connect(.codex)
        XCTAssertEqual(agents.state(of: .codex), .connected)
        XCTAssertEqual(try codex.calls().filter { $0 == "bridge trust" }.count, 2)
    }

    @MainActor
    func testTheRecordStandsInOnlyWhileNothingAnswersAtCodexsSocketForTheSameHooksFile() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let installer = codex.installer()
        var state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "No answer and no record")

        try codex.writeRecord(Array(CodexHome.events.dropLast()))
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "A record missing SessionEnd isn't enough")
        try codex.writeRecord()
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .connected, "The daemon is down, and the record says all five were trusted in this file")

        try #"{"hooks":{}}"#.write(to: codex.hooksFile, atomically: true, encoding: .utf8)
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "hooks.json changed since Codex trusted it")
        try FileManager.default.removeItem(at: codex.hooksFile)
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "hooks.json is gone")
        try codex.writeRecord(hooksPath: "/Volumes/work/codex/hooks.json")
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "A record from another Codex home")

        try codex.writeRecord()
        try "3".write(to: codex.checkStatus, atomically: true, encoding: .utf8)
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "An error Codex answered with never falls back to the record")
        XCTAssertTrue(FileManager.default.fileExists(atPath: codex.record.path), "Nor does it say trust was revoked")

        try "1".write(to: codex.checkStatus, atomically: true, encoding: .utf8)
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "Once Codex answers, its listing wins over the record")
    }

    @MainActor
    func testTheRecordDoesNotStandInOnceTheHookScriptIsGone() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let installer = codex.installer()
        try codex.writeRecord()
        var state = await installer.state(of: .codex)
        XCTAssertEqual(state, .connected)

        try FileManager.default.removeItem(at: codex.script)
        state = await installer.state(of: .codex)
        XCTAssertEqual(state, .notConnected, "Codex would run a script that isn't there")
    }

    @MainActor
    func testTrustRevokedAndThenTheDaemonStoppedStaysNotConnected() async throws {
        let codex = try CodexHome()
        defer { codex.remove() }
        let agents = AgentConnections(installer: codex.installer())
        await agents.connect(.codex)
        try codex.writeRecord()
        XCTAssertEqual(agents.state(of: .codex), .connected)

        try "1".write(to: codex.checkStatus, atomically: true, encoding: .utf8)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: codex.record.path),
                       "Codex answered that it doesn't trust them, so Connect's record goes")

        try FileManager.default.removeItem(at: codex.checkStatus)
        await agents.refresh()
        XCTAssertEqual(agents.state(of: .codex), .notConnected, "A stopped daemon doesn't bring the revoked trust back")
    }
}
