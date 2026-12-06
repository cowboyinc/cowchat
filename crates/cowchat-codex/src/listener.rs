use cowchat_codex::app_server::{CodexAppServerClient, WakeReference};
use cowchat_codex::config::CodexConfig;
use cowchat_core::ChatMessage;
use fs2::FileExt;
use serde::Deserialize;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tokio::process::Command;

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
    parent_pid: u32,
    parent_started: String,
}

/// How often the listener renews its session, well inside the server's
/// five-minute expiry.
const HEARTBEAT: Duration = Duration::from_secs(60);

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
        return executable(configured).then(|| configured.to_path_buf());
    }
    if configured.components().count() != 1 {
        return None;
    }
    std::env::split_paths(path_var?)
        .filter(|directory| directory.is_absolute())
        .map(|directory| directory.join(configured))
        .find(|candidate| executable(candidate))
}

/// How long the listener waits for the user's login shell to name its
/// `cowchat`.
const SHELL_LOOKUP: Duration = Duration::from_secs(5);

/// What the wake line calls the CLI. Codex runs a woken session's commands in
/// the user's login shell (`$SHELL -lc`), whose profile may put another
/// `cowchat` first, such as Homebrew's 0.9.16. When that shell's `cowchat` is
/// this same file, the line says bare `cowchat`, which Codex runs as written.
/// Otherwise, or when the lookup fails, it names the absolute path; Codex
/// sometimes quotes an absolute path, and its rules can't match a quoted
/// program.
pub(crate) async fn wake_command(
    cli: &Path,
    shell: Option<&std::ffi::OsStr>,
    limit: Duration,
) -> String {
    match shell_cowchat(shell, limit).await {
        Some(found) if same_file(&found, cli) => "cowchat".to_owned(),
        _ => cli.to_string_lossy().into_owned(),
    }
}

/// The file the user's login shell runs for `cowchat`, or None when the
/// lookup fails or takes longer than `limit`. Profiles may print their own
/// output, so the answer follows a marker.
async fn shell_cowchat(shell: Option<&std::ffi::OsStr>, limit: Duration) -> Option<PathBuf> {
    let mut command = Command::new(shell?);
    command
        .args([
            "-lc",
            r#"printf '\ncowchat-path:%s\n' "$(command -v cowchat)""#,
        ])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(limit, command.output())
        .await
        .ok()?
        .ok()?;
    let text = String::from_utf8(output.stdout).ok()?;
    let found = text
        .lines()
        .rev()
        .find_map(|line| line.strip_prefix("cowchat-path:"))?;
    let found = PathBuf::from(found);
    found.is_absolute().then_some(found)
}

fn same_file(a: &Path, b: &Path) -> bool {
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        #[cfg(unix)]
        (Ok(a), Ok(b)) => {
            use std::os::unix::fs::MetadataExt;
            a.dev() == b.dev() && a.ino() == b.ino()
        }
        #[cfg(not(unix))]
        (Ok(_), Ok(_)) => std::fs::canonicalize(a).ok() == std::fs::canonicalize(b).ok(),
        _ => false,
    }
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

fn parent_alive(mapping: &Mapping) -> bool {
    std::process::Command::new("ps")
        .args(["-o", "lstart=", "-p", &mapping.parent_pid.to_string()])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .is_some_and(|output| {
            String::from_utf8_lossy(&output.stdout).trim() == mapping.parent_started
        })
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
fn load(mapping_path: &Path) -> Result<Option<LiveSession>, Box<dyn std::error::Error>> {
    let meta = match std::fs::metadata(mapping_path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return Err("Codex session mapping permissions are too broad".into());
        }
    }
    let mapping: Mapping = serde_json::from_slice(&std::fs::read(mapping_path)?)?;
    let Some(session_file) = mapping.session_file.clone().filter(|_| !mapping.ended) else {
        return Ok(None);
    };
    let session_meta = match std::fs::metadata(&session_file) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if session_meta.permissions().mode() & 0o077 != 0 {
            return Err("Codex session token permissions are too broad".into());
        }
    }
    if !session_meta.is_file() {
        return Err("Codex session token is not a file".into());
    }
    let session: SessionFile = serde_json::from_slice(&std::fs::read(&session_file)?)?;
    if mapping.id != session.id || !session.session_token.starts_with("csoc_") {
        return Err("Codex session mapping does not match its token".into());
    }
    uuid::Uuid::parse_str(&mapping.thread_id)?;
    Ok(Some((mapping, session, session_file)))
}

