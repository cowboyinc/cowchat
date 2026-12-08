# Make the Cowchat app, hooks and server work together

Plan, 5 Dec 2026, at main `da5eb6c`. It comes from Neon's three reviews of 5 Dec, whose critical findings were each checked in the code. This version takes in one review round from Neon, Fable and Codex. Patrick asked for these fixes on 5 Dec.

## The problem

The server, the Mac and iOS apps, and the Claude Code and Codex hooks were each built against the others' plans and never run as one system. The Swift tests fake the server's replies with the wrong types. On a fresh Mac today:

- A session registers but never shows in the app.
- Add person reports failure after it succeeded.
- The Inbox is always empty.
- Resuming a session gives it a new room.

Nobody hit these because the hosted server never rolled out.

## What stays the same

- **No release and no deploy.** The hosted rollout stays with Chad, as `docs/cowchat-v2-release-gates.md` says.
- **Additive database changes only.** That means one new table, plus new columns added through `ensure_column_exists`. No existing row is rewritten or dropped. Old rows that need it are read through joins or converted when read. Session rooms in existing databases have `social_rooms.kind = 'chat'`. Invitation times are SQLite `CURRENT_TIMESTAMP` text.
- **Installed 0.9.16 clients keep working, and several start working.** The server moves to the shapes the 0.9.16 Mac app already decodes. The new apps also accept today's shapes. An app that finds no Inbox endpoint (HTTP 404) treats the server as older.
- **Untouched:**
  - `cowchat-core` and its pin.
  - The release workflow.
  - Per-bot rate budgets.
  - The server's `broker.is_hosted()` guards.
- **Infrastructure changes are limited to these:**
  - CI gains two steps: the plugins' Python tests and the contract script.
  - New Rust code adds no crate, because `libc` is already a dependency. `Cargo.lock` only changes if a build requires it.
  - The `hosted-bootstrap` feature already left this repo in `70cf994`, so no build here covers it.
  - The Dockerfile pins Rust 1.85 while CI uses 1.96. Task 5 checks that the server still builds on 1.85, and moves the Dockerfile to 1.96 if it doesn't.

## The wire contract

All three tracks build to this contract. Fields not named here keep their current shape.

**`GET /social/v1/rooms`.** Each session object sends `started_at`, `last_seen` and `ended_at` as RFC 3339 strings.
- Every client already decodes strings: the 0.9.16 Mac app, the current Mac app and iOS. No client reads today's integers. The server test at `social.rs:2491` is the only reader, and it changes.
- `harness` is `claude-code` where a row says `claude`.
- `state` is sent only on sessions the caller owns. Owners already get live state events, and team visibility is opt-in.
- A session room's `name` is its display name.

**Session room names everywhere.** Every reply that names a session room uses `social_sessions.room_name` and never `session-<uuid>`. That covers:
- WebSocket `list_rooms` and `room_info`.
- `/api/rooms`.
- `GET rooms/:room/participants`.
- Invitations.
- Inbox items.

Renaming the room updates `room_name`. New session rooms drop any branch prefix before a `/`, so `pmandia/fix` gives `fix`.

**Participants.** `GET /social/v1/rooms/:room/participants` lists admitted live sessions inside `agents`. Each entry is `{id, owner_id, name: room_name, discoverable: false}`. A session is listed only while it hasn't ended and its owner is a member. `GET agents` and `GET friends` stay bot-only.

**Invitation create.** `POST /social/v1/rooms/:room/invitations` returns the invitation plus `"ok": true`. Adding `ok` makes Add person work in installed 0.9.16 Mac apps.

**Credential create.** `POST /social/v1/agents/:id/credentials` adds `expires_at` (RFC 3339).

