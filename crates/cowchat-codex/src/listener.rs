use cowchat_codex::app_server::{
    AppServerError, BatchNotice, CodexAppServerClient, ThreadStatus, WakeReference,
};
use cowchat_codex::config::CodexConfig;
use cowchat_core::ChatMessage;
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use std::cell::Cell;
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::time::{Duration, Instant, SystemTime};
use tokio::io::AsyncReadExt;
use tokio::process::{Child, Command};
use tokio::sync::{watch, Notify};
use tokio::time::{sleep, timeout};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Deserialize)]
struct Mapping {
    thread_id: String,
    id: String,
    name: String,
    /// None once the session has ended. The hook keeps an ended session's
    /// mapping so a resumed thread restarts the same session ID.
    session_file: Option<PathBuf>,
    #[serde(default)]
    ended: bool,
    cursor: Option<PathBuf>,
    wake_file: Option<PathBuf>,
    parent_pid: u32,
    parent_started: String,
}

// In debug loopback tests use the same accelerated clock as the CLI.
fn minute(_url: &str) -> Duration {
    #[cfg(debug_assertions)]
    if _url.starts_with("ws://127.0.0.1:") {
        if let Some(ms) = std::env::var("COWCHAT_TEST_MINUTE_MS")
            .ok()
            .and_then(|s| s.parse().ok())
            .filter(|ms| (100..=60_000).contains(ms))
        {
            return Duration::from_millis(ms);
        }
    }
    Duration::from_secs(60)
}

/// An early exit 2 is a usage error, not the waiter's idle timeout.
fn finished(code: Option<i32>, ran: Duration, idle: Duration) -> bool {
    matches!(code, Some(0 | 3)) || (code == Some(2) && ran >= idle)
}

/// Whether a failed CLI command says the session is over: ended, revoked, or
/// its token file is gone. The CLI exits 4 for that; the stderr markers cover
/// a CLI from before that exit code. Any other failure is retried.
fn session_over(code: Option<i32>, stderr: &str) -> bool {
    code == Some(4)
        || [
            "401 Unauthorized",
            "404 Not Found",
            "session ended or revoked",
            "session token file is gone",
        ]
        .iter()
        .any(|marker| stderr.contains(marker))
}

/// The Cowchat CLI as an absolute path: `configured` itself when it is
/// absolute, as Cowchat.app's bundled CLI is, or else the first executable of
/// that name in an absolute `PATH` entry. The listener runs this file and the
/// wake line names it, so Codex runs the CLI the listener uses, not whichever
/// `cowchat` its own shell finds first.
pub(crate) fn cli_path(configured: &str, path_var: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    let configured = Path::new(configured);
    if configured.is_absolute() {
        // By its real path, which is what Codex's rule lists.
        return std::fs::canonicalize(configured)
            .ok()
            .filter(|real| executable(real));
    }
    if configured.components().count() != 1 {
        return None;
    }
    std::env::split_paths(path_var?)
        .filter(|directory| directory.is_absolute())
        .map(|directory| directory.join(configured))
        .find(|candidate| executable(candidate))
}

/// Homebrew's prefixes on Apple silicon, Intel and Linux.
pub(crate) const HOMEBREW_PREFIXES: [&str; 3] =
    ["/opt/homebrew", "/usr/local", "/home/linuxbrew/.linuxbrew"];

/// The CLIs a Codex rule may run outside the sandbox: Cowchat.app's bundled
/// CLI as the app recorded it, and Homebrew's `cowchat`. Codex matches a rule
/// against the literal program word, so a rule for bare `cowchat` would run
/// whichever `cowchat` comes first on `PATH`, such as a build in a project
/// folder. A rule lists only these absolute paths.
pub(crate) fn trusted_clis(
    app_record: Option<&Path>,
    home: Option<&Path>,
    homebrew_prefixes: &[&Path],
) -> Vec<PathBuf> {
    let roots = application_roots(home);
    let app = app_record.and_then(|path| app_cli(path, &roots));
    let homebrew = homebrew_prefixes
        .iter()
        .filter_map(|prefix| homebrew_cli(prefix));
    let mut clis: Vec<PathBuf> = Vec::new();
    for path in app.into_iter().chain(homebrew) {
        if !clis.contains(&path) && !path.to_string_lossy().chars().any(char::is_control) {
            clis.push(path);
        }
    }
    clis
}

/// The folders Cowchat.app is installed in: the system's and the user's
/// Applications folders, by their real paths.
fn application_roots(home: Option<&Path>) -> Vec<PathBuf> {
    std::iter::once(PathBuf::from("/Applications"))
        .chain(home.map(|home| home.join("Applications")))
        .filter_map(|root| std::fs::canonicalize(root).ok())
        .collect()
}

/// Cowchat.app's bundled CLI, by its real path: the recorded path is an
/// executable file, not a link, and resolves to
/// `<Applications>/<name>.app/Contents/Helpers/cowchat` in one of `roots`. A
/// build in a project or on another volume, or a link into one, is not it.
fn app_cli(path: &Path, roots: &[PathBuf]) -> Option<PathBuf> {
    let file = std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_file());
    if !path.is_absolute() || !file || !executable(path) {
        return None;
    }
    let real = std::fs::canonicalize(path).ok()?;
    let bundled = roots.iter().any(|root| {
        real.strip_prefix(root).is_ok_and(|rest| {
            let parts: Vec<_> = rest.components().map(|part| part.as_os_str()).collect();
            parts.len() == 4
                && parts[0].to_string_lossy().ends_with(".app")
                && parts[1..] == ["Contents", "Helpers", "cowchat"].map(std::ffi::OsStr::new)
        })
    });
    bundled.then_some(real)
}

