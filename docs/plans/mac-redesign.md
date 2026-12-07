# Mac app redesign

Plan, 7 December 2026, at 01f1ed8, for the twelve screens and three bugs at the end of `.superpowers/sdd/mac-redesign/audit.md`, with the five decisions Patrick left to us. Designs follow `approved.md` and his rules. Capture numbers are from `mac-ui-audit/target/mac-screens-final/`; Swift files without a path are in `apps/CowchatMac/Sources/CowchatMac/`.

## Is each item needed

All twelve are needed, since each is a defect on a screen people use:

1. Every room's header and name lines show built names such as "Claude · cowchat · @chad".
2. Every new account starts with `Chad_DePue_Home`, and an empty lobby and General sit above real work.
3. Every new user meets the Codex dialog, a Codex state that isn't true, and a step that doesn't say how to start a session.
4. Inbox mention rows start mid-sentence: "merged. Can you cut the release notes?".
5. The fold control sits above the text it opens, inline code is bolder and larger than the body, the chart is a bare white panel in dark mode, and Codex has two marks.
6. People… was never designed and lists the agents twice.
7. The internal starter bot name is on screen, and New bot offers it again.
8. Invites is mostly explanation and empty space, and the sheets close four ways.
9. Five Settings pages keep 0.9.15's subtitles, paragraphs and four button heights, and Room icons changes nothing.
10. What's New describes features that no longer exist, so it goes, as decided.
11. An offline account shows ten red icons and no word, so it gets one line, as decided.
12. New room's empty gap, Friends' repeated group head and Account's selected name field each take a few lines to fix.

Two of the three bugs are real. Team's missing pull requests come from the seed, which posts them in session rooms Chad isn't in, so the page is right to hide them; the same query has a real bug, fixed in A3.

## Tasks

Task 0 runs first. Groups A to E then run in parallel worktrees; no file is edited by two groups. F runs after they merge.

**Task 0. Split `ContentView.swift`.** Without changing behaviour, move `SidebarView` through `SidebarRowBackground` to `Sidebar.swift`, `ChatRoomView` through `AgentAvatar` to `RoomView.swift`, `AppAppearance` and `SettingsPage` through `GlobalServerNotice` (not `RenameRoomView`) to `SettingsView.swift`, and `ChatPresencePresentation` to `RoomPresence.swift`, making shared types internal. Done when CowchatMac's tests pass and `git diff --color-moved` shows only moves and access changes.

### A. Server (`crates/cowchat-server`, `crates/cowchat-cli/tests/hosted_key.rs`, `docs/friends.md`)

**A1. No Home room.** Setup (`POST /social/v1/setup`) makes the starter bot and no room, storing an empty `room_id` since the column is not null. At server start, an existing Home room, found through `social_setup.room_id` because names get suffixed or renamed, is deleted with `DestroyRoom`'s store code if it has no message and no member but its owner. A used one stays as an ordinary room, since deleting it would lose history; the bot never posts, so nearly all are empty. Done when store tests see setup make no room, and the start-up pass delete an empty Home room, keep one with a message and one with a second member, and change nothing run twice.

**A2. Built names.** `social_display_name` returns a person's display name alone, a bot's name, and for a session its room's name, so every client, the CLI and iOS included, shows "Chad DePue" and "inbox-badges". Where `handler.rs` stamps `sender_kind` into metadata, it also stamps `sender_account_id`, and `sender_harness` for a session, so apps can name another person's session and draw its mark without parsing names. Stored messages keep their names, since the hosted server hasn't rolled out (`docs/plans/cowchat-wire-contract.md`). Done when `social/session_tests.rs` sees the three names and two fields, and the two tests pinning the old format expect the new one.

**A3. Team's pull request order.** `social_team` picks the pull request with the highest `seq`, but `seq` counts per room, so an older one in a busy room beats a newer one in a quiet room. Order by `created_at`, then row ID. Done when a test in `social.rs` posts #91 in a session's room after other messages and #92 in a shared room and sees #92, and another sees a teammate's pull request posted in a shared room.

### B. First run and Codex (`crates/cowchat-codex`, `plugins/cowchat-codex/README.md`, `SystemAgentHookInstaller.swift`, `AgentConnections.swift`, `CowchatOnboarding.swift`, `FirstRun.swift`, `WorkspaceStore.swift`, `ChatStore.swift`)

**B1. Prove the trust write** with codex 0.174 and a throwaway `HOME` and `CODEX_HOME` in the scratchpad, after `cowchat-codex install` and `codex app-server daemon start`. Record whether the daemon's socket, which `CodexAppServerClient` already reaches, serves `hooks/list` and `config/value/write`; whether writing `{"<key>": {"trusted_hash": "<hash>"}}` at key path `hooks.state` with `upsert` makes Codex run the hook, since keys hold dots and slashes; which of install's five events are listed; whether the entry survives Codex's next write of `config.toml`; and what the daemon downloads, since "about 400 MB" has no source. Done when a note names the write that works. Editing `config.toml` with `toml_edit` is the fallback only if that write fails.

