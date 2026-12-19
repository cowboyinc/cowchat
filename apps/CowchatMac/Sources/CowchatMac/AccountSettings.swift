import AppKit
import SwiftUI
import CowchatKit

/// Settings' Account page, the first in Settings: the name and the handle in 40 fields with Save, and the account's
/// Google sign-ins, each by its email, with Link another Google account under them. Verify with Google and Sign out
/// sit in Settings' foot beside Done (`AccountSettingsActions`), so they show however many sign-ins the list holds.
/// Once the device key has expired, a line says so and Sign in with Google takes Verify's place. Every button is 36.
struct AccountSettings: View {
    @ObservedObject var social: SocialStore
    @State private var name = ""
    @State private var handle = ""
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                // copy:
                CapsuleField(placeholder: "Your name", text: $name, onSubmit: save)
                // copy:
                CapsuleField(placeholder: "Your username", text: $handle, leading: "@", onSubmit: save)
                if let saveError {
                    Text(saveError)
                        .gallopText(.bodyS, color: SemanticColor.textError)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // copy:
                Button("Save", action: save)
                    .buttonStyle(CowchatPillButtonStyle(prominent: true))
                    .disabled(!canSave)
                    .macAccessibleAction(label: "Save", isEnabled: canSave, action: save)
            }
            VStack(alignment: .leading, spacing: 4) {
                // A link needs a device key that still works. With nothing to list, the list and its head go.
                let offersLink = social.signInSupported && !social.signInExpired
                let listed = !social.identities.isEmpty || offersLink
                if listed {
                    // copy:
                    SettingsListHead(title: "Signed in with")
                    VStack(spacing: 0) {
                        ForEach(Array(social.identities.enumerated()), id: \.element.subject) { index, identity in
                            if index > 0 { AgentHookSeparator() }
                            SignInRow {
                                Text(Self.detail(of: identity))
                                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        if offersLink {
                            if !social.identities.isEmpty { AgentHookSeparator() }
                            LinkGoogleRow(social: social, another: !social.identities.isEmpty)
                        }
                    }
                    // The rows' own 12 above and below are the card's edge at the top and bottom, as at a seam, so
                    // the last row has no more space under it than a row has above the seam under it.
                    .padding(.horizontal, 16)
                    .gallopCard(cornerRadius: 14, contentPadding: 0)
                }
                // copy:
                if let failure = social.googleFailure ?? (social.signInExpired ? "Your sign-in has expired." : nil) {
                    Text(failure)
                        .gallopText(.bodyS, color: SemanticColor.textError)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, listed ? 8 : 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: fill)
        .onChange(of: social.account) { _ in fill() }
        .onChange(of: name) { _ in saveError = nil }
        .onChange(of: handle) { _ in saveError = nil }
        .onDisappear { if social.isLinking || social.isVerifying || social.isSigningInAgain { social.cancelLink() } }
    }

    /// What a sign-in's row says at its end: its email, which tells two Google accounts with the same name apart, or
    /// its name from a server that doesn't send emails, or for an identity that hasn't signed in since it began to.
    static func detail(of identity: SocialMe.Identity) -> String {
        identity.email.flatMap { $0.isEmpty ? nil : $0 } ?? identity.label
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHandle: String { SocialAPI.normalizedHandle(handle) }

    private var canSave: Bool {
        !trimmedName.isEmpty && !trimmedHandle.isEmpty && !social.busy && social.oauthFlow == nil
            && (trimmedName != social.account?.displayName || trimmedHandle != social.account?.handle)
    }

    private func fill() {
        name = social.account?.displayName ?? ""
        handle = social.account?.handle ?? ""
    }

    private func save() {
        guard canSave else { return }
        Task {
            if !(await social.saveProfile(displayName: trimmedName, handle: trimmedHandle)) {
                saveError = social.errorMessage
            }
        }
    }
}

/// The Account page's acts on the whole sign-in, in Settings' foot at its start, level with Done: Verify with Google,
/// or Sign in with Google once the device key has expired, and Sign out. They stay in sight however long the page's
/// list of sign-ins grows.
struct AccountSettingsActions: View {
    @ObservedObject var social: SocialStore
    let signOut: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if social.signInSupported, social.signInExpired { signInAgain }
            // Verify needs a Google sign-in the account has.
            else if social.signInSupported, !social.identities.isEmpty { verify }
            // copy:
            Button("Sign out", action: signOut)
                .buttonStyle(CowchatPillButtonStyle())
                .macAccessibleAction(label: "Sign out", action: signOut)
        }
    }

    /// Sign in with Google over an expired sign-in, or while the browser is out a spinner and Cancel.
    @ViewBuilder private var signInAgain: some View {
        if social.isSigningInAgain {
            HStack(spacing: 8) {
                GallopSpinner().frame(width: 16, height: 16)
                // copy:
                Button("Cancel") { social.cancelLink() }
                    .buttonStyle(CowchatPillButtonStyle())
                    .macAccessibleAction(label: "Cancel signing in") { social.cancelLink() }
            }
        } else {
            let enabled = !social.busy && social.oauthFlow == nil
            // copy:
            Button("Sign in with Google") { social.signIn() }
                .buttonStyle(CowchatPillButtonStyle(prominent: true))
                .disabled(!enabled)
                .macAccessibleAction(label: "Sign in with Google", isEnabled: enabled) { social.signIn() }
        }
    }

    /// Verify with Google, or while the browser is out a spinner and Cancel.
    @ViewBuilder private var verify: some View {
        if social.isVerifying {
            HStack(spacing: 8) {
                GallopSpinner().frame(width: 16, height: 16)
                // copy:
                Button("Cancel") { social.cancelLink() }
                    .buttonStyle(CowchatPillButtonStyle())
                    .macAccessibleAction(label: "Cancel verifying") { social.cancelLink() }
            }
        } else {
            let enabled = !social.busy && social.oauthFlow == nil
            // copy:
            Button("Verify with Google") { social.verifyGoogle() }
                .buttonStyle(CowchatPillButtonStyle())
                .disabled(!enabled)
                .macAccessibleAction(label: "Verify with Google", isEnabled: enabled) { social.verifyGoogle() }
        }
    }
}

/// A list's head in Settings, the sidebar's section label: Caption in Text/Tertiary, with 4 under it.
struct SettingsListHead: View {
    let title: String

