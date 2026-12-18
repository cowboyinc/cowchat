import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The wake choice lives on the session: the room header's pop-up, the room's and the sidebar cell's menus and the
/// person's own Team rows change it, a pick applies at once, a refused one goes back with its failure shown once where
/// it was made, and People only reads it.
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

    private func routes(_ server: AccountServer, viewer: SocialAccount, wake: Int? = 1, supported: Bool = true) {
        let capability = wake.map { #","session_wake":\#($0)"# } ?? ""
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":[]\#(capability)}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"\#(viewer.id)","handle":"\#(viewer.handle)","display_name":"\#(viewer.displayName)"},"identities":[]}"#)
        }
        for (route, key) in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                             "room-invitations": "invitations", "rooms": "rooms"] {
            server.routes["GET /social/v1/\(route)"] = { _ in (200, #"{"\#(key)":[]}"#) }
        }
        let echo: ([String: Any]) throws -> (Int, String) = { body in
            let json = try JSONSerialization.data(withJSONObject: ["wake": body, "supported": supported] as [String: Any])
            return (200, String(decoding: json, as: UTF8.self))
        }
        for id in ["session:badges", "session:codex", "session:docs", "session:tests", "session:search"] {
            server.routes["PUT /social/v1/sessions/\(id)/wake"] = echo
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

    func testTheWordsAreAUsersAndSayMentionsComeAtOnce() {
        XCTAssertEqual(SessionWakeWords.setting, "Messages from shared rooms")
        XCTAssertEqual(SessionWakeChoice.menuOrder.map(\.title), [
            "Mentions only", "Mentions now, rest hourly", "Mentions now, rest every 30 min",
            "Mentions now, rest every 15 min", "Every message"
        ])
        XCTAssertEqual(SessionWakeWords.setting(count: 1), "Messages from shared rooms")
        XCTAssertEqual(SessionWakeWords.setting(count: 3), "Messages from shared rooms (3 sessions)")
        for words in SessionWakeChoice.menuOrder.map(\.title) + [SessionWakeWords.setting, SessionWakeWords.notInEffect,
                                                                 SessionWakeWords.different] {
            XCTAssertFalse(words.lowercased().contains("wake"), words)
            XCTAssertFalse(words.lowercased().contains("roundup"), words)
            XCTAssertFalse(words.lowercased().contains("others"), words)
        }
        XCTAssertEqual(SessionWakes.Failure(choice: .all, attempted: 1, failed: ["a"]).words, "Didn't change.")
        XCTAssertEqual(SessionWakes.Failure(choice: .all, attempted: 3, failed: ["a"]).words, "Changed 2 of 3.")
    }

    /// The header and People distinguish an inactive saved choice from a deliberate pick of Mentions only.
    func testAPausedSessionIsToldApartFromASavedMentionsOnly() {
        for choice in SessionWakeChoice.menuOrder {
            XCTAssertEqual(SessionWakeChoice.shown(choice, supported: true), .choice(choice))
            XCTAssertEqual(SessionWakeChoice.shown(choice, supported: false),
                           choice == .mentions ? .choice(.mentions) : .mentionsForNow)
        }
        XCTAssertEqual(SessionWakeShown.mentionsForNow.title, "Mentions only for now")
        XCTAssertNil(SessionWakeChoice.shown(nil, supported: true))
        let paused = RoomPeopleList(room: room(.init(mode: "all"), supported: false), viewerID: owner.id, bots: [])
        XCTAssertEqual(paused.wake(of: own), .mentionsForNow)
        XCTAssertEqual(paused.wake(of: own, saving: .roundup(.thirty)), .mentionsForNow,
                       "A pick on a paused session still shows what it gets")
        XCTAssertEqual(paused.wake(of: own, saving: .mentions), .choice(.mentions))
        let codex = SocialParticipants(roomId: "room", name: "mac-launch", ownerId: owner.id, historyPolicy: "full",
                                       encrypted: false, slackConnected: false, members: [owner], agents: [own],
                                       sessionWakes: [own.id: .init(harness: "codex", wake: .init(mode: "all"),
                                                                    supported: false)])
        XCTAssertEqual(RoomPeopleList(room: codex, viewerID: owner.id, bots: []).wake(of: own), .mentionsForNow)
    }

    /// People reads every session's choice and has no editor, chevron or detail page. A session the viewer may take
    /// out of the room offers Remove from room…, which asks first with the whole session, its person and the room.
    func testPeopleShowsEachChoiceAsTextAndRemovalAsksFirst() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room()), size: size)
        try await until { host.labels.contains(self.own.name) }
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText,
                       "Messages from shared rooms: Mentions now, rest hourly")
        XCTAssertEqual(try element(other.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        let titles = Set(SessionWakeChoice.menuOrder.map(\.title))
        XCTAssertTrue(Set(host.labels).isDisjoint(with: titles.union(["Save", "Retry", "Back"])), "\(host.labels)")
        XCTAssertEqual(try namedActions(of: other.name, in: host), ["Remove from room…"])

        let list = RoomPeopleList(room: room(), viewerID: owner.id, bots: [])
        XCTAssertEqual(list.removalQuestion(for: other), "Remove sidebar-search (@ryan) from mac-launch?")
        try host.perform("Remove from room…", on: other.name)
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room/agents/session:search").isEmpty, "It asks first")
        let sheet = try XCTUnwrap(host.sheetTexts, "The confirmation")
        XCTAssertTrue(sheet.contains("Remove sidebar-search (@ryan) from mac-launch?"), "\(sheet)")
        XCTAssertTrue(sheet.contains("Cancel") && sheet.contains("Remove"), "\(sheet)")
        try host.pressInSheet("Cancel")
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room/agents/session:search").isEmpty)
        server.routes["DELETE /social/v1/rooms/room/agents/session:search"] = { _ in (200, #"{"ok":true}"#) }
        try host.perform("Remove from room…", on: other.name)
        try host.pressInSheet("Remove")
        try await until { !server.calls("DELETE", "/social/v1/rooms/room/agents/session:search").isEmpty }

        // In the session's own room the session is listed under its person as anywhere else, and can't be removed.
        let ownRoom = RoomPeopleList(room: room(), viewerID: owner.id, bots: [], roomSessionID: own.id)
        XCTAssertFalse(ownRoom.canRemove(own))
        XCTAssertEqual(ownRoom.sessions(of: owner).map(\.id), [own.id])
        XCTAssertEqual(ownRoom.wake(of: own)?.title, "Mentions now, rest hourly")
        let bound = SheetHost(panel(social, room: room(), bound: true), size: size)
        bound.settle()
        XCTAssertFalse(bound.labels.contains(own.name), "Read-only, with no actions")
    }

    private func workspaceWithSessions(_ server: AccountServer, supported: Bool = true) async throws -> WorkspaceStore {
        routes(server, viewer: owner, supported: supported)
        let codexRoom = #"{"room_id":"r-codex","name":"fix-reconnect","owner_id":"chad","kind":"session","session":{"agent_id":"session:codex","harness":"codex","folder":"cowchat","branch":"chad/fix-reconnect","started_at":"2026-12-14T08:00:00Z"}}"#
        let claudeRoom = #"{"room_id":"r-badges","name":"inbox-badges","owner_id":"chad","kind":"session","session":{"agent_id":"session:badges","harness":"claude","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-14T08:00:00Z"}}"#
        let peerRoom = #"{"room_id":"r-search","name":"sidebar-search","owner_id":"ryan","kind":"session","session":{"agent_id":"session:search","harness":"claude","folder":"cowchat","branch":"ryan/sidebar-search","started_at":"2026-12-14T08:00:00Z"}}"#
        let endedRoom = #"{"room_id":"r-old","name":"mail-drafts","owner_id":"chad","kind":"session","session":{"agent_id":"session:old","harness":"claude","folder":"cowchat","branch":"chad/mail-drafts","started_at":"2026-12-14T07:00:00Z","ended_at":"2026-12-14T07:30:00Z"}}"#
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[\#(codexRoom),\#(claudeRoom),\#(peerRoom),\#(endedRoom)]}"#) }
        let connection = QuietConnection()
        connection.rooms = [Room(roomID: "r-codex", name: "fix-reconnect", description: nil, parentID: nil,
                                 createdAt: "2026-12-14T08:00:00Z", createdBy: nil, visibility: "private",
                                 lastActivity: nil, memberCount: nil, encrypted: false)]
        let workspace = try AccountWorkspace.make(server: server, accountConnection: connection,
                                                  credentials: try .signedIn(owner, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        try await until { workspace.sidebarRooms.contains { $0.session?.id == "session:codex" } }
        return workspace
    }

    /// Only the person's own live sessions take a choice, and only on a server that keeps one.
    func testOnlyTheOwnersLiveSessionsTakeAChoice() async throws {
        let server = AccountServer()
        defer { server.close() }
        let workspace = try await workspaceWithSessions(server)
        XCTAssertEqual(SessionWakes.editable(["session:badges", "session:codex", "session:search", "session:old"],
                                             live: workspace.liveSessions.sessions), ["session:badges", "session:codex"])
        XCTAssertNotNil(workspace.wakeMenu(for: ["session:badges"]))
        XCTAssertNotNil(workspace.wakeMenu(for: ["session:codex"]))
        for id in ["session:search", "session:old"] {
            XCTAssertNil(workspace.wakeMenu(for: [id]), id)
            workspace.chooseWake(.all, for: [id], from: .room(id))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/session:search/wake").count, 0)
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/session:old/wake").count, 0)

        let older = AccountServer()
        defer { older.close() }
        let oldSocial = try await store(older, wake: nil)
        XCTAssertNil(SessionWakes().menu(for: [own.id], social: oldSocial), "A server without wake choices")
    }

    func testCodexWakeIsEditableFromTheRoomHeaderSidebarAndTeamOnAnOlderBridge() async throws {
        let server = AccountServer()
        defer { server.close() }
        let path = "/social/v1/sessions/session:codex/wake"
        server.routes["GET " + path] = { _ in (200, #"{"wake":{"mode":"all"},"supported":false}"#) }
        let workspace = try await workspaceWithSessions(server, supported: false)
        let session = try XCTUnwrap(workspace.liveSessions.session(inRoom: "r-codex"))
        XCTAssertEqual(session.harness, .codex)
        #if DEBUG
        let scene = DebugScreens.FeedScene.codex
        let ended = SidebarRoom(server: .accountGlobal, room: try XCTUnwrap(workspace.room(of: session)), harness: .codex)
        let row = DebugScreens.room(named: scene.room, among: [ended] + workspace.sidebarRooms, scene: scene)
        XCTAssertEqual(row?.session, session)
        #endif

        workspace.refreshWake(of: session)
        try await until { workspace.sessionWakes.readings[session.id] != nil }
        XCTAssertEqual(server.calls("GET", path).count, 1)
        let header = try XCTUnwrap(SessionWakeHeaderControl(session: session, workspace: workspace))
        XCTAssertEqual(header.menu, .init(chosen: .all, inEffect: false, isEnabled: true))
        XCTAssertEqual(header.shown?.title, "Mentions only for now")
        header.choose(.roundup(.fifteen))
        try await until { workspace.sessionWakes.readings[session.id]?.wake.roundupMinutes == 15 }
        XCTAssertEqual(workspace.sessionWakes.shown(session.id), .mentionsForNow)

        let sidebar = SheetHost(SidebarView(isSidebarVisible: .constant(true)).environmentObject(workspace),
                                size: CGSize(width: 280, height: 420))
        let cell = try XCTUnwrap(sidebar.labels.first { $0.hasPrefix("fix-reconnect, Codex session") })
        XCTAssertTrue(try namedActions(of: cell, in: sidebar).contains(
            "Messages from shared rooms: Mentions now, rest every 15 min, chosen"))
        try sidebar.perform("Messages from shared rooms: Mentions only", on: cell)
        try await until { workspace.sessionWakes.readings[session.id]?.wake.mode == "mentions" }
        XCTAssertEqual(workspace.sessionWakes.shown(session.id), .choice(.mentions))

        let teamSession = TeamSession(id: session.id, folder: session.folder, branch: session.branch,
                                      state: "idle", startedAt: "", room: nil, pullRequest: nil)
        workspace.team.receive(TeamReply(sharing: true, people: [TeamPerson(account: owner, sessions: [teamSession])]))
        let branch = try XCTUnwrap(workspace.team.groups.first?.branches.first)
        let team = SheetHost(TeamPage(team: workspace.team, account: try XCTUnwrap(workspace.accountGlobal))
            .environmentObject(workspace), size: CGSize(width: 800, height: 420))
        try team.perform("Messages from shared rooms: Every message", on: TeamList.accessibilityLabel(for: branch))
        try await until { workspace.sessionWakes.readings[session.id]?.wake.mode == "all" }
        XCTAssertEqual(workspace.sessionWakes.shown(session.id), .mentionsForNow)
        XCTAssertEqual(server.calls("PUT", path).map { $0.body as NSDictionary },
                       [["mode": "roundup", "roundup_minutes": 15], ["mode": "mentions"], ["mode": "all"]])

        workspace.sessionWakes.record(.init(mode: "all"), supported: true, for: session.id)
        let resumed = try XCTUnwrap(SessionWakeHeaderControl(session: session, workspace: workspace))
        XCTAssertTrue(resumed.menu.inEffect)
        XCTAssertEqual(resumed.shown, .choice(.all))
    }

    /// A pick shows at once in the menu and in People, holds only that session's menu while it saves, and once the
    /// server confirms it goes into every room's participants. It never holds up the account's other buttons.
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
        XCTAssertEqual(wakes.shown(own.id), .choice(.roundup(.hour)))

        server.hold("PUT " + path)
        let saving = Task { await wakes.choose(.all, for: [own.id], from: .room(own.id), social: social,
                                               participants: participants) }
        try await until { server.calls("PUT", self.path).count == 1 }
        host.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: false))
        XCTAssertEqual(wakes.shown(own.id), .choice(.all))
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        XCTAssertFalse(social.busy, "A pick doesn't hold up the account's other buttons")
        await wakes.choose(.mentions, for: [own.id], from: .sidebar(own.id), social: social)
        XCTAssertEqual(server.calls("PUT", path).count, 1, "A second pick waits for the first")
        server.release("PUT " + path)
        await saving.value
        host.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: true))
        XCTAssertEqual(participants["room"]?.sessionWakes?[own.id]?.wake.mode, "all")
        XCTAssertEqual(try element(own.name, in: host).accessibilityValueText, "Messages from shared rooms: Every message")
        XCTAssertNil(wakes.failure(at: .room(own.id)))
        XCTAssertNil(social.errorMessage)

        for choice in SessionWakeChoice.menuOrder {
            await wakes.choose(choice, for: [own.id], from: .room(own.id), social: social, participants: participants)
            XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, choice)
        }
        let bodies = server.calls("PUT", path).map { $0.body as NSDictionary }
        XCTAssertEqual(bodies, [["mode": "all"], ["mode": "mentions"], ["mode": "roundup", "roundup_minutes": 60],
                                ["mode": "roundup", "roundup_minutes": 30], ["mode": "roundup", "roundup_minutes": 15],
                                ["mode": "all"]])
        XCTAssertTrue(server.calls("PUT", path).allSatisfy { $0.key == "csoc_device" })
    }

    /// A refused pick goes back to the confirmed choice. Its failure shows once, where the pick was made, and stays
    /// until a retry succeeds or another pick is made. People shows no failure, and no row changes height.
    func testARefusedPickShowsOnceWhereItWasMadeUntilARetrySucceeds() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        wakes.record(hourly, supported: true, for: own.id)
        let people = SheetHost(panel(social, room: room(), wakes: wakes), size: size)
        try await until { people.labels.contains(self.other.name) }
        let peerRow = try people.action(other.name).frame.minY

        server.routes["PUT " + path] = { _ in (500, #"{"error":"failed"}"#) }
        await wakes.choose(.all, for: [own.id], from: .room(own.id), social: social)
        people.settle()
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .roundup(.hour), "The confirmed choice is back")
        XCTAssertEqual(wakes.failure(at: .room(own.id)), .init(choice: .all, attempted: 1, failed: [own.id]))
        XCTAssertNil(wakes.failure(at: .sidebar(own.id)), "Only where the pick was made")
        XCTAssertFalse(people.labels.contains("Retry"), "People stays read-only")
        XCTAssertEqual(try people.action(other.name).frame.minY, peerRow, accuracy: 1, "No row moves")
        XCTAssertEqual(try element(own.name, in: people).accessibilityValueText,
                       "Messages from shared rooms: Mentions now, rest hourly")
        XCTAssertNil(social.errorMessage, "The failure stays in place, not in the window's alert")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(wakes.failure(at: .room(own.id)), "It stays until a retry or a new pick")

        // The header shows the failure and Retry before its pop-up.
        var retries = 0
        let header = SheetHost(SessionWakeHeaderControl(menu: try XCTUnwrap(wakes.menu(for: [own.id], social: social)),
                                                        shown: wakes.shown(own.id),
                                                        failure: wakes.failure(at: .room(own.id)),
                                                        choose: { _ in }, retry: { retries += 1 }),
                               size: CGSize(width: 480, height: 36))
        try header.press("Retry")
        XCTAssertEqual(retries, 1)

        routes(server, viewer: owner)
        server.hold("PUT " + path)
        let retry = Task { await wakes.retry(.room(own.id), social: social) }
        try await until { server.calls("PUT", self.path).count == 2 }
        XCTAssertNil(wakes.failure(at: .room(own.id)), "Retry clears the failure at once")
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all)
        server.release("PUT " + path)
        await retry.value
        XCTAssertEqual(server.calls("PUT", path).last?.body as NSDictionary?, ["mode": "all"], "The same choice again")
        XCTAssertNil(wakes.failure(at: .room(own.id)))

        // A failure from the sidebar clears when the same session is picked anywhere else.
        server.routes["PUT " + path] = { _ in (500, "{}") }
        await wakes.choose(.mentions, for: [own.id], from: .sidebar(own.id), social: social)
        XCTAssertNotNil(wakes.failure(at: .sidebar(own.id)))
        routes(server, viewer: owner)
        await wakes.choose(.mentions, for: [own.id], from: .room(own.id), social: social)
        XCTAssertNil(wakes.failure(at: .sidebar(own.id)))
        XCTAssertNil(wakes.failure(at: .room(own.id)))
    }

    /// A Team row changes every live session on its branch. Its menu says how many, ticks nothing when they
    /// differ and says so, and a pick refused for some says how many changed and retries only the others.
    func testATeamPickNamesItsSessionsAndRetriesOnlyTheOnesThatFailed() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let docs = "session:docs", tests = "session:tests"
        let live = [badges,
                    LiveSession(id: docs, harness: .claudeCode, folder: "cowchat", branch: "chad/release-train",
                                startedAt: .distantPast),
                    LiveSession(id: tests, harness: .codex, folder: "cowchat", branch: "chad/release-train",
                                startedAt: .distantPast)]
        let ids = SessionWakes.editable([own.id, docs, tests], live: live)
        XCTAssertEqual(ids, [own.id, docs, tests])
        let wakes = SessionWakes()
        wakes.record(.init(mode: "all"), supported: true, for: own.id)
        wakes.record(.init(mode: "mentions"), supported: true, for: docs)
        wakes.record(.init(mode: "mentions"), supported: true, for: tests)
        let mixed = try XCTUnwrap(wakes.menu(for: ids, social: social))
        XCTAssertEqual(mixed, SessionWakes.Menu(chosen: nil, inEffect: true, isEnabled: true, count: 3, differs: true))
        XCTAssertEqual(SessionWakeMenuItems.namedActions(mixed) { _ in }.first?.name,
                       "Messages from shared rooms (3 sessions): Mentions only")

        var failedOnce = false
        server.routes["PUT /social/v1/sessions/\(docs)/wake"] = { body in
            if !failedOnce {
                failedOnce = true
                return (500, "{}")
            }
            let json = try JSONSerialization.data(withJSONObject: ["wake": body, "supported": true] as [String: Any])
            return (200, String(decoding: json, as: UTF8.self))
        }
        let origin = SessionWakes.Origin.team("chad/cowchat/chad/release-train")
        await wakes.choose(.roundup(.thirty), for: ids, from: origin, social: social)
        let failure = try XCTUnwrap(wakes.failure(at: origin))
        XCTAssertEqual(failure.words, "Changed 2 of 3.")
        XCTAssertEqual(failure.failed, [docs])
        XCTAssertEqual(wakes.shown(tests), .choice(.roundup(.thirty)))
        XCTAssertEqual(wakes.menu(for: ids, social: social)?.differs, true)
        XCTAssertNil(wakes.failure(at: .sidebar(own.id)))

        await wakes.retry(origin, social: social)
        XCTAssertNil(wakes.failure(at: origin))
        XCTAssertEqual(server.calls("PUT", path).count, 1, "Retry doesn't send the one that changed again")
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/\(docs)/wake").count, 2)
        XCTAssertEqual(server.calls("PUT", "/social/v1/sessions/\(tests)/wake").count, 1)
        XCTAssertEqual(wakes.menu(for: ids, social: social),
                       SessionWakes.Menu(chosen: .roundup(.thirty), inEffect: true, isEnabled: true, count: 3))
    }

    /// A saved choice the listener isn't honouring stays ticked for its owner, under a line saying the session gets
    /// mentions only for now, and the header says the same.
    func testAChoiceTheListenerIsNotHonouringIsTickedButNotShownAsActive() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        wakes.record(.init(mode: "all"), supported: false, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social),
                       SessionWakes.Menu(chosen: .all, inEffect: false, isEnabled: true))
        XCTAssertEqual(wakes.shown(own.id), .mentionsForNow)
        server.hold("PUT " + path)
        let saving = Task { await wakes.choose(.roundup(.thirty), for: [own.id], from: .room(own.id), social: social) }
        try await until { !server.calls("PUT", self.path).isEmpty }
        XCTAssertEqual(wakes.shown(own.id), .mentionsForNow, "While it saves, still what it gets")
        server.release("PUT " + path)
        await saving.value
        wakes.record(.init(mode: "mentions"), supported: false, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.inEffect, true, "Mentions is what it gets")
        XCTAssertEqual(wakes.shown(own.id), .choice(.mentions))
        wakes.record(.init(mode: "all"), supported: true, for: own.id)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.inEffect, true)
        XCTAssertNil(wakes.menu(for: [own.id, "never-read"], social: social)?.chosen)
    }

    /// A read that started before a save of the same session finished can't put the old choice back, whether it is
    /// the session's own read or Team's, and a Team poll that failed changes nothing.
    func testAnOldReadCannotUndoAConfirmedChoice() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let wakes = SessionWakes()
        server.routes["GET " + path] = { _ in (200, #"{"wake":{"mode":"mentions"},"supported":true}"#) }
        server.hold("GET " + path)
        let read = Task { await wakes.refresh(own.id, social: social) }
        try await until { !server.calls("GET", self.path).isEmpty }
        await wakes.choose(.all, for: [own.id], from: .room(own.id), social: social)
        server.release("GET " + path)
        await read.value
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all, "The slow read is dropped")

        let started = wakes.readTicket
        await wakes.choose(.roundup(.hour), for: [own.id], from: .room(own.id), social: social)
        let old = [TeamPerson(account: owner, sessions: [
            TeamSession(id: own.id, folder: "cowchat", branch: "chad/inbox-badges", state: "idle", startedAt: "",
                        room: nil, pullRequest: nil, wake: .init(mode: "all"), supported: true)
        ])]
        wakes.receive(team: old, viewer: owner.id, readSince: started)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .roundup(.hour), "Team's older reply is dropped")
        wakes.receive(team: old, viewer: owner.id, readSince: wakes.readTicket)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all, "A reply after the save is kept")
    }

    /// The workspace feeds Team's reply only when Team's poll succeeded.
    func testAFailedTeamPollAfterAChangeKeepsTheChange() async throws {
        let server = AccountServer()
        defer { server.close() }
        routes(server, viewer: owner)
        let claudeRoom = #"{"room_id":"r-badges","name":"inbox-badges","owner_id":"chad","kind":"session","session":{"agent_id":"session:badges","harness":"claude","folder":"cowchat","branch":"chad/inbox-badges","started_at":"2026-12-14T08:00:00Z"}}"#
        server.routes["GET /social/v1/rooms"] = { _ in (200, #"{"rooms":[\#(claudeRoom)]}"#) }
        server.routes["GET /social/v1/inbox"] = { _ in (200, #"{"items":[]}"#) }
        server.routes["GET /social/v1/team"] = { _ in
            (200, #"{"sharing":true,"people":[{"account":{"id":"chad","handle":"chad","display_name":"Chad DePue"},"sessions":[{"id":"session:badges","folder":"cowchat","branch":"chad/inbox-badges","state":"idle","started_at":"2026-12-14T08:00:00Z","room":null,"pull_request":null,"wake":{"mode":"mentions"},"supported":true}]}]}"#)
        }
        let workspace = try AccountWorkspace.make(server: server,
                                                  credentials: try .signedIn(owner, endpoint: server.endpoint), test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        await workspace.social.refresh()
        try await until { !workspace.liveSessions.sessions.isEmpty }
        await workspace.refreshPages()
        XCTAssertTrue(workspace.team.isLoaded)
        XCTAssertEqual(workspace.wakeMenu(for: [own.id])?.chosen, .mentions)
        await workspace.sessionWakes.choose(.all, for: [own.id], from: .room(own.id), social: workspace.social)
        server.routes["GET /social/v1/team"] = { _ in (500, #"{"error":"down"}"#) }
        await workspace.refreshPages()
        XCTAssertEqual(workspace.wakeMenu(for: [own.id])?.chosen, .all, "The failed poll's old people are not read again")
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
            let saving = Task { await wakes.choose(.all, for: [own.id], from: .room(own.id), social: social) }
            try await until { !server.calls("PUT", self.path).isEmpty }
            if change == "clear" {
                wakes.clear()
            } else {
                server.routes["POST /social/v1/logout"] = { _ in (200, #"{"ok":true}"#) }
                await social.signOut()
            }
            server.release("PUT " + path)
            await saving.value
            XCTAssertNil(wakes.failure(at: .room(own.id)), change)
            XCTAssertNil(wakes.savingChoice(for: own.id), change)
            XCTAssertNil(wakes.readings[own.id], change)
        }
    }

    /// Reading a session's choice asks the server at most once in a while, and Team's and People's replies bring the
    /// person's own sessions and none of a teammate's.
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

        let team = [TeamPerson(account: owner, sessions: [
            TeamSession(id: own.id, folder: "cowchat", branch: "chad/inbox-badges", state: "idle", startedAt: "",
                        room: nil, pullRequest: nil, wake: .init(mode: "mentions"), supported: true)
        ]), TeamPerson(account: peer, sessions: [
            TeamSession(id: other.id, folder: "cowchat", branch: "ryan/sidebar-search", state: "idle", startedAt: "",
                        room: nil, pullRequest: nil, wake: .init(mode: "all"), supported: true)
        ])]
        wakes.receive(team: team, viewer: owner.id, readSince: wakes.readTicket)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .mentions)
        XCTAssertNil(wakes.readings[other.id])
        wakes.receive(participants: room(.init(mode: "all")), viewer: owner.id, readSince: wakes.readTicket)
        XCTAssertEqual(wakes.menu(for: [own.id], social: social)?.chosen, .all)
        XCTAssertNil(wakes.readings[other.id])
    }

    /// The person's own Team rows and session cells list the choices as named actions, the right-click menu's for a
    /// screen reader. A refused pick from a Team row takes its repo line, and one from a cell takes its time slot, so
    /// neither changes height.
    func testOwnRowsAndCellsOfferTheChoicesAndShowTheirOwnFailureInPlace() throws {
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
                       names.map { $0.hasSuffix("Mentions now, rest hourly") ? $0 + ", chosen" : $0 })
        let every = try XCTUnwrap(try element(label, in: row).accessibilityCustomActions()?.last)
        XCTAssertTrue(every.handler?() ?? false)
        XCTAssertEqual(picked, [.all])
        let teammate = SheetHost(TeamRow(branch: branch, opens: false) {}, size: CGSize(width: 600, height: 70))
        XCTAssertTrue(teammate.labels.isEmpty, "A teammate's row that opens nothing is not a button")
        let saving = SessionWakes.Menu(chosen: .all, inEffect: true, isEnabled: false)
        XCTAssertTrue(SessionWakeMenuItems.namedActions(saving) { _ in }.isEmpty, "No pick while one saves")

        var retries = 0
        let failure = SessionWakes.Failure(choice: .all, attempted: 3, failed: ["a"])
        let failed = SheetHost(TeamRow(branch: branch, opens: true, wakeMenu: menu, wakeFailure: failure,
                                       retryWake: { retries += 1 }) {}
            .frame(width: TeamPage.columnWidth), size: CGSize(width: TeamPage.columnWidth, height: TeamRow.height))
        XCTAssertEqual(failed.labels.filter { $0 == "Retry" }.count, 1, "One Retry, over the repo line")
        try failed.press("Retry")
        XCTAssertEqual(retries, 1)
        try failed.perform("Retry: Changed 2 of 3.", on: label)
        XCTAssertEqual(retries, 2, "A screen reader reaches Retry through the row")
        retries = 1
        XCTAssertEqual(NSHostingView(rootView: TeamRow(branch: branch, opens: true, wakeFailure: failure) {}
            .frame(width: TeamPage.columnWidth)).fittingSize.height, TeamRow.height, accuracy: 1)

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
        }.frame(width: 264), size: CGSize(width: 264, height: 36))
        XCTAssertEqual(failedCell.view.fittingSize.height, 36, accuracy: 1, "The cell stays one line")
        let retry = try failedCell.action("Retry")
        XCTAssertGreaterThan(retry.frame.minX, 264 - 10 - 60, "In the end slot")
        try failedCell.press("Retry")
        XCTAssertEqual(retries, 2)
    }

    #if DEBUG
    /// The failure scenes fail their first save before it reaches the server, and the others save as a pick does.
    func testOnlyTheFailureScenesFailTheirSave() async throws {
        for scene in DebugScreens.FeedScene.allCases {
            do {
                try await scene.beforeWakeSave()
                XCTAssertFalse(scene.failsFirstSave, scene.rawValue)
            } catch {
                XCTAssertTrue(scene.failsFirstSave, scene.rawValue)
            }
        }
        XCTAssertEqual(DebugScreens.FeedScene.allCases.filter(\.failsFirstSave),
                       [.wakeError, .teamError, .teamPartial, .sidebarError])
    }

    /// The remove capture asks about Ryan's long session, naming it whole.
    func testTheRemoveCaptureAsksAboutTheLongSession() async throws {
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
        XCTAssertEqual(RoomPeopleList(room: people, viewerID: owner.id, bots: []).removalQuestion(for: long),
                       "Remove sidebar-search-keyboard-shortcuts (@ryan) from mac-launch?")
        let host = SheetHost(panel(social, room: people).environment(\.debugFeedScene, .remove), size: size)
        try await until { host.labels.contains(long.name) }
        host.settle(for: 0.5)
        XCTAssertTrue(server.calls("DELETE", "/social/v1/rooms/room/agents/session:keys").isEmpty)
        let sheet = try XCTUnwrap(host.sheetTexts, "The confirmation")
        XCTAssertTrue(sheet.contains("Remove sidebar-search-keyboard-shortcuts (@ryan) from mac-launch?"), "\(sheet)")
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
        await wakes.choose(.all, for: SessionWakes.editable([session.id], live: live.sessions),
                           from: .room(session.id), social: social, participants: people)
        XCTAssertNil(wakes.failure(at: .room(session.id)))
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.mode, "all")
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.setBy, "owner")
    }
    #endif
}
