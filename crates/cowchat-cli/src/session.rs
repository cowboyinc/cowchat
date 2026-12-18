use super::{default_data_dir, hosted_restart_keys, load_key, wake, Cli};
use clap::Subcommand;
use cowchat_core::ChatMessage;
use serde::{Deserialize, Serialize};
use std::{fs, io::Write, path::PathBuf};

#[derive(Deserialize)]
struct CodexMapping {
    id: String,
    /// None once the session has ended; the hook keeps the mapping so a
    /// resumed thread restarts the same session ID.
    session_file: Option<PathBuf>,
    #[serde(default)]
    ended: bool,
}

/// The session ended, was revoked, or its token file is gone. A waiter stops
/// on this instead of retrying.
#[derive(Debug)]
pub(crate) struct SessionGone(pub String);

impl std::fmt::Display for SessionGone {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for SessionGone {}

pub(crate) fn is_gone(error: &(dyn std::error::Error + 'static)) -> bool {
    error.downcast_ref::<SessionGone>().is_some()
}

/// The exit code of `wait` and `session heartbeat` once the session is over:
/// the server refused to restart it, or its session file is gone. A listener
/// stops on it instead of reading the error text.
pub(crate) const OVER_EXIT_CODE: i32 = 4;

/// The session is over, so a waiter or heartbeat stops for good.
#[derive(Debug)]
pub(crate) struct SessionOver(String);

impl std::fmt::Display for SessionOver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "session ended or revoked: {}", self.0)
    }
}

impl std::error::Error for SessionOver {}

pub(crate) fn over(error: &dyn std::fmt::Display) -> Box<dyn std::error::Error> {
    Box::new(SessionOver(error.to_string()))
}

/// The exit code of a session-wake command against a server without session
/// wake, such as 0.9.16. A listener runs the mentions-only waiter instead.
pub(crate) const NO_WAKE_EXIT_CODE: i32 = 5;

/// The server answered, but as one without session wake. Trying again
/// can't change that, so a waiter stops instead of backing off.
#[derive(Debug)]
pub(crate) struct NoSessionWake(pub &'static str);

impl std::fmt::Display for NoSessionWake {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "this server has no session wake: {}", self.0)
    }
}

impl std::error::Error for NoSessionWake {}

/// A 401 or 404 from a session route means the server no longer knows this
/// session's token.
fn gone_status(status: reqwest::StatusCode) -> bool {
    status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::NOT_FOUND
}

fn checked(
    response: reqwest::Response,
    what: &str,
) -> Result<reqwest::Response, Box<dyn std::error::Error>> {
    let status = response.status();
    if status.is_success() {
        Ok(response)
    } else if gone_status(status) {
        Err(Box::new(SessionGone(format!("{what} failed: {status}"))))
    } else {
        Err(format!("{what} failed: {status}").into())
    }
}

pub(crate) fn codex_binding() -> Option<(String, PathBuf)> {
    let thread = std::env::var("CODEX_SESSION_ID").ok()?;
    let thread = uuid::Uuid::parse_str(&thread).ok()?.to_string();
    let directory = default_data_dir().join("codex-sessions");
    codex_binding_in(&directory, &thread)
}

fn codex_binding_in(directory: &std::path::Path, thread: &str) -> Option<(String, PathBuf)> {
    use hmac::{Hmac, Mac};
    use sha2::Sha256;
    let secret_path = directory.join(".index-key");
    let key = fs::read(&secret_path).ok()?;
    if key.len() != 32 || !private_file(&secret_path) {
        return None;
    }
    let mut mac = Hmac::<Sha256>::new_from_slice(&key).ok()?;
    mac.update(thread.as_bytes());
    let path = directory.join(format!("{}.json", hex::encode(mac.finalize().into_bytes())));
    if !private_file(&path) {
        return None;
    }
    let record: CodexMapping = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    validate_id(&record.id).ok()?;
    if record.ended {
        return None;
    }
    Some((record.id, record.session_file?))
}

fn private_file(path: &std::path::Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return false;
        }
    }
    true
}

