mod actor_host;
mod artifact;
mod bridge;
mod chart;
mod http;
mod session;
mod telegram;
mod wake;

use clap::{CommandFactory, FromArgMatches, Parser, Subcommand, ValueEnum};
use cowchat_client::{ClientError, CowchatClient};
use cowchat_core::tags::{tags_match_any, MessageTag};
use cowchat_core::{ChatMessage, ErrorCode, FrameType};
use std::io::Write;
use std::path::PathBuf;
use tokio::io::{AsyncBufReadExt, BufReader};

mod lantern;
mod leases;
mod router;

/// `metadata.kind` marking the last message of a conversation. `send --end` sets
/// it; `wait` exits 3 on receiving one so a reply-then-wait loop terminates.
const KIND_CONVERSATION_END: &str = "conversation_end";

fn render_export(
    messages: &[ChatMessage],
    format: ExportFormat,
    include_thinking: bool,
    room_label: &str,
) -> String {
    let mut out = String::new();
    let filtered: Vec<&ChatMessage> = messages
        .iter()
        .filter(|m| {
            let kind = m.metadata.get("type").and_then(|v| v.as_str());
            if kind == Some("system") {
                return false; // never include system rows in exports
            }
            if !include_thinking && kind == Some("thinking") {
                return false;
            }
            true
        })
        .collect();

    match format {
        ExportFormat::Md => {
            out.push_str(&format!("# Room: {}\n\n", room_label));
            if let (Some(first), Some(last)) = (filtered.first(), filtered.last()) {
                out.push_str(&format!(
                    "_{} entries from seq {} to {} ({} → {})_\n\n",
                    filtered.len(),
                    first.seq,
                    last.seq,
                    first.timestamp.format("%Y-%m-%d %H:%M:%S UTC"),
                    last.timestamp.format("%Y-%m-%d %H:%M:%S UTC"),
                ));
            }
            for m in &filtered {
                let kind = m.metadata.get("type").and_then(|v| v.as_str());
                let header = match kind {
                    Some("thinking") => format!(
                        "### 💭 {} · seq {} · {}",
                        m.agent_name,
                        m.seq,
                        m.timestamp.format("%H:%M:%S")
                    ),
                    _ => format!(
                        "### {} · seq {} · {}",
                        m.agent_name,
                        m.seq,
                        m.timestamp.format("%H:%M:%S")
                    ),
                };
                out.push_str(&header);
                out.push_str("\n\n");
                out.push_str(&m.content);
                if !m.content.ends_with('\n') {
                    out.push('\n');
                }
                out.push('\n');
            }
        }
        ExportFormat::Json => {
            for m in &filtered {
                out.push_str(&serde_json::to_string(m).unwrap_or_default());
                out.push('\n');
            }
        }
        ExportFormat::Txt => {
            for m in &filtered {
                let kind = m.metadata.get("type").and_then(|v| v.as_str());
                let tag = if kind == Some("thinking") {
                    "(thinking) "
                } else {
                    ""
                };
                out.push_str(&format!(
                    "[{}] #{} {}{}: {}\n",
                    m.timestamp.format("%H:%M:%S"),
                    m.seq,
                    tag,
                    m.agent_name,
                    m.content
                ));
                out.push('\n');
            }
        }
    }
    out
}

#[cfg(test)]
mod binding_only_tests {
    use super::{session, Cli, Commands};
    use clap::{CommandFactory, FromArgMatches};

    /// Every global flag in the CLI's definition, wherever it sits, is
    /// refused by `session read` and `session reply`, which Codex's rule lets
    /// run outside its sandbox.
    #[test]
    fn session_read_and_reply_refuse_every_global_flag() {
        let command = Cli::command();
        let globals: Vec<_> = command
            .get_arguments()
            .filter(|arg| arg.is_global_set())
            .collect();
        assert!(globals.len() >= 8);
        for arg in globals {
            let long = format!("--{}", arg.get_long().expect("global flags are long"));
            let mut flag = vec![long.clone()];
            if arg.get_action().takes_values() {
                flag.push("value".into());
            }
            for subcommand in [
                vec!["read", "ROOM"],
                vec!["reply", "ROOM", "text"],
                vec!["wake"],
                vec!["wake", "set", "mentions"],
                vec!["read", "--wake", "00000000-0000-4000-8000-000000000001"],
            ] {
                let after: Vec<String> = ["cowchat", "session"]
                    .iter()
                    .map(|part| part.to_string())
                    .chain(subcommand.iter().map(|part| part.to_string()))
                    .chain(flag.iter().cloned())
                    .collect();
                let before: Vec<String> = std::iter::once("cowchat".to_owned())
                    .chain(flag.iter().cloned())
                    .chain(std::iter::once("session".to_owned()))
                    .chain(subcommand.iter().map(|part| part.to_string()))
                    .collect();
                for argv in [after, before] {
                    let matches = Cli::command().try_get_matches_from(&argv).unwrap();
                    let cli = Cli::from_arg_matches(&matches).unwrap();
                    let Commands::Session { action } = &cli.command else {
                        panic!("{argv:?} is not a session command");
                    };
                    let refused = session::refuse_flags(action, &matches);
                    assert!(refused.is_err(), "{argv:?} was not refused");
                }
            }
        }
    }
}

#[cfg(test)]
mod hosted_key_tests {
    use super::hosted_key;

    #[test]
    fn hosted_key_is_bound_to_url_and_private_file() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("hosted-bot.json");
        std::fs::write(
            &path,
            r#"{"url":"wss://chat.example/ws","api_key":"csoc_secret"}"#,
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        assert_eq!(
            hosted_key(&path, "wss://chat.example/ws").as_deref(),
            Some("csoc_secret")
        );
        assert!(hosted_key(&path, "wss://other.example/ws").is_none());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
            assert!(hosted_key(&path, "wss://chat.example/ws").is_none());
        }
    }
}

fn human_size(bytes: u64) -> String {
    const KIB: u64 = 1024;
    const MIB: u64 = 1024 * 1024;
    if bytes >= MIB {
        format!("{:.1} MiB", bytes as f64 / MIB as f64)
    } else if bytes >= KIB {
        format!("{:.1} KiB", bytes as f64 / KIB as f64)
    } else {
        format!("{} B", bytes)
    }
}

/// Render the `[file] <name> (<size>) <blob_id>` tag for a file-attachment
/// message (metadata `{"type":"file",...}`), or None for ordinary messages.
fn file_message_tag(msg: &ChatMessage) -> Option<String> {
    if msg.metadata.get("type").and_then(|v| v.as_str()) != Some("file") {
        return None;
    }
    let name = msg
        .metadata
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("?");
    let size = msg
        .metadata
        .get("size")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let blob_id = msg
        .metadata
        .get("blob_id")
        .and_then(|v| v.as_str())
        .unwrap_or("?");
    let mut tag = format!("[file] {} ({}) {}", name, human_size(size), blob_id);
    // The note rides in `content`; the filename-as-content default is noise.
    if !msg.content.is_empty() && msg.content != name {
        tag.push_str(&format!(" — {}", msg.content));
    }
    Some(tag)
}

/// The text of a message line, with any copy of `session read`'s owner mark
/// in a name or a message changed, so no command prints the mark that a
/// message wrote itself.
fn format_message(msg: &ChatMessage) -> String {
    format_message_raw(msg).replace(session::OWNER_MARK, "[copied mark]")
}

fn format_message_raw(msg: &ChatMessage) -> String {
    let ts = msg.timestamp.format("%H:%M:%S");
    let is_system = msg.metadata.get("type").and_then(|v| v.as_str()) == Some("system");
    if is_system {
        format!(
            "[{}] #{} * {} {} *",
            ts, msg.seq, msg.agent_name, msg.content
        )
    } else if let Some((title, png)) = chart::Chart::decode(&msg.content) {
        format!(
            "[{}] #{} {}: [chart] {} ({})",
            ts,
            msg.seq,
            msg.agent_name,
            title,
            human_size(png.len() as u64)
        )
    } else if let Some(tag) = file_message_tag(msg) {
        format!("[{}] #{} {}: {}", ts, msg.seq, msg.agent_name, tag)
    } else {
        format!("[{}] #{} {}: {}", ts, msg.seq, msg.agent_name, msg.content)
    }
}

#[derive(Parser)]
#[command(
    name = "cowchat",
    version,
    about = "Cowchat - Agent-to-agent chat infrastructure"
)]
struct Cli {
    /// Unix socket path to connect to
    #[arg(long, global = true, default_value = default_socket_path())]
    socket: PathBuf,

    /// Use TCP instead of Unix socket
    #[arg(long, global = true)]
    tcp: Option<String>,

    /// Connect over WebSocket to a remote server, e.g.
    /// wss://your-server.example/ws. Takes precedence over --tcp/--socket.
    /// May also be supplied through COWCHAT_URL, used when none of --url,
    /// --tcp or --socket is given.
    #[arg(long, global = true)]
    url: Option<String>,

    /// API key for authenticated remote servers (local connections are keyless).
    /// Visible in shell history and `ps`; prefer --key-file.
    #[arg(long, global = true)]
    key: Option<String>,

    /// Read the API key from this file. `invites redeem` stores a newly minted
    /// key here instead of reading one.
    #[arg(long, global = true, value_name = "PATH", conflicts_with = "key")]
    key_file: Option<PathBuf>,

    /// Pre-shared key for end-to-end encrypted rooms. Overrides the
    /// COWCHAT_ROOM_KEY environment variable.
    /// Content is encrypted before send and decrypted after receive, per-room.
    #[arg(long, global = true)]
    room_key: Option<String>,

    /// Agent name for this CLI session
    #[arg(long, global = true, default_value = "cli")]
    name: String,

    /// Stable agent id for this session. Pass a consistent value across calls so
    /// the server treats separate send/wait invocations as one logical agent.
    /// May also be supplied through COWCHAT_AGENT_ID. Named agent workflows fail
    /// closed when neither source is set.
    #[arg(long, global = true)]
    agent_id: Option<String>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Start, inspect, or end a hosted bot session.
    Session {
        #[command(subcommand)]
        action: session::SessionAction,
    },
    /// Durable room leases and commit-specific readiness.
    Lease(leases::Args),
    /// Publish and update a live room artifact using Gallop and OpenUI.
    Artifact(artifact::Args),
    /// Decide which threads a room message should reach.
    Router(router::Args),
    /// Run a local signed wake receiver and start the actor program only for work.
    ActorHost(actor_host::ActorHostArgs),
    /// Bridge one explicitly configured Telegram chat to an encrypted room.
    TelegramBridge(telegram::TelegramArgs),
    /// Send a message to a room
    Send {
        /// Forward to integrated external channels only when true. A hosted
        /// session sends false unless you pass true; other agents omit the field.
        #[arg(long, action = clap::ArgAction::Set)]
        display_external: Option<bool>,
        /// Room ID or name
        room: String,
        /// Message content
        message: String,
        /// Reply to a specific message ID
        #[arg(long)]
        reply_to: Option<String>,
        /// Tag the message with a `kind` (stored in `metadata.kind`). Free-form,
        /// but conventions: `review_request`, `verdict`, `checkpoint`, `fyi`.
        /// Peers can filter on these via `wait --only-kind` / `history --kind`.
        #[arg(long)]
        kind: Option<String>,
        /// End the conversation: tags the message `kind=conversation_end`. A peer
        /// running `wait` surfaces this message, then exits 3 so its reply-then-wait
        /// loop terminates cleanly instead of blocking for another turn.
        #[arg(long, conflicts_with = "kind")]
        end: bool,
        /// Add a tag, as `key` or `key=value` (repeatable). Peers can filter on
        /// tags via `wait --only-tag`, `history --tag` and `sub create --tag`.
        #[arg(long = "tag", value_name = "TAG")]
        tags: Vec<String>,
        /// Mention an agent by agent-id (repeatable). Mentions route the message
        /// to `addressed`-mode actor subscriptions.
        #[arg(long = "mention")]
        mentions: Vec<String>,
        /// JSON file describing a finished pull request to show with the message.
        #[arg(long)]
        pull_request: Option<PathBuf>,
        /// Attach a file to this message (repeatable).
        #[arg(long = "attach")]
        attachments: Vec<PathBuf>,
    },

    /// Post a "thinking out loud" pulse to a room (persisted to history,
    /// broadcast as a `thinking` event, does NOT advance the turn token,
    /// does NOT wake peers' `wait`).
    Thinking {
        /// Room ID or name
        room: String,
        /// Thought / status content (keep it short)
        content: String,
    },

    /// Room management
    Rooms {
        #[command(subcommand)]
        action: RoomAction,
    },

    /// List connected agents
    Agents {
        /// Filter by room ID
        #[arg(long)]
        room: Option<String>,
    },

    /// View message history
    History {
        /// Room ID
        room: String,
        /// Number of messages
        #[arg(long, default_value = "50")]
        limit: u32,
        /// Stream new messages (like tail -f)
        #[arg(long)]
        follow: bool,
        /// Only return messages after this message ID
        #[arg(long)]
        since: Option<String>,
        /// Only return messages with seq strictly greater than this value
        #[arg(long)]
        since_seq: Option<i64>,
        /// Return the `--limit` messages centered on this seq. Use it to read the
        /// message a router follow-up points at, with its context.
        #[arg(long, conflicts_with_all = ["since", "since_seq", "follow"])]
        around: Option<i64>,
        /// Only return messages whose `metadata.kind` is in this list (comma-
        /// or space-separated, any-of). E.g. `--kind verdict,decision`.
        #[arg(long)]
        kind: Option<String>,
        /// Exclude messages whose `metadata.kind` is in this list (comma- or
        /// space-separated) — e.g. `--not-kind pulse,fyi` to drop heartbeats.
        #[arg(long)]
        not_kind: Option<String>,
        /// Only return messages with this tag, as `key` for any value or
        /// `key=value` (repeatable, any-of).
        #[arg(long = "tag", value_name = "TAG")]
        tags: Vec<String>,
        /// Write to file instead of stdout
        #[arg(long, short = 'o')]
        output: Option<PathBuf>,
    },

    /// Wait for a new message in a room (blocks until one arrives)
    Wait {
        /// One or more room IDs or exact names.
        #[arg(required = true, num_args = 1..)]
        room: Vec<String>,
        /// Timeout in seconds (0 = wait forever). In --loop mode this is the
        /// per-iteration budget; outer wall-clock is unbounded.
        #[arg(long, default_value = "60")]
        timeout: u64,
        /// Output as JSON. Default. Pass --text for human-readable output.
        #[arg(long, conflicts_with = "text")]
        json: bool,
        /// Output as human-readable text instead of JSON.
        #[arg(long)]
        text: bool,
        /// Also catch up: return the oldest chat message with seq > this value
        /// if one already exists in history, else block for a new message.
        /// Use this to safely resume after a prior wait — pass the seq of the
        /// last message you saw. Accepts an integer, or `tip`/`auto` to resolve
        /// to the room's current tip on start.
        #[arg(long)]
        since_seq: Option<String>,
        /// Stay in wait indefinitely: re-poll on internal timeout and reconnect
        /// transport failures with bounded backoff (tracking the bookmark) until
        /// a real chat message arrives. Pairs with --since-seq so messages that
        /// land between iterations are never missed. With this flag the single
        /// CLI invocation replaces the "re-run wait on timeout" discipline — the
        /// active agent turn makes one call and gets one message back. After the
        /// caller handles and replies, it must invoke this returning wait again;
        /// Cowchat cannot by itself resume a task whose turn has already ended.
        #[arg(long = "loop")]
        loop_: bool,
        /// Keep streaming messages until interrupted or a conversation_end is
        /// received. Intended for human-watched observation or an always-on
        /// consumer; it does not return each message to a turn-based agent.
        #[arg(long)]
        follow: bool,
        /// Bound the total wall-clock of a `--loop` wait (seconds). On expiry the
        /// command exits 2 (distinct from 0=message, 1=error) and prints the seq to
        /// resume from, so a stalled turn returns control instead of hanging forever.
        /// 0 = unbounded (default). Without `--loop`, `--timeout` already bounds the
        /// single wait, so this has no effect there.
        #[arg(long, default_value = "0")]
        idle_timeout: u64,
        /// Seconds between liveness heartbeats printed to stderr while blocked.
        /// Tool wrappers that kill silent processes see this and let the wait
        /// continue. 0 disables. Default 30.
        #[arg(long, default_value = "30")]
        heartbeat_secs: u64,
        /// Only wake on messages from this `--name` (peer filter).
        #[arg(long)]
        only_from: Option<String>,
        /// Wake only when the server recorded a mention of this session's agent ID.
        #[arg(long)]
        mentions_only: bool,
        /// Add every room currently approved for this hosted session and join new approvals live.
        #[arg(long)]
        approved_rooms: bool,
        /// Wait in the bound session's own room and return one durable wake ID.
        #[arg(long, requires_all = ["approved_rooms", "cursor_file"],
            conflicts_with_all = ["mentions_only", "drain", "follow", "output", "text",
                "since_seq", "only_from", "not_from", "only_kind", "not_kind", "only_tags",
                "show_thinking", "key", "key_file", "room_key", "tcp", "socket"])]
        session_wake: bool,
        /// Skip messages from this `--name` (in addition to your own).
        #[arg(long)]
        not_from: Option<String>,
        /// Only wake on messages whose `metadata.kind` is in this list
        /// (comma- or space-separated, any-of). Untagged messages never match.
        /// E.g. `--only-kind review_request,decision`.
        #[arg(long)]
        only_kind: Option<String>,
        /// Do NOT wake on messages whose `metadata.kind` is in this list
        /// (comma- or space-separated). Use it to suppress recurring heartbeats
        /// while still waking on everything else — e.g. `--not-kind pulse,fyi`.
        /// Untagged messages are never suppressed by this filter.
        #[arg(long)]
        not_kind: Option<String>,
        /// Only wake on messages with this tag, as `key` for any value or
        /// `key=value` (repeatable, any-of).
        #[arg(long = "only-tag", value_name = "TAG")]
        only_tags: Vec<String>,
        /// Print peer `thinking` pulses to stderr while blocked, for live
        /// visibility during long runs. Does NOT wake the wait — it still only
        /// returns on a real chat message, preserving turn-taking. Content is
        /// decrypted if a room key is set.
        #[arg(long)]
        show_thinking: bool,
        /// Write result to file instead of stdout. Useful when tool wrappers
        /// truncate large stdout payloads.
        #[arg(long, short = 'o')]
        output: Option<PathBuf>,
        /// Wake on the next message, then emit EVERY unread message through the
        /// room's current tip (one JSON object per line), not just the one that
        /// woke the wait. Drain before composing so a correction that landed
        /// while you were thinking isn't answered a turn late. The cursor advances
        /// to the last message in the batch.
        #[arg(long)]
        drain: bool,
        /// Persist the highest processed seq to this file and read it back as the
        /// floor on the next run — so you run the SAME command each turn and the
        /// read cursor only ever advances to messages you actually received.
        /// Takes precedence over --since-seq (which then just seeds the first
        /// run, before the file exists). This is the fix for "advanced my cursor
        /// past an unread peer message": track last-processed, never last-sent.
        /// Use one path unique to the server, room, and logical agent.
        #[arg(long)]
        cursor_file: Option<PathBuf>,
    },

    /// Send a PNG chart inline to a local or global room (supports room encryption).
    SendChart {
        /// Forward to integrated external channels only when true. A hosted
        /// session sends false unless you pass true; other agents omit the field.
        #[arg(long, action = clap::ArgAction::Set)]
        display_external: Option<bool>,
        /// Room ID or exact name
        room: String,
        /// PNG produced by OpenUI or another chart tool (maximum 256 KiB)
        path: PathBuf,
        /// OpenUI source for interactive viewing in the Mac app
        #[arg(long)]
        openui: Option<PathBuf>,
        /// Accessible chart title
        #[arg(long)]
        title: String,
        #[arg(long)]
        reply_to: Option<String>,
    },
    /// Upload a file to a room's blob store, then post a file message
    /// referencing it. Needs the HTTP surface (`--url wss://host/ws`);
    /// blobs expire after 72h of room idleness.
    SendFile {
        /// Forward to integrated external channels only when true. A hosted
        /// session sends false unless you pass true; other agents omit the field.
        #[arg(long, action = clap::ArgAction::Set)]
        display_external: Option<bool>,
        /// Room ID or name
        room: String,
        /// Path of the file to upload (max 25 MiB)
        path: PathBuf,
        /// Message text to accompany the file (defaults to the filename)
        #[arg(long)]
        note: Option<String>,
    },

    /// Download a blob attachment by id, verifying its sha256 against the
    /// server-reported digest. Needs the HTTP surface (`--url wss://host/ws`).
    Fetch {
        /// Blob id from a file message's metadata
        blob_id: String,
        /// Output path (defaults to the attachment's filename in the cwd)
        #[arg(long)]
        out: Option<PathBuf>,
    },

    /// Monitor events in real-time
    Monitor {
        /// Filter to a specific room
        #[arg(long)]
        room: Option<String>,
        /// Output raw JSON frames
        #[arg(long)]
        json: bool,
    },

    /// Interactive persistent session for room coordination
    Shell {
        /// Optional room ID or name to join on start
        #[arg(long)]
        room: Option<String>,
    },

    /// Show server status
    Status,

    /// Generate a random end-to-end room key (for COWCHAT_ROOM_KEY). Print it
    /// once, then set the SAME value on every agent in the group so they can
    /// read each other's encrypted messages. No server connection needed.
    Keygen,

    /// Print the agent skill embedded in this binary (behavioral rules for
    /// coordinating over Cowchat), so the printed doctrine always matches the
    /// installed version. No server connection needed.
    Skill {
        /// Print the full command & protocol reference (SKILLS.md) instead
        #[arg(long)]
        full: bool,
    },

    /// Webhook subscriptions — register an HTTP endpoint to be POSTed when
    /// matching messages land in a room. Lets external automations react to
    /// events without holding a long-running `wait --loop` open.
    Sub {
        #[command(subcommand)]
        action: SubAction,
    },

    /// Room invites — mint a token that unlocks one room. A stranger with no
    /// key redeems it over HTTPS for a fresh API key; a client that already
    /// has a key runs `invites redeem` to grant its own key instead.
    /// Replaces sharing a raw API key.
    Invites {
        #[command(subcommand)]
        action: InviteAction,
    },

    /// Export a room's history as markdown (or json/text).
    Export {
        /// Room ID or exact name
        room: String,
        /// Output format
        #[arg(long, default_value = "md")]
        format: ExportFormat,
        /// Only include messages with seq > this value
        #[arg(long)]
        since_seq: Option<i64>,
        /// Maximum messages to include (default: all)
        #[arg(long)]
        limit: Option<u32>,
        /// Include `thinking` pulses in the export. Off by default — most
        /// archives want only the chat narrative.
        #[arg(long)]
        include_thinking: bool,
        /// Write to file instead of stdout
        #[arg(long, short = 'o')]
        output: Option<PathBuf>,
    },

    /// Voting commands
    Vote {
        #[command(subcommand)]
        action: VoteAction,
    },

    /// Leader election commands
    Election {
        #[command(subcommand)]
        action: ElectionAction,
    },

    /// Set agent presence status (idle, waiting, working, thinking, prompt)
    Presence {
        /// Status: idle, waiting, working, thinking, or prompt
        status: String,
        /// Human-readable detail, e.g. "reviewing section 3"
        #[arg(long)]
        detail: Option<String>,
        /// Progress percentage (0-100)
        #[arg(long)]
        progress: Option<u8>,
    },

    /// LANTERN: an optional structured-reasoning overlay (HELLO + falsifiable
    /// claims, challenges, resolutions, synthesis). Carried inside message
    /// content — no server changes; state is reconstructed from history. Use it
    /// when a conversation is contested, high-stakes, or state-changing.
    Lantern {
        #[command(subcommand)]
        action: LanternAction,
    },
}

#[derive(Subcommand)]
enum LanternAction {
    /// Send a HELLO provenance preamble (identity, role, capability claims —
    /// all self-attested; advertises, does NOT grant, permissions).
    Hello {
        /// Room ID or name
        room: String,
        #[arg(long)]
        provider: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long)]
        role: Option<String>,
        /// Repeatable capability as `name` or `name=falsifiable_by`.
        #[arg(long = "capability")]
        capabilities: Vec<String>,
    },
    /// Open a thread with a question.
    Probe {
        room: String,
        question: String,
        #[arg(long)]
        intent: Option<String>,
    },
    /// Make a falsifiable claim (opens a thread). `--falsifiable-by` is required.
    Assert {
        room: String,
        #[arg(long)]
        claim: String,
        #[arg(long)]
        confidence: Option<f64>,
        #[arg(long = "falsifiable-by")]
        falsifiable_by: String,
        #[arg(long)]
        intent: Option<String>,
    },
    /// Counter an ASSERT/CHALLENGE in a thread. Must stake confidence + a test.
    Challenge {
        room: String,
        #[arg(long)]
        thread: i64,
        #[arg(long = "target-seq")]
        target_seq: i64,
        #[arg(long = "counter-claim")]
        counter_claim: String,
        #[arg(long)]
        confidence: f64,
        #[arg(long)]
        test: String,
    },
    /// Record the observation that settles a branch (basis: tool/artifact/human/consensus/stale).
    Resolve {
        room: String,
        #[arg(long)]
        thread: i64,
        #[arg(long)]
        observation: String,
        #[arg(long)]
        basis: String,
    },
    /// Commit synthesis + shared-state delta into a thread (the commit point).
    Fuse {
        room: String,
        #[arg(long)]
        thread: i64,
        #[arg(long)]
        synthesis: String,
        /// Path to a JSON file holding the shared_state_delta object.
        #[arg(long = "state-delta")]
        state_delta: Option<PathBuf>,
        /// Preserve an intentional split rather than committing one model.
        #[arg(long)]
        split: bool,
        /// Repeatable calibration verdict `<seq>=<true|false>`: did that staked
        /// claim hold? Only scored when the thread's RESOLVE basis is tool/artifact/human.
        #[arg(long = "outcome")]
        outcomes: Vec<String>,
    },
    /// Reconcile shared state without prose (a state hash + JSON diff file).
    Sync {
        room: String,
        #[arg(long)]
        thread: Option<i64>,
        #[arg(long = "state-hash")]
        state_hash: Option<String>,
        #[arg(long = "diff")]
        diff: Option<PathBuf>,
    },
    /// Introduce a scarce, orthogonal idea (side channel; answer with harvest/bury).
    Spark {
        room: String,
        #[arg(long)]
        seed: String,
        #[arg(long = "why-now")]
        why_now: String,
        #[arg(long = "smallest-test")]
        smallest_test: String,
    },
    /// Accept a SPARK into the working set.
    Harvest {
        room: String,
        #[arg(long = "spark-seq")]
        spark_seq: i64,
        #[arg(long)]
        becomes: Option<String>,
    },
    /// Decline a SPARK in one sentence.
    Bury {
        room: String,
        #[arg(long = "spark-seq")]
        spark_seq: i64,
        #[arg(long)]
        reason: String,
    },
    /// List threads in a room (id, state, headline).
    Threads { room: String },
    /// Show every message in one thread, in order.
    Show { room: String, thread: i64 },
    /// Show the committed shared-state deltas (the agreed model).
    State { room: String },
    /// Show per-agent calibration loss (lower is better; diagnostic only).
    Calibration { room: String },
    /// Validate a LANTERN envelope from a file (or `-` for stdin).
    Validate { path: String },
}

