import Darwin
import Foundation
import CowchatKit

/// `~/.cowchat/hosted-bot.json`: the mint-only key the Claude Code and Codex hooks register sessions with, which the
/// `cowchat` CLI reads (`hosted_credential` in `crates/cowchat-cli/src/main.rs`). The CLI reads `url`, `api_key` and
/// `kind`, needs the file private to the user, and ignores the other fields. `previous` holds the keys a renewal
/// replaced until the server hands their sessions over to `api_key`, so sign-out can still revoke them. `revoke` holds
/// the keys of another bot that New bot's key replaced until the server revokes them.
struct HostedAgentCredentialFile {
    /// How long the server's mint-only keys last, which dates a file 0.9.16 wrote without `expires_at`.
    static let mintOnlyLifetime: TimeInterval = 30 * 86_400

    /// `.cowchat` in `$HOME`, as the CLI finds it, or in the user's home when `HOME` is unset.
    static var defaultDirectory: URL {
        let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".cowchat", isDirectory: true)
    }

    private let directory: URL

    init(directory: URL = HostedAgentCredentialFile.defaultDirectory) {
        self.directory = directory
    }

    private var path: URL { directory.appendingPathComponent("hosted-bot.json") }

    func save(apiKey: String, endpoint: URL, accountID: String, agentID: String, expiresAt: String? = nil,
              previous: [String] = [], revoke: [String] = []) throws {
        guard apiKey.hasPrefix("csoc_") else { throw CowchatConnectionError.invalidResponse }
        let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        guard ConnectionProfile.isAccountServerScheme(components?.scheme, host: components?.host), components?.host != nil,
              components?.path == "/ws", components?.user == nil,
              components?.password == nil, components?.query == nil,
              components?.fragment == nil else {
            throw CowchatConnectionError.invalidResponse
        }
        let data = try JSONEncoder().encode(Record(url: endpoint.absoluteString, apiKey: apiKey, accountID: accountID,
                                                   agentID: agentID, kind: "mint_only", expiresAt: expiresAt,
                                                   previous: previous.isEmpty ? nil : previous,
                                                   revoke: revoke.isEmpty ? nil : revoke))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".hosted-bot-\(UUID().uuidString).tmp")
        let destination = path
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        let result = temporary.path.withCString { source in
            destination.path.withCString { target in rename(source, target) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Drops keys from `previous` once the server has handed their sessions over, and from `revoke` once it has
    /// revoked them, when the file still holds `apiKey`, which may have changed meanwhile. The file keeps its time, which
    /// dates a key a 0.9.16 server sent no expiry for.
    func drop(previous handed: Set<String> = [], revoked: Set<String> = [], heldBy apiKey: String) throws {
        guard let record = try load(), record.apiKey == apiKey, let endpoint = URL(string: record.url),
              let accountID = record.accountID, let agentID = record.agentID else { return }
        let written = try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate]
        try save(apiKey: apiKey, endpoint: endpoint, accountID: accountID, agentID: agentID, expiresAt: record.expiresAt,
                 previous: record.previousKeys.filter { !handed.contains($0) },
                 revoke: record.revokeKeys.filter { !revoked.contains($0) })
        if let written { try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: path.path) }
    }

    func remove() throws {
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    func removeSessions() throws {
        let path = directory.appendingPathComponent("sessions", isDirectory: true)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    func load() throws -> Record? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: path))
    }

    /// When a saved key stops working: its `expires_at`, or for a file 0.9.16 wrote, the file's time plus the
    /// 30 days a mint-only key lasts. Nil when neither can be read.
    func expiry(of record: Record) -> Date? {
        if let expiresAt = record.expiresAt { return expiresAt.cowchatDate }
        let written = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.modificationDate] as? Date
        return written?.addingTimeInterval(Self.mintOnlyLifetime)
    }

    struct Record: Codable {
        let url: String
        let apiKey: String
        let accountID: String?
        let agentID: String?
        let kind: String?
        /// RFC 3339, from the server's reply. Files 0.9.16 wrote have none.
        var expiresAt: String?
        /// Older keys of the same bot whose sessions haven't been handed over to this one yet.
        var previous: [String]?
        /// Keys of another bot that this key replaced, which the server hasn't revoked yet.
        var revoke: [String]?

        var previousKeys: [String] { previous ?? [] }
        var revokeKeys: [String] { revoke ?? [] }
        /// Every key the file holds, for a sign-out or a change of bot to revoke.
        var allKeys: [String] { revokeKeys + previousKeys + [apiKey] }

        enum CodingKeys: String, CodingKey {
            case url
            case apiKey = "api_key"
            case accountID = "account_id"
            case agentID = "agent_id"
            case kind
            case expiresAt = "expires_at"
            case previous
            case revoke
        }
    }
}
