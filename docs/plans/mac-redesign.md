# Mac app redesign

Plan, 7 December 2026, at 01f1ed8, for the twelve screens and three bugs at the end of `.superpowers/sdd/mac-redesign/audit.md`, with the five decisions Patrick left to us. Designs follow `approved.md` and his rules. Capture numbers are from `mac-ui-audit/target/mac-screens-final/`; Swift files without a path are in `apps/CowchatMac/Sources/CowchatMac/`.

## Is each item needed

All twelve are needed, since each is a defect on a screen people use:

1. Every room's header and name lines show built names such as "Claude · cowchat · @chad".
2. New accounts start with `Chad_DePue_Home`, and an empty lobby and General sit above real work.
3. New users meet the Codex dialog, an untrue Codex state, and no word on how to start a session.
4. Inbox mention rows start mid-sentence.
5. The fold control sits above its text, inline code is too bold, the chart is a white panel in dark mode, and Codex has two marks.
6. People… was never designed and lists agents twice.
7. The internal bot name is on screen, and New bot offers it again.
8. Invites is mostly explanation and empty space, and sheets close four ways.
9. Five Settings pages keep 0.9.15's subtitles, paragraphs and four button heights; Room icons changes nothing.
10. What's New describes removed features, so it goes, as decided.
11. An offline account shows ten red icons and no word, so it gets one line, as decided.
12. Three small defects take a few lines each.

Team's missing pull requests are a seed mistake, posted in rooms Chad isn't in; the same query has a real bug, fixed in A3.

## Tasks

Task 0 runs first. Groups A to E then run in parallel worktrees; no file is edited by two groups. F runs after they merge. Each builder's brief gives the absolute paths of `approved.md` and `audit.md` in `/Users/p/orca/workspaces/cowchat/mac-redesign/.superpowers/sdd/mac-redesign/` and of `/Users/p/orca/workspaces/cowchat/mac-ui-audit/target/mac-screens-final/`, which worktrees don't carry.

**Task 0. Split `ContentView.swift` and write the naming rule.** Without changing behaviour, move `SidebarView` through `SidebarRowBackground` to `Sidebar.swift`, `ChatRoomView` through `AgentAvatar` to `RoomView.swift`, `AppAppearance` and `SettingsPage` through `GlobalServerNotice` (not `RenameRoomView`) to `SettingsView.swift`, and `ChatPresencePresentation` to `RoomPresence.swift`, making shared types internal. Then add the one sender-naming rule, for C1 and D2, to CowchatKit's `SenderName.swift`: a person by display name, with the @handle when another member shares it; the viewer's own agent by its room's or bot's name; another person's agent as "Ryan's sidebar-search", from the stamped `sender_account_id` and the participants; otherwise the sent name. Done when tests pass, `git diff --color-moved` shows only moves outside the rule, and the rule's tests cover each case.

### A. Server (`crates/cowchat-server`, `crates/cowchat-cli/tests/hosted_key.rs`, `docs/friends.md`)

**A1. No Home room.** Setup (`POST /social/v1/setup`) makes the starter bot and no room, storing an empty `room_id` since the column is not null, and its reply says whether it made the bot or reused the person's own bot of that name (a new nullable column). Existing Home rooms stay: the hosted server hasn't rolled out, so few exist, and their owners can delete them. Done when store tests see setup make no room and report a reused bot.

**A2. Built names.** `social_display_name` gives a person's display name alone and a bot or session `@<owner handle>/<name>`, a session's name being its room's, so the CLI and iOS show "Chad DePue" and "@chad/inbox-badges". Display names may not start with "@" (account creation drops one), so no agent reads as a person. `handle_send_message`, the only path taking client metadata, strips `sender_account_id` and `sender_harness` as it strips `sender_kind`, then stamps them, the harness only for a session. The append digest leaves both out, so receipts from before the upgrade still match. Done when `social/session_tests.rs` sees each name, a bot named "Chad DePue" sent as "@ryan/Chad DePue", guest and API-key messages without the fields whatever they send, a name starting with "@" refused, and an old receipt replayed to its first sequence.