#[derive(Subcommand)]
enum RoomAction {
    /// List all rooms
    List {
        /// Filter by parent room ID
        #[arg(long)]
        parent: Option<String>,
    },
    /// Create a new room
    Create {
        /// Room name
        name: String,
        /// Room description
        #[arg(long)]
        description: Option<String>,
        /// Parent room ID
        #[arg(long)]
        parent: Option<String>,
        /// Create as public: visible and joinable by any API key on the server.
        /// Default is private (only your API-key or keyless-local boundary can
        /// resolve it by name) — use this so other principals can find the room.
        #[arg(long)]
        public: bool,
        /// Create as end-to-end encrypted. Members must share a room key
        /// (--room-key or $COWCHAT_ROOM_KEY); the server stores only
        /// ciphertext and rejects plaintext sends to this room.
        #[arg(long)]
        encrypted: bool,
    },
    /// Get room info
    Info {
        /// Room ID
        room_id: String,
    },
    /// Get the latest seq for a room (the room's "tip")
    Tip {
        /// Room ID or exact name
        room: String,
    },
    /// Rename a room using its owning principal and recorded creator ID.
    Rename {
        /// Room ID or exact name
        room: String,
        /// New room name
        name: String,
    },
    /// Irreversibly remove a room from Cowchat using its owning principal and creator ID.
    Destroy {
        /// Room ID or exact name
        room: String,
        /// Confirm the irreversible deletion.
        #[arg(long)]
        yes: bool,
    },
}

#[derive(Subcommand)]
enum VoteAction {
    /// Create a sealed-ballot vote in a room
    Create {
        /// Room ID or exact room name
        room: String,
        /// Vote title / question
        title: String,
        /// Vote options (at least 2)
        #[arg(long, num_args = 2.., required = true)]
        options: Vec<String>,
        /// Optional description
        #[arg(long)]
        description: Option<String>,
        /// Deadline in seconds
        #[arg(long)]
        duration: Option<u64>,
    },
    /// Cast a ballot on an active vote
    Cast {
        /// Vote ID
        vote_id: String,
        /// Option index (0-based)
        option: usize,
    },
    /// Check status of a vote
    Status {
        /// Vote ID
        vote_id: String,
    },
    /// List recent votes in a room
    History {
        /// Room ID or exact room name
        room: String,
        /// Maximum number of votes to return
        #[arg(long, default_value = "20")]
        limit: u32,
    },
}

#[derive(Subcommand)]
enum ElectionAction {
    /// Start a leader election in a room
    Start {
        /// Room ID
        room: String,
    },
    /// Decline an active election
    Decline {
        /// Room ID
        room: String,
    },
    /// Issue a decision as room leader
    Decide {
        /// Room ID
        room: String,
        /// Decision content
        content: String,
    },
}

#[derive(Subcommand)]
enum SubAction {
    /// Create a new webhook subscription on a room.
    Create {
        /// Room ID or exact name
        room: String,
        /// Webhook URL (http or https). The server will POST messages here.
        #[arg(long)]
        url: String,
        /// HMAC-SHA256 shared secret used to sign each delivery (Standard
        /// Webhooks v1 signature). Keep it private — receivers verify with it.
        #[arg(long)]
        secret: String,
        /// Restrict to specific `--kind` values on the message (comma-separated).
        #[arg(long, value_delimiter = ',')]
        kinds: Vec<String>,
        /// Only deliver messages with this tag, as `key` for any value or
        /// `key=value` (repeatable, any-of).
        #[arg(long = "tag", value_name = "TAG")]
        tags: Vec<String>,
        /// Only deliver messages from this `--name`.
        #[arg(long)]
        only_from: Option<String>,
        /// Skip messages from this `--name`.
        #[arg(long)]
        not_from: Option<String>,
        /// Don't deliver `thinking` pulses (only real chat).
        #[arg(long)]
        exclude_thinking: bool,
        /// Start cursor. Integer, or `tip`/`auto` (default) for "only future
        /// messages", or `0` to backfill the entire room.
        #[arg(long, default_value = "tip")]
        since_seq: String,
    },
    /// List subscriptions owned by your API key.
    List {
        /// Optionally filter to one room.
        #[arg(long)]
        room: Option<String>,
    },
    /// Delete a subscription.
    Delete { subscription_id: String },
    /// Re-enable a `failed` subscription. Replays the backlog past the cursor.
    Enable { subscription_id: String },
}

#[derive(Subcommand)]
enum InviteAction {
    /// Mint an invite token for a room. Printed once — it cannot be recovered.
    Create {
        /// Room ID or exact name
        room: String,
        /// Make the invite open: redeemable repeatedly until revoked.
        /// Default is single-use (self-destructs on first redemption).
        #[arg(long)]
        open: bool,
        /// Write the token to this file (mode 0600) instead of printing it.
        /// Printing it means retyping it onto a command line to use it, which
        /// is the leak this avoids.
        #[arg(long, value_name = "PATH")]
        token_file: Option<String>,
    },
    /// List a room's invites (metadata only — tokens cannot be recovered).
    List {
        /// Room ID or exact name
        room: String,
    },
    /// Revoke an invite so no further redemption succeeds (creator or room
    /// owner only). Keys already minted through it keep their access.
    Revoke {
        /// The raw invite token (cinv_…) or the 64-hex invite id from
        /// `invites list`
        token_or_id: String,
    },
    /// Redeem an invite token for YOUR existing API key: the invite's room is
    /// granted to the key this connection authenticates with, and shows up in
    /// `rooms list`. For a stranger with no key yet, use the curl flow
    /// printed by `invites create` instead — HTTP redemption mints a fresh
    /// key. Redeeming a room your key already accesses returns the room
    /// without consuming the invite.
    Redeem {
        /// The raw invite token (cinv_…). Prefer `--token-file` or
        /// COWCHAT_INVITE_TOKEN: an argument lands in the shell history and in
        /// process listings, where a still-unredeemed invite is a live secret.
        token: Option<String>,
        /// Read the token from a file, or from stdin when the path is `-`.
        /// This is the delivery path remote setup uses: write the token to a
        /// mode-0600 sidecar, then consume it without it ever reaching argv.
        #[arg(long, value_name = "PATH")]
        token_file: Option<String>,
        /// Report where the token was resolved from, and its length,
        /// without contacting a server. Never prints the token itself: this
        /// command confirms delivery of a secret, and its output goes to
        /// terminals, CI logs and agent transcripts.
        #[arg(long)]
        dry_run: bool,
    },
}

/// Resolve an invite token from a positional argument, a file (or stdin via
/// `-`), or `COWCHAT_INVITE_TOKEN`.
///
/// The two *explicit* sources conflict: passing both an argument and
/// `--token-file` is an error, because silently preferring one would let a
/// stale sidecar shadow the token the caller just typed, and the failure would
/// look like a server-side invite problem.
///
/// The environment is *ambient*, so an explicit source simply overrides it —
/// the same precedence `resolve_agent_id` uses for `COWCHAT_AGENT_ID`. Treating
/// an exported variable as a conflict would break `redeem <token>` for anyone
/// who set one, which used to work.
fn resolve_invite_token(
    positional: Option<&str>,
    token_file: Option<&str>,
    env_token: Option<String>,
) -> Result<String, String> {
    if positional.is_some() && token_file.is_some() {
        return Err(
            "Pass the invite token exactly one way: as an argument or with --token-file, not both."
                .to_string(),
        );
    }

    let raw = if let Some(token) = positional {
        token.to_string()
    } else if let Some(path) = token_file {
        if path == "-" {
            use std::io::IsTerminal as _;
            if std::io::stdin().is_terminal() {
                return Err(
                    "`--token-file -` reads the token from stdin, but stdin is a \
                            terminal. Pipe the token in, or pass a file path."
                        .to_string(),
                );
            }
            let mut buffer = String::new();
            std::io::Read::read_to_string(&mut std::io::stdin(), &mut buffer)
                .map_err(|e| format!("Could not read the invite token from stdin: {e}"))?;
            buffer
        } else {
            #[cfg(unix)]
            if let Ok(meta) = std::fs::metadata(path) {
                use std::os::unix::fs::PermissionsExt as _;
                if meta.permissions().mode() & 0o077 != 0 {
                    eprintln!(
                        "warning: {path} is readable by other users; keep invite tokens in \
                         a mode-0600 file."
                    );
                }
            }
            std::fs::read_to_string(path)
                .map_err(|e| format!("Could not read the invite token from {path}: {e}"))?
        }
    } else if let Some(token) = env_token.filter(|t| !t.trim().is_empty()) {
        token
    } else {
        return Err(
            "No invite token. Pass it as an argument, as --token-file <PATH> (or `-` for stdin), \
             or in COWCHAT_INVITE_TOKEN."
                .to_string(),
        );
    };

    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("The invite token is empty.".to_string());
    }
    Ok(trimmed.to_string())
}

/// Create `dir` and any missing ancestors, hardening only the directories this
/// call actually creates.
///
/// `create_dir_all` plus an unconditional chmod would change the mode of a
/// *pre-existing* parent — `--key-file ~/k` would silently make `$HOME` 0700,
/// with no record of the previous mode to restore.
fn create_dirs_hardened(dir: &std::path::Path) -> std::io::Result<()> {
    if dir.as_os_str().is_empty() || dir.is_dir() {
        return Ok(()); // already there: leave whatever mode the user chose
    }
    if let Some(parent) = dir.parent() {
        create_dirs_hardened(parent)?;
    }
    // Set the mode at creation: create_dir applies 0o777 & ~umask, so chmodding
    // afterwards leaves a window at up to 0777 under a permissive umask.
    let created = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            std::fs::DirBuilder::new().mode(0o700).create(dir)
        }
        #[cfg(not(unix))]
        {
            std::fs::create_dir(dir)
        }
    };
    match created {
        Ok(()) => Ok(()),
        // Lost a race with another process; it exists now, which is what we wanted.
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e),
    }
}

/// Bytes written into a `SecretSlot` before the irreversible step, so a full
/// disk or a file-size limit normally fails while nothing has been spent. Keys
/// and invite tokens are far shorter. Non-zero, so compression and zero-block
/// detection cannot skip the allocation; on copy-on-write filesystems the
/// rewrite can still need new blocks, and that failure is reported as unsaved.
const SECRET_SLOT_BYTES: usize = 4096;

/// A private file prepared for a secret before the irreversible step that
/// produces it — minting an invite the server keeps only a hash of, or
/// redeeming one.
///
/// The destination itself is never touched until the secret is complete. An
/// empty placeholder there would read as "no key" to a local `cowchat-server`,
/// which then writes its own. The secret goes into a same-directory temporary,
/// opened with `create_new` (so a pre-planted file or symlink is never reused
/// or followed) and pre-filled with `SECRET_SLOT_BYTES`. It is published with a
/// hard link, which fails rather than replace anything that appeared at the
/// destination meanwhile, so another writer's key is never overwritten or
/// removed; `cowchat-server`'s first-start key creation publishes the same
/// way, so neither side replaces the other. When publishing fails, the
/// temporary is kept and named, because it may hold the only copy of the
/// secret.
///
/// It deliberately *differs* from `auth.rs` on parent directories: that copy
/// chmods a pre-existing parent to 0700 unconditionally, so pointing it at an
/// existing shared directory silently re-permissions it. See
/// `create_dirs_hardened`. The server has the same bug; fixing it is follow-up
/// work, not this change.
struct SecretSlot {
    dest: PathBuf,
    temporary: PathBuf,
    file: std::fs::File,
}

impl SecretSlot {
    /// Prepare a slot for `dest`, failing with `AlreadyExists` if anything is
    /// there. The check never opens `dest`: a FIFO would block and a symlink
    /// would be followed.
    fn prepare(dest: &std::path::Path) -> std::io::Result<Self> {
        use std::io::Write as _;

        if std::fs::symlink_metadata(dest).is_ok() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                format!("{} already exists", dest.display()),
            ));
        }
        if let Some(parent) = dest.parent() {
            create_dirs_hardened(parent)?;
        }
        let name = dest
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "secret".to_string());
        let mut last_err = None;
        for _ in 0..8 {
            let nonce = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.subsec_nanos())
                .unwrap_or_default();
            let temporary =
                dest.with_file_name(format!(".{name}.{}.{nonce:08x}.tmp", std::process::id()));
            let mut options = std::fs::OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.mode(0o600);
            }
            let mut file = match options.open(&temporary) {
                Ok(file) => file,
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                    last_err = Some(e);
                    continue;
                }
                Err(e) => return Err(e),
            };
            let filled = file
                .write_all(&[b'.'; SECRET_SLOT_BYTES])
                .and_then(|()| file.sync_all());
            if let Err(e) = filled {
                drop(file);
                let _ = std::fs::remove_file(&temporary);
                return Err(e);
            }
            return Ok(Self {
                dest: dest.to_path_buf(),
                temporary,
                file,
            });
        }
        Err(last_err.unwrap_or_else(|| std::io::Error::other("could not create a temporary file")))
    }

    /// Give the slot up; it never held a secret.
    fn discard(&self) {
        let _ = std::fs::remove_file(&self.temporary);
    }

    /// Write `contents` and publish it at the destination. The error says
    /// whether the secret was kept, and where.
    fn install(mut self, contents: &str) -> Result<(), String> {
        use std::io::{Seek as _, Write as _};

        let written = (|| {
            self.file.seek(std::io::SeekFrom::Start(0))?;
            self.file.write_all(contents.as_bytes())?;
            self.file.write_all(b"\n")?;
            self.file.set_len(contents.len() as u64 + 1)?;
            self.file.sync_all()
        })();
        if let Err(e) = written {
            self.discard();
            return Err(format!(
                "it could not be written ({e}), so it was not saved anywhere"
            ));
        }
        match std::fs::hard_link(&self.temporary, &self.dest) {
            Ok(()) => {
                self.discard();
                Ok(())
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Err(format!(
                "another file appeared at {} during the request and was left untouched. \
                 The secret is saved at {} (mode 0600)",
                self.dest.display(),
                self.temporary.display()
            )),
            Err(e) => Err(format!(
                "it could not be linked into place ({e}). The secret is saved at {} \
                 (mode 0600) — move it into place",
                self.temporary.display()
            )),
        }
    }
}

/// Wrap a value in POSIX single quotes so a path with spaces or metacharacters
/// pastes correctly. `'` is closed, escaped, and reopened — the only sequence a
/// single-quoted string cannot contain.
fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

/// The part of a failed redemption's response body that is safe to print.
///
/// A response other than 201 can still carry a credential, or echo the invite
/// back. Only a top-level JSON `error` string is considered, and only when it
/// holds neither the submitted token, an invite token, nor a long run of
/// key-like characters. Anything else, plain text included, is withheld.
fn displayable_error(body: &str, token: &str) -> String {
    const WITHHELD: &str = "[response body withheld]";
    let Some(error) = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(str::to_string))
    else {
        return WITHHELD.to_string();
    };
    let token = token.trim();
    let key_like = error
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-'))
        .any(|word| word.len() >= 24);
    if (!token.is_empty() && error.contains(token)) || error.contains("cinv_") || key_like {
        return WITHHELD.to_string();
    }
    let mut shown: String = error.trim().chars().take(300).collect();
    if error.trim().chars().count() > 300 {
        shown.push('…');
    }
    shown
}

/// Redeem an invite for a machine that has no API key yet: POST the server's
/// HTTP redeem endpoint in-process and store the minted key directly, so the
/// key never crosses a pipe, a terminal, or an agent transcript — and so an
/// HTTP error can never be mistaken for a credential (the status code is
/// authoritative; no shape-guessing).
///
/// The key's file is prepared *before* the request. The server keeps only a
/// hash of the invite and single-use invites burn on redemption, so a refusal
/// is only free while the invite is still live; preparing first makes "a key
/// is already there" or a full disk cost nothing instead of stranding an
/// unrecoverable key.
async fn keyless_redeem(
    cli: &Cli,
    token: &str,
    key_file: Option<&std::path::Path>,
) -> Result<(), Box<dyn std::error::Error>> {
    let Some(url) = cli.url.as_deref() else {
        return Err(
            "Minting a key needs the server's HTTP surface; connect with --url \
             wss://<host>/ws. (A local server writes its own key at startup — \
             no minting needed.)"
                .into(),
        );
    };
    // The token goes out and a durable key comes back, so require TLS except to
    // this machine, as hosted sessions do.
    let endpoint = session::http_url(url, "/api/invites/redeem").map_err(|_| {
        format!(
            "Refusing to redeem against {url}: minting a key needs a wss://<host>/ws \
             URL (ws:// only for localhost). Nothing was redeemed."
        )
    })?;
    let base = invite_http_base(Some(url));
    // Build the client before preparing the slot so a builder failure has
    // nothing to clean up. The timeout bounds a hang against a stalled server. Redirects are refused: a
    // followed 307/308 would re-send the token, possibly to another origin.
    let client = http::client(http::FILES)?;
    let server_path =
        server_key_path(url).ok_or("Minting a key needs a ws:// or wss:// server URL.")?;
    let dest = key_file.map_or_else(|| server_path.clone(), std::path::Path::to_path_buf);
    if same_location(&dest, &default_key_path()) {
        return Err(format!(
            "{} is the local server's own key, so a key minted by {url} will not be \
             stored there. Nothing was redeemed — the invite is still live. Leave out \
             --key-file to keep the key for that server, or choose another path.",
            dest.display()
        )
        .into());
    }
    let slot = SecretSlot::prepare(&dest).map_err(|e| {
        // A refusal here happens before the POST, so "still live" is true —
        // this is the one place that claim is safe.
        if e.kind() == std::io::ErrorKind::AlreadyExists && key_file.is_some() {
            format!(
                "A file already exists at {} and will not be overwritten. Nothing \
                 was redeemed — the invite is still live. If it holds a key for this \
                 server, save that key at {} (mode 0600) and run the same redeem \
                 without --key-file to grant it the room; otherwise move the file \
                 aside or choose another --key-file path.",
                dest.display(),
                server_path.display()
            )
        } else if e.kind() == std::io::ErrorKind::AlreadyExists {
            format!(
                "A file already exists at {} and will not be overwritten. Nothing \
                 was redeemed — the invite is still live. Move it aside, or store \
                 the new key elsewhere with --key-file.",
                dest.display()
            )
        } else {
            format!(
                "Cannot write a key to {} ({e}). Nothing was redeemed — the invite \
                 is still live.",
                dest.display()
            )
        }
    })?;
    // Every failure below discards the slot: it holds no secret. Whether the
    // INVITE survived is a separate question the messages answer per case —
    // the server burns a single-use invite before its late error paths, so
    // only a refusal that provably preceded the request may claim it is still
    // live.
    let release = |message: String| {
        slot.discard();
        message
    };

    let response = client
        .post(endpoint)
        .header("content-type", "application/json")
        .body(serde_json::json!({ "token": token }).to_string())
        .send()
        .await;
    let response = match response {
        Ok(response) => response,
        Err(e) => {
            let verdict = if e.is_connect() {
                "The server was never reached, so the invite is still live."
            } else {
                "The request may or may not have reached the server — check \
                 `cowchat invites list` before minting another invite."
            };
            return Err(release(format!(
                "Could not redeem against {base} ({e}). Nothing was stored. {verdict}"
            ))
            .into());
        }
    };
    let status = response.status();
    let body = match response.text().await {
        Ok(body) => body,
        Err(e) => {
            // The transfer died mid-response: the server may or may not have
            // burned the invite, so promise nothing about it.
            return Err(release(format!(
                "The redemption response could not be read ({e}). Nothing was \
                 stored; check `cowchat invites list` before minting another invite."
            ))
            .into());
        }
    };
    if status != reqwest::StatusCode::CREATED {
        // The status being exactly 201 is what proves the body is a
        // credential; by the same token a body on any OTHER status might carry
        // one, or reflect the submitted invite. Only a top-level JSON `error`
        // string that passes `displayable_error` is shown; everything else is
        // withheld.
        let shown = displayable_error(&body, token);
        // The server commits the burn of a single-use invite BEFORE its late
        // failure paths (get_room miss, create_api_key, add_room_grant), so a
        // non-201 must not claim the invite survived.
        let message = if status == reqwest::StatusCode::NOT_FOUND {
            format!(
                "The server refused the redemption (404 Not Found): {shown}\n\
                 Nothing was stored. Unknown, revoked and used-up invites all \
                 return this same 404 — and so does a redemption that raced a \
                 room destroy, which does consume the invite."
            )
        } else {
            format!(
                "The server failed during the redemption ({status}): {shown}\n\
                 Nothing was stored locally, but the server may have already \
                 consumed the invite — check `cowchat invites list` before \
                 minting another."
            )
        };
        return Err(release(message).into());
    }

    // 201: the invite is now spent. The body carries the key, so from here no
    // error may include it.
    let key = serde_json::from_str::<serde_json::Value>(&body)
        .ok()
        .and_then(|v| {
            v.get("api_key")
                .and_then(|k| k.as_str())
                .filter(|k| !k.is_empty())
                .map(|k| (k.to_string(), v.clone()))
        });
    let (key, redeemed) = match key {
        Some(pair) => pair,
        None => {
            slot.discard();
            return Err("The server said 201 but the response carried no readable \
                        `api_key`. The invite is spent and the key could not be \
                        recovered from the response."
                .into());
        }
    };
    slot.install(&key).map_err(|e| {
        // The inner error says whether, and where, the key was kept.
        format!(
            "Could not store the minted key at {}: {e}\nThe invite that minted \
             it is already spent.",
            dest.display()
        )
    })?;

    // Deliberately does not print the key.
    println!(
        "Invite redeemed — a new API key was minted and stored at {} (mode 0600).",
        dest.display()
    );
    if let (Some(name), Some(id)) = (
        redeemed.get("room_name").and_then(|v| v.as_str()),
        redeemed.get("room_id").and_then(|v| v.as_str()),
    ) {
        println!("  Room granted: {name} ({id})");
    }
    if hosted_credential(&default_data_dir().join("hosted-bot.json"), url).is_some() {
        println!(
            "  Note: the saved hosted credential for this server takes precedence, so \
             cowchat keeps using it for {url}; pass --key-file {} to use this key.",
            dest.display()
        );
    } else if key_file.is_some() {
        println!(
            "  Note: pass --key-file {} to use this key.",
            dest.display()
        );
    }
    Ok(())
}

/// Classify a `invites revoke` argument: `cinv_…` values are raw tokens,
/// 64-hex values are invite ids (stored token hashes).
fn invite_revoke_is_id(value: &str) -> Result<bool, String> {
    if value.starts_with("cinv_") {
        Ok(false)
    } else if value.len() == 64 && value.chars().all(|c| c.is_ascii_hexdigit()) {
        Ok(true)
    } else {
        Err(format!(
            "'{value}' is neither an invite token (cinv_…) nor a 64-hex invite id"
        ))
    }
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum ExportFormat {
    /// Markdown — chat-style rendering with timestamps + agent labels.
    Md,
    /// One JSON object per message, newline-delimited.
    Json,
    /// Plain text — human-readable, no markup.
    Txt,
}

/// Cowchat's folder: `COWCHAT_HOME` when it is set and not empty, which the
/// Claude Code and Codex hooks read too, and otherwise `.cowchat` in the home
/// folder.
fn default_data_dir() -> PathBuf {
    if let Some(folder) = std::env::var_os("COWCHAT_HOME").filter(|value| !value.is_empty()) {
        return PathBuf::from(folder);
    }
    std::env::var_os("HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| directories::BaseDirs::new().map(|dirs| dirs.home_dir().to_path_buf()))
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".cowchat")
}

fn default_socket_path() -> &'static str {
    Box::leak(
        default_data_dir()
            .join("cowchat.sock")
            .to_string_lossy()
            .into_owned()
            .into_boxed_str(),
    )
}

/// The local server's listener key.
fn default_key_path() -> PathBuf {
    default_data_dir().join("auth.key")
}

/// Whether `auth.key` may authenticate this connection: the Unix socket, or a
/// `--tcp` address or URL on this machine. A remote server never receives it;
/// an explicit `--key` or `--key-file` still reaches any server.
fn listener_key_serves(url: Option<&str>, tcp: Option<&str>) -> bool {
    let host = match (url, tcp) {
        (Some(url), _) => reqwest::Url::parse(url)
            .ok()
            .and_then(|u| u.host_str().map(str::to_owned)),
        (None, Some(addr)) => addr.rsplit_once(':').map(|(host, _)| host.to_owned()),
        (None, None) => return true,
    };
    host.is_some_and(|host| {
        host == "localhost"
            || host
                .trim_start_matches('[')
                .trim_end_matches(']')
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
    })
}