/// `<prefix>/bin/cowchat` when Homebrew installed it: it resolves into
/// `<prefix>/Cellar/cowchat/`.
fn homebrew_cli(prefix: &Path) -> Option<PathBuf> {
    let linked = prefix.join("bin/cowchat");
    let real = std::fs::canonicalize(&linked).ok()?;
    let cellar = std::fs::canonicalize(prefix.join("Cellar/cowchat")).ok()?;
    (real.starts_with(cellar) && executable(&real)).then_some(linked)
}

fn executable(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.is_file() && meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        meta.is_file()
    }
}

fn command(binary: &str) -> Command {
    let mut command = Command::new(binary);
    for (key, _) in std::env::vars_os() {
        if key.as_encoded_bytes().starts_with(b"ORCA_") {
            command.env_remove(key);
        }
    }
    command.stdin(Stdio::null()).kill_on_drop(true);
    command
}

// The hook records exactly the trimmed lstart output. A failed lookup can't
// vouch for a takeover request or establish that the parent has exited.
async fn process_started(pid: u32) -> io::Result<Option<String>> {
    let output = timeout(
        Duration::from_secs(2),
        command("ps")
            .args(["-o", "lstart=", "-p", &pid.to_string()])
            .output(),
    )
    .await??;
    if output.status.success() {
        let started = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !started.is_empty() {
            return Ok(Some(started));
        }
    } else if output.status.code() == Some(1) && output.stderr.is_empty() {
        return Ok(None);
    }
    Err(io::Error::other("could not look up process start time"))
}

async fn parent_alive(mapping: &Mapping) -> bool {
    match process_started(mapping.parent_pid).await {
        Ok(Some(started)) => started == mapping.parent_started,
        Ok(None) => false,
        Err(_) => {
            // A failed ps can still mean the process disappeared. Signal zero
            // checks existence without sending a signal.
            let Ok(pid) = i32::try_from(mapping.parent_pid) else {
                return false;
            };
            // SAFETY: the positive PID and signal zero only query the kernel.
            pid > 0
                && (unsafe { libc::kill(pid, 0) } == 0
                    || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH))
        }
    }
}

/// Neither a symlink nor a second name for an existing file may supply
/// delivery state. Check again before each waiter, including after import.
fn delivery_path(mapping: &Path, path: &Path, suffix: &str) -> Result<()> {
    if path.parent() != mapping.parent() || !path.to_string_lossy().ends_with(suffix) {
        return Err(format!("expected a {suffix} file beside the Codex mapping").into());
    }
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() && meta.nlink() == 1 => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        _ => Err("invalid Codex delivery file or link".into()),
    }
}

fn open_regular(path: &Path) -> Result<Option<fs::File>> {
    let file = match fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if !file.metadata()?.is_file() {
        return Err("expected a regular file".into());
    }
    Ok(Some(file))
}

fn merge_positions(positions: &mut BTreeMap<String, i64>, path: &Path) -> Result<()> {
    let Some(file) = open_regular(path)? else {
        return Ok(());
    };
    if file.metadata()?.nlink() != 1 {
        return Err("invalid fallback cursor".into());
    }
    for (room, seq) in serde_json::from_reader::<_, BTreeMap<String, i64>>(file)? {
        let position = positions.entry(room).or_default();
        *position = (*position).max(seq);
    }
    Ok(())
}

#[derive(Deserialize)]
struct SessionFile {
    id: String,
    url: String,
    room_id: String,
    session_token: String,
}

/// A live session: its mapping, its token file's contents, and that file.
type LiveSession = (Mapping, SessionFile, PathBuf);

fn private(path: &Path) -> Result<Option<fs::File>> {
    let file = open_regular(path)?;
    if let Some(file) = &file {
        if file.metadata()?.mode() & 0o077 != 0 {
            return Err("Codex session files must be private".into());
        }
    }
    Ok(file)
}

/// The live session, or None once it has ended: the mapping is gone or
/// marked ended, or the token file was removed.
fn load(mapping_path: &Path) -> Result<Option<LiveSession>> {
    let Some(file) = private(mapping_path)? else {
        return Ok(None);
    };
    let mapping: Mapping = serde_json::from_reader(file)?;
    let Some(session_file) = mapping.session_file.clone().filter(|_| !mapping.ended) else {
        return Ok(None);
    };
    if let Some(cursor) = &mapping.cursor {
        delivery_path(mapping_path, cursor, ".cursor")?;
    }
    if let Some(wake) = &mapping.wake_file {
        delivery_path(mapping_path, wake, ".wake.sqlite")?;
    }
    let Some(token) = private(&session_file)? else {
        return Ok(None);
    };
    let session: SessionFile = serde_json::from_reader(token)?;
    if mapping.id != session.id || !session.session_token.starts_with("csoc_") {
        return Err("Codex session mapping does not match its token".into());
    }
    uuid::Uuid::parse_str(&mapping.thread_id)?;
    Ok(Some((mapping, session, session_file)))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    SessionWake,
    Mentions { seeds_approvals: bool },
}

// The lock serializes replacements. Keep only references and times in this
// private file, so a replacement need not ask the waiter to announce again.
#[derive(Serialize, Deserialize)]
enum Pending {
    Retry(BatchNotice),
    Paused(Pause),
}

#[derive(Clone, Serialize, Deserialize)]
struct Pause {
    submission: String,
    started: SystemTime,
    left_at: Option<SystemTime>,
    active: bool,
}

enum QueueOutcome {
    Accepted(String),
    AlreadyRead,
    Recheck,
}

enum Inbox {
    Unread,
    Read,
    Unsupported,
}

struct Listener<'a> {
    path: &'a Path,
    mapping: Mapping,
    session: SessionFile,
    session_file: PathBuf,
    cursor: PathBuf,
    cli: &'a str,
    codex: CodexAppServerClient,
    minute: Duration,
    waiter_renews: Cell<bool>,
    started: Instant,
    thread_seen: Cell<bool>,
    daemon_warning: Cell<bool>,
}

