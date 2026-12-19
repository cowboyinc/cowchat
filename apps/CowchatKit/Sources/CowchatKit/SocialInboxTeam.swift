import Foundation

/// A page of `GET /social/v1/inbox?cursor=` (Chad's plan, task 5): across the account's rooms, open invitations,
/// messages that mention the person, and messages agents marked for people in a room made for one session. In company
/// and community rooms only mentions count. `next_cursor` names the next page, or is missing on the last. A server
/// older than the Inbox answers 404. Items the person marked done are left out, by a server that keeps them.
public struct InboxReply: Decodable {
    public let items: [InboxWireItem]
    public let nextCursor: String?

    public init(items: [InboxWireItem], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// One item as the server sends it: an invitation with the invitation, or a message with its text and sender.
public struct InboxWireItem: Decodable {
    public struct Sender: Decodable {
        /// `person` or `agent`, as the message's `sender_kind`.
        public let kind: String
        /// The person who wrote it, or the person whose session it is.
        public let account: SocialAccount?
        public let agentId: String?
        /// The person's display name, or the session's room name.
        public let name: String

        public init(kind: String, account: SocialAccount?, agentId: String?, name: String) {
            self.kind = kind
            self.account = account
            self.agentId = agentId
            self.name = name
        }
    }

    /// `invitation.<id>`, `message.<id>`, `conversation_request.<room id>` or `conversation_declined.<room id>`.
    public let id: String
    /// `invitation`, `mention` or `marked`; `conversation_request`, a teammate asking to talk to one of the person's
    /// sessions, which waits for Approve or Decline; or `conversation_declined`, the person's own request that the
    /// session's owner declined, whose room no longer exists (Google teams plan, T3).
    public let kind: String
    public let roomId: String
    /// The room's display name.
    public let roomName: String
    /// RFC 3339.
    public let at: String
    public let content: String?
    public let sender: Sender?
    public let invitation: SocialRoomInvitation?
    /// Whether the person read a message item, on a server that keeps read and done for them
    /// (`POST /social/v1/inbox/read` and `/done`). Nil on an invitation and a pending conversation request, and on
    /// every item from an older server.
    public let read: Bool?
    /// The session a conversation request or its decline names, with its full `session:` prefix, and its name.
    public let sessionId: String?
    public let sessionName: String?
    /// The requested session's folder, branch and harness (`claude-code` or `codex`), and whether it has ended, on a
    /// conversation request from a server that sends them. The name alone is the hooks' `Claude · <folder>` whatever
    /// the branch, so these tell two sessions in one folder apart. An older server sends none.
    public let sessionFolder: String?
    public let sessionBranch: String?
    public let sessionHarness: String?
    public let sessionEnded: Bool?

    public init(id: String, kind: String, roomId: String, roomName: String, at: String, content: String?,
                sender: Sender?, invitation: SocialRoomInvitation?, read: Bool? = nil, sessionId: String? = nil,
                sessionName: String? = nil, sessionFolder: String? = nil, sessionBranch: String? = nil,
                sessionHarness: String? = nil, sessionEnded: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.roomId = roomId
        self.roomName = roomName
        self.at = at
        self.content = content
        self.sender = sender
        self.invitation = invitation
        self.read = read
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.sessionFolder = sessionFolder
        self.sessionBranch = sessionBranch
        self.sessionHarness = sessionHarness
        self.sessionEnded = sessionEnded
    }
}

/// The reply to `POST /social/v1/inbox/read` with `{ids, read}` and `POST /social/v1/inbox/done` with `{ids}`, or with
/// `{ids, done: false}` to bring done items back as Undo does: the items whose state the request changed. An ID that
/// names none of the person's rows, such as a community item's or an invitation's, is left out, and so is one already
/// in the state asked for. A server older than these routes answers 404, and one older than `done: false` ignores it
/// and answers with no IDs, since the items it names are done already.
public struct InboxMarkReply: Decodable, Equatable {
    public let ids: [String]

    public init(ids: [String]) {
        self.ids = ids
    }

    /// The most IDs one request takes.
    public static let batch = 100
}

/// `GET /social/v1/team` (Chad's plan, task 12): each teammate who shares their work, with their live sessions, and
/// whether the person's own work is shared. A session carries its folder, branch and state, the session room it works
/// in when the person is in that room, and the newest pull request it posted where the person can read it.
///
/// A server with Workspace teams (Google teams plan, T2) also names the team the page shows, or sends null when the
/// person is on none, and gives an admin every member with their role in `members`, and the people an admin removed in
/// `removed`. An ordinary member and an older server send neither.
public struct TeamReply: Decodable {
    /// A team as `GET /social/v1/team` and `/teams` name it, with the person's own role, `admin` or `member`.
    public struct Team: Decodable, Equatable {
        public let id: String
        public let name: String
        public let domain: String?
        public let role: String?

        public init(id: String, name: String, domain: String? = nil, role: String? = nil) {
            self.id = id
            self.name = name
            self.domain = domain
            self.role = role
        }
    }

    /// One member of the team as an admin sees them, sharing or not, with their role, `admin` or `member`.
    public struct Member: Decodable, Equatable, Identifiable {
        public let account: SocialAccount
        public let role: String
        public var id: String { account.id }
        public var isAdmin: Bool { role == "admin" }

        public init(account: SocialAccount, role: String) {
            self.account = account
            self.role = role
        }
    }

    public let sharing: Bool
    public let people: [TeamPerson]
    public let team: Team?
    /// Every member, for an admin. Nil for anyone else.
    public let members: [Member]?
    /// The people an admin removed, who stay out until an admin readmits them. Nil for anyone else.
    public let removed: [SocialAccount]?
    /// Whether the server has Workspace teams: it sends `team`, null when the person is on none. An older server sends
    /// no `team`, and its page is the person's friends who share.
    public let hasTeams: Bool

    public init(sharing: Bool, people: [TeamPerson], team: Team? = nil, members: [Member]? = nil,
                removed: [SocialAccount]? = nil, hasTeams: Bool? = nil) {
        self.sharing = sharing
        self.people = people
        self.team = team
        self.members = members
        self.removed = removed
        self.hasTeams = hasTeams ?? (team != nil)
    }

    private enum CodingKeys: String, CodingKey {
        case sharing, people, team, members, removed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sharing = try container.decode(Bool.self, forKey: .sharing)
        people = try container.decode([TeamPerson].self, forKey: .people)
        team = try container.decodeIfPresent(Team.self, forKey: .team)
        members = try container.decodeIfPresent([Member].self, forKey: .members)
        removed = try container.decodeIfPresent([SocialAccount].self, forKey: .removed)
        hasTeams = container.contains(.team)
    }
}

public struct TeamPerson: Decodable, Equatable, Identifiable {
    public let account: SocialAccount
    public let sessions: [TeamSession]
    public var id: String { account.id }

    public init(account: SocialAccount, sessions: [TeamSession]) {
        self.account = account
        self.sessions = sessions
    }
}

public struct TeamSession: Decodable, Equatable, Identifiable {
    public struct RoomRef: Decodable, Equatable {
        public let roomId: String
        public let name: String

        public init(roomId: String, name: String) {
            self.roomId = roomId
            self.name = name
        }
    }

    /// The session's agent ID, with its `session:` prefix.
    public let id: String
    /// `claude-code` or `codex`, from a server with Workspace teams. An older server sends none.
    public let harness: String?
    /// Whether the session's CLI reads from its admission's sequence when it finds an approved room on reconnect, so a
    /// teammate's first message after approval reaches it. Only then may a teammate ask to talk to it (Google teams
    /// plan, T3). Missing reads as false.
    public let readsAdmittedSeq: Bool?
    public let folder: String
    public let branch: String
    /// Its presence status, as `LiveSession.State(presence:)` reads it.
    public let state: String?
    public let startedAt: String
    public let room: RoomRef?
    public let pullRequest: MessagePullRequest?
    /// When the message carrying the pull request was sent.
    public let pullRequestAt: String?
    /// The repository its folder's GitHub remote names, "owner/name" as `MessagePullRequest.repository` names one,
    /// when the hook sent it (navigation note, section 9.3, a question for Chad).
    public var repository: String?
    public let wake: SocialWake?
    /// A recent versioned heartbeat does not say which rooms the runner listens in.
    public let supported: Bool?

    public init(id: String, folder: String, branch: String, state: String?, startedAt: String, room: RoomRef?,
                pullRequest: MessagePullRequest?, pullRequestAt: String? = nil, repository: String? = nil,
                wake: SocialWake? = nil, supported: Bool? = nil, harness: String? = nil,
                readsAdmittedSeq: Bool? = nil) {
        self.id = id
        self.harness = harness
        self.readsAdmittedSeq = readsAdmittedSeq
        self.folder = folder
        self.branch = branch
        self.state = state
        self.startedAt = startedAt
        self.room = room
        self.pullRequest = pullRequest
        self.pullRequestAt = pullRequestAt
        self.repository = repository
        self.wake = wake
        self.supported = supported
    }
}
