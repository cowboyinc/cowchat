# Mac app: five behaviour fixes from the audit

Patrick, 17 Dec 2026: "We should fix those Mac app bugs!" The bugs are items 1, 2, 4, 6 and 8 of Astra's design audit (`agent-feed/.superpowers/sdd/mac-audit/audit.md`), each checked against the code on 14 Dec. The audit's other findings are design changes and stay for later.

Branch `pmandia/mac-fixes`, worktree `mac-fixes`, on top of `pmandia/codex-wake` (which sits on #132), because those branches already change the same Mac files. Line numbers below are at d566624.

## Tasks

**F1. New bot says it will disconnect sessions.** Creating a bot replaces this Mac's hooks key and revokes the old keys (`SocialStore.swift:279-294`, `:365-401`), which ends every Cowchat session using them. Today the sheet only asks for a name.
- Settings, Bots names the bot this Mac's sessions use.
- When a new bot will replace it, the sheet says so before the decision: "Sessions using <name> will disconnect from Cowchat." It adds what they need to reconnect, after the builder checks that in the hooks' code. The button reads Switch bot. When nothing is replaced, it stays Create. Connecting a different existing bot gets the same treatment.
- Done when Mac tests cover both sheet states, and a capture shows the warning.

**F2. The Inbox shows the message before marking it read.** `selectInInbox` marks the item read before the room opens (`WorkspaceStore.swift:829-852`, the call at `:835`), and the room then scrolls to its latest message.
- Mark read only once the item's own message is on screen. If the room can't open, the item stays unread.
- The room scrolls to the item's message, opening a collapsed group if it's inside one, and highlights it briefly. Opening a room from the sidebar still shows the latest message.
- Done when tests cover the older of two requests in one room, a request inside a collapsed group, a room that can't open, and a sidebar open.

**F3. The message field keeps pasted line breaks.** `ComposerTextField.swift:151-154` replaces them with spaces, which breaks pasted code and lists.
- The field grows to about five lines, then scrolls. Return sends. Shift-Return and Option-Return add a line break. Pasted text keeps its line breaks. The field stays visible at every window size.
- Done when tests cover a multi-line paste, Return, and both line-break keys, and captures show a three-line draft wide and narrow, light and dark.

**F4. Copy connect prompt says when it is an invite.** In an account room, `ChatStore.copyableConnectPrompt` (`ChatStore.swift:498`) mints a one-time guest invite with each copy. Patrick decided on 6 Nov that every room offers the prompt, so it stays in every room.
- Where the copy mints an invite, the button and the ⋯ menu say "Copy invite for an agent". After copying, it says how long the invite and the guest's access last; the builder takes both from the server code.
- In a session's own room, once that session is in the room, the empty state no longer shows the button. The ⋯ menu keeps it.
- Rooms where no invite is minted keep "Copy connect prompt".
- Done when tests cover the label for each kind of room and the session's own room, and captures show the empty state before and after.

**F5. Team shows Waiting first, and opens the session it describes.** `TeamStore.swift:53-60` shows Working when any session on a branch works, even if another waits for a person, and the row opens the newest session's room whatever its state.
- Waiting comes before Working, which comes before idle. The row opens the room of the session whose state it shows. Waiting rows count first under the five-row limit for each person.
- The teams plan later shows one row per session; this fix doesn't block that.
- Done when tests cover a branch with one waiting and one working session, and the row limit.

## Testing

- `swift test` for CowchatMac and CowchatKit, with DEVELOPER_DIR set to Xcode.
- `scripts/mac-screens.py` captures for each fix, light and dark, wide and narrow, with `-debugAppearance` and `caffeinate`, and no open menus.
- One Fable and Astra review of the branch and its captures, then one fix round.
- Off limits: the real `~/.cowchat`, `~/.claude`, `~/.codex`, the Keychain, the CowchatMac defaults domain and Patrick's Codex daemon. Launches drop every `ORCA_*` variable. Commits use `git -c user.name=Patrick -c user.email=pmandia@me.com`.

## Needs Patrick

- F4's wording, since it narrows his 6 Nov decision: the empty state of a session's own room loses the button once the session is there.
