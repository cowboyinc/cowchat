import SwiftUI
import CowchatKit

/// The ways to start something (navigation note, section 7.1), as the toolbar's New menu and the File menu list them:
/// "New room…" with ⌘N, a divider, and "Redeem invite…", which works both with an existing global API key and
/// keyless (minting a room-scoped key over HTTPS).
struct NewMenuItems: View {
    @ObservedObject var workspace: WorkspaceStore

    var body: some View {
        // copy:
        Button("New room…") { workspace.presentNewRoom() }
            .keyboardShortcut("n", modifiers: .command)
        Divider()
        // copy:
        Button("Redeem invite…") { workspace.presentRedeemInvite() }
            .disabled(!workspace.canRedeemInvite)
    }
}
