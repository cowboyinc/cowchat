import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

@MainActor
final class SessionWakeTests: XCTestCase {
    private let owner = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let peer = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")
    private let own = SocialAgent(id: "session:badges", ownerId: "chad", name: "inbox-badges", discoverable: false)
    private let other = SocialAgent(id: "session:search", ownerId: "ryan", name: "sidebar-search", discoverable: false)
    private let path = "/social/v1/sessions/session:badges/wake"
    private let size = CGSize(width: RoomPeoplePanel.width, height: 540)
    private let mentions = "Only when mentioned"
    private let roundup = "Mentions and roundup"
    private let all = "Every message"

    private func room(_ wake: SocialWake = .init(mode: "mentions"), supported: Bool = true,
                      id: String = "room") -> SocialParticipants {
        SocialParticipants(roomId: id, name: "mac-launch", ownerId: owner.id, historyPolicy: "full",
                           encrypted: false, slackConnected: false, members: [owner, peer], agents: [own, other],
                           sessionWakes: [
                            own.id: .init(harness: "claude", wake: wake, supported: supported),
                            other.id: .init(harness: "codex", wake: .init(mode: "all"), supported: true)
                           ])
    }

    private func store(_ server: AccountServer, viewer: SocialAccount? = nil) async throws -> SocialStore {
        let viewer = viewer ?? owner
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":[],"session_wake":1}"#) }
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
        let social = SocialStore(endpoint: server.endpoint,
                                 credentials: try AccountCredentials.signedIn(viewer, endpoint: server.endpoint),
                                 session: server.session, hostedCredentialFile: .temporary())
        await social.refresh()
        XCTAssertTrue(social.sessionWakeSupported)
        return social
    }

    private func panel(_ social: SocialStore, room: SocialParticipants, bound: Bool = false,
                       live: Bool = true) -> RoomPeoplePanel {
        let mine = room.agents.filter { $0.ownerId == social.account?.id }.map {
            LiveSession(id: $0.id, harness: .claudeCode, folder: "cowchat", branch: $0.name, startedAt: .distantPast)
        }
        return RoomPeoplePanel(social: social, roomID: room.roomId, participants: room, sessions: live ? mine : [],
                               roomSessionID: bound ? own.id : nil, reload: { _ in room })
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for the panel", file: file, line: line)
    }

