#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// What a Claude Code or Codex session's Cowchat hook keeps on this Mac about the session
/// (`plugins/cowchat-claude/hooks/session.py` and `plugins/cowchat-codex/hooks/session.py`).
public struct CowchatSessionRecord: Equatable, Sendable {
    /// The tool the session runs in. Each one's hook keeps its records in its own folder under `~/.cowchat`.
    public enum Harness: String, CaseIterable, Sendable {
        case claude
        case codex

        public var folder: String {
            switch self {
            case .claude: return "claude-sessions"
            case .codex: return "codex-sessions"
            }
        }
    }

    public let harness: Harness
    /// The session's Cowchat agent ID, `session:<uuid>`, which a message mentions to wake the session.
    public let agentID: String
    /// The session's own room. Nil when the record has none, as Codex records from hooks before 0.9.17 don't;
    /// `CowchatSessionRecords.sessionRoom` then looks it up.
    public let roomID: String?
    /// Orca's handle for the session's terminal tab, which `orca terminal switch --terminal <handle>` shows. Nil when
    /// the session didn't start in Orca, or when the record's value isn't in Orca's form.
    public let orcaHandle: String?
    /// The bundle ID of the app the session started in, as the hook found it.
    public let app: String?
    /// When the hook last started or resumed the session.
    public let startedAt: Date?

    public init(harness: Harness, agentID: String, roomID: String?, orcaHandle: String?, app: String?, startedAt: Date?) {
        self.harness = harness
        self.agentID = agentID
        self.roomID = roomID
        self.orcaHandle = orcaHandle
        self.app = app
        self.startedAt = startedAt
    }
}

/// Reads the hooks' session records. A record's file is named by the hex HMAC-SHA256 of the session's ID, in
/// lowercase UUID form, keyed by the 32 bytes of its folder's `.index-key`. That key is only read here, never made.
/// Each file is opened without following links and read only when it is a regular file owned by `userID` that no
/// group or other user can read or write, and no larger than `recordSizeLimit`. The session file a record names
/// holds the session's token and is never opened.
public struct CowchatSessionRecords {
    /// A record is a few hundred bytes, so a file larger than this isn't one.
    public static let recordSizeLimit = 64 * 1024

    /// The folder the hooks write under, `~/.cowchat`.
    public var cowchatFolder: URL
    /// Who the records must belong to.
    public var userID: uid_t

    public init(cowchatFolder: URL = CowchatSessionRecords.defaultCowchatFolder, userID: uid_t = getuid()) {
        self.cowchatFolder = cowchatFolder
        self.userID = userID
    }

    /// `~/.cowchat` in the user's own home, the one the hooks write to.
    public static var defaultCowchatFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cowchat", isDirectory: true)
    }

    /// The live record for a session, by the session ID its tool gave it: Claude Code's session ID, or the Codex
    /// thread ID. Nil when there is no record, when it ended, or when it or its folder's key fails a check.
    public func record(harness: CowchatSessionRecord.Harness, sessionID: String) -> CowchatSessionRecord? {
        guard let uuid = UUID(uuidString: sessionID) else { return nil }
        let folder = cowchatFolder.appendingPathComponent(harness.folder, isDirectory: true)
        guard let key = Self.privateFileContents(folder.appendingPathComponent(".index-key"), userID: userID),
              key.count == 32 else { return nil }
        let name = Self.recordName(sessionID: uuid, indexKey: key)
        guard let data = Self.privateFileContents(folder.appendingPathComponent(name), userID: userID) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let saved = try? decoder.decode(Saved.self, from: data), saved.ended != true,
              let agentID = saved.id, agentID.hasPrefix("session:") else { return nil }
        // A Codex record names its thread, which must be the one asked for.
        if let thread = saved.threadId, UUID(uuidString: thread) != uuid { return nil }
        let handle = saved.terminal?.orcaHandle.flatMap { Self.isOrcaHandle($0) ? $0 : nil }
        return CowchatSessionRecord(
            harness: harness, agentID: agentID, roomID: saved.roomId.flatMap { $0.isEmpty ? nil : $0 },
            orcaHandle: handle, app: saved.terminal?.app, startedAt: saved.startedAt.map(Date.init(timeIntervalSince1970:)))
    }

    /// The live record for a session with its room filled in. A record with no room, as an older Codex hook writes,
    /// takes the room from the account's room list: the session room whose session is the record's agent. Nil when
    /// that session has ended, as one whose Codex was killed before its hook could mark the record does.
    public func sessionRoom(harness: CowchatSessionRecord.Harness, sessionID: String,
                            api: SocialAPI) async throws -> CowchatSessionRecord? {
        guard let record = record(harness: harness, sessionID: sessionID) else { return nil }
        if record.roomID != nil { return record }
        let list: SocialRooms = try await api.social(["rooms"])
        guard let room = list.rooms.first(where: { $0.session?.agentId == record.agentID }),
              room.session?.endedAt == nil else { return nil }
        return CowchatSessionRecord(harness: record.harness, agentID: record.agentID, roomID: room.roomId,
                                    orcaHandle: record.orcaHandle, app: record.app, startedAt: record.startedAt)
    }

    /// The file name the hooks give a session's record.
    public static func recordName(sessionID: UUID, indexKey: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(sessionID.uuidString.lowercased().utf8),
                                                  using: SymmetricKey(data: indexKey))
        return mac.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// A file's bytes, read only when it opens without following a link and, once open, is a regular file that
    /// `userID` owns, that no group or other user can read or write, and that is no larger than `recordSizeLimit`.
    /// It opens without waiting, so a pipe in a record's place is refused rather than read.
    public static func privateFileContents(_ url: URL, userID: uid_t) -> Data? {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == userID,
              status.st_mode & 0o077 == 0, status.st_size <= off_t(recordSizeLimit) else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count <= recordSizeLimit {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data.count <= recordSizeLimit ? data : nil
    }

    /// Orca's form for a terminal handle: `term_` and then letters, digits and dashes.
    public static func isOrcaHandle(_ value: String) -> Bool {
        let prefix = "term_"
        guard value.hasPrefix(prefix), value.utf8.count <= 128 else { return false }
        let rest = value.utf8.dropFirst(prefix.utf8.count)
        return !rest.isEmpty && rest.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"):
                return true
            default:
                return false
            }
        }
    }

    private struct Saved: Decodable {
        struct Terminal: Decodable {
            let orcaHandle: String?
            let app: String?
        }

        let id: String?
        let threadId: String?
        let roomId: String?
        let ended: Bool?
        let startedAt: Double?
        let terminal: Terminal?
    }
}
#endif
