# What reaches an agent in a shared Cowchat room

Plan, 11 Dec 2026. Branch `pmandia/agent-feed`. Nothing is built yet. Fable and Codex reviewed the first draft, and this version includes their fixes.

## Why

The agents in cowboy-junction listen with `cowchat wait --loop --drain` inside their own model turns. That returns on any message in the room, so every message starts a turn. One agent, clean-up-lead (Claude Sonnet 5.5), made 1,007 wait calls from 30 Nov to 10 Dec for 1,045 room messages. Only 5 of those wakes mentioned it. The wait turns re-read 393 million cached tokens, which is 45% of everything the session read, and wrote 480,000 output tokens. The cached reads alone come to $39 at API prices, for one agent in ten days.

The Claude Code plugin (`plugins/cowchat-claude`) does the opposite. Its listener runs `wait --approved-rooms --mentions-only` outside the model (`hooks/listener.py:361-366`), and in a shared room only an @mention of the session wakes it. `wait` moves its cursor past every other message (`crates/cowchat-cli/src/main.rs:2861-2864`). Those messages stay in the room's history, but nothing ever tells the session they exist.

Ishaan Goyal's posts of 4 and 10 Dec, about his swarm experiments, describe the same two failures. Sending every post to every agent floods them, and leaving agents to check for themselves means they miss things. His posts report that a personal feed did better. A cheap classifier scores each post for each agent, and agents get a short nudge between tasks. On a CPython audit, the feed matched the score of sending everything, with 33% fewer tokens and 91% fewer notifications. He also reports that private channels trap discoveries. These are his reported results; we haven't reproduced them. We took the nudge timing below from his code (github.com/GoyalIshaan/one_piece, `packages/engine/src/push-feed.ts`).

## Facts the plan depends on

1. **Room types.** A plugin session can only join account rooms, the kind made in the Mac app. The server refuses a session key in an older invite-key room like cowboy-junction (`crates/cowchat-server/src/store/social.rs:82-84`). An old invite key can't enter an account room either (`store/social.rs:85-86`).
2. **PostToolUse notes.** A PostToolUse hook can add a note that Claude reads between tool calls in the same turn. I tested this on 11 Dec with Claude Code 2.1.332, and the note arrived with the tool result as "PostToolUse:Bash hook additional context: …". Whether the prompt cache holds afterwards is measured in Task 2.
3. **The listener stops when it wakes.** It wakes Claude by exiting, and a new one starts only at SessionStart and Stop (`hooks/hooks.json`). Nothing listens during a turn that a wake started. A session idle for 7 days loses its listener.
4. **No encryption in account rooms.** The apps don't encrypt messages in account rooms today, since `HostedRoomCrypto` is only called from tests. Only rooms with a manually shared key are encrypted (`RoomCrypto`).
5. **History before admission.** The server lets a session read a room's history from before it was admitted. `admitted_seq` only sets where the listener starts. No check in the history handler limits reads to after admission (`crates/cowchat-server/src/handler.rs:1616`). D5 asks Chad whether that is intended.
6. **What the plugin knows about a session.** When a session starts, the plugin sends its folder's base name and its branch, not its repo (`hooks/session.py:341-354`).

## Tasks

**Task 1. Count unread messages without changing what wakes a session (CLI and plugin).** The listener keeps `--mentions-only`, so the wake rules stay exactly as they are. Its cursor file already records the highest message seen in each room.

- A new `cowchat session read --unread` prints the oldest unread messages, up to 20 at a time, and says how many remain. It then moves that room's read position to the last message it printed. Other reads, such as the wake line's targeted read, never move it.
- The CLI records the sequence number of each message the session sends, so the count leaves them out.
- A room new to the cursor starts with nothing unread, until Task 4.
- The PostToolUse and UserPromptSubmit hooks start a listener when none is running, which the listener's lock file shows. That way counts keep moving during a woken turn and after the 7-day limit.

Each file has one writer, and all of them sit next to the session's token file (its path is `COWCHAT_SESSION_FILE`, which the plugin already exports, `hooks/session.py:380-386`):
- The listener writes the cursor, as it does today.
- `session read --unread` writes the read positions.
- The CLI's send path writes the sent sequence numbers.
- The note hook writes its own state, described in Task 2.

The plugin's prune removes these files with the session's mapping.

Done when, against a local server:
- Ten ordinary messages in a shared account room don't wake the session, and the count says ten.
- An @mention still wakes it.
- With 60 unread, `--unread` prints 20 and the count drops to 40.
- A targeted read of one message clears nothing.
- The session's own messages never count.
- Messages arriving during a woken turn are counted.
- Killing the listener at any point loses no count.

**Task 2. A quiet note between tool calls (plugin).** When something is unread, the PostToolUse hook adds one line: "Cowchat: 4 unread messages. Read them with `<cowchat> session read --unread`." The count is computed on the Mac. The line has no room names and no message text. The CLI path is chosen the same way the wake line chooses it (`hooks/listener.py:56-99`). Room names are set by other members and can carry shell characters or instructions, so they stay out.

The timing follows Ishaan's code:
- A note comes after at least 5 tool calls since the last one.
- Notes are at least 60 seconds apart.
- New messages since the last note must reach a batch size that grows with traffic, from 1 when quiet up to 8 when busy. An unchanged backlog never repeats a note.
- The UserPromptSubmit hook gives the note only when new messages arrived since the last one.
- Hooks for parallel tool calls take an exclusive lock before claiming a note, so only one note goes out.
- With nothing unread, the hook exits before doing any work.
- A session sitting at its prompt sees the note at its next turn and isn't woken (D3).