#[derive(Subcommand)]
pub(crate) enum SessionAction {
    /// Mint a session room and save its private operating token on this machine.
    Start {
        #[arg(long)]
        id: Option<String>,
        #[arg(long)]
        harness: String,
        #[arg(long)]
        folder: String,
        #[arg(long, default_value = "main")]
        branch: String,
        /// Initial wake choice in shared rooms. Defaults to mentions.
        #[arg(long)]
        wake: Option<wake::Mode>,
        /// Roundup interval in minutes (15, 30 or 60). Defaults to 60.
        #[arg(long, requires = "wake")]
        roundup_minutes: Option<u8>,
    },
    /// End a session and discard its local token.
    End { id: String },
    /// Renew a session while its agent is idle at a prompt.
    Heartbeat {
        id: String,
        /// Renew the current token only. Stop if the server refused it.
        #[arg(long)]
        no_restart: bool,
    },
    /// Inspect the bound session's wake choice and unread batches, or lower its rate.
    Wake {
        #[command(subcommand)]
        action: Option<wake::Action>,
    },
    /// Read a room as the session its hook bound here. Takes no connection,
    /// key or identity flags.
    Read {
        /// Room ID or name
        #[arg(required_unless_present = "wake")]
        room: Option<String>,
        /// Read the next 20 messages from this wake.
        #[arg(long, conflicts_with_all = ["room", "seq", "since_seq", "limit"])]
        wake: Option<uuid::Uuid>,
        /// Read only the message at this positive sequence
        #[arg(long, conflicts_with_all = ["since_seq", "limit"], value_parser = clap::value_parser!(i64).range(1..))]
        seq: Option<i64>,
        /// Only messages with a sequence above this one
        #[arg(long, value_parser = clap::value_parser!(i64).range(0..))]
        since_seq: Option<i64>,
        /// Number of messages
        #[arg(long, default_value = "50", value_parser = clap::value_parser!(u32).range(1..))]
        limit: u32,
    },
    /// Answer in a room as the session its hook bound here. Takes no
    /// connection, key or identity flags, and no files.
    Reply {
        /// Room ID or name
        room: String,
        /// Message text
        text: String,
        /// Mention an agent by its ID, or a person as `account:<id>` (repeatable)
        #[arg(long = "mention")]
        mentions: Vec<String>,
    },
}

impl SessionAction {
    fn binding_only(&self) -> bool {
        matches!(
            self,
            Self::Read { .. } | Self::Reply { .. } | Self::Wake { .. }
        )
    }
}

/// Refuses every global flag on a bound session command, before any
/// of them is acted on. These commands take the server and the identity only
/// from the session's own binding, so a woken agent can't point them at
/// another server or credential. The flags come from the CLI's own
/// definition, so a global flag added later is refused too.
pub(crate) fn refuse_flags(
    action: &SessionAction,
    matches: &clap::ArgMatches,
) -> Result<(), Box<dyn std::error::Error>> {
    if !action.binding_only() {
        return Ok(());
    }
    let command = <Cli as clap::CommandFactory>::command();
    for arg in command.get_arguments().filter(|arg| arg.is_global_set()) {
        let id = arg.get_id().as_str();
        if matches.value_source(id) == Some(clap::parser::ValueSource::CommandLine) {
            let flag = arg.get_long().unwrap_or(id);
            return Err(format!(
                "`session read`, `session reply` and `session wake` take no --{flag} because they use the session bound here"
            )
            .into());
        }
    }
    Ok(())
}

#[derive(Clone, Deserialize, Serialize)]
pub(crate) struct SessionRecord {
    pub url: String,
    pub id: String,
    pub name: String,
    pub harness: String,
    pub folder: String,
    pub branch: String,
    pub room_id: String,
    pub room_name: String,
    pub session_token: String,
}

impl SessionRecord {
    pub(crate) fn capabilities(&self) -> Vec<String> {
        vec![format!(
            "cowchat.session.v1:{}",
            serde_json::json!({"harness":self.harness,"folder":self.folder,"branch":self.branch})
        )]
    }
}

fn validate_id(id: &str) -> Result<(), Box<dyn std::error::Error>> {
    let suffix = id.strip_prefix("session:").ok_or("invalid session ID")?;
    uuid::Uuid::parse_str(suffix)?;
    Ok(())
}

pub(crate) fn load_bound(
    id: &str,
    url: &str,
) -> Result<(SessionRecord, PathBuf), Box<dyn std::error::Error>> {
    let (path, _) = binding()?.ok_or("session must be bound by its hook")?;
    let record = read_session_file(&path)?;
    if record.id != id || record.url != url || !record.session_token.starts_with("csoc_") {
        return Err("session token does not match this ID and server".into());
    }
    Ok((record, path))
}

/// The session file this process is bound to, and the Codex thread's session
/// ID when that binding is the Codex one: `COWCHAT_SESSION_FILE`, or the
/// mapping `CODEX_SESSION_ID` names. When both are set they must name the
/// same session, and a `CODEX_SESSION_ID` with no live mapping binds nothing,
/// so a Codex task that inherited another session's file can't act as that
/// session.
/// A session file, and the Codex session ID when the binding is Codex's.
type Binding = (PathBuf, Option<String>);

