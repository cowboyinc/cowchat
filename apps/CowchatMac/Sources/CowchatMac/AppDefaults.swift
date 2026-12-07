import Foundation
import CowchatKit

/// Where the app keeps its settings: the standard defaults. A debug build that runs against servers on this Mac
/// (`DebugLoopback`) keeps them in its test home instead, so nothing reaches the person's own app settings.
enum AppDefaults {
    static let store: UserDefaults = {
        #if DEBUG
        if let home = DebugLoopback.current?.home {
            // A file of its own, away from Library/Preferences: a suite at <test home>/Library/Preferences/CowchatMac
            // was saved to the person's real ~/Library/Preferences/CowchatMac.plist.
            let path = home.appendingPathComponent(".cowchat/debug-settings").path
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            guard let defaults = UserDefaults(suiteName: path) else {
                fatalError("Cowchat debug loopback: no settings file at \(path)")
            }
            return defaults
        }
        #endif
        return .standard
    }()
}
