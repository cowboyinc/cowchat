import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The starting sheets' rules that need no server (navigation note, section 7, and the add-new-company note): New
/// room's kinds and name check, and the people list's order, height and more row.
final class StartingSheetsTests: XCTestCase {
    func testNewRoomListsTheKindsTheConnectionsAllow() {
        XCTAssertEqual(NewRoomKind.offered(signedIn: true, hasAPIKey: true), [.account, .thisMac, .apiKey])
        XCTAssertEqual(NewRoomKind.offered(signedIn: false, hasAPIKey: true), [.thisMac, .apiKey])
        XCTAssertEqual(NewRoomKind.offered(signedIn: true, hasAPIKey: false), [.account, .thisMac])
        XCTAssertEqual(NewRoomKind.offered(signedIn: false, hasAPIKey: false), [.thisMac])
        XCTAssertEqual(NewRoomKind.starting(signedIn: true), .account)
        XCTAssertEqual(NewRoomKind.starting(signedIn: false), .thisMac)
        for kind in NewRoomKind.allCases { XCTAssertEqual(NewRoomKind(server: kind.server), kind) }
    }

    func testNewRoomChecksTheName() {
        XCTAssertNil(NewRoomKind.nameProblem("booking-copy"))
        XCTAssertNil(NewRoomKind.nameProblem(""), "An empty name only keeps Create disabled")
        XCTAssertEqual(NewRoomKind.nameProblem(String(repeating: "a", count: 101)),
                       "Room names can contain at most 100 characters.")
        XCTAssertEqual(NewRoomKind.nameProblem("a\u{7}b"), "Room names cannot contain control characters.")
    }

    private let people = ["chad", "adrian", "logan", "martin", "nico", "theo"].map {
        SocialAccount(id: $0, handle: $0.capitalized, displayName: $0.capitalized)
    }

    func testThePeopleListPutsThePickedFirstAndKeepsThemThroughASearch() {
        let ids = { (rows: [SocialAccount]) in rows.map(\.id) }
        XCTAssertEqual(ids(PeopleList.rows(people, picked: [], query: "")), people.map(\.id))
        XCTAssertEqual(ids(PeopleList.rows(people, picked: ["nico", "chad"], query: "")),
                       ["nico", "chad", "adrian", "logan", "martin", "theo"], "Picked first, in the order picked")
        XCTAssertEqual(ids(PeopleList.rows(people, picked: ["nico"], query: "lo")), ["nico", "logan"],
                       "A picked row stays though it does not match")
        XCTAssertEqual(ids(PeopleList.rows(people, picked: [], query: "@Mar")), ["martin"], "A handle, with its @")
    }

    func testThePeopleListIsAsTallAsFiveRowsAndTheMoreRow() {
        XCTAssertEqual(PeopleList.height(count: 0), 44, "The empty line")
        XCTAssertEqual(PeopleList.height(count: 2), 2 * 44 + 8)
        XCTAssertEqual(PeopleList.height(count: 5), 5 * 44 + 4 * 8)
        XCTAssertEqual(PeopleList.height(count: 6), 284, "Five rows and the more row")
        XCTAssertEqual(PeopleList.moreTitle(hidden: 1, showsAll: false, noun: ("friend", "friends")), "Show 1 more")
        XCTAssertEqual(PeopleList.moreTitle(hidden: 2, showsAll: true, noun: ("friend", "friends")), "Hide 2 friends")
        XCTAssertEqual(PeopleList.moreTitle(hidden: 1, showsAll: true, noun: ("person", "people")), "Hide 1 person")
    }

    /// New room's suggestions match by name and handle, leave out the people picked, keep the server's order and stop
    /// at three (navigation round 2, section 6.2).
    func testNewRoomSuggestsUpToThreeUnpickedMatchesInTheServersOrder() {
        let ids = { (rows: [SocialAccount]) in rows.map(\.id) }
        XCTAssertEqual(ids(PeopleList.suggestions(people, picked: [], query: "")), [], "Nothing typed suggests no one")
        XCTAssertEqual(ids(PeopleList.suggestions(people, picked: [], query: "n")), ["adrian", "logan", "martin"],
                       "Three, in the server's order, with Nico left until more is typed")
        XCTAssertEqual(ids(PeopleList.suggestions(people, picked: ["adrian", "logan"], query: "n")), ["martin", "nico"])
        XCTAssertEqual(ids(PeopleList.suggestions(people, picked: [], query: "@The")), ["theo"], "A handle, with its @")
        XCTAssertEqual(ids(PeopleList.suggestions(people, picked: [], query: "zz")), [])
    }

