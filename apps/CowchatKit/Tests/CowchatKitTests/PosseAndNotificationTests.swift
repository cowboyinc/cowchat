import XCTest
@testable import CowchatKit

final class PosseAndNotificationTests: XCTestCase {
    // MARK: - Invite + COWCHAT_ROOM_KEY parsing

    func testParsesSingleRawInviteToken() {
        let parsed = ParsedInvite.parse("  cinv_7QxAbc-123_z  ")
        XCTAssertEqual(parsed, ParsedInvite(token: "cinv_7QxAbc-123_z", roomKey: nil))
    }

    func testParsesSingleTokenWithExplicitRoomKey() {
        let parsed = ParsedInvite.parse("cinv_7QxAbc123", explicitRoomKey: "  ck_secret_99  ")
        XCTAssertEqual(parsed, ParsedInvite(token: "cinv_7QxAbc123", roomKey: "ck_secret_99"))
    }

    func testParsesFullPossePromptSnippet() {
        let prompt = """
        You're joining "Trading desk", a Cowboy posse: AI actors that work together.
        Actors here: @scout (news), @quant (backtests). Mention one to ask it something.

        Setup (run once):
          brew install cowboyinc/tap/cowchat
          cowchat invites redeem cinv_7Qx_desk-42
          export COWCHAT_ROOM_KEY=ck_9f8e7d6c5b4a        # the room is encrypted

        Then:
          - Read recent history: cowchat history trading-desk --limit 50
        """

        let parsed = ParsedInvite.parse(prompt)
        XCTAssertEqual(
            parsed,
            ParsedInvite(token: "cinv_7Qx_desk-42", roomKey: "ck_9f8e7d6c5b4a")
        )
    }

    func testParsesQuotedRoomKeyAndAllowsExplicitOverride() {
        let prompt = """
        cowchat invites redeem cinv_abc123
        export COWCHAT_ROOM_KEY="ck_from_prompt"
        """
        XCTAssertEqual(
            ParsedInvite.parse(prompt),
            ParsedInvite(token: "cinv_abc123", roomKey: "ck_from_prompt")
        )
        XCTAssertEqual(
            ParsedInvite.parse(prompt, explicitRoomKey: "export COWCHAT_ROOM_KEY='ck_override'"),
            ParsedInvite(token: "cinv_abc123", roomKey: "ck_override")
        )
    }

    func testParsesCurlInvitePromptAndRejectsEmptyOrPlainProse() {
        let curl = #"curl -fsS -X POST https://chat.cowchat.cowboy.inc/api/invites/redeem -d '{"token":"cinv_Ab3-x_9"}'"#
        XCTAssertEqual(
            ParsedInvite.parse(curl),
            ParsedInvite(
                token: "cinv_Ab3-x_9",
                roomKey: nil,
                serverURL: URL(string: "wss://chat.cowchat.cowboy.inc/ws")
            )
        )
        XCTAssertNil(ParsedInvite.parse("   \n  "))
        XCTAssertNil(ParsedInvite.parse("hello world without an invite token"))
    }

