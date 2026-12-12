import AppKit
import Foundation
import UserNotifications
import CowchatKit

/// Delivers local macOS notifications for global/posse room messages when the app is
/// backgrounded or the message's room is not active, honoring each room's
/// `RoomNotificationMode` and `watchedActors`.
///
/// Shares `UNUserNotificationCenter`'s delegate with `SocialNotifications` so neither
/// overwrites the other; clicking a delivered room notification routes through
/// `SocialNotifications.onOpenRoom`.
@MainActor
final class LocalRoomNotifications {
    nonisolated static let roomNotificationKindKey = "cowchatRoomMessage"
    nonisolated static let roomIDKey = "roomID"
    nonisolated static let serverKey = "server"

    private let center: UNUserNotificationCenter?
    private let isAppActiveProvider: @MainActor () -> Bool
    private let deliverPayload: (@MainActor (RoomNotificationPayload, WorkspaceStore.Server) -> Void)?
    private var notifiedMessageIDs: [String] = []
    private var notifiedMessageIDSet: Set<String> = []
    private static let maxTrackedMessageIDs = 500

    init(
        center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app"
            ? UNUserNotificationCenter.current() : nil,
        isAppActive: @escaping @MainActor () -> Bool = { NSApplication.shared.isActive },
        onDeliver: (@MainActor (RoomNotificationPayload, WorkspaceStore.Server) -> Void)? = nil
    ) {
        self.center = center
        self.isAppActiveProvider = isAppActive
        self.deliverPayload = onDeliver
    }

    /// Pure decision helper (100% unit-testable without `UNUserNotificationCenter`).
    /// Suppresses delivery only when the user is actively looking at this exact room.
    nonisolated static func buildNotification(
        message: ChatMessage,
        decryptedText: String?,
        room: Room,
        viewerAgentID: String,
        viewerHandles: [String],
        preference: RoomNotificationPreference,
        isRoomActive: Bool,
        isAppActive: Bool
    ) -> RoomNotificationPayload? {
        guard !(isRoomActive && isAppActive) else { return nil }
        return RoomNotificationMatcher.match(
            message: message,
            decryptedText: decryptedText,
            roomName: room.name,
            viewerAgentID: viewerAgentID,
            viewerHandles: viewerHandles,
            preference: preference
        )
    }

    func handleIncomingMessage(
        _ message: ChatMessage,
        decryptedText: String?,
        in room: Room,
        server: WorkspaceStore.Server,
        viewerAgentID: String,
        viewerHandles: [String],
        preference: RoomNotificationPreference,
        isRoomActive: Bool,
        notificationsEnabled: Bool
    ) {
        guard notificationsEnabled else { return }
        guard let payload = Self.buildNotification(
            message: message,
            decryptedText: decryptedText,
            room: room,
            viewerAgentID: viewerAgentID,
            viewerHandles: viewerHandles,
            preference: preference,
            isRoomActive: isRoomActive,
            isAppActive: isAppActiveProvider()
        ) else { return }

        guard recordIfFresh(message.messageID) else { return }
        deliverPayload?(payload, server)
        guard let center else { return }

        let content = Self.notificationContent(for: payload, server: server)
        let identifier = "cowchat-room.\(server.rawValue).\(payload.roomID).\(payload.messageID)"
        Task {
            var status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
                status = await center.notificationSettings().authorizationStatus
            }
            guard status == .authorized || status == .provisional else { return }
            try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }

    nonisolated static func notificationContent(
        for payload: RoomNotificationPayload,
        server: WorkspaceStore.Server
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default
        content.threadIdentifier = "cowchat-room.\(server.rawValue).\(payload.roomID)"
        content.userInfo = [
            roomNotificationKindKey: true,
            roomIDKey: payload.roomID,
            serverKey: server.rawValue,
        ]
        return content
    }

    private func recordIfFresh(_ messageID: String) -> Bool {
        guard notifiedMessageIDSet.insert(messageID).inserted else { return false }
        notifiedMessageIDs.append(messageID)
        if notifiedMessageIDs.count > Self.maxTrackedMessageIDs {
            let evicted = notifiedMessageIDs.removeFirst()
            notifiedMessageIDSet.remove(evicted)
        }
        return true
    }
}
