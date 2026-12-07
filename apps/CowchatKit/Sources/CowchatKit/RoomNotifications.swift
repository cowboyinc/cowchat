import Foundation

/// Per-room local notification level. Posse rooms default to `.mentionsOnly`
/// so busy actor chatter stays quiet unless the viewer is mentioned or watching
/// specific actors.
public enum RoomNotificationMode: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
    case all
    case mentionsOnly
    case muted

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "All"
        case .mentionsOnly: return "Mentions only"
        case .muted: return "Muted"
        }
    }

    public static func defaultMode(isPosse: Bool) -> RoomNotificationMode {
        isPosse ? .mentionsOnly : .all
    }
}

/// Persisted notification rule for one room: mode plus optional watched actor handles
/// (stored lowercase without a leading `@`, e.g. `["scout"]`).
public struct RoomNotificationPreference: Codable, Equatable, Sendable {
    public var mode: RoomNotificationMode
    public var watchedActors: [String]

    public init(mode: RoomNotificationMode, watchedActors: [String] = []) {
        self.mode = mode
        self.watchedActors = Self.normalizeActors(watchedActors)
    }

    public static func defaultPreference(isPosse: Bool) -> RoomNotificationPreference {
        RoomNotificationPreference(mode: RoomNotificationMode.defaultMode(isPosse: isPosse))
    }

    public static func normalizeActor(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-."))
        trimmed = trimmed.trimmingCharacters(in: allowed.inverted)
        let lower = trimmed.lowercased()
        return lower.isEmpty ? nil : lower
    }

    public static func normalizeActors(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in raw {
            guard let normalized = normalizeActor(entry), seen.insert(normalized).inserted else {
                continue
            }
            result.append(normalized)
        }
        return result
    }

    /// Parses comma-, semicolon-, or whitespace-separated actor handles (e.g. `"@scout, @quant"`).
    public static func parseActors(_ input: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        return normalizeActors(input.components(separatedBy: separators))
    }

    public var formattedWatchedActors: String {
        watchedActors.map { "@\($0)" }.joined(separator: ", ")
    }
}

/// Pure notification payload ready for delivery to `UNUserNotificationCenter`.
public struct RoomNotificationPayload: Equatable, Sendable {
    public let roomID: String
    public let messageID: String
    public let title: String
    public let body: String

    public init(roomID: String, messageID: String, title: String, body: String) {
        self.roomID = roomID
        self.messageID = messageID
        self.title = title
        self.body = body
    }
}

/// Pure, unit-testable notification filter and body formatter for room messages.
public enum RoomNotificationMatcher {
    private static let leadingColonActorRegex = try? NSRegularExpression(
        pattern: #"^@?([A-Za-z0-9][A-Za-z0-9_.-]{0,63}):\s+"#
    )
    private static let leadingBracketPrefixRegex = try? NSRegularExpression(
        pattern: #"^\[([^\]·|]+?)(?:\s*[·|][^\]]*)?\]\s+"#
    )

    public static func match(
        message: ChatMessage,
        decryptedText: String? = nil,
        roomName: String,
        viewerAgentID: String,
        viewerHandles: [String] = [],
        preference: RoomNotificationPreference
    ) -> RoomNotificationPayload? {
        match(
            message: message,
            decryptedText: decryptedText,
            roomName: roomName,
            viewerAgentID: viewerAgentID,
            viewerHandles: viewerHandles,
            mode: preference.mode,
            watchedActors: preference.watchedActors
        )
    }

    public static func match(
        message: ChatMessage,
        decryptedText: String? = nil,
        roomName: String,
        viewerAgentID: String,
        viewerHandles: [String] = [],
        mode: RoomNotificationMode,
        watchedActors: [String] = []
    ) -> RoomNotificationPayload? {
        guard mode != .muted else { return nil }
        if !viewerAgentID.isEmpty && message.agentID == viewerAgentID { return nil }
        if message.isThinking || message.isActivity { return nil }

        let isUndecryptedCiphertext = decryptedText == nil && message.content.hasPrefix("cow1:")
        let effectiveText: String? = isUndecryptedCiphertext
            ? nil
            : (decryptedText ?? message.content).trimmingCharacters(in: .whitespacesAndNewlines)

        if let effectiveText, effectiveText.isEmpty {
            return nil
        }

        switch mode {
        case .muted:
            return nil
        case .all:
            let body = effectiveText.map { formatBody(text: $0, message: message) }
                ?? "New encrypted message"
            return RoomNotificationPayload(
                roomID: message.roomID,
                messageID: message.messageID,
                title: roomName,
                body: body
            )
        case .mentionsOnly:
            let matchesMention = isViewerMentioned(
                message: message,
                text: effectiveText,
                viewerAgentID: viewerAgentID,
                viewerHandles: viewerHandles
            )
            let matchesActor = isFromWatchedActor(
                message: message,
                text: effectiveText,
                watchedActors: watchedActors
            )
            guard matchesMention || matchesActor else { return nil }
            let body = effectiveText.map { formatBody(text: $0, message: message) }
                ?? "New encrypted message"
            return RoomNotificationPayload(
                roomID: message.roomID,
                messageID: message.messageID,
                title: roomName,
                body: body
            )
        }
    }

