import Foundation

/// An invite token, optional room key, and optional server URL extracted from either
/// a raw invite token (`cinv_...`) or a pasted multi-line posse/connect prompt snippet.
public struct ParsedInvite: Equatable, Sendable {
    public let token: String
    public let roomKey: String?
    public let serverURL: URL?

    public init(token: String, roomKey: String? = nil, serverURL: URL? = nil) {
        self.token = token
        self.roomKey = roomKey
        self.serverURL = serverURL
    }

    public var isGuestInvite: Bool {
        token.hasPrefix("cguest_invite_")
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
    private static let urlFlagRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s`])--url(?:=|\s+)["']?([A-Za-z][A-Za-z0-9+.-]*://[^\s"'`<>)\]]+)["']?"#
    )
    private static let serverLineRegex = try? NSRegularExpression(
        pattern: #"(?m)^\s*Server:\s*["']?([A-Za-z][A-Za-z0-9+.-]*://[^\s"'`<>)\]]+)["']?"#
    )
    private static let envServerURLRegex = try? NSRegularExpression(
        pattern: #"\bCOWCHAT_URL\s*=\s*["']?([A-Za-z][A-Za-z0-9+.-]*://[^\s"'`<>)\]]+)["']?"#
    )
    private static let wsURLRegex = try? NSRegularExpression(
        pattern: #"\b(wss?://[^\s"'`<>)\]]+)"#,
        options: [.caseInsensitive]
    )
    private static let redeemEndpointURLRegex = try? NSRegularExpression(
        pattern: #"\b(https?://[^\s"'`<>)\]]+/api/invites/redeem)(?=$|[\s"'`<>)\],.;])"#,
        options: [.caseInsensitive]
    )

    private enum ServerURLExtraction {
        case none
        case resolved(URL)
        case invalid
    }

    /// Parses a raw invite token or multi-line prompt snippet, optionally combined with an
    /// explicit room key field value (which takes precedence over any key in the snippet)
    /// and an explicit server URL retained from an earlier paste.
    public static func parse(
        _ rawInput: String,
        explicitRoomKey: String? = nil,
        explicitServerURL: URL? = nil
    ) -> ParsedInvite? {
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

        let serverURL: URL?
        switch extractServerURL(from: trimmed) {
        case .invalid:
            return nil
        case let .resolved(extracted):
            if let explicitServerURL {
                guard let normalizedExplicit = normalizeServerURL(explicitServerURL),
                      sameOrigin(extracted, normalizedExplicit) else {
                    return nil
                }
            }
            serverURL = extracted
        case .none:
            if let explicitServerURL {
                guard let normalizedExplicit = normalizeServerURL(explicitServerURL) else {
                    return nil
                }
                serverURL = normalizedExplicit
            } else {
                serverURL = nil
            }
        }

        let roomKey = normalizeRoomKey(explicitRoomKey)
            ?? extractRoomKey(from: trimmed)

        return ParsedInvite(token: token, roomKey: roomKey, serverURL: serverURL)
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

    /// Normalizes a secure Cowchat server URL (`wss://` or `https://`) into a canonical
    /// `wss://host[:port]/...` endpoint URL suitable for `ConnectionProfile.cowchatCloud`.
    public static func normalizeServerURL(_ url: URL) -> URL? {
        normalizeServerURL(url.absoluteString)
    }

    /// Normalizes a secure Cowchat server URL string (`wss://` or `https://`) into a
    /// canonical `wss://host[:port]/...` endpoint URL. Rejects insecure schemes,
    /// embedded credentials, queries, fragments, and invalid ports.
    public static func normalizeServerURL(_ raw: String) -> URL? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
        while let last = cleaned.last, last == "." || last == "," || last == ";" {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty,
              var components = URLComponents(string: cleaned),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.port != 0 else {
            return nil
        }

        components.scheme = "wss"
        components.host = host.lowercased()
        if components.port == 443 {
            components.port = nil
        }

        let redeemSuffix = "/api/invites/redeem"
        if components.path.lowercased().hasSuffix(redeemSuffix) {
            let prefixCount = components.path.count - redeemSuffix.count
            let prefix = String(components.path.prefix(prefixCount))
            components.path = prefix.isEmpty ? "/ws" : "\(prefix)/ws"
        } else if components.path.isEmpty || components.path == "/" {
            components.path = "/ws"
        } else if scheme == "https", !components.path.hasSuffix("/ws") {
            let trimmedPath = components.path.hasSuffix("/")
                ? String(components.path.dropLast())
                : components.path
            components.path = "\(trimmedPath)/ws"
        }

        return components.url
    }

    /// Returns true when both URLs refer to the same secure origin (lowercased host +
    /// effective TLS port, treating omitted port as 443).
    public static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              (lhsScheme == "wss" || lhsScheme == "https"),
              (rhsScheme == "wss" || rhsScheme == "https"),
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              !lhsHost.isEmpty,
              lhsHost == rhsHost else {
            return false
        }
        return (lhs.port ?? 443) == (rhs.port ?? 443)
    }

    /// Formats a server URL's origin for display (e.g. `chat.cowchat.cowboy.inc` or
    /// `staging.example.com:8443`).
    public static func displayOrigin(for url: URL) -> String {
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return url.absoluteString
        }
        if let port = url.port, port != 443 {
            return "\(host):\(port)"
        }
        return host
    }

    private static func extractServerURL(from text: String) -> ServerURLExtraction {
        let patterns = [
            urlFlagRegex,
            serverLineRegex,
            envServerURLRegex,
            wsURLRegex,
            redeemEndpointURLRegex,
        ]
        var resolved: URL?
        for regex in patterns {
            for raw in allCaptureGroups(in: text, regex: regex) {
                guard let normalized = normalizeServerURL(raw) else {
                    return .invalid
                }
                if let existing = resolved {
                    guard sameOrigin(existing, normalized) else {
                        return .invalid
                    }
                } else {
                    resolved = normalized
                }
            }
        }
        if let resolved {
            return .resolved(resolved)
        }
        return .none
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

    private static func allCaptureGroups(in text: String, regex: NSRegularExpression?) -> [String] {
        guard let regex else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let swiftRange = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[swiftRange])
        }
    }
}