    var body: some View {
        Text(title)
            .gallopText(.caption, color: SemanticColor.textTertiary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One Google sign-in on the Account page, drawn as the agents rows are: 12 above and below a 36 line holding Google's
/// mark in a 24 box, 12, Google in Body M, and the row's end.
private struct SignInRow<End: View>: View {
    @ViewBuilder let end: () -> End

    var body: some View {
        HStack(spacing: 12) {
            GoogleMark().frame(width: 24, height: 24)
            // copy:
            Text("Google").gallopText(.bodyM, color: SemanticColor.textPrimary).lineLimit(1)
            Spacer(minLength: 12)
            end()
        }
        .frame(height: 36)
        .padding(.vertical, 12)
    }
}

/// The sign-in list's last row, drawn as New bot's is: the 20 add mark in a 24 box, 12, then "Link another Google
/// account" in Body M, pressed as a whole. With no Google sign-in yet it reads "Link a Google account". While the
/// browser is out the row ends in a spinner and Cancel.
private struct LinkGoogleRow: View {
    @ObservedObject var social: SocialStore
    /// Whether the account has a Google sign-in already.
    let another: Bool

    var body: some View {
        // copy:
        let title = another ? "Link another Google account" : "Link a Google account"
        if social.isLinking {
            row(title) {
                HStack(spacing: 8) {
                    GallopSpinner().frame(width: 16, height: 16)
                    // copy:
                    Button("Cancel") { social.cancelLink() }
                        .buttonStyle(CowchatPillButtonStyle())
                        .macAccessibleAction(label: "Cancel linking") { social.cancelLink() }
                }
            }
        } else {
            let enabled = !social.busy && social.oauthFlow == nil
            Button { social.linkGoogle() } label: { row(title) { EmptyView() } }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .macAccessibleAction(label: title, isEnabled: enabled) { social.linkGoogle() }
        }
    }

    private func row<End: View>(_ title: String, @ViewBuilder end: () -> End) -> some View {
        HStack(spacing: 12) {
            GallopIconView(icon: .add, fallbackSystemName: "plus", size: 20)
                .foregroundStyle(SemanticColor.iconSecondary)
                .frame(width: 24, height: 24)
            Text(title).gallopText(.bodyM, color: SemanticColor.textSecondary).lineLimit(1)
            Spacer(minLength: 12)
            end()
        }
        .frame(height: 36)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

/// Settings › Agents' second list: the account's bots, less the one setup made for the hooks (`listedBots`), each with
/// Connect, which shows a new credential once, and Revoke in its ⋯, then a New bot row. The list sits under Claude
/// Code and Codex, in a card of its own, with the bot this Mac's sessions use named under it. Connect on a bot other
/// than that one asks first (`SwitchBotSheet`), since it disconnects them.
struct BotSettings: View {
    @ObservedObject var social: SocialStore
    @State private var isCreating = false
    /// The bot whose Connect waits for Switch bot, and what it does to the saved key, read as Connect was pressed,
    /// since Connect removes the key it is read from.
    @State private var switching: (bot: SocialAgent, change: SocialStore.HooksKeyChange)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // copy:
            SettingsListHead(title: "Bots")
            VStack(spacing: 0) {
                ForEach(social.listedBots) { bot in
                    BotRow(bot: bot, busy: social.busy, connect: {
                        connect(bot)
                    }, revoke: {
                        Task { await social.revokeAgent(bot.id) }
                    })
                    AgentHookSeparator()
                }
                NewBotRow { isCreating = true }
            }
            .gallopCard(cornerRadius: 14)
            if let bot = social.hooksBot {
                // copy:
                Text("This Mac's sessions use \(bot).")
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
                    .padding(.top, 8)
            }
        }
        .sheet(isPresented: Binding(
            get: { isCreating || switching != nil || social.issuedAgent != nil },
            set: { if !$0 { close() } }
        )) {
            // Creating or connecting a bot shows its credential in the same sheet.
            if let issued = social.issuedAgent {
                BotCredentialSheet(issued: issued, endpoint: social.endpoint, unsaved: social.unsavedBotKey, done: close)
            } else if let switching {
                SwitchBotSheet(social: social, bot: switching.bot, warned: switching.change, cancel: close) {
                    self.switching = (switching.bot, $0)
                }
            } else {
                NewBotSheet(social: social) { isCreating = false }
            }
        }
    }

    /// Connect on `bot`: at once when it keeps this Mac's sessions, or after Switch bot when it disconnects them. A key
    /// saved before Connect's turn came, which it would replace, asks first after all.
    private func connect(_ bot: SocialAgent) {
        let change = social.hooksKeyChange(connecting: bot.id)
        if case .replaces = change {
            switching = (bot, change)
            return
        }
        Task {
            if let unwarned = await social.connectAgent(bot.id, warned: change) { switching = (bot, unwarned) }
        }
    }

    private func close() {
        isCreating = false
        switching = nil
        social.dismissAgentCredential()
    }
}

/// What a sheet says before a bot's key replaces the one this Mac's sessions use (`SocialStore.HooksKeyChange`).
enum BotSwitch {
    // copy:
    /// The disconnect, then what restarting a session does: the replaced key is revoked, so a session can't restart
    /// under it, and its room approvals go with it (`social.rs`, `DELETE credentials`).
    static func warning(replacing bot: String?) -> String {
        "Sessions using \(bot ?? "this Mac's current bot") will disconnect from Cowchat. Restarting a session gives it a "
            + "new Cowchat session, and you'll need to add it to shared rooms again."
    }
}

/// Connect on a bot other than the one this Mac's sessions use: what that does to them, then Cancel and Switch bot.
/// Escape is Cancel. Return does nothing, so switching takes a click.
struct SwitchBotSheet: View {
    @ObservedObject var social: SocialStore
    let bot: SocialAgent
    /// What Connect does to the saved key, which the warning names.
    let warned: SocialStore.HooksKeyChange
    let cancel: () -> Void
    /// Connect found another key saved by its turn, which it would replace: the sheet warns about that one instead.
    var refused: (SocialStore.HooksKeyChange) -> Void = { _ in }

    /// The bot whose key Connect replaces, when its name is known.
    private var replacing: String? {
        if case .replaces(let bot, _) = warned { return bot }
        return nil
    }

    var body: some View {
        // copy:
        BotSheetFrame(title: "Connect \(bot.name)") {
            VStack(alignment: .leading, spacing: 8) {
                BotSwitchWarning(text: BotSwitch.warning(replacing: replacing))
                if let error = social.errorMessage {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                }
            }
        } buttons: {
            Spacer(minLength: 0)
            // copy:
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .macAccessibleAction(label: "Cancel", action: cancel)
            Button(action: connect) {
                HStack(spacing: 6) {
                    if social.busy { GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16) }
                    // copy:
                    Text("Switch bot")
                }
            }
            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: social.busy))
            .disabled(social.busy)
            .macAccessibleAction(label: "Switch bot", isEnabled: !social.busy, action: connect)
        }
    }

