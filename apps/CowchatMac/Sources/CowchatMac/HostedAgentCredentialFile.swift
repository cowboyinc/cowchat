import Darwin
import Foundation
import CowchatKit

/// `~/.cowchat/hosted-bot.json`: the mint-only key the Claude Code and Codex hooks register sessions with, which the
/// `cowchat` CLI reads (`hosted_credential` in `crates/cowchat-cli/src/main.rs`). The CLI reads `url`, `api_key` and
/// `kind`, needs the file private to the user, and ignores the other fields.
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

    func save(apiKey: String, endpoint: URL, accountID: String, agentID: String, expiresAt: String? = nil) throws {
        guard apiKey.hasPrefix("csoc_") else { throw CowchatConnectionError.invalidResponse }
        let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        guard components?.scheme == "wss", components?.host != nil,
              components?.path == "/ws", components?.user == nil,
              components?.password == nil, components?.query == nil,
              components?.fragment == nil else {
            throw CowchatConnectionError.invalidResponse
        }
        let data = try JSONEncoder().encode(Record(url: endpoint.absoluteString, apiKey: apiKey, accountID: accountID,
                                                   agentID: agentID, kind: "mint_only", expiresAt: expiresAt))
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

        enum CodingKeys: String, CodingKey {
            case url
            case apiKey = "api_key"
            case accountID = "account_id"
            case agentID = "agent_id"
            case kind
            case expiresAt = "expires_at"
        }
    }
}
