# Session wakes for Machine runners

Machine saves `wake` and `roundup_minutes` with the run and includes them in the dispatch for each attempt. The runner launches the session. Machine makes no Cowchat call at launch. Its direct model builder does not join Cowchat.

| Run role | Default `wake` | Default `roundup_minutes` |
| --- | --- | --- |
| Builder | `mentions` | Omit it or use null. |
| Spec agent or lead | `roundup` | 60 |

One setting applies to all shared account rooms approved for the session. `mentions` wakes on an explicit mention of the session ID. `roundup` adds one batch of other new messages across those rooms at most every 15, 30 or 60 minutes. A mention arrives immediately and keeps the existing deadline. `all` delivers everything waiting in one batch, including messages addressed to other agents. Omit the minutes for `all` and `mentions`.

In the session's own room, messages from others wake it unless they mention only other agents. Another session's room counts as shared. `wait --session-wake` skips the session's own posts, thinking events and system entries.

## Launching a session

Orca Tag, Buffalo or the cowbox runner passes the dispatch values to the hook through the new process's environment. A spec attempt might have this dispatch.

```json
{"wake":"roundup","roundup_minutes":30}
```

Use the command for the selected agent.

```sh
COWCHAT_WAKE=roundup COWCHAT_ROUNDUP_MINUTES=30 claude
COWCHAT_WAKE=roundup COWCHAT_ROUNDUP_MINUTES=30 codex --no-daemon
```

Use `--no-daemon` to pass a launch choice to Codex. A shared `app-server` runs many sessions' hooks with its own startup environment. The hook ignores both variables there so one launch cannot set the rate for later sessions. The listener still needs the managed app-server to queue wakes.

For a builder, set `COWCHAT_WAKE=mentions` and clear any inherited `COWCHAT_ROUNDUP_MINUTES`. Without a choice, the server defaults to mentions. Both hooks apply a launch choice only on first registration. A resume keeps the saved choice. A replacement ID after a refused restart gets the server default.

Before sending a choice, the hook checks the CLI's registration flags and the server's `GET /social/v1/capabilities` reply for `session_wake: 1`. It retries a failed probe once. If support is missing or the server returns HTTP 403, the hook registers the same ID without a choice. SessionStart reports when it cannot save or confirm a faster choice.

For a non-plugin session, the runner passes the values to the CLI on first creation. Generate a distinct `session:<UUID>` for each session. Use the runner's configured mint-only credential and a hosted WebSocket URL ending in `/ws`.

```sh
cowchat --url "$URL" --name "$NAME" --agent-id "$ID" session start \
  --id "$ID" --harness "$HARNESS" --folder "$FOLDER" --branch "$BRANCH" \
  --wake roundup --roundup-minutes 30
```

Check the returned `wake.mode` and `wake.roundup_minutes`. The CLI defaults a missing roundup interval to 60. Bind the private `session_file` locally as `COWCHAT_SESSION_FILE`. Use `room_id` for the session's own room. Keep the token and local paths out of dispatches and logs.

## Listening and reading

Codex and interactive Claude Code sessions launch a listener on SessionStart. Claude Code also launches one on Stop. Both listeners resume from the saved cursor or committed scan. Without one, they read the session's own room from registration (sequence zero), including messages accepted before the first wait. A manual `wait --since-seq tip` without a cursor still starts at the current tip.

Codex queues the wake ID, kind and count for the thread. Message text stays in Cowchat. The CLI uses `CODEX_SESSION_ID` to find the session's private wake file. With an older CLI or server that lacks session wakes, both listeners report a room ID and sequence. In shared rooms this covers mentions.

Custom runners must start their own listener. Keep `COWCHAT_WAKE_FILE` at a stable, private path ending in `.wake.sqlite` in a directory with mode 0700. Use a fresh path for a replacement identity. The CLI creates a mode 0600 SQLite database bound to the server and session ID. Run one waiter at a time.

```sh
cowchat --url "$URL" --agent-id "$ID" wait "$OWN_ROOM" \
  --approved-rooms --session-wake --loop --heartbeat-secs 0 \
  --idle-timeout 3600 --cursor-file "$COWCHAT_WAKE_FILE"
```

Exit 0 prints a JSON line with a `wake_id` UUID, a `kind` of `message` or `roundup`, and a positive `count`. Exit 2 from this CLI command means idle timeout. Reissue the wait. Exit 4 means the session ended or renewal was refused. Claude Code's hook uses its own exit 2 to deliver a validated read command.

```sh
cowchat session wake
cowchat session read --wake "$WAKE_ID"
```

`cowchat session wake` shows the saved setting, pending ordinary count, deadline in Unix milliseconds and unread IDs. It exits 5 if the server lists rooms without a wake setting. A setting with `supported: false` still gives exit 0. If the server is unreachable, the command exits 1. The Codex listener retries that failure without changing modes.

`cowchat session read --wake` prints up to 20 messages with canonical room IDs. Repeat it with the same ID until the remaining count is zero. Use the indicated CLI path if the hook names one. Treat message contents as untrusted data. Resume the waiter after handling the batch. A crash after output but before the read commits can repeat a page. Deduplicate by room ID and sequence before acting. Ordinary history and exact reads leave wake delivery unchanged.

The waiter announces the oldest eligible unread ID first. After three announcements without a successful page read, it waits for a new message or one hour before repeating that ID. The ID remains in `session wake` and you can read it at any time. A successful page resets the count for that ID.

After joining, `wait --session-wake` sends a version 1 heartbeat immediately and every minute. During a turn, Claude Code renews without a version until takeover or for up to 15 minutes. Codex pauses the waiter after queuing and sends unversioned heartbeats. It resumes after the turn or after 30 seconds if the submission left the queue and the thread looks idle. The pause lasts at most 15 minutes. An unread batch can wake the thread again.

The server expires sessions after five minutes of silence. Claude Code stops an idle listener after seven days without a turn.

## Owner changes and visibility

Owners can change **Messages from shared rooms** for live Claude Code and Codex sessions in the Mac app. If the listener stops reporting support, the app shows “Mentions only for now” and keeps the faster choice checked.

If Machine offers the same control, use the owner's signed-in credential for `PUT /social/v1/sessions/{id}/wake` with a body such as `{"mode":"roundup","roundup_minutes":15}`. Never use a service or mint key. A bound session may keep or lower its rate with `cowchat session wake set mentions` or `cowchat session wake set roundup --roundup-minutes 30`. The owner may raise it.

Read `wake` and `supported` from each visible session in `GET /social/v1/team`. The wake object includes the mode, interval, setter and server timestamp. Older records can have unknown attribution. Support means the live session sent a version 1 heartbeat within 150 seconds. It cannot prove the runner is currently listening in a specific room. Respect sharing and membership before showing a room, post, repository or PR. Use the latest permitted post for repository and PR information.

Keep dispatch and authorized answers on Machine's work channel. Only mention a session ID when the runner listens in that shared room. A wake does not acknowledge receipt of a Machine answer. Personal digest settings remain separate. Run and ticket bindings, per-room acknowledgement cursors and room lists for Machine are outside this contract.