**A3. Team's pull request order.** `social_team` picks the highest `seq`, but `seq` counts per room, so an older pull request in a busy room beats a newer one. Order by `created_at`, then row ID. Done when a `social.rs` test sees #92, posted in a shared room after #91 in a busier session room, and another sees a teammate's pull request from a shared room.

### B. First run and Codex (`crates/cowchat-codex`, `plugins/cowchat-codex/README.md`, `SystemAgentHookInstaller.swift`, `AgentConnections.swift`, `CowchatOnboarding.swift`, `FirstRun.swift`, `WorkspaceStore.swift`, `ChatStore.swift`)

**B1. Prove the trust write**, with codex 0.174 and a throwaway `HOME` and `CODEX_HOME`, after install and daemon start. Record whether the daemon's socket, which `CodexAppServerClient` reaches, serves `hooks/list` and `config/value/write`; whether writing `{"<key>": {"trusted_hash": "<hash>"}}` at key path `hooks.state` with `upsert` makes Codex run the hook, since keys hold dots and slashes; which of install's five events are listed; whether the entry survives Codex's next write of `config.toml`; and what the daemon downloads. Done when a note names the working write and the events Cowchat needs; `toml_edit` is the fallback only if it fails. B2 and B3 wait for B1.

**B2. `cowchat-codex trust`** lists the hooks, keeps only entries from install's `hooks.json` with exactly install's command and timeout, trusts each at its listed hash (the part of `currentHash` before the slash), lists again, and fails unless every event B1 named is listed and trusted. It records keys and hashes in `~/.cowchat/codex-hook/trusted.json`. Done when tests against `app_server.rs`'s fake app-server show only Cowchat's entries written, a person's own hook untrusted, the right index beside another SessionStart hook, and failures for a changed second listing, a missing SessionStart and an empty listing; a `toml_edit` fallback adds a test that other settings and comments survive.

**B3. Codex's Connect and row.** Connect runs install, daemon start and trust with no dialog; until connected, the row's one meta line says it approves Cowchat's hooks in Codex and starts Codex's background service, with B1's size if measured. `state(of: .codex)` reads Codex's own `hooks/list` through `cowchat-codex trust --check` when the daemon answers, and `trusted.json` only when it doesn't, so it reads Connected only while Codex trusts the hooks. `.waitingForTrust`, its polling, the "Trust in Codex" and "Open Codex" ends and the README's "approve the new hook" go; a failed trust leaves Connect and the error. Done when `SystemAgentHookInstallerTests` sees the three steps in order, a failed trust and trust revoked after connecting both show Connect, and `FirstRunTests` pass without `.waitingForTrust`.

**B4. The waiting step** is titled "Start a session", with the one line needed to act, "Run claude or codex in a project folder.", naming only connected agents. The card holds only the waiting row, and Continue becomes Skip. Skip on the agents step with nothing connected ends first run on the Inbox instead. Done when `CowchatOnboardingTests` checks the line for each agent and both, and Skip with none reaches the Inbox.

**B5. Bug: first run ends on the Inbox (14).** A registering session starts two room-list refreshes; `ChatStore.refreshRooms` returns at once while one runs, so `WorkspaceStore.openSession` finds no room and `finishFirstRun` records first run done anyway. A refresh asked for during another must wait and fetch again, which also fixes four other callers. First run is done only once the account has joined the session's room (`joinedRoomID`); a failed refresh or join keeps the waiting step with its error and Skip, and tries again on the next session update or reconnect. Done when tests (moving `MockRoomConnection` to `AccountServerFixture.swift`) end on the joined room with `listRooms` held through `session_state` (failing at 01f1ed8) and after a failed first join and a reconnect, and stay waiting when the room never lists.

