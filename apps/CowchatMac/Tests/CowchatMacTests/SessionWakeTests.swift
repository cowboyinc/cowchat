import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The wake choice lives on the session: the sidebar cell's and the room's menus and the person's own Team rows change
/// it, a pick applies at once, a refused one goes back with a failure line, and People only reads it.
@MainActor
final class SessionWakeTests: XCTestCase {
    private let owner = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let peer = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")
    private let own = SocialAgent(id: "session:badges", ownerId: "chad", name: "inbox-badges", discoverable: false)
    private let other = SocialAgent(id: "session:search", ownerId: "ryan", name: "sidebar-search", discoverable: false)
    private let path = "/social/v1/sessions/session:badges/wake"
    private let size = CGSize(width: RoomPeoplePanel.width, height: 540)
    private let hourly = SocialWake(mode: "roundup", roundupMinutes: 60)
    private var badges: LiveSession {
        LiveSession(id: own.id, harness: .claudeCode, folder: "cowchat", branch: own.name, startedAt: .distantPast)
    }

    private func room(_ wake: SocialWake? = nil, supported: Bool = true, id: String = "room") -> SocialParticipants {
        SocialParticipants(roomId: id, name: "mac-launch", ownerId: owner.id, historyPolicy: "full",
                           encrypted: false, slackConnected: false, members: [owner, peer], agents: [own, other],
                           sessionWakes: [
                            own.id: .init(harness: "claude", wake: wake ?? hourly, supported: supported),
                            other.id: .init(harness: "claude", wake: .init(mode: "all"), supported: true)
                           ])
    }

    private func routes(_ server: AccountServer, viewer: SocialAccount, wake: Int? = 1) {
        let capability = wake.map { #","session_wake":\#($0)"# } ?? ""
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":[]\#(capability)}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"\#(viewer.id)","handle":"\#(viewer.handle)","display_name":"\#(viewer.displayName)"},"identities":[]}"#)
        }
        for (route, key) in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                             "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(route)"] = { _ in (200, #"{"\#(key)":[]}"#) }
        }
        server.routes["PUT " + path] = { body in
            let json = try JSONSerialization.data(withJSONObject: ["wake": body, "supported": true] as [String: Any])
            return (200, String(decoding: json, as: UTF8.self))
        }
    }

    private func store(_ server: AccountServer, viewer: SocialAccount? = nil, wake: Int? = 1) async throws -> SocialStore {
        let viewer = viewer ?? owner
        routes(server, viewer: viewer, wake: wake)
        let social = SocialStore(endpoint: server.endpoint,
                                 credentials: try AccountCredentials.signedIn(viewer, endpoint: server.endpoint),
                                 session: server.session, hostedCredentialFile: .temporary())
        await social.refresh()
        XCTAssertEqual(social.sessionWakeSupported, wake == 1)
        return social
    }

    private func panel(_ social: SocialStore, room: SocialParticipants, wakes: SessionWakes? = nil,
                       bound: Bool = false) -> RoomPeoplePanel {
        let mine = room.agents.filter { $0.ownerId == social.account?.id }.map {
            LiveSession(id: $0.id, harness: .claudeCode, folder: "cowchat", branch: $0.name, startedAt: .distantPast)
        }
        return RoomPeoplePanel(social: social, roomID: room.roomId, participants: RoomParticipants(initial: room) { _ in room },
                               sessions: mine, roomSessionID: bound ? own.id : nil, wakes: wakes ?? SessionWakes())
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    private func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let control = view as? T { return [control] }
        return view.subviews.flatMap { controls(type, in: $0) }
    }

    private func element<Content: View>(_ label: String, in host: SheetHost<Content>) throws
        -> AccessibleActionOverlay.ActionView {
        try XCTUnwrap(controls(AccessibleActionOverlay.ActionView.self, in: host.view).first { $0.label == label },
                      "No \(label) in \(host.labels)")
    }

    private func namedActions<Content: View>(of label: String, in host: SheetHost<Content>) throws -> [String] {
        try element(label, in: host).accessibilityCustomActions()?.map(\.name) ?? []
    }