    private func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let control = view as? T { return [control] }
        return view.subviews.flatMap { controls(type, in: $0) }
    }

    private func action(_ label: String, in host: SheetHost<RoomPeoplePanel>) throws -> AccessibleActionOverlay.ActionView {
        try XCTUnwrap(controls(AccessibleActionOverlay.ActionView.self, in: host.view).first { $0.label == label })
    }

    func testOnlyLiveOwnedSupportedKnownChoicesAreEditable() {
        for (mode, minutes, summary) in [("mentions", nil, "Mentions"), ("roundup", 15, "Mentions + 15m"),
                                         ("roundup", 30, "Mentions + 30m"), ("roundup", 60, "Mentions + 1h"),
                                         ("all", nil, "Every message")] as [(String, Int?, String)] {
            let wake = SocialWake(mode: mode, roundupMinutes: minutes, setBy: "session", setAt: "earlier")
            var list = RoomPeopleList(room: room(wake), viewerID: owner.id, bots: [],
                                      liveIDs: [own.id, other.id], wakeEditingAvailable: true)
            XCTAssertEqual(list.editableWake(of: own)?.summary, summary)
            XCTAssertEqual(list.wake(of: own), summary)
            XCTAssertTrue(list.canRemove(other))
            XCTAssertNil(list.editableWake(of: other))
            list.liveIDs.remove(own.id)
            XCTAssertNil(list.editableWake(of: own))
            let unsupported = RoomPeopleList(room: room(wake, supported: false), viewerID: owner.id, bots: [],
                                             liveIDs: [own.id], wakeEditingAvailable: true)
            XCTAssertEqual(unsupported.wake(of: own), "Mentions")
            XCTAssertNil(unsupported.editableWake(of: own))
        }
        for wake in [SocialWake(mode: "future"), .init(mode: "roundup"), .init(mode: "roundup", roundupMinutes: 10),
                     .init(mode: "all", roundupMinutes: 30), .init(mode: "mentions", roundupMinutes: 15)] {
            let list = RoomPeopleList(room: room(wake), viewerID: owner.id, bots: [],
                                      liveIDs: [own.id], wakeEditingAvailable: true)
            XCTAssertNil(list.editableWake(of: own))
            XCTAssertEqual(list.wake(of: own), "Unavailable")
        }
    }

    func testBackCancelsAndSpaceChoosesOneRowWithoutTakingReturn() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room()), size: size)
        try host.press(own.name)
        try await until { host.labels.contains("Save") }
        XCTAssertFalse(try host.action("Save").isEnabled)
        XCTAssertTrue(host.labels.contains("Remove"))
        XCTAssertEqual(try action(mentions, in: host).accessibilityValue() as? String, "Selected")
        for title in [mentions, roundup, all] {
            XCTAssertEqual(try host.action(title).frame.height, 44, accuracy: 1)
            XCTAssertTrue(try action(title, in: host).acceptsFirstResponder)
        }
        let row = try action(all, in: host)
        XCTAssertTrue(host.window.makeFirstResponder(row))
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: host.window.windowNumber, context: nil, characters: " ",
                                                   charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        host.window.firstResponder?.keyDown(with: space)
        host.settle()
        XCTAssertEqual(row.accessibilityValue() as? String, "Selected")
        XCTAssertEqual(try action(mentions, in: host).accessibilityValue() as? String, "Not selected")
        XCTAssertTrue(try host.action("Save").isEnabled)
        XCTAssertFalse(host.pressReturn())
        try host.press(mentions)
        host.settle()
        XCTAssertFalse(try host.action("Save").isEnabled)
        try host.press(roundup)
        host.settle()
        try host.press("Back")
        host.settle()
        try host.press(own.name)
        host.settle()
        XCTAssertFalse(try host.action("Save").isEnabled)
        XCTAssertEqual(try action(mentions, in: host).accessibilityValue() as? String, "Selected")
        XCTAssertTrue(controls(NSSegmentedControl.self, in: host.view).isEmpty)
        XCTAssertTrue(server.calls("PUT", path).isEmpty)
    }

    func testAllIntervalsUseOneControlAndSendOnlyTheOwnerChoice() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room(), bound: true), size: size)
        let label = "Wake in shared rooms"
        try await until { host.labels.contains(label) }
        XCTAssertFalse(host.labels.contains(own.name))
        for (index, minutes) in [15, 30, 60].enumerated() {
            try host.press(label)
            host.settle()
            XCTAssertFalse(host.labels.contains("Remove"))
            try host.press(roundup)
            host.settle()
            let controls = controls(NSSegmentedControl.self, in: host.view)
            XCTAssertEqual(controls.count, 1)
            let control = try XCTUnwrap(controls.first)
            XCTAssertEqual((0..<control.segmentCount).map { control.label(forSegment: $0) }, ["15 min", "30 min", "1 hour"])
            XCTAssertEqual(control.selectedSegment, 2)
            let frame = control.convert(control.bounds, to: nil)
            XCTAssertLessThan(frame.midY, try host.action(roundup).frame.minY)
            XCTAssertGreaterThan(frame.midY, try host.action(all).frame.maxY)
            control.selectedSegment = index
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
            host.settle()
            try host.press("Save")
            try await until { host.labels.contains(label) }
            let calls = server.calls("PUT", path)
            XCTAssertEqual(calls.count, index + 1)
            let call = try XCTUnwrap(calls.last)
            XCTAssertEqual(call.key, "csoc_device")
            XCTAssertEqual(call.body as NSDictionary, ["mode": "roundup", "roundup_minutes": minutes])
            XCTAssertNil(social.errorMessage)
        }
    }

    func testRoomOwnerCanRemoveAPeerButOnlyTheSessionOwnerCanEdit() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room()), size: size)
        try host.press(other.name)
        host.settle()
        XCTAssertEqual(Set(host.labels), ["Back", "Remove"])
        let member = try await store(server, viewer: peer)
        let theirs = SheetHost(panel(member, room: room()), size: size)
        XCTAssertFalse(theirs.labels.contains(own.name))
        try theirs.press(other.name)
        try await until { theirs.labels.contains("Save") }
        try theirs.press(mentions)
        theirs.settle()
        let peerPath = "/social/v1/sessions/session:search/wake"
        server.routes["PUT " + peerPath] = { _ in (200, #"{"wake":{"mode":"mentions"},"supported":true}"#) }
        try theirs.press("Save")
        try await until { theirs.labels.contains(self.other.name) }
        XCTAssertEqual(server.calls("PUT", peerPath).map { $0.body as NSDictionary }, [["mode": "mentions"]])
        XCTAssertTrue(server.calls("PUT", path).isEmpty)
        let ownRoom = SheetHost(panel(member, room: room(), bound: true), size: size)
        XCTAssertFalse(ownRoom.labels.contains("Wake in shared rooms"))
    }

    func testDuplicateSaveFailureRetryAndRefreshedPeople() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        var current = room()
        var loads = 0
        let participants = RoomParticipants { _ in
            loads += 1
            return current
        }
        let session = LiveSession(id: own.id, harness: .claudeCode, folder: "repo", branch: "", startedAt: .distantPast)
        let host = SheetHost(WakePanel(social: social, people: participants, roomID: "room", sessions: [session]), size: size)
        try await until { host.labels.contains(self.own.name) }
        try host.press(own.name)
        try await until { host.labels.contains(self.all) }
        try host.press(all)
        host.settle()
        server.routes["PUT " + path] = { _ in (500, #"{"error":"failed"}"#) }
        server.hold("PUT " + path)
        try host.press("Save")
        try host.press("Save")
        try await until { server.calls("PUT", self.path).count == 1 }
        host.settle()
        for title in ["Back", "Remove", mentions, roundup, all, "Save"] {
            XCTAssertFalse(try host.action(title).isEnabled, title)
        }
        server.release("PUT " + path)
        try await until { host.labels.contains("Retry") }
        XCTAssertTrue(try host.action("Retry").isEnabled)
        XCTAssertNil(social.errorMessage)
        XCTAssertEqual(loads, 1)
        current = room(.init(mode: "all"))
        server.routes["PUT " + path] = { _ in (200, #"{"wake":{"mode":"all","set_by":"owner"},"supported":true}"#) }
        try host.press("Retry")
        try await until { host.labels.contains(self.own.name) }
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(participants["room"]?.sessionWakes?[own.id]?.wake.mode, "all")
        XCTAssertEqual(server.calls("PUT", path).map { $0.body as NSDictionary }, [["mode": "all"], ["mode": "all"]])
        try host.press(own.name)
        host.settle()
        XCTAssertFalse(try host.action("Save").isEnabled)
    }

    func testLateRepliesCannotChangeAnotherRoomSessionOrAccount() async throws {
        for change in ["room", "session", "heartbeat", "account"] {
            let server = AccountServer()
            defer { server.close() }
            let social = try await store(server)
            let host = SheetHost(panel(social, room: room()), size: size)
            try host.press(own.name)
            try await until { host.labels.contains(self.all) }
            try host.press(all)
            host.settle()
            if change != "room" { server.routes["PUT " + path] = { _ in (500, "{}") } }
            server.hold("PUT " + path)
            try host.press("Save")
            try await until { !server.calls("PUT", self.path).isEmpty }
            switch change {
            case "room":
                host.view.rootView = panel(social, room: room(id: "other"))
            case "session":
                let replacement = SocialAgent(id: "session:new", ownerId: owner.id, name: own.name, discoverable: false)
                let updated = SocialParticipants(roomId: "room", name: "mac-launch", ownerId: owner.id,
                                                 historyPolicy: "full", encrypted: false, slackConnected: false,
                                                 members: [owner], agents: [replacement],
                                                 sessionWakes: [replacement.id: .init(harness: "claude",
                                                                                    wake: .init(mode: "mentions"),
                                                                                    supported: true)])
                host.view.rootView = panel(social, room: updated)
            case "heartbeat":
                host.view.rootView = panel(social, room: room(supported: false))
            default:
                server.routes["POST /social/v1/logout"] = { _ in (200, #"{"ok":true}"#) }
                await social.signOut()
            }
            host.settle()
            server.release("PUT " + path)
            try await until { !social.busy }
            host.settle()
            XCTAssertNil(social.errorMessage, change)
            XCTAssertFalse(host.labels.contains("Retry"), change)
            XCTAssertFalse(host.labels.contains("Save"), change)
            if change == "room" || change == "session" {
                try host.press(own.name)
                host.settle()
                XCTAssertFalse(try host.action("Save").isEnabled)
                XCTAssertEqual(try action(mentions, in: host).accessibilityValue() as? String, "Selected")
            }
            if change == "heartbeat" { XCTAssertEqual(Set(host.labels), ["Back", "Remove"]) }
            if change == "account" { XCTAssertTrue(host.labels.isEmpty) }
        }
    }

    func testCachedPeopleStayReadOnlyUntilARefreshConfirmsSupport() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let room = room()
        var reachable = false
        let host = SheetHost(RoomPeoplePanel(social: social, roomID: room.roomId, participants: room,
                                             sessions: [.init(id: own.id, harness: .claudeCode, folder: "app",
                                                              branch: "main", startedAt: .distantPast)],
                                             roomSessionID: own.id, refreshInterval: .milliseconds(100),
                                             reload: { _ in reachable ? room : nil }), size: size)
        let label = "Wake in shared rooms"
        host.settle()
        XCTAssertFalse(host.labels.contains(label))
        reachable = true
        try await until { host.labels.contains(label) }
        try host.press(label)
        try await until { host.labels.contains("Save") }
        reachable = false
        try await until { !host.labels.contains("Save") }
        XCTAssertFalse(host.labels.contains("Back"))
        reachable = true
        try await until { host.labels.contains(label) }
        XCTAssertFalse(host.labels.contains("Save"))
    }

    #if DEBUG
    func testEachEditorCaptureOpensWithItsChoiceAndActions() async throws {
        for scene in DebugScreens.FeedScene.allCases.filter(\.opensWakeEditor) {
            let server = AccountServer()
            defer { server.close() }
            let social = try await store(server)
            let host = SheetHost(panel(social, room: room()).environment(\.debugFeedScene, scene), size: size)
            let button = scene == .wakeError ? "Retry" : "Save"
            try await until { host.labels.contains(button) && (scene != .wakeAll || social.busy) }
            host.settle()
            let selected = controls(AccessibleActionOverlay.ActionView.self, in: host.view)
                .filter { $0.accessibilityValue() as? String == "Selected" }.map(\.label)
            XCTAssertEqual(selected, [scene == .wakeDefault ? mentions : scene == .wakeAll ? all : roundup])
            let intervals = controls(NSSegmentedControl.self, in: host.view)
            XCTAssertEqual(intervals.map(\.selectedSegment), selected == [roundup] ? [1] : [])
            XCTAssertEqual(try host.action(button).isEnabled, scene == .wakeRoundup || scene == .wakeError)
            for name in ["Back", mentions, roundup, all, "Remove"] {
                XCTAssertEqual(try host.action(name).isEnabled, scene != .wakeAll)
            }
            XCTAssertTrue(server.calls("PUT", path).isEmpty)
            if scene == .wakeError {
                try host.press("Retry")
                try await until { host.labels.contains(self.own.name) }
                XCTAssertEqual(server.calls("PUT", path).first?.body as NSDictionary?, ["mode": "roundup", "roundup_minutes": 30])
            }
        }
    }

    /// The companion script starts the real waiter and checks that this save releases the pending post.
    func testSaveReleasesARunningWaitersRoundup() async throws {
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
        let host = SheetHost(WakePanel(social: social, people: people, roomID: roomID, sessions: live.sessions), size: size)
        try await until { host.labels.contains(live.name(of: session)) }
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.supported, true)
        try host.press(live.name(of: session))
        try await until { host.labels.contains(self.all) }
        XCTAssertFalse(try host.action("Save").isEnabled)
        let interval = try XCTUnwrap(controls(NSSegmentedControl.self, in: host.view).first)
        XCTAssertEqual(interval.selectedSegment, 2)
        try host.press(all)
        host.settle()
        XCTAssertTrue(controls(NSSegmentedControl.self, in: host.view).isEmpty)
        try host.press("Save")
        try await until { host.labels.contains(live.name(of: session)) }
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.mode, "all")
        XCTAssertEqual(people[roomID]?.sessionWakes?[session.id]?.wake.setBy, "owner")
    }
    #endif

    func testLosingHeartbeatCapabilityOrLiveSessionRemovesControlsAndDropsDraft() async throws {
        let server = AccountServer()
        defer { server.close() }
        let social = try await store(server)
        let host = SheetHost(panel(social, room: room()), size: size)
        try host.press(own.name)
        try await until { host.labels.contains(self.all) }
        try host.press(all)
        host.settle()
        XCTAssertTrue(try host.action("Save").isEnabled)
        for updated in [panel(social, room: room(supported: false)), panel(social, room: room(), live: false),
                        panel(social, room: room(.init(mode: "future")))] {
            host.view.rootView = updated
            host.settle()
            XCTAssertEqual(Set(host.labels), ["Back", "Remove"])
            host.view.rootView = panel(social, room: room())
            host.settle()
            XCTAssertFalse(try host.action("Save").isEnabled)
        }
        for reply in [#"{"providers":[]}"#, #"{"providers":[],"session_wake":2}"#] {
            server.routes["GET /social/v1/capabilities"] = { _ in (200, reply) }
            await social.refresh()
            host.settle()
            XCTAssertEqual(Set(host.labels), ["Back", "Remove"])
        }
        XCTAssertTrue(server.calls("PUT", path).isEmpty)
    }
}

private struct WakePanel: View {
    @ObservedObject var social: SocialStore
    @ObservedObject var people: RoomParticipants
    let roomID: String
    let sessions: [LiveSession]

    var body: some View {
        RoomPeoplePanel(social: social, roomID: roomID, participants: people[roomID], sessions: sessions,
                        reload: { await people.refresh($0, requireFresh: true) })
    }
}
