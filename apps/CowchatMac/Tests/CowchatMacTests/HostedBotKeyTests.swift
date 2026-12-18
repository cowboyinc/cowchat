import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The hooks' key in `~/.cowchat/hosted-bot.json` (plan task 3): `ensureHostedBotKey` keeps a working key, renews one
/// without revoking it and hands the old key's sessions over, and runs on Connect, after setup and on a signed-in
/// launch; sign-out clears it locally first and revokes every key it held.
@MainActor
final class HostedBotKeyTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!
    private var folder: URL!
    private var keyFile: HostedAgentCredentialFile!
    private var minted = 0

    override func setUp() async throws {
        server = AccountServer()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cowchat-key-\(UUID().uuidString)")
        keyFile = HostedAgentCredentialFile(directory: folder)
        minted = 0
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        server.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[\#(bot)]}"#) }
        server.routes["GET /social/v1/setup"] = { _ in
            (200, #"{"setup":{"agent_id":"bot","agent_name":"Chad_DePue_bot","agent":\#(bot),"bot_admitted":false}}"#)
        }
        server.routes["POST /social/v1/agents/bot/credentials"] = { [unowned self] _ in
            minted += 1
            return (200, #"{"agent":\#(bot),"api_key":"csoc_new\#(minted)","expires_at":"2099-01-01T00:00:00+00:00"}"#)
        }
        server.routes["DELETE /social/v1/credentials"] = { _ in (200, #"{"ok":true}"#) }
        server.routes["POST /social/v1/credentials/handover"] = { _ in (200, #"{"ok":true}"#) }
        server.routes["POST /social/v1/logout"] = { _ in (200, #"{"ok":true}"#) }
    }

    override func tearDown() async throws {
        server.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private func signedInStore(credentials: AccountCredentials? = nil) throws -> SocialStore {
        SocialStore(endpoint: server.endpoint, credentials: try credentials ?? .signedIn(me, endpoint: server.endpoint),
                    session: server.session, hostedCredentialFile: keyFile)
    }

    /// The file's text fields.
    private func saved() throws -> [String: String] {
        let data = try Data(contentsOf: folder.appendingPathComponent("hosted-bot.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).compactMapValues { $0 as? String }
    }

    private func previous() throws -> [String]? { try keyFile.load()?.previous }

    private func save(key: String, account: String = "me", bot: String = "bot", url: String? = nil,
                      expiresIn days: Double?, previous: [String] = []) throws {
        try keyFile.save(apiKey: key, endpoint: URL(string: url ?? server.endpoint.absoluteString)!, accountID: account,
                         agentID: bot, expiresAt: days.map { RFC3339.string(Date().addingTimeInterval($0 * 86_400)) },
                         previous: previous)
    }

    private var mints: [AccountServer.Call] { server.calls("POST", "/social/v1/agents/bot/credentials") }
    private var revocations: [AccountServer.Call] { server.calls("DELETE", "/social/v1/credentials") }
    private var handovers: [[String?]] {
        server.calls("POST", "/social/v1/credentials/handover").map { [$0.body["from"] as? String, $0.body["to"] as? String] }
    }

    // MARK: Launch, setup and Connect

    func testALaunchWithInstalledHooksAndNoKeyFileWritesTheFile() async throws {
        let installer = FixtureAgentHookInstaller()
        installer.installed = [.claudeCode]
        let workspace = try workspace(installer: installer)
        await workspace.ensureHostedBotKeyIfHooksInstalled()

        let values = try saved()
        XCTAssertEqual(values["url"], server.endpoint.absoluteString)
        XCTAssertEqual(values["api_key"], "csoc_new1")
        XCTAssertEqual(values["kind"], "mint_only")
        XCTAssertEqual(values["account_id"], "me")
        XCTAssertEqual(values["agent_id"], "bot")
        XCTAssertEqual(values["expires_at"], "2099-01-01T00:00:00+00:00")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("hosted-bot.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, "The CLI reads only a private file")
        XCTAssertEqual(mints.first?.body["mint_only"] as? Bool, true)
        XCTAssertTrue(handovers.isEmpty)
        XCTAssertNil(try previous())
        XCTAssertTrue(revocations.isEmpty)
        XCTAssertNil(workspace.social.issuedAgent, "No key sheet opens")
    }

    func testALaunchWithoutInstalledHooksLeavesTheFileAlone() async throws {
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        await workspace.ensureHostedBotKeyIfHooksInstalled()
        XCTAssertNil(try keyFile.load())
        XCTAssertTrue(mints.isEmpty)
    }

    func testConnectWhileSignedInWritesTheKey() async throws {
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        await workspace.agentConnections.connect(.codex)
        XCTAssertEqual(workspace.agentConnections.state(of: .codex), .connected)
        XCTAssertNil(workspace.agentConnections.errorMessage)
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
    }

    func testConnectWhileSignedOutStillInstallsTheHooks() async throws {
        let installer = FixtureAgentHookInstaller()
        let workspace = try workspace(installer: installer, credentials: AccountCredentials())
        await workspace.agentConnections.connect(.claudeCode)
        XCTAssertEqual(workspace.agentConnections.state(of: .claudeCode), .connected)
        XCTAssertNil(workspace.agentConnections.errorMessage)
        XCTAssertTrue(installer.installed.contains(.claudeCode))
        XCTAssertNil(try keyFile.load())
        XCTAssertTrue(server.calls.isEmpty, "Signed out, nothing is asked of the server")
    }

    func testSetupWritesTheKey() async throws {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"],"setup_version":1}"#) }
        server.routes["POST /social/v1/setup"] = { [unowned self] _ in try server.routes["GET /social/v1/setup"]!([:]) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        server.routes["GET /social/v1/friends"] = { _ in (200, #"{"friends":[]}"#) }
        server.routes["GET /social/v1/friend-requests"] = { _ in (200, #"{"requests":[]}"#) }
        server.routes["GET /social/v1/room-invitations"] = { _ in (200, #"{"invitations":[]}"#) }
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[]}"#) }
        let social = try signedInStore()
        await social.loadSetup()
        let made = await social.establishSetup(displayName: "Chad DePue")
        XCTAssertTrue(made)
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertNil(social.issuedAgent)
    }

    // MARK: Keeping and renewing

    func testAKeyWithMoreThanSevenDaysLeftIsKept() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        let kept = try await signedInStore().ensureHostedBotKey()
        XCTAssertTrue(kept)
        XCTAssertTrue(mints.isEmpty)
        XCTAssertEqual(try saved()["api_key"], "csoc_saved")
    }

    func testARenewalMintsANewKeyAndHandsTheOldKeysSessionsOver() async throws {
        try save(key: "csoc_saved", expiresIn: 3)
        let social = try signedInStore()
        let renewed = try await social.ensureHostedBotKey()
        XCTAssertTrue(renewed)
        XCTAssertEqual(mints.count, 1)
        XCTAssertEqual(mints[0].body.keys.sorted(), ["mint_only"], "The new key is minted on its own")
        XCTAssertEqual(handovers, [["csoc_saved", "csoc_new1"]])
        XCTAssertEqual(server.calls("POST", "/social/v1/credentials/handover").first?.key, "csoc_device",
                       "The person's key asks for the handover")
        XCTAssertTrue(revocations.isEmpty, "Renewal never calls DELETE /credentials")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertNil(try previous(), "The handover took the old key")
        XCTAssertNil(social.issuedAgent)
    }

    func testAFileFrom0916IsDatedByItsTimePlusThirtyDays() async throws {
        try save(key: "csoc_recent", expiresIn: nil)
        let path = folder.appendingPathComponent("hosted-bot.json").path
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: path)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertTrue(mints.isEmpty, "28 days left")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 86_400)], ofItemAtPath: path)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(mints.count, 1, "5 days left")
        XCTAssertEqual(handovers, [["csoc_recent", "csoc_new1"]])
    }

    func testAHandoverWhoseReplyWasLostIsAskedAgainOnTheNextLaunch() async throws {
        try save(key: "csoc_saved", expiresIn: 3)
        var committed = false
        server.routes["POST /social/v1/credentials/handover"] = { _ in
            // The server moves the sessions, then the reply never arrives.
            guard committed else { committed = true; throw URLError(.networkConnectionLost) }
            return (200, #"{"ok":true}"#)
        }
        let renewed = try await signedInStore().ensureHostedBotKey()
        XCTAssertTrue(renewed, "The new key works whatever became of the handover")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertEqual(try previous(), ["csoc_saved"], "The old key stays until the server confirms")

        let relaunched = try await signedInStore().ensureHostedBotKey()
        XCTAssertTrue(relaunched)
        XCTAssertEqual(handovers, [["csoc_saved", "csoc_new1"], ["csoc_saved", "csoc_new1"]])
        XCTAssertNil(try previous())
        XCTAssertEqual(mints.count, 1, "The kept key isn't renewed again")
        XCTAssertTrue(revocations.isEmpty)
    }

    func testAHandoverTheServerCanNotDoNowKeepsTheOldKeyAndRevokesNothing() async throws {
        try save(key: "csoc_saved", expiresIn: 3)
        server.routes["POST /social/v1/credentials/handover"] = { _ in (503, #"{"error":"unavailable"}"#) }
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertEqual(try previous(), ["csoc_saved"])
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(handovers.count, 2, "Each launch asks again")
        XCTAssertEqual(try previous(), ["csoc_saved"])
        XCTAssertEqual(mints.count, 1)
        XCTAssertTrue(revocations.isEmpty, "A failed handover never revokes a key")
    }

    func testAServerWithoutHandoverKeepsEveryOldKeyUntilSignOutRevokesThem() async throws {
        // A 0.9.16 server: no handover route, and no expiry on a new key.
        server.routes["POST /social/v1/credentials/handover"] = nil
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        server.routes["POST /social/v1/agents/bot/credentials"] = { [unowned self] _ in
            minted += 1
            return (200, #"{"agent":\#(bot),"api_key":"csoc_new\#(minted)"}"#)
        }
        try save(key: "csoc_saved", expiresIn: 3)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(try previous(), ["csoc_saved"], "A 404 keeps the old key")
        // 23 days on, the new key is renewed in turn.
        let path = folder.appendingPathComponent("hosted-bot.json").path
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 86_400)], ofItemAtPath: path)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(try saved()["api_key"], "csoc_new2")
        XCTAssertEqual(try previous(), ["csoc_saved", "csoc_new1"])
        XCTAssertTrue(revocations.isEmpty)

        let social = try signedInStore()
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertEqual(Set(revocations.compactMap { $0.body["api_key"] as? String }), ["csoc_saved", "csoc_new1", "csoc_new2"])
        XCTAssertNil(social.errorMessage)
    }

    func testDroppingAHandedOverKeyKeepsTheFileTimeThatDatesAKeyWithoutExpiry() async throws {
        // A key a 0.9.16 server minted, whose server has since learned the handover.
        try save(key: "csoc_from_0916", expiresIn: nil, previous: ["csoc_older"])
        let path = folder.appendingPathComponent("hosted-bot.json").path
        let written = Date().addingTimeInterval(-20 * 86_400).rounded
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: path)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(handovers, [["csoc_older", "csoc_from_0916"]])
        XCTAssertNil(try previous())
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, written, "10 days left, as before")
        XCTAssertTrue(mints.isEmpty)
    }

    func testAnUnreachableServerLeavesTheSavedKey() async throws {
        try save(key: "csoc_saved", expiresIn: 1)
        server.routes["POST /social/v1/agents/bot/credentials"] = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await signedInStore().ensureHostedBotKey()
            XCTFail("An unreachable server is an error")
        } catch {}
        XCTAssertEqual(mints.count, 1)
        XCTAssertTrue(handovers.isEmpty)
        XCTAssertEqual(try saved()["api_key"], "csoc_saved")
        XCTAssertNil(try previous())
    }

    func testAnotherAccountsOrServersKeyIsNeverHandedOver() async throws {
        try save(key: "csoc_theirs", account: "someone-else", expiresIn: 20)
        _ = try await signedInStore().ensureHostedBotKey()
        try save(key: "csoc_elsewhere", url: "wss://other.example/ws", expiresIn: 20)
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(mints.count, 2)
        XCTAssertTrue(handovers.isEmpty)
        XCTAssertNil(try previous())
        XCTAssertEqual(try saved()["account_id"], "me")
    }

    func testAKeyOfARevokedBotIsReplacedByOneForTheSetupsBot() async throws {
        try save(key: "csoc_gone", bot: "revoked-bot", expiresIn: 20, previous: ["csoc_gone_older"])
        _ = try await signedInStore().ensureHostedBotKey()
        XCTAssertEqual(mints.count, 1)
        XCTAssertTrue(handovers.isEmpty, "A key of another bot can't be handed over")
        XCTAssertNil(try previous(), "Revoking the bot revoked its keys")
        XCTAssertEqual(try saved()["agent_id"], "bot")
    }

    func testAnOlderServerWithoutExpiryStillWritesAFileTheCLIReads() async throws {
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        server.routes["POST /social/v1/agents/bot/credentials"] = { _ in (200, #"{"agent":\#(bot),"api_key":"csoc_old_server"}"#) }
        _ = try await signedInStore().ensureHostedBotKey()
        let values = try saved()
        XCTAssertEqual(values["api_key"], "csoc_old_server")
        XCTAssertNil(values["expires_at"], "Without expires_at, the file's own time dates it")
        XCTAssertEqual(values["kind"], "mint_only")
    }

    // MARK: Settings

    func testSettingsConnectOnTheSavedBotHandsItsKeyOver() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertEqual(mints.first?.body.keys.sorted(), ["mint_only"])
        XCTAssertEqual(handovers, [["csoc_saved", "csoc_new1"]])
        XCTAssertTrue(revocations.isEmpty, "Its sessions keep running")
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_new1", "The key sheet shows, as before")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertNil(try previous())
    }

    func testSettingsConnectOnTheSavedBotKeepsTheOldKeyWhenTheHandoverFails() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        server.routes["POST /social/v1/credentials/handover"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "A failed handover never revokes the old key")
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_new1")
        XCTAssertEqual(try previous(), ["csoc_saved"])
    }

    func testSettingsConnectOnAnotherBotRevokesTheSavedKeysFirst() async throws {
        try save(key: "csoc_other", bot: "other-bot", expiresIn: 20, previous: ["csoc_other_older"])
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertEqual(revocations.compactMap { $0.body["api_key"] as? String }, ["csoc_other_older", "csoc_other"])
        XCTAssertTrue(handovers.isEmpty)
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_new1")
        XCTAssertNil(try previous())
    }

    func testSettingsConnectGoesOnWhenTheServerNoLongerKnowsTheSavedKey() async throws {
        try save(key: "csoc_forgotten", bot: "other-bot", expiresIn: 20)
        server.routes["DELETE /social/v1/credentials"] = { _ in (404, #"{"error":"not found"}"#) }
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
    }

    /// Connect replaces a key file that names no account, and its sessions, without sending its key to the server.
    func testSettingsConnectReplacesAKeyThatNamesNoAccountWithoutSendingIt() async throws {
        try saveAKeyThatNamesNoAccount()
        let session = try saveASession()
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "Its key isn't sent to the server")
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_new1")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertEqual(try saved()["account_id"], "me")
        XCTAssertNil(try previous())
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    /// Connect replaces this account's key from another server, and its sessions, without sending its keys here.
    func testSettingsConnectReplacesThisAccountsKeyFromAnotherServerWithoutSendingIt() async throws {
        try saveThisAccountsKeyFromAnotherServer()
        let session = try saveASession()
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "Neither key is sent to this server")
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_new1")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertEqual(try saved()["url"], server.endpoint.absoluteString)
        XCTAssertNil(try previous())
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    // MARK: New bot (Mac redesign plan, D4)

    private let second = #"{"id":"second","owner_id":"me","name":"Second","discoverable":true}"#

    /// The server makes the bot named Second with a key for it, or refuses the name with `refusal`.
    private func serveNewBot(refusal: (Int, String)? = nil) {
        server.routes["POST /social/v1/agents"] = { [second] _ in
            refusal ?? (200, #"{"agent":\#(second),"api_key":"csoc_second","expires_at":"2099-01-01T00:00:00+00:00"}"#)
        }
    }

    /// A key for the setup's bot, with an older one waiting for its handover, and a session registered with them.
    private func saveTheHooksKey() throws -> URL {
        try save(key: "csoc_saved", expiresIn: 20, previous: ["csoc_older"])
        let session = folder.appendingPathComponent("sessions/a.json")
        try FileManager.default.createDirectory(at: session.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: session)
        return session
    }

    private var revoked: [String] { revocations.compactMap { $0.body["api_key"] as? String } }

    func testNewBotMakesTheBotThenSavesItsKeyThenRevokesTheKeysItReplaced() async throws {
        let session = try saveTheHooksKey()
        serveNewBot()
        var savedWhenRevoking: [String?] = []
        server.routes["DELETE /social/v1/credentials"] = { [unowned self] _ in
            savedWhenRevoking.append(try? keyFile.load()?.apiKey)
            return (200, #"{"ok":true}"#)
        }
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        let order = server.calls.map { "\($0.method) \($0.path)" }
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "POST /social/v1/agents")),
                          try XCTUnwrap(order.firstIndex(of: "DELETE /social/v1/credentials")), "The bot is made first")
        XCTAssertEqual(server.calls("POST", "/social/v1/agents").first?.body["name"] as? String, "Second")
        XCTAssertEqual(savedWhenRevoking, ["csoc_second", "csoc_second"], "Its key is saved before any revoke")
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"])
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
        XCTAssertEqual(try saved()["agent_id"], "second")
        XCTAssertNil(try keyFile.load()?.revoke, "The revoked keys leave the file")
        XCTAssertNil(try previous())
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path), "The replaced key's sessions are gone")
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second", "The key sheet shows the new key")
        XCTAssertNil(social.unsavedBotKey)
        XCTAssertNil(social.errorMessage)
    }

    func testNewBotWithANameTheServerRefusesChangesNothing() async throws {
        let session = try saveTheHooksKey()
        serveNewBot(refusal: (409, #"{"error":"agent name already exists"}"#))
        let social = try signedInStore()
        await social.createAgent(name: "Chad_DePue_bot", warned: social.hooksKeyChange())

        XCTAssertNotNil(social.errorMessage)
        XCTAssertNil(social.issuedAgent)
        XCTAssertTrue(revocations.isEmpty, "The hooks' key still works")
        XCTAssertEqual(try saved()["api_key"], "csoc_saved")
        XCTAssertEqual(try previous(), ["csoc_older"])
        XCTAssertNil(try keyFile.load()?.revoke)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path), "Its sessions keep their files")
    }

    func testNewBotWhoseKeyCanNotBeSavedKeepsTheOldKeyAndShowsTheNewOne() async throws {
        let session = try saveTheHooksKey()
        serveNewBot()
        // The key file's folder takes no new file, so the save fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second", "The key sheet shows the key that wasn't saved")
        XCTAssertNotNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "Nothing is revoked")
        XCTAssertEqual(try saved()["api_key"], "csoc_saved")
        XCTAssertEqual(try previous(), ["csoc_older"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path))
    }

    func testNewBotWhoseKeyCanNotBeSavedSaysSoBesideTheKeyAndNamesTheHooksBot() async throws {
        _ = try saveTheHooksKey()
        serveNewBot()
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        let social = try signedInStore()
        await social.refresh()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        let issued = try XCTUnwrap(social.issuedAgent)
        let unsaved = try XCTUnwrap(social.unsavedBotKey)
        XCTAssertEqual(unsaved.hooksBot, "Chad_DePue_bot", "The bot whose key the hooks still hold")
        XCTAssertEqual(BotCredentialSheet.unsavedLine(unsaved), "Couldn't save this key, so your agents still use "
                       + "Chad_DePue_bot.", "Connect on the new bot would revoke the key the agents use, so it isn't offered")
        XCTAssertEqual(BotCredentialSheet.unsavedLine(.init(hooksBot: nil)), "Couldn't save this key for your agents.")
        let host = SheetHost(BotCredentialSheet(issued: issued, endpoint: social.endpoint, unsaved: unsaved, done: {}),
                             size: CGSize(width: 480, height: 400))
        let saved = SheetHost(BotCredentialSheet(issued: issued, endpoint: social.endpoint, done: {}),
                              size: CGSize(width: 480, height: 400))
        XCTAssertEqual(host.view.fittingSize.height, saved.view.fittingSize.height + 8 + 16, accuracy: 2,
                       "One Caption line under the key, 8 below it")
        XCTAssertEqual(host.labels, ["Copy command", "Copy key", "Done"], "The key still copies")
        try host.snapshot("mac-bot-credential-unsaved")

        social.dismissAgentCredential()
        XCTAssertNil(social.unsavedBotKey)
    }

    func testNewBotWhoseRevokeFailsKeepsTheNewKeyAndTheNextKeyCheckRevokesAgain() async throws {
        _ = try saveTheHooksKey()
        serveNewBot()
        server.routes["DELETE /social/v1/credentials"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second")
        XCTAssertEqual(try saved()["api_key"], "csoc_second", "The new key stays")
        XCTAssertEqual(try keyFile.load()?.revoke, ["csoc_older", "csoc_saved"], "Listed for the next try")
        XCTAssertNil(try previous(), "A key of another bot can't be handed over")
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"])

        server.routes["DELETE /social/v1/credentials"] = { _ in (200, #"{"ok":true}"#) }
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        server.routes["GET /social/v1/agents"] = { [second] _ in (200, #"{"agents":[\#(bot),\#(second)]}"#) }
        let kept = try await social.ensureHostedBotKey()
        XCTAssertTrue(kept)
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved", "csoc_older", "csoc_saved"])
        XCTAssertNil(try keyFile.load()?.revoke)
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
        XCTAssertTrue(mints.isEmpty)
    }

    func testNewBotKeepsListedOnlyTheKeysTheServerDidNotRevoke() async throws {
        _ = try saveTheHooksKey()
        serveNewBot()
        server.routes["DELETE /social/v1/credentials"] = { body in
            body["api_key"] as? String == "csoc_older" ? (404, #"{"error":"not found"}"#) : (503, #"{"error":"unavailable"}"#)
        }
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())
        XCTAssertEqual(try keyFile.load()?.revoke, ["csoc_saved"], "A key the server no longer knows counts as revoked")
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
    }

    /// A key file that names no account, as an older Cowchat wrote it, isn't known to be this account's: New bot's key
    /// takes its place, and its key is neither sent to the server nor listed to revoke.
    func testNewBotLeavesAKeyThatNamesNoAccount() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy: [String: Any] = ["url": server.endpoint.absoluteString, "api_key": "csoc_legacy", "kind": "mint_only"]
        try JSONSerialization.data(withJSONObject: legacy).write(to: folder.appendingPathComponent("hosted-bot.json"))
        XCTAssertNil(try keyFile.load()?.accountID)
        serveNewBot()
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second")
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
        XCTAssertTrue(revocations.isEmpty, "Its key isn't sent to the server")
        XCTAssertNil(try keyFile.load()?.revoke, "Nor listed to revoke")
    }

    /// The same account's key from another server: this server didn't issue it, so New bot neither sends it here nor
    /// lists it to revoke here.
    func testNewBotLeavesTheSameAccountsKeyFromAnotherServer() async throws {
        try save(key: "csoc_elsewhere", url: "wss://elsewhere.example/ws", expiresIn: 20, previous: ["csoc_elsewhere_old"])
        serveNewBot()
        let social = try signedInStore()
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())

        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second")
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
        XCTAssertEqual(try saved()["url"], server.endpoint.absoluteString)
        XCTAssertTrue(revocations.isEmpty, "Neither key is sent to this server")
        XCTAssertNil(try keyFile.load()?.revoke, "Nor listed to revoke here")
    }

    func testARenewalKeepsTheKeysStillToRevokeAndSignOutRevokesThem() async throws {
        try keyFile.save(apiKey: "csoc_second", endpoint: server.endpoint, accountID: "me", agentID: "bot",
                         expiresAt: RFC3339.string(Date().addingTimeInterval(3 * 86_400)), revoke: ["csoc_gone"])
        server.routes["DELETE /social/v1/credentials"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let social = try signedInStore()
        _ = try await social.ensureHostedBotKey()
        XCTAssertEqual(try saved()["api_key"], "csoc_new1", "Renewed")
        XCTAssertEqual(try keyFile.load()?.revoke, ["csoc_gone"], "Still to revoke")

        server.routes["DELETE /social/v1/credentials"] = { _ in (200, #"{"ok":true}"#) }
        await social.signOut()
        XCTAssertNil(try keyFile.load())
        XCTAssertTrue(Set(revoked).isSuperset(of: ["csoc_gone", "csoc_new1"]), "Sign-out revokes every key the file held")
    }

    func testConnectOnAnotherBotAlsoRevokesTheKeysStillToRevoke() async throws {
        try keyFile.save(apiKey: "csoc_second", endpoint: server.endpoint, accountID: "me", agentID: "second",
                         expiresAt: "2099-01-01T00:00:00+00:00", revoke: ["csoc_gone"])
        let social = try signedInStore()
        await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot"))
        XCTAssertEqual(revoked, ["csoc_gone", "csoc_second"])
        XCTAssertEqual(try saved()["api_key"], "csoc_new1")
        XCTAssertNil(try keyFile.load()?.revoke)
    }

    // MARK: The switch's warning (Mac fixes, F1)

    /// Serves the account with two bots, Chad_DePue_bot and Second, so a refresh lists both by name.
    private func serveTheAccount() {
        server.routes["GET /social/v1/agents"] = { [second] _ in
            (200, #"{"agents":[{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true},\#(second)]}"#)
        }
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["POST /social/v1/agents/second/credentials"] = { [second] _ in
            (200, #"{"agent":\#(second),"api_key":"csoc_second","expires_at":"2099-01-01T00:00:00+00:00"}"#)
        }
    }

    /// Whether New bot or Connect disconnects this Mac's sessions comes from the saved key, with or without its bot's
    /// name: nothing saved changes nothing, Connect on the saved key's bot keeps it, and anything else replaces it.
    /// Another account's key is refused, so it changes nothing either.
    func testWhatNewBotAndConnectDoToTheSavedKey() async throws {
        serveTheAccount()
        let social = try signedInStore()
        XCTAssertEqual(social.hooksKeyChange(), .none, "No key saved")
        XCTAssertEqual(social.hooksKeyChange(connecting: "bot"), .none)
        XCTAssertNil(social.hooksBot)

        try save(key: "csoc_saved", expiresIn: 20)
        XCTAssertEqual(social.hooksKeyChange(connecting: "bot"), .keeps, "The same bot")
        XCTAssertEqual(social.hooksKeyChange(connecting: "second"), .replaces(bot: nil, key: "csoc_saved"),
                       "Its name isn't known yet")
        XCTAssertEqual(social.hooksKeyChange(), .replaces(bot: nil, key: "csoc_saved"))
        await social.refresh()
        XCTAssertEqual(social.hooksKeyChange(connecting: "second"), .replaces(bot: "Chad_DePue_bot", key: "csoc_saved"))
        XCTAssertEqual(social.hooksKeyChange(), .replaces(bot: "Chad_DePue_bot", key: "csoc_saved"))
        XCTAssertEqual(social.hooksBot, "Chad_DePue_bot", "The bot Settings › Bots names")

        try saveAKeyThatNamesNoAccount()
        XCTAssertEqual(social.hooksKeyChange(connecting: "bot"), .replaces(bot: nil, key: "csoc_legacy"),
                       "Connect replaces it")
        XCTAssertEqual(social.hooksKeyChange(), .replaces(bot: nil, key: "csoc_legacy"), "New bot replaces it")
        XCTAssertNil(social.hooksBot)
        try saveThisAccountsKeyFromAnotherServer()
        XCTAssertEqual(social.hooksKeyChange(connecting: "bot"), .replaces(bot: nil, key: "csoc_elsewhere"))
        try save(key: "csoc_theirs", account: "someone-else", expiresIn: 20)
        XCTAssertEqual(social.hooksKeyChange(), .none, "Another account's key is refused, not replaced")
    }

    /// The warning names the bot, or this Mac's current bot when its name isn't known, and says what restarting does.
    func testTheSwitchWarning() {
        XCTAssertEqual(BotSwitch.warning(replacing: "Chad_DePue_bot"),
                       "Sessions using Chad_DePue_bot will disconnect from Cowchat. Restarting a session gives it a new "
                        + "Cowchat session, and you'll need to add it to shared rooms again.")
        XCTAssertEqual(BotSwitch.warning(replacing: nil),
                       "Sessions using this Mac's current bot will disconnect from Cowchat. Restarting a session gives it "
                        + "a new Cowchat session, and you'll need to add it to shared rooms again.")
    }

    private func newBotSheet(_ social: SocialStore, cancel: @escaping () -> Void = {}) -> SheetHost<NewBotSheet> {
        SheetHost(NewBotSheet(social: social, cancel: cancel), size: CGSize(width: 480, height: 300))
    }

    /// Types `name` into New bot's field, which then has the keyboard.
    private func type(_ name: String, in host: SheetHost<NewBotSheet>) throws {
        func field(_ view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(field).first
        }
        XCTAssertTrue(host.window.makeFirstResponder(try XCTUnwrap(field(host.view), "The name field")))
        for character in name { host.window.pressKey(String(character), code: 0) }
        host.settle()
    }

    private var newBots: [AccountServer.Call] { server.calls("POST", "/social/v1/agents") }

    /// With nothing saved, New bot's button reads Create and Return creates.
    func testNewBotWithNothingToReplaceCreatesOnReturn() async throws {
        serveNewBot()
        let host = newBotSheet(try signedInStore())
        XCTAssertFalse(host.labels.contains("Switch bot"))
        try type("Second", in: host)
        XCTAssertTrue(try host.action("Create bot").isEnabled)
        host.window.pressKey("\r", code: 36)
        for _ in 0..<200 where newBots.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(newBots.count, 1)
    }

    /// With a key saved, New bot's button reads Switch bot, over the warning. Neither Return, in the field or the
    /// sheet, nor Escape nor Cancel makes the bot; Switch bot does.
    func testNewBotThatReplacesTheSavedKeyWaitsForSwitchBot() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        serveNewBot()
        let social = try signedInStore()
        var cancelled = 0
        let host = newBotSheet(social) { cancelled += 1 }
        XCTAssertEqual(social.hooksKeyChange(), .replaces(bot: nil, key: "csoc_saved"), "What the sheet's warning reads")
        XCTAssertFalse(host.labels.contains("Create bot"))
        try type("Second", in: host)
        XCTAssertTrue(try host.action("Switch bot").isEnabled)
        try host.snapshot("new-bot-switch-unnamed")

        host.window.pressKey("\r", code: 36)
        host.pressReturn()
        host.window.pressKey("\u{1b}", code: 53)
        try host.press("Cancel")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(cancelled, 2, "Escape and Cancel")
        XCTAssertTrue(newBots.isEmpty, "Neither Return nor Cancel makes the bot")
        XCTAssertTrue(revocations.isEmpty)

        try host.press("Switch bot")
        for _ in 0..<200 where social.issuedAgent == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(newBots.count, 1)
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second")
    }

    /// Settings › Bots for an account with two bots, Chad_DePue_bot, whose key is saved, and Second.
    private func botSettings() async throws -> (SocialStore, SheetHost<BotSettings>) {
        try save(key: "csoc_saved", expiresIn: 20)
        serveTheAccount()
        let social = try signedInStore()
        await social.refresh()
        XCTAssertEqual(social.listedBots.map(\.id), ["bot", "second"])
        let host = SheetHost(BotSettings(social: social), size: CGSize(width: 600, height: 400))
        host.orderIn()
        return (social, host)
    }

    /// The labels of the buttons in the sheet over Settings, or nil with no sheet.
    private func sheetLabels(over host: SheetHost<BotSettings>) -> [String]? {
        host.window.attachedSheet?.contentView.map { SheetHost<BotSettings>.actionViews(in: $0).map(\.label) }
    }

    private func pressInTheSheet(_ label: String, over host: SheetHost<BotSettings>) throws {
        let content = try XCTUnwrap(host.window.attachedSheet?.contentView, "No sheet")
        let button = try XCTUnwrap(SheetHost<BotSettings>.actionViews(in: content).first { $0.label == label },
                                   "No \(label) in the sheet")
        XCTAssertTrue(button.accessibilityPerformPress())
        host.settle()
    }

    private func waitForTheSheet(over host: SheetHost<BotSettings>, showing label: String) async throws {
        for _ in 0..<100 where !(sheetLabels(over: host)?.contains(label) ?? false) {
            host.settle(for: 0.02)
        }
        XCTAssertTrue(sheetLabels(over: host)?.contains(label) ?? false, "\(String(describing: sheetLabels(over: host)))")
    }

    /// Connect on the bot this Mac's sessions use goes ahead with no warning, as before, and shows its key.
    func testSettingsConnectOnTheSessionsBotDoesNotWarn() async throws {
        let (social, host) = try await botSettings()
        try host.press("Connect Chad_DePue_bot")
        for _ in 0..<200 where social.issuedAgent == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(mints.count, 1, "Connect ran at once")
        XCTAssertTrue(revocations.isEmpty, "Its sessions keep running")
        try await waitForTheSheet(over: host, showing: "Copy key")
        XCTAssertFalse(sheetLabels(over: host)?.contains("Switch bot") ?? true, "No warning")
    }

    /// Connect on another bot asks first. Cancel connects nothing; Switch bot connects it, revoking the saved key, and
    /// its key shows in the same sheet.
    func testSettingsConnectOnAnotherBotWaitsForSwitchBot() async throws {
        let (social, host) = try await botSettings()
        try host.snapshot("settings-bots")
        let second = try XCTUnwrap(social.listedBots.last)
        try SheetHost(SwitchBotSheet(social: social, bot: second, warned: social.hooksKeyChange(connecting: second.id),
                                     cancel: {}),
                      size: CGSize(width: 480, height: 220)).snapshot("connect-switch-bot")
        try SheetHost(NewBotSheet(social: social, cancel: {}), size: CGSize(width: 480, height: 260))
            .snapshot("new-bot-switch")
        try host.press("Connect Second")
        try await waitForTheSheet(over: host, showing: "Switch bot")
        try pressInTheSheet("Cancel", over: host)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(server.calls("POST", "/social/v1/agents/second/credentials").isEmpty, "Cancel connects nothing")
        XCTAssertTrue(revocations.isEmpty)

        try host.press("Connect Second")
        try await waitForTheSheet(over: host, showing: "Switch bot")
        try pressInTheSheet("Switch bot", over: host)
        for _ in 0..<200 where social.issuedAgent == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(server.calls("POST", "/social/v1/agents/second/credentials").count, 1)
        XCTAssertEqual(revoked, ["csoc_saved"])
        XCTAssertEqual(social.issuedAgent?.apiKey, "csoc_second")
        try await waitForTheSheet(over: host, showing: "Copy key")
    }

    /// A key saved while New bot is open, as the launch's key check saves one, isn't replaced by Create, which the sheet
    /// showed with no warning: nothing changes, and the sheet then warns and reads Switch bot, which goes ahead.
    func testAKeySavedWhileNewBotIsOpenWaitsForTheWarning() async throws {
        serveTheAccount()
        serveNewBot()
        let social = try signedInStore()
        let host = newBotSheet(social)
        try type("Second", in: host)
        XCTAssertTrue(try host.action("Create bot").isEnabled, "Nothing to replace as the sheet opened")

        try save(key: "csoc_saved", expiresIn: 20)
        try host.press("Create bot")
        for _ in 0..<200 where server.calls("GET", "/social/v1/me").isEmpty || social.busy {
            host.settle(for: 0.01)
            try await Task.sleep(for: .milliseconds(5))
        }
        host.settle()
        XCTAssertEqual(server.calls("GET", "/social/v1/me").count, 1, "Create ran, then refreshed the account")
        XCTAssertTrue(newBots.isEmpty, "Create made no bot")
        XCTAssertTrue(revocations.isEmpty)
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_saved", "The saved key stays")
        XCTAssertTrue(try host.action("Switch bot").isEnabled, "The sheet warns instead")

        try host.press("Switch bot")
        for _ in 0..<200 where social.issuedAgent == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(newBots.count, 1)
        XCTAssertEqual(revoked, ["csoc_saved"])
    }

    /// Connect on the bot this Mac's sessions use waits for a key check under way. When that check finds another bot's
    /// key saved meanwhile, Connect, which would replace it, changes nothing, and Settings asks first.
    func testAConnectThatFindsAnotherBotsKeyByItsTurnAsksFirst() async throws {
        let (social, host) = try await botSettings()
        let lists = server.calls("GET", "/social/v1/agents").count
        server.hold("GET /social/v1/agents")
        let check = Task { try await social.ensureHostedBotKey() }
        try await until { self.server.calls("GET", "/social/v1/agents").count > lists }
        try host.press("Connect Chad_DePue_bot")
        try await Task.sleep(for: .milliseconds(50))
        try save(key: "csoc_other", bot: "second", expiresIn: 20)
        server.release("GET /social/v1/agents")
        _ = try await check.value

        for _ in 0..<200 where !(sheetLabels(over: host)?.contains("Switch bot") ?? false) {
            host.settle(for: 0.01)
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(sheetLabels(over: host), ["Cancel", "Switch bot"], "Settings asks first")
        XCTAssertTrue(mints.isEmpty, "Connect minted nothing")
        XCTAssertTrue(revocations.isEmpty, "The other bot's key stays")
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_other")
        XCTAssertNil(social.issuedAgent)
    }

    /// Switch bot warned about one key, and another was saved before Connect ran: Connect changes nothing and gives back
    /// the change to warn about, which then goes ahead. New bot does the same.
    func testConnectAndNewBotRefuseAKeyTheyDidntWarnAbout() async throws {
        serveTheAccount()
        serveNewBot()
        try save(key: "csoc_saved", expiresIn: 20)
        let social = try signedInStore()
        let warned = social.hooksKeyChange(connecting: "second")
        try save(key: "csoc_other", bot: "third", expiresIn: 20)
        let refused = await social.connectAgent("second", warned: warned)
        XCTAssertEqual(refused, .replaces(bot: nil, key: "csoc_other"))
        XCTAssertTrue(server.calls("POST", "/social/v1/agents/second/credentials").isEmpty)
        XCTAssertTrue(revocations.isEmpty)
        XCTAssertNil(social.issuedAgent)

        let made = await social.createAgent(name: "Second", warned: warned)
        XCTAssertEqual(made, .replaces(bot: nil, key: "csoc_other"))
        XCTAssertTrue(newBots.isEmpty)

        let switched = await social.connectAgent("second", warned: try XCTUnwrap(refused))
        XCTAssertNil(switched)
        XCTAssertEqual(server.calls("POST", "/social/v1/agents/second/credentials").count, 1)
        XCTAssertEqual(revoked, ["csoc_other"])
    }

    /// New bot with its warning and a name typed, over Settings › Agents, over the main window at its narrowest,
    /// 900 × 740 (Mac fixes, F1). Settings is the window's sheet and New bot is Settings' sheet, each drawn where AppKit
    /// placed it, with a plain shadow in place of the system's. Saved as `new-bot-switch-narrow` when
    /// `COWCHAT_SHEET_SNAPSHOTS` names a folder.
    func testNewBotOverSettingsAtTheNarrowWindow() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        serveTheAccount()
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        await workspace.social.refresh()
        let main = SheetHost(Color.clear
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(SemanticColor.surface500)
                                .sheet(isPresented: .constant(true)) {
                                    SettingsView(isPresented: .constant(true))
                                        .environmentObject(SoftwareUpdater())
                                        .environmentObject(workspace)
                                        .environmentObject(workspace.local)
                                },
                             size: CGSize(width: 900, height: 740))
        main.orderIn()
        func sheet(over window: NSWindow) async throws -> NSWindow {
            for _ in 0..<100 where window.attachedSheet == nil {
                main.settle(for: 0.02)
                try await Task.sleep(for: .milliseconds(5))
            }
            return try XCTUnwrap(window.attachedSheet, "No sheet")
        }
        func press(_ label: String, in window: NSWindow) throws {
            let content = try XCTUnwrap(window.contentView)
            let button = try XCTUnwrap(SheetHost<EmptyView>.actionViews(in: content).first { $0.label == label },
                                       "No \(label) in \(SheetHost<EmptyView>.actionViews(in: content).map(\.label))")
            XCTAssertTrue(button.accessibilityPerformPress())
            main.settle()
        }
        let settings = try await sheet(over: main.window)
        try press("Agents", in: settings)
        try press("New bot", in: settings)
        let newBot = try await sheet(over: settings)
        func field(_ view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(field).first
        }
        XCTAssertTrue(newBot.makeFirstResponder(try XCTUnwrap(field(try XCTUnwrap(newBot.contentView)))))
        for character in "Release notes" { newBot.pressKey(String(character), code: 0) }
        main.settle()
        let labels = SheetHost<EmptyView>.actionViews(in: try XCTUnwrap(newBot.contentView)).map(\.label)
        XCTAssertEqual(labels, ["Cancel", "Switch bot"], "The warning's sheet")
        XCTAssertLessThanOrEqual(settings.frame.width, main.window.frame.width, "Settings fits the narrow window")
        XCTAssertLessThanOrEqual(newBot.frame.width, settings.frame.width, "New bot fits over Settings")
        try snapshot("new-bot-switch-narrow", windows: [main.window, settings, newBot])
    }

    /// Draws `windows`, the first with the sheets attached to it, as one picture of the first's size, in light and
    /// dark, into the folder `COWCHAT_SHEET_SNAPSHOTS` names.
    private func snapshot(_ name: String, windows: [NSWindow]) throws {
        guard let folder = ProcessInfo.processInfo.environment["COWCHAT_SHEET_SNAPSHOTS"],
              let base = windows.first?.frame else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            windows.forEach { $0.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            let scale = windows.first?.backingScaleFactor ?? 2
            let canvas = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(base.width * scale), pixelsHigh: Int(base.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            canvas.size = base.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
            for (index, window) in windows.enumerated() {
                guard let view = window.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let frame = CGRect(x: window.frame.minX - base.minX, y: window.frame.minY - base.minY,
                                   width: view.bounds.width, height: view.bounds.height)
                NSGraphicsContext.saveGraphicsState()
                if index > 0 {
                    let shadow = NSShadow()
                    shadow.shadowBlurRadius = 24
                    shadow.shadowOffset = NSSize(width: 0, height: -6)
                    shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.5 : 0.18)
                    shadow.set()
                }
                bitmap.draw(in: frame)
                NSGraphicsContext.restoreGraphicsState()
            }
            NSGraphicsContext.restoreGraphicsState()
            try XCTUnwrap(canvas.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent(name + (dark ? "-dark" : "") + ".png"))
        }
        windows.forEach { $0.appearance = nil }
    }

    /// New bot opens with its name empty, where it offered the setup bot's name, which the server refuses.
    func testNewBotOpensEmpty() throws {
        let host = SheetHost(NewBotSheet(social: try signedInStore(), cancel: {}), size: CGSize(width: 480, height: 300))
        XCTAssertEqual(try host.action("Create bot").isEnabled, false)
    }

    /// Settings › Agents and People…'s "Add an agent" leave out the bot setup made, whose key the app keeps for the
    /// hooks. A bot setup reused, and any bot when the server doesn't say, stays listed.
    func testTheBotSetupMadeIsLeftOutOfTheListsAndAReusedBotStaysListed() async throws {
        let bot = #"{"id":"bot","owner_id":"me","name":"Chad_DePue_bot","discoverable":true}"#
        let mine = #"{"id":"mine","owner_id":"me","name":"Release bot","discoverable":true}"#
        server.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[\#(bot),\#(mine)]}"#) }
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"],"setup_version":1}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        func setup(_ field: String) -> String {
            #"{"setup":{"agent_id":"bot","agent_name":"Chad_DePue_bot","agent":\#(bot),"bot_admitted":false\#(field)}}"#
        }
        for (field, listed) in [(#","bot_created":true"#, ["mine"]), (#","bot_created":false"#, ["bot", "mine"]),
                                ("", ["bot", "mine"])] {
            server.routes["GET /social/v1/setup"] = { _ in (200, setup(field)) }
            let social = try signedInStore()
            await social.refresh()
            XCTAssertEqual(social.listedBots.map(\.id), listed, "Setup's reply \(field)")
            XCTAssertEqual(social.agents.count, 2, "The account still has both")
        }

        // First run's setup, which makes the bot.
        server.routes["POST /social/v1/setup"] = { _ in (200, setup(#","bot_created":true"#)) }
        let social = try signedInStore()
        await social.loadSetup()
        _ = await social.establishSetup(displayName: "Chad DePue")
        await social.refresh()
        XCTAssertEqual(social.listedBots.map(\.id), ["mine"])
        await social.signOut()
        XCTAssertNil(social.managedBotID)
    }

    // MARK: One key change at a time

    func testAConnectDuringARenewalWaitsForItAndStartsFromTheRenewedKey() async throws {
        try save(key: "csoc_saved", expiresIn: 3)
        let social = try signedInStore()
        server.hold("POST /social/v1/agents/bot/credentials")
        let renewal = Task { try await social.ensureHostedBotKey() }
        try await until { self.mints.count == 1 }
        let connect = Task { await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot")) }
        try await Task.sleep(for: .milliseconds(200))
        server.release("POST /social/v1/agents/bot/credentials")
        _ = try await renewal.value
        await connect.value
        try assertEveryKeyIsAccountedFor(startingFrom: "csoc_saved")
        XCTAssertEqual(social.issuedAgent?.apiKey, try saved()["api_key"], "Connect's key is the saved one")
    }

    func testARenewalDuringAConnectWaitsForItAndKeepsTheConnectsKey() async throws {
        try save(key: "csoc_saved", expiresIn: 3)
        let social = try signedInStore()
        server.hold("POST /social/v1/agents/bot/credentials")
        let connect = Task { await social.connectAgent("bot", warned: social.hooksKeyChange(connecting: "bot")) }
        try await until { self.mints.count == 1 }
        let renewal = Task { try await social.ensureHostedBotKey() }
        try await Task.sleep(for: .milliseconds(200))
        server.release("POST /social/v1/agents/bot/credentials")
        await connect.value
        _ = try await renewal.value
        try assertEveryKeyIsAccountedFor(startingFrom: "csoc_saved")
        XCTAssertEqual(try saved()["api_key"], "csoc_new1", "The renewal keeps the key Connect just made")
        XCTAssertEqual(mints.count, 1)
    }

    /// Every key minted, and the one saved at the start, is the saved key, waits in `previous`, or was handed over,
    /// so sign-out can revoke whatever still owns sessions.
    private func assertEveryKeyIsAccountedFor(startingFrom first: String, file: StaticString = #filePath,
                                              line: UInt = #line) throws {
        let record = try XCTUnwrap(keyFile.load(), file: file, line: line)
        let handedOver = Set(handovers.compactMap { $0.first ?? nil })
        for key in [first] + (0..<minted).map({ "csoc_new\($0 + 1)" }) {
            XCTAssertTrue(key == record.apiKey || record.previousKeys.contains(key) || handedOver.contains(key),
                          "\(key) is lost", file: file, line: line)
        }
    }

    // MARK: Retrying a handover while the app runs

    func testAFailedHandoverIsTriedAgainWithoutARelaunch() async throws {
        try save(key: "csoc_new", expiresIn: 20, previous: ["csoc_old"])
        var available = false
        server.routes["POST /social/v1/credentials/handover"] = { _ in
            available ? (200, #"{"ok":true}"#) : (503, #"{"error":"unavailable"}"#)
        }
        let social = try signedInStore()
        social.startMonitoring(interval: .milliseconds(10), handoverRetry: .milliseconds(200))
        defer { social.stopMonitoring() }
        try await until { !self.handovers.isEmpty }
        XCTAssertEqual(try previous(), ["csoc_old"])
        available = true
        try await until { (try? self.previous()) == nil }
        XCTAssertNil(try previous(), "The timer tried the handover again")
        XCTAssertEqual(handovers, [["csoc_old", "csoc_new"], ["csoc_old", "csoc_new"]])
        XCTAssertTrue(mints.isEmpty)
        XCTAssertTrue(revocations.isEmpty)
    }

    func testAFailedHandoverIsTriedAgainWhenTheServerAnswersAgain() async throws {
        try save(key: "csoc_new", expiresIn: 20, previous: ["csoc_old"])
        var down = true
        server.routes["GET /social/v1/capabilities"] = { _ in
            if down { throw URLError(.notConnectedToInternet) }
            return (404, #"{"error":"not found"}"#)
        }
        server.routes["POST /social/v1/credentials/handover"] = { _ in
            down ? (503, #"{"error":"unavailable"}"#) : (200, #"{"ok":true}"#)
        }
        let social = try signedInStore()
        social.startMonitoring(interval: .milliseconds(10), handoverRetry: .seconds(600))
        defer { social.stopMonitoring() }
        try await until { !self.handovers.isEmpty }
        try await until { self.server.calls("GET", "/social/v1/capabilities").count >= 5 }
        XCTAssertEqual(handovers.count, 1, "No retry before the interval while the server can't be reached")
        down = false
        try await until { (try? self.previous()) == nil }
        XCTAssertNil(try previous(), "The handover ran again as soon as the server answered")
        XCTAssertEqual(handovers.count, 2)
    }

    // MARK: Retrying a revoke New bot couldn't finish

    /// The key file after a New bot whose revokes failed: the new bot's key, with the keys it replaced still listed.
    private func saveKeysStillToRevoke() throws {
        try keyFile.save(apiKey: "csoc_second", endpoint: server.endpoint, accountID: "me", agentID: "second",
                         expiresAt: "2099-01-01T00:00:00+00:00", revoke: ["csoc_older", "csoc_saved"])
    }

    func testASignedInLaunchRevokesTheKeysNewBotLeftWhateverTheHooksState() async throws {
        try saveKeysStillToRevoke()
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        workspace.start()
        defer { workspace.social.stopMonitoring() }

        try await until { (try? self.keyFile.load()?.revoke) == nil }
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"], "No hooks are connected, and the launch revokes them")
        XCTAssertNil(try keyFile.load()?.revoke)
        XCTAssertEqual(try saved()["api_key"], "csoc_second", "The hooks' key stays")
        XCTAssertTrue(mints.isEmpty)
    }

    func testAKeyNewBotCouldNotRevokeIsRevokedWhenTheServerAnswersAgain() async throws {
        try saveKeysStillToRevoke()
        var down = true
        server.routes["GET /social/v1/capabilities"] = { _ in
            if down { throw URLError(.notConnectedToInternet) }
            return (404, #"{"error":"not found"}"#)
        }
        server.routes["DELETE /social/v1/credentials"] = { _ in
            down ? (503, #"{"error":"unavailable"}"#) : (200, #"{"ok":true}"#)
        }
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        workspace.social.startMonitoring(interval: .milliseconds(10), handoverRetry: .seconds(600))
        workspace.start()
        defer { workspace.social.stopMonitoring() }

        try await until { self.revocations.count == 2 }
        try await until { self.server.calls("GET", "/social/v1/capabilities").count >= 5 }
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"], "The launch tried once, and nothing since while it's down")
        XCTAssertEqual(try keyFile.load()?.revoke, ["csoc_older", "csoc_saved"])
        down = false
        try await until { (try? self.keyFile.load()?.revoke) == nil }
        XCTAssertNil(try keyFile.load()?.revoke, "Revoked as soon as the server answered")
        XCTAssertEqual(revocations.count, 4)
    }

    /// Only the revoke failed, while every poll reached the server, so the server never came back: the next poll that
    /// succeeds revokes the key still listed.
    func testAKeyNewBotCouldNotRevokeIsRevokedAtTheNextSuccessfulRefresh() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        serveNewBot()
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        var revokes = false
        server.routes["DELETE /social/v1/credentials"] = { _ in
            revokes ? (200, #"{"ok":true}"#) : (503, #"{"error":"unavailable"}"#)
        }
        let social = try signedInStore()
        social.startMonitoring(interval: .milliseconds(10), handoverRetry: .seconds(600))
        defer { social.stopMonitoring() }
        try await until { self.server.calls("GET", "/social/v1/rooms").count >= 2 }
        await social.createAgent(name: "Second", warned: social.hooksKeyChange())
        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(try keyFile.load()?.revoke, ["csoc_saved"], "The revoke alone failed")

        revokes = true
        try await until { (try? self.keyFile.load()?.revoke) == nil }
        XCTAssertNil(try keyFile.load()?.revoke, "A later poll revoked it")
        XCTAssertEqual(revoked.last, "csoc_saved")
        XCTAssertEqual(try saved()["api_key"], "csoc_second")
    }

    /// Waits up to two seconds for `condition`.
    private func until(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    // MARK: Another account

    func testARunFromBeforeAnAccountSwitchDoesNotHoldUpTheNextAccountsKey() async throws {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        let social = try signedInStore()
        await social.loadSetup()
        server.hold("GET /social/v1/agents")
        let before = Task { try await social.ensureHostedBotKey() }
        for _ in 0..<500 where server.calls("GET", "/social/v1/agents").isEmpty { try await Task.sleep(for: .milliseconds(2)) }

        await social.signOut()
        try await signIn(social, as: #"{"id":"other","handle":"renzo","display_name":"Renzo Bianchi"}"#)
        XCTAssertEqual(social.account?.id, "other")
        let bot = #"{"id":"bot-other","owner_id":"other","name":"Renzo_bot","discoverable":true}"#
        server.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[\#(bot)]}"#) }
        server.routes["GET /social/v1/setup"] = { _ in
            (200, #"{"setup":{"agent_id":"bot-other","agent_name":"Renzo_bot","agent":\#(bot),"bot_admitted":false}}"#)
        }
        server.routes["POST /social/v1/agents/bot-other/credentials"] = { _ in
            (200, #"{"agent":\#(bot),"api_key":"csoc_other","expires_at":"2099-01-01T00:00:00+00:00"}"#)
        }
        let after = Task { try await social.ensureHostedBotKey() }
        for _ in 0..<500 where server.calls("POST", "/social/v1/agents/bot-other/credentials").isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        server.release("GET /social/v1/agents")
        let stale = try await before.value
        XCTAssertFalse(stale, "The first account's run stops at the switch")
        let written = try await after.value
        XCTAssertTrue(written, "The new account's run doesn't wait on the old one")
        XCTAssertEqual(try saved()["account_id"], "other")
        XCTAssertEqual(try saved()["api_key"], "csoc_other")
    }

    /// Signs `social` in through the browser flow as the account `json` describes.
    private func signIn(_ social: SocialStore, as json: String, on target: AccountServer? = nil) async throws {
        let server = target ?? server!
        var port = 0
        server.routes["POST /auth/social/start"] = { body in
            port = body["callback_port"] as? Int ?? 0
            return (200, #"{"request_id":"request","authorization_url":"https://github.com/login/oauth/authorize","expires_in":600}"#)
        }
        server.routes["POST /auth/social/exchange"] = { _ in
            (200, #"{"status":"complete","device_key":"csoc_other_device","account":\#(json)}"#)
        }
        server.routes["GET /social/v1/me"] = { _ in (200, #"{"account":\#(json),"identities":[]}"#) }
        for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        let code = String(repeating: "b", count: 64)
        let login = social.signIn(provider: "github", open: { _ in
            Task {
                let callback = URL(string: "http://127.0.0.1:\(port)/cowchat/oauth?request_id=request&completion_code=\(code)")!
                _ = try await URLSession.shared.data(from: callback)
            }
            return true
        })
        await login?.value
    }

    // MARK: Work queued before a sign-out

    private let otherAccount = #"{"id":"other","handle":"renzo","display_name":"Renzo Bianchi"}"#

    func testAConnectQueuedBeforeASignOutLeavesTheNextAccountAlone() async throws {
        try save(key: "csoc_a", expiresIn: 3)
        try await assertQueuedWorkLeavesTheNextAccountAlone(first: { _ = try? await $0.ensureHostedBotKey() }, queued: {
            await $0.connectAgent("other-bot", warned: $0.hooksKeyChange(connecting: "other-bot"))
        })
    }

    func testANewBotQueuedBeforeASignOutLeavesTheNextAccountAlone() async throws {
        try save(key: "csoc_a", expiresIn: 3)
        try await assertQueuedWorkLeavesTheNextAccountAlone(first: { _ = try? await $0.ensureHostedBotKey() }, queued: {
            await $0.createAgent(name: "Second", warned: $0.hooksKeyChange())
        })
    }

    func testARenewalQueuedBeforeASignOutLeavesTheNextAccountAlone() async throws {
        try save(key: "csoc_a", expiresIn: 20)
        try await assertQueuedWorkLeavesTheNextAccountAlone(first: {
            await $0.connectAgent("bot", warned: $0.hooksKeyChange(connecting: "bot"))
        }, queued: { _ = try? await $0.ensureHostedBotKey() })
    }

    /// Account A starts `first`, whose mint is held on A's server, and queues `queued` behind it. A signs out, and
    /// account B signs in on another server and saves its key and a session file. Once `first` finishes, the queued
    /// work must not run: B's files stay, A's server never sees B's keys, and B's server hears nothing more.
    private func assertQueuedWorkLeavesTheNextAccountAlone(first: @escaping (SocialStore) async -> Void,
                                                           queued: @escaping (SocialStore) async -> Void) async throws {
        let social = try signedInStore()
        server.hold("POST /social/v1/agents/bot/credentials")
        let running = Task { await first(social) }
        try await until { self.mints.count == 1 }
        let waiting = Task { await queued(social) }
        try await Task.sleep(for: .milliseconds(100))

        await social.signOut()
        let other = AccountServer()
        defer { other.close() }
        other.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        other.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[]}"#) }
        social.configureEndpoint(other.endpoint)
        await social.loadSetup()
        try await signIn(social, as: otherAccount, on: other)
        XCTAssertEqual(social.account?.id, "other")
        try keyFile.save(apiKey: "csoc_b", endpoint: other.endpoint, accountID: "other", agentID: "bot-b",
                         expiresAt: "2099-01-01T00:00:00+00:00")
        let session = folder.appendingPathComponent("sessions/b.json")
        try FileManager.default.createDirectory(at: session.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: session)
        let heardByB = other.calls.count

        server.release("POST /social/v1/agents/bot/credentials")
        await running.value
        await waiting.value
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_b", "B's key file stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path), "B's session files stay")
        XCTAssertFalse(server.calls.contains { call in
            call.key == "csoc_other_device" || call.body.values.contains { $0 as? String == "csoc_b" }
        }, "A's server never sees B's keys")
        XCTAssertEqual(other.calls.count, heardByB, "A's queued work sends nothing to B's server")
    }

    func testASignOutForgetsWhenTheLastAccountTriedAHandover() async throws {
        try save(key: "csoc_a", expiresIn: 20, previous: ["csoc_a_old"])
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["POST /social/v1/credentials/handover"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let social = try signedInStore()
        await social.loadSetup()
        _ = try await social.ensureHostedBotKey()
        XCTAssertEqual(handovers, [["csoc_a_old", "csoc_a"]])

        await social.signOut()
        try await signIn(social, as: otherAccount)
        try keyFile.save(apiKey: "csoc_b", endpoint: server.endpoint, accountID: "other", agentID: "bot-b",
                         expiresAt: "2099-01-01T00:00:00+00:00", previous: ["csoc_b_old"])
        server.routes["POST /social/v1/credentials/handover"] = { _ in (200, #"{"ok":true}"#) }
        social.startMonitoring(interval: .milliseconds(10), handoverRetry: .seconds(600))
        defer { social.stopMonitoring() }
        try await until { self.handovers.contains(["csoc_b_old", "csoc_b"]) }
        XCTAssertTrue(handovers.contains(["csoc_b_old", "csoc_b"]), "B's handover doesn't wait 10 minutes after A's")
    }

    // MARK: Sign-out

    func testSignOutClearsLocalCredentialsFirstWhenTheServerIsUnreachable() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        let sessions = folder.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        server.routes["DELETE /social/v1/credentials"] = { _ in throw URLError(.notConnectedToInternet) }
        server.routes["POST /social/v1/logout"] = { _ in throw URLError(.notConnectedToInternet) }
        let credentials = try AccountCredentials.signedIn(me, endpoint: server.endpoint)
        let social = try signedInStore(credentials: credentials)
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(credentials.values["cowchat-social-session-v1"])
        XCTAssertNil(try keyFile.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions.path))
        XCTAssertEqual(revocations.first?.body["api_key"] as? String, "csoc_saved", "Revocation is still tried")
        XCTAssertTrue(social.errorMessage?.hasPrefix("Signed out on this Mac.") == true)
    }

    /// Sign-out that can't delete the key file still sends its keys to be revoked, since they were read before the file
    /// was to go. Once they are, the line names the file that stayed once, with no system sentence naming it again,
    /// and says nothing more is needed.
    func testSignOutRevokesTheKeysItCouldNotDelete() async throws {
        try keyFile.save(apiKey: "csoc_saved", endpoint: server.endpoint, accountID: "me", agentID: "bot",
                         expiresAt: "2099-01-01T00:00:00+00:00", previous: ["csoc_older"])
        let social = try signedInStore()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        await social.signOut()

        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_saved", "The file stayed")
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"], "Its keys are revoked all the same")
        XCTAssertEqual(social.errorMessage, "Signed out on this Mac, but couldn't delete ~/.cowchat/hosted-bot.json. Your "
                       + "agents' key was revoked, so nothing more is needed.")
    }

    /// A key file sign-out can't delete, with a server that can't revoke its keys, leaves a key the hooks can still
    /// use. The line says so whether or not the keys could be kept for the next sign-in, which a read-only `~/.cowchat`
    /// stops too.
    func testASignOutThatCanNeitherDeleteTheKeyFileNorRevokeItsKeySaysTheKeyMayStillWork() async throws {
        try keyFile.save(apiKey: "csoc_saved", endpoint: server.endpoint, accountID: "me", agentID: "bot",
                         expiresAt: "2099-01-01T00:00:00+00:00", previous: ["csoc_older"])
        server.routes["DELETE /social/v1/credentials"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let line = "Signed out on this Mac, but couldn't delete ~/.cowchat/hosted-bot.json or revoke your agents' key. "
            + "It may still work, but it stops working within 30 days."
        let readOnly = try signedInStore()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)

        await readOnly.signOut()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(readOnly.phase, .signedOut)
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_saved", "The file stayed")
        XCTAssertEqual(revoked, ["csoc_older", "csoc_saved"], "Its keys were sent to be revoked")
        XCTAssertEqual(keyFile.signedOutKeys(endpoint: server.endpoint, accountID: "me"), [], "Nor could they be kept")
        XCTAssertEqual(readOnly.errorMessage, line)

        // The file alone can't be deleted, so the keys are kept for the next sign-in, but the hooks still have them.
        let path = folder.appendingPathComponent("hosted-bot.json").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path) }
        let locked = try signedInStore()

        await locked.signOut()

        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_saved", "The file stayed")
        XCTAssertEqual(keyFile.signedOutKeys(endpoint: server.endpoint, accountID: "me"), ["csoc_older", "csoc_saved"])
        XCTAssertEqual(locked.errorMessage, line)
    }

    /// A key file sign-out can't read or decode still goes, so the hooks stop, but its keys are unknown and none is
    /// revoked, so the line says the key may still work.
    func testASignOutThatCanNotReadTheKeyFileRemovesItAndSaysTheKeyMayStillWork() async throws {
        let file = folder.appendingPathComponent("hosted-bot.json")
        for unreadable in ["can't be read", "can't be decoded"] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if unreadable == "can't be read" {
                try keyFile.save(apiKey: "csoc_saved", endpoint: server.endpoint, accountID: "me", agentID: "bot")
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            } else {
                try Data("{\"api_key\":".utf8).write(to: file)
            }
            XCTAssertThrowsError(try keyFile.load(), unreadable)
            let social = try signedInStore()

            await social.signOut()

            XCTAssertEqual(social.phase, .signedOut)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The file goes when it \(unreadable)")
            XCTAssertEqual(revocations.count, 0, "No key is known to send")
            XCTAssertEqual(social.errorMessage, "Signed out on this Mac, but couldn't read your agents' key to revoke "
                           + "it. It may still work, but it stops working within 30 days.", unreadable)
        }
    }

    /// Sign-out whose server can't revoke the keys, and which can't keep them for the next sign-in, says the key may
    /// still work until it stops when it expires, rather than promising a retry.
    func testASignOutThatCanNotKeepTheKeysForLaterSaysWhenTheyStopWorking() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        server.routes["DELETE /social/v1/credentials"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let kept = folder.appendingPathComponent("hosted-bot-revoke.json")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let social = try signedInStore()

        await social.signOut()

        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(try keyFile.load(), "The hooks' key left")
        XCTAssertEqual(revocations.count, 1)
        XCTAssertEqual(keyFile.signedOutKeys(endpoint: server.endpoint, accountID: "me"), [], "Nothing was kept")
        XCTAssertEqual(social.errorMessage, "Signed out on this Mac, but the server couldn't revoke your agents' key. It "
                       + "may still work, but it stops working within 30 days.")
    }

    /// Sign-out while the server can't revoke the hooks' keys: the key file and the session files still go at once, so
    /// the hooks stop, and the keys wait in a private file of their own, with their account and server, until the
    /// account signs in again on this server and a refresh revokes them (Codex final review 2, finding 2).
    func testKeysASignOutCouldNotRevokeAreRevokedWhenTheAccountSignsInAgain() async throws {
        try keyFile.save(apiKey: "csoc_saved", endpoint: server.endpoint, accountID: "me", agentID: "bot",
                         expiresAt: "2099-01-01T00:00:00+00:00", previous: ["csoc_older"], revoke: ["csoc_gone"])
        let sessions = folder.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["github"]}"#) }
        server.routes["DELETE /social/v1/credentials"] = { _ in (503, #"{"error":"unavailable"}"#) }
        let social = try signedInStore()
        await social.loadSetup()

        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(try keyFile.load(), "The hooks' key leaves at once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions.path), "So do the session files")
        XCTAssertEqual(revoked, ["csoc_gone", "csoc_older", "csoc_saved"])
        XCTAssertEqual(social.errorMessage, "Signed out on this Mac. The server couldn't revoke your agents' key yet, so "
                       + "Cowchat will try again when you sign in.", "Once the keys are kept for that")
        let kept = folder.appendingPathComponent("hosted-bot-revoke.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: kept.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, "Private to the user")
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: kept)) as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first.map { Set($0.keys) }, ["url", "account_id", "revoke"], "Only the keys to revoke")
        XCTAssertEqual(entries.first?["url"] as? String, server.endpoint.absoluteString)
        XCTAssertEqual(entries.first?["account_id"] as? String, "me")
        XCTAssertEqual(entries.first?["revoke"] as? [String], ["csoc_gone", "csoc_older", "csoc_saved"])

        server.routes["DELETE /social/v1/credentials"] = { _ in (200, #"{"ok":true}"#) }
        try await signIn(social, as: #"{"id":"me","handle":"chad","display_name":"Chad DePue"}"#)
        XCTAssertEqual(social.account?.id, "me")
        social.startMonitoring(interval: .milliseconds(10), handoverRetry: .seconds(600))
        defer { social.stopMonitoring() }
        try await until { !FileManager.default.fileExists(atPath: kept.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "The file goes once the server revoked them")
        XCTAssertEqual(Array(revoked.dropFirst(3)), ["csoc_gone", "csoc_older", "csoc_saved"])
        XCTAssertTrue(revocations.dropFirst(3).allSatisfy { $0.key == "csoc_other_device" }, "Sent with the new sign-in")
    }

    /// The keys a sign-out left are revoked only for the account and server they were kept for: a signed-in launch
    /// revokes this account's on this server, and leaves another account's and this account's on another server.
    func testASignedInLaunchRevokesOnlyThisAccountsSignedOutKeysOnThisServer() async throws {
        let entries: [[String: Any]] = [
            ["url": server.endpoint.absoluteString, "account_id": "someone-else", "revoke": ["csoc_theirs"]],
            ["url": "wss://elsewhere.example/ws", "account_id": "me", "revoke": ["csoc_elsewhere"]],
            ["url": server.endpoint.absoluteString, "account_id": "me", "revoke": ["csoc_mine"]],
        ]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("hosted-bot-revoke.json")
        try JSONSerialization.data(withJSONObject: entries).write(to: kept)
        func left() -> [[String]]? {
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: kept)) as? [[String: Any]])?
                .compactMap { $0["revoke"] as? [String] }
        }
        let workspace = try workspace(installer: FixtureAgentHookInstaller())
        workspace.start()
        defer { workspace.social.stopMonitoring() }

        try await until { left()?.count == 2 }
        XCTAssertEqual(revoked, ["csoc_mine"])
        XCTAssertEqual(left(), [["csoc_theirs"], ["csoc_elsewhere"]])
    }

    func testSignOutCountsAnUnknownKeyAsRevoked() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        server.routes["DELETE /social/v1/credentials"] = { _ in (404, #"{"error":"not found"}"#) }
        let social = try signedInStore()
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(social.errorMessage)
    }

    func testSignOutLeavesAnotherAccountsKey() async throws {
        try save(key: "csoc_theirs", account: "someone-else", expiresIn: 20)
        let social = try signedInStore()
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_theirs")
        XCTAssertTrue(revocations.isEmpty)
    }

    /// A key file that names no account isn't known to be this account's, so sign-out removes it and its sessions
    /// without sending its key to the server.
    func testSignOutRemovesAKeyThatNamesNoAccountWithoutSendingIt() async throws {
        try saveAKeyThatNamesNoAccount()
        let session = try saveASession()
        let social = try signedInStore()
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "Its key isn't sent to the server")
        XCTAssertNil(try keyFile.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    /// This account's key from another server wasn't issued by this one, so sign-out removes it and its sessions
    /// without sending its keys here.
    func testSignOutRemovesThisAccountsKeyFromAnotherServerWithoutSendingIt() async throws {
        try saveThisAccountsKeyFromAnotherServer()
        let session = try saveASession()
        let social = try signedInStore()
        await social.signOut()
        XCTAssertEqual(social.phase, .signedOut)
        XCTAssertNil(social.errorMessage)
        XCTAssertTrue(revocations.isEmpty, "Neither key is sent to this server")
        XCTAssertNil(try keyFile.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    func testASignOutTheKeychainRefusesKeepsThePersonSignedInAndInTheApp() async throws {
        try save(key: "csoc_saved", expiresIn: 20)
        let credentials = try AccountCredentials.signedIn(me, endpoint: server.endpoint)
        credentials.failsToForget = true
        let workspace = try workspace(installer: FixtureAgentHookInstaller(), credentials: credentials)
        workspace.firstRun.step = .ready
        await workspace.signOut()
        XCTAssertEqual(workspace.social.phase, .signedIn)
        XCTAssertEqual(workspace.firstRun.step, .ready, "First run starts over only once signed out")
        XCTAssertEqual(try keyFile.load()?.apiKey, "csoc_saved")
        XCTAssertTrue(server.calls.isEmpty)
    }

    // MARK: Helpers

    /// A key file as an older Cowchat wrote it, which names no account.
    private func saveAKeyThatNamesNoAccount() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy: [String: Any] = ["url": server.endpoint.absoluteString, "api_key": "csoc_legacy", "kind": "mint_only"]
        try JSONSerialization.data(withJSONObject: legacy).write(to: folder.appendingPathComponent("hosted-bot.json"))
        XCTAssertNil(try keyFile.load()?.accountID)
    }

    /// This account's key, with an older one, from a server other than the one signed in to.
    private func saveThisAccountsKeyFromAnotherServer() throws {
        try save(key: "csoc_elsewhere", url: "wss://elsewhere.example/ws", expiresIn: 20, previous: ["csoc_elsewhere_old"])
    }

    /// A session file registered with the saved key.
    private func saveASession() throws -> URL {
        let session = folder.appendingPathComponent("sessions/a.json")
        try FileManager.default.createDirectory(at: session.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: session)
        return session
    }

    private func workspace(installer: FixtureAgentHookInstaller, credentials: AccountCredentials? = nil) throws -> WorkspaceStore {
        try AccountWorkspace.make(server: server, keyFile: keyFile, installer: installer,
                                  credentials: credentials ?? .signedIn(me, endpoint: server.endpoint), test: self)
    }
}

private extension Date {
    /// To the whole second, as a file's time keeps it.
    var rounded: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}
