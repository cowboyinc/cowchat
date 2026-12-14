import XCTest
@testable import CowchatKit

/// `MentionResolver`: the @ words of a message in an account room, as the mentions the server takes.
final class MentionResolverTests: XCTestCase {
    private let chad = SocialAccount(id: "chad", handle: "chad-depue", displayName: "Chad DePue")
    private let patrick = SocialAccount(id: "patrick", handle: "pmandia", displayName: "Patrick Mandia")
    private let patricia = SocialAccount(id: "patricia", handle: "patricia", displayName: "Patrick Lane")
    private let renzo = SocialAccount(id: "renzo", handle: "renzo", displayName: "Renzo Bianchi")
    private let nico = SocialAccount(id: "nico", handle: "patrick", displayName: "Nico Park")

    private func bot(_ id: String, _ name: String, owner: String = "renzo") -> SocialAgent {
        SocialAgent(id: id, ownerId: owner, name: name, discoverable: true)
    }

    private func session(_ id: String, _ name: String, owner: String = "renzo") -> SocialAgent {
        SocialAgent(id: id, ownerId: owner, name: name, discoverable: false)
    }

    func testAHandleWinsOverAFirstName() {
        let resolver = MentionResolver(people: [chad, patrick, nico], agents: [], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@patrick can you look"), ["account:nico"], "Nico's handle is patrick")
        XCTAssertEqual(resolver.mentions(in: "@pmandia can you look"), ["account:patrick"])
        XCTAssertEqual(resolver.mentions(in: "@Chad-DePue"), ["account:chad"], "Handles compare without case")
    }

    func testAFirstNameNamesTheOnePersonWhoHasIt() {
        let resolver = MentionResolver(people: [chad, patrick, renzo], agents: [], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@Renzo and @patrick"), ["account:renzo", "account:patrick"])
    }

    func testAFirstNameTwoPeopleShareNamesNeither() {
        let resolver = MentionResolver(people: [chad, patrick, patricia], agents: [], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@Patrick please"), [], "Patrick Mandia and Patrick Lane")
        XCTAssertEqual(resolver.mentions(in: "@pmandia please"), ["account:patrick"], "Their handles still work")
        XCTAssertEqual(resolver.mentions(in: "@patricia please"), ["account:patricia"])
    }

    func testTheViewersOwnFirstNameIsSomeoneElses() {
        let other = SocialAccount(id: "chad-2", handle: "chadwick", displayName: "Chad Smith")
        let resolver = MentionResolver(people: [chad, other], agents: [], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@Chad"), ["account:chad-2"])
    }

    func testASessionRoomNameWithAHyphen() {
        let resolver = MentionResolver(people: [chad, renzo],
                                       agents: [session("s1", "fix-2"), session("s2", "cowchat-ios"), bot("b1", "Renzo_bot")],
                                       viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@fix-2 and @Cowchat-iOS, then @renzo_bot"), ["s1", "s2", "b1"])
        XCTAssertEqual(resolver.mentions(in: "@fix please"), [], "Only the whole word")
    }

    func testAMentionAtTheEndOfASentence() {
        let resolver = MentionResolver(people: [chad, renzo], agents: [session("s1", "fix-2")], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "Thanks @renzo."), ["account:renzo"])
        XCTAssertEqual(resolver.mentions(in: "Over to @fix-2."), ["s1"])
        XCTAssertEqual(resolver.mentions(in: "Is that right, @renzo?"), ["account:renzo"])
        XCTAssertEqual(resolver.mentions(in: "@renzo! @fix-2, (@renzo) @renzo:"), ["account:renzo", "s1"])
    }

    func testAnAtInAnEmailAddressIsNoMention() {
        let resolver = MentionResolver(people: [chad, renzo], agents: [session("s1", "example")], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "write to renzo@example.com"), [])
        XCTAssertEqual(resolver.mentions(in: "or renzo.bianchi@renzo"), [])
        XCTAssertEqual(MentionResolver.names(in: "mail a@b.co and @renzo"), ["renzo"])
    }

    func testTwoSessionsWithOneNameAreNeitherMentioned() {
        let resolver = MentionResolver(people: [], agents: [session("s1", "fix"), session("s2", "fix", owner: "chad")],
                                       viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@fix"), [])
    }

    func testEachTargetOnceInTheOrderNamed() {
        let resolver = MentionResolver(people: [chad, renzo], agents: [session("s1", "fix")], viewerID: "chad")
        XCTAssertEqual(resolver.mentions(in: "@fix then @renzo then @Renzo and @fix again"), ["s1", "account:renzo"])
    }

    func testParticipantsAndTheRoomsOwnSession() {
        let participants = SocialParticipants(roomId: "r", name: "fix", ownerId: "renzo", historyPolicy: "full",
                                              encrypted: false, slackConnected: false, members: [chad, renzo],
                                              agents: [bot("b1", "Renzo_bot")])
        let older = MentionResolver(participants: participants, viewerID: "chad", roomSession: session("s1", "fix"))
        XCTAssertEqual(older.mentions(in: "@fix and @Renzo_bot"), ["s1", "b1"],
                       "A 0.9.16 server lists only bots, and the room's own session is always admitted to it")
        XCTAssertEqual(MentionResolver(participants: nil, viewerID: "chad").mentions(in: "@renzo"), [])
    }

    // MARK: The participants kept for each room

    @MainActor
    func testParticipantsLoadOnceAndRefreshOnRequest() async {
        var served = 0
        let cache = RoomParticipants { roomID in
            served += 1
            return SocialParticipants(roomId: roomID, name: "fix", ownerId: "renzo", historyPolicy: "full", encrypted: false,
                                      slackConnected: false, members: [], agents: served > 1 ? [self.bot("b1", "late")] : [])
        }
        let first = await cache.load("r")
        let again = await cache.load("r")
        XCTAssertEqual(served, 1, "A kept list isn't loaded again")
        XCTAssertEqual(first?.agents.count, 0)
        XCTAssertEqual(again?.agents.count, 0)
        let refreshed = await cache.refresh("r")
        XCTAssertEqual(refreshed?.agents.map(\.name), ["late"])
        XCTAssertEqual(cache["r"]?.agents.map(\.name), ["late"])
        cache.clear()
        XCTAssertNil(cache["r"])
    }

    @MainActor
    func testAnOlderPollCannotMakeTheKeptListFreshAfterAFailedCheck() async throws {
        let kept = SocialParticipants(roomId: "r", name: "fix", ownerId: "renzo", historyPolicy: "full",
                                      encrypted: false, slackConnected: false, members: [renzo], agents: [])
        var delayed: CheckedContinuation<SocialParticipants, Never>?
        let cache = RoomParticipants(initial: kept) { _ in
            if delayed != nil { throw URLError(.notConnectedToInternet) }
            return await withCheckedContinuation { delayed = $0 }
        }
        let poll = Task { await cache.refresh("r", requireFresh: true) }
        for _ in 0..<100 where delayed == nil { try await Task.sleep(for: .milliseconds(10)) }
        let pending = try XCTUnwrap(delayed)
        let check = await cache.refresh("r", requireFresh: true)
        XCTAssertNil(check)
        pending.resume(returning: SocialParticipants(roomId: "r", name: "old", ownerId: "renzo", historyPolicy: "full",
                                                    encrypted: false, slackConnected: false, members: [], agents: []))
        let late = await poll.value
        XCTAssertNil(late)
        XCTAssertEqual(cache["r"]?.name, "fix")
    }

    @MainActor
    func testAFailedLoadKeepsTheListThereWas() async {
        var fails = false
        let cache = RoomParticipants { roomID in
            if fails { throw URLError(.notConnectedToInternet) }
            return SocialParticipants(roomId: roomID, name: "fix", ownerId: "renzo", historyPolicy: "full", encrypted: false,
                                      slackConnected: false, members: [self.renzo], agents: [])
        }
        _ = await cache.load("r")
        fails = true
        let kept = await cache.refresh("r")
        XCTAssertEqual(kept?.members.map(\.id), ["renzo"])
        let fresh = await cache.refresh("r", requireFresh: true)
        XCTAssertNil(fresh)
        XCTAssertEqual(cache["r"]?.members.map(\.id), ["renzo"])
        let other = await cache.load("other")
        XCTAssertNil(other)
    }
}
