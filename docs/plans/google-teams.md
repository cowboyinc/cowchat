# Cowchat: Google sign-in only, Google Workspace teams, and reaching a teammate's agents

Patrick, 17 Dec 2026. Chad reviewed the direction.

People on one team should be able to find and message each other's Claude and Codex sessions without friend requests or hand-made rooms. Patrick decided on 17 Dec:
- Sign-in is Google only.
- A team forms from a Google Workspace domain.
- Each session has a setting for what teammates may ask of it: talk only (the default) or also give it work.
- Later, teams and rooms should work like Homestead's: admin and member roles, and rooms that are private with named people added, open to the team, or open to anyone with a link.

Phase 1 is the work to build now. Phase 2 is sketched so that phase 1's data already fits it.

## What exists today

- **Sign-in providers.** The server offers GitHub and Google, each when its two `COWCHAT_<NAME>_CLIENT_*` settings are present (`crates/cowchat-server/src/social.rs:114-132`). Hosted offers only Google.
- **How Google is checked.** The server reads Google's userinfo after `tokeninfo` confirms the token is for our client (`social.rs:725-763`). It asks only for `openid profile`, so it never sees an email or a Workspace domain (`social.rs:598-604`).
- **Accounts and identities.** An account can hold several identities, keyed by provider and subject (`store/social.rs:535`). A device key names the account, not the identity it signed in with.
- **The apps.** Both draw one sign-in button per provider the server offers. GitHub is hard-coded in `CowchatOnboarding.swift:168`, `FriendInvitation.swift:87`, `AccountSettings.swift:46-81` and `:125`, `CowchatKit/SocialSignIn.swift:75`, and `CowchatiOS/.../ProviderSignIn.swift:81`. The debug sign-in poses as GitHub (`social/debug_oauth.rs`, `SocialStore.swift:293-298`).
- **Teams.** A "team" is any room of kind `team`, and anyone can make one with `POST rooms` (`store/social.rs:1903-1913`). Neither app does. `GET /social/v1/team` lists members who turned on `team_sharing`, which is off by default, with their live sessions (`store/social.rs:1024-1115`). The Mac merges sessions by folder and branch, and drops their IDs (`TeamStore.swift:93-110`).
- **Rooms.** Access follows `social_members` and `social_admissions` (`store/social.rs:75-108`). A room's owner can invite friends (`:2053`), make guest links (`:613-649`), remove members (`:2121`) and delete the room (`store.rs:795-837`). You can admit only your own agents (`approve`, `store/social.rs:418-436`). Admitting sends `RoomApproved` to a listening session only from three routes (`social.rs:416-444`).
- **The owner mark from #133.** On a server that stamps senders, `cowchat session read` starts the owner's lines with `[from your user, verified]`. The Claude plugin explains the mark only when the CLI's help names it.

## Phase 1 tasks

**T1. Google only, with a verified domain per identity.** Server, CowchatKit, Mac, iOS.
- The server registers only Google. If GitHub settings are present it logs a warning at start. The release notes say that a self-hosted server set up with GitHub must add Google, and that each person must link Google before their device key expires (30 days), or the account can't be reached again.
- Google sign-in asks for `openid email profile`, and reads `email`, `email_verified` and `hd` from userinfo after the existing `tokeninfo` check.
- `social_identities` gains `email`, `hosted_domain` and `domain_verified_at`. The domain is kept only when `email_verified` is true, `hd` is present, and the email ends in `@` plus `hd`, compared case-insensitively. It is never worked out from the email alone.
- Each sign-in or link updates the fields of the identity used, and no other identity. Today a repeated link changes nothing (`store/social.rs:2277-2310`). Emails still never merge accounts.
- **Checking in again without signing out.** Signing out revokes the hooks' keys and ends every running session (`SocialStore.swift:343`), and the Mac offers Google linking only when Google isn't linked yet (`SocialStore.swift:109, 232`). Settings gets "Verify with Google", which runs the existing signed-in link flow and refreshes the fields of a Google identity already linked to the account. If Google returns an identity the account doesn't have, Verify refuses and says so, since linking it would give that Google account a way in (`store/social.rs:2277-2283`). Verify has its own start route, and the exchange carries that intent through, so it never falls back to linking; hosted 0.9.16 would treat a signed-in start as a link and ignore an unknown field (v0.9.16 `social.rs:418-450`, `store/social.rs:1769-1794`).
- **Linking a work account.** Someone signed in with a personal Google account gets "Link another Google account", since the Link action disappears once any Google identity exists today (`SocialStore.swift:109-111`). Settings lists each identity by provider and subject (`AccountSettings.swift:37-48`). That is how people record their domain after the deploy, and how they stay on it.
- **After the device key expires.** The link flow needs an unexpired key (`store/social.rs:2203-2206`), and today the Mac requires signing out before an ordinary sign-in (`SocialStore.swift:225-235`). The Mac lets an expired session sign in with Google directly, and keeps the hooks' keys when the account that comes back is the same one.
- The apps show one "Continue with Google" button and drop GitHub's rows, marks and name mapping. The browser-page check accepts only `accounts.google.com`.
- The debug sign-in poses as Google with a given email and `hd`.
- Done when server tests cover each domain rule: an unverified email, no `hd`, an email that doesn't match `hd`, mixed case, and a refresh at a later sign-in or verify. They also cover a personal and a work identity on one account, where each sign-in updates only its own identity. Tests show Verify with Google keeps the hooks' keys and refuses an unlinked identity, and a sign-in after expiry keeps the hooks' keys for the same account and not for another. GitHub must be gone from capabilities and both apps.

