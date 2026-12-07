import Foundation

/// An invite token and optional room key extracted from either a raw invite token
/// (`cinv_...`) or a pasted multi-line posse/connect prompt snippet.
public struct ParsedInvite: Equatable, Sendable {
    public let token: String
    public let roomKey: String?

    public init(token: String, roomKey: String? = nil) {
        self.token = token
        self.roomKey = roomKey
    }

    private static let prefixedTokenRegex = try? NSRegularExpression(
        pattern: #"(?:cinv|cguest_invite)_[A-Za-z0-9_-]+"#
    )
    private static let redeemCommandRegex = try? NSRegularExpression(
        pattern: #"\binvites\s+redeem\s+["']?([^\s"'`#]+)["']?"#
    )
    private static let envRoomKeyRegex = try? NSRegularExpression(
        pattern: #"\bCOWCHAT_ROOM_KEY\s*=\s*["']?([^\s"'`#]+)["']?"#
    )
    private static let prefixedRoomKeyRegex = try? NSRegularExpression(
        pattern: #"\bck_[A-Za-z0-9_-]+"#
    )

    /// Parses a raw invite token or multi-line prompt snippet, optionally combined with an
    /// explicit room key field value (which takes precedence over any key in the snippet).
    public static func parse(_ rawInput: String, explicitRoomKey: String? = nil) -> ParsedInvite? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let token: String?
        if let matched = firstMatch(in: trimmed, regex: prefixedTokenRegex) {
            token = matched
        } else if let matched = firstCaptureGroup(in: trimmed, regex: redeemCommandRegex) {
            token = matched
        } else if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
            token = trimmed
        } else {
            token = nil
        }

        guard let token, !token.isEmpty else { return nil }

        let roomKey = normalizeRoomKey(explicitRoomKey)
            ?? extractRoomKey(from: trimmed)

        return ParsedInvite(token: token, roomKey: roomKey)
    }

    /// Cleans a value pasted into the optional Room key field (accepts raw `ck_...`,
    /// `COWCHAT_ROOM_KEY=ck_...`, or `export COWCHAT_ROOM_KEY="ck_..." # comment`).
    public static func normalizeRoomKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let extracted = firstCaptureGroup(in: trimmed, regex: envRoomKeyRegex) {
            return extracted.isEmpty ? nil : extracted
        }
        let unquoted = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return unquoted.isEmpty ? nil : unquoted
    }

    private static func extractRoomKey(from text: String) -> String? {
        if let extracted = firstCaptureGroup(in: text, regex: envRoomKeyRegex), !extracted.isEmpty {
            return extracted
        }
        if let prefixed = firstMatch(in: text, regex: prefixedRoomKeyRegex), !prefixed.isEmpty {
            return prefixed
        }
        return nil
    }

    private static func firstMatch(in text: String, regex: NSRegularExpression?) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func firstCaptureGroup(in text: String, regex: NSRegularExpression?) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}