    /// Extracts the normalized leading actor handle from door-forwarded text such as
    /// `"scout: Minutes out."`, `"[posse] scout: Minutes out."`, or `"[scout · posse] Minutes out."`.
    public static func leadingActor(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let actor = captureLeadingColonActor(in: trimmed) {
            return actor
        }

        if let bracketMatch = matchLeadingBracketPrefix(in: trimmed) {
            let remainder = String(trimmed[bracketMatch.afterRange])
                .trimmingCharacters(in: .whitespaces)
            if bracketMatch.label == "posse",
               let nestedActor = captureLeadingColonActor(in: remainder) {
                return nestedActor
            }
            return bracketMatch.label
        }

        return nil
    }

    /// Returns true if `text` contains `@<handle>` bounded away from adjacent identifier characters.
    public static func mentionsHandle(_ handle: String, in text: String) -> Bool {
        guard let normalized = RoomNotificationPreference.normalizeActor(handle) else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: normalized)
        let pattern = #"(?<![A-Za-z0-9_])@"# + escaped + #"(?![A-Za-z0-9_-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    /// Formats a notification body cleanly without duplicating an existing `<actor>: ` prefix.
    public static func formatBody(text: String, message: ChatMessage) -> String {
        let collapsed = collapseWhitespace(text)
        guard !collapsed.isEmpty else { return "" }

        let formatted: String
        if captureLeadingColonActor(in: collapsed) != nil {
            formatted = collapsed
        } else if let bracket = matchLeadingBracketPrefix(in: collapsed),
                  bracket.label == "posse" {
            let stripped = String(collapsed[bracket.afterRange]).trimmingCharacters(in: .whitespaces)
            if captureLeadingColonActor(in: stripped) != nil {
                formatted = stripped
            } else if let actor = message.metadata.actor.flatMap(RoomNotificationPreference.normalizeActor) {
                formatted = "\(actor): \(stripped)"
            } else {
                formatted = stripped.isEmpty ? collapsed : stripped
            }
        } else if let actor = message.metadata.actor.flatMap(RoomNotificationPreference.normalizeActor) {
            formatted = "\(actor): \(collapsed)"
        } else if !message.agentName.isEmpty {
            formatted = "\(message.agentName): \(collapsed)"
        } else {
            formatted = collapsed
        }

        if formatted.count > 240 {
            return String(formatted.prefix(239)) + "…"
        }
        return formatted
    }

    private static func isViewerMentioned(
        message: ChatMessage,
        text: String?,
        viewerAgentID: String,
        viewerHandles: [String]
    ) -> Bool {
        var viewerTokens: Set<String> = []
        if let normalizedID = RoomNotificationPreference.normalizeActor(viewerAgentID) {
            viewerTokens.insert(normalizedID)
        }
        for handle in viewerHandles {
            if let normalized = RoomNotificationPreference.normalizeActor(handle) {
                viewerTokens.insert(normalized)
            }
        }
        guard !viewerTokens.isEmpty else { return false }

        for mention in message.metadata.mentions {
            if let normalized = RoomNotificationPreference.normalizeActor(mention),
               viewerTokens.contains(normalized) {
                return true
            }
        }

        if let text {
            for handle in viewerHandles where mentionsHandle(handle, in: text) {
                return true
            }
        }

        return false
    }

    private static func isFromWatchedActor(
        message: ChatMessage,
        text: String?,
        watchedActors: [String]
    ) -> Bool {
        let watched = Set(RoomNotificationPreference.normalizeActors(watchedActors))
        guard !watched.isEmpty else { return false }

        if let actor = message.metadata.actor.flatMap(RoomNotificationPreference.normalizeActor),
           watched.contains(actor) {
            return true
        }
        if let agentName = RoomNotificationPreference.normalizeActor(message.agentName),
           watched.contains(agentName) {
            return true
        }
        if let agentID = RoomNotificationPreference.normalizeActor(message.agentID),
           watched.contains(agentID) {
            return true
        }
        if let text, let leading = leadingActor(in: text), watched.contains(leading) {
            return true
        }

        return false
    }

    private static func captureLeadingColonActor(in text: String) -> String? {
        guard let regex = leadingColonActorRegex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return RoomNotificationPreference.normalizeActor(String(text[swiftRange]))
    }

    private static func matchLeadingBracketPrefix(
        in text: String
    ) -> (label: String, afterRange: Range<String.Index>)? {
        guard let regex = leadingBracketPrefixRegex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let fullRange = Range(match.range, in: text),
              let labelRange = Range(match.range(at: 1), in: text),
              let normalized = RoomNotificationPreference.normalizeActor(String(text[labelRange])) else {
            return nil
        }
        return (label: normalized, afterRange: fullRange.upperBound..<text.endIndex)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