    /// Picking puts the friend first, once, and Remove takes them out. Return picks the first suggestion, and with
    /// nothing typed it submits the sheet.
    func testNewRoomPicksNewestFirstAndReturnPicksTheFirstSuggestion() {
        XCTAssertEqual(PeopleList.picking("chad", into: []), ["chad"])
        XCTAssertEqual(PeopleList.picking("theo", into: ["chad"]), ["theo", "chad"], "The newest pick first")
        XCTAssertEqual(PeopleList.picking("chad", into: ["theo", "chad"]), ["chad", "theo"], "A person is picked once")
        XCTAssertEqual(PeopleList.removing("theo", from: ["theo", "chad"]), ["chad"])

        XCTAssertEqual(PeopleList.submit(people, picked: ["adrian"], query: "n"), .pick("logan"))
        XCTAssertEqual(PeopleList.submit(people, picked: [], query: "  "), .submitEmpty)
        XCTAssertEqual(PeopleList.submit(people, picked: [], query: "zz"), .nothing)
    }

    /// New room's people area is as tall as what it shows, one to three rows (Mac redesign plan, D8).
    func testNewRoomsPeopleAreaIsAsTallAsWhatItShows() {
        XCTAssertEqual(PickedPeople.rowsShown(people, picked: [], query: ""), 1, "No one added")
        XCTAssertEqual(PickedPeople.rowsShown(people, picked: ["chad", "nico"], query: ""), 2)
        XCTAssertEqual(PickedPeople.rowsShown(people, picked: [], query: "n"), 3, "Three suggestions")
        XCTAssertEqual(PickedPeople.rowsShown(people, picked: [], query: "zz"), 1, "No friends found")
        XCTAssertEqual(PickedPeople.rowsShown([], picked: [], query: ""), 1, "The line when there are no friends")
        XCTAssertEqual(PickedPeople.areaHeight(rows: 1), 44)
        XCTAssertEqual(PickedPeople.areaHeight(rows: 2), 2 * 44 + 8)
        XCTAssertEqual(PickedPeople.areaHeight(rows: 3), 148)
        XCTAssertEqual(PickedPeople.areaHeight(rows: 5), 148, "More picks scroll")
    }

    // MARK: One close pattern (Mac redesign plan, D1)

