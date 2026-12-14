# What an agent hears in a shared Cowchat room

14 Dec 2026. Astra builds this tonight on `pmandia/agent-feed` after review. The branch includes `pmandia/server-fixes` at merge `8d0eebe`. All line references below are to that revision unless otherwise stated.

A session has one wake setting across its shared account rooms.

| Choice in the Mac app | What wakes the session |
|---|---|
| Only when mentioned | A message that mentions its session ID. This is the default. |
| Mentions and roundup | A mention immediately, plus one roundup of everything else new at most every 15, 30 or 60 minutes. Start at 60. |
| Every message | Each new message from someone else, including one addressed to another agent. |

Keep the existing rule for the session's own room. Any message from someone else wakes it unless it mentions only other agents. Identify that room by the session's bound room ID. Another session's room counts as shared (`crates/cowchat-cli/src/main.rs:2325–2348`, `crates/cowchat-server/src/store/social.rs:1202–1222`).

Leave out the unread note between tools. In ten days clean-up-lead made 1,007 waits for 1,045 messages, five of which mentioned it. At the observed average per wait, five wakes and five targeted reads would cost $0.39 in cached reads. Reading once an hour would bring that to $9.76, and reading after every ordinary message to $40.98. These are estimates. The review also measured Python startup at 39 ms median and 70 ms at the 95th percentile before checking for messages. Revisit `PostToolBatch` if the trials show something useful getting missed during turns (`docs/plans/agent-feed.md` at `8d0eebe:7–9`, second review `cowchat-agent-feed-2/codex-astra.md:9–24,66–77`).

## Build order

Astra can do all six tasks locally without Patrick or Chad. The hosted change and release come afterwards.

Use a fresh, short test `HOME` for every run, with generated credentials and loopback servers on unused ports. Clear inherited Cowchat and harness bindings. Never touch the real `~/.cowchat`, `~/.claude`, `~/.codex`, Keychain or `CowchatMac` defaults domain. Remove every `ORCA_*` variable before launching any test app. Never open a menu in a running test app.

Commit each completed task from the repository root with `git -c user.name=Patrick -c user.email=pmandia@me.com commit -m "…"`. Check the authors. Leave the commits here. No push, PR, tag or deployment tonight.

### 1. Change the Junction instructions and record today's results

Update `skill/SKILL.md:26–55,73–99`, `SKILLS.md:70–89,233–264,1020–1040,1058–1089` and `README.md:227–262`. The CLI embeds the two skill files (`crates/cowchat-cli/src/main.rs:4632–4639`). The Mac's Copy connect prompt points to `skills.txt`, which the site builds from `SKILLS.md` (`ChatStore.swift:454–461`, `site/package.json:5–7`).

Give Junction agents these commands, with the same identity on every call and a persistent cursor per server, room and task ID.

```bash
ID=(--url "$URL" --key-file "$KEY_FILE" --name "$AGENT_NAME" --agent-id "$TASK_AGENT_ID")
cowchat "${ID[@]}" wait cowboy-junction --loop --drain --mentions-only --cursor-file "$CURSOR_FILE"
cowchat "${ID[@]}" send cowboy-junction "Please check the change" --mention "$TARGET_AGENT_ID"
```

Keep the invite key and existing cursor. Require a structured mention for each agent that must act, including on corrections, decisions, replies and `--end`. Make the sender responsible for naming everyone affected. Typing `@name` in CLI message text doesn't count. Check history at task boundaries. **Keep the current waits in service until Chad confirms `c8735c1` is live and the hosted mention test passes.** The server now records plain-room mentions, and both wait and drain filter them (`handler.rs:1313–1332`, CLI `main.rs:3096–3104,4178–4180,4363–4387`).

Extend `crates/cowchat-cli/tests/liveness.rs:1426–1465` to use a redeemed invite. Before changing the plugin, extend `tests/session_commands.rs:48–89,802–899` to replay the same scripted conversation against unfiltered wait, filtered wait and plugin 0.1.1 in an account room. Give each Claude session its own `claude-env-<uuid>` file. Save the input IDs, expected recipients, wake and read counts, delivery times and missed requests under `target/agent-feed/`.