    func testTheWordsAreAUsersAndTheMenuRunsFromQuietestToBusiest() {
        XCTAssertEqual(SessionWakeWords.setting, "Messages from shared rooms")
        // Wherever other messages wait, the words say a mention still comes at once.
        XCTAssertEqual(SessionWakeChoice.menuOrder.map(\.title), [
            "Mentions only", "Mentions now, others hourly", "Mentions now, others every 30 min",
            "Mentions now, others every 15 min", "Every message"
        ])
        for words in SessionWakeChoice.menuOrder.map(\.title) + [SessionWakeWords.setting, SessionWakeWords.notInEffect] {
            XCTAssertFalse(words.lowercased().contains("wake"), words)
            XCTAssertFalse(words.lowercased().contains("roundup"), words)
        }
        // Only a listener that is honouring a saved choice shows it. Any other reads only mentions.
        for choice in SessionWakeChoice.menuOrder {
            let wake: SocialWake
            switch choice {
            case .mentions: wake = .init(mode: "mentions")
            case .roundup(let interval): wake = .init(mode: "roundup", roundupMinutes: interval.rawValue)
            case .all: wake = .init(mode: "all")
            }
            XCTAssertEqual(SessionWakeChoice.inEffect(wake, supported: true), choice)
            XCTAssertEqual(SessionWakeChoice.inEffect(wake, supported: false), .mentions)
        }
        for unknown in [SocialWake(mode: "future"), .init(mode: "roundup"), .init(mode: "roundup", roundupMinutes: 10),
                        .init(mode: "all", roundupMinutes: 30)] {
            XCTAssertNil(SessionWakeChoice.inEffect(unknown, supported: true))
        }
    }

