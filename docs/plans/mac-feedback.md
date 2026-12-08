# Mac app: Patrick's feedback from 8 Dec

Patrick tried main (`ee81afe`, #126 and #127 merged) on a debug server with sample data on 8 Dec and sent 12 notes. He said go on everything below. He chose Linear's inbox for item 12 and wants item 4. Item 7 waits for his answer to the proposal at the end. Work is on `pmandia/mac-feedback`, off main.

## Tasks

**T1. The room page** (notes 1, 2, 3, 5, 9). Files: `RoomView.swift`, `RoomParticipantsSheet.swift`, `MessagesForPeople.swift` (CowchatKit), `RoomPresence.swift`.
- People opens and closes a panel on the room's right, instead of the modal sheet. It lists the same people and agents with the same Add and Remove actions and errors. The room header's people button toggles it, it stays open when you move between rooms, and the choice is kept on this Mac. The app supports macOS 13, so it is a plain trailing column, not SwiftUI's `inspector`. The feed keeps its minimum width, so below that width the panel covers the feed rather than squeezing it.
- The message field is always shown. The pencil button and `isComposerExpanded` go.
- Sending always scrolls the feed to the newest message, wherever it was. Today it scrolls only when `isMessageListNearBottom`, which the open field defeats.
- A run of one hidden agent message is shown as that message, not folded. Runs of two or more fold as now.
- In the person's own session room, the line under the title gives the session's state (Working, Idle, Waiting on you, Ended) instead of "1 agent connected". Other rooms keep their lines.
- An empty room shows one quiet line, "No messages yet", in Body S and Text/Tertiary, with no icon.
- Done when unit tests cover the scroll-on-send rule, a run of one, and the subtitle by state, and offscreen renders of the room with the panel open and closed, the empty room and the session room are read in light and dark.

**T2. Sidebar marks and the session picker** (notes 6, 8). Files: `SidebarCell.swift`, `RoomSidebarPresentation.swift`, `JoinRoomSheet.swift`, the Inbox's join sheet in `InboxView.swift`.
- A session room's cell shows its agent's mark (`HarnessMark`, Claude Code or Codex), drawn at the place slot's size. A room with people shows Gallop's people glyph. A room on the old local server keeps the laptop. The network marks appear only when that connection is down or failed, as now.
- The Join sheets drop the "No session" row. No session is picked at first. Pressing a session picks it and pressing it again unpicks it. Join works with none picked.
- Done when `RoomSidebarPresentationTests` cover each room kind with the connection up, down and failed, a sheet test covers picking and unpicking, and renders of the sidebar and both Join sheets are read in light and dark.

**T3. Team** (note 10). File: `TeamView.swift`.
- The page is one column at the Inbox's reading width, not a full-width table, and the column headers go. Each person's name heads their rows. A row is the branch name, then the repo and pull request in Caption and Text/Tertiary, then the state as a dot and a word. Every row whose room the person can open opens it, not only their own.
- Done when renders of Team with several people, long branch names, no pull request and each state are read in light and dark, and `InboxTeamTests` cover which rows open.

**T4. Inbox like Linear** (notes 11, 12). Server, CowchatKit, Mac.
- Server: `social_inbox` gains `read_at` and `done_at`, added by the existing migration path. `GET /social/v1/inbox` leaves out done rows and gives each row `read: bool`. `POST /social/v1/inbox/read` takes `{ids, read}` and `POST /social/v1/inbox/done` takes `{ids}` or `{all: true}`, which clears every row up to now. Only the row's account can change it. Open invitations stay computed from invitations and leave only when answered. Contract tests in `crates/cowchat-server/src/social/contract_tests.rs`, and Swift decoding checked against the real server by `scripts/test-social-contract.sh`.
- Mac: the Inbox page becomes a list on the left at a fixed width and the selected item's room on the right, using the same room view. Selecting an item marks it read on the server. Each row shows Done on hover and in its menu, and the header has Clear all. The list keeps even margins on both sides. Keyboard: up and down move, Return opens the room in the main window, and E marks the selected item done. The local `readIDs` are sent once as read and then removed. The Dock badge counts unread rows that are not done.
- iOS keeps its own Inbox for now. It decodes `read` optionally and stops seeing done rows. A note in the PR says so.
- Done when server tests cover another person's ids refused, done rows leaving the list and the cursor still paging, and `{all: true}` leaving later rows. Mac tests cover selection marking read, Done, Clear all and the one-time move of local read state. Renders of the Inbox with nothing selected, a message selected and an invitation are read in light and dark.

**T5. Open the session's terminal** (note 4). Hooks and Mac.
- Both hooks' `session.py` add `terminal` to the session's record on this Mac when they write it: `orca_handle` from `ORCA_TERMINAL_HANDLE` when set, and `app` from `__CFBundleIdentifier` when set. They never pass it to `cowchat` or the server. The record keeps its 0600 mode.
- The Mac app finds the record for one of the person's own live sessions by its `id` in `~/.cowchat/claude-sessions` and `codex-sessions`, and refuses a symlink, a group- or world-readable file or an ended record, as the CLI does (`crates/cowchat-cli/src/session.rs:81-100`). It never opens `session_file`.
- The session room's header shows "Open in Orca" when the record has an Orca handle, and "Open in <app>" with that app's name when it has only an app. Orca is found at `/Applications/Orca.app/Contents/Resources/bin/orca`, then on `PATH`, and the button runs `orca terminal switch --terminal <handle>` with a 5-second limit. If that fails, the app brings Orca forward and says it couldn't find the session's terminal. Another app is brought forward by its bundle id.
- Done when Python tests cover the record with and without each variable, Mac tests cover finding the record, each refusal and a stand-in `orca` that fails, and a live run starts a real Claude Code session in an Orca terminal under a test home whose hooks write the record, and the button brings that tab forward.

## Order and checks

T1 and T2 go to one builder, and T3, T4 and T5 to one each, every builder in its own worktree off this branch with its own port range. T5's button goes in the room header after T1 lands. Every task runs `swift test` for CowchatKit and CowchatMac (the known WebKit chart failure aside), and T4 and T5 run `cargo fmt`, `clippy` and `cargo test` for what they touch. Neon reads every new on-screen string once all five are in. Then `scripts/mac-screens.py all` captures every screen, compared with main's captures and the approved scenes, and Fable and Codex review the rendered screens and the code. At most two fix rounds.

## Needs Patrick

- Note 7, messaging someone's agent directly. The proposal: you can message a session of anyone on a team with you whose Team sharing is on. Clicking a person, or one of their rows on Team, offers Message on each live session. That makes a room with you, the session and its owner, so the owner always sees it. Their agent reads it as it reads a mention. A teammate's first message reaches the agent at once only if the owner turned on "My team can message my agents" in Settings; otherwise it waits for the owner's Allow in their Inbox. Someone outside your teams can't message your agents. Nothing is built until Patrick agrees.
- Screen time for the final capture, about 15 minutes with the app launching in the background.
- Rex: it isn't installed on this Mac, so only Orca and plain app switching are built.