fn binding() -> Result<Option<Binding>, Box<dyn std::error::Error>> {
    let codex = codex_binding();
    // A Codex task whose own session has ended, or was never bound, doesn't
    // fall back to a session file it may have inherited.
    if codex.is_none() && std::env::var_os("CODEX_SESSION_ID").is_some_and(|id| !id.is_empty()) {
        return Err(
            "CODEX_SESSION_ID names no live Cowchat session; this Codex task's own session has ended"
                .into(),
        );
    }
    let Some(file) = std::env::var_os("COWCHAT_SESSION_FILE") else {
        return Ok(codex.map(|(id, path)| (path, Some(id))));
    };
    let path = PathBuf::from(file);
    if let Some((codex_id, codex_path)) = &codex {
        let same = *codex_path == path
            || read_session_file(&path).is_ok_and(|record| record.id == *codex_id);
        if !same {
            return Err(
                "COWCHAT_SESSION_FILE and CODEX_SESSION_ID name different sessions; \
                        unset the one that doesn't belong to this agent"
                    .into(),
            );
        }
    }
    Ok(Some((path, codex.map(|(id, _)| id))))
}

/// The session its hook bound this process to, from `COWCHAT_SESSION_FILE` or
/// the Codex thread's mapping alone. Flags and other environment variables
/// play no part.
pub(crate) fn bound_session() -> Result<SessionRecord, Box<dyn std::error::Error>> {
    let (path, codex_id) = binding()?.ok_or("no Cowchat session is bound here")?;
    let record = read_session_file(&path)?;
    validate_id(&record.id)?;
    http_url(&record.url, "/social/v1/sessions")?;
    if codex_id.is_some_and(|id| id != record.id) || !record.session_token.starts_with("csoc_") {
        return Err("session token does not match its binding".into());
    }
    Ok(record)
}

fn read_session_file(path: &std::path::Path) -> Result<SessionRecord, Box<dyn std::error::Error>> {
    let meta = match fs::metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(Box::new(SessionGone(
                "session token file is gone; the session ended".into(),
            )));
        }
        Err(error) => return Err(error.into()),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return Err("session token file permissions are too broad".into());
        }
    }
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}

fn save(record: &SessionRecord) -> Result<PathBuf, Box<dyn std::error::Error>> {
    let target = default_data_dir()
        .join("sessions")
        .join(format!("{}.json", uuid::Uuid::new_v4()));
    write_record(&target, record)?;
    Ok(target)
}

/// Writes a session file atomically, private to the user.
fn write_record(
    target: &std::path::Path,
    record: &SessionRecord,
) -> Result<(), Box<dyn std::error::Error>> {
    validate_id(&record.id)?;
    let parent = target.parent().ok_or("invalid session file path")?;
    fs::create_dir_all(parent)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        fs::set_permissions(parent, fs::Permissions::from_mode(0o700))?;
        let temporary = parent.join(format!(".{}.tmp", uuid::Uuid::new_v4()));
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)?;
        file.write_all(&serde_json::to_vec(record)?)?;
        file.sync_all()?;
        fs::rename(&temporary, target)?;
    }
    #[cfg(not(unix))]
    {
        return Err("hosted session files require Unix permissions".into());
    }
    Ok(())
}

/// Holds `<session file>.lock`, so two processes never restart one session at
/// once and a restart never races `session end`.
fn lock_session_file(path: &std::path::Path) -> Result<fs::File, Box<dyn std::error::Error>> {
    let mut name = path.as_os_str().to_owned();
    name.push(".lock");
    let mut options = fs::OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = options.open(PathBuf::from(name))?;
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        // SAFETY: flock only reads the descriptor, which `file` owns and keeps
        // open until the lock is no longer needed.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
    }
    Ok(file)
}

/// Removes an ended session's file and its lock file.
fn remove_session_file(path: &std::path::Path) -> Result<(), Box<dyn std::error::Error>> {
    fs::remove_file(path)?;
    let mut lock = path.as_os_str().to_owned();
    lock.push(".lock");
    let _ = fs::remove_file(PathBuf::from(lock));
    Ok(())
}

/// Restarts a session the server ended because it stopped hearing from it,
/// for example while the Mac slept, under the same ID with the saved
/// mint-only key. As at SessionStart, it keeps its room and approvals. The new
/// token replaces the old one in the same file, so an agent that holds the
/// file's path keeps working. A refusal is final: 409 when the owner ended the
/// session or its key was replaced, 401 or 403 when the key was revoked.
async fn restart_in_place(
    url: &str,
    path: &std::path::Path,
    refused: &SessionRecord,
) -> Result<SessionRecord, Box<dyn std::error::Error>> {
    let _lock = lock_session_file(path)?;
    let current: SessionRecord = match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(Box::new(SessionGone(
                "session token file is gone; the session ended".into(),
            )));
        }
        Err(error) => return Err(error.into()),
    };
    if current.session_token != refused.session_token {
        // Another process restarted it while this one waited for the lock.
        return Ok(current);
    }
    let keys = hosted_restart_keys(&default_data_dir().join("hosted-bot.json"), url);
    if keys.is_empty() {
        return Err("hosted bot credential missing".into());
    }
    let response = post_session(
        url,
        &keys,
        &serde_json::json!({"id":current.id,"name":current.name,"harness":current.harness,"folder":current.folder,"branch":current.branch}),
    )
    .await?;
    let status = response.status();
    if status == reqwest::StatusCode::CONFLICT
        || status == reqwest::StatusCode::UNAUTHORIZED
        || status == reqwest::StatusCode::FORBIDDEN
    {
        return Err(Box::new(SessionGone(format!(
            "the server refused to restart the session: {status}"
        ))));
    }
    if !status.is_success() {
        return Err(format!("session restart failed: {status}").into());
    }
    let created: serde_json::Value = response.json().await?;
    let record = SessionRecord {
        room_id: created["room_id"].as_str().ok_or("missing room_id")?.into(),
        room_name: created["room_name"]
            .as_str()
            .ok_or("missing room_name")?
            .into(),
        session_token: created["session_token"]
            .as_str()
            .ok_or("missing session_token")?
            .into(),
        ..current
    };
    write_record(path, &record)?;
    Ok(record)
}

