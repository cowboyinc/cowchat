# Make the Cowchat app, hooks and server work together

Plan, 5 Dec 2026, at main `da5eb6c`. Source: the three Neon reviews of 5 Dec, whose critical findings were each checked in the code. Patrick asked for these fixes on 5 Dec.

## The problem

The server, the Mac and iOS apps, and the Claude Code and Codex hooks were each built against the others' plans and never run as one system. The Swift tests fake the server's replies with the wrong types. On a fresh Mac today, a session registers but never shows in the app, Add person reports failure after it succeeded, the Inbox is always empty, and resuming a session gives it a new room. Nobody hit these because the hosted server never rolled out.

## What stays the same

- No release and no deploy. The hosted rollout stays with Chad, as `docs/cowchat-v2-release-gates.md` says.
- Database changes are additive only: one new table and new columns through the existing `migrate_add_column`. No existing row is rewritten or dropped.
- Wire changes keep old and new clients working. The server moves to the format the apps already expect, and the apps also accept the old format. The app treats a missing Inbox endpoint as an older server.
- `cowchat-core` is not touched, so its pin does not move.
- The release workflow, the Dockerfile and the `hosted-bootstrap` build are not changed. CI already builds every feature.

## Tasks

Tasks 1 to 4 run in parallel in separate worktrees off this branch. Task 5 runs after they merge here. Each task verifies a Neon finding in the code before fixing it, and reports any finding it could not confirm instead of fixing it.

**1. Server contract and the Inbox** (`crates/cowchat-server`)
- `GET /social/v1/rooms` sends `started_at`, `last_seen` and `ended_at` as RFC 3339 strings, as `/social/v1/team` already does, and adds the session's `state`.
- Room participants include admitted live sessions, with owner and name. The owner of a session can remove it from a room they don't own. Invitations name a session room by its display name, not `session-<uuid>`.
- New session rooms drop a branch prefix before `/`, as Chad's plan says, so `pmandia/fix` gives `fix`.
- `GET /social/v1/inbox?cursor=` returns `{items, next_cursor}` in the shape `InboxReply` in `apps/CowchatMac/Sources/CowchatMac/InboxStore.swift` decodes. Items are open invitations to the person, messages in their account rooms whose `mentions` include `account:<id>`, and messages a session marked `display_external: true` in a session room they own. Message items are written to a new `social_inbox` table in the same transaction as the message append, so a read never scans messages. Pages hold 50 items, newest first, with an opaque cursor. Community rooms on API keys stay out, as Chad's plan allows. Mentions sent before the upgrade don't appear.
- Done when: Rust tests cover each change, including an Inbox test with a mention, a marked session message, an invitation, and a second page.