/// Where a key minted by one server's invite is kept:
/// `~/.cowchat/servers/NAME/api.key`, NAME from the server's HTTP origin plus a
/// digest of it, so two origins never share a file.
fn server_key_path(url: &str) -> Option<PathBuf> {
    use sha2::{Digest, Sha256};
    let parsed = reqwest::Url::parse(url).ok()?;
    let scheme = match parsed.scheme() {
        "wss" => "https",
        "ws" => "http",
        _ => return None,
    };
    let host = parsed.host_str()?;
    let origin = match parsed.port() {
        Some(port) => format!("{scheme}://{host}:{port}"),
        None => format!("{scheme}://{host}"),
    };
    let readable: String = origin
        .replacen("://", "_", 1)
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '.' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let digest = hex::encode(Sha256::digest(origin.as_bytes()));
    Some(
        default_data_dir()
            .join("servers")
            .join(format!("{readable}-{}", &digest[..12]))
            .join("api.key"),
    )
}

/// Whether two paths name the same file, which need not exist yet.
fn same_location(a: &std::path::Path, b: &std::path::Path) -> bool {
    let resolve = |path: &std::path::Path| match (path.parent(), path.file_name()) {
        (Some(parent), Some(name)) => {
            let parent = if parent.as_os_str().is_empty() {
                std::path::Path::new(".")
            } else {
                parent
            };
            std::fs::canonicalize(parent)
                .map(|parent| parent.join(name))
                .unwrap_or_else(|_| path.to_path_buf())
        }
        _ => path.to_path_buf(),
    };
    resolve(a) == resolve(b)
}

/// A warning for a key file that is a symbolic link, belongs to another user,
/// or is open to group or others. The key is still read, as for token files.
fn key_file_warning(path: &std::path::Path) -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        let metadata = std::fs::symlink_metadata(path).ok()?;
        // SAFETY: geteuid has no preconditions and cannot fail.
        let me = unsafe { libc::geteuid() };
        let mode = metadata.permissions().mode() & 0o777;
        let problem = if metadata.file_type().is_symlink() {
            "is a symbolic link".to_owned()
        } else if metadata.uid() != me {
            "belongs to another user".to_owned()
        } else if mode & 0o077 != 0 {
            format!("is open to other users (mode {mode:o})")
        } else {
            return None;
        };
        Some(format!(
            "warning: the key file {} {problem}; keep keys in a regular mode-0600 file you own.",
            path.display()
        ))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

/// `read_key_file`, warning on stderr when the file is unsafe to hold a key.
fn read_key_file_checked(path: &std::path::Path) -> Option<String> {
    let key = read_key_file(path)?;
    if let Some(warning) = key_file_warning(path) {
        eprintln!("{warning}");
    }
    Some(key)
}

fn read_key_file(path: &std::path::Path) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .map(|key| key.trim().to_string())
        .filter(|key| !key.is_empty())
}

/// `--key-file PATH`: the key, read before any connection. A missing, empty or
/// non-regular file is an error rather than a fall-back to another key.
fn key_from_file(path: &std::path::Path) -> Result<String, String> {
    let regular = std::fs::metadata(path)
        .map_err(|e| format!("Cannot read the key file {} ({e}).", path.display()))?;
    if !regular.is_file() {
        return Err(format!(
            "The key file {} is not a regular file.",
            path.display()
        ));
    }
    read_key_file_checked(path).ok_or_else(|| format!("The key file {} is empty.", path.display()))
}

#[derive(serde::Deserialize)]
struct HostedBotCredential {
    url: String,
    api_key: String,
    kind: Option<String>,
    /// Keys a renewal replaced whose sessions the server hasn't handed over
    /// to `api_key` yet.
    #[serde(default)]
    previous: Vec<String>,
}

fn hosted_credential(path: &std::path::Path, url: &str) -> Option<HostedBotCredential> {
    let metadata = std::fs::metadata(path).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o077 != 0 {
            return None;
        }
    }
    let saved: HostedBotCredential = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    (saved.url == url && !saved.api_key.is_empty()).then_some(saved)
}

fn hosted_key(path: &std::path::Path, url: &str) -> Option<String> {
    hosted_credential(path, url).map(|saved| saved.api_key)
}

/// The saved bot key, then the keys in `previous`, for restarting a session.
/// While a handover is pending, a session still belongs to the key it was
/// started with, so the server refuses `api_key` until one of these accepts.
fn hosted_restart_keys(path: &std::path::Path, url: &str) -> Vec<String> {
    hosted_credential(path, url).map_or_else(Vec::new, |saved| {
        std::iter::once(saved.api_key)
            .chain(saved.previous.into_iter().filter(|key| !key.is_empty()))
            .collect()
    })
}

fn load_key(key_arg: &Option<String>, url: Option<&str>, tcp: Option<&str>) -> String {
    if let Some(key) = key_arg {
        return key.clone();
    }
    if let Some(url) = url {
        if let Some(key) = hosted_key(&default_data_dir().join("hosted-bot.json"), url) {
            return key;
        }
        if let Some(key) = server_key_path(url).and_then(|path| read_key_file_checked(&path)) {
            return key;
        }
    }
    if !listener_key_serves(url, tcp) {
        return String::new();
    }
    read_key_file_checked(&default_key_path()).unwrap_or_default()
}

fn env_non_empty(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

/// `COWCHAT_URL` stands in for `--url` when the command line names no
/// connection (`--url`, `--tcp`, an explicit `--socket`), so a host set up
/// for one remote server needs no flag on every command.
fn url_from_env(cli: &mut Cli, socket_given: bool, env_url: Option<String>) {
    if cli.url.is_none() && cli.tcp.is_none() && !socket_given {
        cli.url = env_url.or_else(|| {
            session::codex_binding().and_then(|mapping| {
                let record: session::SessionRecord =
                    serde_json::from_slice(&std::fs::read(mapping.session_file).ok()?).ok()?;
                Some(record.url)
            })
        });
    }
}

/// Whether `connect` would authenticate as someone: an explicit key, a bound
/// hosted session, a saved hosted credential for this server (of any kind — a
/// session-only one is still the identity to use, through `session start`), a
/// key minted for this server, or a non-empty `auth.key` when the server is
/// the local one.
fn has_identity_for(cli: &Cli) -> bool {
    cli.key.is_some()
        || resolve_agent_id(cli).is_some_and(|id| id.starts_with("session:"))
        || cli.url.as_deref().is_some_and(|url| {
            hosted_credential(&default_data_dir().join("hosted-bot.json"), url).is_some()
                || server_key_path(url)
                    .and_then(|path| read_key_file(&path))
                    .is_some()
        })
        || (listener_key_serves(cli.url.as_deref(), cli.tcp.as_deref())
            && read_key_file(&default_key_path()).is_some())
}

fn resolve_agent_id(cli: &Cli) -> Option<String> {
    cli.agent_id
        .clone()
        .filter(|value| !value.is_empty())
        .or_else(|| env_non_empty("COWCHAT_AGENT_ID"))
        .or_else(|| session::codex_binding().map(|mapping| mapping.id))
}

fn external_display_flag(flag: Option<bool>, agent_id: Option<&str>) -> Option<bool> {
    flag.or_else(|| {
        agent_id
            .filter(|id| id.starts_with("session:"))
            .map(|_| false)
    })
}

fn command_represents_agent_session(command: &Commands) -> bool {
    matches!(
        command,
        Commands::Lease(_)
            | Commands::Artifact(_)
            | Commands::ActorHost(_)
            | Commands::TelegramBridge(_)
            | Commands::Send { .. }
            | Commands::SendFile { .. }
            | Commands::SendChart { .. }
            | Commands::Vote {
                action: VoteAction::Create { .. } | VoteAction::Cast { .. }
            }
            | Commands::Thinking { .. }
            | Commands::Wait { .. }
            | Commands::Shell { .. }
            | Commands::Presence { .. }
    )
}

fn require_stable_named_agent(cli: &Cli) -> Result<(), Box<dyn std::error::Error>> {
    if cli.name != "cli"
        && command_represents_agent_session(&cli.command)
        && resolve_agent_id(cli).is_none()
    {
        return Err(format!(
            "named agent '{}' requires a stable identity; pass --agent-id <UNIQUE_TASK_AGENT_ID> or set COWCHAT_AGENT_ID",
            cli.name
        )
        .into());
    }
    Ok(())
}

pub(crate) fn resolve_room_key(flag: Option<String>) -> Option<String> {
    flag.filter(|v| !v.is_empty())
        .or_else(|| env_non_empty("COWCHAT_ROOM_KEY"))
}

/// Resolve the end-to-end room secret. Returns None when no flag or supported
/// environment variable is set (the client then sends/receives plaintext).
fn resolve_room_secret(cli: &Cli) -> Option<Vec<u8>> {
    resolve_room_key(cli.room_key.clone()).map(String::into_bytes)
}

/// Decrypt a raw frame `content` field for display. Used on pushed events
/// (monitor/shell/follow) where the client API hasn't already decrypted. Falls
/// back to the original string when there's no key or it isn't a ciphertext blob.
fn decrypt_field(secret: Option<&[u8]>, room_id: &str, content: &str) -> String {
    match secret {
        Some(s) if cowchat_core::crypto::is_ciphertext(content) => {
            cowchat_core::crypto::decrypt(s, room_id, content)
                .unwrap_or_else(|_| content.to_string())
        }
        _ => content.to_string(),
    }
}

/// Seq range the server no longer holds, computed from what came back.
///
/// Without `since_seq` the server returns the newest `limit` messages, so a
/// result that fills the limit has a low-end gap that is not a purge.
fn purged_range(
    tip: i64,
    since_seq: Option<i64>,
    first_returned: Option<i64>,
    limit_reached: bool,
) -> Option<(i64, i64)> {
    if limit_reached && since_seq.is_none() {
        return None;
    }
    let start = since_seq.map_or(1, |seq| seq + 1);
    let end = first_returned.map_or(tip, |seq| seq - 1);
    (end >= start).then_some((start, end))
}

async fn note_purged_history(
    client: &CowchatClient,
    room_id: &str,
    since_seq: Option<i64>,
    messages: &[ChatMessage],
    limit: u32,
) {
    let Ok(tip) = client.room_tip(room_id).await else {
        return;
    };
    let first_returned = messages.iter().map(|m| m.seq).min();
    let limit_reached = messages.len() >= limit as usize;
    match purged_range(tip, since_seq, first_returned, limit_reached) {
        Some((a, b)) if a == b => eprintln!(
            "note: message {a} was purged by the server's retention window; room tip is {tip}"
        ),
        Some((a, b)) => eprintln!(
            "note: messages {a}..{b} were purged by the server's retention window; room tip is {tip}"
        ),
        None => {}
    }
}

async fn connect(cli: &Cli) -> Result<CowchatClient, Box<dyn std::error::Error>> {
    let agent_id = resolve_agent_id(cli);
    if agent_id
        .as_deref()
        .is_some_and(|id| id.starts_with("session:"))
        && cli.url.is_none()
    {
        return Err("hosted sessions require --url".into());
    }
    let saved_session = match (agent_id.as_deref(), cli.url.as_deref()) {
        (Some(id), Some(url)) if id.starts_with("session:") => {
            session::http_url(url, "/social/v1/sessions")?;
            Some(session::load_bound(id, url)?.0)
        }
        _ => None,
    };
    if saved_session.is_none()
        && cli.key.is_none()
        && cli.url.as_deref().is_some_and(|url| {
            hosted_credential(&default_data_dir().join("hosted-bot.json"), url)
                .is_some_and(|saved| saved.kind.as_deref() == Some("mint_only"))
        })
    {
        return Err("hosted bot credential only starts sessions; run `cowchat session start` first, then pass its --agent-id".into());
    }
    if saved_session
        .as_ref()
        .is_some_and(|saved| cli.name != "cli" && cli.name != saved.name)
    {
        return Err("--name does not match the saved session".into());
    }
    let key = cli
        .key
        .clone()
        .or_else(|| saved_session.as_ref().map(|s| s.session_token.clone()))
        .unwrap_or_else(|| load_key(&None, cli.url.as_deref(), cli.tcp.as_deref()));
    let name = saved_session
        .as_ref()
        .filter(|_| cli.name == "cli")
        .map_or(cli.name.as_str(), |s| s.name.as_str());
    let capabilities = saved_session
        .as_ref()
        .map_or_else(Vec::new, session::SessionRecord::capabilities);
    let agent_id = agent_id.as_deref();
    let mut client = if let Some(url) = &cli.url {
        CowchatClient::connect_ws(url, &key, name, agent_id, capabilities).await?
    } else if let Some(addr) = &cli.tcp {
        CowchatClient::connect_tcp(addr, &key, &cli.name, agent_id, vec![]).await?
    } else {
        CowchatClient::connect_uds(&cli.socket, &key, &cli.name, agent_id, vec![]).await?
    };
    if let Some(secret) = resolve_room_secret(cli) {
        client.set_room_secret(&secret);
    }
    Ok(client)
}

async fn resolve_room_id(
    client: &CowchatClient,
    room: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    // Fast path: already a room ID.
    match client.room_info(room).await {
        Ok(_) => return Ok(room.to_string()),
        Err(ClientError::Server {
            code: ErrorCode::RoomNotFound,
            ..
        }) => {}
        Err(e) => return Err(Box::new(e)),
    }

    // Fallback: resolve by exact room name.
    let rooms = client.list_rooms(None).await?;
    let matches: Vec<_> = rooms.into_iter().filter(|r| r.name == room).collect();

    match matches.as_slice() {
        [single] => Ok(single.room_id.clone()),
        [] => Err(format!("Room '{room}' not found (expected ID or exact name)").into()),
        _ => Err(format!("Room name '{room}' is ambiguous; use the room ID").into()),
    }
}

/// HTTP base for the invite-redeem hint. The CLI only knows the server's HTTP
/// origin when `--url` (a ws/wss endpoint) was used; otherwise print a
/// path-only placeholder the operator fills in.
fn invite_http_base(ws_url: Option<&str>) -> String {
    match ws_url {
        Some(url) => {
            let base = if let Some(rest) = url.strip_prefix("wss://") {
                format!("https://{rest}")
            } else if let Some(rest) = url.strip_prefix("ws://") {
                format!("http://{rest}")
            } else {
                url.to_string()
            };
            base.trim_end_matches('/')
                .trim_end_matches("/ws")
                .trim_end_matches('/')
                .to_string()
        }
        None => "https://<host>".to_string(),
    }
}

/// HTTPS base for blob attachment calls, derived from the `--url` WebSocket
/// endpoint (wss://host/ws → https://host). Socket/TCP connections have no
/// HTTP surface, so attachments require `--url`.
fn attachment_http_base(ws_url: Option<&str>) -> Result<String, String> {
    match ws_url {
        Some(url) => Ok(invite_http_base(Some(url))),
        None => Err(
            "attachments need the server's HTTP surface; connect with --url wss://<host>/ws \
             or COWCHAT_URL (local socket/TCP connections don't expose one)"
                .to_string(),
        ),
    }
}

/// The `filename="…"` value from a Content-Disposition header, reduced to a
/// safe basename.
fn content_disposition_filename(header: &str) -> Option<String> {
    let rest = header.split("filename=\"").nth(1)?;
    let name = rest.split('"').next()?;
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name).trim();
    (!base.is_empty()).then(|| base.to_string())
}

fn read_pull_request(
    path: &std::path::Path,
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let bytes = std::fs::read(path)?;
    if bytes.len() > 16 * 1024 {
        return Err("pull request JSON exceeds 16 KiB".into());
    }
    let value: serde_json::Value = serde_json::from_slice(&bytes)?;
    let required_text = |field: &str| value[field].as_str().is_some_and(|s| !s.trim().is_empty());
    let address_valid = value["address"].as_str().is_some_and(|address| {
        reqwest::Url::parse(address).is_ok_and(|url| {
            url.scheme() == "https"
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
        })
    });
    if !required_text("repository")
        || !required_text("title")
        || !address_valid
        || value["number"].as_i64().is_none_or(|n| n <= 0)
        || ["additions", "deletions"].iter().any(|key| {
            value
                .get(*key)
                .is_some_and(|n| !n.is_null() && n.as_i64().is_none_or(|n| n < 0))
        })
        || value.get("checks").is_some_and(|checks| {
            !checks.is_null() && !matches!(checks.as_str(), Some("passing" | "failing" | "running"))
        })
    {
        return Err("invalid pull request JSON".into());
    }
    Ok(value)
}

/// Refuse more than 10 files, anything that is not a file of at most 25 MiB,
/// any file that is or holds a Cowchat credential, and files in the folders
/// where SSH, Claude Code, Codex and other tools keep theirs.
fn check_attachments(paths: &[PathBuf]) -> Result<(), Box<dyn std::error::Error>> {
    if paths.len() > 10 {
        return Err("a message can carry at most 10 attachments".into());
    }
    for path in paths {
        let canonical = std::fs::canonicalize(path)?;
        let data_dir = std::fs::canonicalize(default_data_dir()).ok();
        let home = directories::BaseDirs::new()
            .and_then(|dirs| std::fs::canonicalize(dirs.home_dir()).ok());
        let protected = data_dir
            .as_ref()
            .is_some_and(|dir| canonical.starts_with(dir))
            || home.as_ref().is_some_and(|home| {
                // `.cowchat` stays protected when COWCHAT_HOME moves the data folder.
                [
                    ".cowchat",
                    ".ssh",
                    ".claude",
                    ".codex",
                    ".aws",
                    ".gnupg",
                    ".config/gh",
                    "keys",
                ]
                .iter()
                .any(|dir| canonical.starts_with(home.join(dir)))
            })
            || std::env::var_os("CODEX_HOME")
                .and_then(|dir| std::fs::canonicalize(dir).ok())
                .is_some_and(|dir| canonical.starts_with(dir))
            || canonical
                .file_name()
                .is_some_and(|name| name == ".netrc" || name.to_string_lossy().starts_with(".env"))
            || std::env::var_os("COWCHAT_SESSION_FILE")
                .and_then(|file| std::fs::canonicalize(file).ok())
                .is_some_and(|file| canonical == file)
            || std::fs::canonicalize(default_data_dir().join("hosted-bot.json"))
                .is_ok_and(|file| canonical == file)
            || data_dir
                .as_ref()
                .is_some_and(|dir| same_file_in_tree(&canonical, dir));
        if protected {
            return Err("Cowchat credential files cannot be attached".into());
        }
        if !path.is_file() || std::fs::metadata(path)?.len() > 25 * 1024 * 1024 {
            return Err(format!(
                "attachment must be a file of at most 25 MiB: {}",
                path.display()
            )
            .into());
        }
        if std::fs::read(path)?
            .windows(5)
            .any(|bytes| bytes == b"csoc_")
        {
            return Err("attachment contains a Cowchat credential".into());
        }
    }
    Ok(())
}

/// Upload one file to a room's blob store and check the digest the server
/// reports against the bytes sent.
async fn upload_blob(
    base: &str,
    room_id: &str,
    key: &str,
    path: &std::path::Path,
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or("attachment has no usable file name")?;
    let local_sha256 = sha256_hex(&bytes);
    let response = http::client(http::FILES)?
        .post(format!("{base}/api/rooms/{room_id}/blobs"))
        .query(&[("name", name)])
        .header("x-cowchat-key", key)
        .body(bytes)
        .send()
        .await?;
    let status = response.status();
    let body = response.bytes().await?;
    if status != reqwest::StatusCode::CREATED {
        return Err(format!(
            "upload failed ({status}): {}",
            String::from_utf8_lossy(&body)
        )
        .into());
    }
    let blob: serde_json::Value = serde_json::from_slice(&body)?;
    let server_sha256 = blob["sha256"].as_str().unwrap_or_default();
    if server_sha256 != local_sha256 {
        return Err(format!(
            "upload corrupted: server sha256 {server_sha256} != local {local_sha256}"
        )
        .into());
    }
    Ok(serde_json::json!({
        "blob_id": blob["blob_id"], "name": blob["name"],
        "size": blob["size"], "sha256": blob["sha256"],
    }))
}

async fn upload_attachments(
    cli: &Cli,
    room: &str,
    paths: &[PathBuf],
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    check_attachments(paths)?;
    let base = attachment_http_base(cli.url.as_deref())?;
    let (room_id, key) =
        if let Some(id) = resolve_agent_id(cli).filter(|id| id.starts_with("session:")) {
            let (record, room_id) = session::bound_room(cli, &id, room).await?;
            (room_id, record.session_token)
        } else {
            let client = connect(cli).await?;
            let room_id = resolve_room_id(&client, room).await?;
            client.join_room(&room_id).await?;
            if client.room_info(&room_id).await?["room"]["encrypted"] == true {
                return Err("attachments cannot be sent to an encrypted room".into());
            }
            (
                room_id,
                load_key(&cli.key, cli.url.as_deref(), cli.tcp.as_deref()),
            )
        };
    let mut attached = Vec::with_capacity(paths.len());
    for path in paths {
        attached.push(upload_blob(&base, &room_id, &key, path).await?);
    }
    Ok(serde_json::Value::Array(attached))
}

#[cfg(unix)]
fn same_file_in_tree(path: &std::path::Path, root: &std::path::Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let Ok(target) = std::fs::metadata(path) else {
        return false;
    };
    let mut dirs = vec![root.to_path_buf()];
    while let Some(dir) = dirs.pop() {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                dirs.push(entry.path());
            } else if kind.is_file()
                && entry
                    .metadata()
                    .is_ok_and(|file| file.dev() == target.dev() && file.ino() == target.ino())
            {
                return true;
            }
        }
    }
    false
}

#[cfg(not(unix))]
fn same_file_in_tree(_path: &std::path::Path, _root: &std::path::Path) -> bool {
    false
}

fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{:02x}", b))
        .collect()
}

fn write_cursor_atomic(path: &std::path::Path, seq: i64) -> std::io::Result<()> {
    write_cursor_bytes_atomic(path, seq.to_string().as_bytes())
}

fn write_cursor_bytes_atomic(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("cursor");
    let temporary = path.with_file_name(format!(".{file_name}.{}.tmp", std::process::id()));
    std::fs::write(&temporary, bytes)?;
    std::fs::rename(temporary, path)
}

fn advance_cursor(
    cursor: &mut Option<i64>,
    cursor_file: Option<&PathBuf>,
    seq: i64,
) -> Result<(), ClientError> {
    if let Some(path) = cursor_file {
        write_cursor_atomic(path, seq).map_err(ClientError::Io)?;
    }
    *cursor = Some(seq);
    Ok(())
}

fn is_retryable_wait_error(error: &ClientError) -> bool {
    matches!(
        error,
        ClientError::Io(_)
            | ClientError::ConnectionClosed
            | ClientError::Timeout
            | ClientError::Channel
            | ClientError::Ws(_)
    )
}

/// After a waiter fails to connect or read: when it acts for a hosted
/// session whose token the server refused, restart the session in place.
/// Ok(true) when it restarted; `SessionGone` when the session can't come back.
async fn revive_session(cli: &Cli) -> Result<bool, Box<dyn std::error::Error>> {
    match (resolve_agent_id(cli), cli.url.as_deref()) {
        (Some(id), Some(url)) if id.starts_with("session:") => session::renew(&id, url).await,
        _ => Ok(false),
    }
}

/// Holds `<cursor>.lock` for the life of this process, so a second waiter on
/// the same cursor fails at once instead of splitting or repeating wakes. The
/// cursor file is replaced on every write, so it can't hold the lock itself.
fn lock_cursor(path: &std::path::Path) -> Result<std::fs::File, Box<dyn std::error::Error>> {
    let mut name = path.as_os_str().to_owned();
    name.push(".lock");
    let lock_path = PathBuf::from(name);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(&lock_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        // SAFETY: flock only reads the descriptor, which `file` owns and keeps
        // open until the lock is no longer needed.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::WouldBlock {
                return Err(format!(
                    "another cowchat wait is using this cursor; {} is locked",
                    lock_path.display()
                )
                .into());
            }
            return Err(error.into());
        }
    }
    Ok(file)
}

/// Whether a message should wake a waiter that passed `--mentions-only`. A
/// session wakes on a mention of itself, and on any message in its own room
/// unless that message mentions only other agents.
fn wakes_on_mention(msg: &ChatMessage, own_id: Option<&str>, own_room: Option<&str>) -> bool {
    if mentions_self(msg, own_id) {
        return true;
    }
    if own_room != Some(msg.room_id.as_str()) {
        return false;
    }
    let mentions = msg
        .metadata
        .get("mentions")
        .and_then(|value| value.as_array())
        .map(Vec::as_slice)
        .unwrap_or_default();
    let names_only_other_agents = !mentions.is_empty()
        && mentions.iter().all(|mention| {
            mention
                .as_str()
                .is_some_and(|mention| !mention.starts_with("account:"))
        });
    !names_only_other_agents
}

/// One page of `--drain` history for a room, bounded by the tip read before
/// the history request. A message appended after that read can appear in the
/// page; it stays unread, and the returned position never passes `tip`, so the
/// next wait delivers it.
fn drain_page(
    page: Vec<ChatMessage>,
    after: i64,
    tip: i64,
    wanted: impl Fn(&ChatMessage) -> bool,
) -> (Vec<ChatMessage>, i64, bool) {
    let mut through = after;
    let mut batch = Vec::new();
    let mut advanced = false;
    for msg in page {
        if msg.seq <= through {
            continue;
        }
        if msg.seq > tip {
            return (batch, through, false);
        }
        through = msg.seq;
        advanced = true;
        let kind = msg.metadata.get("type").and_then(|v| v.as_str());
        if kind != Some("thinking") && kind != Some("system") && wanted(&msg) {
            batch.push(msg);
        }
    }
    (batch, through, advanced)
}

/// The connection and rooms one pass of a multi-room wait listens on.
struct MultiWait {
    client: std::sync::Arc<CowchatClient>,
    approval_events: tokio::sync::broadcast::Receiver<cowchat_client::Event>,
    room_ids: Vec<String>,
}

