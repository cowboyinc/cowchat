import SwiftUI
import CowchatKit

/// Pure form state for `JoinWithCodeSheet` that keeps a prompt-derived room key
/// and server URL separate from any explicit user-entered room key override so
/// replacing one pasted prompt with another can never leak the previous room's key
/// or server binding.
struct RedeemInviteFormState: Equatable, Sendable {
    var code = ""
    var roomKey = ""
    private(set) var promptDerivedRoomKey: String?
    private(set) var manualRoomKey: String?
    private(set) var promptServerURL: URL?
    private var lastPromptToken: String?
    /// An invite whose redeem went through but whose room key failed, with the server it was sent to and the room it
    /// let the person into. The invite is spent, so while the field holds the same invite for the same server, Redeem
    /// saves a key for that room instead of sending it again.
    private var spentInvite: SpentInvite?

    private struct SpentInvite: Equatable, Sendable {
        let token: String
        let serverURL: URL
        let room: RedeemedRoom
    }

    /// The invite the field holds now.
    var token: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The room a spent invite let the person into, while the field still holds that invite for that server.
    func spentInviteRoom(serverURL: URL) -> RedeemedRoom? {
        guard let spentInvite, spentInvite.token == token, spentInvite.serverURL == serverURL else { return nil }
        return spentInvite.room
    }

    /// Records a submitted invite that went through but whose key failed. A reply that comes back after the field moved
    /// to another invite or server is dropped, so one invite's key is never bound to another's room.
    mutating func recordSpentInvite(_ room: RedeemedRoom, token submitted: String, serverURL submittedURL: URL,
                                    currentServerURL: URL) {
        guard submitted == token, submittedURL == currentServerURL else { return }
        spentInvite = SpentInvite(token: submitted, serverURL: submittedURL, room: room)
    }

    var effectiveRoomKey: String? {
        ParsedInvite.normalizeRoomKey(manualRoomKey) ?? promptDerivedRoomKey
    }

    var resolvedPromptServerURL: URL? {
        if let parsed = ParsedInvite.parse(code, explicitServerURL: promptServerURL) {
            return parsed.serverURL
        }
        return promptServerURL
    }

    mutating func updateCode(_ newValue: String) {
        guard newValue != code else { return }
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isStructuredSnippet = newValue.contains("\n")
            || newValue.contains("invites redeem")
            || newValue.contains("curl ")
            || newValue.contains("COWCHAT_ROOM_KEY")
            || newValue.contains("--url")

        if let parsed = ParsedInvite.parse(newValue),
           isStructuredSnippet || parsed.roomKey != nil || parsed.serverURL != nil {
            code = parsed.token
            lastPromptToken = parsed.token
            promptDerivedRoomKey = parsed.roomKey
            promptServerURL = parsed.serverURL
            if manualRoomKey == nil {
                roomKey = parsed.roomKey ?? ""
            }
            return
        }

        code = newValue
        if trimmed != lastPromptToken {
            lastPromptToken = nil
            promptDerivedRoomKey = nil
            promptServerURL = nil
            if manualRoomKey == nil {
                roomKey = ""
            }
        }
    }

    mutating func updateRoomKey(_ newValue: String) {
        guard newValue != roomKey else { return }
        roomKey = newValue
        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            manualRoomKey = nil
            promptDerivedRoomKey = nil
        } else {
            manualRoomKey = newValue
        }
    }
}

/// Redeem an invite code or pasted posse prompt snippet (with optional room key),
/// reachable from the New menu and File menu even before a global API key is configured.
typealias RedeemInviteSheet = JoinWithCodeSheet

struct JoinWithCodeSheet: View {
    @ObservedObject var workspace: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var form = RedeemInviteFormState()
    @State private var busy = false
    @State private var errorMessage: String?

    private var destination: WorkspaceStore.InviteDestination {
        workspace.resolvedInviteDestination(promptServerURL: form.resolvedPromptServerURL)
    }

    private var canRedeem: Bool {
        !form.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && workspace.canRedeemInvite
            && destination.mismatchMessage == nil
            && !busy
    }

    private var codeBinding: Binding<String> {
        Binding(
            get: { form.code },
            set: {
                errorMessage = nil
                form.updateCode($0)
            }
        )
    }

    private var roomKeyBinding: Binding<String> {
        Binding(
            get: { form.roomKey },
            set: {
                errorMessage = nil
                form.updateRoomKey($0)
            }
        )
    }

    var body: some View {
        let resolvedDestination = destination
        // copy:
        SheetFrame(title: "Redeem invite", error: errorMessage ?? resolvedDestination.mismatchMessage) {
            VStack(alignment: .leading, spacing: 14) {
                // copy:
                SheetGroup(label: "Invite code or prompt") {
                    TextField("cinv_… or paste posse prompt", text: codeBinding, axis: .vertical)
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
                        text: roomKeyBinding,
                        isSecure: true,
                        onSubmit: redeem
                    )
                }
                // copy:
                SheetGroup(label: "Server") {
                    Text(resolvedDestination.displayOrigin)
                        .gallopText(.bodyM, color: SemanticColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(height: 20)
                        .accessibilityLabel("Server \(resolvedDestination.displayOrigin)")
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
    }

    private func redeem() {
        guard canRedeem else { return }
        busy = true
        errorMessage = nil
        let submittedCode = form.code
        let submittedRoomKey = form.effectiveRoomKey
        let submittedServerURL = form.resolvedPromptServerURL
        let submittedToken = form.token
        let submittedDestination = destination.serverURL
        let spentRoom = form.spentInviteRoom(serverURL: submittedDestination)
        Task {
            do {
                if let spentRoom {
                    try await workspace.saveRoomKey(submittedRoomKey, for: spentRoom)
                } else {
                    try await workspace.redeemInvite(
                        submittedCode,
                        roomKey: submittedRoomKey,
                        serverURL: submittedServerURL
                    )
                }
                busy = false
                dismiss()
            } catch {
                busy = false
                switch error as? InviteRedeemError {
                case let .roomKeyMismatch(room), let .roomKeyNotSaved(room):
                    form.recordSpentInvite(room, token: submittedToken, serverURL: submittedDestination,
                                           currentServerURL: destination.serverURL)
                default: break
                }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? "That invite didn't work."
            }
        }
    }
}