impl Listener<'_> {
    fn poll(&self) -> Duration {
        (self.minute / 30).max(Duration::from_millis(50))
    }

    fn current(&self) -> Result<bool> {
        Ok(load(self.path)?.is_some_and(|(mapping, session, file)| {
            mapping.id == self.mapping.id
                && mapping.thread_id == self.mapping.thread_id
                && file == self.session_file
                && session.url == self.session.url
                && session.room_id == self.session.room_id
                && mapping.cursor == self.mapping.cursor
                && mapping.wake_file == self.mapping.wake_file
        }))
    }

    async fn hold_lock(&self) -> Result<Option<fs::File>> {
        let lock = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.path.with_extension("lock"))?;
        if !lock.metadata()?.is_file() || lock.metadata()?.nlink() != 1 {
            return Err("invalid Codex listener lock".into());
        }
        let request = self.path.with_extension("listener.next");
        let mut writer = None;
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline && self.current()? && parent_alive(&self.mapping).await {
            match lock.try_lock_exclusive() {
                Ok(()) => {
                    if writer.is_some() {
                        let _ = fs::remove_file(&request);
                    }
                    return Ok(Some(lock));
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
                Err(error) => return Err(error.into()),
            }
            // Keep publishing until we own the lock. Two contenders can arrive
            // before the first holder has finished stopping its waiter.
            if writer.is_none() {
                let pid = std::process::id();
                let started = process_started(pid)
                    .await?
                    .ok_or("missing listener process")?;
                writer = Some(format!("{pid} {started}"));
            }
            let mut file = tempfile::NamedTempFile::new_in(request.parent().unwrap())?;
            file.write_all(writer.as_ref().unwrap().as_bytes())?;
            file.persist(&request)?;
            sleep(Duration::from_millis(200)).await;
        }
        Ok(None)
    }

    async fn replaced(&self, locked_at: SystemTime) -> bool {
        let path = self.path.with_extension("listener.next");
        let Ok(meta) = fs::symlink_metadata(&path) else {
            return false;
        };
        if !meta.is_file()
            || meta.nlink() != 1
            || !meta.modified().is_ok_and(|mtime| mtime >= locked_at)
        {
            return false;
        }
        let Ok(text) = fs::read_to_string(path) else {
            return false;
        };
        let Some((pid, started)) = text.trim().split_once(' ') else {
            return false;
        };
        let Ok(pid) = pid.parse::<u32>() else {
            return false;
        };
        pid != std::process::id()
            && matches!(process_started(pid).await, Ok(Some(actual)) if actual == started)
    }

    /// Keep checking even during a stalled RPC, a reconnect or a long turn.
    async fn supervise(&self, locked_at: SystemTime) -> Result<()> {
        loop {
            sleep(self.poll()).await;
            if !self.current()?
                || self.replaced(locked_at).await
                || !parent_alive(&self.mapping).await
            {
                return Ok(());
            }
        }
    }

    fn report_error(&self, action: &str, error: &AppServerError) {
        if error.is_unreachable() {
            if !self.daemon_warning.replace(true) {
                eprintln!("Cowchat cannot queue messages until the Codex daemon is running and reachable.");
            }
        } else {
            eprintln!("Cowchat Codex {action} failed: {error}");
        }
    }

    // A --no-daemon TUI can start its hook before storing the thread.
    // Apply the same grace to the watchdog, queue retries and pauses.
    async fn thread_status(&self) -> Option<ThreadStatus> {
        let status = match self.codex.thread_status(&self.mapping.thread_id).await {
            Ok(status) => status,
            Err(error) => {
                self.report_error("thread probe", &error);
                return None;
            }
        };
        self.daemon_warning.set(false);
        if status != ThreadStatus::Deleted {
            self.thread_seen.set(true);
        } else if !self.thread_seen.get() && self.started.elapsed() < self.minute * 5 {
            return None;
        }
        Some(status)
    }

    async fn watch_thread(&self) -> Result<()> {
        loop {
            if self.thread_status().await == Some(ThreadStatus::Deleted) {
                return Ok(());
            }
            sleep(self.minute).await;
        }
    }

    fn bound(&self) -> Command {
        let mut cli = command(self.cli);
        cli.env("COWCHAT_SESSION_FILE", &self.session_file)
            .env_remove("CODEX_SESSION_ID")
            .env_remove("COWCHAT_WAKE_FILE")
            .env_remove("COWCHAT_FALLBACK_CURSOR")
            .env_remove("COWCHAT_LISTENER_PID");
        if let Some(path) = &self.mapping.wake_file {
            cli.env("COWCHAT_WAKE_FILE", path)
                .env("COWCHAT_FALLBACK_CURSOR", &self.cursor);
        }
        cli
    }

    fn identified(&self) -> Command {
        let mut cli = self.bound();
        cli.args([
            "--url",
            &self.session.url,
            "--name",
            &self.mapping.name,
            "--agent-id",
            &self.mapping.id,
        ]);
        cli
    }

    async fn heartbeat(&self) -> bool {
        match output(
            self.identified()
                .args(["session", "heartbeat", &self.mapping.id]),
        )
        .await
        {
            Ok(beat) if beat.status.success() => {}
            Ok(beat) => {
                let stderr = String::from_utf8_lossy(&beat.stderr);
                if session_over(beat.status.code(), &stderr) {
                    return false;
                }
                eprintln!("Cowchat session heartbeat failed: {}", stderr.trim());
            }
            Err(error) => eprintln!("Cowchat session heartbeat failed: {error}"),
        }
        true
    }

    async fn renew(&self) -> Result<()> {
        loop {
            sleep(self.minute).await;
            if !self.waiter_renews.get() && !self.heartbeat().await {
                return Ok(());
            }
        }
    }

    async fn inspect(&self) -> io::Result<Output> {
        // Session wake refuses global flags, including --url and --agent-id.
        output(self.bound().args(["session", "wake"])).await
    }

    /// None is inconclusive. A failed probe must never downgrade a session.
    async fn probe(&self) -> Option<Mode> {
        if self.mapping.cursor.is_none() || self.mapping.wake_file.is_none() {
            return Some(Mode::Mentions {
                seeds_approvals: false,
            });
        }
        let help = output(self.bound().args(["wait", "--help"])).await.ok()?;
        if !help.status.success() {
            return None;
        }
        let text = std::str::from_utf8(&help.stdout).ok()?;
        if !text.split_whitespace().any(|word| word == "--session-wake") {
            return Some(Mode::Mentions {
                seeds_approvals: false,
            });
        }
        match self.inspect().await.ok()?.status.code() {
            Some(0) => Some(Mode::SessionWake),
            Some(5) => Some(Mode::Mentions {
                seeds_approvals: true,
            }),
            _ => None,
        }
    }

    // Probe independently of traffic, long-running waiters and pauses. A
    // failed check leaves the last definite answer in place. Publish each
    // attempt so a waiter that requested an immediate check can resume.
    async fn modes(&self, modes: watch::Sender<Option<Mode>>, recheck: &Notify) -> Result<()> {
        let mut backoff = self.minute / 4;
        loop {
            let started = Instant::now();
            let next = self.probe().await;
            let previous = *modes.borrow();
            modes.send_replace(next.or(previous));
            let delay = if next.is_some() {
                backoff = self.minute / 4;
                (self.minute * 10).saturating_sub(started.elapsed())
            } else {
                let delay = backoff;
                backoff = (backoff * 2).min(self.minute * 10);
                delay
            };
            tokio::select! {
                _ = sleep(delay) => {}
                _ = recheck.notified() => {}
            }
        }
    }

    fn committed_positions(&self) -> Result<BTreeMap<String, i64>> {
        use rusqlite::{Connection, OpenFlags};
        #[derive(Deserialize)]
        struct State {
            rooms: BTreeMap<String, Room>,
        }
        #[derive(Deserialize)]
        struct Room {
            scanned: i64,
        }

        let Some(path) = &self.mapping.wake_file else {
            return Ok(BTreeMap::new());
        };
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_file() && meta.nlink() == 1 && meta.mode() & 0o077 == 0 => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
            _ => return Err("invalid or non-private Codex wake file".into()),
        }
        let real = path
            .parent()
            .unwrap()
            .canonicalize()?
            .join(path.file_name().unwrap());
        let db = Connection::open_with_flags(
            real,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        db.busy_timeout(Duration::ZERO)?;
        let json: String = db.query_row(
            "SELECT state FROM delivery WHERE singleton=1 AND server=?1 AND session_id=?2",
            [&self.session.url, &self.mapping.id],
            |row| row.get(0),
        )?;
        let state: State = serde_json::from_str(&json)?;
        Ok(state
            .rooms
            .into_iter()
            .map(|(id, room)| (id, room.scanned))
            .collect())
    }

    fn merge_saved(&self, positions: &mut BTreeMap<String, i64>) -> Result<()> {
        // An older bridge ignores takeover and can advance .cursor.json
        // after the hook copies it. Only combine files with the same stem.
        if self.mapping.cursor.is_some() {
            merge_positions(positions, &self.cursor.with_extension("cursor.json"))?;
        } else {
            merge_positions(positions, &self.path.with_extension("cursor"))?;
        }
        merge_positions(positions, &self.cursor)
    }

    fn seed_cursor(&self, seeds_approvals: bool) -> Result<BTreeMap<String, i64>> {
        let mut positions = self.committed_positions()?;
        self.merge_saved(&mut positions)?;
        if positions.is_empty() && seeds_approvals {
            // The current CLI saves all starting positions together.
            // An own-room-only cursor makes old approvals look newly granted.
            return Ok(positions);
        }
        // Registration creates an empty room. Sampling its tip now could
        // skip the first message with a CLI that predates session wakes.
        positions.entry(self.session.room_id.clone()).or_insert(0);
        self.save_positions(&positions)?;
        Ok(positions)
    }

    fn save_waiter_positions(
        &self,
        cursor: &WaitCursor,
        pending: Option<&WakeReference>,
    ) -> Result<()> {
        let WaitCursor::Plain { path, .. } = cursor else {
            return Ok(());
        };
        let mut positions = BTreeMap::new();
        merge_positions(&mut positions, path)?;
        if let Some(reference) = pending {
            // Keep discoveries from an older CLI's working copy, but stop
            // just before the mention until Codex accepts it.
            positions.insert(reference.room.clone(), reference.after_seq);
        }
        // Another listener may have advanced a room during a queue retry.
        self.merge_saved(&mut positions)?;
        self.save_positions(&positions)
    }

    fn save_positions(&self, positions: &BTreeMap<String, i64>) -> Result<()> {
        let mut file = tempfile::NamedTempFile::new_in(self.cursor.parent().unwrap())?;
        serde_json::to_writer(&mut file, positions)?;
        file.persist(&self.cursor)?;
        Ok(())
    }

    // A plain waiter advances its JSON cursor as soon as it prints, before
    // Codex accepts the reference. Keep that write private until acceptance
    // (or an idle exit) so an overlapping resume can still deliver the mention.
    fn wait_cursor(&self, mode: Mode) -> Result<WaitCursor> {
        let Mode::Mentions { seeds_approvals } = mode else {
            return Ok(WaitCursor::Wake(self.mapping.wake_file.clone().unwrap()));
        };
        if self.mapping.cursor.is_none() {
            delivery_path(self.path, &self.cursor, ".cursor.json")?;
        }
        let positions = self.seed_cursor(seeds_approvals)?;
        let dir = tempfile::tempdir_in(self.cursor.parent().unwrap())?;
        let path = dir.path().join(self.cursor.file_name().unwrap());
        if !positions.is_empty() {
            let copy = fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&path)?;
            serde_json::to_writer(copy, &positions)?;
        }
        Ok(WaitCursor::Plain { path, _dir: dir })
    }

    fn waiter(&self, cursor: &WaitCursor, idle: Duration) -> io::Result<Child> {
        let mut cli = self.identified();
        cli.args(["wait", &self.session.room_id, "--approved-rooms"]);
        let path = match cursor {
            WaitCursor::Wake(path) => {
                cli.arg("--session-wake");
                path
            }
            WaitCursor::Plain { path, .. } => {
                cli.args(["--mentions-only", "--since-seq", "tip"])
                    .env("COWCHAT_FALLBACK_CURSOR", &self.cursor);
                path
            }
        };
        cli.args([
            "--loop",
            "--heartbeat-secs",
            "0",
            "--idle-timeout",
            &idle.as_secs().to_string(),
            "--cursor-file",
        ])
        .arg(path)
        .env("COWCHAT_LISTENER_PID", std::process::id().to_string())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
    }

    // The CLI can change while the waiter is running. Check at queue time,
    // including on a retry, before committing a read that Codex cannot run.
    async fn session_commands(&self) -> Option<bool> {
        let help = output(self.bound().args(["session", "--help"]))
            .await
            .ok()?;
        if !help.status.success() {
            return None;
        }
        let text = std::str::from_utf8(&help.stdout).ok()?;
        let has = |command| {
            text.lines()
                .any(|line| line.split_whitespace().next() == Some(command))
        };
        has("start").then(|| has("read") && has("reply"))
    }

    async fn unread(&self, notice: BatchNotice) -> Option<Inbox> {
        #[derive(Deserialize)]
        struct Status {
            unread_ids: Vec<uuid::Uuid>,
        }
        let status = self.inspect().await.ok()?;
        match status.status.code() {
            Some(0) => {
                let inbox: Status = serde_json::from_slice(&status.stdout).ok()?;
                Some(if inbox.unread_ids.contains(&notice.id()) {
                    Inbox::Unread
                } else {
                    Inbox::Read
                })
            }
            Some(2 | 5) => Some(Inbox::Unsupported),
            _ => None,
        }
    }

    /// Printing counts as an announcement even if the queue reply is lost.
    /// Keep the original reference across all retries, without another wait.
    async fn queue(
        &self,
        delivery: &Delivery,
        modes: &watch::Receiver<Option<Mode>>,
        mut retry: bool,
    ) -> Result<QueueOutcome> {
        let thread = &self.mapping.thread_id;
        let mut backoff = self.retry_delay();
        loop {
            if retry {
                if matches!(delivery, Delivery::Batch(_))
                    && *modes.borrow() != Some(Mode::SessionWake)
                {
                    return Ok(QueueOutcome::Recheck);
                }
                if self.thread_status().await != Some(ThreadStatus::Idle) {
                    sleep(self.poll()).await;
                    continue;
                }
                if let Delivery::Batch(notice) = delivery {
                    match self.unread(*notice).await {
                        Some(Inbox::Unread) => {}
                        Some(Inbox::Read) => return Ok(QueueOutcome::AlreadyRead),
                        Some(Inbox::Unsupported) => return Ok(QueueOutcome::Recheck),
                        None => {
                            sleep(backoff).await;
                            backoff = (backoff * 2).min(self.minute);
                            continue;
                        }
                    }
                }
            }
            let result = match delivery {
                Delivery::Batch(notice) => self.codex.queue_batch(thread, *notice, self.cli).await,
                Delivery::Room(reference) => match self.session_commands().await {
                    Some(true) => {
                        self.codex
                            .queue_session_reference(thread, reference, self.cli)
                            .await
                    }
                    Some(false) => {
                        self.codex
                            .queue_legacy_reference(thread, reference, self.cli)
                            .await
                    }
                    None => {
                        sleep(backoff).await;
                        backoff = (backoff * 2).min(self.minute);
                        continue;
                    }
                },
            };
            match result {
                Ok(id) => return Ok(QueueOutcome::Accepted(id)),
                Err(error) => self.report_error("wake", &error),
            }
            retry = true;
            sleep(backoff).await;
            backoff = (backoff * 2).min(self.minute);
        }
    }

    fn save_pending(&self, pending: &Pending) -> Result<()> {
        let path = self.path.with_extension("pause");
        delivery_path(self.path, &path, ".pause")?;
        let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        serde_json::to_writer(
            &mut file,
            &(&self.mapping.id, &self.mapping.thread_id, pending),
        )?;
        file.persist(path)?;
        Ok(())
    }

    fn restore_pending(&self) -> Result<Option<Pending>> {
        let path = self.path.with_extension("pause");
        delivery_path(self.path, &path, ".pause")?;
        let Some(file) = private(&path)? else {
            return Ok(None);
        };
        let (session, thread, pending): (String, String, Pending) = serde_json::from_reader(file)?;
        if session != self.mapping.id || thread != self.mapping.thread_id {
            fs::remove_file(path)?;
            return Ok(None);
        }
        Ok(Some(pending))
    }

    async fn pause(&self, mut pause: Pause) -> Result<()> {
        let remaining =
            (self.minute * 15).saturating_sub(pause.started.elapsed().unwrap_or_default());
        if let Ok(result) = timeout(remaining, self.wait_for_turn(&mut pause)).await {
            result?;
        }
        fs::remove_file(self.path.with_extension("pause"))?;
        Ok(())
    }

    // Only a turn observed after this submission was taken can release the
    // pause. A --no-daemon TUI can take it without showing a turn here.
    async fn wait_for_turn(&self, pause: &mut Pause) -> Result<()> {
        let thread = &self.mapping.thread_id;
        loop {
            if pause.left_at.is_none()
                && matches!(
                    self.codex
                        .submission_pending(thread, &pause.submission)
                        .await,
                    Ok(false)
                )
            {
                pause.left_at = Some(SystemTime::now());
                self.save_pending(&Pending::Paused(pause.clone()))?;
            }
            if let Some(left) = pause.left_at {
                match self.thread_status().await {
                    Some(ThreadStatus::Active) if !pause.active => {
                        pause.active = true;
                        self.save_pending(&Pending::Paused(pause.clone()))?;
                    }
                    Some(ThreadStatus::Idle)
                        if pause.active
                            || left.elapsed().unwrap_or_default() >= self.minute / 2 =>
                    {
                        return Ok(())
                    }
                    _ => {}
                }
            }
            sleep(self.poll()).await;
        }
    }

    async fn submit(
        &self,
        delivery: Delivery,
        cursor: Option<WaitCursor>,
        modes: &mut watch::Receiver<Option<Mode>>,
        recheck: &Notify,
    ) -> Result<()> {
        let retry = cursor.is_none();
        if let Delivery::Batch(notice) = &delivery {
            // A takeover can interrupt even the first call after acceptance
            // but before its reply. The retry checks the queue and unread IDs.
            self.save_pending(&Pending::Retry(*notice))?;
        }
        match self.queue(&delivery, modes, retry).await? {
            QueueOutcome::Accepted(submission) => {
                if let Some(cursor) = cursor {
                    self.save_waiter_positions(&cursor, None)?;
                }
                let pause = Pause {
                    submission,
                    started: SystemTime::now(),
                    left_at: None,
                    active: false,
                };
                self.save_pending(&Pending::Paused(pause.clone()))?;
                self.pause(pause).await?;
            }
            QueueOutcome::AlreadyRead => fs::remove_file(self.path.with_extension("pause"))?,
            QueueOutcome::Recheck => {
                fs::remove_file(self.path.with_extension("pause"))?;
                modes.borrow_and_update();
                recheck.notify_one();
                modes.changed().await?;
            }
        }
        Ok(())
    }

    fn retry_delay(&self) -> Duration {
        (self.minute / 12).max(Duration::from_millis(100))
    }

    async fn run(&self, child: &mut Option<Child>) -> Result<()> {
        // Renew first in case the server has expired this session.
        if !self.heartbeat().await {
            return Ok(());
        }
        let (tx, rx) = watch::channel(None);
        let recheck = Notify::new();
        tokio::select! {
            result = self.modes(tx, &recheck) => result,
            result = self.deliver(child, rx, &recheck) => result,
        }
    }

    async fn deliver(
        &self,
        child: &mut Option<Child>,
        mut modes: watch::Receiver<Option<Mode>>,
        recheck: &Notify,
    ) -> Result<()> {
        let mut backoff = self.retry_delay();
        let idle = Duration::from_secs((self.minute * 60).as_secs());
        match self.restore_pending()? {
            Some(Pending::Paused(pause)) => self.pause(pause).await?,
            Some(Pending::Retry(notice)) => {
                modes.wait_for(Option::is_some).await?;
                self.submit(Delivery::Batch(notice), None, &mut modes, recheck)
                    .await?;
            }
            None => {}
        }
        loop {
            if !self.current()? {
                return Ok(());
            }
            let mode = modes.wait_for(Option::is_some).await?.unwrap();
            let cursor = match self.wait_cursor(mode) {
                Ok(cursor) => cursor,
                Err(error) => {
                    eprintln!("Cowchat cursor seed failed: {error}");
                    sleep(backoff).await;
                    backoff = (backoff * 2).min(self.minute);
                    continue;
                }
            };
            let started = Instant::now();
            *child = Some(self.waiter(&cursor, idle)?);
            self.waiter_renews.set(mode == Mode::SessionWake);
            let output = tokio::select! {
                biased;
                output = waiter_output(child.as_mut().unwrap()) => Some(output?),
                _ = modes.wait_for(|next| *next != Some(mode)) => None,
            };
            self.waiter_renews.set(false);
            let Some(output) = output else {
                // A definite change has superseded the running waiter.
                // Reap it before the other mode opens either cursor.
                let obsolete = child.as_mut().unwrap();
                let _ = obsolete.start_kill();
                obsolete.wait().await?;
                *child = None;
                continue;
            };
            *child = None;
            let code = output.status.code();
            if !finished(code, started.elapsed(), idle) {
                let stderr = String::from_utf8_lossy(&output.stderr);
                if session_over(code, &stderr) {
                    return Ok(());
                }
                if code == Some(2) && mode == Mode::SessionWake {
                    recheck.notify_one();
                    modes.changed().await?;
                }
                eprintln!("Cowchat wait failed: {}", stderr.trim());
            } else if code == Some(2) {
                self.save_waiter_positions(&cursor, None)?;
                backoff = self.retry_delay();
                continue;
            } else if let Some(delivery) = Delivery::parse(mode, &output.stdout) {
                if !self.current()? {
                    return Ok(());
                }
                if let Delivery::Room(reference) = &delivery {
                    self.save_waiter_positions(&cursor, Some(reference))?;
                }
                self.submit(delivery, Some(cursor), &mut modes, recheck)
                    .await?;
                backoff = self.retry_delay();
                continue;
            } else {
                eprintln!("Cowchat wait returned an invalid delivery reference");
            }
            sleep(backoff).await;
            backoff = (backoff * 2).min(self.minute);
        }
    }
}

