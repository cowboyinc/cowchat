import SwiftUI
import CowchatKit

/// Accepting an invitation, as the Inbox's Join sheet and from Friends, drawn from the Rename room sheet: 480 wide on
/// Surface/600 with 26 padding and its parts 20 apart. The room's name in Heading 4 with who invited 3 under it, then
/// the person's live sessions, one of which they may pick to join with, then Decline at the left and Cancel and Join at
/// the right.
/// Escape is Cancel and Return is Join.
struct SocialInvitationReview: View {
    let invitation: SocialRoomInvitation
    let sessions: [LiveSession]
    let sessionName: (LiveSession) -> String
    @Binding var selectedSession: String?
    /// Whether any account request is running, this sheet's or another's.
    let busy: Bool
    let error: String?
    let onCancel: () -> Void
    /// Decline's request, which the sheet waits for.
    let onDecline: () async -> Void
    /// Join's request, which the sheet waits for.
    let onAccept: () async -> Void
    @State private var showsAllSessions = false
    /// The request the person started here, which `busy`, shared with every request, can't tell apart.
    @State private var running: Request?

    private enum Request { case accept, decline }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading
            if !sessions.isEmpty { sessionChoice }
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                buttons
            }
        }
        .padding(26)
        .frame(width: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(SemanticColor.surface600)
    }

    /// The room's name, who invited, and a line when the room's messages also go to Slack.
    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(invitation.roomName)
                .gallopText(.h4, color: SemanticColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            // copy:
            Text("Invited by \(invitation.from.displayName)")
                .gallopText(.bodyM, color: SemanticColor.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            if invitation.slackConnected {
                // copy:
                Text("Messages here also go to Slack")
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
            }
        }
    }

    /// The sessions `LiveSessions.pick` chooses, newest first, and the more row for the rest. None is picked at first,
    /// pressing a session picks it, and pressing it again unpicks it. Join with none picked joins without a session.
    private var sessionChoice: some View {
        let picked = LiveSessions.pick(from: sessions)
        let hidden = sessions.count - picked.count
        return VStack(alignment: .leading, spacing: 4) {
            // copy:
            Text("Add a session")
                .gallopText(.caption, color: SemanticColor.textTertiary)
            VStack(spacing: 0) {
                ForEach(Array((showsAllSessions ? sessions : picked).enumerated()), id: \.element.id) { index, session in
                    if index > 0 { PageRowSeam() }
                    SheetChoiceRow(name: sessionName(session), fact: session.place,
                                   isChosen: selectedSession == session.id) {
                        selectedSession = selectedSession == session.id ? nil : session.id
                    } mark: {
                        HarnessMark(harness: session.harness, size: 24)
                    }
                }
                if hidden > 0 {
                    SessionsMoreRow(title: LiveSessions.moreTitle(hidden: hidden, showsAll: showsAllSessions),
                                    indent: SheetChoiceRow<EmptyView>.nameLeading, surface: .page) {
                        showsAllSessions.toggle()
                    }
                }
            }
        }
    }

    /// Three 36 pills: Decline at the left, Cancel and Join 10 apart at the right. While the person's Join runs, Join
    /// shows a spinner before its label in its rest colours. While Join or Decline runs, or another request does, all
    /// three are disabled.
    private var buttons: some View {
        let accepting = running == .accept
        let unavailable = busy || running != nil
        return HStack(spacing: 10) {
            // copy:
            Button("Decline") { start(.decline, onDecline) }
                .macAccessibleAction(label: "Decline", isEnabled: !unavailable) { start(.decline, onDecline) }
            Spacer(minLength: 0)
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .macAccessibleAction(label: "Cancel", isEnabled: !unavailable, action: onCancel)
            Button { start(.accept, onAccept) } label: {
                HStack(spacing: 6) {
                    if accepting {
                        GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16)
                    }
                    // copy:
                    Text("Join")
                }
            }
            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: accepting))
            .keyboardShortcut(.defaultAction)
            .macAccessibleAction(label: "Join", isEnabled: !unavailable) { start(.accept, onAccept) }
        }
        .buttonStyle(CowchatPillButtonStyle())
        .disabled(unavailable)
    }

    /// Runs Join's or Decline's request, and remembers which until it ends.
    private func start(_ request: Request, _ perform: @escaping () async -> Void) {
        guard running == nil, !busy else { return }
        running = request
        Task {
            await perform()
            running = nil
        }
    }
}