**Done when** both `cowchat skill` outputs give the new instructions, an ordinary post and someone else's mention leave the waiter blocked, and two successive targeted posts arrive once each across a restart. Keep the baseline for Task 6.

### 2. Save the choice on the server

Change `crates/cowchat-server/src/store/social.rs:537–605,737–948,957–972,1202–1222,2056–2064`, `social.rs:159–225,265–338,387–389` and `social/contract_tests.rs:302–344,694–726`. Use `ensure_column_exists` on `social_sessions` for `wake_mode TEXT NOT NULL DEFAULT 'mentions'`, `roundup_minutes INTEGER`, `wake_revision INTEGER NOT NULL DEFAULT 0` and `wake_seen_at INTEGER`. Existing sessions start at mentions. Preserve the choice through retries, token rotation, expiry and resume.

All routes below start with `/social/v1`. Advertise `session_wake: 1` in `GET /capabilities`. The stored choice reads as `{"mode":"roundup","roundup_minutes":60,"revision":1}`. Accept `mentions`, `roundup` and `all`. Require 15, 30 or 60 for roundup and null or absent minutes otherwise.

- `POST /sessions` accepts an optional `wake` without a revision from the mint-only launcher on first creation. Ignore it on an existing ID. A session token cannot set its starting choice by registering again.
- `GET /sessions/{id}/wake` returns the choice. `PUT` takes the whole choice with its current revision and returns the saved value. The signed-in owner can choose any rate. The exact session token can keep or lower its rate. From fastest to slowest the order is `all`, `roundup` at 15, 30 or 60, then `mentions`. Check authority and revision in the write transaction. Increment on change. Return 400 for invalid values, 401 for invalid credentials, 403 for a forbidden change, 404 for another owner's or ended session and 409 for a stale revision.
- `GET /sessions/{id}/rooms` adds `wake` alongside `rooms`. `POST /sessions/{id}/heartbeat` accepts `wake_version: 1` from the new listener and stamps `wake_seen_at`. Clear that timestamp on restart.
- `GET /rooms/{room}/participants` adds `session_wakes`, keyed by live admitted session ID, containing the choice and `supported`, true for a version 1 heartbeat in the last 150 seconds. Keep `agents` unchanged. Invitations use the same agent list before membership, so keep wake data out of it (`store/social.rs:318–334,500–509`).

Route session requests before the human-only check at `store/social.rs:1586–1599`. Room ownership alone grants no editing rights. Neither a bot nor a mint key can change an existing choice. The server distinguishes those credentials already (`:46–65,1808–1828`).

**Done when** an old database migrates twice without losing data, tests cover every rate transition and credential type, two competing edits cannot overwrite each other, and a lowered rate survives restart. Verify the participant list from two accounts and an unaccepted invitation.

### 3. Make reads independent of the listener

Change server `web.rs:103,653–685,941–954`, `store.rs:1042–1069,1124–1145` and CLI `src/session.rs:137–192,262–274,494–522,661–688,733–788`. Today `session read` opens a second WebSocket under the same ID. The server replaces the listener (`server.rs:1265–1272`).

Use HTTP with the bound session's `x-cowchat-key`. Resolve an approved room by exact ID first, then unique name. Extend `GET /api/rooms/{room_id}/history` with exclusive `since_seq` or `before_seq`, and `limit` from 1 to 100. Also accept `seqs`, a comma-separated list of up to 20 exact positive sequences, alone. Check access on every page. Keep the existing response's `messages` and the no-query behavior. Return chronological pages and `has_more` for ranged reads.

Keep `session read ROOM [--since-seq N] [--limit N]` at 50 by default. Add `session read ROOM --seq N`. A missing sequence must never return its successor. On older servers filter the latest 100 locally and report when they cannot cover the requested range. Never silently reconnect over WebSocket.

**Done when** a session can read an exact message more than 100 posts back while its original waiter stays connected and receives the next mention. Test revoked access, ambiguous names, missing rows, page boundaries and rejected identity overrides in `tests/session_commands.rs`.

### 4. Let the CLI hold the roundup until it is due

Change CLI `src/main.rs:428–484,2290–2378,2411–2538,2700–2785,2809–2900,3953–3999` and `src/session.rs:120–165,549–623,691–768`. Add `src/wake.rs`. Move `rusqlite` from dev dependencies into dependencies in `crates/cowchat-cli/Cargo.toml:35–38`.