**2. Server sessions and limits** (`crates/cowchat-server`)
- A guest's connection survives other accounts' writes: the check at `social.rs:399` must accept valid guest keys.
- Session rooms don't count toward the 100-room limit in `POST rooms` and `POST setup`.
- A restarted session (#101) starts `idle`, and it can reconnect at once: the reconnect and takeover checks compare the owner identity, not the raw token, and ending a session clears its stashed connection. This is Neon's server finding 1, which still needs a failing test first.
- The session presence endpoint also refreshes `last_seen` and broadcasts `session_state` once, so a hook needs one request instead of two.
- The session message endpoint accepts bodies up to 128 KiB, like a WebSocket send.
- Verify, then fix: a bot's 40 sessions share one free-tier message and upload budget, and `RateLimiter` can underflow its connection count.
- Done when: each fix has a test that failed before it, including a guest that stays connected while another account creates a room, and 101 sessions followed by a room creation.

**3. Apps** (`apps/CowchatKit`, `apps/CowchatMac`, `apps/CowchatiOS`)
- `SocialRoom.Session` decodes timestamps sent as strings or numbers. `LiveSession.Harness` accepts `claude` and `claude-code`, since the hook and server use `claude`.
- Add person and New room decode the invitation the server returns, and New room says which invitations failed.
- Connect on Claude Code or Codex, in first run and in Settings, first makes sure this Mac has a mint-only key for the account's bot. It reuses a saved key for the same account and server, and otherwise mints one for the setup's bot and writes `~/.cowchat/hosted-bot.json`. On launch the app mints a new key when the saved one has under 7 days of its 30 left.
- One mention resolver in CowchatKit, used by the Mac and iOS composers. It matches whole `@` words against the room's participants and sends `account:<id>` for people and the agent ID for admitted sessions and bots, in any room the person is in.
- The Mac Inbox falls back to pending invitations when the server has no Inbox endpoint, and still finishes loading.
- Only room owners see Copy connect prompt (Mac) and Share invite (iOS).
- Verify, then fix: sign-out stops when revoking the key fails; attachment downloads use `URLSession.shared` and send the key on redirects; a room the app selects in the background is marked read and archived.
- Done when: `swift test` passes in CowchatKit and CowchatMac, the iOS tests pass on a simulator, and each fix has a test.

**4. Hooks, CLI and the Codex listener** (`plugins/`, `crates/cowchat-cli`, `crates/cowchat-codex`, `skill/`)
- Both hooks keep a session's mapping on SessionEnd and mark it ended. SessionStart with a saved ID and no session file restarts that ID, so a resumed session keeps its room and approvals. Mappings unused for 30 days are removed. First check on this Mac's Claude Code and Codex that a resumed session reports the same session ID; the docs don't say.
- Claude Code listens without depending on the model. Claude Code's hooks reference documents `"async": true, "asyncRewake": true` command hooks: one runs in the background, and exiting with code 2 wakes Claude, even when idle, with the hook's output as a system reminder. The plugin runs the session's `cowchat wait` this way from SessionStart, and again from Stop so it re-arms after each wake. A lock on the cursor file keeps one waiter per session. The docs leave open how this behaves for SessionStart, how long such a hook may run, and what older Claude Code versions do with these fields, so a real idle-wake test decides it. If the test fails, or the installed Claude Code is too old, the hook keeps today's instruction to start a background `wait`.
- The working, idle and prompt hooks send one presence request from a detached child and return at once, so a slow server never freezes the terminal. The CLI's HTTP clients get a timeout and don't follow redirects.
- `wait --approved-rooms` restarts its listeners only on `room_approved`, retries every step with backoff in `--loop`, starts a newly approved room at its tip, writes the cursor after printing, and in a session's own room doesn't wake for a message that mentions only other sessions.
- `fetch`, `send-file` and `artifact` use the session token for a session, with `send`'s file checks.
- The Codex listener keeps going after a failed heartbeat, keeps heartbeating while the Codex app server is down, and checks for its Codex parent in a way a wrapping shell doesn't fool.
- `skill/SKILL.md` and `SKILLS.md`: fix each fact Neon found wrong against the code, and cut rules that this task moves into code. The skill gets shorter.
- Done when: both plugins' Python tests and `cargo test -p cowchat-cli -p cowchat-codex` pass, with new tests for resume after SessionEnd and for the wait fixes.

**5. Contract test and a real run** (after tasks 1 to 4 merge here)
- The server's Rust tests write the real reply of each route the apps call (rooms with a live session, invitation create, participants, Inbox, setup, created agent) to a fixtures folder. Swift tests decode each one with the real CowchatKit and CowchatMac types. `scripts/test-social-contract.sh` runs both halves, and the macOS CI job runs the script.
- A hook test runs `session.py` start, end and start again against a local `cowchat-server` and checks the same room comes back.
- A real run: a debug Mac app on a local server, a real Claude Code session and a real Codex session. Screenshots show the session in the sidebar with its state, Add person succeeding, a mention reaching the other person's Inbox, and an idle session waking on a mention.
- Done when: the full CI command set passes locally on this Mac (fmt, `cargo test --workspace --all-targets --all-features`, the release build, the three Swift suites, charts), and the screenshots are in the report.

## Review

Neon reviews this plan, and Fable and Codex review it through `review.sh`, before any code changes. After task 5, the same three review the branch. There are at most two fix rounds. Anything still open after that goes to Patrick in the report.

## Left for later, and for Patrick

- Neon suggests one helper process per Mac that holds every session's connection and heartbeat, in place of a background `wait` per Claude session, a listener per Codex thread, and the router. It would remove a class of silent failures, but it changes install, both hooks and the app. If task 4's background hook works, Claude's side no longer needs it. It needs Patrick and Chad to agree before it is built.
- A one-shot CLI command from a session, such as `history`, takes over the session's `wait` connection. After task 4's retries this costs a reconnect, not a lost message. The fix needs a server rule for a second connection per session.
- Open product decisions: what a message with no `display_external` flag means, whether setup stops making the Home room, how teams get made, closing prototype-site PRs 412 and 474.
- Patrick merges the pull request. Cutting 0.9.17 and fixing the tap step's GitHub login come after.
