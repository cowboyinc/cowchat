#if canImport(AppKit)
import AppKit
public typealias GallopNativeImage = NSImage
#else
import UIKit
public typealias GallopNativeImage = UIImage
#endif
import SwiftUI

/// `NSCache` does not declare `Sendable`, even though this wrapper serializes
/// every access. Each entry records either an immutable decoded image or a
/// missing result, so failed resource lookups do not repeat on every render.
public final class OriginalNativeImageCache: @unchecked Sendable {
    private final class Entry {
        let image: GallopNativeImage?

        init(image: GallopNativeImage?) {
            self.image = image
        }
    }

    private let cache = NSCache<NSString, Entry>()
    private let lock = NSLock()

    public func image(for key: NSString, load: () -> GallopNativeImage?) -> GallopNativeImage? {
        lock.lock()
        defer { lock.unlock() }

        if let cached = cache.object(forKey: key) { return cached.image }

        let entry = Entry(image: load())
        cache.setObject(entry, forKey: key)
        return entry.image
    }
}

/// The Gallop brand icon set, shipped as SVGs in the Gallop resource bundle.
/// Raw values are the on-disk filenames (`Icons/svg/<rawValue>.svg`); the
/// parity test in `GallopIconsTests` keeps the two in step, since nothing
/// generates this enum.
public enum GallopIcon: String, CaseIterable, Sendable {
    case add
    case arrowUpRight = "arrow-up-right"
    /// From cowboyinc/macos Gallop/Icons/svg at 1f727d9. It is filled, so Settings' outline list draws the SF bell.
    case bell
    /// A run of agent messages a room folds away.
    case chatbot
    /// The Join sheet's tick on the chosen session.
    case checkmark
    case chevronDown = "chevron-down"
    /// Dash's 16pt Chat detail chevron, exported separately from the 24pt
    /// large variant because the paths are not scale-equivalent.
    case chevronDownExtraSmall = "chevron-down-extra-small"
    /// Dash's `Chevron` set draws each size separately rather than scaling one
    /// path, so the 20pt Small variant is not `chevron-down` rotated — it is a
    /// narrower glyph. `chevron-down` above is the 24pt Large variant; the
    /// size suffix here marks the two apart until the set is mirrored in full.
    case chevronRightSmall = "chevron-right-small"
    /// Dash's 16pt Chat detail chevron, exported separately from the 20pt
    /// small variant because the paths are not scale-equivalent.
    case chevronRightExtraSmall = "chevron-right-extra-small"
    /// Dash's 16pt Chat detail chevron, exported separately from the 24pt
    /// large variant because the paths are not scale-equivalent.
    case chevronUpExtraSmall = "chevron-up-extra-small"
    /// A pull request whose checks failed.
    case circleX = "circle-x"
    /// From cowboyinc/macos Gallop/Icons/svg at 1f727d9, for saving an attachment and Settings' Updates page.
    case cloudDownload = "cloud-download"
    case copy
    case dismiss
    /// Dash's 16pt user-message edit glyph from Figma component `584:7533`.
    case edit
    case ellipsis
    /// From cowboyinc/macos Gallop/Icons/svg at 1f727d9, for a message's attachment chip.
    case file
    case folder
    /// The Inbox's nav row in the sidebar.
    case incoming
    case lock
    case message
    /// From the gallop web set (Network.svg). The sidebar's cells draw the Network family in place of their state mark
    /// while the server they are on cannot be reached (navigation note, section 3.10).
    case network
    /// From the gallop web set (Network_Down.svg), for a server the app has lost.
    case networkDown = "network-down"
    /// From the gallop web set (Network_Error.svg), for a server that refused the app.
    case networkError = "network-error"
    /// The Team page's nav row in the sidebar.
    case posse
    /// From the gallop web set (Retry.svg) — the mac port has no retry glyph.
    case retry
    case search
    case send
    case settings
    /// From the gallop web set (Settings.Slider), for the sidebar search's filter button (navigation round 2,
    /// section 3.4).
    case settingsSlider = "settings-slider"
    /// From the gallop web set (Sidebar.Collapsed and Sidebar.Expanded). The toolbar's sidebar button draws Expanded
    /// while the sidebar shows and Collapsed while it is hidden, as the prototype site's rail swaps them.
    case sidebarCollapsed = "sidebar-collapsed"
    case sidebarExpanded = "sidebar-expanded"
    /// From cowboyinc/macos Gallop/Icons/svg at 1f727d9, for the Slack sheet's picture.
    case slack
    /// A pull request whose checks passed.
    case success
    /// Dash Overview's destination glyph — used for the Lobby home row.
    case sunrise
    /// Dash Chat's live-task indicator from Figma node `1762:71500`.
    case thinking
    case trash
    /// Dash Chat's terminal-run warning from Figma node `2086:16141`.
    case warning