enum WaitCursor {
    Wake(PathBuf),
    Plain {
        path: PathBuf,
        _dir: tempfile::TempDir,
    },
}

enum Delivery {
    Batch(BatchNotice),
    Room(WakeReference),
}

impl Delivery {
    fn parse(mode: Mode, bytes: &[u8]) -> Option<Self> {
        match mode {
            Mode::SessionWake => BatchNotice::parse(bytes).map(Self::Batch),
            Mode::Mentions { .. } => {
                let message: ChatMessage = serde_json::from_slice(bytes).ok()?;
                let room = uuid::Uuid::parse_str(&message.room_id).ok()?;
                if message.seq <= 0 || room.to_string() != message.room_id {
                    return None;
                }
                Some(Self::Room(WakeReference {
                    target: "codex-session".into(),
                    room: message.room_id,
                    after_seq: message.seq - 1,
                    observed_seq: message.seq,
                    source: "cowchat".into(),
                    event_id: message.message_id,
                    event_type: "cowchat.message".into(),
                }))
            }
        }
    }
}

async fn output(command: &mut Command) -> io::Result<Output> {
    timeout(Duration::from_secs(15), command.output()).await?
}

// Drain both pipes while the waiter runs. Keep the child handle outside the
// cancelled future so handover can reap it before releasing the lock.
async fn waiter_output(child: &mut Child) -> io::Result<Output> {
    let mut out = child.stdout.take().unwrap();
    let mut err = child.stderr.take().unwrap();
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let (status, _, _) = tokio::try_join!(
        child.wait(),
        out.read_to_end(&mut stdout),
        err.read_to_end(&mut stderr)
    )?;
    Ok(Output {
        status,
        stdout,
        stderr,
    })
}

