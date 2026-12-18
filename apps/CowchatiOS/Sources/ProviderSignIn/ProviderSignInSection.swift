import SwiftUI
import CowchatKit

/// Continue with Google, when the server offers Google sign-in, above the form's other ways in.
struct ProviderSignInSection: View {
    let serverURL: String

    @EnvironmentObject private var store: ConnectionsStore
    @Environment(\.dismiss) private var dismiss
    /// Whether the server offers Google sign-in, nil until it answers.
    @State private var offersGoogle: Bool?
    @State private var running = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let offersGoogle {
                if offersGoogle {
                    button
                    divider
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let error { Text(error).gallopText(.bodyM, color: SemanticColor.textError) }
        }
        .task {
            #if DEBUG
            LoopbackCheck.runIfRequested()
            #endif
            guard let api = api() else { offersGoogle = false; return }
            let capabilities: SocialCapabilities? = try? await api.request(["social", "v1", "capabilities"], auth: false)
            offersGoogle = Self.offersGoogle(capabilities)
        }
    }

    /// Whether a server's capabilities offer Google sign-in, the only sign-in the app uses.
    static func offersGoogle(_ capabilities: SocialCapabilities?) -> Bool {
        capabilities?.providers.contains(SocialSignIn.provider) ?? false
    }

    private func api() -> SocialAPI? {
        URL(string: serverURL.trimmingCharacters(in: .whitespaces)).flatMap { try? SocialAPI(endpoint: $0) }
    }

    private var divider: some View {
        HStack(spacing: 12) {
            Rectangle().fill(SemanticColor.borderDefault).frame(height: 1)
            Text("or").gallopText(.bodyS, color: SemanticColor.textTertiary)
            Rectangle().fill(SemanticColor.borderDefault).frame(height: 1)
        }
        .padding(.vertical, 2)
        .accessibilityHidden(true)
    }

    private var button: some View {
        Button { signIn() } label: {
            HStack(spacing: 8) {
                Image("GoogleMark").resizable().frame(width: 20, height: 20).accessibilityHidden(true)
                Text("Continue with Google")
            }
        }
            .buttonStyle(GallopButtonStyle(kind: .outline))
            .disabled(running || store.isAdding)
            .accessibilityIdentifier("signin.google")
    }

    private func signIn() {
        let url = serverURL.trimmingCharacters(in: .whitespaces)
        guard let api = api() else { return }
        running = true
        error = nil
        Task {
            let flow = ProviderSignIn(backend: SocialAPIBackend(api: api), browser: WebAuthBrowser(ephemeral: false))
            let result = await flow.run()
            running = false
            switch result {
            case .signedIn(let key, let account):
                let name = account.displayName.trimmingCharacters(in: .whitespaces)
                do {
                    _ = try await store.add(server: .global(url: url), credential: .key(key),
                                            displayName: name.isEmpty ? account.handle : name,
                                            accountID: account.id)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            case .cancelled:
                break
            case .failed(let message):
                error = message
            }
        }
    }
}
