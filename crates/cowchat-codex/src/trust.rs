//! Trusting Cowchat's Codex hooks. Codex runs a hook from `hooks.json` only once `config.toml` records its hash under
//! `hooks.state`, and skips an untrusted one without a word. `cowchat-codex trust` writes those records through the
//! managed app-server's `config/value/write`, as Codex's own approval prompt does, for Cowchat's entries only, and
//! then reads `hooks/list` back to see that Codex trusts every one.

use crate::app_server::{AppServerConnection, AppServerError, CodexAppServerClient};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};

/// One of the events install hooks: its name in `hooks.json`, its name in `hooks/list`, and the most seconds Codex
/// lets that event's hook run, when it caps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HookEvent {
    pub config_name: &'static str,
    pub listed_name: &'static str,
    pub timeout_cap: Option<u64>,
}

/// Install's five events. Each has a job in the hook: SessionStart registers the session and starts its listener,
/// UserPromptSubmit, PermissionRequest and Stop send presence and the heartbeat, and SessionEnd ends the session.
/// Codex 0.174 caps a SessionEnd hook at 3 seconds and lists it so.
pub const EVENTS: [HookEvent; 5] = [
    HookEvent {
        config_name: "SessionStart",
        listed_name: "sessionStart",
        timeout_cap: None,
    },
    HookEvent {
        config_name: "UserPromptSubmit",
        listed_name: "userPromptSubmit",
        timeout_cap: None,
    },
    HookEvent {
        config_name: "PermissionRequest",
        listed_name: "permissionRequest",
        timeout_cap: None,
    },
    HookEvent {
        config_name: "Stop",
        listed_name: "stop",
        timeout_cap: None,
    },
    HookEvent {
        config_name: "SessionEnd",
        listed_name: "sessionEnd",
        timeout_cap: Some(3),
    },
];

/// The timeout install writes for every hook.
pub const INSTALL_TIMEOUT_SECONDS: u64 = 20;

/// The command install writes for every hook: `python3` with the hook script in one shell word.
pub fn hook_command(home: &Path) -> String {
    let script = home.join(".cowchat/codex-hook/session.py");
    format!(
        "python3 '{}'",
        script.display().to_string().replace('\'', "'\\''")
    )
}

/// Where `trust` records what it trusted, which the app reads when Codex's app-server doesn't answer.
pub fn record_path(home: &Path) -> PathBuf {
    home.join(".cowchat/codex-hook/trusted.json")
}

/// One of Cowchat's hooks as `hooks/list` gives it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListedHook {
    pub event: &'static str,
    pub key: String,
    /// The hash to trust: `currentHash` up to any slash. A plugin's hook lists two hashes joined by a slash; one in
    /// `hooks.json` lists one.
    pub hash: String,
    pub trusted: bool,
    pub enabled: bool,
}

/// What `trust` trusted, by event, key and hash.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrustedHook {
    pub event: String,
    pub key: String,
    pub hash: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct TrustRecord {
    pub hooks_path: PathBuf,
    pub hooks: Vec<TrustedHook>,
}