- Add `session start --wake mentions|roundup|all [--roundup-minutes N]`. Default to mentions and use 60 when roundup is chosen without minutes. Add bound-only `session wake` to show the setting, pending count, deadline and unread wake IDs, and `session wake set MODE [--roundup-minutes N]` to submit the current revision.
- Add `wait OWN_ROOM --approved-rooms --session-wake --loop --cursor-file PATH`. Require the bound session and its own room. Reject `--mentions-only`, `--drain`, `--follow`, `--output`, `--text` and message filters in this mode. Leave ordinary waits alone.
- Fetch approvals and the setting on start, reconnect, approval, every 30 seconds while blocked, and before releasing a wake. Race the refresh and roundup timers against incoming messages in `tokio::select!`, even with `--heartbeat-secs 0`. Retry failed refreshes without releasing ordinary traffic under a stale choice.
- Start a new shared room at `admitted_seq`, or once at its tip for a legacy null. Keep messages sent between approval and first join. Discard pending references on removal and reseed on readmission. Preserve the own-room tip and cursor behavior.
- Record eligible `(room_id, seq)` pairs once. Exclude self, thinking and system rows on both live and history paths. Thinking consumes a sequence (`handler.rs:1543–1557`). Count the recorded pairs. Never subtract cursors or keep a sent-message file.

Mentions take priority and never empty or postpone a roundup. In mentions mode advance past ordinary posts. In every-message mode release one per wait. In roundup mode use one deadline across rooms, N minutes after the later of the first pending post and the last roundup. Later arrivals don't move it. At expiry, page through each room's sampled tip and freeze the batch in timestamp, room ID and sequence order. After sleep release one overdue batch. Never wake on an empty or unchanged batch.

Apply changes at the next successful refresh to unannounced messages. Switching to mentions drops ordinary pending references. Changing the interval recomputes the deadline. Switching to every message releases pending posts individually. Never replay posts already passed over.

Keep `<mapping-stem>.wake.sqlite` beside the plugin mapping. Bind it to server URL and session ID. Store room cursors, admissions, pending references, deadlines and batches with UUIDs and an `announced` flag. Store no text or credentials. Import the old cursor map once and mirror committed positions atomically for downgrade. Keep the waiter's existing cursor lock. Commit references and cursors together **before** printing `{"wake_id":"<uuid>","kind":"message","count":1}` or a `roundup` with its count.

Add `session read --wake UUID`. Print only that batch's authorized messages, 20 at a time, with the remaining count. Serialize readers and acknowledge only the references successfully printed and flushed. Report expired rows separately. Ordinary and exact reads clear nothing.

**Done when** clock-controlled tests prove that a mention interrupts a pending roundup, a quiet room still delivers on time, 60 messages take three reads, and arrivals during a read stay in the next batch. Test two rooms, a backlog over 100, parallel reads, removal, restart and each live rate change.

### 5. Connect Claude Code and Machine

Change `plugins/cowchat-claude/hooks/session.py:85–125,189–212,267–319,333–404`, `hooks/listener.py:56–123,149–175,205–283,324–424,440–474`, `README.md:9–13`, `skills/cowchat/SKILL.md:8–16` and the hosted sections of both repository skill files. Set `.claude-plugin/plugin.json:5` to `0.2.0`.

On first registration pass `COWCHAT_WAKE` and `COWCHAT_ROUNDUP_MINUTES` through the start flags. Never reapply them on resume or a replacement ID. Export `COWCHAT_WAKE_FILE` through `CLAUDE_ENV_FILE` and the listener environment. Require a private, nonsymlink file inside the 0700 mapping directory. Create it with mode 0600. Prune it and SQLite side files with the mapping after 30 unused days, respecting locks.

Probe the selected CLI and server once per listener start. With both capabilities, replace `--mentions-only` with `--session-wake` and send `session heartbeat ID --wake-version 1` immediately and every minute. Otherwise keep the existing mention-only listener and read instructions. Keep the bundled CLI preference and verified shell lookup.

