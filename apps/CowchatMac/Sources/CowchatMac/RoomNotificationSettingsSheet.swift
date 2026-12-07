import SwiftUI
import CowchatKit

/// Per-room local notification settings: notification level (`All`, `Mentions only`, `Muted`)
/// plus optional watched `@actor` handles (e.g. `@scout`) for posse/global rooms.
struct RoomNotificationSettingsSheet: View {
    let room: Room
    @ObservedObject var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var mode: RoomNotificationMode
    @State private var watchedActorsText: String

    init(room: Room, store: ChatStore) {
        self.room = room
        self.store = store
        let current = store.notificationPreference(for: room)
        _mode = State(initialValue: current.mode)
        _watchedActorsText = State(initialValue: current.formattedWatchedActors)
    }

    var body: some View {
        // copy:
        SheetFrame(title: "Notifications") {
            VStack(alignment: .leading, spacing: 16) {
                // copy:
                SheetGroup(label: "Notify me") {
                    Picker("Notify me", selection: $mode) {
                        ForEach(RoomNotificationMode.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                if mode == .mentionsOnly {
                    // copy:
                    SheetGroup(label: "Watched actors") {
                        VStack(alignment: .leading, spacing: 6) {
                            CapsuleField(
                                placeholder: "@scout, @quant",
                                text: $watchedActorsText,
                                onSubmit: save
                            )
                            Text("Notify on mentions and when these actors speak.")
                                .gallopText(.caption, color: SemanticColor.textTertiary)
                        }
                    }
                }
            }
        } buttons: {
            // copy:
            SheetButtons(act: "Save", cancel: { dismiss() }, perform: save)
        }
    }

    private func save() {
        let actors = RoomNotificationPreference.parseActors(watchedActorsText)
        store.setNotificationPreference(
            RoomNotificationPreference(mode: mode, watchedActors: actors),
            for: room
        )
        dismiss()
    }
}
