#if DEBUG
import AppKit
import SwiftUI
import CowchatKit

/// Debug builds only: launch arguments that size the window and open one screen, so a script can capture every screen
/// of the app without driving its window.
///
/// - `-debugWindowSize <width>x<height>` sets the window's content size.
/// - `-debugNoActivate` keeps the app from bringing itself forward when it launches, so a capture run never takes the
///   person's focus.
/// - `-debugScreen <screen>` opens one screen once the account's rooms are listed: `inbox`, `team`, `friends`,
///   `room:<name>`, `people:<room>`, `invites:<room>`, `addPerson:<room>`, `newRoom`, `joinWithCode`, `whatsNew`,
///   `newMenu`, or `settings:<page>` for the pages `account`, `connection`, `agents`, `theme`, `roomIcons`,
///   `notifications`, `updates` and `whatsNew`.
enum DebugScreens {
    static let screenArgument = "-debugScreen"
    static let windowSizeArgument = "-debugWindowSize"
    static let noActivateArgument = "-debugNoActivate"

    static func value(after flag: String, in arguments: [String] = ProcessInfo.processInfo.arguments) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    static var screen: String? { value(after: screenArgument) }

    static var keepsInBackground: Bool { ProcessInfo.processInfo.arguments.contains(noActivateArgument) }

    static func windowSize(_ text: String?) -> CGSize? {
        guard let parts = text?.split(separator: "x"), parts.count == 2,
              let width = Double(parts[0]), let height = Double(parts[1]), width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The Settings page `settings:<page>` asks for.
    static var settingsPageName: String? {
        guard let screen, screen.hasPrefix("settings:") else { return nil }
        return String(screen.dropFirst("settings:".count))
    }
}

extension Notification.Name {
    /// Debug builds only: a screen the window opens itself, as `-debugScreen` asks: `whatsNew` or `invites`.
    static let cowchatDebugOpen = Notification.Name("CowchatMac.debugOpen")
}

/// Sizes the window and opens the screen the launch arguments ask for.
struct DebugScreenOpener: ViewModifier {
    @ObservedObject var workspace: WorkspaceStore

    func body(content: Content) -> some View {
        content
            .background(DebugWindowSizer(size: DebugScreens.windowSize(DebugScreens.value(after: DebugScreens.windowSizeArgument))))
            .task { await open() }
    }

    private func open() async {
        guard let screen = DebugScreens.screen else { return }
        let (kind, argument) = split(screen)
        if kind != "settings" && kind != "whatsNew" {
            // An account screen waits for the account's rooms, and a session's for its live session.
            for _ in 0..<240 where !isReady(for: argument) { try? await Task.sleep(for: .milliseconds(250)) }
        }
        try? await Task.sleep(for: .milliseconds(500))
        switch kind {
        case "inbox": workspace.show(.inbox)
        case "team": workspace.show(.team)
        case "friends": workspace.show(.friends)
        case "room": await select(argument)
        case "people":
            if let room = await select(argument) { await workspace.showPeople(of: room.id) }
        case "invites":
            if await select(argument) != nil {
                try? await Task.sleep(for: .milliseconds(500))
                NotificationCenter.default.post(name: .cowchatDebugOpen, object: "invites")
            }
        case "addPerson":
            if let room = await select(argument), let session = workspace.liveSessions.session(inRoom: room.id) {
                workspace.presentAddPerson(to: session)
            }
        case "newRoom": workspace.presentNewRoom()
        case "joinWithCode":
            for _ in 0..<80 where !workspace.canJoinWithCode { try? await Task.sleep(for: .milliseconds(250)) }
            workspace.presentJoinWithCode()
        case "settings": NotificationCenter.default.post(name: .cowchatShowSettings, object: nil)
        case "whatsNew": NotificationCenter.default.post(name: .cowchatDebugOpen, object: "whatsNew")
        case "newMenu": DebugNewMenu.open()
        default: NSLog("Cowchat -debugScreen: unknown screen %@", screen)
        }
    }

    private func split(_ screen: String) -> (String, String?) {
        guard let colon = screen.firstIndex(of: ":") else { return (screen, nil) }
        return (String(screen[..<colon]), String(screen[screen.index(after: colon)...]))
    }

    private func isReady(for roomName: String?) -> Bool {
        guard let store = workspace.accountGlobal, store.connectionStatus.isConnected, !store.rooms.isEmpty,
              !workspace.social.rooms.isEmpty else { return false }
        guard let roomName else { return true }
        return workspace.sidebarRooms.contains { $0.room.name == roomName }
    }

    @discardableResult
    private func select(_ name: String?) async -> Room? {
        guard let name, let row = workspace.sidebarRooms.first(where: { $0.room.name == name }) else {
            NSLog("Cowchat -debugScreen: no room named %@", name ?? "")
            return nil
        }
        await workspace.select(room: row.room, on: row.server)
        return row.room
    }
}

/// Opens the toolbar's New menu as a click on it does.
enum DebugNewMenu {
    @MainActor static func open() {
        guard let window = NSApp.windows.first(where: { $0.toolbar != nil }),
              let item = window.toolbar?.items.first(where: { item in
                  item.view.map { descendants(of: $0).contains { ($0 as? NSControl)?.toolTip == "New" || $0.toolTip == "New" } } == true
                      || item.toolTip == "New" || item.label == "New"
              }) else {
            NSLog("Cowchat -debugScreen newMenu: no New item in the toolbar")
            return
        }
        if let menuItem = item as? NSMenuToolbarItem {
            menuItem.menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: menuItem.view)
            return
        }
        guard let view = item.view else { return }
        if let button = descendants(of: view).compactMap({ $0 as? NSButton }).first {
            button.performClick(nil)
        } else {
            NSLog("Cowchat -debugScreen newMenu: the New item has no button")
        }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }
}

/// Sets the window's content size once the view is in its window.
private struct DebugWindowSizer: NSViewRepresentable {
    let size: CGSize?

    final class SizingView: NSView {
        var size: CGSize?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let size, let window else { return }
            self.size = nil
            DispatchQueue.main.async { window.setContentSize(size) }
        }
    }

    func makeNSView(context: Context) -> SizingView {
        let view = SizingView()
        view.size = size
        return view
    }

    func updateNSView(_ nsView: SizingView, context: Context) {}
}
#endif
