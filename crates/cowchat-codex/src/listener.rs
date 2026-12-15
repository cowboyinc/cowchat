use cowchat_codex::app_server::{BatchNotice, CodexAppServerClient, ThreadStatus, WakeReference};
use cowchat_codex::config::CodexConfig;
use cowchat_core::ChatMessage;
use fs2::FileExt;
use serde::Deserialize;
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

#[derive(Deserialize)]
struct SessionFile {
    id: String,
    url: String,
    room_id: String,
    session_token: String,
}

/// A live session: its mapping, its token file's contents, and that file.
type LiveSession = (Mapping, SessionFile, PathBuf);

/// The live session, or None once it has ended: the mapping is gone or
/// marked ended, or the token file was removed.
fn load(mapping_path: &Path) -> Result<Option<LiveSession>> {
    fn private(path: &Path) -> Result<Option<fs::File>> {
        let file = match fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
        {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        let meta = file.metadata()?;
        if !meta.is_file() || meta.mode() & 0o077 != 0 {
            return Err("Codex mapping and session token must be private files".into());
        }
        Ok(Some(file))
    }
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

    async fn watch_thread(&self) -> Result<()> {
        loop {
            match self.codex.thread_exists(&self.mapping.thread_id).await {
                Ok(false) => return Ok(()),
                Err(error) => eprintln!("Cowchat Codex thread probe failed: {error}"),
                Ok(true) => {}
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

    fn seed_cursor(&self, seeds_approvals: bool) -> Result<()> {
        // The plain cursor stays authoritative until the wake waiter has
        // committed its import and removed it.
        if self.cursor.try_exists()? {
            return Ok(());
        }
        let mut positions = self.committed_positions()?;
        if positions.is_empty() && seeds_approvals {
            // The current CLI saves all starting positions together.
            // An own-room-only cursor makes old approvals look newly granted.
            return Ok(());
        }
        // Older CLIs need an explicit cursor. Registration creates an empty
        // room, so sampling its tip now could skip the first message.
        positions.entry(self.session.room_id.clone()).or_insert(0);
        self.save_seed(&positions)
    }

    fn save_seed(&self, positions: &BTreeMap<String, i64>) -> Result<()> {
        let mut file = tempfile::NamedTempFile::new_in(self.cursor.parent().unwrap())?;
        serde_json::to_writer(&mut file, positions)?;
        file.persist_noclobber(&self.cursor)?;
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
        self.seed_cursor(seeds_approvals)?;
        let dir = tempfile::tempdir_in(self.cursor.parent().unwrap())?;
        let path = dir.path().join(self.cursor.file_name().unwrap());
        if self.cursor.try_exists()? {
            let mut source = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&self.cursor)?;
            let meta = source.metadata()?;
            if !meta.is_file() || meta.nlink() != 1 {
                return Err("invalid fallback cursor".into());
            }
            let mut copy = fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&path)?;
            io::copy(&mut source, &mut copy)?;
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
                cli.args(["--mentions-only", "--since-seq", "tip"]);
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

    async fn unread(&self, notice: BatchNotice) -> Option<bool> {
        #[derive(Deserialize)]
        struct Inbox {
            unread_ids: Vec<uuid::Uuid>,
        }
        let status = self.inspect().await.ok()?;
        if !status.status.success() {
            return None;
        }
        let inbox: Inbox = serde_json::from_slice(&status.stdout).ok()?;
        Some(inbox.unread_ids.contains(&notice.id()))
    }

    /// Printing counts as an announcement even if the queue reply is lost.
    /// Keep the original reference across all retries, without another wait.
    async fn queue(&self, delivery: &Delivery) -> Result<Option<String>> {
        let thread = &self.mapping.thread_id;
        let mut backoff = self.retry_delay();
        let mut retry = false;
        loop {
            if retry {
                match self.codex.thread_status(thread).await {
                    Ok(ThreadStatus::Deleted) => return Err("Codex thread no longer exists".into()),
                    Ok(ThreadStatus::Idle) => {}
                    Ok(ThreadStatus::Active) | Err(_) => {
                        sleep(self.poll()).await;
                        continue;
                    }
                }
                if let Delivery::Batch(notice) = delivery {
                    match self.unread(*notice).await {
                        Some(true) => {}
                        Some(false) => return Ok(None),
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
                Delivery::Room(reference) => {
                    self.codex
                        .queue_session_reference(thread, reference, self.cli)
                        .await
                }
            };
            match result {
                Ok(id) => return Ok(Some(id)),
                Err(error) => eprintln!("Cowchat Codex wake failed: {error}"),
            }
            retry = true;
            sleep(backoff).await;
            backoff = (backoff * 2).min(self.minute);
        }
    }

    // Only a turn observed after this submission was taken can release the
    // pause. A --no-daemon TUI can take it without showing a turn here.
    async fn pause(&self, submission: &str) -> Result<()> {
        let thread = &self.mapping.thread_id;
        let mut left_at = None;
        let mut active = false;
        loop {
            if left_at.is_none()
                && matches!(
                    self.codex.submission_pending(thread, submission).await,
                    Ok(false)
                )
            {
                left_at = Some(Instant::now());
            }
            if let Some(left) = left_at {
                match self.codex.thread_status(thread).await {
                    Ok(ThreadStatus::Deleted) => return Err("Codex thread no longer exists".into()),
                    Ok(ThreadStatus::Active) => active = true,
                    Ok(ThreadStatus::Idle) if active || left.elapsed() >= self.minute / 2 => {
                        return Ok(())
                    }
                    Ok(ThreadStatus::Idle) | Err(_) => {}
                }
            }
            sleep(self.poll()).await;
        }
    }

    fn retry_delay(&self) -> Duration {
        (self.minute / 12).max(Duration::from_millis(100))
    }

    async fn run(&self, child: &mut Option<Child>) -> Result<()> {
        // Renew first in case the server has expired this session.
        if !self.heartbeat().await {
            return Ok(());
        }
        let mut mode = loop {
            if let Some(mode) = self.probe().await {
                break mode;
            }
            sleep(self.minute * 10).await;
        };
        let mut last_probe = Instant::now();
        let mut backoff = self.retry_delay();
        let idle = Duration::from_secs((self.minute * 60).as_secs());
        loop {
            if !self.current()? {
                return Ok(());
            }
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
            let output = waiter_output(child.as_mut().unwrap()).await?;
            *child = None;
            self.waiter_renews.set(false);
            let code = output.status.code();
            if !finished(code, started.elapsed(), idle) {
                let stderr = String::from_utf8_lossy(&output.stderr);
                if session_over(code, &stderr) {
                    return Ok(());
                }
                eprintln!("Cowchat wait failed: {}", stderr.trim());
            } else if code == Some(2) {
                cursor.commit(&self.cursor)?;
                if last_probe.elapsed() >= self.minute * 10 {
                    mode = self.probe().await.unwrap_or(mode);
                    last_probe = Instant::now();
                }
                backoff = self.retry_delay();
                continue;
            } else if let Some(delivery) = Delivery::parse(mode, &output.stdout) {
                if !self.current()? {
                    return Ok(());
                }
                if let (WaitCursor::Plain { path, .. }, Delivery::Room(reference)) =
                    (&cursor, &delivery)
                {
                    // On its first run a current CLI seeded all approvals. Save
                    // that first snapshot up to, but excluding, this mention.
                    if !self.cursor.try_exists()? {
                        let mut positions: BTreeMap<String, i64> =
                            serde_json::from_slice(&fs::read(path)?)?;
                        positions.insert(reference.room.clone(), reference.after_seq);
                        self.save_seed(&positions)?;
                    }
                }
                if let Some(id) = self.queue(&delivery).await? {
                    cursor.commit(&self.cursor)?;
                    if let Ok(result) = timeout(self.minute * 15, self.pause(&id)).await {
                        result?;
                    }
                }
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

impl WaitCursor {
    fn commit(self, destination: &Path) -> io::Result<()> {
        if let Self::Plain { ref path, .. } = self {
            fs::rename(path, destination)?;
        }
        Ok(())
    }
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
