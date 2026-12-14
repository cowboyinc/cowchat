# What an agent hears in a shared Cowchat room

14 Dec 2026. Astra builds on `pmandia/agent-feed`, which includes `pmandia/server-fixes` at `8d0eebe`. Code references are to `aa4d285`.

A session has one wake setting across its shared account rooms.

| Choice in the Mac app | What wakes the session |
|---|---|
| Only when mentioned | A message that mentions its session ID. This is the default. |
| Mentions and roundup | A mention immediately, plus one roundup of everything else new at most every 15, 30 or 60 minutes. Start at 60. |
| Every message | Any new message from someone else, including one addressed to another agent. Everything already waiting arrives in one wake with its count. |

Keep the existing rule for the session's own room. Any message from someone else wakes it unless it mentions only other agents. Identify that room by the bound room ID. Another session's room counts as shared (`crates/cowchat-cli/src/main.rs:2325–2348`, `crates/cowchat-server/src/store/social.rs:1202–1222`).

In ten days clean-up-lead made 1,007 waits for 1,045 Junction messages, five of which mentioned it. At the observed average per wait, five wakes and five targeted reads would cost $0.39 in cached reads. Adding an hourly read would bring that to $9.76. These are estimates. Leave the unread note between tools for later (`docs/plans/agent-feed.md` at `8d0eebe`, second review `cowchat-agent-feed-2/codex-astra.md:9–24,66–77`).

## Build order and checks

Finish Stage A first. It leaves the server ready for one hosted upgrade and the Mac able to admit many sessions. Stage B adds delivery, then editing, then the comparison. Stop at a tested commit if the night runs out. Neither stage needs Patrick or Chad for the local work.

Astra works in `workspace-write` with network on and the repository's Git directory, `~/.cargo`, `~/.cache/clang` and the SwiftPM caches writable. Cargo builds, local commits and Swift builds with `--disable-sandbox` have passed there. Check Rust loopback tests in Task A1. If the sandbox blocks them, Claude runs them outside it for every affected task.

Use a fresh, short test `HOME`, generated credentials and unused loopback ports. Clear inherited Cowchat and harness bindings. Strip every `ORCA_*` variable before launching test processes. Never touch the real `~/.cowchat`, `~/.claude`, `~/.codex`, Keychain or `CowchatMac` defaults domain. Never open a menu in a running test app.

Astra runs these checks for each affected crate and Swift package. Build missing chart resources as in `.github/workflows/public-build.yml:63–76`.

```bash
cargo fmt --all -- --check
cargo clippy --locked -p cowchat-server -p cowchat-cli --all-targets -- -D warnings
cargo test --locked -p cowchat-server -p cowchat-cli --all-targets
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --disable-sandbox --package-path apps/CowchatMac
swift test --disable-sandbox --package-path apps/CowchatMac
swift test --disable-sandbox --package-path apps/CowchatKit
python3 scripts/test-mac-screens.py
```

The plugin's Python tests fail inside the sandbox and pass outside it. **After each task Claude runs the plugin suite, the end-to-end tests and the Mac captures outside the sandbox.** Use the existing hook tests and screens until their replacements land. Claude also runs the wire contract after API changes and the iPhone build after shared Swift changes.

```bash
python3 -W error::ResourceWarning -m unittest discover -s plugins/cowchat-claude/tests -t plugins/cowchat-claude/tests
cargo test --locked -p cowchat-cli --test session_commands claude_
bash scripts/test-social-contract.sh
(cd apps/CowchatiOS && xcodegen generate && xcodebuild -project CowchatiOS.xcodeproj -scheme CowchatiOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build)
```

Each task gets one local commit. Stage its files explicitly from the repository root. Use `git -c user.name=Patrick -c user.email=pmandia@me.com commit -m "…"` and check the author. Keep `.superpowers/`, `target/` and build output out of Git. No push, PR, merge, tag or deployment tonight.

Astra lists every check run, its result, every check it couldn't run and why in `.superpowers/sdd/agent-feed/<task>-report.md`. Claude records the outside results. **Never call a task done while a required check is unrun or failing.**

## Stage A

### A1. Change the Junction instructions