    /// People reads every session's choice and has no editor. A session the viewer may take out of the room opens a
    /// detail with the choice as text and Remove from room, and nothing else.
    func testPeopleShowsEachChoiceAsTextAndItsDetailOnlyRemovesFromTheRoom() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room()), size: size)
        try await until { host.labels.contains(self.own.name) }
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText,
                       "Messages from shared rooms: Mentions now, others hourly")
        XCTAssertEqual(try element(other.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        let titles = Set(SessionWakeChoice.menuOrder.map(\.title))
        XCTAssertTrue(Set(host.labels).isDisjoint(with: titles.union(["Save", "Retry"])), "\(host.labels)")
        for name in [own.name, other.name] {
            try host.press(name)
            host.settle()
            XCTAssertEqual(Set(host.labels), ["Back", "Remove from room"])
            try host.press("Back")
            host.settle()
        }
        XCTAssertTrue(server.calls("PUT", path).isEmpty)

        // In the session's own room the session is listed under its person as anywhere else, and opens nothing.
        let ownRoom = RoomPeopleList(room: room(), viewerID: owner.id, bots: [], roomSessionID: own.id)
        XCTAssertFalse(ownRoom.offersDetail(own))
        XCTAssertEqual(ownRoom.sessions(of: owner).map(\.id), [own.id])
        XCTAssertEqual(ownRoom.wake(of: own)?.title, "Mentions now, others hourly")
        let bound = SheetHost(panel(social, room: room(), bound: true), size: size)
        bound.settle()
        XCTAssertFalse(bound.labels.contains(own.name), "Read-only, not a button")
        XCTAssertFalse(bound.labels.contains(SessionWakeWords.setting))
    }

    /// Only the person's own live Claude Code sessions take a choice, and only on a server that keeps one. Codex's
    /// listener waits on mentions only, so its sessions have none, and another person's session never has one.
    func testOnlyTheOwnersLiveClaudeCodeSessionsTakeAChoice() async throws {
        let server = AccountServer()
        defer { server.close() }
        routes(server, viewer: owner)
        let codexRoom = #"{"room_id":"r-codex","name":"fix-reconnect","owner_id":"chad","kind":"session","session":{"agent_id":"session:codex","harness":"codex","folder":"cowchat","branch":"chad/fix-reconnect","started_at":"2026-12-14T08:00:00Z"}}"#
        let claudeRoom = #"{"room_id":"r-badges","name":"inbox-badges","owner_id":"chad","kind":"session","session":{"agent_id":"session:badges","harness":"claude","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-14T08:00:00Z"}}"#
        let peerRoom = #"{"room_id":"r-search","name":"sidebar-search","owner_id":"ryan","kind":"session","session":{"agent_id":"session:search","harness":"claude","folder":"cowchat","branch":"ryan/sidebar-search","started_at":"2026-12-14T08:00:00Z"}}"#
        let endedRoom = #"{"room_id":"r-old","name":"mail-drafts","owner_id":"chad","kind":"session","session":{"agent_id":"session:old","harness":"claude","folder":"cowchat","branch":"chad/mail-drafts","started_at":"2026-12-14T07:00:00Z","ended_at":"2026-12-14T07:30:00Z"}}"#
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[\#(codexRoom),\#(claudeRoom),\#(peerRoom),\#(endedRoom)]}"#) }
        let workspace = try AccountWorkspace.make(server: server,
                                                  credentials: try .signedIn(owner, endpoint: server.endpoint), test: self)
        await workspace.social.refresh()
        try await until { !workspace.liveSessions.sessions.isEmpty }
        XCTAssertEqual(SessionWakes.editable(["session:badges", "session:codex", "session:search", "session:old"],
                                             live: workspace.liveSessions.sessions), ["session:badges"])
        XCTAssertNotNil(workspace.wakeMenu(for: ["session:badges"]))
        for id in ["session:codex", "session:search", "session:old"] {
            XCTAssertNil(workspace.wakeMenu(for: [id]), id)
            workspace.chooseWake(.all, for: [id])
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/session:search/wake").count, 0)
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/session:codex/wake").count, 0)

        let older = AccountServer()
        defer { older.close() }
        let oldSocial = try await store(older, wake: nil)
        XCTAssertNil(SessionWakes().menu(for: [own.id], social: oldSocial), "A server without wake choices")
    }

    /// A pick shows at once in the menu and in People, holds the menu while it saves, and once the server confirms it
    /// goes into every room's participants. It never holds up the account's other buttons.
    func testAPickAppliesAtOnceAndTheConfirmedChoiceReachesPeople() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        wakes.record(hourly, supported: true, for: own.id)
        let participants = RoomParticipants(initial: room()) { _ in self.room() }
        let host = SheetHost(RoomPeoplePanel(social: social, roomID: "room", participants: participants,
                                             sessions: [badges], wakes: wakes), size: size)
        try await until { host.labels.contains(self.own.name) }
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .roundup(.hour), inEffect: true, isEnabled: true))

        server.hold("PUT " + path)
        let saving = Task { await wakes.choose(.all, for: [own.id], social: social, participants: participants) }
        try await until { server.calls("PUT", self.path).count == 1 }
        host.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: false))
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        XCTAssertFalse(social.busy, "A pick doesn't hold up the account's other buttons")
        await wakes.choose(.mentions, for: [own.id], social: social)
        XCTAssertEqual(server.calls("PUT", path).count, 1, "A second pick waits for the first")
        server.release("PUT " + path)
        await saving.value
        host.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: true))
        XCTAssertEqual(participants["room"]?.sessionWakes?[own.id]?.wake.mode, "all")
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        XCTAssertFalse(wakes.hasFailed([own.id]))
        XCTAssertNil(social.errorMessage)

        for choice in SessionWakeChoice.menuOrder {
            await wakes.choose(choice, for: [own.id], social: social, participants: participants)
            XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, choice)
        }
        let bodies = server.calls("PUT", path).map { $0.body as NSDictionary }
        XCTAssertEqual(bodies, [["mode": "all"], ["mode": "mentions"], ["mode": "roundup", "roundup_minutes": 60],
                                ["mode": "roundup", "roundup_minutes": 30], ["mode": "roundup", "roundup_minutes": 15],
                                ["mode": "all"]])
        XCTAssertTrue(server.calls("PUT", path).allSatisfy { $0.key == "csoc_device" })
    }

    /// A refused pick goes back to the saved choice and puts the failure line with Retry under the session's row for a
    /// few seconds. Retry sends the same choice again, and any new pick clears the line at once.
    func testARefusedPickGoesBackAndShowsTheFailureLineWithRetryInPlace() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        wakes.failureDuration = .milliseconds(400)
        wakes.record(hourly, supported: true, for: own.id)
        let host = SheetHost(panel(social, room: room(), wakes: wakes), size: size)
        try await until { host.labels.contains(self.other.name) }
        let peerRow = try host.action(other.name).frame.minY

        server.routes["PUT " + path] = { _ in (500, #"{"error":"failed"}"#) }
        await wakes.choose(.all, for: [own.id], social: social)
        host.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .roundup(.hour), "The saved choice is back")
        XCTAssertTrue(wakes.hasFailed([own.id]))
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText,
                       "Messages from shared rooms: Mentions now, others hourly")
        XCTAssertTrue(host.labels.contains("Retry"))
        // The line sits under inbox-badges, so Ryan's row moves down by its 16 and the 8 under it.
        XCTAssertEqual(try host.action(other.name).frame.minY, peerRow - 24, accuracy: 1)
        let retry = try host.action("Retry").frame
        XCTAssertGreaterThan(retry.minX, 12 + 8 + SheetChoiceRow<EmptyView>.nameLeading, "After the words, under the name")
        XCTAssertLessThanOrEqual(retry.maxX, RoomPeoplePanel.width - 12, "Inside the panel")
        XCTAssertNil(social.errorMessage, "The failure stays in place, not in the window's alert")
        try await until { !wakes.hasFailed([self.own.id]) }
        host.settle()
        XCTAssertEqual(try host.action(other.name).frame.minY, peerRow, accuracy: 1)
        XCTAssertFalse(host.labels.contains("Retry"))

        wakes.failureDuration = .seconds(60)
        await wakes.choose(.all, for: [own.id], social: social)
        host.settle()
        routes(server, viewer: owner)
        server.hold("PUT " + path)
        try host.press("Retry")
        try await until { server.calls("PUT", self.path).count == 3 }
        XCTAssertFalse(wakes.hasFailed([own.id]), "Retry clears the line at once")
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all)
        server.release("PUT " + path)
        try await until { wakes.savingChoice(for: self.own.id) == nil }
        XCTAssertEqual(server.calls("PUT", path).last?.body as NSDictionary?, ["mode": "all"], "The same choice again")
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all)
        XCTAssertFalse(wakes.hasFailed([own.id]))
    }

    /// A saved choice the listener isn't honouring stays ticked for its owner, under a line saying the session reads
    /// only mentions for now, and every list shows what it reads now.
    func testAChoiceTheListenerIsNotHonouringIsTickedButNotShownAsActive() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        wakes.record(.init(mode: "all"), supported: false, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: false, isEnabled: true))
        wakes.record(.init(mode: "mentions"), supported: false, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.inEffect, true, "Mentions is what it reads")
        wakes.record(.init(mode: "all"), supported: true, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.inEffect, true)
        let unsupported = RoomPeopleList(room: room(.init(mode: "all"), supported: false), viewerID: owner.id, bots: [])
        XCTAssertEqual(unsupported.wake(of: own), .mentions)

        // A Team row's sessions tick a choice only when they all have it.
        let second = "session:second"
        wakes.record(.init(mode: "all"), supported: true, for: second)
        XCTAssertEqual(wakes.menu(for: [own.id, second], social: social)?.chosen, .all)
        wakes.record(hourly, supported: true, for: second)
        XCTAssertNil(wakes.menu(for: [own.id, second], social: social)?.chosen)
        XCTAssertNil(wakes.menu(for: [own.id, "never-read"], social: social)?.chosen)
    }

    /// A reply after a sign-out or another account's sign-in changes nothing and shows no failure.
    func testLateRepliesCannotChangeAnotherAccount() async throws {
        for change in ["clear", "sign out"] {
            let server = AccountServer()
            defer { server.close() }
            let social = try await store(server)
            let wakes = SessionWakes()
            server.routes["PUT " + path] = { _ in (500, "{}") }
            server.hold("PUT " + path)
            let saving = Task { await wakes.choose(.all, for: [own.id], social: social) }
            try await until { !server.calls("PUT", self.path).isEmpty }
            if change == "clear" {
                wakes.clear()
            } else {
                server.routes["POST /social/v1/logout"] = { _ in (200, #"{"ok":true}"#) }
                await social.signOut()
            }
            server.release("PUT " + path)
            await saving.value
            XCTAssertFalse(wakes.hasFailed([own.id]), change)
            XCTAssertNil(wakes.savingChoice(for: own.id), change)
            XCTAssertNil(wakes.readings[own.id], change)
        }
    }

    /// Reading a session's choice asks the server at most once in a while, and never while a pick saves.
    func testAReadingIsTakenOnlyWhenTheLastIsOld() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        server.routes["GET " + path] = { _ in (200, #"{"wake":{"mode":"all"},"supported":false}"#) }
        let wakes = SessionWakes()
        await wakes.refresh(own.id, social: social)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.inEffect, false)
        await wakes.refresh(own.id, social: social)
        XCTAssertEqual(server.calls("GET", path).count, 1)
        await wakes.refresh(own.id, social: social, maxAge: 0)
        XCTAssertEqual(server.calls("GET", path).count, 2)

        // Team's poll brings the person's own sessions and none of a teammate's.
        let team = [TeamPerson(account: owner, sessions: [
            TeamSession(id: own.id, folder: "cowchat", branch: "chad/inbox-badges", state: "idle", startedAt: "",
                        room: nil, pullRequest: nil, wake: .init(mode: "mentions"), supported: true)
        ]), TeamPerson(account: peer, sessions: [
            TeamSession(id: other.id, folder: "cowchat", branch: "ryan/sidebar-search", state: "idle", startedAt: "",
                        room: nil, pullRequest: nil, wake: .init(mode: "all"), supported: true)
        ])]
        wakes.receive(team: team, viewer: owner.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .mentions)
        XCTAssertNil(wakes.readings[other.id])
    }

    /// The person's own Team rows and session cells list the choices as named actions, the right-click menu's for a
    /// screen reader, with the chosen one marked. Picking one calls the menu's handler. A teammate's row has none.
    func testOwnRowsAndCellsOfferTheChoicesByName() throws {
        let menu = SessionWakes.Menu(chosen: .roundup(.hour), inEffect: true, isEnabled: true)
        var picked: [SessionWakeChoice] = []
        let branch = TeamBranch(id: "chad/cowchat/chad/inbox-badges", name: "inbox-badges", folder: "cowchat",
                                branch: "chad/inbox-badges", state: .idle, latestStart: .distantPast, room: nil,
                                pullRequest: nil, sessionIDs: [own.id])
        let row = SheetHost(TeamRow(branch: branch, opens: false, wakeMenu: menu, chooseWake: { picked.append($0) }) {}
            .frame(width: TeamPage.columnWidth), size: CGSize(width: TeamPage.columnWidth, height: TeamRow.height))
        let label = TeamList.accessibilityLabel(for: branch)
        let names = SessionWakeChoice.menuOrder.map { "Messages from shared rooms: \($0.title)" }
        XCTAssertEqual(try namedActions(of: label, in: row),
                       names.map { $0.hasSuffix("Mentions now, others hourly") ? $0 + ", chosen" : $0 })
        let every = try XCTUnwrap(try element(label, in: row).accessibilityCustomActions()?.last)
        XCTAssertTrue(every.handler?() ?? false)
        XCTAssertEqual(picked, [.all])
        let teammate = SheetHost(TeamRow(branch: branch, opens: false) {}, size: CGSize(width: 600, height: 70))
        XCTAssertTrue(teammate.labels.isEmpty, "A teammate's row that opens nothing is not a button")
        var retries = 0
        let failed = SheetHost(TeamRow(branch: branch, opens: true, wakeMenu: menu, retryWake: { retries += 1 }) {}
            .frame(width: TeamPage.columnWidth), size: CGSize(width: TeamPage.columnWidth, height: TeamRow.height))
        XCTAssertEqual(failed.labels.filter { $0 == "Retry" }.count, 1, "One Retry, over the repo line")
        try failed.press("Retry")
        XCTAssertEqual(retries, 1)
        XCTAssertGreaterThan(try failed.action("Retry").frame.minX, TeamRow.leading, "After the failure's words")
        let saving = SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: false)
        XCTAssertTrue(SessionWakeMenuItems.namedActions(saving) { _ in }.isEmpty, "No pick while one saves")

        let cell = SheetHost(SidebarCell(name: "inbox-badges", placeIcon: .session(.claudeCode), time: "1m",
                                         isSelected: false, open: {},
                                         namedActions: SessionWakeMenuItems.namedActions(menu) { picked.append($0) }) {
            EmptyView()
        }.frame(width: 264), size: CGSize(width: 264, height: 36))
        let cellLabel = try XCTUnwrap(cell.labels.first)
        XCTAssertEqual(try namedActions(of: cellLabel, in: cell).count, 5)
        let failedCell = SheetHost(SidebarCell(name: "inbox-badges", placeIcon: .session(.claudeCode), time: "1m",
                                               isSelected: false, open: {}, retryFailed: { retries += 1 }) {
            EmptyView()
        }.frame(width: 264), size: CGSize(width: 264, height: 64))
        XCTAssertEqual(failedCell.view.fittingSize.height, 36 + 2 + 16 + 6, accuracy: 1, "The line sits under the cell")
        try failedCell.press("Retry")
        XCTAssertEqual(retries, 2)
    }

    #if DEBUG
    /// The failure scenes fail their first save before it reaches the server, and the others save as a click does.
    func testOnlyTheFailureScenesFailTheirSave() async throws {
        for scene in DebugScreens.FeedScene.allCases {
            do {
                try await scene.beforeWakeSave()
                XCTAssertFalse(scene == .wakeError || scene == .teamError, scene.rawValue)
            } catch {
                XCTAssertTrue(scene == .wakeError || scene == .teamError, scene.rawValue)
            }
        }
    }

    /// The peer and own-detail captures open the detail with Remove from room and nothing to edit.
    func testDetailCapturesOpenForRemovalOnly() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let long = SocialAgent(id: "session:keys", ownerId: peer.id, name: "sidebar-search-keyboard-shortcuts",
                               discoverable: false)
        let people = SocialParticipants(roomId: "room", name: "mac-launch", ownerId: owner.id, historyPolicy: "full",
                                        encrypted: false, slackConnected: false, members: [owner, peer],
                                        agents: [own, long],
                                        sessionWakes: [long.id: .init(harness: "claude", wake: .init(mode: "all"),
                                                                     supported: true),
                                                       own.id: .init(harness: "claude", wake: hourly, supported: true)])
        for scene in [DebugScreens.FeedScene.peer, .ownDetail] {
            let host = SheetHost(panel(social, room: people).environment(\.debugFeedScene, scene), size: size)
            try await until { host.labels.contains("Remove from room") }
            XCTAssertEqual(Set(host.labels), ["Back", "Remove from room"])
            XCTAssertEqual(try host.action("Back").frame.minX, 16, accuracy: 1)
        }
    }

    /// The companion script starts the real waiter and checks that this pick releases the pending post.
    func testAMenuPickReleasesARunningWaitersRoundup() async throws {
        guard let settings = DebugLoopback.current, let file = DebugLoopback.credentialStore,
              let roomID = ProcessInfo.processInfo.environment["COWCHAT_TEST_WAKE_ROOM"] else {
            throw XCTSkip("Run python3 scripts/test-mac-session-wake.py with the debug CLI and server built.")
        }
        let credentials = AccountCredentials()
        let key = "cowchat-social-session-v1"
        credentials.values[key] = try XCTUnwrap(file.credential(for: "inc.cowboy.cowchat.credentials/\(key)"))
        let social = SocialStore(endpoint: settings.accountEndpoint, credentials: credentials,
                                 hostedCredentialFile: .temporary())
        await social.refresh()
        let viewer = try XCTUnwrap(social.account)
        let live = LiveSessions()
        live.update(from: social.rooms, viewerID: viewer.id)
        let session = try XCTUnwrap(live.sessions.first)
        let people = RoomParticipants { id in try await social.readingAPI().social(["rooms", id, "participants"]) }
        _ = await people.refresh(roomID)
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.supported, true)
        let wakes = SessionWakes()
        await wakes.refresh(session.id, social: social)
        XCTAssertEqual(wakes.menu(for: [session.id], social: social),
                       SessionWakes.Menu(chosen: .roundup(.hour), inEffect: true, isEnabled: true))
        await wakes.choose(.all, for: SessionWakes.editable([session.id], live: live.sessions), social: social,
                           participants: people)
        XCTAssertFalse(wakes.hasFailed([session.id]))
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.mode, "all")
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.setBy, "owner")
    }
    #endif
}