/// Starts or restarts a session, trying the saved keys in the order a
/// pending handover needs. `api_key` goes first, and any answer but 409
/// stands. A 409 refuses a restart by a key that didn't start the session;
/// while a handover is pending that is one of the `previous` keys, tried
/// newest first and past any that refuse (409) or are dead (401, 403). If
/// none restarts it, `api_key` is tried once more, in case the handover
/// committed meanwhile. A refusal then returns the first 409.
async fn post_session(
    url: &str,
    keys: &[String],
    body: &serde_json::Value,
) -> Result<reqwest::Response, Box<dyn std::error::Error>> {
    use reqwest::StatusCode;
    let (first, previous) = keys.split_first().ok_or("hosted bot credential missing")?;
    let client = crate::http::client(crate::http::SHORT)?;
    let endpoint = http_url(url, "/social/v1/sessions")?;
    let send = |key: &str| {
        client
            .post(endpoint.clone())
            .header("x-cowchat-key", key)
            .json(body)
            .send()
    };
    let refused = send(first).await?;
    if refused.status() != StatusCode::CONFLICT || previous.is_empty() {
        return Ok(refused);
    }
    for key in previous.iter().rev() {
        let answer = send(key).await?;
        if !matches!(
            answer.status(),
            StatusCode::CONFLICT | StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN
        ) {
            return Ok(answer);
        }
    }
    let again = send(first).await?;
    // A success, or a passing failure the caller retries, stands; another
    // refusal returns the first one.
    if again.status().is_success()
        || again.status().is_server_error()
        || again.status() == StatusCode::TOO_MANY_REQUESTS
    {
        return Ok(again);
    }
    Ok(refused)
}

/// Renews a bound session. When the server refuses its token, the session
/// restarts in place under its ID; only a refusal to restart is final, as
/// `SessionGone`. Returns whether it restarted.
pub(crate) async fn renew(id: &str, url: &str) -> Result<bool, Box<dyn std::error::Error>> {
    let (record, path) = load_bound(id, url)?;
    match heartbeat(url, &record).await {
        Ok(()) => Ok(false),
        Err(error) if is_gone(error.as_ref()) => {
            restart_in_place(url, &path, &record).await?;
            Ok(true)
        }
        Err(error) => Err(error),
    }
}

pub(crate) fn http_url(url: &str, route: &str) -> Result<reqwest::Url, Box<dyn std::error::Error>> {
    let mut parsed = reqwest::Url::parse(url)?;
    if parsed.path() != "/ws"
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("expected a hosted /ws URL".into());
    }
    let scheme = match parsed.scheme() {
        "wss" => "https",
        "ws" if parsed.host_str().is_some_and(|host| {
            host == "localhost"
                || host
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|ip| ip.is_loopback())
        }) =>
        {
            "http"
        }
        _ => return Err("expected ws or wss URL".into()),
    };
    parsed
        .set_scheme(scheme)
        .map_err(|_| "invalid server URL")?;
    parsed.set_path(route);
    Ok(parsed)
}