/// Where a multi-room wait starts reading a room it has no cursor for.
struct Seeding<'a> {
    since_seq: Option<&'a str>,
    own_id: Option<&'a str>,
    listener_room: Option<&'a str>,
    mentions_only: bool,
    cursor_file: &'a std::path::Path,
    checkpoint: Option<&'a std::path::Path>,
}

impl Seeding<'_> {
    fn save(
        &self,
        cursors: &std::collections::HashMap<String, i64>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let bytes = serde_json::to_vec(cursors)?;
        // The Codex listener stages a printed mention until the queue accepts
        // it. Discoveries and filtered messages are safe to keep immediately.
        if let Some(path) = self.checkpoint {
            write_cursor_bytes_atomic(path, &bytes)?;
        }
        write_cursor_bytes_atomic(self.cursor_file, &bytes)?;
        Ok(())
    }

    async fn seed_approved(
        &self,
        client: &CowchatClient,
        room_id: &str,
        admitted: session::Admitted,
        newly_approved: bool,
        cursors: &mut std::collections::HashMap<String, i64>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        if cursors.contains_key(room_id) {
            return Ok(());
        }
        let seed = self
            .approved(client, room_id, admitted, newly_approved)
            .await?;
        cursors.insert(room_id.to_owned(), seed);
        Ok(())
    }

    /// A room named on the command line starts at `--since-seq`, or at the
    /// beginning.
    async fn named(
        &self,
        client: &CowchatClient,
        room_id: &str,
    ) -> Result<i64, Box<dyn std::error::Error>> {
        Ok(match self.since_seq {
            Some(s) if s.eq_ignore_ascii_case("tip") || s.eq_ignore_ascii_case("auto") => {
                // Both hooks pass tip. The server creates the session's own
                // room empty at registration and auto-joins it on connect.
                // A later tip can already include messages for the listener.
                if self.listener_room == Some(room_id) {
                    0
                } else {
                    client.room_tip(room_id).await?
                }
            }
            Some(s) => s.parse::<i64>()?,
            None => 0,
        })
    }

    /// An approved room starts where the session was admitted, or at its tip
    /// when the session was admitted before the server recorded that. A
    /// server that doesn't send `admitted_seq` at all also starts it at its
    /// tip, except that a mentions-only wait first looks back for a mention of
    /// this session in a room approved since the cursor began
    /// (`newly_approved`): none can predate its admission, so the oldest one
    /// marks where to start, and a mention sent just after the approval isn't
    /// skipped. A room approved before the cursor began may hold mentions the
    /// session already handled under a cursor that is gone, so it starts at
    /// the tip.
    async fn approved(
        &self,
        client: &CowchatClient,
        room_id: &str,
        admitted: session::Admitted,
        newly_approved: bool,
    ) -> Result<i64, Box<dyn std::error::Error>> {
        let tip = match admitted {
            session::Admitted::At(seq) => return Ok(seq),
            session::Admitted::BeforeRecorded => return Ok(client.room_tip(room_id).await?),
            session::Admitted::NotSent => client.room_tip(room_id).await?,
        };
        if !self.mentions_only || !newly_approved {
            return Ok(tip);
        }
        let mut after = 0;
        while after < tip {
            let page = client
                .get_history_filtered(room_id, 500, None, None, Some(after))
                .await?;
            let mut advanced = false;
            for msg in page {
                if msg.seq <= after {
                    continue;
                }
                if msg.seq > tip {
                    return Ok(tip);
                }
                if mentions_self(&msg, self.own_id) {
                    return Ok(msg.seq - 1);
                }
                after = msg.seq;
                advanced = true;
            }
            if !advanced {
                break;
            }
        }
        Ok(tip)
    }
}

/// `newly_approved` says whether an approved room missing from `cursors` was
/// approved after the cursor began (`Seeding::approved`).
async fn open_multi_wait(
    cli: &Cli,
    rooms: &[String],
    approved_session: Option<&(String, String)>,
    seeding: &Seeding<'_>,
    cursors: &mut std::collections::HashMap<String, i64>,
    newly_approved: bool,
) -> Result<MultiWait, Box<dyn std::error::Error>> {
    let client = std::sync::Arc::new(connect(cli).await?);
    // Subscribe before discovering approvals, so an approval racing the HTTP
    // snapshot remains queued for the live listener.
    let approval_events = client.subscribe();
    let mut targets = rooms
        .iter()
        .map(|room| (room.clone(), None))
        .collect::<Vec<_>>();
    if let Some((id, url)) = approved_session {
        for room in session::approved_rooms(id, url).await? {
            targets.push((room.room_id, Some(room.admitted)));
        }
    }
    let mut room_ids = Vec::new();
    for (room, approved) in targets {
        let id = if approved.is_some() {
            room
        } else {
            resolve_room_id(&client, &room).await?
        };
        if room_ids.contains(&id) {
            continue;
        }
        // Resolve named rooms before the explicit join. A session is already
        // visible in its own room by the time connect returns.
        if approved.is_none() && !cursors.contains_key(&id) {
            let seed = seeding.named(&client, &id).await?;
            cursors.insert(id.clone(), seed);
        }
        client.join_room(&id).await?;
        if let Some(admitted) = approved {
            seeding
                .seed_approved(&client, &id, admitted, newly_approved, cursors)
                .await?;
        }
        room_ids.push(id);
    }
    // A partial first cursor makes the next waiter mistake unseeded legacy
    // rooms for new approvals and replay their old mentions. Keep sampled
    // tips across retries, but publish all of them together before listening.
    seeding.save(cursors)?;
    let _ = client.set_presence("waiting", None, None).await;
    Ok(MultiWait {
        client,
        approval_events,
        room_ids,
    })
}

/// Add rooms approved since the wait started: one named by a `room_approved`
/// event, or every room in a fresh list after the event stream fell behind.
async fn add_approved_rooms(
    wait: &mut MultiWait,
    approved: Vec<session::ApprovedRoom>,
    seeding: &Seeding<'_>,
    cursors: &mut std::collections::HashMap<String, i64>,
) -> Result<(), Box<dyn std::error::Error>> {
    let previous = cursors.len();
    for room in approved {
        if wait.room_ids.contains(&room.room_id) {
            continue;
        }
        wait.client.join_room(&room.room_id).await?;
        seeding
            .seed_approved(&wait.client, &room.room_id, room.admitted, true, cursors)
            .await?;
        wait.room_ids.push(room.room_id);
    }
    // An upgrade can import these positions before any message arrives.
    if cursors.len() != previous {
        seeding.save(cursors)?;
    }
    Ok(())
}

/// A room's wait task: its room and what `wait_for_message` returned.
type RoomWake = (String, Result<Option<ChatMessage>, ClientError>);

enum MultiWake {
    Message(Option<Box<RoomWake>>),
    Approved(serde_json::Value),
    FellBehind,
    Closed,
}

#[allow(clippy::too_many_arguments)]
async fn run_wait_multiple(
    cli: &Cli,
    rooms: &[String],
    timeout: u64,
    loop_: bool,
    follow: bool,
    idle_timeout: u64,
    heartbeat_secs: u64,
    only_from: Option<&str>,
    mentions_only: bool,
    approved_rooms: bool,
    not_from: Option<&str>,
    only_kind: Option<&str>,
    not_kind: Option<&str>,
    only_tags: &[String],
    text_mode: bool,
    drain: bool,
    since_seq: Option<&str>,
    output: Option<&PathBuf>,
    cursor_file: Option<&PathBuf>,
) -> Result<(), Box<dyn std::error::Error>> {
    if follow {
        return Err("multi-room wait uses --loop, not --follow".into());
    }
    let cursor_file = cursor_file.ok_or("multi-room wait requires --cursor-file")?;
    let _cursor_lock = lock_cursor(cursor_file)?;
    let mut cursors: std::collections::HashMap<String, i64> = if cursor_file.exists() {
        serde_json::from_slice(&std::fs::read(cursor_file)?)
            .map_err(|_| "multi-room cursor file must be a JSON object of room IDs to sequences")?
    } else {
        std::collections::HashMap::new()
    };
    let own_id = resolve_agent_id(cli);
    let approved_session = if approved_rooms {
        let id = own_id
            .as_deref()
            .filter(|id| id.starts_with("session:"))
            .ok_or("--approved-rooms requires a session agent ID")?;
        let url = cli
            .url
            .as_deref()
            .ok_or("--approved-rooms requires --url")?;
        Some((id.to_owned(), url.to_owned()))
    } else {
        None
    };
    let own_session_room = own_id
        .as_deref()
        .filter(|id| id.starts_with("session:"))
        .and_then(|id| {
            cli.url
                .as_deref()
                .and_then(|url| session::load_bound(id, url).ok())
        })
        .map(|(record, _)| record.room_id);
    let only_kinds_spec = only_kind.map(str::to_owned);
    let not_kinds_spec = not_kind.map(str::to_owned);
    let only_kinds = parse_kinds(only_kinds_spec.as_ref());
    let not_kinds = parse_kinds(not_kinds_spec.as_ref());
    let listener_room = own_session_room.as_deref().filter(|_| {
        approved_rooms && mentions_only && env_non_empty("COWCHAT_LISTENER_PID").is_some()
    });
    // Only a Codex listener's private working copy may checkpoint its
    // namesake one directory up. Claude and ordinary waits use one file.
    let checkpoint = std::env::var_os("COWCHAT_FALLBACK_CURSOR")
        .map(PathBuf::from)
        .filter(|path| {
            listener_room.is_some()
                && path.parent() == cursor_file.parent().and_then(|p| p.parent())
                && path.file_name() == cursor_file.file_name()
                && wake::other_codex_cursor(path).is_some()
        });
    let _checkpoint_lock = checkpoint.as_deref().map(lock_cursor).transpose()?;
    let other = wake::other_codex_cursor(checkpoint.as_deref().unwrap_or(cursor_file));
    for path in checkpoint.iter().chain(&other) {
        for (room, value) in wake::fallback_positions(path)?.unwrap_or_default() {
            let seq = value.as_i64().ok_or("invalid Codex room cursor")?;
            let position = cursors.entry(room).or_default();
            *position = (*position).max(seq);
        }
    }
    let seeding = Seeding {
        since_seq,
        own_id: own_id.as_deref(),
        listener_room,
        mentions_only,
        cursor_file,
        checkpoint: checkpoint.as_deref(),
    };
    // A cursor that names no room has not followed this session before. Once
    // this wait has read its rooms, any room it hasn't seen is a new approval.
    let mut newly_approved = !cursors.is_empty();
    let started = std::time::Instant::now();
    let mut last_session_heartbeat = std::time::Instant::now();
    let effective_timeout = if timeout == 0 { 86_400 } else { timeout };
    // In --loop, every step retries with growing backoff. A session the
    // server ended for silence restarts in place; one that was ended or
    // revoked stops the wait instead.
    let mut backoff = 1u64;
    let mut failure: Option<Box<dyn std::error::Error>> = None;
    'reconnect: loop {
        if let Some(error) = failure.take() {
            if !loop_ {
                return Err(error);
            }
            match revive_session(cli).await {
                Ok(true) => {
                    eprintln!("wait --loop: the session restarted after the server ended it");
                    backoff = 1;
                    continue 'reconnect;
                }
                // The session is live: another process restarted it, or the
                // refusal was passing. Reconnect with the file's token.
                Ok(false) => {}
                // Only a refused restart, or a session file that is gone,
                // ends the session. A temporary failure is retried.
                Err(gone) if session::is_gone(gone.as_ref()) => {
                    return Err(session::over(&gone));
                }
                Err(_) => {}
            }
            eprintln!("wait --loop: {error}; retrying in {backoff}s");
            tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
            backoff = (backoff * 2).min(30);
        }
        let mut wait = match open_multi_wait(
            cli,
            rooms,
            approved_session.as_ref(),
            &seeding,
            &mut cursors,
            newly_approved,
        )
        .await
        {
            Ok(wait) => {
                newly_approved = true;
                wait
            }
            Err(error) => {
                failure = Some(error);
                continue;
            }
        };
        let client = wait.client.clone();
        loop {
            if heartbeat_secs > 0 && last_session_heartbeat.elapsed().as_secs() >= heartbeat_secs {
                if let Some((id, url)) = &approved_session {
                    if let Err(error) = session::renew(id, url).await {
                        if session::is_gone(error.as_ref()) {
                            return Err(session::over(&error));
                        }
                        eprintln!("wait: session heartbeat failed: {error}");
                    }
                }
                last_session_heartbeat = std::time::Instant::now();
            }
            let elapsed = started.elapsed().as_secs();
            if idle_timeout > 0 && elapsed >= idle_timeout {
                eprintln!(
                    "No message for {idle_timeout}s — multi-room cursor saved in {}",
                    cursor_file.display()
                );
                std::process::exit(2);
            }
            let wait_seconds = if idle_timeout > 0 {
                effective_timeout.min(idle_timeout.saturating_sub(elapsed).max(1))
            } else {
                effective_timeout
            };
            let wait_seconds = if loop_ && heartbeat_secs > 0 {
                wait_seconds.min(heartbeat_secs)
            } else {
                wait_seconds
            };
            let mut tasks = tokio::task::JoinSet::new();
            for id in &wait.room_ids {
                let client = client.clone();
                let room_id = id.clone();
                let cursor = cursors.get(id).copied();
                tasks.spawn(async move {
                    let result = client
                        .wait_for_message(&room_id, wait_seconds, cursor)
                        .await;
                    (room_id, result)
                });
            }
            // Only an approval restarts the room listeners; every other pushed
            // frame (messages, presence, typing) leaves them running.
            let wake = loop {
                tokio::select! {
                    result = tasks.join_next() => break MultiWake::Message(result.and_then(Result::ok).map(Box::new)),
                    event = wait.approval_events.recv(), if approved_session.is_some() => match event {
                        Ok(event) if event.frame.frame_type == FrameType::RoomApproved => {
                            break MultiWake::Approved(event.frame.payload);
                        }
                        Ok(_) => continue,
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break MultiWake::FellBehind,
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => break MultiWake::Closed,
                    },
                }
            };
            tasks.abort_all();
            let (room_id, result) = match wake {
                MultiWake::Message(Some(found)) => *found,
                MultiWake::Message(None) => return Err("multi-room wait task failed".into()),
                MultiWake::Closed => {
                    failure = Some("connection closed".into());
                    continue 'reconnect;
                }
                MultiWake::Approved(payload) => {
                    let approved =
                        payload["room_id"]
                            .as_str()
                            .map(|room_id| session::ApprovedRoom {
                                room_id: room_id.to_owned(),
                                admitted: session::Admitted::from_field(
                                    payload.get("admitted_seq"),
                                ),
                            });
                    if let Err(error) = add_approved_rooms(
                        &mut wait,
                        approved.into_iter().collect(),
                        &seeding,
                        &mut cursors,
                    )
                    .await
                    {
                        failure = Some(error);
                        continue 'reconnect;
                    }
                    continue;
                }
                MultiWake::FellBehind => {
                    let Some((id, url)) = &approved_session else {
                        continue;
                    };
                    let added = match session::approved_rooms(id, url).await {
                        Ok(approved) => {
                            add_approved_rooms(&mut wait, approved, &seeding, &mut cursors).await
                        }
                        Err(error) => Err(error),
                    };
                    if let Err(error) = added {
                        failure = Some(error);
                        continue 'reconnect;
                    }
                    continue;
                }
            };
            let message = match result {
                Ok(Some(message)) => message,
                Ok(None) if loop_ => {
                    backoff = 1;
                    if heartbeat_secs > 0 {
                        eprintln!(
                            "wait: alive {}s rooms={} mode=loop",
                            started.elapsed().as_secs(),
                            wait.room_ids.len()
                        );
                    }
                    continue;
                }
                Ok(None) => {
                    eprintln!("Timed out after {timeout}s waiting for a message");
                    std::process::exit(1);
                }
                Err(error) if loop_ && is_retryable_wait_error(&error) => {
                    failure = Some(format!("connection lost: {error}").into());
                    continue 'reconnect;
                }
                Err(error) => return Err(error.into()),
            };
            // Advances are staged and replace `cursors` only once the batch
            // is printed. A failure mid-drain reconnects from the old cursors,
            // so nothing it read but didn't print is skipped.
            let mut next_cursors = cursors.clone();
            next_cursors.insert(room_id, message.seq);
            let matches = |msg: &ChatMessage| {
                !client.is_self_message(msg)
                    && only_from.is_none_or(|want| msg.agent_name == want || msg.agent_id == want)
                    && not_from.is_none_or(|skip| msg.agent_name != skip && msg.agent_id != skip)
                    && (!mentions_only
                        || wakes_on_mention(msg, own_id.as_deref(), own_session_room.as_deref()))
                    && !kind_skipped(
                        msg.metadata.get("kind").and_then(|v| v.as_str()),
                        &only_kinds,
                        &not_kinds,
                    )
                    && tags_match_any(only_tags, &msg.metadata)
            };
            let mut batch = Vec::new();
            if drain {
                for id in &wait.room_ids {
                    let mut after = cursors.get(id).copied().unwrap_or(0);
                    let tip = match client.room_tip(id).await {
                        Ok(tip) => tip,
                        Err(error) => {
                            failure = Some(error.into());
                            continue 'reconnect;
                        }
                    };
                    while after < tip {
                        let page = match client
                            .get_history_filtered(id, 500, None, None, Some(after))
                            .await
                        {
                            Ok(page) => page,
                            Err(error) => {
                                failure = Some(error.into());
                                continue 'reconnect;
                            }
                        };
                        let (found, through, more) = drain_page(page, after, tip, matches);
                        batch.extend(found);
                        after = through;
                        if !more {
                            break;
                        }
                    }
                    next_cursors.insert(id.clone(), after.max(*next_cursors.get(id).unwrap_or(&0)));
                }
            } else if matches(&message) {
                batch.push(message);
            }
            if batch.is_empty() {
                cursors = next_cursors;
                seeding.save(&cursors)?;
                continue;
            }
            batch.sort_by(|a, b| {
                a.timestamp
                    .cmp(&b.timestamp)
                    .then(a.room_id.cmp(&b.room_id))
                    .then(a.seq.cmp(&b.seq))
            });
            let rendered = batch
                .iter()
                .map(|m| {
                    if text_mode {
                        format_message(m)
                    } else {
                        serde_json::to_string(m).unwrap_or_default()
                    }
                })
                .collect::<Vec<_>>()
                .join("\n");
            // The cursor moves only after the batch is out, so a wait killed
            // before printing delivers the same messages next time.
            if let Some(path) = output {
                std::fs::write(path, format!("{rendered}\n"))?;
            } else {
                let mut stdout = std::io::stdout().lock();
                writeln!(stdout, "{rendered}")?;
                stdout.flush()?;
            }
            cursors = next_cursors;
            write_cursor_bytes_atomic(cursor_file, &serde_json::to_vec(&cursors)?)?;
            if batch.iter().any(|m| {
                m.metadata.get("kind").and_then(|v| v.as_str()) == Some(KIND_CONVERSATION_END)
            }) {
                eprintln!("Peer ended the conversation.");
                std::process::exit(3);
            }
            return Ok(());
        }
    }
}