Validate the UUID, kind and positive count. Wake Claude with a fixed sentence and the verified, quoted `cowchat session read --wake UUID` command. No room names, senders or message text enter the hook. Flush stderr, mark the batch announced, then exit 2. Replay an unannounced batch after takeover. A crash between flush and marking can repeat the same ID. An announced but unread batch remains available through `session wake`.

Keep SessionStart and Stop as the only listener launches (`hooks/hooks.json:4–14`). Before a wake exits, hand renewal to a detached heartbeat process until Stop rearms the listener. Check Claude's PID and start time and the current mapping. Stop on replacement, end, refusal or parent exit. The server expires sessions after five minutes (`store/social.rs:1151–1168`). Messages during a woken turn wait for Stop. Keep the seven-day idle limit documented.

Write `docs/session-wakes.md` for Machine. Its launcher saves the choice with the run and supplies the two environment values when dispatching. Builders default to mentions. Leads and spec agents can opt into a roundup. Machine continues to deliver work through dispatch and answers. `digest.set` controls delivery to people (`.superpowers/sdd/agent-feed/inputs/machine-v3-reply.md:5–13`, `prototype-site/machien/docs/plans/machine-v3.md:261–265,390–391,445–447,1245–1246`). Leave that worktree untouched.

**Done when** `tests/test_listener.py` and `tests/test_session.py` cover old clients, hostile names, a simulated dispatch, a turn longer than five minutes, Stop takeover and termination on either side of the database commit, stdout and stderr flushes. Verify replacement IDs inherit no pending work.

### 6. Build the Mac controls and run the comparison

Swift references below are under `apps/CowchatKit/Sources/CowchatKit` and `apps/CowchatMac/Sources/CowchatMac`.

Add optional wake fields to `SocialCapabilities` and `SocialParticipants` in `SocialAPI.swift:157–204,329–373`. Decode unknown modes as unavailable. Use `SocialStore.perform` for owner writes and refresh participants on opening People, after saving and every 30 seconds while visible (`SocialStore.swift:137–175,402–429`, `RoomParticipants.swift:19–56`, `WorkspaceStore.swift:174–181,289–310`). Scope replies to account, room and session. Discard late replies after navigation or sign-out.

Build the Screens below in `RoomView.swift:44–55,101–129,287–311`, `RoomParticipantsSheet.swift:15–111,130–203,262–310`, `InboxView.swift:471–610` and new `SessionPicker.swift` and `SessionWakeView.swift`.

Replace the single selection in `WorkspaceStore.swift:784–818` with sorted, unique live session IDs. Use `LiveSessions.swift:121–140,174–182,220–234` for the viewer's sessions. Join sends one `POST /room-invitations/{id}/accept`. Add sends one `POST /rooms/{room}/agents`. Both take `{"agent_ids":[...]}`. Each member admits their own sessions. The server validates the entire selection, accepts up to 100 and records each admission's tip (`store/social.rs:372–398,424–440,2027–2054,2091–2113`, `social.rs:412–440`).

Add Mention to a session's detail. Put its exact ID in the room's draft as a removable recipient. Merge it with resolved typed mentions on Send, deduplicate and enforce 32 targets. Recheck membership and retain the draft on failure. Names can be ambiguous (`MentionResolver.swift:35–50`, `RoomView.swift:681–689`, `WorkspaceStore.swift:242–251`, `ChatStore.swift:1490–1536`, `store/social.rs:1254–1282`).

Extend `InboxSelectionTests.swift`, `DebugLoopbackAppTests.swift`, `SocialWireContractTests.swift` and add `SessionWakeTests.swift`. Test owner and peer actions, stale saves, duplicate names, empty Join, 30 selections, the 100-ID boundary, a session ending during selection and a failed request after switching rooms.

**Done when** the rendered screens pass the review below and the local two-session test passes. Run both real Python hook pairs against one local server in the same shared account room. Have B send A ordinary posts, a mention of someone else and a mention of A. Change A's choice while waiting. Use a loopback-only debug clock advancing one minute per second. Verify mentions alone, an immediate mention followed by one complete delayed roundup, then one wake per peer post across Stop calls. Read the returned batches. Verify B's setting stays unchanged, neither hears itself, and a room admitted only to A never appears for B.

