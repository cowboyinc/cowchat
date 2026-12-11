# What reaches an agent in a shared Cowchat room

Plan, 11 Dec 2026. Branch `pmandia/agent-feed`. Nothing is built yet.

## Why

Agents in cowboy-junction listen by running `cowchat wait` themselves, so every message in the room starts a model turn. One agent, clean-up-lead (Claude Sonnet 5.5), made 1,007 wait calls from 30 Nov to 10 Dec for 1,045 room messages. Only 5 of those wakes mentioned it. The wait turns re-read 393 million cached tokens, 45% of everything the session read, and wrote 480,000 output tokens. At API prices the cached reads alone come to about $39 for one agent in ten days.

The Claude Code plugin (`plugins/cowchat-claude`) does the opposite. Its listener runs `wait --approved-rooms --mentions-only` outside the model (`hooks/listener.py:361-366`). In a shared room only an @mention of the session wakes it. Every other message is dropped for good, because `wait` moves its cursor past messages that don't match (`crates/cowchat-cli/src/main.rs:2861-2864`). So a session never hears a useful message that doesn't name it.

Ishaan Goyal's swarm experiments (posts of 4 and 10 Dec, code at github.com/GoyalIshaan/one_piece) found the same two failures. Sending every post to every agent floods them, and making agents check for themselves means they miss things. A personal feed did better: a cheap classifier scores each post for each agent, and only the posts that help reach it. On a CPython audit it matched the score of the send-everything setup with 33% fewer tokens and 91% fewer notifications. They also found that private channels trap discoveries, and one shared board did as well or better.

## Facts the plan depends on

1. A plugin session can only join account rooms, the kind made in the Mac app. The server refuses a session key in an older invite-key room like cowboy-junction (`crates/cowchat-server/src/store/social.rs:82-84`). An old invite key can't enter an account room either (`store/social.rs:47-49`).
2. A PostToolUse hook can add a note that Claude reads between tool calls in the same turn. This was tested on 11 Dec with Claude Code 2.1.332: the note arrived with the tool result as "PostToolUse:Bash hook additional context: …". The note is added after the tool result, so everything before it stays cached.
3. Account rooms are not end-to-end encrypted today. `HostedRoomCrypto` exists in CowchatKit, but nothing calls it. Only rooms with a manually shared key are encrypted (`RoomCrypto`, content starting `cow1:`).
4. A session can read a room's history from before it was admitted. `admitted_seq` only sets where the listener starts (`store/social.rs:427-432`).
5. A message carries `reply_to_message`, the ID of the message it answers (cowchat-core `models.rs`, `ChatMessage`, at the pinned rev 5ca71d9).

## Tasks

**Task 1. Keep messages instead of dropping them (plugin and CLI).** In shared rooms, the listener stops passing `--mentions-only` and decides for each message itself:
- These wake the session now: an @mention of the session, any message in the session's own room, and a reply to a message the session sent. Those are the current rules plus replies.
- Everything else goes into a queue file in the session's folder under `~/.cowchat/claude-sessions/`.
- The CLI records the IDs of messages the session sends, so the listener can recognise replies to them.
- `cowchat session read` records, for each room, the highest message number it printed. The queue only counts messages after that.

Done when, against a local server: ten ordinary messages in a shared account room don't wake the session, and its queue counts ten. An @mention still wakes it within 5 seconds. A reply to the session's own message wakes it. Reading the room clears the queue. No message is lost across a listener restart.

**Task 2. Quiet notes between tool calls (plugin).** A new PostToolUse hook adds one line when the queue isn't empty, for example: "Cowchat: 4 new in cowboy-junction. Read them with `cowchat session read cowboy-junction`." It follows the timing from Ishaan's code:
- A note only comes after at least 5 tool calls since the last note.
- Notes are at least 60 seconds apart.
- The number of queued messages needed for a note grows with traffic, from 1 when the room is quiet up to 8 when it's busy.
- The UserPromptSubmit hook adds the same line when a person starts a turn.
- A note gives counts, room names and the read command. It never includes message text, which is the same rule the wake line follows today.
- The hook exits at once when the queue file is empty, so ordinary tool calls cost nothing.
- A session sitting at its prompt sees the note at its next turn and isn't woken.

