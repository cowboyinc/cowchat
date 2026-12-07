import Foundation
import CowchatKit

/// Where the app keeps its settings: the standard defaults. A debug build that runs against servers on this Mac
/// (`DebugLoopback`) keeps them in its test home instead, so nothing reaches the person's own app settings.
enum AppDefaults {
    static let store: UserDefaults = {
        #if DEBUG
        if let home = DebugLoopback.current?.home {
            let path = home.appendingPathComponent("Library/Preferences/CowchatMac").path
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            guard let defaults = UserDefaults(suiteName: path) else {
                fatalError("Cowchat debug loopback: no settings file at \(path)")
            }
            return defaults
        }
        #endif
        return .standard
    }()
}
