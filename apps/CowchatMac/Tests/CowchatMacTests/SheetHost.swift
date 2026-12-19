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

    /// Saves the view with the sheet `present` puts over it, such as an alert asking to confirm, as `<name>.png` in the
    /// folder `COWCHAT_SHEET_SNAPSHOTS` names, then closes the sheet with its `cancel` button. The sheet is drawn at the
    /// window's top centre, where AppKit attaches it, over the view dimmed a little. Only in light: offscreen, an alert
    /// draws its background white in either appearance, so its dark text can't be read. Without the folder, nothing is
    /// presented.
    func snapshotWithSheet(_ name: String, cancel: String = "Cancel", present: () throws -> Void) throws {
        guard let folder = ProcessInfo.processInfo.environment["COWCHAT_SHEET_SNAPSHOTS"] else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        window.appearance = NSAppearance(named: .aqua)
        settle()
        try present()
        settle()
        let sheet = try XCTUnwrap(window.attachedSheet, "No sheet")
        let base = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: base)
        let content = try XCTUnwrap(sheet.contentView)
        let top = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: top)
        let size = view.bounds.size
        let composite = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
            bitsPerPixel: 0))
        composite.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: composite)
        base.draw(in: CGRect(origin: .zero, size: size))
        NSColor.black.withAlphaComponent(0.15).setFill()
        CGRect(origin: .zero, size: size).fill(using: .sourceOver)
        let sheetSize = content.bounds.size
        top.draw(in: CGRect(x: (size.width - sheetSize.width) / 2, y: size.height - sheetSize.height,
                            width: sheetSize.width, height: sheetSize.height))
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(composite.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent(name + ".png"))
        try pressInSheet(cancel)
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

    /// Clicks at `point`, in the window with its origin at the bottom left, as the mouse does. A window that was never
    /// ordered in takes no mouse events, so the first click orders it in, transparent and far off any screen.
    func click(at point: CGPoint) {
        orderIn()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                           pressure: type == .leftMouseDown ? 1 : 0)
            if let event { window.sendEvent(event) }
            settle(for: 0.05)
        }
        settle()
    }

    /// Orders the window in, transparent and far off any screen, as a click or a sheet over it needs.
    func orderIn() {
        guard !window.isVisible else { return }
        window.alphaValue = 0
        window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        settle()
    }

    /// Presses Return as the keyboard does, through the window's key equivalents, where a sheet's default act takes it.
    /// True when something in the window took it.
    @discardableResult
    func pressReturn() -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
                                     keyCode: 36)
        let taken = event.map { window.performKeyEquivalent(with: $0) } ?? false
        settle()
        return taken
    }

    /// The colour a pill fills with, read left of its label, in light or dark.
    func fill(of action: Action, dark: Bool = false) throws -> String {
        try hex(at: CGPoint(x: action.frame.minX + 8, y: action.frame.midY), dark: dark)
    }

    /// The hex the view draws at `point`, in the window with its origin at the bottom left, in light or dark. The
    /// offscreen drawing's colour space shifts colours a little from their tokens, so compare it with another reading.
    func hex(at point: CGPoint, dark: Bool = false) throws -> String {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.appearance = nil }
        settle()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let color = try XCTUnwrap(bitmap.colorAt(x: Int(point.x * scale), y: Int((view.bounds.height - point.y) * scale))?
            .usingColorSpace(.sRGB))
        return String(format: "#%02X%02X%02X", Int(round(color.redComponent * 255)), Int(round(color.greenComponent * 255)),
                      Int(round(color.blueComponent * 255)))
    }

    /// Performs the named action `name` of the element labelled `label`, as a screen reader's actions menu does, which
    /// offers what the element's right-click menu holds.
    func perform(_ name: String, on label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let found = try XCTUnwrap(Self.actionViews(in: view).first { $0.label == label }, "No \(label) in \(labels)",
                                  file: file, line: line)
        let action = try XCTUnwrap(found.accessibilityCustomActions()?.first { $0.name == name },
                                   "\(label) has no \(name)", file: file, line: line)
        XCTAssertTrue(action.handler?() ?? false, file: file, line: line)
        settle()
    }

    /// The sheet over the window, such as an alert asking to confirm, with its text and buttons, or nil.
    var sheetTexts: [String]? {
        guard let sheet = window.attachedSheet, let content = sheet.contentView else { return nil }
        func texts(_ view: NSView) -> [String] {
            let own: [String]
            if let field = view as? NSTextField { own = [field.stringValue] }
            else if let button = view as? NSButton { own = [button.title] }
            else { own = [] }
            return own + view.subviews.flatMap(texts)
        }
        return texts(content).filter { !$0.isEmpty }
    }

    /// Clicks the button titled `title` in the sheet over the window.
    func pressInSheet(_ title: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let sheet = try XCTUnwrap(window.attachedSheet, "No sheet", file: file, line: line)
        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
        }
        let button = try XCTUnwrap(buttons(try XCTUnwrap(sheet.contentView)).first { $0.title == title },
                                   "No \(title) in the sheet", file: file, line: line)
        button.performClick(nil)
        settle()
    }

    static func actionViews(in view: NSView) -> [AccessibleActionOverlay.ActionView] {
        (view as? AccessibleActionOverlay.ActionView).map { [$0] } ?? view.subviews.flatMap(actionViews(in:))
    }
}

extension NSWindow {
    /// Presses a key as AppKit hands it on: to the window's key equivalents first, then to whoever has the keyboard.
    func pressKey(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        let arrow = code == 125 || code == 126
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                     modifierFlags: arrow ? [.numericPad, .function] : modifiers,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                                     context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                     isARepeat: false, keyCode: code)
        guard let event, !performKeyEquivalent(with: event) else { return }
        firstResponder?.keyDown(with: event)
    }
}