    private func connect() {
        guard !social.busy else { return }
        Task { if let unwarned = await social.connectAgent(bot.id, warned: warned) { refused(unwarned) } }
    }
}

/// The switch's warning in a bot sheet: Body S in Text/Secondary, wrapping.
private struct BotSwitchWarning: View {
    let text: String

    var body: some View {
        Text(text)
            .gallopText(.bodyS, color: SemanticColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One bot, drawn as the agents rows are: the 20 chatbot mark in a 24 box, 12, its name in Body M, then Connect and a
/// 24 ⋯ holding Revoke, which ends the row at the card's edge as the agents rows' ends do.
private struct BotRow: View {
    let bot: SocialAgent
    let busy: Bool
    let connect: () -> Void
    let revoke: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            GallopIconView(icon: .chatbot, fallbackSystemName: "cpu", size: 20)
                .foregroundStyle(SemanticColor.iconSecondary)
                .frame(width: 24, height: 24)
            Text(bot.name).gallopText(.bodyM, color: SemanticColor.textPrimary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                // copy:
                Button("Connect", action: connect)
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(busy)
                    .macAccessibleAction(label: "Connect \(bot.name)", isEnabled: !busy, action: connect)
                // copy:
                PageRowMoreMenu(isVisible: true, accessibilityLabel: "Actions for \(bot.name)") {
                    // copy:
                    Button("Revoke", role: .destructive, action: revoke)
                }
            }
        }
        .frame(height: 36)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .contextMenu {
            // copy:
            Button("Revoke", role: .destructive, action: revoke)
        }
    }
}

/// The list's last row, which opens the name-and-create sheet: the 20 add mark in a 24 box, 12, "New bot" in Body M.
private struct NewBotRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                GallopIconView(icon: .add, fallbackSystemName: "plus", size: 20)
                    .foregroundStyle(SemanticColor.iconSecondary)
                    .frame(width: 24, height: 24)
                // copy:
                Text("New bot").gallopText(.bodyM, color: SemanticColor.textSecondary)
                Spacer(minLength: 0)
            }
            .frame(height: 36)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .macAccessibleAction(label: "New bot", action: action)
    }
}