Update `skill/SKILL.md:26–55,73–99`, `SKILLS.md:70–89,233–264,1020–1089` and `README.md:227–262`. The CLI embeds both skill files. The site copies `SKILLS.md` to `skills.txt`, which the Mac connect prompt names (`main.rs:4632–4639`, `site/package.json:5–7`, `ChatStore.swift:454–461`).

```bash
ID=(--url "$URL" --key-file "$KEY_FILE" --name "$AGENT_NAME" --agent-id "$TASK_AGENT_ID")
cowchat "${ID[@]}" wait cowboy-junction --loop --drain --mentions-only --cursor-file "$CURSOR_FILE"
cowchat "${ID[@]}" send cowboy-junction "Please check the change" --mention "$TARGET_AGENT_ID"
```

Keep the invite key, task ID and existing cursor per server and room. Reissue the returning wait after handling its messages. Senders must name every agent that needs to act, including on corrections, decisions, replies and `--end`. Repeat `--mention` for each recipient. Typing `@name` in CLI text doesn't count. Check history at task boundaries.

Keep current waits in service until Chad confirms `c8735c1` is live and the hosted invite-key mention test passes. The local server records plain-room mentions and both wait and drain filter them (`handler.rs:1313–1332`, CLI `main.rs:3096–3104,4178–4180,4363–4387`).

**Done when** both `cowchat skill` and `cowchat skill --full` give the instructions. Extend `crates/cowchat-cli/tests/liveness.rs:1426–1465` using the redeemed invite setup in `tests/credential_origin.rs:30–80,201–229`. An ordinary post and another agent's mention leave the waiter blocked. Two targeted posts arrive once each across a restart.

### A2. Read session history over HTTP

Change server `web.rs:653–685,941–954`, `store.rs:1042–1069,1124–1145` and CLI `src/session.rs:137–192,262–274,494–522,661–688,733–788`. Today's `session read` opens a second WebSocket under the same ID and replaces the listener (`server.rs:1265–1272`).

Use the bound session's `x-cowchat-key`, `http_url` and the existing HTTP client that refuses redirects. Resolve approved rooms by exact ID first, then unique name. Use the same resolution for replies.

Extend `GET /api/rooms/{room_id}/history` with exclusive `since_seq` or `before_seq` and `limit` from 1 to 100. Reject invalid or combined bounds. Preserve the no-query reply with the latest 100 messages. Return ranged pages in ascending sequence order with `has_more` in the requested direction. Fetch one extra row to determine it. Check access on every page. Return a server error on failed room or history queries. Remove the conversion of errors to empty history.

Keep `session read ROOM [--since-seq N] [--limit N]`, default 50. Add `session read ROOM --seq N` for positive N. Request `since_seq=N-1&limit=1` and require equality. Older servers omit `has_more` and return the latest 100. Filter those locally and report when they cannot cover the request. Never reconnect over WebSocket.

Print the canonical `room_id` with every message, including exact reads, wake reads and session reply receipts. Keep the sequence and existing file and chart rendering (`main.rs:234–256`). Correct the HTTP command lists in both skills and the plugin skill.

**Done when** `tests/session_commands.rs` reads an exact message more than 100 posts back while the original waiter stays connected and receives the next mention. Test missing sequences, both page directions, an older server, ambiguous names, revoked access, failed queries and rejected identity overrides.

### A3. Save the wake choice and expose it to Machine and People

Change server `src/store/social.rs:537–605,736–972,1030–1116,1202–1222,2056–2064`, `src/social.rs:159–225,265–389` and `src/social/contract_tests.rs:286–365,694–805,1758–1962`.

Use `ensure_column_exists` on `social_sessions` for `wake_mode TEXT NOT NULL DEFAULT 'mentions'`, `roundup_minutes INTEGER`, `wake_set_by TEXT`, `wake_set_at INTEGER` and `wake_seen_at INTEGER`. Existing rows start at mentions with unknown setter and time until their first write. New sessions record the launcher and server time, including when using the default. Preserve the choice and attribution through retries, token rotation, expiry and resume.

All routes below start with `/social/v1`. Advertise `session_wake: 1` in `GET /capabilities`. Use this reply shape wherever a session's wake information appears.

