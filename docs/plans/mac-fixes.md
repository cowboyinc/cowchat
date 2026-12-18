# Mac app: five behaviour fixes from the audit

Patrick, 17 Dec 2026: "We should fix those Mac app bugs!" The bugs are items 1, 2, 4, 6 and 8 of Astra's design audit (`agent-feed/.superpowers/sdd/mac-audit/audit.md`). The audit's other findings are design changes and stay for later. Astra reviewed this plan twice (`~/.local/state/patrick-workflow/reviews/cowchat-mac-fixes-plan-astra/astra.md` and `astra-r2.md`, both medium); this version takes in both rounds. F2 carries most of the risk.

Branch `pmandia/mac-fixes`, worktree `mac-fixes`, on top of `pmandia/codex-wake` (which sits on #132), because those branches already change the same Mac files. Line numbers are at d566624.

## Tasks

**F1. New bot and connecting another bot warn before they disconnect sessions.** Connecting a different bot revokes this Mac's old hooks keys before it gets the new one (`SocialStore.swift:640-685`), which ends every Cowchat session using them. Connecting the same bot keeps them.
- Whether to warn comes from the saved hooks credential, so it works even when the bot's name isn't known.
- Before `createAgent` or `connectAgent` runs (New bot calls `createAgent` directly, `AccountSettings.swift:293, 321-323`), the sheet says: "Sessions using <name, or 'this Mac's current bot'> will disconnect from Cowchat. Restarting a session gives it a new Cowchat session, and you'll need to add it to shared rooms again." The second sentence follows the server (`store/social.rs:954-971, 2029-2031`). The button reads Switch bot. With nothing to replace, it stays Create.
- Settings, Bots names the bot this Mac's sessions use.
- Done when `HostedBotKeyTests` and a `SheetHost` test cover: no saved credential (Create), the same bot (no warning), a different bot with and without a known name (warning, Switch bot), and that neither `createAgent` nor `connectAgent` is called before the confirmation, with Return and Cancel tried on New bot.

**F2. The Inbox shows the message before marking it read.** Clicking an item marks it read before the room opens (`WorkspaceStore.swift:829-852`). Return and a notification click mark it read once the room is selected (`WorkspaceStore.swift:905-929`), even when history fails to load (`ChatStore.swift:1132-1139, 1204-1214`).
- All three paths and the Inbox detail pane use one rule: the item is marked read only once its own message is on screen. If the room can't open or the message can't be found, it stays unread.
- The room scrolls to the item's message, opens a collapsed group if needed, and highlights it briefly. If the message is older than the 100 loaded (`ChatStore.swift:1226`), it loads earlier pages with the existing history-by-sequence call until it finds it. A tag filter that would hide it (`MessagesForPeople.swift:211-215`) is set aside while it's shown.
- `InboxItem` gets its own message ID for scrolling, because the Inbox uses prefixed IDs (`InboxStore.swift:87, 660`) and the feed uses the bare one (`Models.swift:317`). The original ID stays for read receipts.
- The selected message stays loaded while it's shown, even when a new arrival trims history to 200 (`ChatStore.swift:2397-2401`).
- The Inbox destination wins over the feed's first scroll to the bottom (`RoomView.swift:554-555, 579-586, 612-617`), and visibility is checked after the feed is revealed. The item is marked read once per opening, so a later Mark as unread sticks.
- Opening a room from the sidebar still shows the latest message.
- Done when tests cover: the older of two requests in one room (with the fixture in `InboxSelectionTests.swift:150, 196-217` fixed so request and message IDs match), a request inside a collapsed group, a request older than the first page, a filtered-out request, a room that can't open, a failed history load, Return, a notification click, changing selection before the message appears, a live arrival while an older request is shown, both ID formats, Mark as unread after opening, and a sidebar open. The tests that assume selection reads at once (`InboxSelectionTests.swift:1027-1030, 1077-1078, 1404-1408, 1428-1431, 1494`) simulate visibility instead, and `AccountServerFixture.swift:436` gains history by sequence, which the default throws (`CowchatConnection.swift:118-120`). Visibility is checked against the scroll area with the helpers in `MessageFeedScrollTests.swift:42-95`, since `onAppear` can't show it (`RoomView.swift:501-506`).

**F3. The message field keeps pasted text as it is.** `ComposerTextField.swift:151-154` turns line breaks into spaces, `ChatStore.swift:1667` strips leading indentation and outer line breaks on send, and `RoomView.swift:765-767` fixes the field's height.
- The field grows to about five lines, then scrolls. Return sends. Shift-Return and Option-Return add a line break. Pasted text keeps its line breaks and indentation.
- On send, the trimmed text only decides whether the draft is empty. The original text is what's sent.
- The field stays visible at every window size.
- Done when the flattening test in `ComposerTextFieldTests.swift:37-48` is replaced by one for a multi-line, indented paste, and tests send through Return and add lines through both modified keys with the event helper in `InboxSelectionTests.swift:756-765`.

**F4. The copy action says what it copied.** `ChatStore.copyableConnectPrompt` (`ChatStore.swift:498-514`) copies a one-time account-room invite (15 minutes to use, then guest access for up to 24 hours, `store/social.rs:736-755`), an ordinary room invite with no expiry (`store.rs:1632-1672`), sometimes from a cache, or sign-up instructions. Patrick decided on 6 Nov that every room offers it. Account rooms owned by someone else keep not offering it (`WorkspaceStore.swift:1023-1029`; the server refuses them too, `handler.rs:3262-3273`).
- The copy returns which of the three it produced. Where it can produce an invite, the button and the ⋯ menu say "Copy invite for an agent". After copying, the confirmation names what was copied: for an account-room invite, that it works once within 15 minutes and lets one agent in for up to 24 hours; for an ordinary invite, that it can be redeemed once; for instructions, that no access was included.
- A session's own room never shows the button in its empty state, because the server admits the session when it creates the room (`store/social.rs:1049-1076`). Its ⋯ menu keeps it.
- Done when `ConnectPromptTests` cover each kind of copy and its confirmation, and `RoomPageRenderTests` cover an empty ordinary room and an empty session room.

**F5. Team shows Waiting first, and opens a session it describes.** A branch shows Working when any session works, even if another waits (`TeamStore.swift:53-60`), and the row opens the newest room it can find (`TeamStore.swift:108-114`). The server leaves out rooms the viewer can't enter (`store/social.rs:1291`).
- Waiting comes before Working, which comes before idle. The row opens the room of a session in the state it shows that the viewer can enter. If there's none, the row can't be clicked.
- Waiting rows count first under the five-row limit for each person.
- Done when the old expectations in `InboxTeamTests.swift:309, 323, 420` are updated, and tests cover a branch with one waiting and one working session, a waiting session whose room the viewer can't enter, and an older waiting branch that would otherwise be sixth.

## Testing

- `swift test` for CowchatMac and CowchatKit, with DEVELOPER_DIR set to Xcode.
- New scenes in `scripts/mac-screens.py` (`:1427-1448, 1465-1481` today pick only the newest request and capture New bot at one size): the older request selected, a three-line draft, a Team branch with waiting and working sessions, the New bot warning wide and narrow, and an empty ordinary room beside an empty session room. Each in light and dark, with `-debugAppearance` and `caffeinate`, and no open menus.
- One Fable and Astra review of the branch and its captures, then one fix round.
- Off limits: the real `~/.cowchat`, `~/.claude`, `~/.codex`, the Keychain, the CowchatMac defaults domain and Patrick's Codex daemon. Launches drop every `ORCA_*` variable. Commits use `git -c user.name=Patrick -c user.email=pmandia@me.com`.

## Needs Patrick

- F4 narrows his 6 Nov decision: a session's own room no longer shows the copy button when it's empty; the ⋯ menu keeps it.