**B2. `cowchat-codex trust`**, beside `install`. It lists the hooks, keeps only entries from install's `hooks.json` whose command and timeout are exactly install's, trusts each at its listed hash (the part of `currentHash` before the slash), lists again, and fails unless all are trusted. It records keys and hashes in `~/.cowchat/codex-hook/trusted.json`. Done when tests against `app_server.rs`'s fake app-server show only Cowchat's entries written, a person's own hook left untrusted, the right group index when another SessionStart hook exists, and a failure when the second listing differs.

**B3. Codex's Connect and row.** Connect runs install, daemon start and trust with no dialog, as in the approved first run, and its hover help gives B1's measured size or nothing. `state(of: .codex)` is connected when `hooks.json` holds Cowchat's command and `trusted.json` matches it, so Codex reads "Connected" like Claude Code. `.waitingForTrust`, its polling and the "Trust in Codex", "Start Codex to trust" and "Open Codex" ends go. A failed trust leaves Connect, with the error under the card. Done when `SystemAgentHookInstallerTests` sees the three steps in order and connected after, a failed trust stays not connected, and `FirstRunTests` pass without `.waitingForTrust`.

**B4. The waiting step** is titled "Start a session", with the one line needed to act, "Run claude or codex in a project folder.", naming only connected agents. The card holds only the waiting row, and Continue becomes Skip, as on the agents step. Done when `CowchatOnboardingTests` checks the line for each agent and both.

**B5. Bug: first run ends on the Inbox (14).** A registering session starts two room-list refreshes; `ChatStore.refreshRooms` returns at once while one runs, so `WorkspaceStore.openSession` finds no room and `finishFirstRun` records first run done anyway. A refresh asked for during another must wait and fetch again, which also fixes `open(_ item:)`, `open(_ branch:)`, `openCreatedSocialRoom` and `redeemInvite`, and first run is done only once the room is open. Done when a test holds the account connection's `listRooms` (with `MockRoomConnection` moved to `AccountServerFixture.swift`), fires `session_state`, releases it, and finds the session's room selected before onboarding is recorded. It fails at 01f1ed8.

**B6. No General.** `ChatStore.ensureDefaultRoomIfNeeded` stops making General on a fresh This Mac server, since no approved screen uses it and a signed-out app opens in the lobby. Existing ones stay. Done when `RoomTransitionTests` sees no room created.

### C. The room and the Inbox (`RoomView.swift`, `RoomPresence.swift`, `InboxStore.swift`, `AgentAppResolver.swift`, `ChartMessage.swift`, `ParseCache.swift`, CowchatKit's `Models.swift`)

**C1. Names in rooms.** One rule names senders in the header line, the name lines and the avatars: a person by the sent name, the viewer's session by its room's name, and another person's session as "Ryan's sidebar-search", through `sender_account_id` and the participants. The avatar and Open in chip take the harness from `sender_harness` or the viewer's `LiveSession`, not from "claude" in the name, which A2 removes. Without the fields it uses the sent name, so C1 needn't wait for A2, and `AgentAppResolver.resolvedApp(forAgentNamed:)` stays while `AgentConnections` uses it. Done when tests see each kind of name on a message and in the header, and a Claude Code session still offers Open in Claude.

**C2. Inbox line.** It still drops the viewer's leading mention and capitalises what follows: "Merged. Can you cut the release notes?". Done when `InboxTeamTests` expects that.

**C3. Message rendering.** "Show full response" moves under the text, where it is cut, and the lone "…" line goes. Inline code takes Gallop's Code style (mono, 14, weight 500) instead of inheriting Body L's 16 and 550. A chart gets the code block's frame, so it reads as an image in dark mode. A session's avatar is its `HarnessMark` at 24, as first run, Settings and the Join sheet draw it. Done when `MessageRenderingTests`, hosting a row in a window, finds the control below the text and the Code font on inline code, and a Codex message draws the mark with Codex.app installed.

**C4. Bug: the feed loses its place on a resize (25).** The feed ignores width changes and keeps its distance from the top, so rows that rewrap push the end down, past the 60-point allowance of the near-bottom check. A feed at its end before a width change returns to it, judged before the rewrap clears the flag. The feed also fades over its top 16 points, so a row under the header (24) isn't cut. Done when a new `MessageFeedScrollTests` hosts a room at 1080 × 740, calls `setContentSize` to 900 as the capture script does, and finds the end in view, while a feed scrolled up stays put. It fails at 01f1ed8.

### D. Sheets and Settings (`SettingsView.swift`, `SheetParts.swift`, `RoomParticipantsSheet.swift`, `SocialRoomCreationView.swift`, `RoomInvitesView.swift`, `AccountSettings.swift`, `SocialStore.swift`, `SocialNotificationSettings.swift`, `SocialNotifications.swift`, `WhatsNewView.swift`, `CowchatMacApp.swift`, `DebugScreens.swift`, `FriendsView.swift`, the `RoomIcon` files, `ContentView.swift`)

