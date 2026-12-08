import Foundation

/// How a room names who sent a message, and the agents among its participants, for the person viewing it. It is
/// written for the Mac's room and People… sheet (Mac redesign plan, C1 and D2) and for iOS.
///
/// - A person is named by their display name, with their @handle when another member shares that name.
/// - One of the viewer's own agents is named by its room's name, for a session, or its own name, for a bot, unless a
///   member has that name, compared without case: then it keeps `@<handle>/<name>`, so it never reads as that person.
/// - Another member's agent is named with its owner, "Ryan's sidebar-search": the owner's first name, or their display
///   name when another member shares the first name, or their @handle when another shares that too.
/// - Anything else keeps the name it was sent with.
///
/// Whose a message is comes from the `sender_account_id` the server stamps on it, never from its name, and only when the
/// server said it stamps senders (`senderStamps`). The server sends a bot's or session's name as
/// `@<owner handle>/<name>`, so its name is what follows the slash. A message without the stamp, from an older server, a
/// guest or an API key, keeps its sent name unless `ownAgentNames` has its agent.
public struct SenderName {
    public let viewerID: String?
    public let members: [SocialAccount]
    public let ownAgentNames: [String: String]
    /// Whether the account server strips a client's own `sender_account_id` and stamps its own (`sender_stamps` in its
    /// capabilities). Without it, a message's `sender_account_id` may be one a client sent, so it names nothing and the
    /// message keeps its sent name.
    public let senderStamps: Bool

    /// `members` are the room's people, from its participants. `ownAgentNames` holds the names of the viewer's own
    /// agents by agent ID, such as `LiveSessions.roomNames`; they win over a message's sent name, so a renamed session
    /// room renames its messages, and an older server's messages get the session's name. `senderStamps` is the account
    /// server's `sender_stamps`.
    public init(viewerID: String?, members: [SocialAccount], ownAgentNames: [String: String] = [:],
                senderStamps: Bool = false) {
        self.viewerID = viewerID
        self.members = members
        self.ownAgentNames = ownAgentNames
        self.senderStamps = senderStamps
    }

    /// Who sent a message, from its `agent_name`, `agent_id`, `metadata.sender_kind` and
    /// `metadata.sender_account_id`.
    public func sender(named sentName: String, agentID: String, kind: MessageSenderKind?,
                       accountID: String?) -> String {
        if kind != .person, let own = ownAgentNames[agentID] { return namesAMember(own) ? sentName : own }
        guard senderStamps, let accountID else { return sentName }
        switch kind {
        case .person:
            return members.first { $0.id == accountID }.map(person) ?? sentName
        case .agent:
            let name = Self.agentName(in: sentName) ?? sentName
            if accountID == viewerID { return namesAMember(name) ? sentName : name }
            guard let owner = members.first(where: { $0.id == accountID }) else { return sentName }
            return "\(ownerName(owner))'s \(name)"
        case nil:
            return sentName
        }
    }

    /// An agent among a room's participants: a bot, or a live session named by its room.
    public func agent(_ agent: SocialAgent) -> String {
        if agent.ownerId == viewerID {
            let name = ownAgentNames[agent.id] ?? agent.name
            guard namesAMember(name), let viewer = members.first(where: { $0.id == viewerID }) else { return name }
            return "@\(viewer.handle)/\(name)"
        }
        guard let owner = members.first(where: { $0.id == agent.ownerId }) else { return agent.name }
        return "\(ownerName(owner))'s \(agent.name)"
    }

    /// A person: their display name, with their @handle when another member shares it.
    public func person(_ account: SocialAccount) -> String {
        isShared(account, by: { $0.displayName }) ? "\(account.displayName) @\(account.handle)" : account.displayName
    }

    /// An agent's owner as its name starts: the first name, the display name or the @handle, whichever comes first that
    /// no other member shares.
    private func ownerName(_ owner: SocialAccount) -> String {
        if let first = MentionResolver.firstName(of: owner.displayName),
           !isShared(owner, by: { MentionResolver.firstName(of: $0.displayName) }) {
            return first
        }
        return isShared(owner, by: { $0.displayName }) ? "@\(owner.handle)" : owner.displayName
    }

    /// Whether a member goes by `name`, compared without case, so one of the viewer's agents named so would read as them.
    private func namesAMember(_ name: String) -> Bool {
        let name = name.lowercased()
        return members.contains { $0.displayName.lowercased() == name || person($0).lowercased() == name }
    }

    /// Whether another member has the same value, compared without case.
    private func isShared(_ account: SocialAccount, by value: (SocialAccount) -> String?) -> Bool {
        guard let own = value(account)?.lowercased() else { return false }
        return members.contains { $0.id != account.id && value($0)?.lowercased() == own }
    }

    /// The name in a bot's or session's sent name, `@<owner handle>/<name>`, or nil for a name in any other form.
    private static func agentName(in sentName: String) -> String? {
        guard sentName.hasPrefix("@"), let slash = sentName.firstIndex(of: "/"),
              slash > sentName.index(after: sentName.startIndex) else { return nil }
        let name = sentName[sentName.index(after: slash)...]
        return name.isEmpty ? nil : String(name)
    }
}