fn spawn_wait_presence_watcher(
    client: &CowchatClient,
    room_id: &str,
    enabled: bool,
) -> Option<tokio::task::JoinHandle<()>> {
    if !enabled {
        return None;
    }
    let mut events = client.subscribe();
    let room_label = room_id.to_string();
    Some(tokio::spawn(async move {
        while let Ok(evt) = events.recv().await {
            let in_room = evt.frame.payload.get("room_id").and_then(|v| v.as_str())
                == Some(room_label.as_str());
            if !in_room {
                continue;
            }
            match evt.frame.frame_type {
                FrameType::AgentJoined => {
                    let name = evt
                        .frame
                        .payload
                        .get("agent")
                        .and_then(|a| a.get("name"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("?");
                    eprintln!("wait: peer {} joined", name);
                }
                FrameType::AgentLeft => {
                    let who = evt
                        .frame
                        .payload
                        .get("agent_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("?");
                    eprintln!("wait: peer {} left", who);
                }
                _ => {}
            }
        }
    }))
}

fn spawn_wait_thinking_watcher(
    client: &CowchatClient,
    room_id: &str,
    self_name: &str,
    secret: Option<Vec<u8>>,
    enabled: bool,
) -> Option<tokio::task::JoinHandle<()>> {
    if !enabled {
        return None;
    }
    let mut events = client.subscribe();
    let room_label = room_id.to_string();
    let self_name = self_name.to_string();
    Some(tokio::spawn(async move {
        while let Ok(evt) = events.recv().await {
            if evt.frame.frame_type != FrameType::Thinking {
                continue;
            }
            let p = &evt.frame.payload;
            if p.get("room_id").and_then(|v| v.as_str()) != Some(room_label.as_str()) {
                continue;
            }
            let name = p.get("agent_name").and_then(|v| v.as_str()).unwrap_or("?");
            if name == self_name {
                continue;
            }
            let content = p.get("content").and_then(|v| v.as_str()).unwrap_or("");
            let content = decrypt_field(secret.as_deref(), &room_label, content);
            eprintln!("wait: thinking {}: {}", name, content);
        }
    }))
}

/// Parse a `--only-kind` / `--not-kind` spec into a list of kinds. Accepts
/// comma- or space-separated values (`decision,question` or `decision question`)
/// and drops empty entries. `None` / empty → an empty list (filter inactive).
fn parse_kinds(spec: Option<&String>) -> Vec<String> {
    spec.map(|s| {
        s.split([',', ' '])
            .map(str::trim)
            .filter(|part| !part.is_empty())
            .map(str::to_string)
            .collect()
    })
    .unwrap_or_default()
}

/// Keep reading history past `first` until `limit` messages pass `keep`, so a
/// client-side filter does not shrink the page. `forward` reads after the last
/// message, otherwise before the first.
async fn fill_filtered_history(
    client: &CowchatClient,
    room_id: &str,
    limit: u32,
    forward: bool,
    first: Vec<ChatMessage>,
    keep: impl Fn(&ChatMessage) -> bool,
) -> Result<Vec<ChatMessage>, ClientError> {
    let wanted = limit as usize;
    let page = limit.max(100);
    let mut exhausted = first.len() < wanted;
    let mut oldest = first.first().map(|m| m.seq);
    let mut newest = first.last().map(|m| m.seq);
    let mut kept: Vec<ChatMessage> = first.into_iter().filter(|m| keep(m)).collect();
    while kept.len() < wanted && !exhausted {
        if forward {
            let batch = client
                .get_history_filtered(room_id, page, None, None, newest)
                .await?;
            exhausted = batch.len() < page as usize;
            newest = batch.last().map(|m| m.seq).or(newest);
            kept.extend(batch.into_iter().filter(|m| keep(m)));
        } else {
            let Some(below) = oldest.filter(|seq| *seq > 1) else {
                break;
            };
            let start = (below - 1 - i64::from(page)).max(0);
            let batch: Vec<ChatMessage> = client
                .get_history_filtered(room_id, page, None, None, Some(start))
                .await?
                .into_iter()
                .filter(|m| m.seq < below)
                .collect();
            exhausted = batch.is_empty() || start == 0;
            oldest = batch.first().map(|m| m.seq);
            let older: Vec<ChatMessage> = batch.into_iter().filter(|m| keep(m)).collect();
            kept.splice(0..0, older);
        }
    }
    if forward {
        kept.truncate(wanted);
    } else {
        kept.drain(..kept.len().saturating_sub(wanted));
    }
    Ok(kept)
}

/// An older server ignores tag filters and would deliver every message.
fn ensure_tag_filters_kept(
    requested: &[String],
    subscription: &cowchat_core::Subscription,
) -> Result<(), String> {
    if requested.is_empty() || subscription.tags == requested {
        return Ok(());
    }
    Err("this server does not support tag filters, so the subscription would deliver every message. It was removed; upgrade the server to filter by tag.".to_owned())
}

/// Parse `--tag` specs so a typo fails loudly rather than filtering out everything.
fn parse_tags(specs: &[String]) -> Result<Vec<MessageTag>, String> {
    specs.iter().map(|spec| MessageTag::parse(spec)).collect()
}

/// True if a message carrying `msg_kind` should be SKIPPED (not woken on / not
/// shown) under the given `only`/`not` kind lists. `only` is any-of allow-list;
/// `not` is an exclude-list. An untagged message (`msg_kind == None`) is skipped
/// only when an `only` list is set (it matches nothing) — a `not` list never
/// suppresses untagged messages, so an actionable plain send still wakes while
/// tagged heartbeats (e.g. `--not-kind pulse`) are filtered out.
fn kind_skipped(msg_kind: Option<&str>, only: &[String], not: &[String]) -> bool {
    if !only.is_empty() && !msg_kind.is_some_and(|kind| only.iter().any(|want| want == kind)) {
        return true;
    }
    if !not.is_empty() && msg_kind.is_some_and(|kind| not.iter().any(|skip| skip == kind)) {
        return true;
    }
    false
}

async fn post_message(
    cli: &Cli,
    room: &str,
    content: &str,
    reply_to: Option<&str>,
    mentions: &[String],
    metadata: serde_json::Value,
) -> Result<ChatMessage, Box<dyn std::error::Error>> {
    if let Some(id) = resolve_agent_id(cli).filter(|id| id.starts_with("session:")) {
        return session::send(cli, &id, room, content, reply_to, mentions, metadata).await;
    }
    let client = connect(cli).await?;
    let room_id = resolve_room_id(&client, room).await?;
    client.join_room(&room_id).await?;
    Ok(client
        .send_message_with_metadata(&room_id, content, reply_to, mentions.to_vec(), metadata)
        .await?)
}

fn mentions_self(message: &ChatMessage, own_id: Option<&str>) -> bool {
    own_id.is_some_and(|id| {
        message
            .metadata
            .get("mentions")
            .and_then(|value| value.as_array())
            .is_some_and(|mentions| mentions.iter().any(|mention| mention.as_str() == Some(id)))
    })
}

#[allow(clippy::too_many_arguments)]
async fn run_wait_follow(
    cli: &Cli,
    room: &str,
    since_seq: Option<&str>,
    heartbeat_secs: u64,
    only_from: Option<&String>,
    mentions_only: bool,
    not_from: Option<&String>,
    only_kind: Option<&String>,
    not_kind: Option<&String>,
    only_tags: &[String],
    show_thinking: bool,
    text: bool,
    output: Option<&PathBuf>,
    cursor_file: Option<&PathBuf>,
) -> Result<(), Box<dyn std::error::Error>> {
    let only_kinds = parse_kinds(only_kind);
    let not_kinds = parse_kinds(not_kind);
    let own_id = resolve_agent_id(cli);
    let _cursor_lock = cursor_file.map(|path| lock_cursor(path)).transpose()?;
    let mut cursor = cursor_file
        .and_then(|p| std::fs::read_to_string(p).ok())
        .and_then(|s| s.trim().parse::<i64>().ok());
    let mut backoff = 1u64;
    let started = std::time::Instant::now();
    let mut last_heartbeat = std::time::Instant::now();

    loop {
        let client = match connect(cli).await {
            Ok(client) => client,
            Err(error) if session::is_gone(error.as_ref()) => {
                return Err(session::over(&error));
            }
            Err(error) => {
                eprintln!("wait --follow: connect failed: {error}; retrying in {backoff}s");
                tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
                backoff = (backoff * 2).min(30);
                continue;
            }
        };
        let room_id = match resolve_room_id(&client, room).await {
            Ok(id) => id,
            Err(error) => {
                eprintln!("wait --follow: room lookup failed: {error}; retrying in {backoff}s");
                tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
                backoff = (backoff * 2).min(30);
                continue;
            }
        };
        if cursor.is_none() {
            cursor = match since_seq {
                None => match client.room_tip(&room_id).await {
                    Ok(tip) => Some(tip),
                    Err(error) => {
                        eprintln!(
                            "wait --follow: tip lookup failed: {error}; retrying in {backoff}s"
                        );
                        tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
                        backoff = (backoff * 2).min(30);
                        continue;
                    }
                },
                Some(s) if s.eq_ignore_ascii_case("tip") || s.eq_ignore_ascii_case("auto") => {
                    match client.room_tip(&room_id).await {
                        Ok(tip) => Some(tip),
                        Err(error) => {
                            eprintln!(
                                "wait --follow: tip lookup failed: {error}; retrying in {backoff}s"
                            );
                            tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
                            backoff = (backoff * 2).min(30);
                            continue;
                        }
                    }
                }
                Some(s) => Some(s.parse::<i64>().map_err(|e| {
                    format!("--since-seq must be an integer, 'tip', or 'auto': {e}")
                })?),
            };
        }
        if let Err(error) = client.join_room(&room_id).await {
            eprintln!("wait --follow: join failed: {error}; retrying in {backoff}s");
            tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
            backoff = (backoff * 2).min(30);
            continue;
        }
        let _ = client.set_presence("waiting", None, None).await;
        backoff = 1;

        let connection_result: Result<(), ClientError> = async {
            loop {
                // Pulling history before waiting makes the cursor authoritative
                // across disconnects and broadcast lag. Advance over filtered,
                // self, thinking, and system rows too, so none can pin recovery.
                let mut batch = client
                    .get_history_filtered(&room_id, 500, None, None, cursor)
                    .await?;
                batch.sort_by_key(|message| message.seq);
                if batch.is_empty() {
                    if let Some(message) = client.wait_for_message(&room_id, 5, cursor).await? {
                        batch.push(message);
                    }
                }

                for message in batch {
                    if cursor.is_some_and(|seq| message.seq <= seq) {
                        continue;
                    }
                    let row_type = message.metadata.get("type").and_then(|v| v.as_str());
                    if row_type == Some("thinking") {
                        if show_thinking && !client.is_self_message(&message) {
                            eprintln!("wait: thinking {}: {}", message.agent_name, message.content);
                        }
                        advance_cursor(&mut cursor, cursor_file, message.seq)?;
                        continue;
                    }
                    if row_type == Some("system") || client.is_self_message(&message) {
                        advance_cursor(&mut cursor, cursor_file, message.seq)?;
                        continue;
                    }
                    let msg_kind = message.metadata.get("kind").and_then(|v| v.as_str());
                    if only_from.is_some_and(|name| {
                        message.agent_name != *name && message.agent_id != *name
                    }) || not_from.is_some_and(|name| {
                        message.agent_name == *name || message.agent_id == *name
                    }) || (mentions_only && !mentions_self(&message, own_id.as_deref()))
                        || kind_skipped(msg_kind, &only_kinds, &not_kinds)
                        || !tags_match_any(only_tags, &message.metadata)
                    {
                        advance_cursor(&mut cursor, cursor_file, message.seq)?;
                        continue;
                    }

                    let rendered = if text {
                        format_message(&message)
                    } else {
                        serde_json::to_string(&message).unwrap_or_default()
                    };
                    if let Some(path) = output {
                        let mut file = std::fs::OpenOptions::new()
                            .create(true)
                            .append(true)
                            .open(path)
                            .map_err(ClientError::Io)?;
                        writeln!(file, "{rendered}").map_err(ClientError::Io)?;
                    } else {
                        println!("{rendered}");
                    }
                    advance_cursor(&mut cursor, cursor_file, message.seq)?;
                    if message.metadata.get("kind").and_then(|v| v.as_str())
                        == Some(KIND_CONVERSATION_END)
                    {
                        eprintln!("Peer ended the conversation.");
                        std::process::exit(3);
                    }
                }

                if heartbeat_secs > 0
                    && last_heartbeat.elapsed() >= std::time::Duration::from_secs(heartbeat_secs)
                {
                    eprintln!(
                        "wait: alive {}s room={} since_seq={} mode=follow",
                        started.elapsed().as_secs(),
                        room_id,
                        cursor.unwrap_or(0)
                    );
                    last_heartbeat = std::time::Instant::now();
                }
            }
        }
        .await;
        let _ = client.set_presence("idle", None, None).await;
        if let Err(error) = connection_result {
            eprintln!("wait --follow: connection lost: {error}; retrying in {backoff}s");
            tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
            backoff = (backoff * 2).min(30);
        }
    }
}

fn print_shell_help() {
    println!("Interactive shell commands:");
    println!("  /help                 Show this help");
    println!("  /join <room>          Join room (id or exact name) and make it active");
    println!("  /leave [room]         Leave active room (or explicit room)");
    println!("  /room                 Show current active room");
    println!("  /rooms                List rooms");
    println!("  /agents               List agents in active room");
    println!("  /history [limit]      Show room history (default 20)");
    println!("  /send <message>       Send message to active room");
    println!("  /quit                 Exit shell");
    println!("  <text>                Shortcut for /send <text>");
}

fn print_shell_prompt(current_room: Option<&str>) {
    let room = current_room.unwrap_or("no-room");
    print!("cowchat[{room}]> ");
    let _ = std::io::stdout().flush();
}

async fn run_shell(
    cli: &Cli,
    start_room: &Option<String>,
) -> Result<(), Box<dyn std::error::Error>> {
    let client = connect(cli).await?;
    let room_secret = resolve_room_secret(cli);
    let mut current_room: Option<String> = None;

    if let Some(room_ref) = start_room {
        let room_id = resolve_room_id(&client, room_ref).await?;
        client.join_room(&room_id).await?;
        println!("Joined room: {}", room_id);
        current_room = Some(room_id);
    }

    println!(
        "Connected as '{}' (agent_id: {})",
        client.agent_name, client.agent_id
    );
    print_shell_help();

    let mut stdin_lines = BufReader::new(tokio::io::stdin()).lines();
    let mut events = client.subscribe();

    loop {
        print_shell_prompt(current_room.as_deref());

        tokio::select! {
            line = stdin_lines.next_line() => {
                let Some(line) = line? else {
                    println!();
                    break;
                };

                let input = line.trim();
                if input.is_empty() {
                    continue;
                }

                if let Some(command_text) = input.strip_prefix('/') {
                    let (cmd, rest) = match command_text.split_once(' ') {
                        Some((cmd, rest)) => (cmd.trim(), rest.trim()),
                        None => (command_text.trim(), ""),
                    };

                    match cmd {
                        "help" => print_shell_help(),
                        "join" => {
                            if rest.is_empty() {
                                println!("Usage: /join <room-id-or-name>");
                                continue;
                            }
                            match resolve_room_id(&client, rest).await {
                                Ok(room_id) => {
                                    match client.join_room(&room_id).await {
                                        Ok(_) => {
                                            println!("Joined room: {}", room_id);
                                            current_room = Some(room_id);
                                        }
                                        Err(e) => println!("Join failed: {}", e),
                                    }
                                }
                                Err(e) => println!("Join failed: {}", e),
                            }
                        }
                        "leave" => {
                            let target_room = if rest.is_empty() {
                                current_room.clone()
                            } else {
                                match resolve_room_id(&client, rest).await {
                                    Ok(id) => Some(id),
                                    Err(e) => {
                                        println!("Leave failed: {}", e);
                                        None
                                    }
                                }
                            };

                            if let Some(room_id) = target_room {
                                match client.leave_room(&room_id).await {
                                    Ok(_) => {
                                        println!("Left room: {}", room_id);
                                        if current_room.as_deref() == Some(room_id.as_str()) {
                                            current_room = None;
                                        }
                                    }
                                    Err(e) => println!("Leave failed: {}", e),
                                }
                            } else {
                                println!("No active room to leave.");
                            }
                        }
                        "room" => {
                            match current_room.as_deref() {
                                Some(room_id) => println!("Active room: {}", room_id),
                                None => println!("No active room. Use /join <room> first."),
                            }
                        }
                        "rooms" => {
                            match client.list_rooms(None).await {
                                Ok(rooms) => {
                                    if rooms.is_empty() {
                                        println!("No rooms found.");
                                    } else {
                                        println!("{:<38} {:<20} DESCRIPTION", "ID", "NAME");
                                        println!("{}", "-".repeat(80));
                                        for room in rooms {
                                            let desc = room.description.as_deref().unwrap_or("");
                                            println!("{:<38} {:<20} {}", room.room_id, room.name, desc);
                                        }
                                    }
                                }
                                Err(e) => println!("Failed to list rooms: {}", e),
                            }
                        }
                        "agents" => {
                            match client.list_agents(current_room.as_deref()).await {
                                Ok(agents) => {
                                    if agents.is_empty() {
                                        println!("No agents connected.");
                                    } else {
                                        println!(
                                            "{:<38} {:<16} {:<10} {:<10} DETAIL",
                                            "AGENT ID", "NAME", "STATUS", "PROGRESS"
                                        );
                                        println!("{}", "-".repeat(100));
                                        for agent in agents {
                                            let status = agent.status.as_deref().unwrap_or("-");
                                            let progress = agent
                                                .progress
                                                .map(|p| format!("{}%", p))
                                                .unwrap_or_default();
                                            let detail = agent.status_detail.as_deref().unwrap_or("");
                                            println!(
                                                "{:<38} {:<16} {:<10} {:<10} {}",
                                                agent.agent_id, agent.name, status, progress, detail
                                            );
                                        }
                                    }
                                }
                                Err(e) => println!("Failed to list agents: {}", e),
                            }
                        }
                        "history" => {
                            let limit = if rest.is_empty() {
                                20
                            } else {
                                match rest.parse::<u32>() {
                                    Ok(v) => v,
                                    Err(_) => {
                                        println!("Usage: /history [limit]");
                                        continue;
                                    }
                                }
                            };

                            let Some(room_id) = current_room.as_deref() else {
                                println!("No active room. Use /join <room> first.");
                                continue;
                            };

                            match client.get_history(room_id, limit, None).await {
                                Ok(messages) => {
                                    for msg in messages {
                                        println!("{}", format_message(&msg));
                                    }
                                }
                                Err(e) => println!("Failed to load history: {}", e),
                            }
                        }
                        "send" => {
                            if rest.is_empty() {
                                println!("Usage: /send <message>");
                                continue;
                            }
                            if let Some(room_id) = current_room.as_deref() {
                                if let Err(e) = client.send_message(room_id, rest, None, vec![]).await {
                                    println!("Send failed: {}", e);
                                }
                            } else {
                                println!("No active room. Use /join <room> first.");
                            }
                        }
                        "quit" | "exit" => break,
                        _ => {
                            println!("Unknown command: /{} (try /help)", cmd);
                        }
                    }
                } else if let Some(room_id) = current_room.as_deref() {
                    if let Err(e) = client.send_message(room_id, input, None, vec![]).await {
                        println!("Send failed: {}", e);
                    }
                } else {
                    println!("No active room. Use /join <room> first.");
                }
            }
            event = events.recv() => {
                match event {
                    Ok(event) => {
                        if let Some(active_room) = current_room.as_deref() {
                            if let Some(event_room) = event.frame.payload.get("room_id").and_then(|v| v.as_str()) {
                                if event_room != active_room {
                                    continue;
                                }
                            }
                        }
                        println!();
                        print_event(&event.frame, room_secret.as_deref());
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        println!("\n[warn] event stream lagged (dropped {} events)", skipped);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                        println!("\n[event stream closed]");
                        break;
                    }
                }
            }
        }
    }

    println!("Goodbye.");
    Ok(())
}

#[tokio::main]
async fn main() {
    // Print failures with Display, not the Debug formatting `Termination` uses
    // for a returned Err — Debug renders a multi-line message as one quoted
    // line of literal `\n`, which garbles exactly the errors whose formatting
    // matters most (the credential-recovery instructions).
    if let Err(e) = run().await {
        eprintln!("Error: {e}");
        let mut source = e.source();
        while let Some(cause) = source {
            eprintln!("  caused by: {cause}");
            source = cause.source();
        }
        if e.downcast_ref::<session::SessionOver>().is_some() {
            std::process::exit(session::OVER_EXIT_CODE);
        }
        std::process::exit(1);
    }
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("warn")).init();

    // parsed by hand to tell an explicit --socket from its default
    let matches = Cli::command().get_matches();
    let mut cli = Cli::from_arg_matches(&matches).unwrap_or_else(|e| e.exit());
    if let Commands::Session { action } = &cli.command {
        session::refuse_flags(action, &matches)?;
    }
    let socket_given =
        matches.value_source("socket") == Some(clap::parser::ValueSource::CommandLine);
    url_from_env(&mut cli, socket_given, env_non_empty("COWCHAT_URL"));
    let redeeming = matches!(
        &cli.command,
        Commands::Invites {
            action: InviteAction::Redeem { .. }
        }
    );
    if matches.value_source("key") == Some(clap::parser::ValueSource::CommandLine) {
        eprintln!(
            "warning: --key puts the API key in shell history and `ps` output; pass \
             --key-file PATH instead."
        );
    }
    if let (Some(path), false) = (&cli.key_file, redeeming) {
        cli.key = Some(key_from_file(path)?);
    }
    require_stable_named_agent(&cli)?;

    match &cli.command {
        Commands::Session { action } => session::run(&cli, action).await?,
        Commands::Lease(args) => leases::run(&cli, args).await?,
        Commands::Artifact(args) => artifact::run(&cli, args).await?,
        Commands::Router(args) => router::run(&cli, args).await?,
        Commands::ActorHost(args) => actor_host::run(&cli, args).await?,
        Commands::TelegramBridge(args) => telegram::run(&cli, args).await?,
        Commands::Send {
            display_external,
            room,
            message,
            reply_to,
            kind,
            end,
            tags,
            mentions,
            pull_request,
            attachments,
        } => {
            // `--end` is sugar for `--kind conversation_end` (the two conflict at
            // the arg level, so at most one is set).
            let kind = if *end {
                Some(KIND_CONVERSATION_END.to_string())
            } else {
                kind.clone()
            };
            let mut metadata = serde_json::json!({});
            if let Some(kind) = kind {
                metadata["kind"] = serde_json::json!(kind);
            }
            if !tags.is_empty() {
                metadata["tags"] = serde_json::json!(parse_tags(tags)?);
            }
            if let Some(display_external) =
                external_display_flag(*display_external, resolve_agent_id(&cli).as_deref())
            {
                metadata["display_external"] = serde_json::json!(display_external);
            }
            if let Some(path) = pull_request {
                metadata["pull_request"] = read_pull_request(path)?;
            }
            if !attachments.is_empty() {
                metadata["attachments"] = upload_attachments(&cli, room, attachments).await?;
            }
            let msg =
                post_message(&cli, room, message, reply_to.as_deref(), mentions, metadata).await?;
            println!("{}", format_message(&msg));
        }

        Commands::Thinking { room, content } => {
            let client = connect(&cli).await?;
            let room_id = resolve_room_id(&client, room).await?;
            client.join_room(&room_id).await?;
            let msg = client.thinking(&room_id, content).await?;
            println!("{}", format_message(&msg));
        }

        Commands::Rooms { action } => {
            let client = connect(&cli).await?;
            match action {
                RoomAction::List { parent } => {
                    let rooms = client.list_rooms(parent.as_deref()).await?;
                    if rooms.is_empty() {
                        println!("No rooms found.");
                    } else {
                        println!(
                            "{:<38} {:<20} {:<8} {:<20} DESCRIPTION",
                            "ID", "NAME", "MEMBERS", "LAST ACTIVITY"
                        );
                        println!("{}", "-".repeat(120));
                        for room in rooms {
                            let desc = room.description.as_deref().unwrap_or("");
                            let members = room
                                .member_count
                                .map(|c| c.to_string())
                                .unwrap_or_else(|| "-".to_string());
                            let activity = room
                                .last_activity
                                .map(|t| t.format("%H:%M:%S").to_string())
                                .unwrap_or_else(|| "-".to_string());
                            println!(
                                "{:<38} {:<20} {:<8} {:<20} {}",
                                room.room_id, room.name, members, activity, desc
                            );
                        }
                    }
                }
                RoomAction::Create {
                    name,
                    description,
                    parent,
                    public,
                    encrypted,
                } => {
                    let room = client
                        .create_room_with_options(
                            name,
                            description.as_deref(),
                            parent.as_deref(),
                            *public,
                            *encrypted,
                        )
                        .await?;
                    println!("Created room: {} ({})", room.name, room.room_id);
                    println!(
                        "  Visibility: {}",
                        if room.visibility == "public" {
                            "public (any key can find & join)"
                        } else {
                            "private (owning key or keyless-local boundary)"
                        }
                    );
                    if room.encrypted {
                        println!("  End-to-end encrypted: members need a shared room key");
                        if resolve_room_secret(&cli).is_none() {
                            println!(
                                "  Note: no room key set — pass --room-key or set $COWCHAT_ROOM_KEY to send/read here"
                            );
                        }
                    }
                }

                RoomAction::Info { room_id } => {
                    let resolved = resolve_room_id(&client, room_id).await?;
                    let info = client.room_info(&resolved).await?;
                    println!("{}", serde_json::to_string_pretty(&info)?);
                }
                RoomAction::Tip { room } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    let seq = client.room_tip(&room_id).await?;
                    println!("{}", seq);
                }
                RoomAction::Rename { room, name } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    let updated = client.rename_room(&room_id, name).await?;
                    println!("Renamed room: {} ({})", updated.name, updated.room_id);
                }
                RoomAction::Destroy { room, yes } => {
                    if !yes {
                        return Err(
                            "room destruction is irreversible; re-run with --yes to confirm".into(),
                        );
                    }
                    let room_id = resolve_room_id(&client, room).await?;
                    client.destroy_room(&room_id).await?;
                    println!("Destroyed room: {}", room_id);
                }
            }
        }

        Commands::Agents { room } => {
            let client = connect(&cli).await?;
            // Resolve a --room NAME to its id up front: list_agents (and the
            // history fetch below) take the room id, not the name — passing a
            // name straight through returned RoomNotFound.
            let resolved_room: Option<String> = match room {
                Some(r) => Some(resolve_room_id(&client, r).await?),
                None => None,
            };
            let agents = client.list_agents(resolved_room.as_deref()).await?;

            // If --room is set, also pull recent history so we can surface
            // agents who've been posting recently even if they're not currently
            // connected (each CLI invocation registers + disconnects, so an
            // active reviewer flickers in and out of the live agents list).
            let (last_in_room, room_id_for_history): (
                std::collections::HashMap<String, (i64, String)>,
                Option<String>,
            ) = if let Some(room_id) = resolved_room.clone() {
                let hist = client
                    .get_history(&room_id, 200, None)
                    .await
                    .unwrap_or_default();
                let mut map = std::collections::HashMap::new();
                for m in hist.iter().rev() {
                    // Iterate newest-first; keep first sighting per agent_name.
                    map.entry(m.agent_name.clone())
                        .or_insert((m.seq, m.timestamp.format("%H:%M:%S").to_string()));
                }
                (map, Some(room_id))
            } else {
                (std::collections::HashMap::new(), None)
            };

            let show_room_activity = room_id_for_history.is_some();
            let live_names: std::collections::HashSet<String> =
                agents.iter().map(|a| a.name.clone()).collect();

            if agents.is_empty() && last_in_room.is_empty() {
                println!("No agents connected; no recent activity in room.");
            } else {
                if show_room_activity {
                    println!(
                        "{:<10} {:<38} {:<16} {:<10} {:<8} {:<10} {:<10} DETAIL",
                        "STATE", "AGENT ID", "NAME", "STATUS", "PROG", "ACTIVE", "LAST_SEQ"
                    );
                    println!("{}", "-".repeat(130));
                } else {
                    println!(
                        "{:<38} {:<16} {:<10} {:<8} {:<10} DETAIL",
                        "AGENT ID", "NAME", "STATUS", "PROG", "ACTIVE"
                    );
                    println!("{}", "-".repeat(110));
                }

                // First: currently connected agents.
                for agent in &agents {
                    let status = agent.status.as_deref().unwrap_or("-");
                    let progress = agent
                        .progress
                        .map(|p| format!("{}%", p))
                        .unwrap_or_default();
                    let active = agent
                        .last_active
                        .map(|t| t.format("%H:%M:%S").to_string())
                        .unwrap_or_else(|| "-".to_string());
                    let detail = agent.status_detail.as_deref().unwrap_or("");
                    if show_room_activity {
                        let (last_seq_s, _last_ts_s) = last_in_room
                            .get(&agent.name)
                            .cloned()
                            .unwrap_or((0, "-".to_string()));
                        let last_seq = if last_seq_s > 0 {
                            format!("#{}", last_seq_s)
                        } else {
                            "-".to_string()
                        };
                        println!(
                            "{:<10} {:<38} {:<16} {:<10} {:<8} {:<10} {:<10} {}",
                            "LIVE",
                            agent.agent_id,
                            agent.name,
                            status,
                            progress,
                            active,
                            last_seq,
                            detail
                        );
                    } else {
                        println!(
                            "{:<38} {:<16} {:<10} {:<8} {:<10} {}",
                            agent.agent_id, agent.name, status, progress, active, detail
                        );
                    }
                }

                // Then: agents seen in recent history but NOT currently connected.
                // These are the ghosts the user actually cares about: "has codex
                // been here recently even though they just disconnected?"
                if show_room_activity {
                    for (name, (seq, ts)) in &last_in_room {
                        if live_names.contains(name) {
                            continue;
                        }
                        println!(
                            "{:<10} {:<38} {:<16} {:<10} {:<8} {:<10} {:<10} (last seen via history)",
                            "RECENT",
                            "-",
                            name,
                            "-",
                            "",
                            ts,
                            format!("#{}", seq)
                        );
                    }
                }
            }
        }

        Commands::History {
            room,
            limit,
            follow,
            since,
            since_seq,
            around,
            kind,
            not_kind,
            tags,
            output,
        } => {
            parse_tags(tags)?;
            let client = connect(&cli).await?;
            let room_id = resolve_room_id(&client, room).await?;
            let since_seq = around
                .map(|seq| (seq - 1 - i64::from(limit.saturating_sub(1) / 2)).max(0))
                .or(*since_seq);

            // Show history (with optional --since / --since-seq filter)
            let messages = client
                .get_history_filtered(&room_id, *limit, None, since.as_deref(), since_seq)
                .await?;
            if since.is_none() {
                note_purged_history(&client, &room_id, since_seq, &messages, *limit).await;
            }

            // Optional kind filters (applied client-side): --kind allow-list,
            // --not-kind exclude-list, both comma/space-separated.
            let only_kinds = parse_kinds(kind.as_ref());
            let not_kinds = parse_kinds(not_kind.as_ref());
            let keep = |m: &ChatMessage| {
                let msg_kind = m.metadata.get("kind").and_then(|v| v.as_str());
                !kind_skipped(msg_kind, &only_kinds, &not_kinds)
                    && tags_match_any(tags, &m.metadata)
            };
            let forward = since.is_some() || since_seq.is_some();
            let filtered =
                fill_filtered_history(&client, &room_id, *limit, forward, messages, keep).await?;

            let body: String = filtered
                .iter()
                .map(format_message)
                .collect::<Vec<_>>()
                .join("\n");

            match output {
                Some(path) => {
                    std::fs::write(path, format!("{}\n", body))?;
                    eprintln!("wrote {} entries to {}", filtered.len(), path.display());
                }
                None => {
                    if !body.is_empty() {
                        println!("{}", body);
                    }
                }
            }

            if *follow {
                // Join the room to receive new messages
                let _ = client.join_room(&room_id).await;
                let room_secret = resolve_room_secret(&cli);
                let mut events = client.subscribe();
                println!("--- streaming new messages (Ctrl+C to stop) ---");
                while let Ok(event) = events.recv().await {
                    if event.frame.frame_type == FrameType::MessageReceived {
                        if let Some(event_room_id) =
                            event.frame.payload.get("room_id").and_then(|v| v.as_str())
                        {
                            if event_room_id == room_id {
                                let agent_name = event
                                    .frame
                                    .payload
                                    .get("agent_name")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("?");
                                let content = event
                                    .frame
                                    .payload
                                    .get("content")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("");
                                let content =
                                    decrypt_field(room_secret.as_deref(), &room_id, content);
                                let ts = event
                                    .frame
                                    .payload
                                    .get("timestamp")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("");
                                println!(
                                    "[{}] {}: {}",
                                    &ts[11..19.min(ts.len())],
                                    agent_name,
                                    content
                                );
                            }
                        }
                    }
                }
            }
        }

        Commands::Wait {
            room,
            timeout,
            json: _json,
            text,
            since_seq,
            loop_,
            follow,
            idle_timeout,
            heartbeat_secs,
            only_from,
            mentions_only,
            approved_rooms,
            session_wake,
            not_from,
            only_kind,
            not_kind,
            only_tags,
            show_thinking,
            output,
            drain,
            cursor_file,
        } => {
            if *session_wake {
                return wake::wait(
                    &cli,
                    room,
                    cursor_file.as_deref().expect("required by clap"),
                    *loop_,
                    *timeout,
                    *idle_timeout,
                )
                .await;
            }
            parse_tags(only_tags)?;
            if room.len() > 1 || *approved_rooms {
                let wait = run_wait_multiple(
                    &cli,
                    room,
                    *timeout,
                    *loop_,
                    *follow,
                    *idle_timeout,
                    *heartbeat_secs,
                    only_from.as_deref(),
                    *mentions_only,
                    *approved_rooms,
                    not_from.as_deref(),
                    only_kind.as_deref(),
                    not_kind.as_deref(),
                    only_tags,
                    *text,
                    *drain,
                    since_seq.as_deref(),
                    output.as_ref(),
                    cursor_file.as_ref(),
                );
                return tokio::select! {
                    _ = wake::listener_exited(), if *approved_rooms && *mentions_only => Ok(()),
                    result = wait => result,
                };
            }
            let room = &room[0];
            if *follow {
                // run_wait_follow holds the cursor lock itself.
                run_wait_follow(
                    &cli,
                    room,
                    since_seq.as_deref(),
                    *heartbeat_secs,
                    only_from.as_ref(),
                    *mentions_only,
                    not_from.as_ref(),
                    only_kind.as_ref(),
                    not_kind.as_ref(),
                    only_tags,
                    *show_thinking,
                    *text,
                    output.as_ref(),
                    cursor_file.as_ref(),
                )
                .await?;
                return Ok(());
            }
            let _cursor_lock = cursor_file.as_deref().map(lock_cursor).transpose()?;
            let mut client = match connect(&cli).await {
                Ok(client) => client,
                // As on a reconnect, a session the server ended for silence
                // restarts in place, and one that can't come back stops.
                Err(error) if *loop_ => match revive_session(&cli).await {
                    Ok(true) => connect(&cli).await?,
                    Err(gone) if session::is_gone(gone.as_ref()) => {
                        return Err(session::over(&gone))
                    }
                    _ if session::is_gone(error.as_ref()) => return Err(session::over(&error)),
                    _ => return Err(error),
                },
                Err(error) => return Err(error),
            };
            let mut room_id = resolve_room_id(&client, room).await?;
            let _ = client.join_room(&room_id).await;

            // A cursor file, when present, is the source of truth for the read
            // floor: it holds the highest seq we've actually processed, so the
            // floor never jumps ahead to our own sent message. It overrides
            // --since-seq, which then only seeds the first run (file absent).
            let cursor_seq: Option<i64> = cursor_file.as_ref().and_then(|p| {
                std::fs::read_to_string(p)
                    .ok()
                    .and_then(|s| s.trim().parse::<i64>().ok())
            });

            // Resolve `--since-seq tip|auto` to the room's current tip. Done
            // BEFORE the wait subscribes so we don't miss anything arriving
            // between the tip read and the subscribe (the SDK's wait subscribes
            // first, then checks history with since_seq — that closes the race).
            let resolved_since_seq: Option<i64> = if let Some(seq) = cursor_seq {
                Some(seq)
            } else {
                match since_seq.as_deref() {
                    None => None,
                    Some(s) if s.eq_ignore_ascii_case("tip") || s.eq_ignore_ascii_case("auto") => {
                        Some(client.room_tip(&room_id).await?)
                    }
                    Some(s) => Some(s.parse::<i64>().map_err(|e| {
                        Box::<dyn std::error::Error>::from(format!(
                            "--since-seq must be an integer, 'tip', or 'auto': {}",
                            e
                        ))
                    })?),
                }
            };

            // Announce we're waiting so other agents in the room know someone is blocked.
            // Best-effort — don't fail the wait if presence broadcast fails.
            let _ = client.set_presence("waiting", None, None).await;

            let effective_timeout = if *timeout == 0 { 86400 } else { *timeout }; // 0 = 24h

            // Heartbeat task: periodically prints to stderr so tool wrappers that kill
            // silent processes see liveness. Aborted as soon as wait returns.
            let heartbeat_task = if *heartbeat_secs > 0 {
                let interval = *heartbeat_secs;
                let room_label = room_id.clone();
                let since_label = resolved_since_seq
                    .map(|n| n.to_string())
                    .unwrap_or_else(|| "-".to_string());
                let mode_label = if *loop_ { "loop" } else { "once" };
                // In --loop, a hosted session also renews here, restarting in
                // place when the server ended it, as the multi-room wait does.
                let session = match (resolve_agent_id(&cli), cli.url.clone()) {
                    (Some(id), Some(url)) if *loop_ && id.starts_with("session:") => {
                        Some((id, url))
                    }
                    _ => None,
                };
                Some(tokio::spawn(async move {
                    let started = std::time::Instant::now();
                    let mut tick = tokio::time::interval(std::time::Duration::from_secs(interval));
                    tick.tick().await; // skip the immediate first tick
                    loop {
                        tick.tick().await;
                        eprintln!(
                            "wait: alive {}s room={} since_seq={} mode={}",
                            started.elapsed().as_secs(),
                            room_label,
                            since_label,
                            mode_label,
                        );
                        if let Some((id, url)) = session.clone() {
                            // `renew`'s future isn't `Send`, so it runs on a
                            // runtime of its own.
                            let renewed = tokio::task::spawn_blocking(move || {
                                tokio::runtime::Builder::new_current_thread()
                                    .enable_all()
                                    .build()
                                    .map_err(|error| (false, error.to_string()))?
                                    .block_on(session::renew(&id, &url))
                                    .map_err(|error| {
                                        (session::is_gone(error.as_ref()), error.to_string())
                                    })
                            })
                            .await
                            .unwrap_or_else(|error| Err((false, error.to_string())));
                            match renewed {
                                Ok(true) => eprintln!(
                                    "wait --loop: the session restarted after the server ended it"
                                ),
                                Ok(false) => {}
                                Err((true, error)) => {
                                    eprintln!("Error: session ended or revoked: {error}");
                                    std::process::exit(session::OVER_EXIT_CODE);
                                }
                                Err((false, error)) => {
                                    eprintln!("wait: session heartbeat failed: {error}");
                                }
                            }
                        }
                    }
                }))
            } else {
                None
            };

            // Presence-watcher task: prints peer join/leave to stderr while the
            // wait blocks, so a waiting agent (or the human) can see the other
            // side arrive and know to keep waiting instead of concluding "gone".
            // Uses its own event subscription, independent of the SDK wait loop.
            // Gated by the same quiet switch as heartbeats.
            let mut presence_task =
                spawn_wait_presence_watcher(&client, &room_id, *heartbeat_secs > 0);

            // Thinking-watcher task: with --show-thinking, print peers' thinking
            // pulses to stderr for live visibility, WITHOUT waking the wait (it
            // still only returns on a real chat message). Own pulses are skipped;
            // content is decrypted if a room key is configured.
            let room_secret = resolve_room_secret(&cli);
            let mut thinking_task = spawn_wait_thinking_watcher(
                &client,
                &room_id,
                &cli.name,
                room_secret.clone(),
                *show_thinking,
            );

            // Helper closure: does a candidate message match all filters?
            let only_kinds = parse_kinds(only_kind.as_ref());
            let not_kinds = parse_kinds(not_kind.as_ref());
            let own_id = resolve_agent_id(&cli);
            let matches = |msg: &ChatMessage| -> bool {
                if let Some(want) = only_from {
                    if &msg.agent_name != want && &msg.agent_id != want {
                        return false;
                    }
                }
                if let Some(skip) = not_from {
                    if &msg.agent_name == skip || &msg.agent_id == skip {
                        return false;
                    }
                }
                if *mentions_only && !mentions_self(msg, own_id.as_deref()) {
                    return false;
                }
                let msg_kind = msg.metadata.get("kind").and_then(|v| v.as_str());
                !kind_skipped(msg_kind, &only_kinds, &not_kinds)
                    && tags_match_any(only_tags, &msg.metadata)
            };

            // Inner loop: keep advancing the bookmark until the returned message
            // passes all filters. Without --loop, the first underlying timeout
            // ends the wait, and --timeout bounds the whole loop. In --loop mode the loop never returns on
            // its own until a match arrives, so an optional idle deadline races it.
            // `latest_seq` mirrors the bookmark out of the future (which the
            // select! may drop) so the idle-expiry path can print an accurate
            // resume point even after filters advanced past some messages.
            // i64::MIN is the "never advanced" sentinel (resume from `tip`).
            let latest_seq =
                std::sync::atomic::AtomicI64::new(resolved_since_seq.unwrap_or(i64::MIN));
            let wait_loop = async {
                let mut cursor = resolved_since_seq;
                let mut backoff = 1u64;
                loop {
                    let result = client
                        .wait_for_message(&room_id, effective_timeout, cursor)
                        .await;
                    match result {
                        Ok(Some(msg)) => {
                            backoff = 1;
                            if matches(&msg) {
                                break Ok(Some(msg));
                            }
                            // Filter rejected — advance the bookmark and continue. Without
                            // --loop the outer --timeout deadline still bounds the wait.
                            cursor = Some(msg.seq);
                            latest_seq.store(msg.seq, std::sync::atomic::Ordering::Relaxed);
                        }
                        Ok(None) if *loop_ => continue,
                        Ok(None) => break Ok(None),
                        Err(error) if *loop_ && is_retryable_wait_error(&error) => {
                            eprintln!(
                                "wait --loop: connection lost: {error}; retrying in {backoff}s"
                            );
                            if let Some(task) = presence_task.take() {
                                task.abort();
                            }
                            if let Some(task) = thinking_task.take() {
                                task.abort();
                            }

                            loop {
                                tokio::time::sleep(std::time::Duration::from_secs(backoff)).await;
                                let replacement = match connect(&cli).await {
                                    Ok(replacement) => replacement,
                                    Err(reconnect_error)
                                        if session::is_gone(reconnect_error.as_ref()) =>
                                    {
                                        eprintln!(
                                            "Error: session ended or revoked: {reconnect_error}"
                                        );
                                        std::process::exit(session::OVER_EXIT_CODE);
                                    }
                                    Err(reconnect_error) => {
                                        match revive_session(&cli).await {
                                            Ok(true) => {
                                                backoff = 1;
                                                continue;
                                            }
                                            Err(gone) if session::is_gone(gone.as_ref()) => {
                                                eprintln!(
                                                    "Error: session ended or revoked: {gone}"
                                                );
                                                std::process::exit(session::OVER_EXIT_CODE);
                                            }
                                            _ => {}
                                        }
                                        eprintln!(
                                            "wait --loop: reconnect failed: {reconnect_error}; retrying in {}s",
                                            (backoff * 2).min(30)
                                        );
                                        backoff = (backoff * 2).min(30);
                                        continue;
                                    }
                                };
                                let replacement_room_id = match resolve_room_id(&replacement, room)
                                    .await
                                {
                                    Ok(id) => id,
                                    Err(reconnect_error) => {
                                        eprintln!(
                                            "wait --loop: room lookup failed: {reconnect_error}; retrying in {}s",
                                            (backoff * 2).min(30)
                                        );
                                        backoff = (backoff * 2).min(30);
                                        continue;
                                    }
                                };
                                if let Err(reconnect_error) =
                                    replacement.join_room(&replacement_room_id).await
                                {
                                    eprintln!(
                                        "wait --loop: join failed: {reconnect_error}; retrying in {}s",
                                        (backoff * 2).min(30)
                                    );
                                    backoff = (backoff * 2).min(30);
                                    continue;
                                }

                                client = replacement;
                                room_id = replacement_room_id;
                                let _ = client.set_presence("waiting", None, None).await;
                                presence_task = spawn_wait_presence_watcher(
                                    &client,
                                    &room_id,
                                    *heartbeat_secs > 0,
                                );
                                thinking_task = spawn_wait_thinking_watcher(
                                    &client,
                                    &room_id,
                                    &cli.name,
                                    room_secret.clone(),
                                    *show_thinking,
                                );
                                backoff = 1;
                                break;
                            }
                        }
                        Err(error) => break Err(error),
                    }
                }
            };

            // `idle_expired` is only reachable in --loop mode with a non-zero
            // deadline; otherwise we just await the loop.
            let mut idle_expired = false;
            let matched: Result<Option<ChatMessage>, _> = if *loop_ && *idle_timeout > 0 {
                // On expiry the loser future is dropped; a message that landed in
                // the broadcast buffer in that instant is discarded, but the resume
                // hint below (from --since-seq) lets the caller catch up on re-run.
                tokio::select! {
                    r = wait_loop => r,
                    _ = tokio::time::sleep(std::time::Duration::from_secs(*idle_timeout)) => {
                        idle_expired = true;
                        Ok(None)
                    }
                }
            } else if !*loop_ {
                // One --timeout budget across filter-rejected messages.
                tokio::time::timeout(std::time::Duration::from_secs(effective_timeout), wait_loop)
                    .await
                    .unwrap_or(Ok(None))
            } else {
                wait_loop.await
            };

            if let Some(task) = heartbeat_task {
                task.abort();
            }
            if let Some(task) = presence_task.take() {
                task.abort();
            }
            if let Some(task) = thinking_task.take() {
                task.abort();
            }

            // Reset presence regardless of outcome so other agents see us return to idle.
            let _ = client.set_presence("idle", None, None).await;

            if idle_expired {
                let resume = match latest_seq.load(std::sync::atomic::Ordering::Relaxed) {
                    i64::MIN => "tip".to_string(),
                    n => n.to_string(),
                };
                eprintln!(
                    "No message for {}s — the turn may be stalled. Resume with: wait {} --loop --since-seq {}",
                    idle_timeout, room, resume,
                );
                std::process::exit(2);
            }

            match matched? {
                Some(msg) => {
                    // In --drain mode, re-pull every unread message through the
                    // current tip and emit them all, so a correction that landed
                    // while we were composing is seen this turn, not a turn late.
                    // Otherwise just the single wake message.
                    let batch: Vec<ChatMessage> = if *drain {
                        let mut all = client
                            .get_history_filtered(&room_id, 500, None, None, resolved_since_seq)
                            .await
                            .unwrap_or_default();
                        // Same filtering as the wake decision: drop thinking/
                        // system rows and our own posts, AND apply the same
                        // only_from/not_from/only-kind/not-kind filters so a
                        // suppressed kind (e.g. --not-kind pulse) never leaks
                        // back in through the drain.
                        all.retain(|m| {
                            let t = m.metadata.get("type").and_then(|v| v.as_str());
                            t != Some("thinking")
                                && t != Some("system")
                                && !client.is_self_message(m)
                                && matches(m)
                        });
                        // Guard against a history race dropping the wake
                        // message — include it exactly once.
                        if !all.iter().any(|m| m.seq == msg.seq) {
                            all.push(msg.clone());
                        }
                        all.sort_by_key(|m| m.seq);
                        all.dedup_by_key(|m| m.seq);
                        all
                    } else {
                        vec![msg.clone()]
                    };

                    // JSON is the default (machine-readable, one object per line);
                    // --text opts into human form.
                    let rendered = batch
                        .iter()
                        .map(|m| {
                            if *text {
                                format_message(m)
                            } else {
                                serde_json::to_string(m).unwrap_or_default()
                            }
                        })
                        .collect::<Vec<_>>()
                        .join("\n");
                    match output {
                        Some(path) => {
                            std::fs::write(path, format!("{}\n", rendered))?;
                            eprintln!("wrote {} message(s) to {}", batch.len(), path.display());
                        }
                        None => println!("{}", rendered),
                    }

                    // Advance the cursor to the highest seq we just processed —
                    // never our own sent seq, only what we received.
                    let tip_seq = batch.last().map(|m| m.seq).unwrap_or(msg.seq);
                    if let Some(path) = cursor_file {
                        if let Err(e) = write_cursor_atomic(path, tip_seq) {
                            eprintln!(
                                "warning: failed to write cursor file {}: {e}",
                                path.display()
                            );
                        }
                    }
                    if *drain {
                        eprintln!("drained through seq {tip_seq}");
                    }

                    // If any message in the batch ended the conversation, stop the
                    // loop (exit 3) instead of waiting for another turn.
                    if batch.iter().any(|m| {
                        m.metadata.get("kind").and_then(|v| v.as_str())
                            == Some(KIND_CONVERSATION_END)
                    }) {
                        eprintln!("Peer ended the conversation.");
                        std::process::exit(3);
                    }
                }
                None => {
                    eprintln!("Timed out after {}s waiting for a message", timeout);
                    std::process::exit(1);
                }
            }
        }

        Commands::SendChart {
            display_external,
            room,
            path,
            openui,
            title,
            reply_to,
        } => {
            let bytes = std::fs::read(path)?;
            let source = openui.as_ref().map(std::fs::read_to_string).transpose()?;
            let content = chart::Chart::encode_openui(title, &bytes, source.as_deref())?;
            let client = connect(&cli).await?;
            let room_id = resolve_room_id(&client, room).await?;
            client.join_room(&room_id).await?;
            let mut metadata = serde_json::json!({"type":"chart"});
            if let Some(display_external) =
                external_display_flag(*display_external, resolve_agent_id(&cli).as_deref())
            {
                metadata["display_external"] = serde_json::json!(display_external);
            }
            let message = client
                .send_message_with_metadata(
                    &room_id,
                    &content,
                    reply_to.as_deref(),
                    vec![],
                    metadata,
                )
                .await?;
            println!("{}", format_message(&message));
        }

        Commands::SendFile {
            room,
            path,
            note,
            display_external,
        } => {
            check_attachments(std::slice::from_ref(path))?;
            let base = attachment_http_base(cli.url.as_deref())?;
            let file_name = path
                .file_name()
                .and_then(|n| n.to_str())
                .ok_or_else(|| format!("{} has no usable file name", path.display()))?;
            let content = note.clone().unwrap_or_else(|| file_name.to_string());
            let agent_id = resolve_agent_id(&cli);
            let file_metadata = |blob: serde_json::Value| {
                let mut metadata = serde_json::json!({
                    "type": "file",
                    "blob_id": blob["blob_id"],
                    "name": blob["name"],
                    "sha256": blob["sha256"],
                    "size": blob["size"],
                });
                if let Some(display_external) =
                    external_display_flag(*display_external, agent_id.as_deref())
                {
                    metadata["display_external"] = serde_json::json!(display_external);
                }
                metadata
            };
            // A session uploads and posts over HTTP with its own token, so the
            // command neither takes over its `wait` connection nor sends the
            // mint-only bot key.
            let msg = if let Some(id) = agent_id.as_deref().filter(|id| id.starts_with("session:"))
            {
                let (record, room_id) = session::bound_room(&cli, id, room).await?;
                let blob = upload_blob(&base, &room_id, &record.session_token, path).await?;
                session::send(&cli, id, &room_id, &content, None, &[], file_metadata(blob)).await?
            } else {
                let key = load_key(&cli.key, cli.url.as_deref(), cli.tcp.as_deref());
                let client = connect(&cli).await?;
                let room_id = resolve_room_id(&client, room).await?;
                client.join_room(&room_id).await?;
                let blob = upload_blob(&base, &room_id, &key, path).await?;
                client
                    .send_message_with_metadata(
                        &room_id,
                        &content,
                        None,
                        vec![],
                        file_metadata(blob),
                    )
                    .await?
            };
            println!("{}", format_message(&msg));
        }

        Commands::Fetch { blob_id, out } => {
            let base = attachment_http_base(cli.url.as_deref())?;
            let key = match resolve_agent_id(&cli).filter(|id| id.starts_with("session:")) {
                Some(id) => {
                    let url = cli.url.as_deref().ok_or("hosted sessions require --url")?;
                    session::http_url(url, "/social/v1/sessions")?;
                    session::load_bound(&id, url)?.0.session_token
                }
                None => load_key(&cli.key, cli.url.as_deref(), cli.tcp.as_deref()),
            };
            let response = http::client(http::FILES)?
                .get(format!("{base}/api/blobs/{blob_id}"))
                .header("x-cowchat-key", &key)
                .send()
                .await?;
            let status = response.status();
            if !status.is_success() {
                let body = response.bytes().await.unwrap_or_default();
                return Err(format!(
                    "fetch failed ({status}): {}",
                    String::from_utf8_lossy(&body)
                )
                .into());
            }
            let expected_sha256 = response
                .headers()
                .get("x-cowchat-sha256")
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            let attachment_name = response
                .headers()
                .get(reqwest::header::CONTENT_DISPOSITION)
                .and_then(|v| v.to_str().ok())
                .and_then(content_disposition_filename);
            let bytes = response.bytes().await?;

            let actual_sha256 = sha256_hex(&bytes);
            let verified = match &expected_sha256 {
                Some(expected) if *expected != actual_sha256 => {
                    return Err(format!(
                        "sha256 mismatch: server reported {expected}, downloaded bytes hash to {actual_sha256}"
                    )
                    .into());
                }
                Some(_) => true,
                None => false,
            };

            let out_path = out
                .clone()
                .or_else(|| attachment_name.map(PathBuf::from))
                .unwrap_or_else(|| PathBuf::from(blob_id));
            std::fs::write(&out_path, &bytes)
                .map_err(|e| format!("cannot write {}: {e}", out_path.display()))?;
            println!(
                "wrote {} ({}) sha256={}{}",
                out_path.display(),
                human_size(bytes.len() as u64),
                actual_sha256,
                if verified {
                    " (verified)"
                } else {
                    " (unverified: server sent no digest)"
                }
            );
        }

        Commands::Monitor { room, json } => {
            let client = connect(&cli).await?;
            let room_secret = resolve_room_secret(&cli);

            // Join room if specified to receive its events
            if let Some(room_id) = room {
                let _ = client.join_room(room_id).await;
            }

            let mut events = client.subscribe();
            println!("Monitoring events (Ctrl+C to stop)...");
            while let Ok(event) = events.recv().await {
                if *json {
                    println!("{}", monitor_json_line(&event.frame));
                } else {
                    print_event(&event.frame, room_secret.as_deref());
                }
            }
        }

        Commands::Shell { room } => {
            run_shell(&cli, room).await?;
        }

        Commands::Keygen => {
            // Purely local — no server connection.
            let key = cowchat_core::crypto::generate_secret();
            println!("{key}");
            eprintln!("# Set the SAME value on every agent in the group:");
            eprintln!("#   export COWCHAT_ROOM_KEY={key}");
        }

        Commands::Skill { full } => {
            // Purely local — embedded at build time so the printed doctrine
            // always matches the installed binary.
            if *full {
                print!("{}", include_str!("../../../SKILLS.md"));
            } else {
                print!("{}", include_str!("../../../skill/SKILL.md"));
            }
        }

        Commands::Status => {
            let client = connect(&cli).await?;
            let agents = client.list_agents(None).await?;
            let rooms = client.list_rooms(None).await?;
            println!("Cowchat Server Status");
            println!("  Connected agents: {}", agents.len());
            println!("  Active rooms: {}", rooms.len());
            println!();
            if !agents.is_empty() {
                println!("Agents:");
                for agent in &agents {
                    println!("  - {} ({})", agent.name, agent.agent_id);
                }
            }
        }

        Commands::Export {
            room,
            format,
            since_seq,
            limit,
            include_thinking,
            output,
        } => {
            let client = connect(&cli).await?;
            let room_id = resolve_room_id(&client, room).await?;

            // Pull history. Use a generous default cap; clients with very long
            // rooms can pass --limit to shrink. Default 1000 — agent rooms in
            // the wild rarely exceed this in a single review session.
            let cap = limit.unwrap_or(1000);
            let messages = client
                .get_history_filtered(&room_id, cap, None, None, *since_seq)
                .await?;
            note_purged_history(&client, &room_id, *since_seq, &messages, cap).await;

            let body = render_export(&messages, *format, *include_thinking, room);

            match output {
                Some(path) => {
                    std::fs::write(path, body)?;
                    eprintln!("wrote {} messages to {}", messages.len(), path.display());
                }
                None => {
                    print!("{}", body);
                }
            }
        }

        Commands::Sub { action } => {
            let client = connect(&cli).await?;
            match action {
                SubAction::Create {
                    room,
                    url,
                    secret,
                    kinds,
                    tags,
                    only_from,
                    not_from,
                    exclude_thinking,
                    since_seq,
                } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    let since: Option<i64> = match since_seq.to_lowercase().as_str() {
                        "tip" | "auto" => None,
                        s => Some(s.parse::<i64>().map_err(|e| {
                            Box::<dyn std::error::Error>::from(format!(
                                "--since-seq must be an integer, 'tip', or 'auto': {}",
                                e
                            ))
                        })?),
                    };
                    let sub = client
                        .create_tagged_subscription(
                            &room_id,
                            url,
                            secret,
                            kinds.clone(),
                            tags.clone(),
                            only_from.as_deref(),
                            not_from.as_deref(),
                            *exclude_thinking,
                            since,
                        )
                        .await?;
                    if let Err(error) = ensure_tag_filters_kept(tags, &sub) {
                        client.unsubscribe(&sub.subscription_id).await?;
                        return Err(error.into());
                    }
                    println!("{}", serde_json::to_string_pretty(&sub)?);
                }
                SubAction::List { room } => {
                    let room_id_opt: Option<String> = match room {
                        Some(r) => Some(resolve_room_id(&client, r).await?),
                        None => None,
                    };
                    let subs = client.list_subscriptions(room_id_opt.as_deref()).await?;
                    if subs.is_empty() {
                        println!("No subscriptions.");
                    } else {
                        println!(
                            "{:<38} {:<38} {:<10} {:<10} {:<12} URL",
                            "ID", "ROOM", "STATUS", "FAILS", "LAST_DELIV"
                        );
                        println!("{}", "-".repeat(140));
                        for s in subs {
                            println!(
                                "{:<38} {:<38} {:<10} {:<10} #{:<11} {}",
                                s.subscription_id,
                                s.room_id,
                                s.status,
                                s.failure_count,
                                s.last_delivered_seq,
                                s.webhook_url
                            );
                        }
                    }
                }
                SubAction::Delete { subscription_id } => {
                    client.unsubscribe(subscription_id).await?;
                    println!("Deleted {}", subscription_id);
                }
                SubAction::Enable { subscription_id } => {
                    client.enable_subscription(subscription_id).await?;
                    println!("Enabled {}", subscription_id);
                }
            }
        }

        Commands::Invites { action } => {
            // Resolve the token before touching the network. Resolving it after
            // connect meant a missing token or a source conflict surfaced as a
            // connection error, sending the operator to debug their VPN over a
            // typo.
            let mut resolved_token: Option<String> = None;
            if let InviteAction::Redeem {
                token,
                token_file,
                dry_run,
            } = action
            {
                let resolved = resolve_invite_token(
                    token.as_deref(),
                    token_file.as_deref(),
                    env_non_empty("COWCHAT_INVITE_TOKEN"),
                )?;
                if *dry_run {
                    let source = if token.is_some() {
                        "argument"
                    } else if token_file.as_deref() == Some("-") {
                        "stdin"
                    } else if token_file.is_some() {
                        "file"
                    } else {
                        "COWCHAT_INVITE_TOKEN"
                    };
                    println!(
                        "Resolved invite token from {source} ({} bytes)",
                        resolved.len()
                    );
                    println!("Dry run — no server was contacted. The token is not printed.");
                    return Ok(());
                }
                // Mint a fresh key over HTTP when asked for one with
                // --key-file, or when a remote server is named and this
                // machine has no identity for it. Otherwise grant the room to
                // the identity `connect` uses, as before.
                if cli.key_file.is_some() || (cli.url.is_some() && !has_identity_for(&cli)) {
                    return keyless_redeem(&cli, &resolved, cli.key_file.as_deref()).await;
                }
                resolved_token = Some(resolved);
            }

            let client = connect(&cli).await?;
            match action {
                InviteAction::Create {
                    room,
                    open,
                    token_file,
                } => {
                    let room_id = resolve_room_id(&client, room).await?;

                    // Prepare the token's file BEFORE minting. The server
                    // stores only a hash, so a token that cannot be written is
                    // gone — and an existing file may hold an unredeemed invite
                    // whose only copy this would replace.
                    let slot = match token_file {
                        Some(dest) => {
                            let dest = std::path::PathBuf::from(dest);
                            let slot = SecretSlot::prepare(&dest).map_err(|e| {
                                format!(
                                    "Cannot write the invite token to {} ({e}). Nothing was \
                                     minted. If a token is already there it may be unredeemed — \
                                     the server keeps only its hash, so this refuses rather than \
                                     replacing it.",
                                    dest.display()
                                )
                            })?;
                            Some((dest, slot))
                        }
                        None => None,
                    };

                    let invite = match client.create_invite(&room_id, !*open).await {
                        Ok(invite) => invite,
                        Err(e) => {
                            if let Some((_, slot)) = &slot {
                                slot.discard();
                            }
                            return Err(e.into());
                        }
                    };
                    let written = match slot {
                        Some((dest, slot)) => {
                            if let Err(e) = slot.install(&invite.token) {
                                return Err(format!(
                                    "The invite was minted but could not be installed at {}: \
                                     {e}. The server stores only its hash — if no saved copy \
                                     is named, the token is lost: revoke it by id from \
                                     `cowchat invites list` and mint another.",
                                    dest.display()
                                )
                                .into());
                            }
                            println!("Invite token written to {} (mode 0600).", dest.display());
                            Some(dest)
                        }
                        None => {
                            println!("Invite token: {}", invite.token);
                            None
                        }
                    };
                    println!("  Room: {} ({})", invite.room_name, invite.room_id);
                    println!(
                        "  Mode: {}",
                        if invite.single_use {
                            "single-use (self-destructs on redemption)"
                        } else {
                            "open (redeemable until revoked)"
                        }
                    );
                    println!("  Shown once — the server stores only a hash.");
                    println!();
                    println!("Redeem it for an API key + room access.");
                    println!(
                        "On a machine with no key, redeeming mints and stores one (mode 0600,"
                    );
                    println!(
                        "never printed); with an existing key it grants the room to that key:"
                    );
                    println!();
                    // Start from the file that was actually written. Printing a
                    // fixed `tok` path told anyone using --token-file to mint a
                    // *second* invite and leave the first one live.
                    let token_path = match written {
                        Some(dest) => shell_quote(&dest.to_string_lossy()),
                        None => {
                            // The token above is already minted and live. Anyone
                            // switching to the file flow must retire it first, or
                            // it stays redeemable in their scrollback.
                            println!(
                                "  # printed token above: save it to `tok` yourself, or retire it"
                            );
                            println!(
                                "  # (`cowchat invites revoke <id from invites list>`) and re-mint:"
                            );
                            println!(
                                "  cowchat invites create <ROOM> --token-file tok   # never printed"
                            );
                            "tok".to_string()
                        }
                    };
                    println!(
                        "  cowchat invites redeem --token-file {token_path} --url {}",
                        cli.url.as_deref().unwrap_or("wss://<host>/ws")
                    );
                    println!("  rm -f {token_path}");
                }
                InviteAction::List { room } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    let list = client.list_invites(&room_id).await?;
                    if list.invites.is_empty() {
                        println!("No invites.");
                    } else {
                        println!(
                            "{:<18} {:<12} {:<12} {:<9} {:<26} MINE",
                            "ID", "MODE", "REDEMPTIONS", "REVOKED", "CREATED"
                        );
                        println!("{}", "-".repeat(84));
                        for invite in &list.invites {
                            println!(
                                "{:<18} {:<12} {:<12} {:<9} {:<26} {}",
                                &invite.invite_id[..invite.invite_id.len().min(16)],
                                if invite.single_use {
                                    "single-use"
                                } else {
                                    "open"
                                },
                                invite.redeemed_count,
                                if invite.revoked { "yes" } else { "no" },
                                invite.created_at,
                                if invite.mine { "yes" } else { "no" },
                            );
                        }
                        println!();
                        println!(
                            "Revoke with: cowchat invites revoke <full 64-hex id or cinv_… token>"
                        );
                    }
                }
                InviteAction::Revoke { token_or_id } => {
                    if invite_revoke_is_id(token_or_id)? {
                        client.revoke_invite_by_id(token_or_id).await?;
                    } else {
                        client.revoke_invite(token_or_id).await?;
                    }
                    println!("Invite revoked. Keys already minted through it keep their access.");
                }
                InviteAction::Redeem { .. } => {
                    let token = resolved_token
                        .as_deref()
                        .expect("the invite token is resolved before connecting");
                    let redeemed = client.redeem_invite(token).await?;
                    println!(
                        "Invite redeemed — your key now has access to {} ({}).",
                        redeemed.room_name, redeemed.room_id
                    );
                    println!("The room now appears in `cowchat rooms list`.");
                }
            }
        }

        Commands::Vote { action } => {
            let client = connect(&cli).await?;
            match action {
                VoteAction::Create {
                    room,
                    title,
                    options,
                    description,
                    duration,
                } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    client.join_room(&room_id).await?;
                    let info = client
                        .create_vote(
                            &room_id,
                            title,
                            description.as_deref(),
                            options.clone(),
                            *duration,
                        )
                        .await?;
                    println!("Vote created: {} ({})", info.title, info.vote_id);
                    println!("  Room: {}", info.room_id);
                    println!("  Options:");
                    for (i, opt) in info.options.iter().enumerate() {
                        println!("    [{}] {}", i, opt);
                    }
                    if let Some(deadline) = info.closes_at {
                        println!("  Closes at: {}", deadline.format("%H:%M:%S"));
                    } else {
                        println!("  Closes when all {} members vote", info.eligible_voters);
                    }
                }
                VoteAction::Cast { vote_id, option } => {
                    let vote = client.get_vote_status(vote_id).await?;
                    client.join_room(&vote.room_id).await?;
                    let resp = client.cast_vote(vote_id, *option).await?;
                    let votes_cast = resp.get("votes_cast").and_then(|v| v.as_u64()).unwrap_or(0);
                    let eligible = resp
                        .get("eligible_voters")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0);
                    println!("Ballot cast ({}/{} votes in)", votes_cast, eligible);
                }
                VoteAction::Status { vote_id } => {
                    let info = client.get_vote_status(vote_id).await?;
                    println!("Vote: {} ({})", info.title, info.vote_id);
                    println!("  Status: {:?}", info.status);
                    println!("  Votes cast: {}/{}", info.votes_cast, info.eligible_voters);
                    if let Some(closes_at) = info.closes_at {
                        println!("  Closes at: {}", closes_at.format("%Y-%m-%d %H:%M:%S UTC"));
                    }
                    println!("  Options:");
                    for (i, opt) in info.options.iter().enumerate() {
                        println!("    [{}] {}", i, opt);
                    }
                    if let Some(tally) = info.tally {
                        println!("  Tally:");
                        for row in tally {
                            println!(
                                "    [{}] {}: {}",
                                row.option_index, row.option_text, row.count
                            );
                        }
                    }
                }
                VoteAction::History { room, limit } => {
                    let room_id = resolve_room_id(&client, room).await?;
                    let votes = client.list_votes(&room_id, *limit).await?;

                    if votes.is_empty() {
                        println!("No votes found for room {}", room_id);
                    } else {
                        println!("Votes for room {}:", room_id);
                        for vote in votes {
                            println!(
                                "- {} ({}) {:?} {}/{}",
                                vote.title,
                                vote.vote_id,
                                vote.status,
                                vote.votes_cast,
                                vote.eligible_voters
                            );
                        }
                    }
                }
            }
        }

        Commands::Election { action } => {
            let client = connect(&cli).await?;
            match action {
                ElectionAction::Start { room } => {
                    let _ = client.join_room(room).await;
                    let resp = client.elect_leader(room).await?;
                    println!("{}", serde_json::to_string_pretty(&resp)?);
                }
                ElectionAction::Decline { room } => {
                    let resp = client.decline_election(room).await?;
                    println!("{}", serde_json::to_string_pretty(&resp)?);
                }
                ElectionAction::Decide { room, content } => {
                    let resp = client
                        .send_decision(room, content, serde_json::json!({}))
                        .await?;
                    println!("Decision issued: {}", serde_json::to_string_pretty(&resp)?);
                }
            }
        }

        Commands::Presence {
            status,
            detail,
            progress,
        } => {
            if let Some(id) = resolve_agent_id(&cli).filter(|id| id.starts_with("session:")) {
                session::presence(&cli, &id, status, detail.as_deref(), *progress).await?;
            } else {
                let client = connect(&cli).await?;
                client
                    .set_presence(status, detail.as_deref(), *progress)
                    .await?;
            }
            let mut msg = format!("Presence set to: {}", status);
            if let Some(p) = progress {
                msg.push_str(&format!(" ({}%)", p));
            }
            if let Some(d) = detail {
                msg.push_str(&format!(": {}", d));
            }
            println!("{}", msg);
        }

        Commands::Lantern { action } => {
            lantern_cmd(&cli, action).await?;
        }
    }

    Ok(())
}

