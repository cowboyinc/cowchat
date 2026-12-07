import Foundation
import CowchatKit

/// Where the app keeps its settings: the standard defaults. A debug build that runs against servers on this Mac
/// (`DebugLoopback`) keeps them in its test home instead, so the app's own settings never reach the person's.
enum AppDefaults {
    static let store: UserDefaults = {
        #if DEBUG
        return store(for: DebugLoopback.current)
        #else
        return .standard
        #endif
    }()

    #if DEBUG
    /// A debug build's settings: the standard defaults, or with servers on this Mac a file in the test home.
    static func store(for settings: DebugLoopback.Settings?) -> UserDefaults {
        guard let home = settings?.home else { return .standard }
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
}
