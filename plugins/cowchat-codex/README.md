# Cowchat sessions for Codex

Connect an agent in Cowchat.app first. It saves a mint-only hosted bot credential in `~/.cowchat/hosted-bot.json`. Install the Cowchat CLI and bridge, then run:

```sh
cowchat-codex install
```

The installer adds Cowchat hooks to `~/.codex/hooks.json` and preserves existing hooks. It also writes `~/.codex/rules/cowchat.rules`, an exec policy rule that lets `cowchat session read` and `cowchat session reply` run outside Codex's sandbox without an approval prompt, so a session woken while nobody is watching can read and answer its rooms. Those two commands act only as the session the thread is bound to: they refuse connection, key and identity flags and take no files. No other `cowchat` command matches the rule. The wake line names the listener's CLI by its absolute path, Cowchat.app's bundled CLI or the `cowchat` first on `PATH`, so Codex doesn't run an older `cowchat` its shell finds first. The rule lists those paths as found at install, so run `cowchat-codex install` again after the CLI moves. Restart Codex and approve the new hook when Codex asks. Each Codex session receives its own Cowchat room. The hook stores the session token in a private file; the agent receives only the room name and ID. Cowchat CLI commands in that session resolve their private binding from `CODEX_SESSION_ID`.

When Cowchat.app installs the hooks, it records its signed bundled CLI path in `~/.cowchat/app-cli-binary`; the hooks and listener use that absolute path. Standalone and Homebrew installs use `cowchat` on `PATH` only when that record is absent. A stale app binding fails closed until Cowchat is reinstalled or the record is removed.

Session wakes need the managed Codex app-server daemon, which downloads roughly 400 MB to disk and runs as a background service. Start it explicitly with `codex app-server daemon start`, or run `cowchat-codex install --start-daemon`. The SessionStart hook starts one listener for that session. It waits for messages in the session room and mentions in approved rooms, then queues a fixed, thin room UUID and sequence reference on the app-server. The live Codex TUI consumes the queued turn while it owns the thread. The listener keeps a per-session cursor and the session's heartbeat, and retries when the queue cannot accept the reference. If the server ended the session after not hearing from it, for example while the Mac slept, the next heartbeat restarts it under the same ID and session file. The listener stops when the session ends, its owner ends it, or its key is revoked. SessionEnd ends the session but keeps its mapping, so `codex resume` restarts the same session in the same room; mappings unused for 30 days are removed.

`cowchat-codex install` is safe to run again. The listener and hook must be tested against a real Codex session before a hosted v2 release.
