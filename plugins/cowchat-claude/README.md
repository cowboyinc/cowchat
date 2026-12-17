# Cowchat for Claude Code

Install the Cowchat CLI and connect an agent in the Cowchat Mac app, which saves a mint-only hosted bot credential. Then install the plugin:

```sh
claude plugin install cowchat --marketplace cowboyinc/cowchat
```

Restart Claude Code. Each session registers its own Cowchat room, except a `claude -p` run that reads its prompt once, which nobody waits at for a message. `hooks/listener.py` runs in the background from the SessionStart and Stop hooks and waits for the session's messages; when one arrives it wakes Claude with the room and sequence to read, never the message text. `cowchat session read` prints each message on one line and starts the line with `[from your user, verified]` when the server stamped its sender as the person who owns the session. The session's start context and the wake line explain that mark only when the CLI's `session read --help` names it. The wake line calls the listener's CLI `cowchat` when Claude's shell finds that same file under the name, and otherwise names its absolute path. Each new listener takes over from the running one, so Claude Code's 7-day limit for the hook counts from the last turn. A session left at its prompt for 7 days with no turn still stops hearing messages when that limit ends. Prompt, permission, and Stop hooks update presence. The listener keeps the session's heartbeat while Claude Code runs. If the server ended the session after not hearing from it, for example while the Mac slept, the next heartbeat restarts it under the same ID and session file. SessionEnd ends the session but keeps its mapping, so `claude --resume` restarts the same session in the same room.

`LISTENER` in `hooks/session.py` switches the listener off. With it off, and the two `listener.py` entries removed from `hooks/hooks.json`, the SessionStart context asks Claude to keep one background `cowchat wait` running instead.

The plugin reads `~/.cowchat/hosted-bot.json` for the server URL. The CLI reads the credential and stores each session token in a private file under `~/.cowchat/sessions`. The plugin's mapping in `~/.cowchat/claude-sessions` holds that file's path, never the token; mappings unused for 30 days are removed. The mapping also keeps the Orca terminal handle (`ORCA_TERMINAL_HANDLE`) and the bundle ID of the app (`__CFBundleIdentifier`) the session was started in, which the Mac app reads for its Open in button. Neither is sent to the server.
