import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac

/// Draws a view in a window that is never shown, and reads its buttons: every button in the sheets and Settings
/// publishes its label through `macAccessibleAction`, so the labels, whether each is enabled, and where each sits say
/// what the person can press.
@MainActor
final class SheetHost<Content: View> {
    struct Action: Equatable {
        let label: String
        let isEnabled: Bool
        /// In the window, with its origin at the bottom left.
        let frame: CGRect
    }

    let window: NSWindow
    let view: NSHostingView<Content>

    init(_ content: Content, size: CGSize) {
        _ = NSApplication.shared
        view = NSHostingView(rootView: content)
        view.frame = CGRect(origin: .zero, size: size)
        window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        settle()
    }

    deinit {
        let window = window
        MainActor.assumeIsolated { window.close() }
    }

    /// Lets the view lay itself out and run its tasks.
    func settle(for seconds: TimeInterval = 0.1) {
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        view.layoutSubtreeIfNeeded()
    }

    /// Saves what the view draws as `<name>.png`, in light and dark, in the folder `COWCHAT_SHEET_SNAPSHOTS` names, for
    /// looking at a sheet without opening the app. Without it, nothing is saved.
    func snapshot(_ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["COWCHAT_SHEET_SNAPSHOTS"] else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            settle()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent(name + (dark ? "-dark" : "") + ".png"))
        }
        window.appearance = nil
        settle()
    }

    var actions: [Action] {
        Self.actionViews(in: view).map {
            Action(label: $0.label, isEnabled: $0.actionIsEnabled, frame: $0.convert($0.bounds, to: nil))
        }
    }

    var labels: [String] { actions.map(\.label) }

    func action(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws -> Action {
        try XCTUnwrap(actions.first { $0.label == label }, "No \(label) in \(labels)", file: file, line: line)
    }

    /// Presses the button with `label`, as a screen reader or a click does.
    func press(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let found = Self.actionViews(in: view).first { $0.label == label }
        XCTAssertTrue(try XCTUnwrap(found, "No \(label) in \(labels)", file: file, line: line).accessibilityPerformPress(),
                      "\(label) is disabled", file: file, line: line)
    }

    private static func actionViews(in view: NSView) -> [AccessibleActionOverlay.ActionView] {
        (view as? AccessibleActionOverlay.ActionView).map { [$0] } ?? view.subviews.flatMap(actionViews(in:))
    }
}
