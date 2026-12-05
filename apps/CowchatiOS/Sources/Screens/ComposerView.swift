import SwiftUI
import CowchatKit

struct ComposerView: View {
    @EnvironmentObject private var session: ChatSession
    @EnvironmentObject private var store: ConnectionsStore
    let roomID: String

    @State private var text = ""
    @State private var draft = MentionDraft()
    @State private var error: String?
    @State private var isSending = false
    /// An account room's people, sessions and bots, as `@` suggests them.
    @State private var participants: [RoomMember] = []

    /// The account the room belongs to, when it is an account room. Its mentions are its participants; a room on an
    /// API key or this network keeps the agents `list_agents` names.
    private var account: AccountStore? {
        guard let account = store.account(for: session.connectionID), account.isAccountRoom(roomID) else { return nil }
        return account
    }

    private var suggestions: [RoomMember] {
        MentionDraft.suggestions(text: text, members: account == nil ? session.members[roomID] ?? [] : participants)
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
    }

    var body: some View {
        VStack(spacing: 0) {
            if !suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(suggestions) { member in
                            Button("@\(member.name)") { text = draft.accept(member, in: text) }
                                .buttonStyle(GallopButtonStyle(kind: .secondary, fillsWidth: false))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
            }
            if let error {
                Text(error)
                    .gallopText(.bodyS, color: SemanticColor.textError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .gallopText(.bodyL, color: SemanticColor.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(SemanticColor.textfieldDefault, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(SemanticColor.borderDefault, lineWidth: 1)
                    }
                    .accessibilityIdentifier("composer.field")
                Button(action: send) {
                    GallopIconView(icon: .send, fallbackSystemName: "arrow.up", size: 20)
                        .foregroundStyle(SemanticColor.buttonPrimaryIconDefault)
                        .frame(width: 44, height: 44)
                        .background(SemanticColor.buttonPrimaryDefault, in: Circle())
                        .opacity(canSend ? 1 : 0.4)
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("composer.send")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(SemanticColor.surface500.ignoresSafeArea())
        .task(id: roomID) { await loadParticipants(again: false) }
        // Someone joining or leaving changes who can be mentioned.
        .onChange(of: session.members[roomID]?.map(\.id) ?? []) { Task { await loadParticipants(again: true) } }
    }

    private func loadParticipants(again: Bool) async {
        guard let account else { return }
        if again { await account.roomParticipants.refresh(roomID) } else { _ = await account.roomParticipants.load(roomID) }
        participants = account.mentionSuggestions(roomID: roomID)
    }

    private func send() {
        let body = text
        let picked = draft.mentionIDs(in: body)
        let account = self.account
        isSending = true
        error = nil
        Task {
            do {
                // An account room's mentions are the @ words its participants answer to, typed or picked.
                var mentions = picked
                if let account { mentions = await account.mentions(in: body, roomID: roomID) }
                try await session.send(roomID: roomID, text: body, mentions: mentions)
                // Anything typed while it was sending stays.
                if text == body {
                    text = ""
                    draft.reset()
                }
            } catch {
                self.error = error.localizedDescription
            }
            isSending = false
        }
    }
}