    /// The icon as a tintable SwiftUI image, or nil when the resource bundle
    /// or the file inside it is absent. Callers own the fallback decision —
    /// resolution never traps, so a build that shipped without the bundle
    /// degrades instead of crashing (COW-2689).
    public var image: Image? { Self.images[self] }

    /// The original authored-colour image, for components such as Dash's
    /// status bar whose SVG encodes several semantic colours. Most callers
    /// should continue to use ``image`` so their glyph follows its context.
    /// Unlike the tintable collection, this is resolved lazily: the shell's
    /// always-visible avatar must not decode every authored-colour SVG at
    /// launch.
    public var originalImage: Image? {
        let key = rawValue as NSString
        guard let native = Self.originalNativeImageCache.image(for: key, load: {
            originalNativeImage(in: Self.resourceBundle)
        }) else {
            return nil
        }
        #if canImport(AppKit)
        return Image(nsImage: native)
        #else
        return Image(uiImage: native).renderingMode(.original)
        #endif
    }

    /// Resolved once per process. SwiftUI evaluates bodies constantly, so the
    /// SVG decode must not sit on that path.
    public static let images: [GallopIcon: Image] = {
        resolvedImages(in: resourceBundle)
    }()

    private static let resourceBundle = SeasonFontProvider.resourceBundle(
        searching: SeasonFontProvider.resourceBundleCandidates
    )

    /// Kept apart from ``images`` because `NSImage.isTemplate` discards the
    /// authored colours needed by the network and gas-range status indicators.
    private static let originalNativeImageCache = OriginalNativeImageCache()

    public static func resolvedImages(in bundle: Bundle?) -> [GallopIcon: Image] {
        var resolved: [GallopIcon: Image] = [:]
        for icon in allCases {
            if let native = icon.nativeImage(in: bundle) {
                #if canImport(AppKit)
                resolved[icon] = Image(nsImage: native)
                #else
                resolved[icon] = Image(uiImage: native).renderingMode(.template)
                #endif
            }
        }
        return resolved
    }

    /// Loads the SVG as a template image so it adopts the surrounding
    /// foreground colour instead of painting its authored ink. nil — never a
    /// trap — for a missing bundle or a missing/undecodable file.
    public static func nativeImage(for icon: GallopIcon, in bundle: Bundle?) -> GallopNativeImage? {
        icon.nativeImage(in: bundle)
    }

    #if canImport(AppKit)
    private func nativeImage(in bundle: Bundle?) -> NSImage? {
        guard let url = bundle?.url(forResource: "Icons/svg/\(rawValue)", withExtension: "svg"),
              let image = NSImage(contentsOf: url)
        else { return nil }
        image.isTemplate = true
        return image
    }

    private func originalNativeImage(in bundle: Bundle?) -> NSImage? {
        guard let url = bundle?.url(forResource: "Icons/svg/\(rawValue)", withExtension: "svg"),
              let image = NSImage(contentsOf: url)
        else { return nil }
        return image
    }
    #else
    // UIKit cannot read a bare SVG file, so on iOS the icons come from the package's own asset catalog.
    private func nativeImage(in bundle: Bundle?) -> UIImage? {
        guard let bundle else { return nil }
        return UIImage(named: rawValue, in: bundle, with: nil)?.withRenderingMode(.alwaysTemplate)
    }

    private func originalNativeImage(in bundle: Bundle?) -> UIImage? {
        guard let bundle else { return nil }
        return UIImage(named: rawValue, in: bundle, with: nil)?.withRenderingMode(.alwaysOriginal)
    }
    #endif
}

/// Renders a Gallop icon at a fixed size, falling back to an SF Symbol when
/// the resource bundle is missing.
public struct GallopIconView: View {
    public let icon: GallopIcon
    public let fallbackSystemName: String
    public var size: CGFloat = 16

    public init(icon: GallopIcon, fallbackSystemName: String, size: CGFloat = 16) {
        self.icon = icon
        self.fallbackSystemName = fallbackSystemName
        self.size = size
    }

    public var body: some View {
        if let image = icon.image {
            image.resizable().scaledToFit().frame(width: size, height: size)
        } else {
            Image(systemName: fallbackSystemName)
                .font(.system(size: size * 0.82, weight: .medium))
                .frame(width: size, height: size)
        }
    }
}