**B6. No General.** `ChatStore.ensureDefaultRoomIfNeeded` stops making General on a fresh This Mac server, since no approved screen uses it and a signed-out app opens in the lobby. Done when `RoomTransitionTests` sees no room created.

### C. The room and the Inbox (`RoomView.swift`, `RoomPresence.swift`, `InboxStore.swift`, `AgentAppResolver.swift`, `ChartMessage.swift`, `ParseCache.swift`, CowchatKit's `Models.swift`)

**C1. Names in rooms.** Task 0's rule names senders in the header line and name lines. The avatar and Open in chip take the harness from `sender_harness` or the viewer's `LiveSession`, not from "claude" in the name. Without the fields the rule uses the sent name, so C1 needn't wait for A2; `AgentAppResolver.resolvedApp(forAgentNamed:)` stays while `AgentConnections` uses it. Done when tests see each kind of name on a message and in the header, and a Claude Code session still offers Open in Claude.

**C2. Inbox line.** It still drops the viewer's leading mention and capitalises what follows: "Merged. Can you cut the release notes?". Done when `InboxTeamTests` expects that.

**C3. Message rendering.** "Show full response" moves under the text, where it is cut, and the lone "…" line goes. Inline code takes Gallop's Code style (mono, 14, weight 500) instead of Body L's 16 and 550. A chart gets the code block's frame, so it reads as an image in dark mode. A session's avatar is its 24 `HarnessMark`. Done when `MessageRenderingTests` finds the control below the text and the Code font on inline code, and a Codex message draws the mark with the app lookup stubbed to find Codex.app.

**C4. Bug: the feed loses its place on a resize (25).** The feed ignores width changes, so rewrapped rows push the end past the near-bottom check. A feed at its end before a width change returns to it, judged before the rewrap clears the flag. Its top 16 points fade, so a row under the header (24) isn't cut. Done when a new `MessageFeedScrollTests` hosts a room at 1080 × 740, calls `setContentSize` to 900, and finds the end in view, while a feed scrolled up stays put. It fails at 01f1ed8.

### D. Sheets and Settings (`SettingsView.swift`, `SheetParts.swift`, `RoomParticipantsSheet.swift`, `SocialRoomCreationView.swift`, `RoomInvitesView.swift`, `AccountSettings.swift`, `SocialStore.swift`, `HostedAgentCredentialFile.swift`, `SocialNotificationSettings.swift`, `SocialNotifications.swift`, `WhatsNewView.swift`, `CowchatMacApp.swift`, `DebugScreens.swift`, `FriendsView.swift`, the `RoomIcon` files, `ContentView.swift`)

**D1. One close pattern.** A sheet that starts something keeps Cancel and its act. People…, Invites, Settings and the bot key sheet end in Done, a 36 pill at the bottom right. The 0.9.15 Slack, Leases and Artifact sheets are outside this plan.

**D2. People…**, undesigned, is drawn from Add person and the Join sheet: a `SheetFrame` titled with the room's name. "People" has a `SheetChoiceRow` per member with the @handle as its fact. "Agents" has a row per agent, named by Task 0's rule, with Remove when the viewer owns the agent or the room. "Add an agent" lists the person's bots not in the room as tick rows. Leave sits at the left for a member who isn't the owner; Done, and Add once something is picked, at the right.

**D3. Invites**, undesigned, is drawn from Join with invite code and the bot key sheet: a `SheetFrame` titled "Invites" listing active invites, "Single-use" or "Open" with their age, with Remove on each when the viewer owns the room, as the server allows, and otherwise on their own; with none, "No invites". A fresh invite shows under "New invite" with its code cut in the middle, "Copy it now. It won't be shown again.", and Copy prompt and Copy code. The buttons are Done and New invite, plus Open invite in an API-key room. Done when an owner sees Remove on another key's invite.

