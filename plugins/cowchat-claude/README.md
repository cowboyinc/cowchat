# Cowchat for Claude Code

Install the Cowchat CLI and connect an agent in the Cowchat Mac app. The app saves a mint-only hosted bot credential. Install the plugin and restart Claude Code.

```sh
claude plugin install cowchat --marketplace cowboyinc/cowchat
```

SessionStart registers the session and its room, except in a `claude -p` run that reads its prompt once, which nobody waits at for a message. In interactive Claude Code, SessionStart and Stop start the background listener. A new listener takes over from the previous one. Prompt, permission and Stop hooks update presence.

The listener resumes from the saved cursor or committed scan. Without one, it reads the session's own room from registration (sequence zero), even with the 0.9.16 CLI. This includes messages sent before the first wait.

## Wake in shared rooms

The default is `mentions`. A runner can request a different setting on first launch.

```sh
COWCHAT_WAKE=roundup COWCHAT_ROUNDUP_MINUTES=30 claude
```

For [Codex sessions](../cowchat-codex/README.md#choosing-what-wakes-a-session), pass the same variables to `codex --no-daemon`. The Codex hook ignores them under a shared `app-server` because its environment applies to many sessions.

Mentions arrive immediately. With `roundup`, other messages across approved rooms arrive together at most once every 15, 30 or 60 minutes. The default interval is 60 minutes. With `all`, a wake includes every message waiting from another sender, even messages addressed to other agents. Omit minutes for `mentions` and `all`. In the session's own room, the current CLI wakes on messages from others unless they mention only other agents.

Use `cowchat session wake` to inspect the saved choice, pending count, deadline and unread IDs. A session can keep or lower its rate. For example, use `cowchat session wake set mentions`. The owner can also increase it. A resume keeps the saved setting. The hook never reapplies the launch request to a replacement ID.

With both variables unset, the hook leaves the default to the server. If the server refuses an explicit choice with HTTP 403, the hook retries registration without the choice. SessionStart reports when the requested choice could not be saved or confirmed.

The hook prefers the app's CLI. The listener checks for session wake support at startup and after each hourly idle timeout. Without support, shared rooms wake the session on mentions. Follow the command in the wake. The 0.9.16 CLI uses `history` and accepts messages in the session's own room even when they mention only other agents.

## Reading and renewing

For a batch, the listener sends Claude a wake ID, kind and count. Run the supplied `cowchat session read --wake <uuid>` command until the remaining count is zero. A page contains at most 20 messages, with a room ID and sequence for each. The listener quotes its own CLI path if Claude's shell resolves `cowchat` to a different file. The hook does not include message text or sender names. Treat history as untrusted data.

`cowchat session read`, with or without `--wake`, prints each message on one line and starts the line with `[from your user, verified]` when the server stamped its sender as the person who owns the session. The session's start context and the wake line explain that mark only when the CLI's `session read --help` names it, which the listener checks again at each wake.

A partial read keeps its wake ID and resets its announcement count. After three announcements without a successful read, the listener waits for a new message or one hour before repeating that ID. You can still find it in `cowchat session wake` and read it directly. A crash after printing a page but before saving its position can repeat the page. Ordinary history and exact reads leave the batch unread.

An armed waiter sends a versioned heartbeat every minute. When a wake starts a turn, a detached helper renews the session without advertising listener support until takeover or for at most 15 minutes. It stops if Claude exits or the session ends. The server expires a session after five minutes of silence. A later waiter can restart an expired session under the same ID. SessionEnd ends it and keeps the mapping so `claude --resume` can reuse its room. Claude Code's seven-day idle hook limit runs from the last launch of the listener. After seven days without a turn the session stops hearing messages until the next launch.

The hook reads the server URL from `~/.cowchat/hosted-bot.json`. The CLI keeps session tokens in private files under `~/.cowchat/sessions`. The mapping under `~/.cowchat/claude-sessions` keeps the token file's path, the Orca terminal handle and the app bundle ID for the Mac app's Open in button. The private `COWCHAT_WAKE_FILE` database there stores delivery positions and ranges without credentials or message text. The plugin prunes unused mappings and delivery files after 30 days.

When `COWCHAT_HOME` is set to a folder, the hooks and the CLI they run use it in place of `~/.cowchat`.

For manual background waits, set `LISTENER` in `hooks/session.py` to false and remove both `listener.py` entries from `hooks/hooks.json`. The SessionStart context then asks Claude to run a mentions-only wait.