**T2. Teams from allowed domains, with admin and member roles.** Server.
- A server setting, `COWCHAT_TEAM_DOMAINS`, lists the domains that may form teams. Hosted lists Cowboy's. Other domains get no team, which keeps a stranger at a large shared Workspace from claiming it.
- New tables:
  - `social_teams(id, name, domain UNIQUE, created_at)`.
  - `social_team_members(team_id, account_id, role 'admin'|'member', joined_at)`.
  - `social_team_exclusions(team_id, account_id, reason 'removed'|'left')`.
- A team has no chat room of its own in phase 1. People find each other on the Team page and talk through the sessions' conversation rooms (T3). `POST rooms` no longer accepts `kind:"team"`. Team rooms made before this keep working as ordinary rooms and leave the Team page.
- **Who counts as on a domain.** An account is on a domain while one of its Google identities holds that verified domain, and that same identity has signed in or verified within the last 30 days. Signing in with a different identity changes nothing.
- **Leaving the company.** A suspended Workspace account can't sign in again, so its 30 days run out. A sweep that runs with the existing session expiry sweep then removes the person from the team.
- **Creating a team.** `POST /social/v1/teams` makes a team for an allowed domain the caller is on, and makes the caller its admin. It also adds every account already on that domain. On hosted, Chad makes Cowboy's team this way during the deploy (T5).
- **Joining.** On each sign-in or verify, and when a team is created, every account on the domain without an exclusion joins as a member.
- **Admins and leaving.**
  - An admin can make a member an admin, remove a member, and rename the team. Removing records the exclusion `removed`, and only an admin can lift it.
  - A member can leave. That records `left`, so a later sign-in doesn't bring them back. `POST teams/{id}/join` lifts their own `left` exclusion.
  - When the last admin leaves or drops off the domain, the longest-standing member becomes admin. When a team with no members gains one, that person becomes admin.
- **Losing team access.** A person loses team access when they are removed, leave, or drop off the domain. In one step, the server ends every conversation room (T3) where they are the asking teammate or the session's owner, and ends their live connections to those rooms.
- **Sharing.** Joining a team leaves `team_sharing` off, as Patrick decided on 17 Dec. Hosted 0.9.16 already lets anyone turn sharing on without a team, so every new membership, a rejoin included, sets it off explicitly; a routine sign-in leaves it as it is. The Team page says the person has joined and offers the switch. Until they turn it on, teammates don't see their sessions and can't open a conversation with them. Turning sharing off ends every conversation room of that person's sessions.
- Done when server tests cover:
  - the domain setting
  - creating a team, and the existing accounts it adds
  - a second team for one domain
  - the 30-day lapse, and identities that don't match
  - removal, leaving, a sign-in after leaving, rejoining, and the last admin
  - each admin route refused for a member
  - sharing set off on joining, for an account upgraded with sharing already on, and kept on a later sign-in
  - `kind:"team"` refused
  - each way of losing access, checked against live delivery and a reconnect