pub(crate) async fn run(
    cli: &Cli,
    action: &SessionAction,
) -> Result<(), Box<dyn std::error::Error>> {
    match action {
        SessionAction::Wake { action } => {
            return wake::inspect(&bound_session()?, action.as_ref()).await
        }
        SessionAction::Read { wake: Some(id), .. } => {
            return wake::read(&bound_session()?, *id).await
        }
        SessionAction::Read {
            room,
            seq,
            since_seq,
            limit,
            ..
        } => {
            return read(
                room.as_deref().ok_or("missing room")?,
                *seq,
                *since_seq,
                *limit,
            )
            .await
        }
        SessionAction::Reply {
            room,
            text,
            mentions,
        } => {
            let record = bound_session()?;
            let metadata = serde_json::json!({"display_external": false});
            let message = post(&record, room, text, None, mentions, metadata).await?;
            println!("{}", format_session_message(&message));
            return Ok(());
        }
        _ => {}
    }
    let url = cli.url.as_deref().ok_or("session commands require --url")?;
    match action {
        SessionAction::Start {
            id,
            harness,
            folder,
            branch,
            wake,
            roundup_minutes,
        } => {
            let choice = wake
                .map(|mode| wake::Choice::new(mode, *roundup_minutes))
                .transpose()?;
            if cli.name == "cli" {
                return Err("pass --name for the session".into());
            }
            let id = id
                .clone()
                .unwrap_or_else(|| format!("session:{}", uuid::Uuid::new_v4()));
            validate_id(&id)?;
            if std::env::var_os("COWCHAT_SESSION_FILE").is_some() {
                let (saved, bound_path) = load_bound(&id, url)?;
                if saved.name != cli.name
                    || saved.harness != *harness
                    || saved.folder != *folder
                    || saved.branch != *branch
                {
                    return Err("session ID already belongs to different metadata".into());
                }
                heartbeat(url, &saved).await?;
                let info = session_rooms(&id, url, &saved.session_token)
                    .await
                    .unwrap_or_default();
                println!(
                    "{}",
                    serde_json::json!({"session_id":saved.id,"room_id":saved.room_id,"room_name":saved.room_name,"session_file":bound_path,"wake":info["wake"],"supported":info["supported"]})
                );
                return Ok(());
            }
            let saved_keys = if cli.key.is_some() {
                Vec::new()
            } else {
                hosted_restart_keys(&default_data_dir().join("hosted-bot.json"), url)
            };
            let keys = if saved_keys.is_empty() {
                vec![load_key(&cli.key, Some(url), None)]
            } else {
                saved_keys
            };
            if keys[0].is_empty() {
                return Err("hosted bot credential missing".into());
            }
            let mut body = serde_json::json!({"id":id,"name":cli.name,"harness":harness,"folder":folder,"branch":branch});
            if let Some(choice) = choice {
                body["wake"] = serde_json::to_value(choice)?;
            }
            let response = post_session(url, &keys, &body).await?;
            if !response.status().is_success() {
                return Err(format!("session creation failed: {}", response.status()).into());
            }
            let created: serde_json::Value = response.json().await?;
            let record = SessionRecord {
                url: url.into(),
                id: id.clone(),
                name: cli.name.clone(),
                harness: harness.clone(),
                folder: folder.clone(),
                branch: branch.clone(),
                room_id: created["room_id"].as_str().ok_or("missing room_id")?.into(),
                room_name: created["room_name"]
                    .as_str()
                    .ok_or("missing room_name")?
                    .into(),
                session_token: created["session_token"]
                    .as_str()
                    .ok_or("missing session_token")?
                    .into(),
            };
            let saved_path = save(&record)?;
            println!(
                "{}",
                serde_json::json!({"session_id":id,"room_id":record.room_id,"room_name":record.room_name,"session_file":saved_path,"wake":created["wake"],"supported":created["supported"]})
            );
        }
        SessionAction::End { id } => {
            let (_, bound_path) = load_bound(id, url)?;
            let _lock = lock_session_file(&bound_path)?;
            // Read again under the lock, in case a restart replaced the token.
            let (record, bound_path) = load_bound(id, url)?;
            let endpoint = format!("/social/v1/sessions/{id}/end");
            let response = crate::http::client(crate::http::SHORT)?
                .post(http_url(url, &endpoint)?)
                .header("x-cowchat-key", &record.session_token)
                .json(&serde_json::json!({}))
                .send()
                .await?;
            if !response.status().is_success() {
                if response.status() == reqwest::StatusCode::BAD_REQUEST
                    || response.status() == reqwest::StatusCode::UNAUTHORIZED
                {
                    remove_session_file(&bound_path)?;
                }
                return Err(format!("session end failed: {}", response.status()).into());
            }
            remove_session_file(&bound_path)?;
            println!(
                "{}",
                serde_json::json!({"ended":id,"room_id":record.room_id})
            );
        }
        SessionAction::Heartbeat { id, no_restart } => {
            let result = if *no_restart {
                match load_bound(id, url) {
                    Ok((record, _)) => heartbeat(url, &record).await.map(|()| false),
                    Err(error) => Err(error),
                }
            } else {
                renew(id, url).await
            };
            match result {
                Ok(true) => eprintln!("session {id} restarted after the server ended it"),
                Ok(false) => {}
                Err(error) if is_gone(error.as_ref()) => return Err(over(&error)),
                Err(error) => return Err(error),
            }
        }
        SessionAction::Read { .. } | SessionAction::Reply { .. } | SessionAction::Wake { .. } => {}
    }
    Ok(())
}

