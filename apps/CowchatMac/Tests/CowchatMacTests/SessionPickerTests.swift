import AppKit
import SwiftUI
import XCTest
@testable import CowchatKit
@testable import CowchatMac

final class SessionPickerTests: XCTestCase {
    private func session(_ id: String, folder: String = "cowchat", branch: String = "chad/main") -> LiveSession {
        LiveSession(id: id, harness: .codex, folder: folder, branch: branch, startedAt: .distantPast)
    }

    func testFilterMatchesNamesFoldersAndBranchesWithoutChangingHiddenPicks() {
        let sessions = [session("a", folder: "Billing", branch: "chad/cards"),
                        session("b", branch: "billing/invoices"), session("c"), session("d")]
        let names = ["a": "cards", "b": "invoices", "c": "billing", "d": "search"]
        var pick = SessionSelection()
        XCTAssertTrue(pick.canSubmit(joining: true, busy: false))
        XCTAssertFalse(pick.canSubmit(joining: false, busy: false))
        pick.toggle("d", name: "search")
        XCTAssertEqual(pick.countLabel, "1 selected")
        XCTAssertNil(pick.hiddenLabel(in: pick.rows(sessions, names: names)))
        pick.query = " billing "
        let rows = pick.rows(sessions, names: names)
        XCTAssertEqual(rows.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(rows.map(\.detail), ["Billing", "billing/invoices", nil])
        pick.selectAll(rows)
        XCTAssertEqual(pick.ids, ["a", "b", "c", "d"])
        XCTAssertEqual(pick.countLabel, "4 selected")
        XCTAssertEqual(pick.hiddenLabel(in: rows), "1 not shown")
        pick.query = "no results"
        XCTAssertTrue(pick.rows(sessions, names: names).isEmpty)
        XCTAssertEqual(pick.hiddenLabel(in: []), "4 not shown")
        pick.query = "  "
        XCTAssertEqual(pick.countLabel, "4 selected")
        XCTAssertNil(pick.hiddenLabel(in: pick.rows(sessions, names: names)))
        pick.clear()
        XCTAssertTrue(pick.ids.isEmpty)
    }

    func testSelectAllKeepsHiddenNamesAndShowsOnlyOneMatchingField() {
        let sessions = (1...6).map { session("s\($0)", folder: "billing", branch: "billing/task-\($0)") }
        var pick = SessionSelection()
        pick.toggle("hidden", name: "mail-drafts")
        pick.query = "billing"
        let rows = pick.rows(sessions, names: [:])
        XCTAssertEqual(rows.map(\.detail), Array(repeating: "billing", count: 6))
        pick.selectAll(rows)
        XCTAssertEqual(pick.countLabel, "7 selected")
        XCTAssertEqual(pick.hiddenLabel(in: rows), "1 not shown")
        pick.beginRequest()
        pick.reconcile(live: Set(rows.map(\.id)))
        XCTAssertEqual(pick.endedMessage, "mail-drafts ended.")
        XCTAssertEqual(pick.countLabel, "6 selected")
        XCTAssertNil(pick.hiddenLabel(in: rows))
        pick.beginRequest()
        pick.reconcile(live: Set(rows.dropFirst().map(\.id)))
        XCTAssertEqual(pick.endedMessage, "task-1 ended.")
    }

    func testDuplicateNamesRemainDistinctAndRepeatedIDsDoNotCreateTwoTicks() {
        let sessions = [session("a", folder: "one"), session("b", folder: "two"), session("c", folder: "two")]
        var pick = SessionSelection()
        let rows = pick.rows(sessions + [sessions[0]], names: ["a": "sync", "b": "sync", "c": "sync"])
        XCTAssertEqual(rows.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(Set(rows.map(\.detail)).count, 3)
        pick.toggle("b", name: "sync")
        XCTAssertEqual(pick.ids, ["b"])
    }

    func testLimitCountsHiddenPicksAndLeavesSelectedRowsEnabled() {
        var pick = SessionSelection()
        let live = (0..<105).map { session("id-\($0)", branch: "chad/branch-\($0)") }
        pick.toggle("id-104", name: "branch-104")
        pick.selectAll(pick.rows(live, names: [:]))
        XCTAssertEqual(pick.ids.count, 100)
        XCTAssertTrue(pick.ids.contains("id-104"))
        XCTAssertTrue(pick.canToggle("id-98"))
        XCTAssertFalse(pick.canToggle("id-99"))
        pick.toggle("id-99", name: "branch-99")
        XCTAssertFalse(pick.ids.contains("id-99"))
        pick.toggle("id-98", name: "branch-98")
        pick.toggle("id-99", name: "branch-99")
        XCTAssertTrue(pick.ids.contains("id-99"))
        XCTAssertFalse(pick.canSubmit(joining: false, busy: true))
        XCTAssertFalse(pick.canSubmit(joining: true, busy: true))
    }

    func testEndedPicksAreCountedOnceAndLosingTheLastRequiresAnExplicitChoice() {
        var pick = SessionSelection()
        for id in ["one", "two", "added"] { pick.toggle(id, name: "session-\(id)") }
        pick.reconcile(live: ["two"], admitted: ["added"])
        pick.reconcile(live: ["two"])
        XCTAssertEqual(pick.ids, ["two"])
        XCTAssertEqual(pick.endedMessage, "session-one ended.")
        XCTAssertTrue(pick.canSubmit(joining: false, busy: false))
        pick.reconcile(live: [])
        XCTAssertEqual(pick.endedMessage, "2 sessions ended.")
        XCTAssertFalse(pick.canSubmit(joining: true, busy: false))
        pick.clear()
        XCTAssertNil(pick.endedMessage)
        XCTAssertTrue(pick.canSubmit(joining: true, busy: false))
    }

    @MainActor
    func testHiddenCountKeepsBothButtonsAtTheirFullWidthInPeople() throws {
        let model = PickerModel()
        let host = SheetHost(PickerHarness(model: model, session: session("visible", folder: "billing"), name: "cards"),
                             size: CGSize(width: RoomPeoplePanel.width - 24, height: 300))
        let selectAll = try host.action("Select all").frame
        let clear = try host.action("Clear").frame
        for index in 0..<SessionSelection.limit {
            model.selection.toggle("hidden-\(index)", name: "mail-\(index)")
        }
        model.selection.query = "billing"
        host.settle()
        XCTAssertEqual(try host.action("Select all").frame.width, selectAll.width, accuracy: 1)
        XCTAssertEqual(try host.action("Clear").frame.width, clear.width, accuracy: 1)
        XCTAssertEqual(try host.action("Clear").frame.maxX, host.view.bounds.width, accuracy: 1)
        XCTAssertLessThan(try host.action("cards, billing").frame.maxY, try host.action("Clear").frame.minY)
    }

    @MainActor
    func testSearchUsesItsOwnPromptAndTypingAndClearingStillFilterTheRows() throws {
        let model = PickerModel()
        let host = SheetHost(PickerHarness(model: model, session: session("visible"), name: "cards")
            .environment(\.colorScheme, .dark), size: CGSize(width: 276, height: 300))
        func textField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField { return field }
            return view.subviews.lazy.compactMap { textField(in: $0) }.first
        }
        let field = try XCTUnwrap(textField(in: host.view))
        XCTAssertTrue(field.placeholderString?.isEmpty ?? true)
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(host.window.fieldEditor(false, for: field) as? NSTextView)
        editor.insertText("missing", replacementRange: editor.selectedRange())
        host.settle()
        XCTAssertFalse(host.labels.contains("cards"))
        try host.press("Clear search")
        host.settle()
        XCTAssertEqual(model.selection.query, "")
        XCTAssertTrue(host.labels.contains("cards"))
    }

    @MainActor
    func testRowsTakeSpaceAndExposeTheWholeNameAndBothValuesWithoutTakingReturn() throws {
        let name = "a-session-with-a-name-longer-than-the-width-of-the-people-panel"
        let model = PickerModel()
        let host = SheetHost(PickerHarness(model: model, session: session("s"), name: name),
                             size: CGSize(width: 276, height: 300))
        func find(in view: NSView) -> AccessibleActionOverlay.ActionView? {
            if let row = view as? AccessibleActionOverlay.ActionView, row.label == name { return row }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let row = try XCTUnwrap(find(in: host.view))
        XCTAssertTrue(row.acceptsFirstResponder)
        XCTAssertTrue(host.window.makeFirstResponder(row))
        XCTAssertEqual(row.accessibilityValue() as? String, "Not selected")
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: host.window.windowNumber, context: nil, characters: " ",
                                                   charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        host.window.firstResponder?.keyDown(with: space)
        host.settle()
        XCTAssertEqual(model.selection.ids, ["s"])
        XCTAssertEqual(row.accessibilityValue() as? String, "Selected")
        XCTAssertEqual(try host.action(name).frame.height, 44, accuracy: 1)
        XCTAssertFalse(host.pressReturn())
        model.selection.query = "missing"
        host.settle()
        XCTAssertFalse(host.labels.contains(name))
        XCTAssertFalse(try host.action("Select all").isEnabled)
        XCTAssertTrue(try host.action("Clear").isEnabled)
        try host.press("Clear")
        XCTAssertTrue(model.selection.ids.isEmpty)
    }

    @MainActor
    func testBothAdmissionRoutesSortUniqueIDsAndRejectMoreThan100BeforeSending() async throws {
        let server = AccountServer()
        defer { server.close() }
        let api = try SocialAPI(endpoint: server.endpoint, key: "csoc_test", session: server.session)
        let add = "/social/v1/rooms/r/agents"
        let join = "/social/v1/room-invitations/i/accept"
        server.routes["POST " + add] = { _ in (200, #"{"ok":true}"#) }
        server.routes["POST " + join] = { _ in (200, #"{"room_id":"r"}"#) }
        for invitation in [nil, "i"] {
            try await api.admit(Set(["b", "a", "b"]), to: "r", invitationID: invitation)
            do {
                try await api.admit(Set((0...100).map(String.init)), to: "r", invitationID: invitation)
                XCTFail("101 picks should not be sent")
            } catch CowchatConnectionError.invalidResponse {}
        }
        XCTAssertEqual(server.calls.map(\.path), [add, join])
        for call in server.calls {
            XCTAssertEqual(call.key, "csoc_test")
            XCTAssertEqual(call.body as? [String: [String]], ["agent_ids": ["a", "b"]])
        }
        server.routes["POST " + add] = { _ in (200, #"{"ok":false}"#) }
        do {
            try await api.admit(["a"], to: "r")
            XCTFail("An unconfirmed batch cannot be shown as admitted")
        } catch CowchatConnectionError.invalidResponse {}
    }
}

private final class PickerModel: ObservableObject {
    @Published var selection = SessionSelection()
}

private struct PickerHarness: View {
    @ObservedObject var model: PickerModel
    let session: LiveSession
    let name: String

    var body: some View {
        SessionPicker(sessions: [session], names: [session.id: name], selection: $model.selection, busy: false)
    }
}
