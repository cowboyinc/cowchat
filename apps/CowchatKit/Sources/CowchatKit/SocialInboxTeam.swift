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

    /// `invitation.<id>` or `message.<id>`.
    public let id: String
    /// `invitation`, `mention` or `marked`.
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
    /// (`POST /social/v1/inbox/read` and `/done`). Nil on an invitation, and on every item from an older server.
    public let read: Bool?

    public init(id: String, kind: String, roomId: String, roomName: String, at: String, content: String?,
                sender: Sender?, invitation: SocialRoomInvitation?, read: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.roomId = roomId
        self.roomName = roomName
        self.at = at
        self.content = content
        self.sender = sender
        self.invitation = invitation
        self.read = read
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
public struct TeamReply: Decodable {
    public let sharing: Bool
    public let people: [TeamPerson]

    public init(sharing: Bool, people: [TeamPerson]) {
        self.sharing = sharing
        self.people = people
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

    /// The session's agent ID.
    public let id: String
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
                wake: SocialWake? = nil, supported: Bool? = nil) {
        self.id = id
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
