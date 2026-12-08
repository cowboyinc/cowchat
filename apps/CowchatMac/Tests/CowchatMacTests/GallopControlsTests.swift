import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The app's controls take their colours from Gallop's state tokens (Gallop audit of the Mac redesign).
final class GallopControlsTests: XCTestCase {
    /// The sRGB hex a colour resolves to in light or dark, as `SemanticColor.allTokens` writes it.
    static func hex(_ color: Color, dark: Bool) -> String {
        var resolved = ""
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let ns = NSColor(color).usingColorSpace(.sRGB)!
            resolved = String(format: "#%02X%02X%02X", Int(round(ns.redComponent * 255)),
                              Int(round(ns.greenComponent * 255)), Int(round(ns.blueComponent * 255)))
        }
        return resolved
    }

    /// Fails unless `color` is the Gallop token `name` in both light and dark.
    static func assertToken(_ color: Color, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let token = SemanticColor.allTokens.first(where: { $0.name == name }) else {
            return XCTFail("No token \(name)", file: file, line: line)
        }
        XCTAssertEqual(hex(color, dark: false), token.light, "\(name), light", file: file, line: line)
        XCTAssertEqual(hex(color, dark: true), token.dark, "\(name), dark", file: file, line: line)
    }

    // MARK: The pill

    func testAPillsKindFollowsItsProminenceAndRole() {
        typealias Kind = CowchatPillButtonStyle.Kind
        XCTAssertEqual(Kind(prominent: true, role: nil), .primary)
        XCTAssertEqual(Kind(prominent: false, role: nil), .secondary)
        XCTAssertEqual(Kind(prominent: false, role: .cancel), .secondary)
        XCTAssertEqual(Kind(prominent: false, role: .destructive), .destructive)
        XCTAssertEqual(Kind(prominent: true, role: .destructive), .destructive, "The role wins")
    }

    func testAPillIsPressedBeforeHoveredAndAtRestWhileDisabled() {
        let phase = CowchatPillButtonStyle.phase
        XCTAssertEqual(phase(true, false, false), .rest)
        XCTAssertEqual(phase(true, false, true), .hover)
        XCTAssertEqual(phase(true, true, true), .pressed)
        XCTAssertEqual(phase(true, true, false), .pressed)
        XCTAssertEqual(phase(false, true, true), .rest, "A disabled pill keeps its rest colours")
    }

    func testEachPillPhaseTakesGallopsButtonTokens() {
        let expected: [(CowchatPillButtonStyle.Kind, CowchatPillButtonStyle.Phase, String, String)] = [
            (.primary, .rest, "buttonPrimaryDefault", "buttonPrimaryTextDefault"),
            (.primary, .hover, "buttonPrimaryHover", "buttonPrimaryTextHover"),
            (.primary, .pressed, "buttonPrimaryPressed", "buttonPrimaryTextPressed"),
            (.secondary, .rest, "buttonSecondaryDefault", "buttonSecondaryTextDefault"),
            (.secondary, .hover, "buttonSecondaryHover", "buttonSecondaryTextHover"),
            (.secondary, .pressed, "buttonSecondaryPressed", "buttonSecondaryTextPressed"),
            (.destructive, .rest, "buttonPrimaryDestructiveDefault", "buttonPrimaryDestructiveTextDefault"),
            (.destructive, .hover, "buttonPrimaryDestructiveHover", "buttonPrimaryDestructiveTextHover"),
            (.destructive, .pressed, "buttonPrimaryDestructivePressed", "buttonPrimaryDestructiveTextPressed"),
        ]
        XCTAssertEqual(expected.count, CowchatPillButtonStyle.Kind.allCases.count * CowchatPillButtonStyle.Phase.allCases.count)
        for (kind, phase, fill, label) in expected {
            let colors = CowchatPillButtonStyle.colors(kind, phase)
            Self.assertToken(colors.fill, fill)
            Self.assertToken(colors.label, label)
        }
    }

    /// Every kind of pill in every phase, and disabled, in light and dark.
    @MainActor
    func testThePillsDrawEachPhase() throws {
        let host = SheetHost(PillPhases().padding(20).background(SemanticColor.surface600),
                             size: CGSize(width: 560, height: 230))
        try host.snapshot("pill-phases")
    }

    // MARK: The sheets moved to the starting sheets' frame

    @MainActor
    func testTheRoomKeySheetKeepsItsButtonsAndTheirActions() throws {
        var log: [String] = []
        let locked = SheetHost(RoomKeyHarness(draft: "", isUnlocked: false) { log.append($0) },
                               size: CGSize(width: 480, height: 260))
        try locked.snapshot("room-key")
        XCTAssertEqual(locked.labels, ["Cancel", "Save key"], "Forget key only while a key is saved")
        XCTAssertFalse(try locked.action("Save key").isEnabled, "Nothing to save yet")
        XCTAssertEqual(try locked.action("Save key").frame.height, CowchatPillButtonStyle.height)
        try locked.press("Cancel")
        XCTAssertEqual(log, ["cancel"])

        log = []
        let unlocked = SheetHost(RoomKeyHarness(draft: "s3cret", isUnlocked: true,
                                                error: "Could not save the key. Check that it matches this room and Keychain is available.") {
            log.append($0)
        }, size: CGSize(width: 480, height: 280))
        try unlocked.snapshot("room-key-unlocked")
        XCTAssertEqual(unlocked.labels, ["Forget key", "Cancel", "Save key"])
        let forget = try unlocked.action("Forget key"), save = try unlocked.action("Save key")
        XCTAssertEqual(forget.frame.minX, 26, accuracy: 1, "Forget key at the left")
        XCTAssertEqual(save.frame.maxX, 480 - 26, accuracy: 1, "Save key at the right")
        XCTAssertEqual(forget.frame.height, save.frame.height, "One button size")
        XCTAssertTrue(save.isEnabled)
        try unlocked.press("Save key")
        try unlocked.press("Forget key")
        XCTAssertEqual(log, ["save:s3cret", "forget"])
    }

    @MainActor
    func testRenameKeepsCancelAndRenameAndRenamesTheRoom() throws {
        let suite = "GallopControlsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("creator-agent", forKey: "CowchatMac.agentID")
        let connection = MockRoomConnection()
        let room = Room(roomID: "design", name: "Design", description: nil, parentID: nil,
                        createdAt: "2026-08-04T12:00:00Z", createdBy: "creator-agent", visibility: "public",
                        lastActivity: nil, memberCount: nil, encrypted: false)
        connection.listedRooms = [room]
        let store = ChatStore(connection: connection, defaults: defaults, roomCredentialStore: AccountCredentials())
        store.rooms = [room]
        store.connectionStatus = .connected
        store.roomBeingRenamed = room

        let host = SheetHost(RenameRoomView(room: room).environmentObject(store), size: CGSize(width: 480, height: 260))
        try host.snapshot("rename-room")
        XCTAssertEqual(host.labels, ["Cancel", "Rename room"])
        XCTAssertFalse(try host.action("Rename room").isEnabled, "The name is unchanged")
        XCTAssertEqual(try host.action("Rename room").frame.height, CowchatPillButtonStyle.height)

        try type("Product Design", in: host)
        XCTAssertTrue(try host.action("Rename room").isEnabled)
        try host.press("Rename room")
        for _ in 0..<50 where connection.renamedRooms.isEmpty { host.settle(for: 0.02) }
        XCTAssertEqual(connection.renamedRooms.first?.0, "design")
        XCTAssertEqual(connection.renamedRooms.first?.1, "Product Design")
        XCTAssertNil(store.roomBeingRenamed, "Renaming closes the sheet")

        store.roomBeingRenamed = room
        let empty = SheetHost(RenameRoomView(room: room).environmentObject(store), size: CGSize(width: 480, height: 260))
        try type("", in: empty)
        try empty.snapshot("rename-room-empty")
        XCTAssertFalse(try empty.action("Rename room").isEnabled)
        try empty.press("Cancel")
        XCTAssertNil(store.roomBeingRenamed, "Cancel closes the sheet")
    }

    /// Types into the view's first text field as the keyboard does, through the window's field editor.
    @MainActor
    private func type<Content: View>(_ text: String, in host: SheetHost<Content>) throws {
        let field = try XCTUnwrap(Self.textFields(in: host.view).first)
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(host.window.fieldEditor(false, for: field) as? NSTextView)
        editor.selectAll(nil)
        if text.isEmpty { editor.deleteBackward(nil) } else { editor.insertText(text, replacementRange: editor.selectedRange()) }
        host.settle()
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields(in:))
    }

    // MARK: The pills moved to the pill style

    @MainActor
    func testTheNewMessagesPillCountsAndScrolls() throws {
        XCTAssertEqual(NewMessagesPill.title(count: 1), "1 new message")
        XCTAssertEqual(NewMessagesPill.title(count: 3), "3 new messages")
        var scrolls: [Bool] = []
        let host = SheetHost(NewMessagesPill(count: 3) { scrolls.append($0) }.padding(20)
            .background(SemanticColor.surface500), size: CGSize(width: 220, height: 80))
        try host.snapshot("new-messages-pill")
        let pill = try host.action("Show new messages")
        XCTAssertEqual(pill.frame.height, CowchatPillButtonStyle.height)
        try host.press("Show new messages")
        XCTAssertEqual(scrolls, [false], "A screen reader's press scrolls without the animation")
    }


    // MARK: Avatars

    /// A lettered avatar's initial is Season Sans built at the avatar's size, as the macos repo's `AccountAvatar` sets
    /// its own, in place of the system's rounded font.
    @MainActor
    func testAvatarInitialsAreSeasonSansAtTheAvatarsSize() throws {
        let style = GallopTextStyle.avatarInitial(size: 24)
        XCTAssertEqual(style.family, .sans)
        XCTAssertEqual(style.weight, 750)
        XCTAssertEqual(style.size, 24 * 0.42, accuracy: 0.001)
        XCTAssertEqual(GallopTextStyle.avatarInitial(size: 32).size, 32 * 0.42, accuracy: 0.001)
        let host = SheetHost(HStack(spacing: 12) {
            AgentAvatar(name: "Ryan Chan", size: 24)
            AgentAvatar(name: "fix-reconnect", size: 24)
            SocialPersonAvatar(name: "Chad DePue", size: 24, letters: 1)
            SocialPersonAvatar(name: "Chad DePue", size: 32)
            SocialPersonAvatar(name: "Chad DePue")
        }.padding(16).background(SemanticColor.surface500), size: CGSize(width: 240, height: 72))
        try host.snapshot("avatars")
    }
}

/// The room key sheet with its draft held as the room holds it, and each act written to `log`.
private struct RoomKeyHarness: View {
    @State var draft: String
    let isUnlocked: Bool
    var error: String?
    let log: (String) -> Void

    var body: some View {
        RoomKeySheet(roomName: "design", isUnlocked: isUnlocked, draft: $draft, error: error,
                     save: { log("save:\(draft)") }, forget: { log("forget") }, cancel: { log("cancel") })
    }
}

/// A grid of the pill's kinds by phase, for looking at.
private struct PillPhases: View {
    var body: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(CowchatPillButtonStyle.Kind.allCases, id: \.self) { kind in
                GridRow {
                    ForEach(CowchatPillButtonStyle.Phase.allCases, id: \.self) { phase in
                        CowchatPillFace(kind: kind, phase: phase) { Text(Self.title(kind)) }
                    }
                    CowchatPillFace(kind: kind, isEnabled: false) { Text(Self.title(kind)) }
                }
            }
        }
    }

    private static func title(_ kind: CowchatPillButtonStyle.Kind) -> String {
        switch kind {
        case .primary: return "Save key"
        case .secondary: return "Cancel"
        case .destructive: return "Forget key"
        }
    }
}