**Credential handover.** `POST /social/v1/credentials/handover`, sent with the person's key, takes `{"from": <old key>, "to": <new key>}`. In one transaction it moves the old key's sessions, live and ended, to the new key by updating `minted_by`, then revokes the old key without ending those sessions or removing their approvals. Both must be mint-only keys of the same bot and account. `to` must be unrevoked and unexpired; `from` must be unrevoked but may be expired. When `from` is already revoked with no sessions left and `to` is valid, it answers success again, so a retry after a lost reply is safe. It answers 404 when either key is unknown to the account, and 400 for any other refusal.
- Live sessions keep running on their own session tokens. Ended sessions can still come back, and the rule that only the minting key restarts a session still holds.

**Inbox.** `GET /social/v1/inbox?cursor=` returns `{items, next_cursor}` in the shape of the Mac's `InboxReply`.
- The first page starts with open invitations to the person, at most 50. Message items follow, newest first, 50 per page.
- `cursor` is an opaque keyset on the inbox row's integer ID. A missing or empty cursor means the first page.
- Item IDs are `invitation.<id>` and `message.<id>`. `at` is RFC 3339 for both, so invitation times are converted when read.
- `room_name` is the display name. `sender.name` is the session's room name for a session, or the person's display name.
- Community rooms on API keys are not included, as Chad's plan allows. Mentions sent before the upgrade don't appear.

**Room approval.** `social_admissions` gains `admitted_seq`, a nullable integer: the room's tip when the session was admitted. Rows from before the upgrade stay null, and a null means "start at the current tip".
- The session's approved-rooms endpoint returns `admitted_seq` with each room. The `room_approved` event carries it too.
- `POST rooms` sends `room_approved` when it admits sessions at creation, as accepting an invitation already does.

## Tasks

There are three tracks, each in its own worktree off this branch, built in parallel to the contract above:

- **Server:** tasks 1 then 2.
- **Apps:** task 3.
- **Hooks and CLI:** task 4.

Task 5 runs after all three merge here. Each task checks a review finding in the code before fixing it. A finding it can't confirm goes in its report instead.

**1. Server: contract and Inbox** (`crates/cowchat-server`)
- **Contract.** Build the wire contract above.
- **Inbox table.** A `social_inbox` table holds `(id INTEGER PRIMARY KEY, account_id, room_id, message_id, kind, sender_account_id)`, with `UNIQUE(account_id, message_id)`. `sender_account_id` lets a read name the person who sent a mention. It stores no message text. It is written in the same transaction as the message append. `MessageAppend` carries the sender's account ID.
- **When a row is written:**
  - A `mention` row is written when the message's `mentions` include `account:<id>`. It is skipped only when a person mentions themselves. A person's own session mentioning them still counts.
  - A `marked` row is written when a session sends `display_external: true` in its own room. The row goes to the owner.
  - A message that is both gets one row, as a mention.
- **Read check.** A read joins `messages` and `social_members`, so a person sees an item only while they are in its room and the message exists. This holds for every page, including one requested with an older cursor.
- **Cleanup.** Leaving a room, removal from a room, and room destruction also delete the matching rows.
- **CLI room names.** `room_info` with an unknown or forbidden room returns `RoomNotFound`, as `authorize_room` does. The CLI then falls back to looking the room up by name, for social and guest keys.
- **Done when:** Rust tests cover each contract item. They also cover:
  - Inbox pages that include a mention, a marked session message, a message that is both, and an invitation with an RFC 3339 `at`.
  - A second page.
  - No items after the person leaves, is removed, or the room is destroyed. This includes when it happens between two pages.
  - Display names from `list_rooms` and participants.
  - Owner-only `state`.
  - A key replaced while one session is live and one has ended. The live one keeps running and the ended one restarts.

**2. Server: sessions and limits** (`crates/cowchat-server`)
- **Guest connections.** A guest's connection survives other accounts' writes. The check at `social.rs:399` accepts valid guest keys.
- **Room limit.** Session rooms don't count toward the 100-room limit. `POST rooms` counts `room_id NOT IN (SELECT room_id FROM social_sessions)`. Since the Mac redesign, `POST setup` makes no room, so it counts nothing.
- **Restarted sessions.** A session restarted under #101 starts `idle` and can reconnect at once.
  - `AgentConnection` and `StashedAgent` gain an owner identity beside `api_key`.
  - For a session token, the owner identity is the session ID, as `social_identity_allowed` resolves it. Reconnect and takeover accept a key only if it resolves to this same session. Its sibling sessions and its mint-only key are refused.
  - Ending or expiring a session clears its stash. A disconnect cleanup that runs after the end doesn't stash it again.