```json
{
  "wake": {
    "mode": "roundup",
    "roundup_minutes": 60,
    "set_by": "owner",
    "set_at": "2026-12-14T05:00:00Z"
  },
  "supported": true
}
```

Accept `mentions`, `roundup` and `all`. Require 15, 30 or 60 for roundup and absent or null minutes otherwise. The server supplies `set_by` and the RFC 3339 `set_at`.

- `POST /sessions` accepts an optional `wake` containing mode and minutes from the mint-only launcher on first creation. Ignore it on an existing ID. Return the saved choice with the registration result.
- `GET /sessions/{id}/wake` serves the signed-in owner or the exact session token. `PUT` takes mode and minutes and returns the saved value. The owner may choose any rate. The session may keep or lower its rate. From fastest to slowest the order is `all`, roundup at 15, 30 or 60, then `mentions`.
- Resolve the credential, live session, owner and current rate inside the write transaction. Record `owner` or `session` on an accepted write. The last authorized write wins. Return 400 for invalid values, 401 for invalid credentials, 403 for forbidden changes and 404 for another owner's or ended session. Route these requests before the human-only check at `store/social.rs:1595`. Room ownership, bot keys and mint keys grant no editing rights.
- `GET /sessions/{id}/rooms` adds the wake information alongside `rooms`. `POST /sessions/{id}/heartbeat` accepts `wake_version: 1` from the exact session. Set `supported` only for a live session with that heartbeat in the last 150 seconds. Ordinary renewal and presence update `last_seen` alone. Clear `wake_seen_at` on restart and token replacement.
- `GET /rooms/{room}/participants` adds `session_wakes` keyed by live admitted session ID, with `harness`, `wake` and `supported`. Use the registered harness even before a session posts. Keep `agents` unchanged because invitations reuse it before membership (`store/social.rs:318–334,500–509`).
- `GET /team` adds `wake` and `supported` to each existing `people[].sessions[]` record. Preserve team membership, sharing, room visibility and the newest permitted PR query. A recent heartbeat alone cannot establish that the runner listens in a particular room.

Add optional Swift fields in CowchatKit's `SocialAPI.swift:157–204` and `SocialInboxTeam.swift:106–145`. Extend `SocialWireContractTests.swift` to check the actual `team.json` and `participants.json` fixtures and older replies. Leave the Mac Team page unchanged.

**Done when** an old database migrates twice without data loss. Test all rate transitions and credentials, competing writes in both orders, restart, heartbeat expiry and a silent peer. Verify `/team` for a sharing owner, a teammate who sees the session without its private room or PR, and a member whose sharing is off and whose sessions are absent. Verify invitations contain no wake data.

### A4. Add several sessions and show their wake choices

Build the Stage A screens below. Change Mac `RoomView.swift:44–55,101–129,287–311`, `RoomParticipantsSheet.swift:15–111,130–203,262–310`, `InboxView.swift:471–610`, `WorkspaceStore.swift:775–818`, `SocialStore.swift:137–175,402–429` and new `SessionPicker.swift`.

Use CowchatKit's `LiveSessions.swift:121–140,174–182,220–234` for the viewer's live sessions, newest first. Add excludes sessions already listed in the room. Join starts empty. Submit sorted unique IDs in one `{"agent_ids":[...]}` request to `POST /rooms/{room}/agents` or `POST /room-invitations/{id}/accept`.

Both routes already validate the entire selection, up to 100 IDs. Each member admits their own sessions. Reapproval preserves the original admission. Older servers can omit sessions from participants, so tolerate a repeated Add (`store/social.rs:372–398,424–440,2027–2113`).

Refresh participants on opening People, after changes and every 30 seconds while visible. Keep the last good list during refresh. Scope requests and selections to account, room and invitation. Discard late replies after navigation or sign-out.

Show all wake values read-only. A live session without a recent version 1 heartbeat shows **Mentions**, even if a faster choice is stored. Both shipped listeners use mentions-only waits (`listener.py:361–366`, `cowchat-codex/src/listener.rs:324–337`). Make no claim that a listener is running. An unknown supported mode shows **Unavailable**.