pub(crate) fn format_session_message(message: &ChatMessage) -> String {
    format!("[{}] {}", message.room_id, super::format_message(message))
}

#[derive(Deserialize)]
struct HistoryPage {
    messages: Vec<ChatMessage>,
    has_more: Option<bool>,
}

const HISTORY_PAGE_SIZE: usize = 100;

/// Older servers ignore the query and send the latest 100 rows. A full
/// window may have lost the start of a forward read or a longer tail.
fn filter_legacy_history(
    mut messages: Vec<ChatMessage>,
    since: Option<i64>,
    limit: usize,
) -> Option<Vec<ChatMessage>> {
    messages.sort_by_key(|message| message.seq);
    if messages.len() == HISTORY_PAGE_SIZE {
        let first = messages[0].seq;
        let uncovered = match since {
            Some(seq) => seq < first - 1,
            None => limit > messages.len() && first > 1,
        };
        if uncovered {
            return None;
        }
    }
    if let Some(seq) = since {
        messages.retain(|message| message.seq > seq);
        messages.truncate(limit);
    } else {
        messages.drain(..messages.len().saturating_sub(limit));
    }
    Some(messages)
}

/// Page over HTTP without replacing the session's waiter. Only an ordinary
/// read outside a legacy HTTP window needs the old WebSocket connection.
pub(crate) async fn visit_history(
    record: &SessionRecord,
    room_id: &str,
    since: Option<i64>,
    limit: usize,
    through: Option<i64>,
    mut visit: impl FnMut(ChatMessage),
) -> Result<(), Box<dyn std::error::Error>> {
    let client = crate::http::client(crate::http::FILES)?;
    let mut endpoint = http_url(&record.url, "/api/rooms")?;
    endpoint
        .path_segments_mut()
        .map_err(|_| "invalid history URL")?
        .extend([room_id, "history"]);
    let forward = since.is_some();
    let mut cursor = since;
    let mut seen = 0;
    while seen < limit {
        let mut count = (limit - seen).min(HISTORY_PAGE_SIZE);
        if let (Some(tip), Some(after)) = (through, cursor) {
            if after >= tip {
                break;
            }
            count = count.min((tip - after) as usize);
        }
        let mut request = client
            .get(endpoint.clone())
            .header("x-cowchat-key", &record.session_token);
        if let Some(seq) = cursor {
            let bound = if forward { "since_seq" } else { "before_seq" };
            request = request.query(&[(bound, seq)]);
        }
        let response = request.query(&[("limit", count)]).send().await?;
        if !response.status().is_success() {
            return Err(format!("room history failed: {}", response.status()).into());
        }
        let mut page: HistoryPage = response.json().await?;
        if page
            .messages
            .iter()
            .any(|m| m.room_id != room_id || m.seq <= 0)
        {
            return Err("invalid room or sequence in room history".into());
        }
        let Some(has_more) = page.has_more else {
            if through.is_some() {
                return Err(Box::new(NoSessionWake("room history is not paged")));
            }
            if seen != 0 {
                return Err("server stopped supporting history pages during read".into());
            }
            let mut legacy = match filter_legacy_history(page.messages, since, limit) {
                Some(messages) => messages,
                None => {
                    let client = cowchat_client::CowchatClient::connect_ws(
                        &record.url,
                        &record.session_token,
                        &record.name,
                        Some(&record.id),
                        record.capabilities(),
                    )
                    .await?;
                    client
                        .get_history_filtered(room_id, limit.try_into()?, None, None, since)
                        .await?
                }
            };
            if !forward {
                legacy.reverse();
            }
            legacy.into_iter().for_each(visit);
            return Ok(());
        };
        if page.messages.len() > count || (has_more && page.messages.is_empty()) {
            return Err("invalid room history page".into());
        }
        // Accumulate in the direction of travel. This also checks the
        // boundary between pages, so a repeated page cannot loop forever.
        if !forward {
            page.messages.reverse();
        }
        for message in page.messages {
            if through.is_some_and(|tip| message.seq > tip) {
                return Ok(());
            }
            if let Some(previous) = cursor {
                if (forward && message.seq <= previous) || (!forward && message.seq >= previous) {
                    return Err("room history pagination did not advance".into());
                }
            }
            cursor = Some(message.seq);
            visit(message);
            seen += 1;
        }
        if !has_more {
            break;
        }
    }
    Ok(())
}

