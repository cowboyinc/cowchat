import AppKit
import SwiftUI
import UserNotifications
import CowchatKit

/// Settings › Notifications (Mac redesign plan, D5): one card of switches, Mac notifications first and the kinds under
/// it, then a line beside Allow while macOS hasn't been asked, or beside Open while it blocks Cowchat's notifications.
struct SocialNotificationSettings: View {
    @ObservedObject var notifications: SocialNotifications

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                // copy:
                SettingsSwitchRow(title: "Mac notifications", isOn: $notifications.enabled)
                AgentHookSeparator()
                // copy:
                SettingsSwitchRow(title: "Messages for you", isOn: $notifications.inboxMessages,
                                  isEnabled: notifications.enabled)
                AgentHookSeparator()
                // copy:
                SettingsSwitchRow(title: "Room invitations", isOn: $notifications.roomInvitations,
                                  isEnabled: notifications.enabled)
                AgentHookSeparator()
                // copy:
                SettingsSwitchRow(title: "Friend requests", isOn: $notifications.friendRequests,
                                  isEnabled: notifications.enabled)
                AgentHookSeparator()
                // copy:
                SettingsSwitchRow(title: "Accepted requests", isOn: $notifications.acceptedRequests,
                                  isEnabled: notifications.enabled)
            }
            .gallopCard(cornerRadius: 14)
            if notifications.enabled {
                switch notifications.authorizationStatus {
                case .notDetermined:
                    HStack(spacing: 12) {
                        // copy:
                        Text("macOS hasn't allowed Cowchat's notifications yet.")
                            .gallopText(.bodyS, color: SemanticColor.textTertiary)
                            .lineLimit(1)
                        // copy:
                        Button("Allow") { Task { await notifications.requestPermission() } }
                            .buttonStyle(CowchatPillButtonStyle(prominent: true))
                            .macAccessibleAction(label: "Allow notifications") {
                                Task { await notifications.requestPermission() }
                            }
                    }
                case .denied:
                    HStack(spacing: 12) {
                        // copy:
                        Text("Notifications are off in System Settings.")
                            .gallopText(.bodyS, color: SemanticColor.textTertiary)
                            .lineLimit(1)
                        // copy:
                        Button("Open", action: Self.openSystemSettings)
                            .buttonStyle(CowchatPillButtonStyle())
                            .macAccessibleAction(label: "Open notification settings", action: Self.openSystemSettings)
                    }
                default:
                    EmptyView()
                }
            }
            if let error = notifications.errorMessage {
                Text(error).gallopText(.caption, color: SemanticColor.textError)
            }
        }
        .task { await notifications.refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifications.refreshAuthorization() }
        }
    }

    /// System Settings › Notifications.
    private static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