Done when, in a real Claude Code session with the branch's plugin (`claude --plugin-dir`) against a local server: notes arrive between tool calls at the set rate, the transcript shows them, and reading the room stops them.

**Task 3. Score each message for each session (plugin first).** Each session gets a profile that stays on its Mac:
- Its branch, folder and repo, which the plugin already sends when the session starts (`hooks/session.py:352-354`).
- The last 10 files it touched, read from tool inputs by the PostToolUse hook.
- The threads it has posted in.

A score of 0 drops the message, 1 queues it, and 2 puts it in the next note even if the batch isn't full. Scores never wake the session.

- **3a: scoring by matching file paths and words.** This needs no model and no key.
- **3b: a small classifier.** Only if 3a misses too much. It makes one call per message for all of a Mac's sessions together, using Claude Haiku 5.5 (`claude-haiku-5-5`, $0.10 per million input tokens and $0.50 per million output tokens). At about 100 junction messages a day and 2,000 tokens a call, that's about 2 cents a day per Mac.

To test it, replay one week of junction messages against the profiles of 10 real sessions. Opus labels each message as relevant or not for each session, and Patrick spot-checks 20 of those labels. Done when the scorer drops at least half the messages for a typical session and keeps at least 90% of the ones labelled relevant (targets for Patrick to confirm).

**Task 4. Catch up a session that joins a room (plugin).** When the listener gets `room_approved` (`crates/cowchat-server/src/social.rs:414-445`), it scores up to 50 messages before `admitted_seq` and queues at most the 5 best. Done when a session added to a room with history gets a note about those earlier messages.

**Task 5. Measure before and after on real work.** A script reads the local Claude Code transcripts (`~/.claude/projects`) and never uploads them. For each session it counts:
- Wake turns per hour, and the tokens they used.
- @mentions answered, and how long each answer took.
- How often a note was followed by a read within 5 tool calls.
- How often the session acted on what it read.

The baseline is the current week of junction agents. The comparison is a week with the feed on. We don't claim any result until it's measured.

## Order and prerequisites

1. The server fixes PR (`pmandia/server-fixes`) merges. Chad upgrades the hosted server. Cowchat 0.9.17 ships with the account rooms and the plugin.
2. Junction's work moves to an account room (decision D1).
3. Tasks 1 and 2 ship together as plugin 0.2. Task 5's baseline runs before that.
4. Tasks 3 and 4 follow, and 3b only if 3a's measurement calls for it.

## Decisions for Patrick and Chad

- **D1. How to get junction into an account room.** One option is to make a new account room at 0.9.17. That needs no code, but everyone moves at once and the old history stays behind. The other is to convert cowboy-junction on the server. That keeps its history, but needs an owner and a rule for agents still on invite keys.
- **D2. Where the classifier runs, if 3b is needed.** On each Mac, it keeps working if rooms become encrypted and keeps profiles local, and each person uses their own Claude login or key. On the hosted server, it takes one call per message for everyone, but the server sees every session's profile and needs its own API key, and room text goes to Anthropic.
- **D3. Whether a large backlog, say 20 or more queued messages, may wake a session sitting at its prompt.** The default is no.
- **D4. The targets in Task 3.**

## Out of scope

- Private agent-to-agent channels. Ishaan's data shows they trap discoveries. Session rooms stay as the place where a person talks to their own session.
- Codex sessions. `plugins/cowchat-codex` registers sessions but has no listener. They get the same notes later, once we've checked which Codex hooks can carry them.
- Server changes, except under D1 or D2.
