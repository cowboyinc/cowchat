import Foundation
import CowchatKit

/// The room header's line, and whether it says someone is active now or was lately, which the header draws in the
/// warning colour.
struct ChatPresenceSummary: Equatable {
    let text: String
    let isActive: Bool
}

enum ChatPresencePresentation {
    /// The room header's line. `name` names each active member, as `RoomSenders` does in an account room.
    /// `sessionState` is what the session the room was made for is doing, when the room is one of the viewer's own
    /// session rooms (`LiveSessions.state(ofRoom:)`): there the line says that state, ended included, whoever else is
    /// in the room (Patrick, 8 Dec). Its hooks report it to the server whether or not it is connected to the room. In
    /// another room, when the only one active has the room's `title` as its name, as a teammate's session in its own
    /// room does, the line says just Active.
    static func summary(
        members: [AgentPresence],
        currentAgentID: String,
        fallbackMemberCount: Int?,
        fallbackMemberCountIncludesCurrentAgent: Bool = false,
        recentActivityByAgent: [String: Date]? = nil,
        now: Date = Date(),
        recentWindow: TimeInterval = 120,
        connectionStatus: ConnectionStatus = .connected,
        sessionState: SessionStateEvent.Value? = nil,
        title: String? = nil,
        name: (AgentPresence) -> String = { $0.name }
    ) -> ChatPresenceSummary {
        switch connectionStatus {
        case .connecting:
            return ChatPresenceSummary(text: "Connecting…", isActive: false)
        case .disconnected, .failed:
            return ChatPresenceSummary(text: "Offline", isActive: false)
        case .connected:
            break
        }
        if let sessionState { return sessionLine(sessionState) }

        let collaborators = members.filter { $0.id != currentAgentID }
        let active = collaborators.filter {
            guard let status = $0.status?.lowercased() else { return false }
            return status == "working" || status == "thinking"
        }
        if !active.isEmpty {
            let names = active.prefix(2).map(name).joined(separator: ", ")
            // copy:
            return ChatPresenceSummary(text: active.count == 1 && names == title ? "Active" : "\(names) active",
                                       isActive: true)
        }

        let recentCount = recentCollaboratorCount(
            recentActivityByAgent: recentActivityByAgent,
            currentAgentID: currentAgentID,
            now: now,
            recentWindow: recentWindow
        )
        let connectedCount = connectedCollaboratorCount(
            members: members,
            currentAgentID: currentAgentID,
            fallbackMemberCount: fallbackMemberCount,
            fallbackMemberCountIncludesCurrentAgent: fallbackMemberCountIncludesCurrentAgent
        )
        if recentCount > 0 {
            let recent = recentCount == 1
                ? "1 agent active recently"
                : "\(recentCount) agents active recently"
            guard connectedCount > 0 else { return ChatPresenceSummary(text: recent, isActive: true) }
            // copy:
            return ChatPresenceSummary(text: "\(recent), \(connectedCount) connected", isActive: true)
        }

        return ChatPresenceSummary(text: connectedSummary(count: connectedCount), isActive: false)
    }

    // copy:
    /// A session room's line: its session's state, in the warning colour while it works or waits on its person.
    static func sessionLine(_ state: SessionStateEvent.Value) -> ChatPresenceSummary {
        switch state {
        case .working: return ChatPresenceSummary(text: "Working", isActive: true)
        case .prompt: return ChatPresenceSummary(text: "Waiting on you", isActive: true)
        case .idle: return ChatPresenceSummary(text: "Idle", isActive: false)
        case .ended: return ChatPresenceSummary(text: "Ended", isActive: false)
        }
    }

    static func hasCollaboratorSignal(
        members: [AgentPresence],
        currentAgentID: String,
        fallbackMemberCount: Int?,
        fallbackMemberCountIncludesCurrentAgent: Bool = false,
        recentActivityByAgent: [String: Date]? = nil,
        now: Date = Date(),
        recentWindow: TimeInterval = 120
    ) -> Bool {
        connectedCollaboratorCount(
            members: members,
            currentAgentID: currentAgentID,
            fallbackMemberCount: fallbackMemberCount,
            fallbackMemberCountIncludesCurrentAgent: fallbackMemberCountIncludesCurrentAgent
        ) > 0 || recentCollaboratorCount(
            recentActivityByAgent: recentActivityByAgent,
            currentAgentID: currentAgentID,
            now: now,
            recentWindow: recentWindow
        ) > 0
    }

    private static func connectedCollaboratorCount(
        members: [AgentPresence],
        currentAgentID: String,
        fallbackMemberCount: Int?,
        fallbackMemberCountIncludesCurrentAgent: Bool
    ) -> Int {
        let observedCount = Set(members.lazy.filter { $0.id != currentAgentID }.map(\.id)).count
        let currentAgentIsIncluded = fallbackMemberCountIncludesCurrentAgent
            || members.contains { $0.id == currentAgentID }
        let fallbackCount = max(
            (fallbackMemberCount ?? 0) - (currentAgentIsIncluded ? 1 : 0),
            0
        )
        return max(observedCount, fallbackCount)
    }

    private static func recentCollaboratorCount(
        recentActivityByAgent: [String: Date]?,
        currentAgentID: String,
        now: Date,
        recentWindow: TimeInterval
    ) -> Int {
        Set<String>(
            (recentActivityByAgent ?? [:]).compactMap { agentID, timestamp in
                guard agentID != currentAgentID,
                      now.timeIntervalSince(timestamp) < recentWindow else { return nil }
                return agentID
            }
        ).count
    }

    private static func connectedSummary(count: Int) -> String {
        switch count {
        case 0: return "No agents connected"
        case 1: return "1 agent connected"
        default: return "\(count) agents connected"
        }
    }
}
