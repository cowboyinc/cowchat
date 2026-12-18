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

    /// A busy act keeps its rest colours at full strength, so its spinner shows, but takes no click, no Return and no
    /// screen reader's press, which reads it as unavailable. An act disabled for another reason dims.
    @MainActor
    func testABusyActKeepsItsColoursAndTakesNoPress() throws {
        var performed = 0
        func host(isEnabled: Bool = true, busy: Bool = false) -> SheetHost<some View> {
            SheetHost(SheetButtons(act: "Save key", isEnabled: isEnabled, busy: busy, cancel: {}, perform: { performed += 1 })
                .padding(20).background(SemanticColor.surface600), size: CGSize(width: 440, height: 80))
        }
        let ready = host()
        let act = try ready.action("Save key")
        ready.click(at: CGPoint(x: act.frame.midX, y: act.frame.midY))
        XCTAssertEqual(performed, 1, "A ready act takes a click")
        XCTAssertTrue(ready.pressReturn())
        XCTAssertEqual(performed, 2, "and Return")

        performed = 0
        let busy = host(busy: true)
        let busyAct = try busy.action("Save key")
        XCTAssertFalse(busyAct.isEnabled, "A screen reader reads it as unavailable")
        busy.click(at: CGPoint(x: busyAct.frame.midX, y: busyAct.frame.midY))
        busy.pressReturn()
        let element = try XCTUnwrap(Self.actionViews(in: busy.view).first { $0.label == "Save key" })
        XCTAssertFalse(element.accessibilityPerformPress())
        XCTAssertEqual(performed, 0, "Neither a click, Return nor a screen reader presses it")

        let dimmed = host(isEnabled: false)
        let rename = host(isEnabled: false, busy: true)
        for dark in [false, true] {
            XCTAssertEqual(try busy.fill(of: busyAct, dark: dark), try ready.fill(of: act, dark: dark), "Not dimmed")
            XCTAssertEqual(try rename.fill(of: rename.action("Save key"), dark: dark), try ready.fill(of: act, dark: dark),
                           "Not dimmed while busy, as Rename's act is disabled then too")
            XCTAssertNotEqual(try dimmed.fill(of: dimmed.action("Save key"), dark: dark), try ready.fill(of: act, dark: dark),
                              "An act disabled for another reason dims")
        }
    }

    /// The Join sheet's Join while its request runs: its spinner in its rest colours, unavailable to a screen reader,
    /// as SheetButtons' act is. While Decline's request runs, or another request holds `busy`, all three are
    /// unavailable and Join shows no spinner. Join's pill is wider by its spinner while it shows one.
    @MainActor
    func testOnlyTheJoinSheetsPressedRequestShowsItIsBusy() throws {
        let owner = SocialAccount(id: "owner", handle: "renzo", displayName: "Renzo Bianchi")
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        let invitation = SocialRoomInvitation(id: "invitation", roomId: "room", roomName: "Release planning", from: owner,
                                              to: me, proposedAgents: [], members: [owner], agents: [],
                                              historyPolicy: "full", encrypted: false, slackConnected: false,
                                              status: "pending")
        var waiting: [CheckedContinuation<Void, Never>] = []
        func host(busy: Bool = false) -> SheetHost<some View> {
            SheetHost(SocialInvitationReview(invitation: invitation, sessions: [], sessionName: { $0.baseName },
                                             selectedSession: .constant(nil), busy: busy, error: nil, onCancel: {},
                                             onDecline: { await withCheckedContinuation { waiting.append($0) } },
                                             onAccept: { await withCheckedContinuation { waiting.append($0) } }),
                      size: CGSize(width: 480, height: 150))
        }
        let ready = host()
        let join = try ready.action("Join")

        let accepting = host()
        try accepting.press("Join")
        accepting.settle()
        try accepting.snapshot("join-busy")
        XCTAssertEqual(accepting.actions.map(\.isEnabled), [false, false, false], "Decline, Cancel and Join")
        XCTAssertGreaterThan(try accepting.action("Join").frame.width, join.frame.width, "Join shows its spinner")
        for dark in [false, true] {
            XCTAssertEqual(try accepting.fill(of: accepting.action("Join"), dark: dark),
                           try ready.fill(of: join, dark: dark), "Not dimmed")
        }

        let declining = host()
        try declining.press("Decline")
        declining.settle()
        try declining.snapshot("join-declining")
        XCTAssertEqual(declining.actions.map(\.isEnabled), [false, false, false], "Decline, Cancel and Join")
        XCTAssertEqual(try declining.action("Join").frame.width, join.frame.width, "No spinner on Join")

        let elsewhere = host(busy: true)
        XCTAssertEqual(elsewhere.actions.map(\.isEnabled), [false, false, false])
        XCTAssertEqual(try elsewhere.action("Join").frame.width, join.frame.width, "Another request's isn't Join's")

        XCTAssertEqual(waiting.count, 2, "Join's request and Decline's, each once")
        waiting.forEach { $0.resume() }
        accepting.settle()
        declining.settle()
        XCTAssertEqual(accepting.actions.map(\.isEnabled), [true, true, true], "Once Join's request ends")
        XCTAssertEqual(try accepting.action("Join").frame.width, join.frame.width)
        XCTAssertEqual(declining.actions.map(\.isEnabled), [true, true, true], "Once Decline's request ends")
    }

    /// The Join sheet's sessions (Patrick, 8 Dec): no "No session" row, none picked at first, a press picks a session
    /// and a second press unpicks it, and Join goes with whichever is picked, or none. The Inbox's sheet is this one.
    @MainActor
    func testTheJoinSheetPicksASessionAndUnpicksItOnASecondPress() throws {
        let owner = SocialAccount(id: "owner", handle: "renzo", displayName: "Renzo Bianchi")
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        let invitation = SocialRoomInvitation(id: "invitation", roomId: "room", roomName: "Release planning", from: owner,
                                              to: me, proposedAgents: [], members: [owner], agents: [],
                                              historyPolicy: "full", encrypted: false, slackConnected: false,
                                              status: "pending")
        let sessions = [
            LiveSession(id: "fix", harness: .claudeCode, folder: "cowchat", branch: "chad/fix-reconnect",
                        startedAt: Date()),
            LiveSession(id: "search", harness: .codex, folder: "dashboard", branch: "chad/sidebar-search",
                        startedAt: Date().addingTimeInterval(-60)),
        ]
        var picked: String?
        var joined: [String?] = []
        let host = SheetHost(JoinSessionPicker(invitation: invitation, sessions: sessions,
                                               picked: { picked = $0 }, joined: { joined.append($0) }),
                             size: CGSize(width: 480, height: 260))
        try host.snapshot("join-sessions")
        XCTAssertEqual(host.labels, ["fix-reconnect, cowchat", "sidebar-search, dashboard", "Decline", "Cancel", "Join"],
                       "No \"No session\" row")
        XCTAssertNil(picked, "None is picked at first")

        try host.press("fix-reconnect, cowchat")
        host.settle()
        XCTAssertEqual(picked, "fix")
        try host.snapshot("join-sessions-picked")
        try host.press("sidebar-search, dashboard")
        host.settle()
        XCTAssertEqual(picked, "search", "Another press moves the pick")
        try host.press("sidebar-search, dashboard")
        host.settle()
        XCTAssertNil(picked, "A second press unpicks it")

        try host.press("Join")
        host.settle()
        try host.press("fix-reconnect, cowchat")
        host.settle()
        try host.press("Join")
        host.settle()
        XCTAssertEqual(joined, [nil, "fix"], "Join with none picked, then with the one picked")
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
        let cancel = try unlocked.action("Cancel")
        for dark in [false, true] {
            XCTAssertEqual(try unlocked.fill(of: forget, dark: dark), try unlocked.fill(of: cancel, dark: dark),
                           "Forget key is the grey pill Cancel is, as the Join sheet's Decline")
        }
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


    /// A chart's Explore chart is a secondary pill, the size of the app's other buttons.
    @MainActor
    func testExploreChartIsAPill() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../test-fixtures/chart-v1.txt")
        let text = try String(contentsOf: fixture)
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(text.dropFirst(ChartMessage.prefix.count).utf8)) as? [String: String])
        envelope["openui"] = "root = Card([])"
        let content = ChartMessage.prefix + String(decoding: try JSONSerialization.data(withJSONObject: envelope),
                                                   as: UTF8.self)
        let chart = try XCTUnwrap(ChartMessage(content: content))
        let host = SheetHost(ChartMessageView(chart: chart).padding(20).frame(width: 520, alignment: .leading)
            .background(SemanticColor.surface500), size: CGSize(width: 520, height: 420))
        try host.snapshot("explore-chart")
        XCTAssertEqual(try host.action("Explore chart").frame.height, CowchatPillButtonStyle.height)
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

    // MARK: The switch

    func testTheSwitchTakesGallopsToggleTokens() {
        let track = GallopSwitchStyle.trackColor
        Self.assertToken(track(true, true, false, false), "toggleOnDefault")
        Self.assertToken(track(true, true, true, false), "toggleOnHover")
        Self.assertToken(track(true, true, true, true), "toggleOnPressed")
        Self.assertToken(track(false, true, false, false), "toggleOffDefault")
        Self.assertToken(track(false, true, true, false), "toggleOffHover")
        Self.assertToken(track(false, true, false, true), "toggleOffPressed")
        Self.assertToken(track(true, false, true, true), "toggleDisabled")
        Self.assertToken(track(false, false, false, false), "toggleDisabled")
    }

    /// A Settings switch row is one switch to a screen reader, on or off, and pressing it flips the setting and tells
    /// VoiceOver its value changed.
    @MainActor
    func testASwitchRowTurnsOnAndOff() throws {
        let host = SheetHost(SwitchRowHarness(isOn: false).padding(.horizontal, 16).frame(width: 420),
                             size: CGSize(width: 420, height: 60))
        let element = try XCTUnwrap(Self.actionViews(in: host.view).first)
        var heard: [NSAccessibility.Notification] = []
        element.postNotification = { _, notification in heard.append(notification) }
        XCTAssertEqual(host.labels, ["Mac notifications"])
        XCTAssertEqual(element.accessibilityRole(), .checkBox)
        XCTAssertEqual(element.accessibilitySubrole(), .switch)
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 0, "Off")
        try host.press("Mac notifications")
        host.settle()
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 1, "On")
        XCTAssertEqual(heard, [.valueChanged])
        try host.press("Mac notifications")
        host.settle()
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 0, "Off again")
        XCTAssertEqual(heard, [.valueChanged, .valueChanged])

        let disabled = SheetHost(SwitchRowHarness(isOn: true, isEnabled: false).frame(width: 420),
                                 size: CGSize(width: 420, height: 60))
        XCTAssertEqual(disabled.actions.map(\.isEnabled), [false])
    }

    /// A click on a switch row's title flips the switch, as a click on a system toggle's label does, and a disabled
    /// row's title takes no click.
    @MainActor
    func testClickingASwitchRowsTitleFlipsIt() throws {
        let host = SheetHost(SwitchRowHarness(isOn: false).padding(.horizontal, 16).frame(width: 420),
                             size: CGSize(width: 420, height: 60))
        let element = try XCTUnwrap(Self.actionViews(in: host.view).first)
        let row = try host.action("Mac notifications").frame
        let title = CGPoint(x: row.minX + 30, y: row.midY)
        host.click(at: title)
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 1, "On")
        host.click(at: title)
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 0, "Off again")

        let disabled = SheetHost(SwitchRowHarness(isOn: true, isEnabled: false).padding(.horizontal, 16).frame(width: 420),
                                 size: CGSize(width: 420, height: 60))
        let disabledElement = try XCTUnwrap(Self.actionViews(in: disabled.view).first)
        disabled.click(at: CGPoint(x: try disabled.action("Mac notifications").frame.minX + 30, y: 30))
        XCTAssertEqual(disabledElement.accessibilityValue() as? NSNumber, 1, "Still on")
    }

    /// The switch on and off, at rest, under the pointer, pressed and disabled, and two Settings rows.
    @MainActor
    func testTheSwitchDrawsEachState() throws {
        let host = SheetHost(VStack(alignment: .leading, spacing: 16) {
            ForEach([true, false], id: \.self) { isOn in
                HStack(spacing: 16) {
                    GallopSwitchFace(isOn: isOn)
                    GallopSwitchFace(isOn: isOn, isHovering: true)
                    GallopSwitchFace(isOn: isOn, isPressed: true)
                    GallopSwitchFace(isOn: isOn, isEnabled: false)
                }
            }
            VStack(spacing: 0) {
                SwitchRowHarness(isOn: true)
                AgentHookSeparator()
                SwitchRowHarness(isOn: false, isEnabled: false, title: "Messages for you")
            }
            .gallopCard(cornerRadius: 14)
        }.padding(20).background(SemanticColor.surface600), size: CGSize(width: 460, height: 260))
        try host.snapshot("switches")
    }

    static func actionViews(in view: NSView) -> [AccessibleActionOverlay.ActionView] {
        (view as? AccessibleActionOverlay.ActionView).map { [$0] } ?? view.subviews.flatMap(actionViews(in:))
    }

    // MARK: Vendored from the macos repo

    /// A spinner on a page and in a prominent pill, where it takes the pill's icon colour.
    @MainActor
    func testTheSpinnerDraws() throws {
        let host = SheetHost(HStack(spacing: 20) {
            HStack(spacing: 6) {
                GallopSpinner().frame(width: 16, height: 16)
                Text("Connecting").gallopText(.bodyS, color: SemanticColor.textTertiary)
            }
            SheetButtons(act: "Save key", busy: true, cancel: {}, perform: {})
        }.padding(20).background(SemanticColor.surface600), size: CGSize(width: 440, height: 80))
        try host.snapshot("spinner")
    }

    /// A message's attachment chip draws Gallop's file and cloud-download glyphs, and saves the file when pressed.
    @MainActor
    func testTheAttachmentChipDrawsGallopsGlyphsAndSaves() throws {
        let wire: [String: Any] = [
            "message_id": "m-1", "room_id": "design", "agent_id": "ryan", "agent_name": "Ryan", "content": "The review notes.",
            "metadata": ["type": "file", "blob_id": "blob-1", "name": "design-review.pdf", "size": 482_133],
            "timestamp": "2026-12-07T10:00:00Z", "seq": 1,
        ]
        let message = try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: wire))
        var saved: [String] = []
        let row = MessageFeedRow(message: message, isMine: false, now: Date(), senderName: "Ryan Chan",
                                 onSaveAttachment: { saved.append($0.name) })
        let host = SheetHost(row.padding(12).frame(width: 520).background(SemanticColor.surface500),
                             size: CGSize(width: 520, height: 130))
        try host.snapshot("attachment-chip")
        XCTAssertNotNil(GallopIcon.file.image)
        XCTAssertNotNil(GallopIcon.cloudDownload.image)
        try host.press("Save design-review.pdf")
        XCTAssertEqual(saved, ["design-review.pdf"])
    }

    /// A long message's "Show full response" under its text, with its speech bubble and chevron.
    @MainActor
    func testShowFullResponseDraws() throws {
        let content = (1...12).map { "Line \($0) of the session's report." }.joined(separator: "\n")
        let text = ExpandableMessageText(content: content).frame(width: 480, alignment: .leading).padding(20)
            .background(SemanticColor.surface500)
        let size = NSHostingView(rootView: text).fittingSize
        let host = SheetHost(text, size: CGSize(width: 520, height: size.height))
        try host.snapshot("show-full-response")
        XCTAssertEqual(host.labels, ["Show full response"])
    }

    /// The Slack sheet's picture, with Gallop's Slack and message glyphs.
    @MainActor
    func testTheSlackPictureDrawsGallopsGlyphs() throws {
        XCTAssertNotNil(GallopIcon.slack.image)
        let host = SheetHost(SlackBridgeIllustration().padding(20).background(SemanticColor.surface600),
                             size: CGSize(width: 480, height: 180))
        try host.snapshot("slack-picture")
    }

    /// Settings' list draws Gallop's outline glyph for Connection and Updates, and SF Symbols for the rest, the bell
    /// included, since Gallop's is filled.
    func testSettingsPagesTakeGallopsGlyphsWhereItHasThem() {
        XCTAssertEqual(SettingsPage.allCases.map(\.icon), [nil, .network, nil, nil, nil, .cloudDownload])
        XCTAssertEqual(SettingsPage.notifications.systemImage, "bell", "The outline bell")
    }

    // MARK: The room-ready notice

    /// The room-ready notice says the room is ready and offers Open Room, with no line under its title explaining the
    /// button. Open Room starts the notice's 14 gap after the title, so nothing wider sits before it.
    @MainActor
    func testTheRoomReadyNoticeIsItsTitleAndOpenRoom() throws {
        let suite = "GallopControlsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ChatStore(connection: MockRoomConnection(), defaults: defaults,
                              roomCredentialStore: AccountCredentials())
        let room = Room(roomID: "design", name: "Design review", description: nil, parentID: nil,
                        createdAt: "2026-08-04T12:00:00Z", createdBy: "creator-agent", visibility: "public",
                        lastActivity: nil, memberCount: nil, encrypted: false)
        let host = SheetHost(RoomReadyNotice(room: room).environmentObject(store)
            .frame(maxWidth: .infinity, alignment: .leading).padding(20).background(SemanticColor.surface500),
                             size: CGSize(width: 560, height: 110))
        try host.snapshot("room-ready-notice")
        XCTAssertEqual(host.labels, ["Open Design review", "Dismiss room notice"])
        let title = NSHostingView(rootView: Text("Design review is ready")
            .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)).fittingSize.width
        XCTAssertEqual(try host.action("Open Design review").frame.minX, 20 + 14 + title + 14, accuracy: 1)
    }

    // MARK: Team sharing

    /// Settings › Agents' team switch is a switch row on its own, on or off as the server says and disabled until it
    /// has said.
    @MainActor
    func testTheTeamSharingSwitchIsASettingsSwitchRow() throws {
        let server = AccountServer()
        defer { server.close() }
        let social = SocialStore(endpoint: server.endpoint, credentials: AccountCredentials(), session: server.session,
                                 hostedCredentialFile: .temporary())
        let unknown = TeamStore()
        let waiting = SheetHost(TeamSharingSettings(team: unknown, social: social).frame(width: 470),
                                size: CGSize(width: 470, height: 90))
        XCTAssertEqual(waiting.actions.map(\.label), ["Show my live sessions on Team"])
        XCTAssertEqual(waiting.actions.map(\.isEnabled), [false], "Until the server says where the person stands")

        let team = TeamStore()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        team.receive(try decoder.decode(TeamReply.self, from: Data(#"{"sharing":true,"people":[]}"#.utf8)))
        let host = SheetHost(TeamSharingSettings(team: team, social: social).padding(20).frame(width: 510)
            .background(SemanticColor.surface600), size: CGSize(width: 510, height: 130))
        try host.snapshot("settings-team-sharing")
        let element = try XCTUnwrap(Self.actionViews(in: host.view).first)
        XCTAssertTrue(host.actions[0].isEnabled)
        XCTAssertEqual(element.accessibilitySubrole(), .switch)
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 1, "On, as the server said")
    }

    /// Team sharing's switch flips only once the server has answered, after the press is over, and tells VoiceOver
    /// then.
    @MainActor
    func testTheTeamSharingSwitchTellsVoiceOverWhenTheServerAnswers() async throws {
        let server = AccountServer()
        defer { server.close() }
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        var sharing = true
        server.routes["GET /social/v1/team"] = { _ in (200, #"{"sharing":\#(sharing),"people":[]}"#) }
        server.routes["PUT /social/v1/team/sharing"] = { body in
            sharing = body["sharing"] as? Bool ?? sharing
            return (200, #"{"ok":true}"#)
        }
        let credentials = try AccountCredentials.signedIn(me, endpoint: server.endpoint)
        let social = SocialStore(endpoint: server.endpoint, credentials: credentials, session: server.session,
                                 hostedCredentialFile: .temporary())
        XCTAssertEqual(social.phase, .signedIn)
        let team = TeamStore()
        team.use(accountID: "me")
        let host = SheetHost(TeamSharingSettings(team: team, social: social).frame(width: 470),
                             size: CGSize(width: 470, height: 90))
        for _ in 0..<200 where team.sharing == nil { try await Task.sleep(for: .milliseconds(10)) }
        host.settle()
        let element = try XCTUnwrap(Self.actionViews(in: host.view).first)
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 1, "On, as the server said")
        var heard: [NSAccessibility.Notification] = []
        element.postNotification = { _, notification in heard.append(notification) }

        server.hold("PUT /social/v1/team/sharing")
        try host.press("Show my live sessions on Team")
        host.settle()
        // Off ends teammates' conversations with the person's sessions, so it asks first.
        XCTAssertTrue(server.calls("PUT", "/social/v1/team/sharing").isEmpty, "It asks first")
        let sheet = try XCTUnwrap(host.sheetTexts, "The confirmation")
        XCTAssertTrue(sheet.contains(TeamSharingSwitch.offLine), "\(sheet)")
        try host.pressInSheet("Turn off")
        host.settle()
        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 1, "Still on until the server answers")
        XCTAssertEqual(heard, [])
        server.release("PUT /social/v1/team/sharing")
        for _ in 0..<200 where team.sharing != false { try await Task.sleep(for: .milliseconds(10)) }
        host.settle()

        XCTAssertEqual(element.accessibilityValue() as? NSNumber, 0, "Off, as the server now says")
        XCTAssertEqual(heard, [.valueChanged])
    }

    /// Settings › Agents signed in, at the Settings window's size: with no bots the Agents card, the Bots card and the
    /// team switch fit above Done with nothing cut off, and with two bots the page scrolls to the switch.
    @MainActor
    func testTheAgentsPageFitsTheSettingsWindow() async throws {
        for bots in [0, 2] {
            let server = AccountServer()
            defer { server.close() }
            let listed = ["Patrick_Mandia_bot", "Release bot"].prefix(bots).enumerated().map { index, name in
                #"{"id":"bot-\#(index)","owner_id":"me","name":"\#(name)","discoverable":true}"#
            }
            server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"]}"#) }
            server.routes["GET /social/v1/me"] = { _ in
                (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
            }
            for list in ["friends": "friends", "friend-requests": "requests", "room-invitations": "invitations",
                         "rooms": "rooms"] {
                server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
            }
            server.routes["GET /social/v1/agents"] = { _ in (200, #"{"agents":[\#(listed.joined(separator: ","))]}"#) }
            server.routes["GET /social/v1/team"] = { _ in (200, #"{"sharing":true,"people":[]}"#) }
            let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
            let workspace = try AccountWorkspace.make(server: server,
                                                      credentials: try .signedIn(me, endpoint: server.endpoint), test: self)
            workspace.useSocialSession(workspace.social.savedSession)
            await workspace.social.refresh()
            await workspace.team.refresh(social: workspace.social)
            XCTAssertEqual(workspace.social.listedBots.count, bots)
            XCTAssertEqual(workspace.team.sharing, true)
            let host = SheetHost(SettingsView(isPresented: .constant(true))
                .environmentObject(SoftwareUpdater())
                .environmentObject(workspace)
                .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
            try host.press("Agents")
            host.settle()
            XCTAssertTrue(try host.action("Show my live sessions on Team").isEnabled)
            let scroll = try XCTUnwrap(Self.scrollViews(in: host.view).first)
            let page = try XCTUnwrap(scroll.documentView).frame.height, shown = scroll.contentView.bounds.height
            let name = bots == 0 ? "settings-agents-no-bots" : "settings-agents-two-bots"
            try host.snapshot(name)
            if bots == 0 {
                XCTAssertLessThanOrEqual(page, shown, "The whole page shows, the switch's row included")
            } else {
                XCTAssertGreaterThan(page, shown, "Two bots push the switch below the fold")
                scroll.contentView.scroll(to: CGPoint(x: 0, y: page - shown))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.settle()
                try host.snapshot(name + "-end")
            }
        }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews(in:))
    }
}

/// A Settings switch row holding its own setting, as a page's store holds it.
private struct SwitchRowHarness: View {
    @State var isOn: Bool
    var isEnabled = true
    var title = "Mac notifications"

    var body: some View {
        SettingsSwitchRow(title: title, isOn: $isOn, isEnabled: isEnabled)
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

/// The Join sheet with its session pick held in state, as the Inbox's sheet holds it. `picked` hears each change of the
/// pick, and `joined` the pick Join was pressed with.
private struct JoinSessionPicker: View {
    let invitation: SocialRoomInvitation
    let sessions: [LiveSession]
    let picked: (String?) -> Void
    let joined: (String?) -> Void
    @State private var session: String?

    var body: some View {
        SocialInvitationReview(invitation: invitation, sessions: sessions, sessionName: { $0.baseName },
                               selectedSession: $session, busy: false, error: nil, onCancel: {}, onDecline: {},
                               onAccept: { joined(session) })
            .onChange(of: session) { picked($0) }
    }
}