**D4. Bots.** The Bots list and "Add an agent" leave out the setup bot when setup made it (A1), since the app manages its key for the hooks. New bot opens empty, since today's default repeats that bot's name, which the server refuses. The old order only reflected that sessions can't move between bots; now `createAgent` makes the bot, saves its key with the old keys listed for revoking, then revokes them. A refused name changes nothing, a failed save keeps the old key and shows the new one in the key sheet, and a failed revoke keeps the new key and retries at the next key check; the server limits keys per bot only. Done when `HostedBotKeyTests` covers each failure and a reused bot stays listed.

**D5. Settings**, drawn from the approved Account and Agents pages. The list reads Settings; no page has a line under its title or a paragraph. Connection is one card of rows (This Mac, Account, API key) ending in their state, then the API key server's two fields with Connect and Disconnect. Theme is System, Light and Dark as tick rows; Show onboarding again goes, since Account, Agents and Friends' Sign in cover its steps. Notifications is one card of switches (Mac notifications, Messages for you, Room invitations, Friend requests, Accepted requests), then Allow, or Open while macOS blocks it. Messages for you, new, gates `SocialNotifications.receiveInbox`, since mentions notify most. Updates is the version with Check, then the two switches. Done when `SocialNotificationTests` sees nothing delivered with Messages for you off and nothing from that time once it is back on, and a test lists the six pages.

**D6. What's New goes**: the view, its Help menu item, sheet, Settings page and debug screen. `CowchatPillButtonStyle` and `CowchatSheetHeader` move from `WhatsNewView.swift` to `SheetParts.swift`.

**D7. Room icons goes**: the page, `RoomAvatar`, `RoomIcon.swift`, `RoomIconView.swift` and their tests. `RoomAvatar` draws only on that page.

**D8. Small fixes.** New room's people area is as tall as what it shows, one to three rows. Friends draws a group head only with two or more groups. Settings opens with nothing focused. Done, for D1 to D8, when `StartingSheetsTests` and `SocialTests` cover the new states and F's captures show each screen.

### E. The sidebar (`Sidebar.swift`, `RoomSidebarPresentation.swift`, `SidebarCell.swift`)

**E1.** The lobby sorts by its newest message only, so an empty lobby sits last.

**E2. The account offline**, drawn from the Inbox and Team rows. While the account connection is down, one `SidebarNavRow` sits under Team: the network-error glyph in Notification/Error/Text and "Offline", or a spinner and "Connecting…" while it retries. Pressing it reconnects. Account rooms keep their place icon, time and Reconnect item. Done, with E1, when `RoomSidebarPresentationTests` sees an empty lobby last, account icons unchanged while it is down, and the row following the connection.

### F. Checks and captures

- Each group runs, with `HOME` under `target/`, `cargo fmt`, `test` and `clippy -- -D warnings` on crates it touched, `swift test` for CowchatKit and CowchatMac, and the CowchatiOS simulator build if CowchatKit changed.
- `scripts/mac-screens.py` first changes: Ryan's session posts #126 in mac-launch, the Codex stand-in answers `trust`, removed screens' captures go, and captions follow the new names and the offline row.
- Once Patrick allows it, since it opens windows on his screen: `MAC_SCREENS_RUN=target/msr MAC_SCREENS_OUT=target/mac-screens-redesign python3 scripts/mac-screens.py all`.
- Approved images come from the prototype's tour at prototype-site `origin/main`, which writes window images without opening a menu (`COWCHAT_PROTO_TOUR=<folder> COWCHAT_PROTO_SCENES=<ids from approved.md> COWCHAT_PROTO_WINDOW=1080x740`), or for an undesigned screen, the nearest approved screen its task names.
- Each changed screen gets three images side by side: approved, base (`mac-screens-final`) and this branch. Fable and Codex judge them, and one fix round follows.

## What needs Patrick

- Permission to run the capture script and the prototype tour on his screen.
- His merge once the review round is done.