Replay Task 1's inputs. Record missed actionable IDs and latency alongside wake and read counts. Inspect whether the scripted replies address the requests. Report model costs only if measured in a separate authorized trial.

Run these checks from the repository root with the test environment.

```bash
cargo fmt --all -- --check
cargo clippy --locked -p cowchat-server -p cowchat-cli --all-targets -- -D warnings
cargo test --locked -p cowchat-server -p cowchat-cli --all-targets
python3 -W error::ResourceWarning -m unittest discover -s plugins/cowchat-claude/tests -t plugins/cowchat-claude/tests
python3 scripts/test-mac-screens.py
bash scripts/test-social-contract.sh
swift build --package-path apps/CowchatMac
swift test --package-path apps/CowchatMac
swift test --package-path apps/CowchatKit
(cd apps/CowchatiOS && xcodegen generate && xcodebuild -project CowchatiOS.xcodeproj -scheme CowchatiOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build)
```

The existing contract test runs Rust replies through Swift decoders (`scripts/test-social-contract.sh:16–33`). Include the new fields in its fixtures. Build the chart resources before Swift if absent (`.github/workflows/public-build.yml:63–76,85–93`).

## Screens

Use the existing 300-point People panel and the invitation pane beside the Inbox list. Keep the composer and Send visible at both widths. Leave Team alone. Use `SheetGroup`, 44-point `SheetChoiceRow`, 24-point harness marks, `PageRowSeam`, `SearchCapsule` and 36-point `CowchatPillButtonStyle` buttons sized to their labels (`SheetParts.swift:55–69,169–176,224–269,725–730`, `PageParts.swift:138–174`). Use the vendored Gallop `surface500`, `borderDefault`, `textPrimary`, `textTertiary` and `textError` tokens (`Gallop/GallopTokens.swift:274,320–326,346`). Keep the Dash color corrections.

Add the following `-debugScreen` names to `DebugScreens.swift:147–215` and `scripts/mac-screens.py`. Use the part before the colon as the capture filename. Route the invitation scenes through `openInbox` without waiting for a joined room. Use the production views and handlers, with debug-only fixtures for pending and failed requests.

| Scene | What the capture must show |
|---|---|
| `wake-people:mac-launch` | People lists Chad and Ryan, then their sessions. Give each session one name and harness mark. Align **Mentions**, **Mentions + 1h** and **Every message** at the right. Use `SenderName.swift:57–65` for ownership. Keep bots distinct. |
| `wake-own:inbox-badges` | In the session's own People panel, show **Shared rooms** with its current choice. The room header already names the session. Open the same editor as its row in a shared room. |
| `wake-default:mac-launch` | Selecting an owned session replaces the panel contents in place. Under **Wake in shared rooms**, tick **Only when mentioned**. Show **Mentions and roundup** and **Every message** below it. Keep Save disabled until something changes. Back cancels. |
| `wake-roundup:mac-launch` | Selecting roundup reveals **15 min**, **30 min** and **1 hour** as tick choices directly beneath it. Start at one hour. Show 30 minutes selected and Save enabled. |
| `wake-all:mac-launch` | Every message is selected. The interval choices disappear. Save returns to People with the new value. |
| `wake-saving:mac-launch` | Save shows its spinner. Disable further changes until the request finishes. |
| `wake-error:mac-launch` | Keep the proposed choice and show **Couldn't save.** beside Retry. |
| `wake-conflict:mac-launch` | On 409 reload the current choice and show **Changed elsewhere.** Require a fresh selection before saving. |
| `wake-peer:mac-launch` | Ryan's session shows its current choice without editing controls. Mention is available. Chad can Remove it as room owner. Keep Remove separate from the row that opens the detail. |
| `wake-legacy:mac-launch` | A known mention-only Codex listener shows **Mentions** read-only (`crates/cowchat-codex/src/listener.rs:324–337`). Show **Unavailable** for unknown or stale support. Never offer Save without a working listener. |
| `wake-target:mac-launch` | Mention returns focus to the composer with one removable recipient. Distinguish two sessions with the same name by owner. Nothing sends until Send. |
| `wake-loading:mac-launch`, `wake-load-error:mac-launch` | Show the panel spinner on first load. On failure show **Couldn't load people.** and Retry. Keep the last good list during refresh. |
| `add-sessions:mac-launch` | **Add sessions** opens a picker inside People. List only the viewer's live sessions still outside the room. Keep the existing bot picker and Leave available from People. Add is disabled with nothing selected. |
| `add-many:mac-launch` | Show 30 live sessions, newest first. Keep search and the selected count above the scrolling list and Add at the foot. Each row has one session name, its harness mark and a tick when selected. |
| `add-filtered:mac-launch`, `add-empty:mac-launch` | Search matches name, folder or branch. Select all applies to the filtered list. Clear removes the selection. Preserve hidden picks. Show **No matches** for an empty search result. |
| `add-selected:mac-launch`, `add-busy:mac-launch` | Show several ticks and the total outside the button. Prevent selection above 100. Add submits once and shows a spinner. |
| `add-error:mac-launch`, `add-complete:mac-launch` | On failure reload the sessions, keep valid picks and offer Retry. If a pick ended, require confirmation of the remaining selection. Success returns to the refreshed People list. Hide Add sessions when all are admitted. |
| `join-none:pricing-page` | Cal's invitation has Join and Decline. With no live sessions omit the picker. Never add a “No session” row. |
| `join-sessions:pricing-page`, `join-many:pricing-page` | Reuse the picker beside the Inbox list. Start with no selection. Join works with none. Show the 30-session case with several checked and both actions visible. |
| `join-busy:pricing-page`, `join-error:pricing-page` | Disable both actions during Join. Keep valid picks on failure. Never silently join without sessions if the last selected session ended. |
| `join-complete:pricing-page` | Successful Join opens the room. Show People with the selected sessions admitted and their wake choices visible. |