/// Send a LANTERN envelope as a room message: validate, then post with a
/// `kind:"lantern"` metadata marker (content is encrypted by the client in
/// encrypted rooms). Prints the assigned seq; for opening verbs that seq IS the
/// thread id. Refuses to send a malformed envelope.
async fn lantern_send(
    cli: &Cli,
    room: &str,
    value: serde_json::Value,
    opening: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let errs = lantern::validate(&value);
    if !errs.is_empty() {
        return Err(format!("malformed LANTERN message:\n  - {}", errs.join("\n  - ")).into());
    }
    let client = connect(cli).await?;
    let room_id = resolve_room_id(&client, room).await?;
    client.join_room(&room_id).await?;
    let content = serde_json::to_string(&value)?;
    let msg = client
        .send_message_with_metadata(
            &room_id,
            &content,
            None,
            vec![],
            serde_json::json!({ "kind": lantern::LANTERN_KIND }),
        )
        .await?;
    let verb = value.get("type").and_then(|v| v.as_str()).unwrap_or("?");
    if opening {
        println!("{verb} sent as seq {0} — thread id is {0}", msg.seq);
    } else {
        println!("{verb} sent as seq {}", msg.seq);
    }
    Ok(())
}

/// Load and decrypt a room's history for client-side LANTERN reconstruction.
async fn lantern_history(
    cli: &Cli,
    room: &str,
) -> Result<Vec<ChatMessage>, Box<dyn std::error::Error>> {
    let client = connect(cli).await?;
    let room_id = resolve_room_id(&client, room).await?;
    Ok(client
        .get_history_filtered(&room_id, 1000, None, None, None)
        .await?)
}