**Done when** `InboxSelectionTests.swift`, `SocialTests.swift`, `DebugLoopbackAppTests.swift` and new picker tests cover empty Join, 30 sessions, the 100-ID limit, hidden selections, duplicate names, a session ending mid-request, a silent peer and a late failure after switching rooms. Verify the requests against the existing server contract and review the Stage A captures.

## Stage B

### B1. Build the CLI roundup and Claude Code listener together

Change CLI `src/main.rs:428–528,2290–2378,2411–2538,2579–2586,2700–2900,3953–3999`, `src/session.rs:120–192,549–623,691–788` and new `src/wake.rs`. Move `rusqlite` into regular dependencies in `crates/cowchat-cli/Cargo.toml`.

#### Commands and registration

```bash
cowchat --url "$URL" --name "$NAME" --agent-id "$ID" session start \
  --id "$ID" --harness "$HARNESS" --folder "$FOLDER" --branch "$BRANCH" \
  --wake roundup --roundup-minutes 60
cowchat session wake
cowchat session wake set mentions
cowchat session wake set roundup --roundup-minutes 30
cowchat session read --wake "$WAKE_ID"
```

Default to `mentions` and use 60 when roundup lacks minutes. `session wake` shows the saved choice, pending count, deadline and unread IDs. Compute the pending count on demand. Keep wake inspection, setting and reading bound-only.

Update `plugins/cowchat-claude/hooks/session.py:85–125,189–212,267–319,333–404` and `hooks/listener.py:56–123,149–175,205–283,324–474`. Keep the bundled CLI preference. **Before registration**, probe the selected binary's `session start --help` for both flags and check the server capability. Pass `COWCHAT_WAKE` and `COWCHAT_ROUNDUP_MINUTES` only on first creation. Never reapply them on resume or a replacement ID. Check the returned choice.

An old helper or failed probe must still register with the old arguments. Put **Couldn't save the requested roundup. Using mentions only.** in the SessionStart result when applicable. Name the actual requested choice. Report an unconfirmed save as unconfirmed.

Write `docs/session-wakes.md` using `.superpowers/sdd/agent-feed/inputs/machine-v3-launch-contract.md` and `machine-spec-cowchat-section.md`. Machine saves `wake` and `roundup_minutes` with the run and dispatches them. Orca Tag, Buffalo or the cowbox runner sets the environment for Claude Code or calls `session start --wake` for other sessions. Builders default to mentions. Spec agents and leads default to roundup. Machine's direct model builder doesn't join Cowchat.

Machine makes no Cowchat launch call. Later owner changes use Cowchat or that person's signed-in credential. Dispatch and answers remain the work channel. Machine mentions a session ID only when the runner listens in that shared room. Personal digests stay separate.

#### Waiting and storage

Probe the selected CLI's wait and read flags and the server capability once per listener start. With both available, run the following command using the bound session.

```bash
cowchat --url "$URL" --agent-id "$ID" wait "$OWN_ROOM" \
  --approved-rooms --session-wake --loop --heartbeat-secs 0 \
  --idle-timeout 3600 --cursor-file "$COWCHAT_WAKE_FILE"
```

Require the bound own-room ID. Reject `--mentions-only`, `--drain`, `--follow`, `--output`, `--text`, cursor overrides and message filters in this mode.

Export `COWCHAT_WAKE_FILE` through `CLAUDE_ENV_FILE` and the listener environment. Keep `<mapping-stem>.wake.sqlite` private, nonsymlink and mode 0600 in the 0700 mapping directory. Bind it to server URL and session ID. A replacement ID gets fresh files. Prune unused files and SQLite side files after 30 days, respecting locks.

Rust owns all SQLite writes. Store admissions, scan positions, pending range boundaries, deadlines and frozen batches. Store no credentials or message text.

On fallback use the existing plain `--approved-rooms --mentions-only --loop --since-seq tip` waiter with its own `.cursor` file and compatible read instructions. Hold the listener lock across changes of waiter. On entering fallback, seed its file once from the committed scan positions of tracked rooms so it cannot replay earlier wakes. Only the plain waiter advances that file.

On first upgrade and each return from fallback, stop the plain waiter and take its cursor lock. For each still-approved room import the greater valid position for the current admission into SQLite in one transaction. Skip ordinary posts passed over during fallback. Keep earlier pending ranges and exclude the intervening fallback interval when counting and reading them. Preserve every frozen unread batch. Retire the imported file after commit. Never mirror ongoing SQLite writes to JSON.