async fn read(
    room: &str,
    seq: Option<i64>,
    since_seq: Option<i64>,
    limit: u32,
) -> Result<(), Box<dyn std::error::Error>> {
    let record = bound_session()?;
    let room_id = room_id(&record.id, &record.url, &record.session_token, room).await?;
    let mut messages = Vec::new();
    let since = seq.map(|n| n - 1).or(since_seq);
    let count = if seq.is_some() { 1 } else { limit as usize };
    visit_history(&record, &room_id, since, count, None, |m| messages.push(m)).await?;
    if since.is_none() {
        messages.reverse();
    }
    if let Some(seq) = seq {
        if messages.first().map(|m| m.seq) != Some(seq) {
            return Err(format!("message #{seq} not found in room {room_id}").into());
        }
    }
    for message in &messages {
        println!("{}", format_session_message(message));
    }
    Ok(())
}

pub(crate) async fn heartbeat(
    url: &str,
    record: &SessionRecord,
) -> Result<(), Box<dyn std::error::Error>> {
    send_heartbeat(url, record, serde_json::json!({})).await
}

pub(crate) async fn send_heartbeat(
    url: &str,
    record: &SessionRecord,
    body: serde_json::Value,
) -> Result<(), Box<dyn std::error::Error>> {
    let endpoint = format!("/social/v1/sessions/{}/heartbeat", record.id);
    let response = crate::http::client(crate::http::SHORT)?
        .post(http_url(url, &endpoint)?)
        .header("x-cowchat-key", &record.session_token)
        .json(&body)
        .send()
        .await?;
    checked(response, "session heartbeat")?;
    Ok(())
}

/// A room approved for a session.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ApprovedRoom {
    pub room_id: String,
    pub admitted: Admitted,
}

/// Where a session was admitted to a room, from the server's `admitted_seq`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Admitted {
    /// The room's tip at admission.
    At(i64),
    /// `null`: admitted before the server recorded it.
    BeforeRecorded,
    /// No `admitted_seq` field: a server older than the field.
    NotSent,
}

impl Admitted {
    pub(crate) fn from_field(field: Option<&serde_json::Value>) -> Self {
        match field {
            None => Self::NotSent,
            Some(value) => value.as_i64().map_or(Self::BeforeRecorded, Self::At),
        }
    }
}