- **Takeover at the limit.** Taking over one's own live connection doesn't count against the 40-connection limit.
- **Presence.** The session presence endpoint refreshes `last_seen` and sends `session_state` once. The session message endpoint also refreshes `last_seen`.
- **Message size.** The session message endpoint accepts a body up to 1 MiB, the WebSocket frame limit. The shared handler's content limits then decide, as they do over WebSocket. Every other social route keeps 16 KiB.
- **Verify, then fix:** `RateLimiter` can underflow its connection count and race in `get_or_create`.
- **Done when:** each fix has a test that failed before it. These include:
  - A guest that stays connected while another account creates a room.
  - 100 existing session rooms, whose `social_rooms.kind` is `chat` as in today's databases, then a `POST rooms` that succeeds. The rows are added directly, so the session limits stay as they are.
  - A session ended while its WebSocket is connected, then restarted, then reconnecting at once.
  - Refusal of a sibling session and of the mint-only key.
  - One `session_state` frame per presence call while online.
  - The same 200 KiB chart sent over WebSocket and over session HTTP.

**3. Apps** (`apps/CowchatKit`, `apps/CowchatMac`, `apps/CowchatiOS`)
- **One set of wire types.** Move the wire types both apps decode into CowchatKit: the Inbox reply and items, the Team reply, participants, and the invitation. Both apps use that one set.
  - `SocialRoom.Session` decodes times sent as strings or numbers, and decodes `state`. `LiveSessions` uses `state` until a live event arrives.
  - `LiveSession.Harness` accepts `claude` and `claude-code`.
- **Add person and New room.** Both decode the invitation the server returns. New room says which invitations failed.
- **The hooks' key.** One `ensureHostedBotKey()` makes sure this Mac has a working mint-only key for the account's bot.
  - It runs on Connect while signed in, after setup, and on a signed-in launch when the hooks are installed.
  - It keeps a saved key that matches the account, server and `mint_only` and has more than 7 days left. It reads `expires_at`, or for files written by 0.9.16, the file's time plus 30 days.
  - Otherwise it mints a key for the setup's bot, or any active bot, and writes `~/.cowchat/hosted-bot.json` with `expires_at`.
  - Renewing the same bot's key mints a new key without revoking anything. The file keeps the old key as `previous` until a handover to the new key succeeds, and a failed handover is tried again on the next launch or Connect.
  - `expires_at` is optional when decoding, because older servers don't send it.
  - It never calls `DELETE /credentials` and never sets `issuedAgent`.
  - Connect while signed out still installs the hooks.
- **Mentions.** Each app loads and caches the participants of the open account room, and refreshes them on joins, leaves and session events. Send waits for an unloaded list when the draft has an `@`.
  - One resolver in CowchatKit matches whole `@` words: `@handle`, an unambiguous first name, a session's room name, or a bot's name. Handle wins over first name.
  - It sends `account:<id>` for people, and the agent ID for admitted sessions and bots, in any room the person is in.
  - iOS autocomplete in account rooms draws from the participants. API-key and local rooms keep `list_agents`.
  - Both apps' community-mention checks also match `account:<id>`.
  - The Mac's mention highlighting (`MentionMarks`, `ContentView.swift:918-922`) draws from the same cached participants.
- **Inbox fallback.** When the server answers 404, the Mac Inbox shows pending invitations and community mentions and finishes loading. Other errors stay errors.
- **Owner-only buttons.** Only room owners see Copy connect prompt (Mac) and Share invite (iOS).
- **Verify, then fix:**
  - Sign-out stops when revoking the key fails.
  - Attachment downloads and thumbnails (`ChatStore.swift:580`, `MessagesForPeople.swift`) use `URLSession.shared` and send the key on redirects.
  - A room the app selects in the background gets marked read and archived.
