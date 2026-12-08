import Foundation

/// Turns the @ words of a message in an account room into the `mentions` the server checks (`social_mentions_valid`):
/// `account:<id>` for a person in the room, and the agent ID for a session or bot admitted to it. A mention the server
/// would refuse makes it refuse the whole message, so only the room's participants are matched.
///
/// A word after @ names, in this order: a person by handle, a session by its room name or a bot by its name, or a
/// person by first name when no one else in the room shares it. Names compare without case. A name two candidates
/// share names neither. The viewer is matched by handle only, since a first name typed is someone else's.
public struct MentionResolver {
    private var handles: [String: String] = [:]
    private var agents: [String: [String]] = [:]
    private var firstNames: [String: [String]] = [:]

    /// `roomSession` is the session the room was made for while it is live. A 0.9.16 server lists only bots among the
    /// participants, and a session is always admitted to its own room, so it is matched too.
    public init(participants: SocialParticipants?, viewerID: String?, roomSession: SocialAgent? = nil) {
        var agentList = participants?.agents ?? []
        if let roomSession, !agentList.contains(where: { $0.id == roomSession.id }) { agentList.append(roomSession) }
        self.init(people: participants?.members ?? [], agents: agentList, viewerID: viewerID)
    }

    public init(people: [SocialAccount], agents: [SocialAgent], viewerID: String?) {
        for person in people {
            let target = "account:\(person.id)"
            handles[person.handle.lowercased()] = target
            guard person.id != viewerID, let first = Self.firstName(of: person.displayName)?.lowercased() else { continue }
            firstNames[first, default: []].append(target)
        }
        for agent in agents {
            self.agents[agent.name.lowercased(), default: []].append(agent.id)
        }
    }

    /// What one @ word names, or nil.
    public func target(named name: String) -> String? {
        let key = name.lowercased()
        if let person = handles[key] { return person }
        if let named = agents[key] { return Set(named).count == 1 ? named[0] : nil }
        if let named = firstNames[key], Set(named).count == 1 { return named[0] }
        return nil
    }

    /// The mentions a text makes, in the order it first names them.
    public func mentions(in text: String) -> [String] {
        var found: [String] = []
        for name in Self.names(in: text) {
            guard let target = target(named: name), !found.contains(target) else { continue }
            found.append(target)
        }
        return found
    }

    // MARK: Words after @

    /// The names after each @ that starts a mention.
    public static func names(in text: String) -> [String] {
        ranges(in: text).map { String(text[text.index(after: $0.lowerBound)..<$0.upperBound]) }
    }

    /// Each @ that starts a mention, with the name after it: letters, numbers, hyphens, underscores and full stops, up
    /// to the first other character and without full stops at its end ("@fix-2." names "fix-2"). An @ starts a mention
    /// unless a name's character comes right before it, so "chad@example.com" names no one.
    public static func ranges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var index = text.startIndex
        while let at = text[index...].firstIndex(of: "@") {
            let start = text.index(after: at)
            let end = text[start...].firstIndex { !isNameCharacter($0) } ?? text.endIndex
            var nameEnd = end
            while nameEnd > start, text[text.index(before: nameEnd)] == "." { nameEnd = text.index(before: nameEnd) }
            let startsWord = at == text.startIndex || !isNameCharacter(text[text.index(before: at)])
            if nameEnd > start, startsWord { ranges.append(at..<nameEnd) }
            index = end
        }
        return ranges
    }

    public static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "-_.".contains(character)
    }

    /// A display name's first word.
    public static func firstName(of displayName: String) -> String? {
        displayName.split(whereSeparator: \.isWhitespace).first.map(String.init)
    }
}