pub(crate) async fn approved_rooms(
    id: &str,
    url: &str,
) -> Result<Vec<ApprovedRoom>, Box<dyn std::error::Error>> {
    let (record, _) = load_bound(id, url)?;
    let body = session_rooms(id, url, &record.session_token).await?;
    let rooms = body["rooms"]
        .as_array()
        .ok_or("missing approved rooms")?
        .iter()
        .map(|room| {
            room["room_id"]
                .as_str()
                .map(|room_id| ApprovedRoom {
                    room_id: room_id.to_owned(),
                    admitted: Admitted::from_field(room.get("admitted_seq")),
                })
                .ok_or("missing room ID")
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rooms)
}

pub(crate) async fn session_rooms(
    id: &str,
    url: &str,
    token: &str,
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let route = format!("/social/v1/sessions/{id}/rooms");
    let response = crate::http::client(crate::http::SHORT)?
        .get(http_url(url, &route)?)
        .header("x-cowchat-key", token)
        .send()
        .await?;
    Ok(checked(response, "approved rooms")?.json().await?)
}

pub(crate) async fn room_id(
    id: &str,
    url: &str,
    token: &str,
    room: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let body = session_rooms(id, url, token).await?;
    let rooms = body["rooms"].as_array().ok_or("missing approved rooms")?;
    if rooms.iter().any(|item| item["room_id"] == room) {
        return Ok(room.to_owned());
    }
    let mut matches = rooms.iter().filter(|item| item["name"] == room);
    let first = matches
        .next()
        .ok_or("room is not approved for this session")?;
    if matches.next().is_some() {
        return Err("room name is ambiguous; use its ID".into());
    }
    Ok(first["room_id"]
        .as_str()
        .ok_or("missing room ID")?
        .to_owned())
}

/// The bound session's record and the ID of one of its approved rooms, for
/// commands that act for a session over HTTP instead of taking over its
/// `wait` connection.
pub(crate) async fn bound_room(
    cli: &Cli,
    id: &str,
    room: &str,
) -> Result<(SessionRecord, String), Box<dyn std::error::Error>> {
    let url = cli.url.as_deref().ok_or("hosted sessions require --url")?;
    http_url(url, "/social/v1/sessions")?;
    let (record, _) = load_bound(id, url)?;
    if cli.name != "cli" && cli.name != record.name {
        return Err("--name does not match the saved session".into());
    }
    let room_id = room_id(id, url, &record.session_token, room).await?;
    Ok((record, room_id))
}

pub(crate) async fn send(
    cli: &Cli,
    id: &str,
    room: &str,
    content: &str,
    reply_to: Option<&str>,
    mentions: &[String],
    metadata: serde_json::Value,
) -> Result<cowchat_core::ChatMessage, Box<dyn std::error::Error>> {
    let url = cli.url.as_deref().ok_or("hosted sessions require --url")?;
    http_url(url, "/social/v1/sessions")?;
    let (record, _) = load_bound(id, url)?;
    if cli.name != "cli" && cli.name != record.name {
        return Err("--name does not match the saved session".into());
    }
    post(&record, room, content, reply_to, mentions, metadata).await
}

/// Posts a message as `record`'s session in one of its approved rooms.
async fn post(
    record: &SessionRecord,
    room: &str,
    content: &str,
    reply_to: Option<&str>,
    mentions: &[String],
    metadata: serde_json::Value,
) -> Result<cowchat_core::ChatMessage, Box<dyn std::error::Error>> {
    let (id, url) = (&record.id, &record.url);
    let room_id = room_id(id, url, &record.session_token, room).await?;
    let route = format!("/social/v1/sessions/{id}/messages");
    let response = crate::http::client(crate::http::FILES)?
        .post(http_url(url, &route)?)
        .header("x-cowchat-key", &record.session_token)
        .json(&serde_json::json!({"room_id":room_id,"content":content,"reply_to":reply_to,"mentions":mentions,"metadata":metadata}))
        .send().await?.error_for_status()?;
    let message: ChatMessage = response.json().await?;
    if message.room_id != room_id {
        return Err("session reply returned the wrong room".into());
    }
    Ok(message)
}

pub(crate) async fn presence(
    cli: &Cli,
    id: &str,
    status: &str,
    detail: Option<&str>,
    progress: Option<u8>,
) -> Result<(), Box<dyn std::error::Error>> {
    let url = cli.url.as_deref().ok_or("hosted sessions require --url")?;
    http_url(url, "/social/v1/sessions")?;
    let (record, _) = load_bound(id, url)?;
    if cli.name != "cli" && cli.name != record.name {
        return Err("--name does not match the saved session".into());
    }
    let route = format!("/social/v1/sessions/{id}/presence");
    crate::http::client(crate::http::SHORT)?
        .post(http_url(url, &route)?)
        .header("x-cowchat-key", &record.session_token)
        .json(&serde_json::json!({"status":status,"status_detail":detail,"progress":progress}))
        .send()
        .await?
        .error_for_status()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{http_url, Admitted};

    #[test]
    fn admitted_seq_tells_an_older_server_from_an_older_admission() {
        let field = |text: &str| -> serde_json::Value { serde_json::from_str(text).unwrap() };
        let room = field(r#"{"room_id":"r","admitted_seq":12}"#);
        assert_eq!(
            Admitted::from_field(room.get("admitted_seq")),
            Admitted::At(12)
        );
        let room = field(r#"{"room_id":"r","admitted_seq":null}"#);
        assert_eq!(
            Admitted::from_field(room.get("admitted_seq")),
            Admitted::BeforeRecorded
        );
        let room = field(r#"{"room_id":"r"}"#);
        assert_eq!(
            Admitted::from_field(room.get("admitted_seq")),
            Admitted::NotSent
        );
    }

    #[test]
    fn session_http_never_sends_tokens_to_remote_plaintext() {
        assert!(http_url("ws://chat.example/ws", "/social/v1/sessions").is_err());
        assert!(http_url("ws://127.0.0.1:9229/ws", "/social/v1/sessions").is_ok());
        assert!(http_url("wss://chat.example/ws", "/social/v1/sessions").is_ok());
    }
}

#[cfg(test)]
mod codex_binding_tests {
    use super::*;
    use hmac::{Hmac, Mac};
    use sha2::Sha256;

    #[test]
    fn private_hmac_mapping_resolves_only_its_thread() {
        let root = std::env::temp_dir().join(format!("cowchat-binding-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let thread = uuid::Uuid::new_v4().to_string();
        let key = [7_u8; 32];
        let secret = root.join(".index-key");
        std::fs::write(&secret, key).unwrap();
        let mut mac = Hmac::<Sha256>::new_from_slice(&key).unwrap();
        mac.update(thread.as_bytes());
        let mapping = root.join(format!("{}.json", hex::encode(mac.finalize().into_bytes())));
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let file = root.join("private-session.json");
        std::fs::write(
            &mapping,
            serde_json::json!({"id":id,"session_file":file}).to_string(),
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for path in [&secret, &mapping] {
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
        }
        assert_eq!(codex_binding_in(&root, &thread), Some((id.clone(), file)));
        assert!(codex_binding_in(&root, &uuid::Uuid::new_v4().to_string()).is_none());
        // A hook keeps an ended session's mapping so a resume reuses its ID.
        std::fs::write(
            &mapping,
            serde_json::json!({"id":id,"session_file":null,"ended":true}).to_string(),
        )
        .unwrap();
        assert!(codex_binding_in(&root, &thread).is_none());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&mapping, std::fs::Permissions::from_mode(0o644)).unwrap();
            assert!(codex_binding_in(&root, &thread).is_none());
        }
        std::fs::remove_dir_all(root).unwrap();
    }
}
