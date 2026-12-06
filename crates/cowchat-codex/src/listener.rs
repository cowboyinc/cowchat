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

/// How long one `cowchat wait` runs without a message before it exits 2.
const WAIT_IDLE: Duration = Duration::from_secs(60);

/// Whether a `wait` run ended as it should: a message (0), the end of a
/// conversation (3), or its idle timeout (2). An exit 2 sooner than that is a
/// usage error, such as a flag an older CLI lacks, and backs off instead of
/// running `wait` again at once.
fn finished(code: Option<i32>, ran: Duration) -> bool {
    matches!(code, Some(0 | 3)) || (code == Some(2) && ran >= WAIT_IDLE)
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
            .env_remove("CODEX_SESSION_ID")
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
        let started = Instant::now();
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
            .args(["--idle-timeout", &WAIT_IDLE.as_secs().to_string()])
            .env("COWCHAT_SESSION_FILE", &session_file)
            .env_remove("CODEX_SESSION_ID")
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
        let finished = finished(output.status.code(), started.elapsed());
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
                .queue_session_reference(&mapping.thread_id, &reference, &cli_binary)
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
        assert!(finished(Some(0), Duration::ZERO));
        assert!(finished(Some(3), Duration::ZERO));
        assert!(finished(Some(2), WAIT_IDLE));
        // A usage error exits 2 at once; it backs off instead of spinning.
        assert!(!finished(Some(2), Duration::from_millis(30)));
        assert!(!finished(Some(1), WAIT_IDLE));
        assert!(!finished(None, WAIT_IDLE));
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