/// The frame the bot sheets share with the Join sheet: 480 wide on Surface/600, 26 padding, parts 20 apart, the title
/// in Heading 4 with an optional Body M Text/Tertiary line 3 under it, and the buttons at the bottom.
private struct BotSheetFrame<Content: View, Buttons: View>: View {
    let title: String
    var line: String?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .gallopText(.h4, color: SemanticColor.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let line {
                    Text(line)
                        .gallopText(.bodyM, color: SemanticColor.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            content()
            HStack(spacing: 10) { buttons() }
                .buttonStyle(CowchatPillButtonStyle())
        }
        .padding(26)
        .frame(width: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(SemanticColor.surface600)
    }
}

/// New bot: its name in a 40 field, empty when it opens, then Cancel and Create at the right. Escape is Cancel and
/// Return is Create. When a key is saved for this Mac's sessions, the new bot's key replaces it: the sheet says what
/// that does to them, the button reads Switch bot, and Return does nothing, so switching takes a click. A key saved
/// while the sheet is open makes Create change nothing, and the sheet then shows the warning (`createAgent`).
struct NewBotSheet: View {
    @ObservedObject var social: SocialStore
    let cancel: () -> Void
    @State private var name = ""

    var body: some View {
        let change = social.hooksKeyChange()
        // copy:
        BotSheetFrame(title: "New bot") {
            VStack(alignment: .leading, spacing: 8) {
                // copy:
                CapsuleField(placeholder: "Bot name", text: $name,
                             onSubmit: { if !Self.switches(change) { create(warned: change) } })
                if case .replaces(let bot, _) = change {
                    BotSwitchWarning(text: BotSwitch.warning(replacing: bot))
                }
                if let error = social.errorMessage {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                }
            }
        } buttons: {
            Spacer(minLength: 0)
            // copy:
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .macAccessibleAction(label: "Cancel", action: cancel)
            Button(action: { create(warned: change) }) {
                HStack(spacing: 6) {
                    if social.busy { GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16) }
                    // copy:
                    Text(Self.switches(change) ? "Switch bot" : "Create")
                }
            }
            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: social.busy))
            .keyboardShortcut(Self.switches(change) ? nil : .defaultAction)
            .disabled(!canCreate)
            // copy:
            .macAccessibleAction(label: Self.switches(change) ? "Switch bot" : "Create bot", isEnabled: canCreate,
                                 action: { create(warned: change) })
        }
    }

    private static func switches(_ change: SocialStore.HooksKeyChange) -> Bool {
        if case .replaces = change { return true }
        return false
    }

    private var canCreate: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !social.busy }

    /// Makes the bot, as long as the key it replaces is the one `warned`, what the sheet showed, named.
    private func create(warned: SocialStore.HooksKeyChange) {
        guard canCreate else { return }
        Task { await social.createAgent(name: name.trimmingCharacters(in: .whitespacesAndNewlines), warned: warned) }
    }
}

