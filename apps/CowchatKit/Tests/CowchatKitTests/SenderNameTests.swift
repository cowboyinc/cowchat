import XCTest
import CowchatKit

/// `SenderName`: who sent a message, and a room's agents, as the person viewing the room reads them. Chad views.
final class SenderNameTests: XCTestCase {
    private let chad = SocialAccount(id: "chad", handle: "chad", displayName: "Chad DePue")
    private let ryan = SocialAccount(id: "ryan", handle: "ryan", displayName: "Ryan Chan")
    private let cal = SocialAccount(id: "cal", handle: "cal", displayName: "Cal Fisher")

    /// The names on a server that stamps senders, unless `senderStamps` says it doesn't.
    private func names(_ members: [SocialAccount], own: [String: String] = [:], senderStamps: Bool = true) -> SenderName {
        SenderName(viewerID: "chad", members: members, ownAgentNames: own, senderStamps: senderStamps)
    }

    private func sender(_ names: SenderName, _ sentName: String, _ kind: MessageSenderKind?, account: String?,
                        agentID: String = "agent-1") -> String {
        names.sender(named: sentName, agentID: agentID, kind: kind, accountID: account)
    }

    // MARK: People

    func testAPersonIsNamedByTheirDisplayName() {
        let names = names([chad, ryan, cal])
        XCTAssertEqual(sender(names, "Ryan Chan", .person, account: "ryan"), "Ryan Chan")
        XCTAssertEqual(sender(names, "Chad DePue", .person, account: "chad"), "Chad DePue", "The viewer too")
        XCTAssertEqual(sender(names, "Ryan", .person, account: "ryan"), "Ryan Chan",
                       "The name the room has now, not the one the message was sent with")
    }

    func testAPersonTakesTheirHandleWhenAnotherMemberSharesTheirName() {
        let other = SocialAccount(id: "ryan-2", handle: "ryanc", displayName: "ryan chan")
        let names = names([chad, ryan, other])
        XCTAssertEqual(sender(names, "Ryan Chan", .person, account: "ryan"), "Ryan Chan @ryan")
        XCTAssertEqual(sender(names, "ryan chan", .person, account: "ryan-2"), "ryan chan @ryanc",
                       "Names compare without case")
        XCTAssertEqual(sender(names, "Chad DePue", .person, account: "chad"), "Chad DePue")
        XCTAssertEqual(names.person(ryan), "Ryan Chan @ryan")
    }

    // MARK: The viewer's own agents

    func testTheViewersOwnAgentIsNamedByItsRoomOrItsBot() {
        let names = names([chad, ryan])
        XCTAssertEqual(sender(names, "@chad/inbox-badges", .agent, account: "chad"), "inbox-badges",
                       "A session, by its room's name")
        XCTAssertEqual(sender(names, "@chad/Reviewer", .agent, account: "chad"), "Reviewer", "A bot, by its own name")
    }

    func testALiveSessionTakesItsRoomsNameOverTheSentOne() {
        let names = names([chad, ryan], own: ["session-1": "inbox-badges"])
        XCTAssertEqual(sender(names, "Claude · cowchat · @chad", .agent, account: nil, agentID: "session-1"),
                       "inbox-badges", "An older server's message, without the stamp")
        XCTAssertEqual(sender(names, "@chad/old-name", .agent, account: "chad", agentID: "session-1"), "inbox-badges",
                       "A room renamed after the message")
    }

    func testTheViewersOwnAgentNamedLikeAMemberKeepsItsHandle() {
        let names = names([chad, ryan], own: ["session-1": "ryan chan"])
        XCTAssertEqual(sender(names, "@chad/RYAN CHAN", .agent, account: "chad"), "@chad/RYAN CHAN",
                       "A bot named like a member, without case, never reads as them")
        XCTAssertEqual(sender(names, "@chad/Chad DePue", .agent, account: "chad"), "@chad/Chad DePue",
                       "Nor as the viewer")
        XCTAssertEqual(sender(names, "@chad/old-name", .agent, account: "chad", agentID: "session-1"), "@chad/old-name",
                       "A session whose room is named like a member keeps the name it was sent with")
        XCTAssertEqual(sender(names, "@chad/Reviewer", .agent, account: "chad"), "Reviewer", "Any other name stays bare")
        XCTAssertEqual(sender(names, "Ryan Chan", .person, account: "ryan"), "Ryan Chan", "The person keeps theirs")
        XCTAssertEqual(names.agent(SocialAgent(id: "bot-1", ownerId: "chad", name: "Ryan Chan", discoverable: false)),
                       "@chad/Ryan Chan")
        XCTAssertEqual(names.agent(SocialAgent(id: "session-1", ownerId: "chad", name: "x", discoverable: false)),
                       "@chad/ryan chan")
    }