pub async fn listen(mapping_path: &Path) -> Result<()> {
    let Some((mapping, session, session_file)) = load(mapping_path)? else {
        return Ok(());
    };
    if !fs::symlink_metadata(mapping_path.parent().ok_or("missing mapping directory")?)?.is_dir() {
        return Err("Codex mapping directory must not be a link".into());
    }
    let home = directories::BaseDirs::new().ok_or("cannot locate home")?;
    let mut config = CodexConfig::default();
    config.app_server_endpoint = config
        .app_server_endpoint
        .replace("~/", &format!("{}/", home.home_dir().display()));
    let configured = std::env::var("COWCHAT_CLI_BINARY").unwrap_or_else(|_| "cowchat".into());
    let cli = cli_path(&configured, std::env::var_os("PATH").as_deref())
        .ok_or_else(|| format!("the Cowchat CLI `{configured}` was not found"))?;
    let listener = Listener {
        path: mapping_path,
        cursor: mapping
            .cursor
            .clone()
            .unwrap_or_else(|| mapping_path.with_extension("cursor.json")),
        minute: minute(&session.url),
        mapping,
        session,
        session_file,
        cli: cli.to_str().ok_or("the Cowchat CLI path is not UTF-8")?,
        codex: CodexAppServerClient::new(config),
        waiter_renews: Cell::new(false),
        started: Instant::now(),
        thread_seen: Cell::new(false),
        daemon_warning: Cell::new(false),
    };
    let Some(_lock) = listener.hold_lock().await? else {
        return Ok(());
    };
    let mut child = None;
    let result = tokio::select! {
        result = listener.supervise(SystemTime::now()) => result,
        result = listener.watch_thread() => result,
        result = listener.renew() => result,
        result = listener.run(&mut child) => result,
    };
    if let Some(mut child) = child {
        let _ = child.start_kill();
        child.wait().await?;
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn stopped_parent_cannot_keep_session_alive() {
        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = child.id();
        let started = std::process::Command::new("ps")
            .args(["-o", "lstart=", "-p", &pid.to_string()])
            .output()
            .unwrap();
        let mapping = Mapping {
            thread_id: String::new(),
            id: String::new(),
            name: String::new(),
            session_file: None,
            ended: false,
            cursor: None,
            wake_file: None,
            parent_pid: pid,
            parent_started: String::from_utf8_lossy(&started.stdout).trim().to_string(),
        };
        assert!(parent_alive(&mapping).await);
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!parent_alive(&mapping).await);
    }

    fn private(path: &Path, text: &str) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(path, text).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }

    #[test]
    fn an_ended_mapping_stops_the_listener() {
        let dir = std::env::temp_dir().join(format!("cowchat-listener-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let mapping = dir.join("mapping.json");
        let token = dir.join("token.json");
        let id = format!("session:{}", uuid::Uuid::new_v4());
        private(
            &token,
            &serde_json::json!({"id":id,"url":"wss://chat.example/ws","room_id":"r","session_token":"csoc_x"})
                .to_string(),
        );
        let record = |session_file: Option<&Path>, ended: bool| {
            serde_json::json!({
                "thread_id": uuid::Uuid::new_v4().to_string(), "id": id, "name": "Codex · repo",
                "session_file": session_file, "ended": ended,
                "parent_pid": 1, "parent_started": "now",
            })
            .to_string()
        };
        private(&mapping, &record(Some(&token), false));
        assert!(load(&mapping).unwrap().is_some());
        private(&mapping, &record(None, true));
        assert!(load(&mapping).unwrap().is_none());
        // A token file removed by `session end` also means the session ended.
        private(&mapping, &record(Some(&dir.join("gone.json")), false));
        assert!(load(&mapping).unwrap().is_none());
        std::fs::remove_file(&mapping).unwrap();
        assert!(load(&mapping).unwrap().is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn mapped_delivery_files_must_be_unlinked_files_in_the_mapping_directory() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let mapping = dir.path().join("session.json");
        for suffix in [".wake.sqlite", ".cursor"] {
            let path = dir.path().join(format!("session{suffix}"));
            delivery_path(&mapping, &path, suffix).unwrap();
            assert!(delivery_path(&mapping, &mapping, suffix).is_err());
            assert!(delivery_path(
                &mapping,
                &dir.path().join(format!("../bad{suffix}")),
                suffix
            )
            .is_err());
            let other = dir.path().join(format!("other{suffix}"));
            symlink(&other, &path).unwrap();
            assert!(delivery_path(&mapping, &path, suffix).is_err());
            fs::remove_file(&path).unwrap();
            private(&other, "state");
            fs::hard_link(&other, &path).unwrap();
            assert!(delivery_path(&mapping, &path, suffix).is_err());
        }
    }

    #[test]
    fn the_cli_is_named_by_an_absolute_path() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cowchat-cli-path-{}", uuid::Uuid::new_v4()));
        let (first, second) = (dir.join("first"), dir.join("second bin"));
        for folder in [&first, &second] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let not_executable = first.join("cowchat");
        std::fs::write(&not_executable, "").unwrap();
        let cli = second.join("cowchat");
        std::fs::write(&cli, "").unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = std::env::join_paths([
            "relative",
            first.to_str().unwrap(),
            second.to_str().unwrap(),
        ])
        .unwrap();
        // The bare name resolves to the first executable on an absolute PATH entry.
        assert_eq!(cli_path("cowchat", Some(&path)), Some(cli.clone()));
        // An absolute binding, as Cowchat.app records, is used by its real path.
        assert_eq!(
            cli_path(cli.to_str().unwrap(), None),
            Some(std::fs::canonicalize(&cli).unwrap())
        );
        assert_eq!(
            cli_path(not_executable.to_str().unwrap(), Some(&path)),
            None
        );
        assert_eq!(cli_path("bin/cowchat", Some(&path)), None);
        assert_eq!(cli_path("cowchat", None), None);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn only_cowchat_app_and_homebrew_clis_are_trusted() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let root = std::env::temp_dir().join(format!("cowchat-trust-{}", uuid::Uuid::new_v4()));
        let executable = |path: &Path| {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, "").unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        // A Homebrew prefix: bin/cowchat links into the Cellar.
        let brew = root.join("brew");
        let cellar = brew.join("Cellar/cowchat/0.9.17/bin/cowchat");
        executable(&cellar);
        std::fs::create_dir_all(brew.join("bin")).unwrap();
        symlink(&cellar, brew.join("bin/cowchat")).unwrap();
        // A prefix whose bin/cowchat is a plain file, such as a copied build.
        let copied = root.join("copied");
        executable(&copied.join("bin/cowchat"));
        std::fs::create_dir_all(copied.join("Cellar/cowchat")).unwrap();
        assert_eq!(
            trusted_clis(None, None, &[brew.as_path(), copied.as_path()]),
            vec![brew.join("bin/cowchat")]
        );

        // Here the test's own folder stands in for an Applications folder.
        let applications = root.join("Applications");
        let app = applications.join("Cowchat.app/Contents/Helpers/cowchat");
        executable(&app);
        let roots = vec![std::fs::canonicalize(&applications).unwrap()];
        let real_app = std::fs::canonicalize(&app).unwrap();
        assert_eq!(app_cli(&app, &roots), Some(real_app.clone()));
        // Outside the Applications folders: a project, or another volume.
        for elsewhere in ["code/build/Cowchat.app", "Volumes/work/Cowchat.app"] {
            let build = root.join(elsewhere).join("Contents/Helpers/cowchat");
            executable(&build);
            assert_eq!(app_cli(&build, &roots), None, "{elsewhere}");
        }
        // A link to the CLI is refused, and a linked parent is judged by
        // where it resolves: into a project it is refused, into Applications
        // it is trusted under its real path.
        let linked_file = root.join("Linked.app/Contents/Helpers/cowchat");
        std::fs::create_dir_all(linked_file.parent().unwrap()).unwrap();
        symlink(&app, &linked_file).unwrap();
        assert_eq!(app_cli(&linked_file, &roots), None);
        let work = root.join("work/Cowchat.app");
        executable(&work.join("Contents/Helpers/cowchat"));
        symlink(&work, applications.join("Pointer.app")).unwrap();
        assert_eq!(
            app_cli(
                &applications.join("Pointer.app/Contents/Helpers/cowchat"),
                &roots
            ),
            None
        );
        symlink(applications.join("Cowchat.app"), root.join("Shortcut.app")).unwrap();
        assert_eq!(
            app_cli(&root.join("Shortcut.app/Contents/Helpers/cowchat"), &roots),
            Some(real_app.clone())
        );
        // Another shape inside Applications is not it either.
        let loose = applications.join("cowchat");
        executable(&loose);
        assert_eq!(app_cli(&loose, &roots), None);
        // The listener runs, and names, the real path of an absolute binding.
        assert_eq!(
            cli_path(
                root.join("Shortcut.app/Contents/Helpers/cowchat")
                    .to_str()
                    .unwrap(),
                None
            ),
            Some(real_app)
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_fast_exit_2_is_not_an_idle_timeout() {
        let idle = Duration::from_secs(3600);
        assert!(finished(Some(0), Duration::ZERO, idle));
        assert!(finished(Some(3), Duration::ZERO, idle));
        assert!(finished(Some(2), idle, idle));
        // A usage error exits 2 at once; it backs off instead of spinning.
        assert!(!finished(Some(2), Duration::from_millis(30), idle));
        assert!(!finished(Some(1), idle, idle));
        assert!(!finished(None, idle, idle));
    }

    #[test]
    fn only_a_session_that_is_over_stops_the_listener() {
        assert!(session_over(Some(4), ""));
        assert!(session_over(
            Some(1),
            "Error: session heartbeat failed: 401 Unauthorized"
        ));
        assert!(session_over(
            Some(1),
            "Error: session ended or revoked: approved rooms failed: 404 Not Found"
        ));
        assert!(session_over(
            Some(1),
            "Error: session token file is gone; the session ended"
        ));
        assert!(!session_over(
            Some(1),
            "Error: error sending request: operation timed out"
        ));
        assert!(!session_over(
            Some(1),
            "Error: session heartbeat failed: 503 Service Unavailable"
        ));
        // A port or session UUID holding 401 or 404 is not a refusal.
        assert!(!session_over(
            Some(1),
            "Error: error sending request for url (http://127.0.0.1:40401/social/v1/sessions/session:4044a2b1-0000-4000-8000-000000000404/heartbeat)"
        ));
    }
}
