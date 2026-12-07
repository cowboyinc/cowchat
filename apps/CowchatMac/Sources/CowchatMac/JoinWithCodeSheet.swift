import SwiftUI
import CowchatKit

/// Redeem an invite code or pasted posse prompt snippet (with optional room key),
/// reachable from the New menu and File menu even before a global API key is configured.
typealias RedeemInviteSheet = JoinWithCodeSheet

struct JoinWithCodeSheet: View {
    @ObservedObject var workspace: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var roomKey = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var canRedeem: Bool {
        !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && workspace.canRedeemInvite
            && !busy
    }

    var body: some View {
        // copy:
        SheetFrame(title: "Redeem invite", error: errorMessage) {
            VStack(alignment: .leading, spacing: 14) {
                // copy:
                SheetGroup(label: "Invite code or prompt") {
                    TextField("cinv_… or paste posse prompt", text: $code, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.plain)
                        .gallopText(.bodyM, color: SemanticColor.textPrimary)
                        .onSubmit(redeem)
                        .accessibilityLabel("Invite code or prompt")
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .frame(minHeight: 40)
                        .background(
                            SemanticColor.textfieldDefault,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(SemanticColor.borderDefault, lineWidth: 1)
                        }
                }
                // copy:
                SheetGroup(label: "Room key (optional)") {
                    CapsuleField(
                        placeholder: "ck_…",
                        text: $roomKey,
                        isSecure: true,
                        onSubmit: redeem
                    )
                }
            }
        } buttons: {
            // copy:
            SheetButtons(
                act: "Redeem",
                isEnabled: canRedeem,
                busy: busy,
                cancel: { dismiss() },
                perform: redeem
            )
        }
        .onChange(of: code) { newValue in
            errorMessage = nil
            // When the user pastes a multi-line posse prompt, split out the invite token
            // and room key automatically while keeping single-line edits untouched.
            if newValue.contains("\n"), let parsed = ParsedInvite.parse(newValue) {
                if code != parsed.token {
                    code = parsed.token
                }
                if roomKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let extractedKey = parsed.roomKey {
                    roomKey = extractedKey
                }
            }
        }
        .onChange(of: roomKey) { _ in errorMessage = nil }
    }

    private func redeem() {
        guard canRedeem else { return }
        busy = true
        errorMessage = nil
        Task {
            do {
                try await workspace.redeemInvite(code, roomKey: roomKey)
                busy = false
                dismiss()
            } catch {
                busy = false
                errorMessage = (error as? LocalizedError)?.errorDescription ?? "That invite didn't work."
            }
        }
    }
}