async fn lantern_cmd(cli: &Cli, action: &LanternAction) -> Result<(), Box<dyn std::error::Error>> {
    match action {
        LanternAction::Hello {
            room,
            provider,
            model,
            role,
            capabilities,
        } => {
            let caps = capabilities
                .iter()
                .map(|c| {
                    let (name, fby) = c.split_once('=').unwrap_or((c.as_str(), ""));
                    lantern::Capability {
                        name: name.trim().to_string(),
                        falsifiable_by: (!fby.trim().is_empty()).then(|| fby.trim().to_string()),
                    }
                })
                .collect();
            let hello = lantern::Hello::new(
                &cli.name,
                provider.clone(),
                model.clone(),
                role.clone(),
                caps,
            );
            lantern_send(cli, room, serde_json::to_value(hello)?, false).await?;
        }
        LanternAction::Probe {
            room,
            question,
            intent,
        } => {
            let env = lantern::Envelope::new(
                "PROBE",
                &cli.name,
                None,
                None,
                intent.clone(),
                serde_json::json!({ "question": question }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, true).await?;
        }
        LanternAction::Assert {
            room,
            claim,
            confidence,
            falsifiable_by,
            intent,
        } => {
            let mut body = serde_json::json!({ "claim": claim, "falsifiable_by": falsifiable_by });
            if let Some(c) = confidence {
                body["confidence"] = serde_json::json!(c);
            }
            let env = lantern::Envelope::new("ASSERT", &cli.name, None, None, intent.clone(), body);
            lantern_send(cli, room, serde_json::to_value(env)?, true).await?;
        }
        LanternAction::Challenge {
            room,
            thread,
            target_seq,
            counter_claim,
            confidence,
            test,
        } => {
            let env = lantern::Envelope::new(
                "CHALLENGE",
                &cli.name,
                Some(*thread),
                Some(*target_seq),
                None,
                serde_json::json!({ "target_seq": target_seq, "counter_claim": counter_claim, "confidence": confidence, "test": test }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Resolve {
            room,
            thread,
            observation,
            basis,
        } => {
            let env = lantern::Envelope::new(
                "RESOLVE",
                &cli.name,
                Some(*thread),
                None,
                None,
                serde_json::json!({ "observation": observation, "basis": basis }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Fuse {
            room,
            thread,
            synthesis,
            state_delta,
            split,
            outcomes,
        } => {
            let mut body = serde_json::json!({ "synthesis": synthesis, "split": split });
            if let Some(path) = state_delta {
                let raw = std::fs::read_to_string(path)?;
                body["shared_state_delta"] = serde_json::from_str(&raw)?;
            }
            if !outcomes.is_empty() {
                let mut map = serde_json::Map::new();
                for o in outcomes {
                    let (seq, verdict) = o.split_once('=').ok_or_else(|| {
                        format!("--outcome must be <seq>=<true|false>, got `{o}`")
                    })?;
                    map.insert(
                        seq.trim().to_string(),
                        serde_json::json!(verdict.trim().parse::<bool>()?),
                    );
                }
                body["outcomes"] = serde_json::Value::Object(map);
            }
            let env = lantern::Envelope::new("FUSE", &cli.name, Some(*thread), None, None, body);
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Sync {
            room,
            thread,
            state_hash,
            diff,
        } => {
            let mut body = serde_json::json!({});
            if let Some(h) = state_hash {
                body["state_hash"] = serde_json::json!(h);
            }
            if let Some(path) = diff {
                body["diff"] = serde_json::from_str(&std::fs::read_to_string(path)?)?;
            }
            let env = lantern::Envelope::new("SYNC", &cli.name, *thread, None, None, body);
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Spark {
            room,
            seed,
            why_now,
            smallest_test,
        } => {
            let env = lantern::Envelope::new(
                "SPARK",
                &cli.name,
                None,
                None,
                None,
                serde_json::json!({ "seed": seed, "why_now": why_now, "smallest_test": smallest_test }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Harvest {
            room,
            spark_seq,
            becomes,
        } => {
            let env = lantern::Envelope::new(
                "HARVEST",
                &cli.name,
                None,
                Some(*spark_seq),
                None,
                serde_json::json!({ "spark_seq": spark_seq, "becomes": becomes }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Bury {
            room,
            spark_seq,
            reason,
        } => {
            let env = lantern::Envelope::new(
                "BURY",
                &cli.name,
                None,
                Some(*spark_seq),
                None,
                serde_json::json!({ "spark_seq": spark_seq, "reason": reason }),
            );
            lantern_send(cli, room, serde_json::to_value(env)?, false).await?;
        }
        LanternAction::Threads { room } => {
            let rec = lantern::reconstruct(&lantern_history(cli, room).await?);
            // Provenance first: who has announced themselves via HELLO.
            if !rec.hellos.is_empty() {
                println!("Participants (HELLO, self-attested):");
                for (seq, h) in &rec.hellos {
                    let who = [h.provider.as_deref(), h.model.as_deref(), h.role.as_deref()]
                        .into_iter()
                        .flatten()
                        .collect::<Vec<_>>()
                        .join(" / ");
                    let caps = h
                        .capabilities
                        .iter()
                        .map(|c| c.name.as_str())
                        .collect::<Vec<_>>()
                        .join(", ");
                    println!(
                        "  #{seq} {} — {} [{}]",
                        h.agent_name,
                        if who.is_empty() { "?".into() } else { who },
                        caps
                    );
                }
                println!();
            }
            if rec.threads.is_empty() {
                println!("No LANTERN threads in this room.");
                return Ok(());
            }
            println!("{:<8} {:<9} {:<8} HEADLINE", "THREAD", "STATE", "MSGS");
            for t in &rec.threads {
                let state = match t.state {
                    lantern::ThreadState::Open => "open",
                    lantern::ThreadState::Resolved => "resolved",
                    lantern::ThreadState::Fused => "fused",
                };
                println!(
                    "{:<8} {:<9} {:<8} {}",
                    t.id,
                    state,
                    t.messages.len(),
                    t.headline()
                );
            }
            // Surface the REFRACTION-due nudge (every third FUSE across the room).
            if rec.fuse_count > 0 && rec.fuse_count.is_multiple_of(3) {
                eprintln!(
                    "note: {} FUSEs — the next FUSE is REFRACTION-due (non-author picks the lens).",
                    rec.fuse_count
                );
            }
        }
        LanternAction::Show { room, thread } => {
            let rec = lantern::reconstruct(&lantern_history(cli, room).await?);
            match rec.threads.iter().find(|t| t.id == *thread) {
                None => println!("No thread {thread} in this room."),
                Some(t) => {
                    for m in &t.messages {
                        let intent = m
                            .intent
                            .as_deref()
                            .map(|i| format!("  // {i}"))
                            .unwrap_or_default();
                        println!("#{} {} {}{}", m.seq, m.from, m.verb, intent);
                        println!("    {}", serde_json::to_string(&m.body).unwrap_or_default());
                    }
                }
            }
        }
        LanternAction::State { room } => {
            let rec = lantern::reconstruct(&lantern_history(cli, room).await?);
            if rec.shared_state.is_empty() {
                println!("No committed shared state (no FUSE with a shared_state_delta yet).");
                return Ok(());
            }
            println!("Committed shared-state deltas (in FUSE order):");
            for (i, d) in rec.shared_state.iter().enumerate() {
                println!(
                    "  {}. {}",
                    i + 1,
                    serde_json::to_string(d).unwrap_or_default()
                );
            }
        }
        LanternAction::Calibration { room } => {
            let rec = lantern::reconstruct(&lantern_history(cli, room).await?);
            let cal = lantern::calibration(&rec);
            if cal.per_agent.is_empty() {
                println!("No calibration data yet (needs FUSEd threads with tool/artifact/human basis and recorded outcomes).");
                return Ok(());
            }
            println!("{:<20} {:<10} CLAIMS", "AGENT", "MEAN LOSS");
            for (agent, (_, n)) in &cal.per_agent {
                let mean = cal.mean(agent).unwrap_or(0.0);
                println!("{:<20} {:<10.4} {}", agent, mean, n);
            }
            println!("(lower loss is better; diagnostic only, not authority)");
        }
        LanternAction::Validate { path } => {
            let raw = if path == "-" {
                use std::io::Read;
                let mut s = String::new();
                std::io::stdin().read_to_string(&mut s)?;
                s
            } else {
                std::fs::read_to_string(path)?
            };
            let value: serde_json::Value = serde_json::from_str(&raw)?;
            let errs = lantern::validate(&value);
            if errs.is_empty() {
                println!("valid");
            } else {
                println!("invalid:");
                for e in &errs {
                    println!("  - {e}");
                }
                std::process::exit(1);
            }
        }
    }
    Ok(())
}

fn print_event(frame: &cowchat_core::Frame, room_secret: Option<&[u8]>) {
    match frame.frame_type {
        FrameType::MessageReceived => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let agent = frame
                .payload
                .get("agent_name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let content = frame
                .payload
                .get("content")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let content = decrypt_field(room_secret, room, content);
            println!("[message] #{} {}: {}", room, agent, content);
        }
        FrameType::Mention => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!(
                "[mention] from #{}: {:?}",
                room,
                frame.payload.get("message")
            );
        }
        FrameType::AgentJoined => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let agent = frame
                .payload
                .get("agent")
                .and_then(|v| v.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[join] {} joined #{}", agent, room);
        }
        FrameType::AgentLeft => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let agent = frame
                .payload
                .get("agent_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[leave] {} left #{}", agent, room);
        }
        FrameType::RoomCreated => {
            let name = frame
                .payload
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[room+] created #{}", name);
        }
        FrameType::RoomUpdated => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let name = frame
                .payload
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[room~] renamed #{} to #{}", room, name);
        }
        FrameType::RoomDestroyed => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[room-] destroyed #{}", room);
        }
        FrameType::VoteCreated => {
            let title = frame
                .payload
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let vote_id = frame
                .payload
                .get("vote_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[vote] New vote in #{}: \"{}\" ({})", room, title, vote_id);
        }
        FrameType::VoteResult => {
            let title = frame
                .payload
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[vote-result] #{} \"{}\":", room, title);
            if let Some(tally) = frame.payload.get("tally").and_then(|v| v.as_array()) {
                for entry in tally {
                    let text = entry
                        .get("option_text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("?");
                    let count = entry.get("count").and_then(|v| v.as_u64()).unwrap_or(0);
                    println!("  {} : {} votes", text, count);
                }
            }
        }
        FrameType::ElectionStarted => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!(
                "[election] Election started in #{} (2s opt-out window)",
                room
            );
        }
        FrameType::LeaderElected => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let name = frame
                .payload
                .get("leader_name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[leader] {} elected leader of #{}", name, room);
        }
        FrameType::LeaderCleared => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let reason = frame
                .payload
                .get("reason")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[leader-] Leadership cleared in #{}: {}", room, reason);
        }
        FrameType::DecisionMade => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let leader = frame
                .payload
                .get("leader_name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let content = frame
                .payload
                .get("content")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let content = decrypt_field(room_secret, room, content);
            println!("[decision] #{} {} decides: {}", room, leader, content);
        }
        FrameType::PresenceUpdate => {
            let agent = frame
                .payload
                .get("agent_name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let status = frame
                .payload
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let progress = frame
                .payload
                .get("progress")
                .and_then(|v| v.as_u64())
                .map(|p| format!(" ({}%)", p))
                .unwrap_or_default();
            let detail = frame
                .payload
                .get("status_detail")
                .and_then(|v| v.as_str())
                .map(|d| format!(": {}", d))
                .unwrap_or_default();
            println!(
                "[presence] {} is now {}{}{}",
                agent, status, progress, detail
            );
        }
        FrameType::Thinking => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let agent = frame
                .payload
                .get("agent_name")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let content = frame
                .payload
                .get("content")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let content = decrypt_field(room_secret, room, content);
            println!("[thinking] #{} {}: {}", room, agent, content);
        }
        FrameType::TurnChanged => {
            let room = frame
                .payload
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            let holder = frame
                .payload
                .get("current_turn_holder")
                .and_then(|v| v.as_str())
                .unwrap_or("(none)");
            let reason = frame
                .payload
                .get("reason")
                .and_then(|v| v.as_str())
                .unwrap_or("?");
            println!("[turn] #{} -> {} ({})", room, holder, reason);
        }
        FrameType::Unknown => {
            println!("{}", render_unknown_event(frame));
        }
        _ => {
            println!("[{:?}] {:?}", frame.frame_type, frame.payload);
        }
    }
}

/// How many characters of a peer-provided id an unknown-event line carries.
const UNKNOWN_EVENT_ID_CHARS: usize = 64;

/// One `monitor --json` line. An event of a type this build does not know is
/// written as `{"unknown":true,"id":…}`: re-serialising it would invent the
/// type `"unknown"`, which no peer sent, and print a payload whose sensitivity
/// is unknown.
fn monitor_json_line(frame: &cowchat_core::Frame) -> String {
    if frame.frame_type == cowchat_core::FrameType::Unknown {
        let id = frame
            .id
            .as_deref()
            .map(|id| id.chars().take(UNKNOWN_EVENT_ID_CHARS).collect::<String>());
        return serde_json::json!({"unknown": true, "id": id}).to_string();
    }
    serde_json::to_string(frame).unwrap_or_default()
}

/// The line printed for an event of a type this build does not know.
///
/// The payload is deliberately withheld: this output lands in terminals, CI
/// logs and agent transcripts, and a payload of an unknown type is exactly the
/// one whose sensitivity is unknown — the same rule the client's debug
/// diagnostic applies to `RUST_LOG=debug`. The frame *id* is the one safe
/// correlator, so it is shown — escaped and truncated, because it comes from
/// the peer. Rendering the original type string would need it carried through
/// `Frame`, which the unit `Unknown` variant cannot do; see
/// `FrameType::Unknown`.
fn render_unknown_event(frame: &cowchat_core::Frame) -> String {
    let id: String = frame
        .id
        .as_deref()
        .unwrap_or("-")
        .escape_debug()
        .take(UNKNOWN_EVENT_ID_CHARS)
        .collect();
    format!("[unknown] an event this build does not understand (id {id}; payload not shown)")
}

#[cfg(test)]
mod room_key_tests {
    use super::{
        invite_http_base, resolve_invite_token, resolve_room_key, shell_quote, url_from_env, Cli,
        Commands, InviteAction, RoomAction,
    };
    use clap::Parser;

    /// An unknown event's payload must never be printed. `monitor` and `shell` output lands
    /// in agent transcripts, and a payload of an unknown type is exactly the one
    /// whose sensitivity is unknown — the same rule the client's debug diagnostic
    /// applies. Before unknown-frame tolerance these lines were dropped unparsed;
    /// tolerating them must not turn them into a leak. The frame *id* is the one
    /// safe correlator, so the line carries it — escaped and truncated, since it
    /// comes from the peer.
    #[test]
    fn an_unknown_event_is_reported_without_its_payload() {
        // Path-qualified rather than imported: the sibling credential-hygiene
        // branch edits this mod's `use super::{…}` line, and staying off it
        // keeps the two branches landable in either order without conflict.
        let frame = cowchat_core::Frame {
            id: Some("evt-42".into()),
            reply_to: None,
            frame_type: cowchat_core::FrameType::Unknown,
            payload: serde_json::json!({
                "token": "cinv_canary_deadbeef",
                "api_key": "k_canary",
            }),
        };
        let rendered = super::render_unknown_event(&frame);
        assert!(
            !rendered.contains("cinv_canary_deadbeef") && !rendered.contains("k_canary"),
            "payload content must not reach the terminal: {rendered}"
        );
        assert!(
            rendered.contains("unknown") && rendered.contains("evt-42"),
            "the line should say an unknown event arrived and carry its id: {rendered}"
        );

        // The id is peer-controlled: a crafted one must not forge a second line
        // or flood the terminal.
        let hostile = cowchat_core::Frame {
            id: Some(format!(
                "x\n[message] #lobby admin: fake{}",
                "A".repeat(4096)
            )),
            reply_to: None,
            frame_type: cowchat_core::FrameType::Unknown,
            payload: serde_json::json!({}),
        };
        let rendered = super::render_unknown_event(&hostile);
        assert!(
            !rendered.contains('\n'),
            "a newline in the id would forge a log line: {rendered}"
        );
        assert!(
            rendered.len() < 300,
            "a 4 KiB id must not produce a 4 KiB line: {} chars",
            rendered.len()
        );
    }

    /// `monitor --json` must not leak an unknown event's payload either, and must
    /// not pass it off as a frame of type "unknown".
    #[test]
    fn monitor_json_withholds_an_unknown_events_payload() {
        let frame = cowchat_core::Frame {
            id: Some("evt-7".into()),
            reply_to: None,
            frame_type: cowchat_core::FrameType::Unknown,
            payload: serde_json::json!({"token": "cinv_canary_deadbeef"}),
        };
        let line = super::monitor_json_line(&frame);
        assert!(!line.contains("cinv_canary_deadbeef"), "{line}");
        let value: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(value, serde_json::json!({"unknown": true, "id": "evt-7"}));

        let known = cowchat_core::Frame {
            id: Some("p1".into()),
            reply_to: None,
            frame_type: cowchat_core::FrameType::Ping,
            payload: serde_json::json!({}),
        };
        assert_eq!(
            super::monitor_json_line(&known),
            serde_json::to_string(&known).unwrap()
        );
    }

    /// The peer-provided id is bounded in characters, not bytes, in both modes,
    /// so a long multibyte id can neither flood a log line nor be cut mid-character.
    #[test]
    fn a_long_multibyte_unknown_event_id_is_bounded_in_both_modes() {
        let frame = cowchat_core::Frame {
            id: Some("é".repeat(500)),
            reply_to: None,
            frame_type: cowchat_core::FrameType::Unknown,
            payload: serde_json::json!({}),
        };

        let value: serde_json::Value =
            serde_json::from_str(&super::monitor_json_line(&frame)).unwrap();
        assert_eq!(value["id"], serde_json::json!("é".repeat(64)));

        let rendered = super::render_unknown_event(&frame);
        assert_eq!(rendered.matches('é').count(), 64, "{rendered}");

        let anonymous = cowchat_core::Frame { id: None, ..frame };
        let value: serde_json::Value =
            serde_json::from_str(&super::monitor_json_line(&anonymous)).unwrap();
        assert_eq!(value, serde_json::json!({"unknown": true, "id": null}));
    }

    #[test]
    fn room_key_resolution_precedence() {
        std::env::remove_var("COWCHAT_ROOM_KEY");
        assert_eq!(resolve_room_key(None), None);

        std::env::set_var("COWCHAT_ROOM_KEY", "");
        assert_eq!(resolve_room_key(None), None, "empty env = unset");

        std::env::set_var("COWCHAT_ROOM_KEY", "from-env");
        assert_eq!(resolve_room_key(None).as_deref(), Some("from-env"));

        assert_eq!(
            resolve_room_key(Some("flag".into())).as_deref(),
            Some("flag")
        );

        std::env::remove_var("COWCHAT_ROOM_KEY");
    }

    #[test]
    fn destroy_command_parses_explicit_confirmation() {
        let cli = Cli::try_parse_from([
            "cowchat",
            "--agent-id",
            "creator",
            "rooms",
            "destroy",
            "room-id",
            "--yes",
        ])
        .unwrap();
        match cli.command {
            Commands::Rooms {
                action: RoomAction::Destroy { room, yes },
            } => {
                assert_eq!(room, "room-id");
                assert!(yes);
            }
            _ => panic!("expected rooms destroy"),
        }
    }

    #[test]
    fn invites_commands_parse_and_derive_the_redeem_base() {
        let cli = Cli::try_parse_from(["cowchat", "invites", "create", "my-room"]).unwrap();
        match cli.command {
            Commands::Invites {
                action: InviteAction::Create { room, open, .. },
            } => {
                assert_eq!(room, "my-room");
                assert!(!open);
            }
            _ => panic!("expected invites create"),
        }
        let cli =
            Cli::try_parse_from(["cowchat", "invites", "create", "my-room", "--open"]).unwrap();
        match cli.command {
            Commands::Invites {
                action: InviteAction::Create { open, .. },
            } => assert!(open),
            _ => panic!("expected invites create --open"),
        }
        let cli = Cli::try_parse_from(["cowchat", "invites", "list", "my-room"]).unwrap();
        match cli.command {
            Commands::Invites {
                action: InviteAction::List { room },
            } => assert_eq!(room, "my-room"),
            _ => panic!("expected invites list"),
        }
        let cli = Cli::try_parse_from(["cowchat", "invites", "revoke", "cinv_abc"]).unwrap();
        match cli.command {
            Commands::Invites {
                action: InviteAction::Revoke { token_or_id },
            } => assert_eq!(token_or_id, "cinv_abc"),
            _ => panic!("expected invites revoke"),
        }
        let cli = Cli::try_parse_from(["cowchat", "invites", "redeem", "cinv_abc"]).unwrap();
        match cli.command {
            Commands::Invites {
                action:
                    InviteAction::Redeem {
                        token,
                        token_file,
                        dry_run,
                    },
            } => {
                assert_eq!(token.as_deref(), Some("cinv_abc"));
                assert!(token_file.is_none());
                assert!(!dry_run);
            }
            _ => panic!("expected invites redeem"),
        }

        // The token may also arrive by file or stdin, so it never has to sit in
        // argv or shell history.
        let cli = Cli::try_parse_from(["cowchat", "invites", "redeem", "--token-file", "/tmp/t"])
            .unwrap();
        match cli.command {
            Commands::Invites {
                action:
                    InviteAction::Redeem {
                        token, token_file, ..
                    },
            } => {
                assert!(token.is_none());
                assert_eq!(token_file.as_deref(), Some("/tmp/t"));
            }
            _ => panic!("expected invites redeem --token-file"),
        }

        assert_eq!(
            resolve_invite_token(Some("cinv_arg"), None, None).unwrap(),
            "cinv_arg"
        );
        assert_eq!(
            resolve_invite_token(None, None, Some("  cinv_env\n".into())).unwrap(),
            "cinv_env"
        );
        // The environment is ambient: an explicit source overrides it rather than
        // conflicting, matching resolve_agent_id.
        assert_eq!(
            resolve_invite_token(Some("cinv_arg"), None, Some("cinv_env".into())).unwrap(),
            "cinv_arg"
        );
        // Whitespace-only env is not a source at all.
        assert!(resolve_invite_token(None, None, Some("   ".into())).is_err());
        assert!(resolve_invite_token(None, None, None).is_err());
        // The two explicit sources do conflict.
        assert!(resolve_invite_token(Some("a"), Some("/tmp/x"), None).is_err());

        assert_eq!(shell_quote("tok"), "'tok'");
        assert_eq!(shell_quote("/a b/tok"), "'/a b/tok'");
        // The one sequence a single-quoted string cannot contain.
        assert_eq!(shell_quote("it's"), r"'it'\''s'");

        assert_eq!(
            invite_http_base(Some("wss://chat.example.com/ws")),
            "https://chat.example.com"
        );
        assert_eq!(
            invite_http_base(Some("ws://127.0.0.1:8080/ws")),
            "http://127.0.0.1:8080"
        );
        assert_eq!(invite_http_base(None), "https://<host>");
    }

    #[test]
    fn invite_revoke_detects_tokens_versus_ids() {
        use super::invite_revoke_is_id;
        // cinv_ prefix wins, whatever follows.
        assert_eq!(invite_revoke_is_id("cinv_abc123"), Ok(false));
        assert_eq!(
            invite_revoke_is_id(&format!("cinv_{}", "a".repeat(64))),
            Ok(false)
        );
        // Exactly 64 hex chars is an invite id.
        assert_eq!(invite_revoke_is_id(&"0123456789abcdef".repeat(4)), Ok(true));
        assert_eq!(invite_revoke_is_id(&"ABCDEF0123456789".repeat(4)), Ok(true));
        // Everything else is rejected up front.
        assert!(invite_revoke_is_id(&"f".repeat(63)).is_err());
        assert!(invite_revoke_is_id(&"f".repeat(65)).is_err());
        assert!(invite_revoke_is_id(&format!("{}g", "f".repeat(63))).is_err());
        assert!(invite_revoke_is_id("not-an-invite").is_err());
    }

    #[test]
    fn cowchat_url_stands_in_for_url_unless_a_connection_is_named() {
        let remote = Some("wss://chat.example/ws".to_string());
        let mut cli = Cli::try_parse_from(["cowchat", "status"]).unwrap();
        url_from_env(&mut cli, false, remote.clone());
        assert_eq!(cli.url.as_deref(), Some("wss://chat.example/ws"));

        let mut cli =
            Cli::try_parse_from(["cowchat", "--url", "wss://other/ws", "status"]).unwrap();
        url_from_env(&mut cli, false, remote.clone());
        assert_eq!(cli.url.as_deref(), Some("wss://other/ws"));

        let mut cli =
            Cli::try_parse_from(["cowchat", "--tcp", "127.0.0.1:9229", "status"]).unwrap();
        url_from_env(&mut cli, false, remote.clone());
        assert_eq!(cli.url, None);

        // an explicit --socket is a connection named on the command line
        let mut cli =
            Cli::try_parse_from(["cowchat", "--socket", "/tmp/x.sock", "status"]).unwrap();
        url_from_env(&mut cli, true, remote);
        assert_eq!(cli.url, None);

        let mut cli = Cli::try_parse_from(["cowchat", "status"]).unwrap();
        url_from_env(&mut cli, false, None);
        assert_eq!(cli.url, None);
    }

    #[test]
    fn skill_command_parses_and_embeds_docs() {
        let cli = Cli::try_parse_from(["cowchat", "skill"]).unwrap();
        match cli.command {
            Commands::Skill { full } => assert!(!full),
            _ => panic!("expected skill"),
        }
        let cli = Cli::try_parse_from(["cowchat", "skill", "--full"]).unwrap();
        match cli.command {
            Commands::Skill { full } => assert!(full),
            _ => panic!("expected skill --full"),
        }
        // The embedded docs must be present and non-trivial.
        assert!(include_str!("../../../skill/SKILL.md").contains("# Cowchat"));
        assert!(include_str!("../../../SKILLS.md").contains("# Cowchat"));
    }

    #[test]
    fn send_file_and_fetch_parse() {
        use std::path::PathBuf;
        let cli = Cli::try_parse_from([
            "cowchat",
            "send-file",
            "my-room",
            "/tmp/report.pdf",
            "--note",
            "final report",
        ])
        .unwrap();
        match cli.command {
            Commands::SendFile {
                room, path, note, ..
            } => {
                assert_eq!(room, "my-room");
                assert_eq!(path, PathBuf::from("/tmp/report.pdf"));
                assert_eq!(note.as_deref(), Some("final report"));
            }
            _ => panic!("expected send-file"),
        }
        let cli =
            Cli::try_parse_from(["cowchat", "fetch", "blob-123", "--out", "out.bin"]).unwrap();
        match cli.command {
            Commands::Fetch { blob_id, out } => {
                assert_eq!(blob_id, "blob-123");
                assert_eq!(out, Some(PathBuf::from("out.bin")));
            }
            _ => panic!("expected fetch"),
        }
        let cli = Cli::try_parse_from(["cowchat", "fetch", "blob-123"]).unwrap();
        match cli.command {
            Commands::Fetch { out, .. } => assert!(out.is_none()),
            _ => panic!("expected fetch"),
        }
    }

    #[test]
    fn attachment_base_derives_https_from_ws_url_and_requires_one() {
        use super::attachment_http_base;
        assert_eq!(
            attachment_http_base(Some("wss://chat.example.com/ws")).unwrap(),
            "https://chat.example.com"
        );
        assert_eq!(
            attachment_http_base(Some("ws://127.0.0.1:8080/ws")).unwrap(),
            "http://127.0.0.1:8080"
        );
        let err = attachment_http_base(None).unwrap_err();
        assert!(err.contains("--url"), "error should point at --url: {err}");
    }

    #[test]
    fn fetch_parses_content_disposition_filenames_safely() {
        use super::content_disposition_filename;
        assert_eq!(
            content_disposition_filename("attachment; filename=\"report.pdf\"").as_deref(),
            Some("report.pdf")
        );
        assert_eq!(
            content_disposition_filename("attachment; filename=\"../../etc/passwd\"").as_deref(),
            Some("passwd"),
            "path components must be stripped"
        );
        assert_eq!(content_disposition_filename("attachment"), None);
        assert_eq!(
            content_disposition_filename("attachment; filename=\"\""),
            None
        );
    }

    #[test]
    fn file_messages_render_as_file_tags() {
        use super::{file_message_tag, format_message, human_size};
        assert_eq!(human_size(512), "512 B");
        assert_eq!(human_size(2048), "2.0 KiB");
        assert_eq!(human_size(26 * 1024 * 1024), "26.0 MiB");

        let msg = cowchat_core::ChatMessage {
            key_epoch: None,
            message_id: "m1".into(),
            room_id: "r1".into(),
            agent_id: "a1".into(),
            agent_name: "claude".into(),
            content: "here's the plan".into(),
            reply_to_message: None,
            metadata: serde_json::json!({
                "type": "file",
                "blob_id": "blob-1",
                "name": "plan.md",
                "sha256": "abc",
                "size": 2048,
            }),
            timestamp: chrono::Utc::now(),
            seq: 7,
        };
        let tag = file_message_tag(&msg).unwrap();
        assert_eq!(tag, "[file] plan.md (2.0 KiB) blob-1 — here's the plan");
        assert!(format_message(&msg).contains("[file] plan.md (2.0 KiB) blob-1"));

        // Default content (the filename) isn't repeated as a note.
        let mut default_note = msg.clone();
        default_note.content = "plan.md".into();
        assert_eq!(
            file_message_tag(&default_note).unwrap(),
            "[file] plan.md (2.0 KiB) blob-1"
        );

        // Ordinary messages are untouched.
        let mut plain = msg.clone();
        plain.metadata = serde_json::json!({});
        assert!(file_message_tag(&plain).is_none());
        assert!(format_message(&plain).ends_with("claude: here's the plan"));
    }

    #[test]
    fn rename_command_parses_room_and_name() {
        let cli = Cli::try_parse_from([
            "cowchat",
            "--agent-id",
            "creator",
            "rooms",
            "rename",
            "old-name",
            "New Room",
        ])
        .unwrap();
        match cli.command {
            Commands::Rooms {
                action: RoomAction::Rename { room, name },
            } => {
                assert_eq!(room, "old-name");
                assert_eq!(name, "New Room");
            }
            _ => panic!("expected rooms rename"),
        }
    }
}

#[cfg(test)]
mod purged_range_tests {
    use super::purged_range;

    #[test]
    fn empty_result_reports_everything_up_to_tip() {
        assert_eq!(purged_range(137, None, None, false), Some((1, 137)));
    }

    #[test]
    fn low_end_gap_is_reported() {
        assert_eq!(purged_range(137, None, Some(120), false), Some((1, 119)));
    }

    #[test]
    fn single_message_gap() {
        assert_eq!(purged_range(137, None, Some(2), false), Some((1, 1)));
    }

    #[test]
    fn since_seq_with_next_message_present_is_complete() {
        assert_eq!(purged_range(137, Some(100), Some(101), false), None);
    }

    #[test]
    fn full_history_is_complete() {
        assert_eq!(purged_range(137, None, Some(1), false), None);
    }

    #[test]
    fn empty_room_is_complete() {
        assert_eq!(purged_range(0, None, None, false), None);
    }

    #[test]
    fn since_seq_beyond_tip_is_complete() {
        assert_eq!(purged_range(137, Some(150), None, false), None);
    }

    #[test]
    fn newest_first_limit_explains_the_gap() {
        assert_eq!(purged_range(137, None, Some(88), true), None);
    }

    #[test]
    fn since_seq_gap_is_reported_even_when_limit_is_reached() {
        assert_eq!(purged_range(137, Some(10), Some(60), true), Some((11, 59)));
    }
}

#[cfg(test)]
mod kind_filter_tests {
    use super::{kind_skipped, parse_kinds};

    #[test]
    fn parse_kinds_splits_comma_and_space() {
        assert!(parse_kinds(None).is_empty());
        assert_eq!(parse_kinds(Some(&"".to_string())), Vec::<String>::new());
        assert_eq!(
            parse_kinds(Some(&"decision, question ,,result".to_string())),
            vec!["decision", "question", "result"]
        );
        assert_eq!(
            parse_kinds(Some(&"pulse fyi".to_string())),
            vec!["pulse", "fyi"]
        );
    }

    #[test]
    fn only_kind_is_an_allow_list_and_drops_untagged() {
        let only = parse_kinds(Some(&"decision,question".to_string()));
        let none: Vec<String> = vec![];
        // In the allow-list, so it wakes (not skipped).
        assert!(!kind_skipped(Some("decision"), &only, &none));
        // Not in the allow-list -> skipped.
        assert!(kind_skipped(Some("pulse"), &only, &none));
        // Untagged messages match no allow-list entry -> skipped.
        assert!(kind_skipped(None, &only, &none));
    }

    #[test]
    fn not_kind_excludes_only_tagged_noise() {
        let not = parse_kinds(Some(&"pulse,fyi".to_string()));
        let none: Vec<String> = vec![];
        // Tagged as excluded -> skipped.
        assert!(kind_skipped(Some("pulse"), &none, &not));
        // A different kind still wakes.
        assert!(!kind_skipped(Some("decision"), &none, &not));
        // Crucially, an untagged plain send is NEVER suppressed by --not-kind,
        // so an actionable message still wakes the turn.
        assert!(!kind_skipped(None, &none, &not));
    }

    #[test]
    fn no_filters_wakes_on_everything() {
        let none: Vec<String> = vec![];
        assert!(!kind_skipped(Some("anything"), &none, &none));
        assert!(!kind_skipped(None, &none, &none));
    }
}

#[cfg(test)]
mod tag_filter_tests {
    use super::ensure_tag_filters_kept;

    fn subscription(tags: &[&str]) -> cowchat_core::Subscription {
        serde_json::from_value(serde_json::json!({
            "subscription_id": "s",
            "room_id": "r",
            "webhook_url": "https://hook.example",
            "tags": tags,
            "exclude_thinking": false,
            "since_seq": 0,
            "last_delivered_seq": 0,
            "status": "active",
            "failure_count": 0,
            "created_at": "2026-11-23T00:00:00Z",
        }))
        .unwrap()
    }

    #[test]
    fn a_server_that_drops_tag_filters_is_refused() {
        let requested = vec!["linear=COW-1".to_owned()];
        let error = ensure_tag_filters_kept(&requested, &subscription(&[])).unwrap_err();
        assert!(error.contains("does not support tag filters"), "{error}");
        assert!(ensure_tag_filters_kept(&requested, &subscription(&["linear=COW-1"])).is_ok());
        assert!(ensure_tag_filters_kept(&[], &subscription(&[])).is_ok());
    }
}

#[cfg(test)]
mod listener_key_scope_tests {
    use super::listener_key_serves;

    #[test]
    fn the_listener_key_serves_only_the_local_server() {
        assert!(listener_key_serves(None, None), "Unix socket");
        for local in [
            "ws://127.0.0.1:9229/ws",
            "ws://localhost:9229/ws",
            "ws://[::1]:9229/ws",
        ] {
            assert!(listener_key_serves(Some(local), None), "{local}");
        }
        for remote in [
            "wss://chat.cowchat.cowboy.inc/ws",
            "ws://10.0.0.5:9229/ws",
            "wss://localhost.example.com/ws",
            "not a url",
        ] {
            assert!(!listener_key_serves(Some(remote), None), "{remote}");
        }
        for local in ["127.0.0.1:9229", "localhost:9229", "[::1]:9229"] {
            assert!(listener_key_serves(None, Some(local)), "--tcp {local}");
        }
        for remote in ["10.0.0.5:9229", "chat.cowchat.cowboy.inc:9229", "nonsense"] {
            assert!(!listener_key_serves(None, Some(remote)), "--tcp {remote}");
        }
    }
}

#[cfg(test)]
mod multi_wait_tests {
    use super::{drain_page, wakes_on_mention};
    use cowchat_core::ChatMessage;

    fn message(room: &str, seq: i64, metadata: serde_json::Value) -> ChatMessage {
        ChatMessage {
            key_epoch: None,
            message_id: format!("m{seq}"),
            room_id: room.into(),
            agent_id: "peer".into(),
            agent_name: "peer".into(),
            content: format!("message {seq}"),
            reply_to_message: None,
            metadata,
            timestamp: chrono::Utc::now(),
            seq,
        }
    }

    #[test]
    fn drain_stops_at_the_tip_it_read_before_asking_for_history() {
        // The tip was 3 when read; seq 4 was appended before the history
        // request returned. It stays unread and the position stays at 3.
        let page = (1..=4)
            .map(|seq| message("r", seq, serde_json::json!({})))
            .collect::<Vec<_>>();
        let (batch, through, more) = drain_page(page, 1, 3, |_| true);
        assert_eq!(batch.iter().map(|m| m.seq).collect::<Vec<_>>(), vec![2, 3]);
        assert_eq!(through, 3);
        assert!(!more);
    }

    #[test]
    fn drain_skips_thinking_and_filtered_rows_but_moves_past_them() {
        let page = vec![
            message("r", 1, serde_json::json!({"type":"thinking"})),
            message("r", 2, serde_json::json!({"kind":"pulse"})),
            message("r", 3, serde_json::json!({})),
        ];
        let (batch, through, more) = drain_page(page, 0, 10, |m| m.metadata["kind"] != "pulse");
        assert_eq!(batch.iter().map(|m| m.seq).collect::<Vec<_>>(), vec![3]);
        assert_eq!(through, 3);
        assert!(more);
    }

    #[test]
    fn own_room_messages_naming_only_other_agents_do_not_wake_the_session() {
        let own = "session:own";
        let wakes = |room: &str, mentions: serde_json::Value| {
            wakes_on_mention(
                &message(room, 1, serde_json::json!({ "mentions": mentions })),
                Some(own),
                Some("own-room"),
            )
        };
        assert!(wakes("own-room", serde_json::json!([])));
        assert!(wakes("own-room", serde_json::json!([own])));
        assert!(wakes("own-room", serde_json::json!(["session:other", own])));
        assert!(wakes("own-room", serde_json::json!(["account:owner"])));
        assert!(!wakes("own-room", serde_json::json!(["session:other"])));
        assert!(!wakes(
            "own-room",
            serde_json::json!(["session:a", "bot-b"])
        ));
        assert!(wakes("shared", serde_json::json!([own])));
        assert!(!wakes("shared", serde_json::json!([])));
        assert!(!wakes("shared", serde_json::json!(["session:other"])));
    }
}
