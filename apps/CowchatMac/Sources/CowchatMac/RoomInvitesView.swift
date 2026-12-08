import AppKit
import SwiftUI
import CowchatKit

/// What Invites lists (Mac redesign plan, D3): a room's active invites in the server's order, newest first, and which
/// of them the viewer may remove. The server lets the room's owner revoke any invite and anyone else only their own.
struct InviteList {
    let invites: [RoomInvite]
    let ownsRoom: Bool

    /// The invites that still work. The API-key server lists a spent single-use invite as revoked, so it leaves. The
    /// account server lists a used one while its guest's access lasts, and removing it ends that access.
    var active: [RoomInvite] { invites.filter { !$0.revoked } }

    func canRemove(_ invite: RoomInvite) -> Bool { ownsRoom || invite.mine }

    /// "Single-use" for one no one has used, "Used" once its guest is in (`redeemed_count`), and "Open".
    static func kind(of invite: RoomInvite) -> String {
        // copy:
        guard invite.singleUse else { return "Open" }
        // copy:
        return invite.redeemedCount > 0 ? "Used" : "Single-use"
    }

    /// The invite's age as the sidebar writes a time: "now", "9m", "3h".
    static func age(of invite: RoomInvite, now: Date = Date()) -> String {
        createdDate(invite.createdAt)?.cowchatShortTime(relativeTo: now) ?? ""
    }

    /// When an invite was made. The API-key server sends RFC 3339. The account server sends SQLite's
    /// `CURRENT_TIMESTAMP`, such as "2026-12-08 01:10:11", which is UTC.
    static func createdDate(_ text: String) -> Date? {
        if let date = text.cowchatDate { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)
    }

    /// The list's height: up to five 44 rows with the 8 seams between them, or the one line when there are none.
    var height: CGFloat {
        let rows = max(1, min(active.count, PeopleList.limit))
        return CGFloat(rows) * 44 + CGFloat(rows - 1) * 8
    }
}

/// Invites in a room's menu, drawn from Join with invite code and the bot key sheet: "Invites", then a row per active
/// invite, "Single-use", "Used" or "Open" with its age and Remove where the viewer may remove it, or "No invites". A fresh
/// invite shows under "New invite": its code cut in the middle, the one line needed to act, and Copy prompt and Copy
/// code. New invite, and Open invite in an API-key room, sit at the left, and Done at the right. The server keeps only
/// a hash of each code, so a code that leaves this sheet uncopied is gone.
struct RoomInvitesView: View {
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    let room: Room

    @State private var invites: [RoomInvite] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isMinting = false
    @State private var freshCode: String?
    @State private var removing: Set<String> = []

    /// An account room, whose invites only its owner sees, which mints single-use invites only.
    private var isAccountRoom: Bool { store.connectionProfile.apiKey.hasPrefix("csoc_") }

    var body: some View {
        InvitesSheet(list: InviteList(invites: invites, ownsRoom: isAccountRoom || store.canDestroy(room)),
                     isLoading: isLoading, freshCode: freshCode,
                     prompt: { store.connectPrompt(for: room, embedding: $0) },
                     offersOpen: !isAccountRoom, canMint: store.connectionStatus.isConnected && !isMinting,
                     isMinting: isMinting, error: errorMessage, removing: removing,
                     remove: remove, mint: mint, done: { dismiss() })
            .task { await reload() }
    }

    private func reload() async {
        isLoading = true
        do {
            invites = try await store.invites(for: room)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func mint(singleUse: Bool) {
        guard !isMinting else { return }
        isMinting = true
        errorMessage = nil
        Task {
            do {
                freshCode = try await store.mintInvite(for: room, singleUse: singleUse)
                await reload()
            } catch {
                errorMessage = error.localizedDescription
            }
            isMinting = false
        }
    }

    private func remove(_ invite: RoomInvite) {
        guard removing.insert(invite.id).inserted else { return }
        errorMessage = nil
        Task {
            do {
                try await store.revokeInvite(id: invite.id)
                await reload()
            } catch {
                errorMessage = error.localizedDescription
            }
            removing.remove(invite.id)
        }
    }
}

/// What Invites draws, from the list and the state the sheet keeps.
struct InvitesSheet: View {
    let list: InviteList
    var isLoading = false
    var freshCode: String?
    /// The connect prompt that carries a code.
    let prompt: (String) -> String
    /// Whether the room takes open invites, as an API-key room does.
    let offersOpen: Bool
    var canMint = true
    var isMinting = false
    var error: String?
    var removing: Set<String> = []
    let remove: (RoomInvite) -> Void
    let mint: (_ singleUse: Bool) -> Void
    let done: () -> Void

    var body: some View {
        // copy:
        SheetFrame(title: "Invites", error: error) {
            rows
            if let freshCode {
                // copy:
                SheetGroup(label: "New invite") {
                    FreshInvite(code: freshCode, prompt: prompt(freshCode))
                }
            }
        } buttons: {
            HStack(spacing: 10) {
                mintButton("New invite", singleUse: true)
                if offersOpen {
                    mintButton("Open invite", singleUse: false)
                }
                Spacer(minLength: 0)
                SheetDoneButton(done: done)
            }
        }
    }

    @ViewBuilder private var rows: some View {
        let active = list.active
        ScrollView {
            VStack(spacing: 0) {
                if isLoading, active.isEmpty {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 44)
                } else if active.isEmpty {
                    // copy:
                    SheetEmptyRow(text: "No invites")
                }
                ForEach(Array(active.enumerated()), id: \.element.id) { index, invite in
                    if index > 0 { PageRowSeam() }
                    let removable = list.canRemove(invite) && !removing.contains(invite.id)
                    SheetChoiceRow(unmarked: InviteList.kind(of: invite), fact: InviteList.age(of: invite),
                                   remove: removable ? { remove(invite) } : nil)
                }
            }
        }
        .scrollIndicators(.automatic)
        .frame(minHeight: 44, idealHeight: list.height, maxHeight: list.height, alignment: .top)
    }

    private func mintButton(_ title: String, singleUse: Bool) -> some View {
        Button(title) { mint(singleUse) }
            .buttonStyle(CowchatPillButtonStyle())
            .disabled(!canMint)
            .macAccessibleAction(label: title, isEnabled: canMint) { mint(singleUse) }
    }
}

/// A fresh invite: its code in the read-only field, cut in the middle, the line "Copy it now. It won't be shown
/// again.", and Copy prompt and Copy code, which read Copied once pressed.
private struct FreshInvite: View {
    let code: String
    let prompt: String
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetSecretField(value: code)
            // copy:
            Text("Copy it now. It won't be shown again.")
                .gallopText(.bodyM, color: SemanticColor.textTertiary)
                .lineLimit(1)
            HStack(spacing: 10) {
                // copy:
                SheetCopyButton(title: "Copy prompt", value: prompt, copied: $copied)
                // copy:
                SheetCopyButton(title: "Copy code", value: code, copied: $copied)
            }
            .padding(.top, 4)
        }
        .onChange(of: code) { _ in copied = nil }
    }
}