#[derive(Debug, thiserror::Error)]
pub enum TrustError {
    #[error("{0}")]
    AppServer(#[from] AppServerError),
    #[error("Codex lists none of Cowchat's hooks. Run `cowchat-codex install` first.")]
    NoneListed,
    #[error("Codex doesn't list Cowchat's {0} hook. Run `cowchat-codex install` again.")]
    Missing(&'static str),
    #[error("Codex doesn't trust Cowchat's {0} hook.")]
    Untrusted(&'static str),
    #[error("Cowchat's {0} hook is turned off in Codex.")]
    Disabled(&'static str),
    #[error("Codex listed Cowchat's hooks differently after trusting them. Try again.")]
    Changed,
    #[error("could not record the trusted hooks: {0}")]
    Record(#[from] std::io::Error),
}

/// Cowchat's hooks as install wrote them: in `hooks.json` in the Codex home, with install's command.
pub struct InstalledHooks {
    pub hooks_path: PathBuf,
    pub command: String,
}

impl InstalledHooks {
    pub fn new(home: &Path, codex_home: &Path) -> Self {
        Self {
            hooks_path: codex_home.join("hooks.json"),
            command: hook_command(home),
        }
    }

    /// Cowchat's entries in a `hooks/list` result: those from install's `hooks.json`, for one of install's events,
    /// with exactly install's command, and with install's timeout or Codex's cap of it. A person's own hook, even
    /// beside Cowchat's under the same event, is never one of them.
    pub fn entries(&self, listing: &Value) -> Vec<ListedHook> {
        let hooks_path = same_file_key(&self.hooks_path);
        listing["data"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|scope| scope["hooks"].as_array().into_iter().flatten())
            .filter_map(|hook| {
                let event = EVENTS
                    .iter()
                    .find(|event| hook["eventName"].as_str() == Some(event.listed_name))?;
                let timeout = hook["timeoutSec"].as_u64()?;
                let expected = event.timeout_cap.map_or(INSTALL_TIMEOUT_SECONDS, |cap| {
                    cap.min(INSTALL_TIMEOUT_SECONDS)
                });
                let source = hook["sourcePath"].as_str()?;
                let ours = hook["handlerType"].as_str() == Some("command")
                    && hook["command"].as_str() == Some(self.command.as_str())
                    && (timeout == expected || timeout == INSTALL_TIMEOUT_SECONDS)
                    && same_file_key(Path::new(source)) == hooks_path;
                let current = hook["currentHash"].as_str()?;
                ours.then(|| ListedHook {
                    event: event.config_name,
                    key: hook["key"].as_str().unwrap_or_default().to_string(),
                    hash: current.split('/').next().unwrap_or(current).to_string(),
                    trusted: hook["trustStatus"].as_str() == Some("trusted"),
                    enabled: hook["enabled"].as_bool() == Some(true),
                })
            })
            .filter(|hook| !hook.key.is_empty() && !hook.hash.is_empty())
            .collect()
    }
}

/// A path compared as the file it names, so a link to `hooks.json`, which install writes through, matches.
fn same_file_key(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

/// Whether every one of install's events is listed, and every Cowchat entry is trusted and turned on.
pub fn check(entries: &[ListedHook]) -> Result<(), TrustError> {
    if entries.is_empty() {
        return Err(TrustError::NoneListed);
    }
    for event in EVENTS {
        if !entries.iter().any(|hook| hook.event == event.config_name) {
            return Err(TrustError::Missing(event.config_name));
        }
    }
    if let Some(hook) = entries.iter().find(|hook| !hook.trusted) {
        return Err(TrustError::Untrusted(hook.event));
    }
    if let Some(hook) = entries.iter().find(|hook| !hook.enabled) {
        return Err(TrustError::Disabled(hook.event));
    }
    Ok(())
}

async fn list(connection: &mut AppServerConnection, cwd: &Path) -> Result<Value, AppServerError> {
    connection
        .request("hooks/list", json!({"cwds": [cwd]}))
        .await
}

/// Reads Codex's listing and says whether Codex trusts every one of Cowchat's hooks. The outer error is the
/// app-server's, when it doesn't answer.
pub async fn check_codex(
    client: &CodexAppServerClient,
    installed: &InstalledHooks,
    cwd: &Path,
) -> Result<Result<(), TrustError>, AppServerError> {
    let mut connection = client.connect("cowchat_codex_trust").await?;
    let listing = list(&mut connection, cwd).await?;
    Ok(check(&installed.entries(&listing)))
}

/// Trusts Cowchat's hooks: lists them, writes each one's listed hash under `hooks.state` with `upsert`, which leaves
/// every other entry there alone, and lists again. It fails unless the second listing shows the same hooks, each
/// trusted and on, for all five events. Then it records them at `record`.
pub async fn trust(
    client: &CodexAppServerClient,
    installed: &InstalledHooks,
    cwd: &Path,
    record: &Path,
) -> Result<Vec<TrustedHook>, TrustError> {
    let mut connection = client.connect("cowchat_codex_trust").await?;
    let first = installed.entries(&list(&mut connection, cwd).await?);
    if first.is_empty() {
        return Err(TrustError::NoneListed);
    }
    if let Some(event) = EVENTS
        .iter()
        .find(|event| !first.iter().any(|hook| hook.event == event.config_name))
    {
        return Err(TrustError::Missing(event.config_name));
    }
    // The keys hold dots and slashes, so they go in as the value's keys rather than in the key path.
    let value: Map<String, Value> = first
        .iter()
        .map(|hook| (hook.key.clone(), json!({"trusted_hash": hook.hash})))
        .collect();
    connection
        .request(
            "config/value/write",
            json!({"keyPath": "hooks.state", "mergeStrategy": "upsert", "value": value}),
        )
        .await?;
    // Codex answers ok even for a write that lands somewhere it never reads, so only its listing counts.
    let second = installed.entries(&list(&mut connection, cwd).await?);
    let named = |hooks: &[ListedHook]| {
        let mut named: Vec<(String, String)> = hooks
            .iter()
            .map(|hook| (hook.key.clone(), hook.hash.clone()))
            .collect();
        named.sort();
        named
    };
    if named(&first) != named(&second) {
        return Err(TrustError::Changed);
    }
    check(&second)?;
    let trusted: Vec<TrustedHook> = second
        .iter()
        .map(|hook| TrustedHook {
            event: hook.event.to_string(),
            key: hook.key.clone(),
            hash: hook.hash.clone(),
        })
        .collect();
    save_record(
        record,
        &TrustRecord {
            hooks_path: installed.hooks_path.clone(),
            hooks: trusted.clone(),
        },
    )?;
    Ok(trusted)
}

fn save_record(path: &Path, record: &TrustRecord) -> Result<(), std::io::Error> {
    let directory = path.parent().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "no folder for the record")
    })?;
    std::fs::create_dir_all(directory)?;
    let temporary = directory.join(format!(".trusted-{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temporary, serde_json::to_vec_pretty(record)?)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o600))?;
    }
    std::fs::rename(temporary, path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::CodexConfig;
    use futures_util::{SinkExt, StreamExt};
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex};
    use tokio::net::TcpListener;
    use tokio_tungstenite::accept_async;
    use tokio_tungstenite::tungstenite::protocol::Message;

    const HOME: &str = "/Users/someone";

    fn installed() -> InstalledHooks {
        InstalledHooks::new(Path::new(HOME), &Path::new(HOME).join(".codex"))
    }

    /// A hook as `hooks/list` gives it, without its trust status, which the fake app-server adds.
    fn hook(event: &str, group: usize, command: &str, timeout: u64, hash: &str) -> Value {
        let source = format!("{HOME}/.codex/hooks.json");
        let snake = match event {
            "sessionStart" => "session_start",
            "userPromptSubmit" => "user_prompt_submit",
            "permissionRequest" => "permission_request",
            "sessionEnd" => "session_end",
            other => other,
        };
        json!({
            "key": format!("{source}:{snake}:{group}:0"),
            "eventName": event,
            "handlerType": "command",
            "command": command,
            "timeoutSec": timeout,
            "sourcePath": source,
            "source": "user",
            "enabled": true,
            "isManaged": false,
            "currentHash": hash,
        })
    }

    /// Install's five hooks, as Codex 0.174 lists them: SessionEnd capped at 3 seconds.
    fn cowchat_hooks(session_start_group: usize) -> Vec<Value> {
        let command = hook_command(Path::new(HOME));
        vec![
            hook("permissionRequest", 0, &command, 20, "sha256:aa"),
            hook(
                "sessionStart",
                session_start_group,
                &command,
                20,
                "sha256:bb",
            ),
            hook("sessionEnd", 0, &command, 3, "sha256:cc"),
            hook("userPromptSubmit", 0, &command, 20, "sha256:dd"),
            hook("stop", 0, &command, 20, "sha256:ee"),
        ]
    }

    /// The fake app-server's state: the hooks it lists, the `hooks.state` table it keeps, and every write.
    #[derive(Default)]
    struct Codex {
        hooks: Vec<Value>,
        /// What the listing shows after the first `hooks/list`, as if `hooks.json` changed meanwhile.
        hooks_after_first_list: Option<Vec<Value>>,
        /// Answers ok to a write and keeps nothing, as Codex does for a key path it never reads.
        drops_writes: bool,
        state: HashMap<String, Value>,
        writes: Vec<Value>,
        lists: usize,
    }

    impl Codex {
        fn listing(&self) -> Value {
            let hooks: Vec<Value> = self
                .hooks
                .iter()
                .map(|hook| {
                    let mut hook = hook.clone();
                    let key = hook["key"].as_str().unwrap().to_string();
                    let current = hook["currentHash"].as_str().unwrap().to_string();
                    let hash = current.split('/').next().unwrap();
                    let entry = self.state.get(&key);
                    if entry.and_then(|entry| entry["enabled"].as_bool()) == Some(false) {
                        hook["enabled"] = json!(false);
                    }
                    let trusted =
                        entry.and_then(|entry| entry["trusted_hash"].as_str()) == Some(hash);
                    hook["trustStatus"] = json!(if trusted { "trusted" } else { "untrusted" });
                    hook
                })
                .collect();
            json!({"data": [{"cwd": HOME, "hooks": hooks, "warnings": [], "errors": []}]})
        }
    }

    /// A fake Codex app-server over a WebSocket, answering `initialize`, `hooks/list` and `config/value/write` as
    /// Codex 0.174 does, for as many connections as come.
    async fn fake_codex(codex: Arc<Mutex<Codex>>) -> CodexAppServerClient {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let codex = codex.clone();
                tokio::spawn(async move {
                    let mut ws = accept_async(stream).await.unwrap();
                    while let Some(Ok(Message::Text(text))) = ws.next().await {
                        let request: Value = serde_json::from_str(&text).unwrap();
                        let method = request["method"].as_str().unwrap().to_string();
                        if method == "initialized" {
                            continue;
                        }
                        let result = {
                            let mut codex = codex.lock().unwrap();
                            match method.as_str() {
                                "initialize" => json!({"userAgent": "fake"}),
                                "hooks/list" => {
                                    assert_eq!(request["params"]["cwds"], json!([HOME]));
                                    let listing = codex.listing();
                                    codex.lists += 1;
                                    if let Some(after) = codex.hooks_after_first_list.take() {
                                        codex.hooks = after;
                                    }
                                    listing
                                }
                                "config/value/write" => {
                                    let params = request["params"].clone();
                                    codex.writes.push(params.clone());
                                    let upsert_at_state = params["keyPath"] == "hooks.state"
                                        && params["mergeStrategy"] == "upsert";
                                    if upsert_at_state && !codex.drops_writes {
                                        for (key, entry) in params["value"].as_object().unwrap() {
                                            let kept =
                                                codex.state.entry(key.clone()).or_insert(json!({}));
                                            for (field, value) in entry.as_object().unwrap() {
                                                kept[field] = value.clone();
                                            }
                                        }
                                    }
                                    json!({"status": "ok", "version": "sha256:new"})
                                }
                                other => panic!("unexpected method {other}"),
                            }
                        };
                        let reply = json!({"id": request["id"], "result": result});
                        ws.send(Message::Text(reply.to_string().into()))
                            .await
                            .unwrap();
                    }
                });
            }
        });
        CodexAppServerClient::new(CodexConfig {
            app_server_endpoint: format!("ws://{address}"),
            bearer_token_env: None,
            request_timeout_seconds: 2,
            wake_lease_seconds: 30,
        })
    }

    fn scratch() -> PathBuf {
        let path =
            std::env::temp_dir().join(format!("cowchat-codex-trust-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&path).unwrap();
        path
    }

    async fn run(codex: &Arc<Mutex<Codex>>, record: &Path) -> Result<Vec<TrustedHook>, TrustError> {
        let client = fake_codex(codex.clone()).await;
        trust(&client, &installed(), Path::new(HOME), record).await
    }

    #[tokio::test]
    async fn trusts_only_cowchats_hooks_at_their_listed_index_and_leaves_a_persons_own() {
        let persons = hook("sessionStart", 0, "~/bin/my-start-hook", 20, "sha256:mine");
        let persons_stop = hook(
            "stop",
            1,
            "python3 '/Users/someone/elsewhere.py'",
            20,
            "sha256:theirs",
        );
        let mut hooks = vec![persons.clone()];
        hooks.extend(cowchat_hooks(1));
        hooks.push(persons_stop);
        let codex = Arc::new(Mutex::new(Codex {
            hooks,
            ..Codex::default()
        }));
        let scratch = scratch();
        let record = scratch.join("trusted.json");

        let trusted = run(&codex, &record).await.unwrap();

        let codex = codex.lock().unwrap();
        assert_eq!(codex.lists, 2, "listed once to trust and once to check");
        assert_eq!(codex.writes.len(), 1);
        let write = &codex.writes[0];
        assert_eq!(write["keyPath"], "hooks.state");
        assert_eq!(
            write["mergeStrategy"], "upsert",
            "never replace, which drops a person's entries"
        );
        let mut written: Vec<&String> = write["value"].as_object().unwrap().keys().collect();
        written.sort();
        let source = format!("{HOME}/.codex/hooks.json");
        assert_eq!(
            written,
            vec![
                &format!("{source}:permission_request:0:0"),
                &format!("{source}:session_end:0:0"),
                &format!("{source}:session_start:1:0"),
                &format!("{source}:stop:0:0"),
                &format!("{source}:user_prompt_submit:0:0"),
            ],
            "Cowchat's SessionStart is second under its event, and the person's first is left alone"
        );
        assert_eq!(
            write["value"][format!("{source}:session_start:1:0")],
            json!({"trusted_hash": "sha256:bb"})
        );
        let listing = codex.listing();
        let person = listing["data"][0]["hooks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|hook| hook["command"] == "~/bin/my-start-hook")
            .unwrap();
        assert_eq!(person["trustStatus"], "untrusted");

        assert_eq!(trusted.len(), 5);
        let saved: TrustRecord = serde_json::from_slice(&std::fs::read(&record).unwrap()).unwrap();
        assert_eq!(saved.hooks, trusted);
        assert_eq!(saved.hooks_path, PathBuf::from(&source));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&record).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn a_second_listing_that_changed_fails() {
        // A person adds a SessionStart hook while Cowchat trusts its own, which moves Cowchat's to the next index.
        let mut after = vec![hook(
            "sessionStart",
            0,
            "~/bin/my-start-hook",
            20,
            "sha256:mine",
        )];
        after.extend(cowchat_hooks(1));
        let codex = Arc::new(Mutex::new(Codex {
            hooks: cowchat_hooks(0),
            hooks_after_first_list: Some(after),
            ..Codex::default()
        }));
        let scratch = scratch();
        let result = run(&codex, &scratch.join("trusted.json")).await;
        assert!(matches!(result, Err(TrustError::Changed)), "{result:?}");
        assert!(!scratch.join("trusted.json").exists());
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn a_write_codex_answers_but_never_keeps_fails() {
        // A key path quoted wrongly still gets "ok"; only the listing shows nothing was trusted.
        let codex = Arc::new(Mutex::new(Codex {
            hooks: cowchat_hooks(0),
            drops_writes: true,
            ..Codex::default()
        }));
        let scratch = scratch();
        let result = run(&codex, &scratch.join("trusted.json")).await;
        assert!(
            matches!(result, Err(TrustError::Untrusted(_))),
            "{result:?}"
        );
        assert!(!scratch.join("trusted.json").exists());
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn a_missing_session_start_fails_before_writing() {
        let hooks: Vec<Value> = cowchat_hooks(0)
            .into_iter()
            .filter(|hook| hook["eventName"] != "sessionStart")
            .collect();
        let codex = Arc::new(Mutex::new(Codex {
            hooks,
            ..Codex::default()
        }));
        let scratch = scratch();
        let result = run(&codex, &scratch.join("trusted.json")).await;
        assert!(
            matches!(result, Err(TrustError::Missing("SessionStart"))),
            "{result:?}"
        );
        assert!(codex.lock().unwrap().writes.is_empty());
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn an_empty_listing_fails_before_writing() {
        let codex = Arc::new(Mutex::new(Codex::default()));
        let scratch = scratch();
        let result = run(&codex, &scratch.join("trusted.json")).await;
        assert!(matches!(result, Err(TrustError::NoneListed)), "{result:?}");
        assert!(codex.lock().unwrap().writes.is_empty());
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn a_hook_the_person_turned_off_is_not_connected() {
        let source = format!("{HOME}/.codex/hooks.json");
        let codex = Arc::new(Mutex::new(Codex {
            hooks: cowchat_hooks(0),
            state: HashMap::from([(format!("{source}:stop:0:0"), json!({"enabled": false}))]),
            ..Codex::default()
        }));
        let scratch = scratch();
        let result = run(&codex, &scratch.join("trusted.json")).await;
        assert!(
            matches!(result, Err(TrustError::Disabled("Stop"))),
            "{result:?}"
        );
        // The upsert kept the person's choice.
        assert_eq!(
            codex.lock().unwrap().state[&format!("{source}:stop:0:0")]["enabled"],
            false
        );
        let client = fake_codex(codex.clone()).await;
        let checked = check_codex(&client, &installed(), Path::new(HOME))
            .await
            .unwrap();
        assert!(matches!(checked, Err(TrustError::Disabled("Stop"))));
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[tokio::test]
    async fn check_reports_trust_revoked_and_restored() {
        let codex = Arc::new(Mutex::new(Codex {
            hooks: cowchat_hooks(0),
            ..Codex::default()
        }));
        let client = fake_codex(codex.clone()).await;
        let before = check_codex(&client, &installed(), Path::new(HOME))
            .await
            .unwrap();
        assert!(matches!(before, Err(TrustError::Untrusted(_))));
        let scratch = scratch();
        run(&codex, &scratch.join("trusted.json")).await.unwrap();
        let after = check_codex(&client, &installed(), Path::new(HOME))
            .await
            .unwrap();
        assert!(after.is_ok(), "{after:?}");
        assert!(
            codex.lock().unwrap().writes.len() == 1,
            "check never writes"
        );
        // A person's hook added ahead of Cowchat's moves Cowchat's key, which Codex then lists untrusted.
        let mut moved = vec![hook(
            "sessionStart",
            0,
            "~/bin/my-start-hook",
            20,
            "sha256:mine",
        )];
        moved.extend(cowchat_hooks(1));
        codex.lock().unwrap().hooks = moved;
        let revoked = check_codex(&client, &installed(), Path::new(HOME))
            .await
            .unwrap();
        assert!(
            matches!(revoked, Err(TrustError::Untrusted("SessionStart"))),
            "{revoked:?}"
        );
        std::fs::remove_dir_all(scratch).unwrap();
    }

    #[test]
    fn only_install_s_command_file_and_timeout_count_as_cowchat_s() {
        let installed = installed();
        let command = hook_command(Path::new(HOME));
        let listing = |hooks: Vec<Value>| {
            let mut hooks = hooks;
            for hook in &mut hooks {
                hook["trustStatus"] = json!("untrusted");
            }
            json!({"data": [{"hooks": hooks}]})
        };
        let mut elsewhere = hook("stop", 0, &command, 20, "sha256:x");
        elsewhere["sourcePath"] = json!("/Users/someone/project/.codex/hooks.json");
        let not_ours = listing(vec![
            hook("stop", 0, &format!("{command} --extra"), 20, "sha256:x"),
            hook("stop", 0, &command, 30, "sha256:x"),
            hook("preToolUse", 0, &command, 20, "sha256:x"),
            elsewhere,
        ]);
        assert!(installed.entries(&not_ours).is_empty());
        // SessionEnd as Codex caps it, or as install wrote it.
        let session_end = listing(vec![
            hook("sessionEnd", 0, &command, 3, "sha256:a/sha256:b"),
            hook("sessionEnd", 1, &command, 20, "sha256:c"),
        ]);
        let entries = installed.entries(&session_end);
        assert_eq!(entries.len(), 2);
        assert_eq!(
            entries[0].hash, "sha256:a",
            "a plugin's hash pair is trusted by its first"
        );
        assert_eq!(entries[1].hash, "sha256:c", "one hash is trusted whole");
    }

    #[test]
    fn install_s_command_quotes_the_script() {
        assert_eq!(
            hook_command(Path::new("/Users/some one")),
            "python3 '/Users/some one/.cowchat/codex-hook/session.py'"
        );
        assert_eq!(
            hook_command(Path::new("/Users/o'neil")),
            r"python3 '/Users/o'\''neil/.cowchat/codex-hook/session.py'"
        );
    }
}