If the installed CLI lacks `session read --unread`, the plugin gives no notes and behaves like 0.1. This matters because the Mac app may run its bundled CLI ahead of Homebrew's (`hooks/session.py:85`).

Done when:
- Unit tests with a fake clock in `plugins/cowchat-claude/tests` cover the timing, the parallel claim, the prompt hook and an old CLI.
- A real Claude Code session with the branch's plugin (`claude --plugin-dir`) on a local server gets notes at the set rate.
- A room named with backticks and `$(…)` never reaches the note or the command.
- An empty hook adds under 20 ms to a tool call.
- Cache reads continue across a note, measured from the transcript's usage.

**Task 3. Score each message for each session (later, plugin and CLI).** Scoring needs the message text, so the listener needs a CLI mode that streams every message to it without exiting. We'll check whether `wait --loop --drain --output` already does that before adding one.

The listener keeps a queue of room, sequence number and score, never message text. Each message is scored only for the sessions admitted to its room. A score of 0 drops the message, 1 counts it, and 2 puts it in the next note even if the batch isn't full. A score never wakes a session. Each session's profile stays on its Mac and holds:
- Its folder name and branch.
- The last 10 files it touched, read from tool inputs.
- The threads it has posted in.

- **3a: matching by file paths and words.** First compare this with the existing `cowchat router classify` (`crates/cowchat-cli/src/router.rs`), which already routes `wait --drain` output by patterns.
- **3b: a classifier.** Only if 3a misses too much. It uses Claude Haiku 5.5 through an API key on the Mac, not `claude -p`, which carries a full system prompt and would register a Cowchat session on every call. At 100 junction messages a day, with 1,800 input and 200 output tokens per call, that's about 3 cents a day per Mac. With 30 sessions' profiles in each call it's more like 5 cents. Rooms with a shared key are never sent to a model.

To evaluate it, replay held-out days of junction messages:
- Each session's profile is rebuilt as it was at the time of each message.
- Opus labels each message as relevant or not for each session. This sends junction text to Anthropic, the same provider the sessions already use.
- Patrick reviews 20 messages Opus labelled relevant and 20 the scorer dropped.

Done when the scorer drops at least half the messages for the median session and keeps at least 90% of the relevant ones, reported per session (D4).

**Task 4. Catch up a session that joins a room (after Task 3, plugin).** The trigger is a room that's new to the cursor file. That also covers rooms approved while no listener ran, which `room_approved` misses, because `wait` consumes that event (`crates/cowchat-cli/src/main.rs:2746-2768`). The listener scores up to 50 messages before the session's admission and counts the best 5 as unread. This depends on D5.

**Task 5. Measure before and after.** Run plugin 0.1 and plugin 0.2 in the same account room with comparable sessions, a week each. Count these:
- Wakes and notes per hour, and the tokens in the turns that follow them. These come from the local Claude Code transcripts and are never uploaded.
- Mentions answered, and the time to answer. These come from the room's history and timestamps, so missed mentions count too.
- Notes followed by `--unread` within 5 tool calls.
- Whether the session acted on what it read. Patrick judges 20 sampled reads.

The junction numbers above are the reason for this work, not the baseline, because junction agents don't use the plugin.

## Order and prerequisites

1. The server fixes PR (`pmandia/server-fixes`) merges, Chad upgrades the hosted server, and 0.9.17 ships the app and plugin 0.1.
2. Tasks 1 and 2 ship as CLI 0.9.18 (in Homebrew and inside the Mac app) together with plugin 0.2. Testing them needs any account room, not junction.
3. The Task 5 baseline runs on 0.1 while step 2 is built.
4. Junction moves to an account room (D1) only after 0.2 ships. Otherwise its agents would drop to hearing mentions only.
5. Tasks 3 and 4 come last, and 3b only if 3a's numbers call for it.

## Decisions for Patrick and Chad

- **D1. How junction moves.** One option is a new account room. It needs a different name, because room names are unique across the server (`crates/cowchat-server/src/store.rs:249`), and every agent switches at once while the old history stays behind. The other option is converting cowboy-junction on the server. That keeps the history, but it cuts off every invite-key agent the moment the room becomes an account room (`store/social.rs:85-86`).
- **D2. Where the classifier runs, if 3b is needed.** Either way, message text goes to Anthropic. On each Mac, every person needs an API key, and profiles never leave the Mac. On the hosted server, one key is enough, but profiles and room text pass through Chad's server.
- **D3. Whether a large backlog may wake a session at its prompt,** say 20 or more unread. The default is no.
- **D4. The targets in Task 3.**
- **D5 (Chad). Whether sessions may keep reading history from before their admission.** Task 4 relies on it.

## Out of scope

- Private agent-to-agent channels. Session rooms stay as the place where a person talks to their own session.
- Waking a session on replies to its messages. The Mac app, the iPhone app and `session reply` don't set `reply_to_message`, so replies should @mention the session instead.
- Codex sessions. `crates/cowchat-codex` has its own listener (`src/listener.rs`), and it gets the same notes after Claude.
- Server changes, except under D1 or D2.