/// A bot's new credential, shown once: the key in a read-only 40 capsule, Copy command (the flags every Cowchat agent
/// command takes, the bot's ID among them, which stays off the screen), Copy key and Done at the bottom right. When
/// New bot couldn't save the key for the hooks, a Caption under the key says so and names the bot they still use.
struct BotCredentialSheet: View {
    let issued: SocialCreatedAgent
    let endpoint: URL
    var unsaved: SocialStore.UnsavedBotKey?
    let done: () -> Void
    @State private var copied: String?

    var body: some View {
        // copy:
        BotSheetFrame(title: "Connect \(issued.agent.name)", line: "Copy its key now. It won't be shown again.") {
            VStack(alignment: .leading, spacing: 8) {
                SheetSecretField(value: issued.apiKey)
                if let unsaved {
                    Text(Self.unsavedLine(unsaved))
                        .gallopText(.caption, color: SemanticColor.textError)
                }
            }
        } buttons: {
            // copy:
            SheetCopyButton(title: "Copy command", value: BotCredential.command(for: issued, endpoint: endpoint),
                            copied: $copied)
            Spacer(minLength: 0)
            // copy:
            SheetCopyButton(title: "Copy key", value: issued.apiKey, copied: $copied)
            SheetDoneButton(done: done)
        }
    }
}

extension BotCredentialSheet {
    /// The line under a key New bot couldn't save for the hooks. The sheet's own line already says to copy the key now.
    /// It doesn't suggest Connect on the new bot later, which would first revoke the key the running agents use.
    static func unsavedLine(_ unsaved: SocialStore.UnsavedBotKey) -> String {
        guard let bot = unsaved.hooksBot else {
            // copy:
            return "Couldn't save this key for your agents."
        }
        // copy:
        return "Couldn't save this key, so your agents still use \(bot)."
    }
}

/// What Copy command puts on the pasteboard: the flags every Cowchat agent command takes for this bot.
enum BotCredential {
    static func command(for issued: SocialCreatedAgent, endpoint: URL) -> String {
        let name = issued.agent.name.replacingOccurrences(of: "'", with: "'\\''")
        return "--url \(endpoint.absoluteString) --key \(issued.apiKey) --name '\(name)' --agent-id \(issued.agent.id)"
    }
}