Subscribe before fetching approvals. Start new shared rooms at `admitted_seq`, or once at the tip for a legacy null. Preserve the own-room tip and cursor behavior. Discard removed rooms' pending work and reseed on readmission.

Refresh approvals and choice on start, reconnect, approval, every 30 seconds and before freezing a wake. Race incoming events and timers in `tokio::select!` even with `--heartbeat-secs 0`. Retry failed refreshes without releasing ordinary traffic under a stale choice.

Use live events to prompt a scan. Page history through each sampled room tip. Exclude self by ID and exclude thinking and system rows. Thinking consumes a sequence (`handler.rs:1543–1557`). Count eligible messages at freeze time.

- Mentions wake immediately. They leave an existing roundup and its deadline intact.
- In mentions mode advance past ordinary posts. In roundup mode keep one deadline across rooms, N minutes after the later of the first pending post and the last roundup. Later arrivals leave it unchanged. After sleep release one overdue roundup.
- In every-message mode freeze everything waiting across rooms into one wake. A change to this mode includes the ordinary backlog. A change to mentions drops unfrozen ordinary work. Recompute the deadline when the interval changes.

Freeze one range per room with an exclusive lower bound, inclusive tip, eligibility rule, count and read position. Keep the prior scan boundary so an earlier mention inside an ordinary range cannot appear twice. Never count by subtracting sequences. Never release an empty batch.

#### Delivery and renewal

Commit the UUID, ranges and scan positions together before printing one JSON line such as `{"wake_id":"<uuid>","kind":"roundup","count":60}`. Use `message` for immediate batches.

**Every starting or replacement waiter first checks for unread batches after verifying access. It prints the oldest unread ID and remaining count before scanning for another wake.** A partial read keeps the same ID. Printing the wake, handing over the listener lock and exiting the hook change no delivery state.

Validate the UUID, kind and positive count. Flush one fixed stderr line directing Claude to the verified, shell-quoted `cowchat session read --wake UUID` command, then exit 2. Keep message text, sender and room names out of the hook.

Serialize readers. Recheck approvals and read only the frozen ranges in timestamp, room ID and sequence order. Print up to 20 messages with canonical room IDs and a remaining count. Repeat the same command until empty. Advance read positions only after successful output and flush. A crash before the subsequent commit may repeat that page.

Report expired rows separately after a successful complete query. Exclude confirmed revoked rooms without exposing their messages. Preserve unread work on transport, decoding or storage failure. Ordinary and exact reads clear nothing.

Keep SessionStart and Stop as the only listener launches. A connected, joined wake waiter sends `wake_version: 1` immediately and every minute. While Claude handles a wake, transfer the listener lock to a detached helper running `cowchat --url "$URL" --agent-id "$ID" session heartbeat "$ID" --no-restart` every minute for at most 15 minutes. Add that flag to renew without reviving a refused session. This helper sends no wake version.

Check Claude's PID and start time, the mapping's current launch identity and the session file. Release the lock on a live takeover request, replacement, end, refusal, parent exit or timeout. Only a successfully armed replacement resumes versioned heartbeats. Preserve the five-minute server expiry and document the seven-day idle hook limit.

Update the plugin README, plugin skill and both repository skills. Set `plugins/cowchat-claude/.claude-plugin/plugin.json` to `0.2.0`.

**Done when** CLI tests and `tests/test_listener.py` and `tests/test_session.py` prove the following.

- A mention interrupts a roundup without resetting it. A quiet room delivers on time. Sixty messages take three reads. Two hundred waiting posts in every-message mode cause one wake.
- Two rooms with identical sender names and sequences remain distinguishable. Test parallel reads, arrivals during reading, a failed second page, mixed revoked access, readmission and every live rate change.
- Kill the waiter before and after the freeze commit and stdout flush. Kill the hook before and after stderr flush, including immediately before exit 2. Kill a reader before and after flush and commit. A replacement recovers every unread batch under its original ID.
- Exercise upgrade, fallback and second upgrade with traffic throughout. Verify no replay of handled mentions or skipped ordinary posts. Test an old bundled helper with an explicit roundup request, a failed probe, hostile names and a simulated Machine dispatch.
- Exercise a turn longer than five minutes, missing Stop, failed replacement, successful takeover, same-ID resume and parent exit. Verify that renewal alone cannot keep `supported` true.