    // MARK: Another person's agents

    func testAnotherMembersAgentIsNamedWithItsOwner() {
        let names = names([chad, ryan, cal])
        XCTAssertEqual(sender(names, "@ryan/sidebar-search", .agent, account: "ryan"), "Ryan's sidebar-search")
        XCTAssertEqual(sender(names, "@cal/Reviewer", .agent, account: "cal"), "Cal's Reviewer")
    }

    func testABotNamedLikeAPersonStillReadsAsItsOwners() {
        XCTAssertEqual(sender(names([chad, ryan]), "@ryan/Chad DePue", .agent, account: "ryan"), "Ryan's Chad DePue")
    }

    func testAnOwnersFirstNameGivesWayWhenAnotherMemberSharesIt() {
        let ryanLee = SocialAccount(id: "ryan-lee", handle: "rlee", displayName: "Ryan Lee")
        XCTAssertEqual(sender(names([chad, ryan, ryanLee]), "@ryan/sidebar-search", .agent, account: "ryan"),
                       "Ryan Chan's sidebar-search")
        let twin = SocialAccount(id: "ryan-2", handle: "ryanc", displayName: "Ryan Chan")
        XCTAssertEqual(sender(names([chad, ryan, twin]), "@ryan/sidebar-search", .agent, account: "ryan"),
                       "@ryan's sidebar-search")
    }

    // MARK: Anything else

    func testAMessageWithoutTheStampKeepsItsSentName() {
        let names = names([chad, ryan])
        XCTAssertEqual(sender(names, "Chad DePue · @chad", .person, account: nil), "Chad DePue · @chad",
                       "An older server")
        XCTAssertEqual(sender(names, "Guest: Dana", .person, account: nil), "Guest: Dana")
        XCTAssertEqual(sender(names, "@ryan/sidebar-search", .agent, account: nil), "@ryan/sidebar-search",
                       "A name alone never says whose an agent is")
    }

    func testASenderTheRoomDoesNotKnowKeepsItsSentName() {
        let names = names([chad, ryan])
        XCTAssertEqual(sender(names, "@dana/fix-reconnect", .agent, account: "dana"), "@dana/fix-reconnect",
                       "An owner who isn't a member")
        XCTAssertEqual(sender(names, "Dana Park", .person, account: "dana"), "Dana Park")
        XCTAssertEqual(sender(names, "Ryan Chan", nil, account: "ryan"), "Ryan Chan", "A kind this app doesn't know")
    }

    // MARK: A server that doesn't stamp senders

    /// A server that hasn't said it stamps senders may pass on the `sender_account_id` a client sent, so no message is
    /// named from it. Each keeps the name it was sent with, and the viewer's live session is still named by its room.
    func testWithoutTheServersStampsEveryMessageKeepsItsSentName() {
        let names = names([chad, ryan, cal], own: ["session-1": "inbox-badges"], senderStamps: false)
        XCTAssertEqual(sender(names, "Ryan", .person, account: "ryan"), "Ryan", "Not the member's name")
        XCTAssertEqual(sender(names, "Chad DePue", .person, account: "chad"), "Chad DePue")
        XCTAssertEqual(sender(names, "Ryan Chan", .person, account: "cal"), "Ryan Chan",
                       "A person who claims another's account isn't named as them")
        XCTAssertEqual(sender(names, "@ryan/sidebar-search", .agent, account: "ryan"), "@ryan/sidebar-search")
        XCTAssertEqual(sender(names, "@cal/Reviewer", .agent, account: "chad"), "@cal/Reviewer",
                       "Nor is an agent read as the viewer's own")
        XCTAssertEqual(sender(names, "Claude · cowchat · @chad", .agent, account: "chad", agentID: "session-1"),
                       "inbox-badges", "The viewer's live session, by its agent ID")
        XCTAssertFalse(SenderName(viewerID: "chad", members: [chad]).senderStamps, "Off unless the server said so")
    }

    // MARK: The participants' agents

    func testTheParticipantsAgentsAreNamedByTheSameRule() {
        let names = names([chad, ryan], own: ["session-1": "inbox-badges"])
        func agent(_ id: String, owner: String, _ name: String) -> String {
            names.agent(SocialAgent(id: id, ownerId: owner, name: name, discoverable: false))
        }
        XCTAssertEqual(agent("session-1", owner: "chad", "old-name"), "inbox-badges")
        XCTAssertEqual(agent("bot-1", owner: "chad", "Reviewer"), "Reviewer")
        XCTAssertEqual(agent("session-2", owner: "ryan", "sidebar-search"), "Ryan's sidebar-search")
        XCTAssertEqual(agent("bot-4", owner: "dana", "Helper"), "Helper", "An owner who isn't a member")
    }
}