    /// Settings ends in Done, a 36 pill at its bottom right, where the 0.9.15 Close pill sat at the top.
    @MainActor
    func testSettingsEndsInDoneAtTheBottomRight() throws {
        let server = AccountServer()
        defer { server.close() }
        let workspace = try AccountWorkspace.make(server: server, credentials: AccountCredentials(), test: self)
        var isPresented = true
        let host = SheetHost(SettingsView(isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }))
            .environmentObject(SoftwareUpdater())
            .environmentObject(workspace)
            .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
        XCTAssertFalse(host.labels.contains("Close settings"))
        let done = try host.action("Done")
        XCTAssertEqual(done.frame.height, CowchatPillButtonStyle.height)
        XCTAssertEqual(done.frame.maxX, 780 - 28, accuracy: 1, "At the right, inside the page's 28")
        XCTAssertEqual(done.frame.minY, 28, accuracy: 1, "At the bottom")
        try host.press("Done")
        XCTAssertFalse(isPresented)
    }

    /// The bot key sheet ends in the same Done at its bottom right, after Copy command and Copy key.
    @MainActor
    func testTheBotKeySheetEndsInDoneAtTheBottomRight() throws {
        let issued = SocialCreatedAgent(agent: SocialAgent(id: "bot", ownerId: "me", name: "Release bot", discoverable: true),
                                        apiKey: "csoc_fixture")
        var done = false
        let host = SheetHost(BotCredentialSheet(issued: issued, endpoint: URL(string: "wss://chat.example/ws")!) {
            done = true
        }, size: CGSize(width: 480, height: 400))
        XCTAssertEqual(host.labels, ["Copy command", "Copy key", "Done"])
        let button = try host.action("Done")
        XCTAssertEqual(button.frame.height, CowchatPillButtonStyle.height)
        XCTAssertEqual(button.frame.maxX, 480 - 26, accuracy: 1)
        XCTAssertTrue(host.actions.allSatisfy { $0.frame.maxX <= button.frame.maxX })
        try host.press("Done")
        XCTAssertTrue(done)
    }

    // MARK: Invites (Mac redesign plan, D3)

    private func invite(_ id: String, singleUse: Bool = true, mine: Bool = true, revoked: Bool = false,
                        minutesAgo: Double = 5) -> RoomInvite {
        RoomInvite(inviteID: id, roomID: "room", singleUse: singleUse, redeemedCount: 0, revoked: revoked,
                   createdAt: RFC3339.string(Date().addingTimeInterval(-minutesAgo * 60)), mine: mine)
    }

    func testInvitesListsTheActiveOnesWithTheirKindAndAge() {
        let list = InviteList(invites: [invite("a"), invite("b", singleUse: false, mine: false, minutesAgo: 180),
                                        invite("spent", revoked: true)], ownsRoom: false)
        XCTAssertEqual(list.active.map(\.id), ["a", "b"], "A revoked or spent invite leaves the list")
        XCTAssertEqual(list.active.map(InviteList.kind(of:)), ["Single-use", "Open"])
        XCTAssertEqual(list.active.map { InviteList.age(of: $0) }, ["5m", "3h"])
        XCTAssertEqual(list.active.map(list.canRemove), [true, false], "Without the room, only your own")
        let owner = InviteList(invites: list.invites, ownsRoom: true)
        XCTAssertEqual(owner.active.map(owner.canRemove), [true, true], "The owner removes another key's invite")
        XCTAssertEqual(list.height, 2 * 44 + 8)
        XCTAssertEqual(InviteList(invites: [], ownsRoom: true).height, 44, "The one line")
        XCTAssertEqual(InviteList(invites: (0..<8).map { invite("\($0)") }, ownsRoom: true).height, 5 * 44 + 4 * 8)
    }

    /// The account server's invites carry SQLite's `CURRENT_TIMESTAMP` (`store/social.rs`, `social_guest_invites`),
    /// in UTC with a space and no zone, and the API-key server's carry RFC 3339 with milliseconds (`store.rs`,
    /// `room_invites`). Both show an age.
    func testInvitesShowAnAgeInBothServersTimeFormats() throws {
        let made = { (createdAt: String) in
            RoomInvite(inviteID: "a", roomID: "room", singleUse: true, redeemedCount: 0, revoked: false,
                       createdAt: createdAt, mine: true)
        }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-08T01:19:11Z"))
        XCTAssertEqual(InviteList.age(of: made("2026-12-08 01:10:11"), now: now), "9m", "The account server's time")
        XCTAssertEqual(InviteList.age(of: made("2026-12-07 22:19:11"), now: now), "3h")
        XCTAssertEqual(InviteList.age(of: made("2026-12-08T01:10:11.000Z"), now: now), "9m", "The API-key server's time")
        XCTAssertEqual(InviteList.age(of: made("not a time"), now: now), "")
    }

    /// The account server's `list_invites` reply (`store/social.rs`, `list_social_guest_invites`) keeps a used invite
    /// while its guest's access lasts, with `redeemed_count` 1, beside an unused one with 0. Removing the one revokes
    /// the guest and the other cancels the code, so they read apart (the final review's Codex 7). The API-key server's
    /// open invite counts every use and stays Open.
    @MainActor
    func testInvitesTellAUsedSingleUseInviteFromAnUnusedOne() throws {
        let reply = Data("""
        {"room_id":"room-9","invites":[
          {"invite_id":"9f2c1d0e8b7a69584736251403f2e1d0c9b8a7f6e5d4c3b2a1908f7e6d5c4b3a","room_id":"room-9",
           "single_use":true,"redeemed_count":1,"revoked":false,"created_at":"2026-12-08 01:10:11","mine":true},
          {"invite_id":"0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9","room_id":"room-9",
           "single_use":true,"redeemed_count":0,"revoked":false,"created_at":"2026-12-08 01:10:11","mine":true},
          {"invite_id":"spent","room_id":"room-9",
           "single_use":true,"redeemed_count":1,"revoked":true,"created_at":"2026-12-07 01:10:11","mine":true}
        ]}
        """.utf8)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        let invites = try JSONDecoder().decode([RoomInvite].self,
                                               from: JSONSerialization.data(withJSONObject: payload["invites"] ?? []))
        let list = InviteList(invites: invites, ownsRoom: true)
        XCTAssertEqual(list.active.map(InviteList.kind(of:)), ["Used", "Single-use"])
        XCTAssertEqual(InviteList.kind(of: RoomInvite(inviteID: "o", roomID: "room-9", singleUse: false, redeemedCount: 3,
                                                      revoked: false, createdAt: "2026-12-08T01:10:11.000Z", mine: true)),
                       "Open")

        var removed: [String] = []
        let host = invitesSheet(list, offersOpen: false) { removed.append($0.id) }
        XCTAssertEqual(host.labels, ["Remove Used", "Remove Single-use", "New invite", "Done"])
        try host.press("Remove Single-use")
        XCTAssertEqual(removed, [invites[1].id], "The unused code, not the guest's access")
    }

    @MainActor
    private func invitesSheet(_ list: InviteList, offersOpen: Bool = true, freshCode: String? = nil,
                              removed: @escaping (RoomInvite) -> Void = { _ in },
                              minted: @escaping (Bool) -> Void = { _ in }) -> SheetHost<InvitesSheet> {
        SheetHost(InvitesSheet(list: list, freshCode: freshCode, prompt: { "Join with \($0)" }, offersOpen: offersOpen,
                               remove: removed, mint: minted, done: {}), size: CGSize(width: 480, height: 600))
    }

    @MainActor
    func testAnOwnerSeesRemoveOnAnotherKeysInvite() throws {
        var removed: [String] = []
        let invites = [invite("mine"), invite("theirs", singleUse: false, mine: false)]
        let owner = invitesSheet(InviteList(invites: invites, ownsRoom: true)) { removed.append($0.id) }
        try owner.snapshot("invites-owner")
        XCTAssertEqual(owner.labels, ["Remove Single-use", "Remove Open", "New invite", "Open invite", "Done"])
        try owner.press("Remove Open")
        XCTAssertEqual(removed, ["theirs"])

        let member = invitesSheet(InviteList(invites: invites, ownsRoom: false))
        XCTAssertEqual(member.labels, ["Remove Single-use", "New invite", "Open invite", "Done"],
                       "Someone else removes only their own")
    }

    @MainActor
    func testInvitesInAnAccountRoomMintsSingleUseOnlyAndEndsInDone() throws {
        var minted: [Bool] = []
        let host = invitesSheet(InviteList(invites: [], ownsRoom: true), offersOpen: false) { _ in } minted: {
            minted.append($0)
        }
        try host.snapshot("invites-empty")
        XCTAssertEqual(host.labels, ["New invite", "Done"])
        let done = try host.action("Done"), new = try host.action("New invite")
        XCTAssertEqual(done.frame.maxX, 480 - 26, accuracy: 1, "Done at the right")
        XCTAssertEqual(new.frame.minX, 26, accuracy: 1, "New invite at the left")
        XCTAssertEqual(done.frame.minY, new.frame.minY, accuracy: 0.5)
        XCTAssertEqual(new.frame.height, CowchatPillButtonStyle.height)
        try host.press("New invite")
        XCTAssertEqual(minted, [true], "New invite is single-use")
    }

    @MainActor
    func testAFreshInviteShowsWithItsCopyButtons() throws {
        let host = invitesSheet(InviteList(invites: [invite("new", minutesAgo: 0)], ownsRoom: true),
                                freshCode: "cguest_invite_0123456789abcdef0123456789abcdef")
        try host.snapshot("invites-fresh")
        XCTAssertEqual(host.labels, ["Remove Single-use", "Copy prompt", "Copy code", "New invite", "Open invite", "Done"])
        XCTAssertEqual(try host.action("Copy code").frame.height, CowchatPillButtonStyle.height,
                       "One button size in the sheet")
    }

    // MARK: Settings (Mac redesign plan, D5)

    func testSettingsListsSixPages() {
        XCTAssertEqual(SettingsPage.pages(signedIn: true).map(\.title),
                       ["Account", "Connection", "Agents", "Theme", "Notifications", "Updates"])
        XCTAssertEqual(SettingsPage.pages(signedIn: false).map(\.title),
                       ["Connection", "Agents", "Theme", "Notifications", "Updates"], "Account needs an account")
    }

    /// Each page's controls, signed out, from the list: Connection's rows end in their state and its button is
    /// Connect, with the API key server off; Theme's three tick rows; Notifications' five switches; Updates' Check and two switches.
    /// No page offers Show onboarding again, Room icons or What's new.
    @MainActor
    func testEachSettingsPageHoldsOnlyItsControls() throws {
        let server = AccountServer()
        defer { server.close() }
        let workspace = try AccountWorkspace.make(server: server, credentials: AccountCredentials(), test: self)
        let host = SheetHost(SettingsView(isPresented: .constant(true))
            .environmentObject(SoftwareUpdater())
            .environmentObject(workspace)
            .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
        let list = ["Connection", "Agents", "Theme", "Notifications", "Updates"]
        try host.snapshot("settings-connection")
        XCTAssertEqual(host.labels, list + ["Connect", "Done"], "Disconnect only while the API key server is on")
        XCTAssertEqual(try host.action("Connect").frame.height, CowchatPillButtonStyle.height)

        try host.press("Theme")
        host.settle()
        try host.snapshot("settings-theme")
        XCTAssertEqual(host.labels, list + ["System", "Light", "Dark", "Done"])

        try host.press("Notifications")
        host.settle()
        try host.snapshot("settings-notifications")
        XCTAssertEqual(host.labels, list + ["Mac notifications", "Messages for you", "Room invitations", "Friend requests",
                                            "Accepted requests", "Allow notifications", "Done"],
                       "Allow while macOS hasn't been asked")

        try host.press("Updates")
        host.settle()
        try host.snapshot("settings-updates")
        XCTAssertEqual(host.labels, list + ["Check for updates", "Check for updates automatically",
                                            "Download and install automatically", "Done"])

        try host.press("Agents")
        host.settle()
        try host.snapshot("settings-agents")
        XCTAssertEqual(Array(host.labels.prefix(list.count)), list)
        XCTAssertEqual(host.labels.last, "Done")
    }

    // MARK: Small fixes (Mac redesign plan, D8)

    /// Settings opens with nothing focused: the field AppKit focuses as the sheet's window opens loses its focus, though
    /// the window never becomes key, as when the app is in the background. Only that first focus is taken.
    @MainActor
    func testSettingsOpensWithNothingFocused() throws {
        let server = AccountServer()
        defer { server.close() }
        let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
        let workspace = try AccountWorkspace.make(server: server, credentials: try .signedIn(me, endpoint: server.endpoint),
                                                  test: self)
        let host = SheetHost(SettingsView(isPresented: .constant(true))
            .environmentObject(SoftwareUpdater())
            .environmentObject(workspace)
            .environmentObject(workspace.local), size: CGSize(width: 780, height: 580))
        XCTAssertEqual(host.labels.first, "Account", "The Account page, with its name field")
        let field = try XCTUnwrap(Self.textFields(in: host.view).first)
        // As AppKit does when the sheet's window is ordered in.
        host.window.makeFirstResponder(field)
        XCTAssertTrue(host.window.firstResponder is NSText)
        host.settle()
        XCTAssertFalse(host.window.isKeyWindow)
        XCTAssertFalse(host.window.firstResponder is NSText, "Nothing is focused, though the window isn't key")

        host.window.makeFirstResponder(field)
        host.settle()
        XCTAssertTrue(host.window.firstResponder is NSText, "A field the person clicks keeps its focus")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: host.window)
        host.settle()
        XCTAssertTrue(host.window.firstResponder is NSText, "and keeps it when the window becomes key")
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields(in:))
    }
}