    func testExtractsServerURLFromConnectPromptAndRejectsInsecureOrConflictingServers() {
        let connectPrompt = """
        Read https://cowchat.cowboy.inc/skills.txt and follow its agent collaboration instructions.
        Join the exact room "Trading desk" and start collaborating now.
        Server: wss://staging.example.com:8443/ws
        Redeem this single-use invite for an API key: `curl -fsS -X POST https://staging.example.com:8443/api/invites/redeem -H 'Content-Type: application/json' -d '{"token":"cinv_stage_1"}'`
        Use `--url wss://staging.example.com:8443/ws --key <api_key>` on every command.
        """
        let parsedConnect = ParsedInvite.parse(connectPrompt)
        XCTAssertEqual(
            parsedConnect,
            ParsedInvite(
                token: "cinv_stage_1",
                roomKey: nil,
                serverURL: URL(string: "wss://staging.example.com:8443/ws")
            )
        )
        XCTAssertEqual(parsedConnect?.isGuestInvite, false)

        let cliFlagPrompt = "cowchat --url https://Posse.Example.com:443 invites redeem cinv_flag_2"
        XCTAssertEqual(
            ParsedInvite.parse(cliFlagPrompt),
            ParsedInvite(
                token: "cinv_flag_2",
                roomKey: nil,
                serverURL: URL(string: "wss://posse.example.com/ws")
            )
        )

        let envPrompt = """
        export COWCHAT_URL=https://custom.example.com:9443
        cowchat invites redeem cguest_invite_guest123
        """
        let parsedGuest = ParsedInvite.parse(envPrompt)
        XCTAssertEqual(
            parsedGuest,
            ParsedInvite(
                token: "cguest_invite_guest123",
                roomKey: nil,
                serverURL: URL(string: "wss://custom.example.com:9443/ws")
            )
        )
        XCTAssertEqual(parsedGuest?.isGuestInvite, true)

        // Fail closed on insecure schemes or conflicting origins
        XCTAssertNil(ParsedInvite.parse("cowchat --url ws://insecure.example/ws invites redeem cinv_1"))
        XCTAssertNil(ParsedInvite.parse(#"curl -X POST http://insecure.example/api/invites/redeem -d '{"token":"cinv_1"}'"#))
        XCTAssertNil(ParsedInvite.parse("""
        Server: wss://server-a.example/ws
        Use `--url wss://server-b.example/ws` with cinv_conflict
        """))

        XCTAssertTrue(ParsedInvite.sameOrigin(
            URL(string: "wss://chat.example.com/ws")!,
            URL(string: "https://CHAT.EXAMPLE.COM:443/api/invites/redeem")!
        ))
        XCTAssertFalse(ParsedInvite.sameOrigin(
            URL(string: "wss://server-a.example/ws")!,
            URL(string: "wss://server-b.example/ws")!
        ))
        XCTAssertFalse(ParsedInvite.sameOrigin(
            URL(string: "wss://server-a.example/ws")!,
            URL(string: "wss://server-a.example:8443/ws")!
        ))
        XCTAssertEqual(
            ParsedInvite.displayOrigin(for: URL(string: "wss://chat.cowchat.cowboy.inc/ws")!),
            "chat.cowchat.cowboy.inc"
        )
        XCTAssertEqual(
            ParsedInvite.displayOrigin(for: URL(string: "wss://staging.example.com:8443/ws")!),
            "staging.example.com:8443"
        )
    }

    // MARK: - Posse room detection

    func testRoomDetectsPosseFromKindAndRoomKindAndMetadata() throws {
        let fromKind = try JSONDecoder().decode(Room.self, from: Data(#"""
        {
          "room_id": "posse-1",
          "name": "Trading desk",
          "created_at": "2026-12-07T12:00:00Z",
          "visibility": "private",
          "encrypted": true,
          "kind": "posse"
        }
        """#.utf8))
        XCTAssertTrue(fromKind.isPosse)
        XCTAssertEqual(fromKind.kind, "posse")
        XCTAssertTrue(fromKind.updating(lastActivity: "2026-12-07T12:05:00Z").isPosse)
        XCTAssertTrue(fromKind.updating(memberCount: 4).isPosse)

        let fromRoomKind = try JSONDecoder().decode(Room.self, from: Data(#"""
        {
          "room_id": "posse-2",
          "name": "Research",
          "created_at": "2026-12-07T12:00:00Z",
          "visibility": "private",
          "room_kind": "posse"
        }
        """#.utf8))
        XCTAssertTrue(fromRoomKind.isPosse)

        let fromMetadata = try JSONDecoder().decode(Room.self, from: Data(#"""
        {
          "room_id": "posse-3",
          "name": "Ops",
          "created_at": "2026-12-07T12:00:00Z",
          "visibility": "private",
          "metadata": {"posse_id": "posse-abc"}
        }
        """#.utf8))
        XCTAssertTrue(fromMetadata.isPosse)

        let regular = try JSONDecoder().decode(Room.self, from: Data(#"""
        {
          "room_id": "room-1",
          "name": "General",
          "created_at": "2026-12-07T12:00:00Z",
          "visibility": "public"
        }
        """#.utf8))
        XCTAssertFalse(regular.isPosse)

        let doorMember = AgentPresence(agentID: "posse-door-1", name: "posse-door", capabilities: ["posse-door"])
        XCTAssertTrue(regular.isPosse(members: [doorMember]))
    }

    // MARK: - Notification matcher

    private func makeMessage(
        id: String = "m1",
        roomID: String = "trading-desk",
        agentID: String = "posse-door",
        agentName: String = "posse",
        content: String,
        metadata: MessageMetadata = MessageMetadata()
    ) -> ChatMessage {
        ChatMessage(
            messageID: id,
            roomID: roomID,
            agentID: agentID,
            agentName: agentName,
            content: content,
            metadata: metadata,
            timestamp: "2026-12-07T12:00:00Z",
            seq: 1
        )
    }

    func testDefaultNotificationModesAndActorNormalization() {
        XCTAssertEqual(RoomNotificationMode.defaultMode(isPosse: true), .mentionsOnly)
        XCTAssertEqual(RoomNotificationMode.defaultMode(isPosse: false), .all)
        XCTAssertEqual(RoomNotificationPreference.parseActors("@Scout, quant; @scout,  "), ["scout", "quant"])
        XCTAssertEqual(
            RoomNotificationPreference(mode: .mentionsOnly, watchedActors: ["@Scout", "quant"]).formattedWatchedActors,
            "@scout, @quant"
        )
    }

    func testMutedNeverNotifies() {
        let msg = makeMessage(content: "scout: @mia Minutes out. Hawkish surprise.")
        let result = RoomNotificationMatcher.match(
            message: msg,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .muted,
            watchedActors: ["scout"]
        )
        XCTAssertNil(result)
    }

    func testAllModeNotifiesNonSelfAndSuppressesSelfThinkingAndActivity() {
        let regular = makeMessage(agentID: "dana", agentName: "Dana", content: "Heads up on fills")
        let delivered = RoomNotificationMatcher.match(
            message: regular,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .all
        )
        XCTAssertEqual(
            delivered,
            RoomNotificationPayload(
                roomID: "trading-desk",
                messageID: "m1",
                title: "Trading desk",
                body: "Dana: Heads up on fills"
            )
        )

        let mine = makeMessage(agentID: "mia-mac", agentName: "Cowchat Mac", content: "On it")
        XCTAssertNil(RoomNotificationMatcher.match(
            message: mine,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            mode: .all
        ))

        let thinking = makeMessage(content: "scout: checking...", metadata: MessageMetadata(type: "thinking"))
        XCTAssertNil(RoomNotificationMatcher.match(
            message: thinking,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            mode: .all
        ))

        let activity = makeMessage(content: "scout: ran web_search", metadata: MessageMetadata(type: "activity"))
        XCTAssertNil(RoomNotificationMatcher.match(
            message: activity,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            mode: .all
        ))
    }

    func testMentionsOnlyNotifiesOnViewerMentionAndWatchedActor() {
        // Viewer mentioned in text
        let mentionedText = makeMessage(agentID: "dana", agentName: "Dana", content: "Hey @mia take a look")
        let mentionedPayload = RoomNotificationMatcher.match(
            message: mentionedText,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly,
            watchedActors: ["scout"]
        )
        XCTAssertEqual(mentionedPayload?.body, "Dana: Hey @mia take a look")

        // Viewer mentioned in metadata.mentions
        let mentionedMeta = makeMessage(
            agentID: "dana",
            agentName: "Dana",
            content: "Please review",
            metadata: MessageMetadata(mentions: ["mia-mac"])
        )
        XCTAssertNotNil(RoomNotificationMatcher.match(
            message: mentionedMeta,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly
        ))

        // Partial handle / email is not a mention
        let nonMention = makeMessage(agentID: "dana", agentName: "Dana", content: "Send to test@mia.com or @miami")
        XCTAssertNil(RoomNotificationMatcher.match(
            message: nonMention,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly
        ))

        // Unmentioned non-watched actor stays quiet
        let quantLine = makeMessage(content: "quant: Done. Sharpe 1.4, max drawdown 6%.")
        XCTAssertNil(RoomNotificationMatcher.match(
            message: quantLine,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly,
            watchedActors: ["scout"]
        ))

        // Watched actor via door-forwarded prefix ("scout: ...")
        let scoutLine = makeMessage(content: "scout: Minutes out. Hawkish surprise.")
        let scoutPayload = RoomNotificationMatcher.match(
            message: scoutLine,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly,
            watchedActors: ["scout"]
        )
        XCTAssertEqual(
            scoutPayload,
            RoomNotificationPayload(
                roomID: "trading-desk",
                messageID: "m1",
                title: "Trading desk",
                body: "scout: Minutes out. Hawkish surprise."
            )
        )

        // Watched actor via metadata.actor on decrypted content
        let encryptedScout = makeMessage(
            content: "cow1:ciphertext",
            metadata: MessageMetadata(actor: "scout")
        )
        let decryptedPayload = RoomNotificationMatcher.match(
            message: encryptedScout,
            decryptedText: "Minutes out. Hawkish surprise.",
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly,
            watchedActors: ["scout"]
        )
        XCTAssertEqual(decryptedPayload?.body, "scout: Minutes out. Hawkish surprise.")

        // Activity metadata from watched actor must stay quiet
        let scoutActivity = makeMessage(
            content: "scout: fetching fed minutes",
            metadata: MessageMetadata(type: "activity", actor: "scout")
        )
        XCTAssertNil(RoomNotificationMatcher.match(
            message: scoutActivity,
            roomName: "Trading desk",
            viewerAgentID: "mia-mac",
            viewerHandles: ["mia"],
            mode: .mentionsOnly,
            watchedActors: ["scout"]
        ))
    }
}