- **Done when:** `swift test` passes in CowchatKit and CowchatMac, and the iOS tests pass on a simulator. There are tests for:
  - Each item above.
  - A launch with installed hooks and no key file writing the file.
  - A key renewal that doesn't revoke.
  - Mentions resolved in a room the person doesn't own, on both apps.

**4. Hooks, CLI and the Codex listener** (`plugins/`, `crates/cowchat-cli`, `crates/cowchat-codex`, `skill/`)
- **Resume.** Before building, check on this Mac's Claude Code and Codex that a resumed session reports the same session ID.
  - Both hooks keep a session's mapping on SessionEnd, with `ended: true` and no session file.
  - SessionStart with an ended mapping restarts the saved ID. If the server answers 409, it starts a new ID.
  - Every reader handles an ended mapping: both hooks, `listener.rs` and `session.rs`.
  - Mappings unused for 30 days are removed.
- **Presence.** The working, idle and prompt hooks send one presence request from a detached child whose three standard streams go to `/dev/null`. The hook returns at once.
- **Hooks reach users before the CLI does.** The Mac app installs the Claude plugin from `main`, so the new hooks will run next to the 0.9.16 `cowchat` CLI. The hooks use only CLI flags that 0.9.16 has.
- **HTTP.** The CLI's HTTP clients don't follow redirects. They time out after 5 seconds for presence and heartbeat, and after 60 seconds for files.
- **`wait --approved-rooms`:**
  - It restarts its listeners only on `room_approved`, and reloads the room list if it falls behind.
  - In `--loop` it retries each step with growing backoff, and stops on 401, 404 or an ended session.
  - A newly approved room starts at its `admitted_seq`.
  - `--drain` asks history only up to the tip it read, so a message appended meanwhile isn't skipped.
  - It writes the cursor after printing.
  - In a session's own room, it doesn't wake for a message whose mentions name only other sessions.
  - One waiter per session is enforced by `flock` on a separate `<cursor>.lock` file, because the cursor file itself is replaced on each write.
- **Session file commands.** `fetch`, `send-file` and `artifact` use the session token for a session. They post over HTTP, so they don't take over the `wait` connection. They apply `send`'s file checks.
- **Codex listener:**
  - It keeps going after a failed heartbeat, and stops only on 401, 404 or an ended mapping.
  - It keeps heartbeating while the Codex app server is down.
  - It checks for its Codex parent in a way a wrapping shell doesn't fool.
- **Claude listens without depending on the model.** Claude Code's hooks reference documents `"async": true, "asyncRewake": true` command hooks. Such a hook runs in the background. Exiting with code 2 wakes Claude, even when idle, with the hook's stderr as a system reminder.
  - A small listener script runs from SessionStart, and again from Stop, so it re-arms after each wake.
  - It waits for the start hook's fresh mapping. It runs `cowchat wait` in a loop and keeps the session's heartbeat.
  - It captures `wait`'s output and error streams, and passes none of it on.
  - On a message it writes to stderr only a fixed line built from the validated room ID and the sequence before the message, then exits 2. Claude reads from there with `cowchat history --since-seq`, as Codex already does. Message text never reaches the reminder.
  - It runs `wait` without `--drain`, so each wake names one room and the cursor never passes a room it didn't announce.
  - `wait`'s own exit 2, an idle timeout, never becomes the listener's exit 2.
  - The listener holds its own lock file, apart from `wait`'s cursor lock, so there is one listener per session even with the 0.9.16 CLI.
- **Fallback for listening.** The real test in task 5 decides whether the listener is used. If an idle session stops listening when the hook reaches its time limit, or older Claude Code rejects the fields, or the test otherwise fails, the hook keeps today's instruction to start a background `wait`.
- **Skills.**
  - `skill/SKILL.md`, `SKILLS.md` and the plugin's `skills/cowchat/SKILL.md` drop instructions that code now does.
  - Each fact Neon found wrong against the code gets fixed.
  - The skills get shorter.