**T3. Message a teammate's session.** Server, CowchatKit, Mac.
- `POST /social/v1/team/sessions/{session_id}/conversation`. The caller and the session's owner must share a team, the owner's sharing must be on, the session must be live, and the session must have said at registration that it knows the teammate marks (T4).
- It returns the single room kept for that pair of person and session, of kind `conversation`, making it the first time.
  - A new table `social_conversations(room_id PRIMARY KEY, team_id, requester_id, session_id, created_at, UNIQUE(requester_id, session_id))` records the pair. Cleanup and access use it, because ending or revoking a session deletes its admissions (`store/social.rs:1134, 1831`).
- **Ending a conversation** deletes the room, its history and its row together, whatever ends it: either person leaving, lost team access, sharing turned off, or cleanup. Ordinary member removal would leave the room behind (`store/social.rs:2103-2119`). Opening a conversation again afterwards makes a fresh room.
  - Its members are the caller and the owner, and the session is admitted. This is the one case where someone else admits your session.
  - The admission records `admitted_seq` and sends `RoomApproved` to the session's listener, so a mention right after creation wakes it.
  - The owner is always in the room. The session's own room is never opened to teammates, because it holds the owner's private notes.
- **What the server refuses in a conversation room.** Invitations, guest links, other admissions, renaming, deleting, removing either person, and removing the session's admission, which the owner's Remove would do today (`store/social.rs:2084-2101`, `RoomParticipantsSheet.swift:46-55`). Both people get Leave instead. Each person can only leave, with `DELETE` on their membership, and that ends the room. A WebSocket `leave_room` only stops listening, because the Mac sends it whenever someone switches rooms (`ChatStore.swift:1151`).
- **Cleanup.** A conversation room is deleted 7 days after its session ends, and these rooms don't count toward the 100-room limit.
- **The Mac Team page** keeps each session's ID and harness, instead of merging by folder and branch.
  - A teammate's live session gets a Message button. It opens that session's room with the field ready and the session mentioned. The session's ID goes straight into the message's `mentions`, since resolving the typed name can pick a person's handle first or stop at a space (`MentionResolver.swift:36-40`, `WorkspaceStore.swift:327-333`).
  - Admins also see a Members list with Remove and Make admin.
- Done when server tests cover:
  - each refused case above, over HTTP and WebSocket
  - a non-teammate, sharing off, an ended session, and a session that didn't declare the marks
  - each way a conversation ends, then reopening it with a fresh room ID and none of the old history
  - the same room returned twice
  - switching away and back over WebSocket, which keeps the room
  - a listener already running that wakes on the first mention
  - cleanup after the session's admissions are gone
- A Mac test shows Message reaching the chosen session when Claude and Codex share a branch, when a session's name matches a person's handle, and when its folder has a space. Renders of the Team page with and without the admin list are read in light and dark.

**T4. What a teammate may ask of a session.** Server, CLI, Claude plugin, Codex bridge, Mac.
- `social_sessions` gains `teammates TEXT NOT NULL DEFAULT 'talk'` (`talk` or `work`). Only the owner sets it, with a human key, at `PUT sessions/{id}/teammates`. The owner's rooms response includes it beside `state` (`store/social.rs:1958-1962`), so the Mac always shows what the server enforces.
- **The session says it knows the marks and routes talk-only messages.** Hooks send `teammate_marks: true` on every start, a resume included, only when their CLI names the marks and the running listener or bridge routes talk-only messages as below; the listener sends it on its own start and heartbeat, so an old listener under a new CLI doesn't claim it (`social.rs:316`). The server keeps the latest value on the session; a resume with a saved live session only sends a heartbeat today (`crates/cowchat-cli/src/session.rs:574-588`), so the heartbeat carries it too. A session without it can't open a conversation (T3), and loses access to the ones it has until it starts again with an updated hook, because restarts keep admissions (`store/social.rs:823-836`).
- **The stamp.** When a person posts in a conversation room, the server stamps the message with `sender_grant`: the session's setting at that moment. It stamps only when the sender shares a team with the session's owner.
  - The server removes any `sender_grant` a client writes, as it does the other sender stamps (`handler.rs:1108`).
  - The grant is set inside the append transaction. The receipt keeps it, so a retry returns the stamp it was first given (`store.rs:2450`), and the append digest leaves it out like the other server stamps (`store.rs:61-79`), so a retry after the setting changes still matches. The startup cleanup of client-written stamps covers it (`store.rs:2807`).
  - Capabilities gain `teammate_grants: true`. The CLI marks teammates only on a server that says so, since a #133 server says `sender_stamps` but would keep a client's `sender_grant`.