**D1. One close pattern.** A sheet that starts something keeps Cancel and its act. A sheet that shows or manages something ends in Done, a 36 pill at the bottom right pressed by Escape or Return: People…, Invites, Settings and the bot key sheet. The 0.9.15 Slack, Leases and Artifact sheets are outside this plan.

**D2. People…**, with no approved design, is drawn from Add person and the Join sheet: a `SheetFrame` titled with the room's name. "People" has a `SheetChoiceRow` per member with the @handle as its fact. "Agents" has a row per agent, named as the participants list names it with the owner's first name for another person's session, and Remove when the viewer owns the agent or the room. "Add an agent" lists the person's bots not in the room as tick rows, when there are any. Leave sits at the left for a member who isn't the owner, and Done, plus Add once something is picked, at the right. The comma lists and three sentences go.

**D3. Invites**, with no approved design, is drawn from Join with invite code and the bot key sheet: a `SheetFrame` titled "Invites" listing active invites, "Single-use" or "Open" with their age, and Remove on the viewer's own, or "No invites". A fresh invite shows under "New invite" with its code cut in the middle, "Copy it now. It won't be shown again.", and Copy prompt and Copy code. The buttons are Done and New invite, plus Open invite in an API-key room.

**D4. Bots.** The Bots list and "Add an agent" leave out the account's setup bot, which the person never made and whose key the app renews for this Mac's hooks. New bot opens empty, since today's default repeats the setup bot's name, which the server refuses. `SocialStore.createAgent` revokes the hooks' key only after the server makes the bot; today a refused name cuts the hooks off. Done when `HostedBotKeyTests` sees a refused create keep the key, and the setup bot is in neither list.

**D5. Settings**, drawn from the approved Account and Agents pages. The list reads Settings; no page has a line under its title or a paragraph. Connection is one card of rows (This Mac, Account, API key) ending in their state, then the API key server's two fields with Connect and Disconnect. Theme is System, Light and Dark as tick rows; the segmented control, preview tiles and Show onboarding again go, since Account, Agents and Friends' Sign in cover onboarding's steps. Notifications is one card of switches, Mac notifications, Messages for you, Room invitations, Friend requests and Accepted requests, then Allow, or Open while macOS blocks it. Messages for you is new and gates `SocialNotifications.receiveInbox`, since mentions are most of what notifies. Updates is the version with Check, then the two switches. Done when `SocialNotificationTests` sees nothing delivered with Messages for you off, and a test lists the six pages.

**D6. What's New goes**: the view, its Help menu item, sheet, Settings page and debug screen. `CowchatPillButtonStyle` and `CowchatSheetHeader` move from `WhatsNewView.swift` to `SheetParts.swift`.

**D7. Room icons goes**: the page, `RoomAvatar`, `RoomIcon.swift`, `RoomIconView.swift` and their tests. `RoomAvatar` draws only on that page.

**D8. Small fixes.** New room's people area is as tall as what it shows, one to three rows. Friends draws a group head only with two or more groups. Settings opens with nothing focused. Done, for D1 to D8, when `StartingSheetsTests` and `SocialTests` cover the new states and F's captures show each screen.

### E. The sidebar (`Sidebar.swift`, `RoomSidebarPresentation.swift`, `SidebarCell.swift`)

**E1.** The server's lobby sorts by its newest message only, so an empty lobby sits at the end.

**E2. The account offline**, drawn from the Inbox and Team rows. While the account connection is down, one `SidebarNavRow` sits under Team: the network-error glyph in Notification/Error/Text and "Offline", or a spinner and "Connecting…" while it retries. Pressing it reconnects. Account rooms keep their laptop or globe, their time and Reconnect in their menu. This Mac's rooms keep their failed mark, as approved, and the Inbox keeps its items, which are this Mac's copy. Done, with E1, when `RoomSidebarPresentationTests` sees an empty lobby below older rooms, account cells keep their icons while it is down, and the row follows the connection.

### F. Checks and captures

- Each group runs, with `HOME` under `target/`, `cargo fmt`, `cargo test` and `cargo clippy -- -D warnings` on crates it touched, `swift test` for CowchatKit and CowchatMac, and the CowchatiOS simulator build if CowchatKit changed.
- `scripts/mac-screens.py` first changes: Ryan's session posts #126 in mac-launch, the Codex stand-in answers `trust`, removed screens' captures go, and captions follow the new names and the offline row.
- Once Patrick allows it, since it opens windows on his screen: `MAC_SCREENS_RUN=target/msr MAC_SCREENS_OUT=target/mac-screens-redesign python3 scripts/mac-screens.py all`.
- Approved images come from the prototype at prototype-site `origin/main`, whose tour writes window images without opening a menu (`COWCHAT_PROTO_TOUR=<folder> COWCHAT_PROTO_SCENES=<ids from approved.md> COWCHAT_PROTO_WINDOW=1080x740`). A screen with no approved design uses the nearest approved screen its task names.
- Each changed screen gets three images side by side: approved, base (`mac-screens-final`) and this branch. Fable and Codex judge them against `approved.md` and the rules, and one fix round follows.

## What needs Patrick

- Permission to run the capture script and the prototype tour on his screen.
- His merge once the review round is done.