- **Done when:** both plugins' Python tests and `cargo test -p cowchat-cli -p cowchat-codex` pass, with new tests for:
  - Resume after SessionEnd, including the 409 case.
  - The lock still blocking a second waiter after a cursor write.
  - A tip moving during `--drain`.
  - The `room_approved` reload.
  - The hostile message text test: it never appears in the listener's output.
  - `fetch`, `send-file` and `artifact` with a mint-only key and a session file, against a local server.

**5. Contract test and a real run** (after tasks 1 to 4 merge here)
- **Fixtures.** When `COWCHAT_CONTRACT_FIXTURES_DIR` is set, the server's Rust tests write the real reply of each route the apps call into that folder:
  - Rooms with a live and an ended session.
  - Participants.
  - Invitation create.
  - Inbox.
  - Team.
  - Setup.
  - Credential create.
  - Credential handover.

  Swift tests in CowchatKit decode each fixture when the variable is set, and skip otherwise. Plain `cargo test` and `swift test` stay self-contained and never write to the checkout.
- **CI.** `scripts/test-social-contract.sh` runs both halves against a temporary folder. Its cleanup becomes `rm -rf` on that folder. The macOS CI job runs it after the chart bundle step, and CI also runs both plugins' Python tests.
- **Hook test.** A test runs the hook's start, end and start again against a local `cowchat-server` and checks that the same room comes back.
- **The real run.** A debug Mac app on a local server, with a real Claude Code session and a real Codex session. Screenshots show:
  - Each session in the sidebar with its state and its display name.
  - Add person succeeding. The friend accepts with a session, and mentioning that session wakes it.
  - A mention reaching the other person's Inbox.
  - An idle Claude Code session and an idle Codex session each waking on a mention, including a Claude session left idle past the hook's time limit.
  - Each kind of session resuming into its old room.
  - A hostile mention whose text doesn't reach the woken session's reminder.

  If idle Codex doesn't wake, `cowchat-codex` gets fixed in this round. Its listener queues and resumes but never starts a turn.
- **Done when:**
  - Every CI job passes locally on this Mac: fmt, `cargo test --workspace --all-targets --all-features`, the release build, the three Swift suites, charts, artifacts, the core-pin check, the release publisher test, both Python suites and the contract script.
  - The server builds on Rust 1.85.
  - The screenshots are in the report.

## Review

Neon reviewed the plan, then checked the revision and approved it after seven more changes, which are in this version (`target/neon-context/reports/plan-confirm.md`). After task 5, Neon, Fable and Codex review the branch. There are at most two fix rounds. Anything still open after that goes to Patrick in the report.

## Left for later, and for Patrick

- **One helper per Mac.** Neon suggests one helper process per Mac that holds every session's connection and heartbeat. It would also cover Codex and the router, and remove a kind of silent failure. It changes install, both hooks and the app, so Patrick and Chad decide. If the Claude listener works, Claude's side no longer needs it.
- **Short CLI commands.** A one-shot command from a session such as `history` still takes over the session's `wait` connection. After task 4's retries this costs a reconnect, not a lost message. The real fix needs a server rule for a second connection per session.
- **Rate budgets.** A bot's sessions share one free-tier message and upload budget. The plan keeps this on purpose. Raising it is Chad's call.
- **Remaining server findings:**
  - One global database lock is held during slow scans, unindexed team lookups and 25 MiB file writes.
  - `connection_loop` leaks an entry when `join_room` fails.
  - Rooms on API keys carry no `sender_kind`.
  - `session send` ignores a room key.
- **Remaining app findings:**
  - Shared stores beyond the wire types.
  - iOS unread dots for unopened rooms.
  - iOS Keychain access while locked.
  - Scaling to 10,000 messages.
  - `CowchatConnection` on the main actor, with its reconnect loop.
- **Open product decisions:**
  - What a message with no `display_external` flag means.
  - How teams get made.
  - Closing prototype-site PRs 412 and 474.
- **After merge.** Patrick merges the pull request. Cutting 0.9.17 and fixing the tap step's GitHub login come after.