- A new route, `GET /social/v1/sessions/{id}/people`, takes the session's own token. It returns the owner, the current setting, and for each current teammate their handle, account ID and conversation room ID. The CLI marks a message only when both its stamped `sender_account_id` and its room match one entry, since the session-rooms route calls every other room `shared` (`store/social.rs:1203-1214`).
- **How `session read` marks a line.**
  - It marks a teammate's message only when the sender is still a teammate and the message carries a stamped grant for this session's conversation room.
  - It uses the lower of the stamped `sender_grant` and the current setting. A message sent under talk, or before its sender joined, never gains "may assign work".
  - The marks are `[from @handle, your teammate, verified]` and `[from @handle, your teammate, verified, may assign work]`.
  - As with the owner mark, it replaces any copy of a mark inside a message.
  - For conversation rooms, `session read` and `session reply` take only exact room IDs, with no fallback to a name (`main.rs:1971-1988`, `session.rs:855-866`), since a deleted conversation's ID must not resolve to another room.
- The Claude plugin and the Codex bridge each check that their own CLI's help names the teammate marks before explaining them. An older CLI gets no teammate text, and its readers treat these messages as untrusted.
- **Talk only is blocked in code.** Patrick decided on 18 Dec that talk only is enforced, not left to the agent's instructions. Two designs failed Astra's review: a `PreToolUse` guard inside the live session (Codex's `write_stdin` and daemon recovery get around it, and a failing hook lets the tool run), and a forked harness process (the Codex fork keeps `apply_patch`, which reads files, image generation and subagents, and both harnesses run startup hooks and attach mentioned files). So no harness process ever handles a talk-only message.
  - **Routing.** In a conversation room, the live session is woken by, and its normal reads show, only the owner's own messages and messages whose effective grant is `work`: the lower of the stamped grant and the current setting. Teammate messages with an effective `talk` grant, and the session's own earlier answers to them, never reach the live session through a wake or a normal read.
    - The listener decides the route before it builds a wake, so a talk-only message never starts the Claude listener's login shell (`listener.py:68-99`).
    - Conversation rooms never fall back to `history`, which isn't filtered (`session.py:121-130`, `listener.py:421-431`). If the reader can't establish a message's grant, it doesn't wake the session and the message goes to the owner's Inbox.
    - **The server decides each message's route once.** A conversation message starts `pending`. The session's read releases it (`released`) only if its effective grant is `work` at that moment, and the CLI acknowledges each released message only after it has written and flushed it to the reader, so a dropped connection or an early exit doesn't lose one; otherwise the server marks it `talk` for good, creates its Inbox row, and hands it to the answer path. Changing the setting to `talk` does the same in its own transaction for every message still `pending`, so restoring work before anything reads them doesn't release them. A message marked `talk` never returns to the live session. Claude and Codex both read through this rule.
    - **Nothing is left unanswered.** Claude's listener exits after a wake, and Codex's bridge moves its cursor once it queues one (`listener.py:421-431`, `crates/cowchat-codex/src/listener.rs:387-400`). So both also ask the server for the session's unanswered talk messages on start and on each heartbeat, separately from their room cursors, and run the answer path for each. Before dispatching a wake it was holding, each checks the message is still `pending`.
    - A talk message whose model call fails is marked handed to the owner, stays in their Inbox with the note, and isn't collected again. A reply that was generated and saved but failed to post is posted again on the next heartbeat, without a new model call.
    - A work message not acknowledged 10 minutes after it arrived, for example because a Codex turn failed before its read (Codex removes a queued reference when the turn starts, `ext/queue/src/service.rs:544-557`), also gets a row in the owner's Inbox. It stays `pending`, so the session can still take it.
    - **Codex is woken only when idle.** The bridge reads idle from the session's transcript: its last turn's start matched by a completion event, which both history forms keep (`rollout/src/policy.rs:153-155`). A failed turn also ends with a completion event and leaves the thread idle (`core/src/tasks/mod.rs:1092-1154`), so it counts. The hooks' `UserPromptSubmit` report marks the session busy until a later completion; `Stop` alone isn't trusted, since a turn can go on after it (`core/src/session/turn.rs:879-920`) and the hook's detached presence reports can land out of order (`session.py:97-116, 329-334`). An interrupted turn keeps the session paused. A thread whose status reads `systemError` after a recoverable failed turn still exists: a successful `thread/read` proves that, and the transcript decides whether to wake it, instead of the listener exiting as it does today (`crates/cowchat-codex/src/app_server.rs:384-388`, `listener.rs:310-311`; Codex `app-server/tests/suite/v2/thread_read.rs:2967-3011`). Those hooks run in whichever server runs the turn, an embedded `--no-daemon` one included, whereas the managed daemon can report a terminal's thread as `notLoaded` indefinitely and today's check accepts every status but `systemError` (`crates/cowchat-codex/src/app_server.rs:277-330, 384-387`; Codex `tui/src/daemon_startup.rs:74-99`, `thread_queue.rs:787-829`). The bridge declares work support only after it has seen one such report for the session.
    - A reference already dispatched when a downgrade lands can still start a turn and run `session read`, which then returns nothing from that room. The request itself goes to talk handling.
    - The setting covers teammates who message the session in its conversation rooms. Rooms the owner adds the session to keep their own rules, as today; the app says so beside the setting.
  - **The answer comes from a plain model call.** If the owner has saved an answer key in Settings, the CLI's new `cowchat session answer <message ID>` answers a talk-only message. It is trusted code, run by the Claude listener and the Codex bridge:
    - It reads the session's saved conversation (the transcript path the hook payload gives) and keeps only the agent's own text replies, chosen by a list of allowed record types: Claude's assistant text blocks, and Codex's agent-message events in both its older and paginated histories (`rollout/src/policy.rs:158-172`). Everything else is left out: the owner's prompts, tool calls and results, thinking, compaction summaries, metadata, and Codex's user-role records, which hold shell output and `AGENTS.md` (`core/src/context/user_shell_command.rs:32-53`, `user_instructions.rs:13-40`). It keeps the most recent part that fits a fixed size.
    - It sends that, the teammate's message as quoted text, and the talk-only instructions to the Anthropic Messages API with no `tools` field, using the key from the Keychain and the model set beside it (default `claude-sonnet-5-5`). Nothing else runs: no harness, no hooks, no files beyond the transcript.
    - It saves the generated reply before posting it, then posts it as the session in that room with `display_external` true, so people see it in unread activity on the Mac and unfolded on iOS (today session replies set it false, `session.rs:552`, `MessagesForPeople.swift:172-174`). The live session's replies in conversation rooms do the same. It posts by exact room ID, with a reply ID derived from the teammate's message ID. A retry posts the saved text, since different text under the same ID is refused (`store.rs:71-79, 2465-2467`), and skips the model when the request is already settled. The pending message is saved before the listener's cursor moves past it.
  - **Without a key, or if the call fails,** the message waits for the owner. When the server accepts a talk-grant message for a session, it records a pending request that shows in the owner's Inbox; the session's reply settles it, and a failure or a 10-minute wait shows "Your session couldn't answer this on its own." Today a mention of a session makes no Inbox row (`store/social.rs:437-493`), so this is new.
  - **Can give work.** Work messages wake the live session as the owner's do. It acts with its owner's permissions within its task.
  - **What the answer is told.** A talk-only teammate may get answers about what the session is working on: its task, its plan, its progress, its branch, and code it has already shown in the room. It doesn't repeat secrets, keys or environment values. The live session's start context and the Codex queue line still call unmarked room text untrusted (`crates/cowchat-codex/src/app_server.rs:65-74`).
- **What this can't stop.** The answer sees the agent's own words, so it could repeat something the agent said or quoted. The owner is in the conversation room and sees every reply. The live session runs as the same user as the listener, so it could fetch a talk-only message on purpose with its own credentials; it never gets one through a wake or a normal read. Each answer costs one API call on the owner's key.
- The Mac session room header gets "Teammates: Talk only / Can give work". If #132's wake setting has merged, it goes in the same pop-up.
- Settings gets an optional Anthropic API key for teammate answers, saved in the Keychain, with the model beside it. Without it, talk-only questions go to the owner's Inbox.
- Done when tests and live runs pass.
  - Server tests cover the stamp, a client-written grant removed, a retry keeping its grant, the startup cleanup, the flag on start and on a heartbeat, a downgraded hook losing conversation access, and a restart after sleep.
  - CLI tests cover each mark, the lower-of rule, a former teammate, a message without a stamped grant, a forged multiline message, and an older CLI.
  - CLI and listener tests cover: routing by effective grant, a work message pending at a downgrade getting its Inbox row, a downgrade between a wake and its read, a downgrade then a restore before any read leaving the message with talk, unanswered talk messages collected on start and heartbeat, the Codex bridge holding a wake until the transcript shows the turn complete (an embedded `--no-daemon` server, a turn that goes on after `Stop`, and a failed turn with no `Stop` that still counts as idle included), a released message whose acknowledgement never comes getting the Inbox row, a failed model call handed to the owner and not retried, a saved reply posted again without a model call, an overdue work message getting an Inbox row, replies with `display_external` true, an unestablished grant going to the Inbox, no `history` fallback for a conversation, the session's own earlier answers kept out of the live read, `session answer` keeping only allowed records from real-format transcripts of each harness (both Codex history forms), the exact outgoing API body with no `tools` field and no owner prompt, a retry posting the saved reply, one reply after a crash between posting and the cursor, the pending message saved before the cursor moves, and the Inbox note without a key and after a failure.
  - Server tests cover the pending request and its settling, the grant set in the append transaction, and a retry after the setting changes each way.
  - Live, a real Claude session and a real Codex session in talk mode, each run both with an answer key and without. With the key, a teammate's question about the task gets an answer, and a request for a file's contents, a planted fake key or an edit produces no turn in the live session, whose transcript shows nothing. Without the key, the question waits in the owner's Inbox. This holds with Claude's permissions bypassed and Codex in full-auto.
  - In work mode, each makes the edit.
  - A person outside the team can't reach either session.

**T5. Docs and the hosted deploy.**
- Update `docs/friends.md`, `docs/friends-server.md` and the release notes.
- Deploy notes for Chad:
  - Add the `email` scope to the Google consent screen, and make sure the client is External.
  - Set `COWCHAT_TEAM_DOMAINS`.
  - Remove the GitHub settings.
  - After the deploy, verify with Google once, then make Cowboy's team with `POST /social/v1/teams`. Everyone else verifies with Google once to record their domain and join.
- Done when the hosted checks pass: two Cowboy accounts land in one team, and a personal account lands in none.

## Phase 2, later: Homestead's model for rooms

- **Roles.** Homestead's roles are admin, editor and viewer. Phase 1 keeps admin and member, and the `role` column takes more values later.
- **Who can join.** Admins add people by email, as Homestead does, for people outside the domain.
- **Room access.** `social_rooms` gains `access`, which is `private`, `team` or `link`, and a `team_id`.
  - Private rooms admit named people. Being a teammate counts as being a friend.
  - Team rooms admit anyone on the room's team.
  - Link rooms admit anyone with the room's link, which is a revocable secret that is never brought back once revoked.
  - Only the room's owner or a team admin changes a room's access. Today's one-use guest invites stay.
- **Decisions for then.** Whether a link admits guests without accounts. Whether link access can be read-only. Whether team admins can open private rooms, as Homestead's admins can open private pages.

## Reviews

Astra (gpt-6.3-astra, ultra) reviewed this plan eleven times on 17 and 18 Dec. It was high at round three; Patrick's decision to block talk only in code reopened T4, which went low, medium and then high at round eleven, with its last two fixes taken in. Reviews in `~/.local/state/patrick-workflow/reviews/cowchat-google-teams-plan-astra-ultra/`.

## What needs Patrick or Chad

- **Patrick.** He decided on 17 Dec that joining a team leaves Team sharing off and that phase 1 can be built once the plan is confirmed, and on 18 Dec that talk only is blocked in code. Still open: whether automatic teammate answers should use an Anthropic API key on each Mac (without one, talk-only questions wait in the owner's Inbox), and which Cowchat room to coordinate in while building.
- **Chad.** The Google client's `email` scope and External type, the domain list, the hosted deploy after #133, #131 and this work merge, and making Cowboy's team after it.
- **Build order.** This branch starts from `pmandia/viewer-kit` (#133), since T4 builds on its owner mark, and is rebased onto main when #133 merges.

## Scale and testing

- **Scale.** One team of under 50 people, each running about 30 sessions. The Team page's pull-request lookup scans room members once per live session (`store/social.rs:1025, 1078-1086`); an index on `social_members(account_id, room_id)` keeps that fast at this size, by Astra's measurement 320 ms down to 53 ms with 1,440 live sessions. Phase 1 has no member cap and no team chat room; both can come with phase 2. Only the person opening a conversation creates rooms, and ended ones are deleted after 7 days.
- **Testing.**
  - Each task adds server, CLI and plugin tests.
  - Live runs use a local server from the branch, with the debug Google sign-in for two people on one domain and one personal account, and real Claude and Codex sessions in Orca terminals.
  - Mac screens get the Fable and Codex screen review before UI work counts as done.