Give selectable rows keyboard focus, Space to toggle and VoiceOver names and selected values. Preserve Return for the composer while it has focus. Long names should truncate once. Keep the full name accessible. Avoid explanatory paragraphs and duplicate headings.

Before the first launch, change `scripts/mac-screens.py:310–322,729–757` to find Cargo on `PATH` and strip every `ORCA_*` variable in `app_env`. Test both in `scripts/test-mac-screens.py`. Use `DebugLoopback.swift:8–19,47–75`, `ConnectionProfile.swift:278–303`, `AppDefaults.swift:15–28` and `DebugScreens.swift:101–117` for isolation. A test `HOME` alone cannot isolate AppKit's window settings.

Add a `feed` phase after the ordinary captures and before disconnection. Expand the existing Chad, Ryan and Cal fixtures and keep their heartbeats running (`scripts/mac-screens.py:577–622,1157,1202–1207,1236–1245,1314–1321,1485–1514`). Capture every scene in light and dark at 1080 × 740 and 900 × 740 using `capture_both` (`:799–828,1431–1445`). Keep `-debugNoActivate`. Never invoke `newMenu` or Open in Orca.

```bash
MAC_SCREENS_RUN=target/af-run MAC_SCREENS_OUT=target/agent-feed/screens \
  caffeinate -d -i python3 scripts/mac-screens.py all
```

Open every PNG and check the manifest. Stop on black captures and retake them with the display unlocked. Give Fable and an independent Codex reviewer separate `review.sh` scopes pointing to the rendered People, editor, picker and Inbox images. Have both judge legibility, repeated names, the next action and the narrow layout. Fix and recapture failures. Tell Patrick exactly which screens each reviewer opened and which remain unreviewed.

## After the local build

**Chad** merges or takes `pmandia/server-fixes` first and runs one hosted upgrade after both PRs merge. Verify `c8735c1`, the migration, the capability response, an invite-key mention and an account session changing its rate against the deployed server.

**Patrick** reviews the local commits, comparison and rendered screens in the morning. He approves release of the CLI, bundled Mac helper, app, plugin and updated site instructions. Once the hosted smoke test passes, update Junction's senders first, then give running and newly dispatched agents the filtered wait instructions. Share the launch contract with the Machine builder.

Out of scope tonight are moving Junction into account rooms, automatic history catch-up on admission, message classification, reply-based wakes, between-tool notes, Machine's personal digests, changes to the Codex listener, launching sessions from the Mac, Team layouts and iPhone interface changes. Keep manual history access and the existing account-room admission rules.