/// Renew the session. False only when the session is over; any other failure
/// is retried at the next heartbeat.
async fn heartbeat(
    cli_binary: &str,
    mapping: &Mapping,
    session: &SessionFile,
    session_file: &Path,
) -> bool {
    let mut command = Command::new(cli_binary);
    command.kill_on_drop(true);
    let beat = tokio::time::timeout(
        Duration::from_secs(15),
        command
            .args(["--url", &session.url, "--name", &mapping.name])
            .args([
                "--agent-id",
                &mapping.id,
                "session",
                "heartbeat",
                &mapping.id,
            ])
            .env("COWCHAT_SESSION_FILE", session_file)
            .output(),
    )
    .await;
    match beat {
        Ok(Ok(output)) if !output.status.success() => {
            let stderr = String::from_utf8_lossy(&output.stderr);
            if session_over(output.status.code(), &stderr) {
                return false;
            }
            eprintln!("Cowchat session heartbeat failed: {}", stderr.trim());
        }
        Ok(Ok(_)) => {}
        Ok(Err(error)) => eprintln!("Cowchat session heartbeat failed: {error}"),
        Err(_) => eprintln!("Cowchat session heartbeat timed out"),
    }
    true
}

pub async fn listen(mapping_path: &Path) -> Result<(), Box<dyn std::error::Error>> {
    let lock_path = mapping_path.with_extension("lock");
    let lock = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(lock_path)?;
    if let Err(error) = lock.try_lock_exclusive() {
        if error.kind() == std::io::ErrorKind::WouldBlock {
            return Ok(());
        }
        return Err(error.into());
    }
    let home = directories::BaseDirs::new()
        .ok_or("cannot locate home")?
        .home_dir()
        .to_path_buf();
    let mut config = CodexConfig::default();
    config.app_server_endpoint = config
        .app_server_endpoint
        .replace("~/", &format!("{}/", home.display()));
    let codex = CodexAppServerClient::new(config);
    let configured = std::env::var("COWCHAT_CLI_BINARY").unwrap_or_else(|_| "cowchat".into());
    let cli_binary = cli_path(&configured, std::env::var_os("PATH").as_deref())
        .ok_or_else(|| format!("the Cowchat CLI `{configured}` was not found"))?;
    let wake_cli = wake_command(
        &cli_binary,
        std::env::var_os("SHELL").as_deref(),
        SHELL_LOOKUP,
    )
    .await;
    let cli_binary = cli_binary
        .to_str()
        .ok_or("the Cowchat CLI path is not UTF-8")?
        .to_owned();
    let cursor = mapping_path.with_extension("cursor.json");
    let mut backoff = Duration::from_secs(5);
    let mut last_heartbeat: Option<Instant> = None;
    loop {
        let Some((mapping, session, session_file)) = load(mapping_path)? else {
            return Ok(());
        };
        if !parent_alive(&mapping) {
            return Err("Codex parent process exited".into());
        }
        // Renew before asking Codex anything, so the session stays alive
        // while the app server is down.
        if last_heartbeat.is_none_or(|at| at.elapsed() >= HEARTBEAT) {
            if !heartbeat(&cli_binary, &mapping, &session, &session_file).await {
                return Ok(());
            }
            last_heartbeat = Some(Instant::now());
        }
        match codex.thread_exists(&mapping.thread_id).await {
            Ok(false) => return Err("Codex thread no longer exists".into()),
            Err(error) => {
                eprintln!("Cowchat Codex thread probe failed: {error}");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
            Ok(true) => {}
        }
        let temporary = mapping_path.with_extension(format!("{}.cursor.tmp", uuid::Uuid::new_v4()));
        if cursor.exists() {
            std::fs::copy(&cursor, &temporary)?;
        }
        let mut wait = Command::new(&cli_binary);
        wait.kill_on_drop(true);
        let output = wait
            .args([
                "--url",
                &session.url,
                "--name",
                &mapping.name,
                "--agent-id",
                &mapping.id,
                "wait",
                &session.room_id,
                "--approved-rooms",
                "--mentions-only",
                "--loop",
                "--heartbeat-secs",
                "0",
                "--cursor-file",
            ])
            .arg(&temporary)
            .args(["--idle-timeout", "60"])
            .env("COWCHAT_SESSION_FILE", &session_file)
            .output();
        let output = tokio::time::timeout(Duration::from_secs(360), output).await;
        // `wait` locks `<cursor>.lock` beside the cursor it was given, which
        // here is a copy made for this one run.
        let mut wait_lock = temporary.clone().into_os_string();
        wait_lock.push(".lock");
        let _ = std::fs::remove_file(wait_lock);
        let output = match output {
            Ok(result) => result?,
            Err(_) => {
                let _ = std::fs::remove_file(&temporary);
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
        };
        let finished = output.status.success() || matches!(output.status.code(), Some(2 | 3));
        if !finished
            && session_over(
                output.status.code(),
                &String::from_utf8_lossy(&output.stderr),
            )
        {
            let _ = std::fs::remove_file(&temporary);
            return Ok(());
        }
        let mut delivered = true;
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            let message: ChatMessage = match serde_json::from_str(line) {
                Ok(message) => message,
                Err(_) => continue,
            };
            let reference = WakeReference {
                target: "codex-session".into(),
                room: message.room_id.clone(),
                after_seq: message.seq.saturating_sub(1),
                observed_seq: message.seq,
                source: "cowchat".into(),
                event_id: message.message_id.clone(),
                event_type: "cowchat.message".into(),
            };
            if let Err(error) = codex
                .queue_session_reference(&mapping.thread_id, &reference, &wake_cli)
                .await
            {
                eprintln!("Cowchat Codex wake failed: {error}");
                delivered = false;
                break;
            }
        }
        if delivered && finished {
            backoff = Duration::from_secs(5);
            if temporary.exists() {
                std::fs::rename(&temporary, &cursor)?;
            }
        } else {
            // A failed wait or wake keeps the old cursor, so the same messages
            // come back on the next run.
            let _ = std::fs::remove_file(&temporary);
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(Duration::from_secs(60));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stopped_parent_cannot_keep_session_alive() {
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
            parent_pid: pid,
            parent_started: String::from_utf8_lossy(&started.stdout).trim().to_string(),
        };
        assert!(parent_alive(&mapping));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!parent_alive(&mapping));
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
        // An absolute binding, as Cowchat.app records, is used as it is.
        assert_eq!(cli_path(cli.to_str().unwrap(), None), Some(cli.clone()));
        assert_eq!(
            cli_path(not_executable.to_str().unwrap(), Some(&path)),
            None
        );
        assert_eq!(cli_path("bin/cowchat", Some(&path)), None);
        assert_eq!(cli_path("cowchat", None), None);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A stand-in for the user's login shell: it prints a profile's noise,
    /// then answers the lookup with `answer`, after `delay` seconds.
    fn fake_shell(dir: &Path, name: &str, answer: Option<&Path>, delay: u32) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let shell = dir.join(name);
        let reply = answer.map_or_else(
            || "exit 1".to_owned(),
            |path| format!("printf '\\ncowchat-path:%s\\n' '{}'", path.display()),
        );
        std::fs::write(
            &shell,
            format!("#!/bin/sh\nsleep {delay}\necho 'Welcome back'\n{reply}\n"),
        )
        .unwrap();
        std::fs::set_permissions(&shell, std::fs::Permissions::from_mode(0o755)).unwrap();
        shell
    }

    #[tokio::test]
    async fn the_wake_line_says_cowchat_only_when_codex_runs_the_same_file() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = std::env::temp_dir().join(format!("cowchat-wake-cli-{}", uuid::Uuid::new_v4()));
        let app = dir.join("Cowchat.app/Contents/Helpers");
        std::fs::create_dir_all(&app).unwrap();
        let cli = app.join("cowchat");
        std::fs::write(&cli, "").unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        // Homebrew links its bin folder to the real file, as here.
        let linked = dir.join("bin");
        std::fs::create_dir_all(&linked).unwrap();
        symlink(&cli, linked.join("cowchat")).unwrap();
        // Homebrew's own 0.9.16, a different file.
        let older = dir.join("homebrew/bin");
        std::fs::create_dir_all(&older).unwrap();
        std::fs::write(older.join("cowchat"), "").unwrap();
        let limit = Duration::from_secs(5);
        let cli_text = cli.to_string_lossy().into_owned();

        let same = fake_shell(&dir, "same", Some(&linked.join("cowchat")), 0);
        assert_eq!(
            wake_command(&cli, Some(same.as_os_str()), limit).await,
            "cowchat"
        );
        let other = fake_shell(&dir, "other", Some(&older.join("cowchat")), 0);
        assert_eq!(
            wake_command(&cli, Some(other.as_os_str()), limit).await,
            cli_text
        );
        let failing = fake_shell(&dir, "failing", None, 0);
        assert_eq!(
            wake_command(&cli, Some(failing.as_os_str()), limit).await,
            cli_text
        );
        let slow = fake_shell(&dir, "slow", Some(&cli), 5);
        let started = Instant::now();
        assert_eq!(
            wake_command(&cli, Some(slow.as_os_str()), Duration::from_millis(300)).await,
            cli_text
        );
        assert!(started.elapsed() < Duration::from_secs(3));
        let missing = dir.join("no-such-shell");
        assert_eq!(
            wake_command(&cli, Some(missing.as_os_str()), limit).await,
            cli_text
        );
        assert_eq!(wake_command(&cli, None, limit).await, cli_text);
        std::fs::remove_dir_all(dir).unwrap();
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