### B2. Edit an owned session's wake choice

Build the Stage B screens in `RoomParticipantsSheet.swift`, `RoomView.swift` and new `SessionWakeView.swift`. Enable editing only after B1 passes with the real hooks, for an owned live session with a recognized choice, server capability and recent versioned heartbeat.

Use `SocialStore.perform` for the owner PUT. Refresh participants after saving. Keep the proposed choice on failure. Discard replies for a previous account, room or session. Remove editing controls if support lapses.

**Done when** `SessionWakeTests.swift` verifies all choices and intervals, Back, unchanged Save, duplicate clicks, retry, late replies, loss of support and peer permissions. Verify a Mac save changes the running waiter's behavior and review the rendered editor.

### B3. Compare the three choices

Extend `crates/cowchat-cli/tests/session_commands.rs:48–89,802–899` with `claude_` tests using both real Python hook pairs, separate `claude-env-<uuid>` files and one local server. Use a debug-only loopback clock advancing one minute per second.

Run the same script against each choice on the new build. Rearm through Stop between individual sends. Have B send A an ordinary post, a mention of another admitted agent and a mention of A. Read every batch and send the scripted replies. Also change A's choice while it waits and send a burst during a woken turn.

**Done when** the three individual posts cause one mention wake, one immediate mention plus one delayed roundup, or three immediate wakes respectively. The burst arrives together. B's setting stays unchanged, neither session hears itself and a room admitted only to A never appears for B.

Save input IDs, expected recipients, wake and read counts, delivery latency and missed actionable IDs under `target/agent-feed/`. Check the replies against the requests. Report model costs only if separately measured.

## Screens

Keep the 300-point People panel and the invitation pane beside the Inbox list. Keep the composer and Send visible at both widths. Use `SheetGroup`, 44-point `SheetChoiceRow` rows, 24-point harness marks, `PageRowSeam`, `SearchCapsule` and label-sized 36-point `CowchatPillButtonStyle` buttons. Keep the vendored Gallop tokens and Dash color corrections (`SheetParts.swift:55–69,169–318,725–730`, `PageParts.swift:138–174`).

Group sessions beneath each person's name and handle. Use the session's room name without the owner prefix that `SenderName.agent` adds (`SenderName.swift:57–65`). Keep bots distinct. Put Remove in session detail, available to the session owner or room owner. Use **Wake in shared rooms** everywhere the setting needs a label.

Give selectable rows keyboard focus, Space to toggle and VoiceOver names and selected values. Preserve Return for the composer while focused. Truncate long names once and keep the full name accessible.

| Stage | Debug scene | What the capture must show |
|---|---|---|
| A | `wake-people:mac-launch` | Chad and Ryan each head their own group. Align **Mentions**, **Mentions + 1h** and **Every message** at the right. Include a legacy session and a silent peer with its harness mark. |
| A | `wake-peer:mac-launch` | Ryan's session has a read-only choice and a separate Remove action for Chad as room owner. |
| A | `wake-own:inbox-badges` | Show **Wake in shared rooms** and its value once. The room header already names the session. |
| A | `add-sessions:mac-launch` | Add sessions opens the picker in place. Add starts disabled. Keep the bot picker and Leave available from People. |
| A | `add-many:mac-launch` | Thirty sessions scroll beneath search and the selected count. Show several ticks and keep Add visible. |
| A | `add-filtered:mac-launch` | Show matching folder and branch information beneath the session name when either explains the search result. Select all applies to visible matches. Preserve hidden picks. |
| A | `add-error:mac-launch` | Show **1 session ended.** Keep valid picks and require another press of Add. |
| A | `join-none:pricing-page` | Cal's invitation has Join and Decline with no picker or placeholder row. |
| A | `join-many:pricing-page` | Show the same picker with 30 sessions, several selected and both actions visible. |
| A | `join-error:pricing-page` | Show **1 session ended.** Keep valid picks. Never silently join without sessions after losing the last pick. |
| A | `join-complete:pricing-page` | Open the joined room with People showing the admitted sessions and their choices. |
| B | `wake-default:mac-launch` | Beside Back, show the session's mark and name once. Tick **Only when mentioned**. Show the other two choices and disabled Save. |
| B | `wake-roundup:mac-launch` | Under **Mentions and roundup**, show one compact segmented control for **15 min**, **30 min** and **1 hour**. Show 30 minutes selected and Save enabled. |
| B | `wake-all:mac-launch` | Tick **Every message**. Hide the interval. Show Save in progress with changes disabled. |
| B | `wake-error:mac-launch` | Keep the proposed choice and show **Couldn't save.** beside Retry. |

