import Foundation
@testable import CowchatMac

extension HostedAgentCredentialFile {
    /// The hooks' key file in a new temporary folder, so a test never reads or writes `~/.cowchat`.
    static func temporary() -> HostedAgentCredentialFile {
        HostedAgentCredentialFile(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("cowchat-key-\(UUID().uuidString)", isDirectory: true))
    }
}