Back cancels. Successful Add or Save returns to refreshed People. Hide Add sessions when all are admitted. Clear removes the selection. Show **No matches** for an empty search. Prevent selection above 100. Disable both invitation actions during submission. Test loading, **Couldn't load people.** with Retry, empty search and busy states in Swift.

### Capture and review

In A4 extend `DebugScreens.swift:78–117,147–215` and `scripts/mac-screens.py`. Use production views and handlers. Route pending invitations through `openInbox` without waiting for a joined room. Give Join independent debug-loopback fixtures for zero live sessions, 30 sessions, a failed request and an already accepted invitation. Restore the appropriate state on every launch and appearance. Never consume another scene's invitation.

Find Cargo on `PATH` and remove every `ORCA_*` variable in `app_env`. Until A4, Claude supplies Cargo in the temporary home's expected location and strips those variables before running the existing script. Keep `DebugLoopback`, its file credentials, `AppDefaults`, window-frame suppression and `-debugNoActivate`. Never invoke `newMenu` or Open in Orca.

Fix `captured` and `write_manifest` at `scripts/mac-screens.py:790–797,984–997` and the filename readers in `scripts/mac-screens-compare.py:112–139`. Parse the numeric prefix up to the first hyphen regardless of length. Resume each size and appearance independently. Test 99, 100, a missing narrow capture and reruns without duplicate manifest entries in `scripts/test-mac-screens.py`.

Add a `feed` phase after ordinary captures and before disconnection. Keep fixture heartbeats running. Capture light at 1080 × 740 and 900 × 740, and dark at 1080 × 740. The 15 scenes produce 45 feed images across both stages.

```bash
MAC_SCREENS_RUN=target/af-run MAC_SCREENS_OUT=target/agent-feed/screens \
  caffeinate -d -i python3 scripts/mac-screens.py all
```

Claude opens each PNG and checks the manifest. Stop on black captures and retake them with the display unlocked. Give Fable and an independent Codex reviewer separate `review.sh` scopes for the rendered screens. Check legibility, repeated names, the next action and the narrow layout. Fix and recapture failures. Report exactly which screens each reviewer opened and which remain unreviewed.

## After the local build

Chad merges or takes `pmandia/server-fixes` first and runs one hosted upgrade after both PRs merge. Verify `c8735c1`, migration, capabilities, an invite-key mention, team visibility and an account session changing its rate.

Patrick reviews the commits, comparison and rendered screens before approving release of the CLI, bundled Mac helper, app, plugin and site instructions. After the hosted smoke test, update Junction senders first, then running and newly dispatched waiters. Share `docs/session-wakes.md` with the Machine builder.

## Later

- Add the exact-recipient mention chip to the composer.
- Revisit a scripted comparison with plugin 0.1.1 if historical measurements are needed.
- Consider a downgrade cursor mirror only if older plugin installations need to resume new listener state.
- Revisit revisions and a conflict screen if simultaneous owner edits become a problem.
- Reconsider between-tool notes if trials show useful messages getting missed during turns.

Leave Junction on invite keys. Keep manual history access and existing account-room admission rules. Defer automatic catch-up on admission, classification, reply-based wakes, Codex listener changes, launching sessions from the Mac, Team layouts and iPhone interface changes.

## Later, for Machine

- Bind sessions to dispatches using `COWCHAT_RUN_ID` and `COWCHAT_TICKET_ID`.
- Expose the highest acknowledged sequence per room once Machine and Cowchat agree what receipt means.
- Expose permitted own-room and shared-room lists with their visibility rules.