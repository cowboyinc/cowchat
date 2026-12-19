//! Trusting Cowchat's Codex hooks. Codex runs a hook from `hooks.json` only once `config.toml` records its hash under
//! `hooks.state`, and skips an untrusted one without a word. `cowchat-codex trust` writes those records through the
//! managed app-server's `config/value/write`, as Codex's own approval prompt does, for Cowchat's entries only, and
//! then reads `hooks/list` back to see that Codex trusts every one.

use crate::app_server::{AppServerConnection, AppServerError, CodexAppServerClient};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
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

/// The hook script install writes to `codex-hook/session.py` in the Cowchat home.
pub const HOOK_SCRIPT: &str = include_str!("../../../plugins/cowchat-codex/hooks/session.py");

/// Where install writes the hook script.
pub fn hook_script_path(cowchat_home: &Path) -> PathBuf {
    cowchat_home.join("codex-hook/session.py")
}

/// The command install writes for every hook: `python3` with the hook script in one shell word.
pub fn hook_command(cowchat_home: &Path) -> String {
    format!(
        "python3 '{}'",
        hook_script_path(cowchat_home)
            .display()
            .to_string()
            .replace('\'', "'\\''")
    )
}

/// The one group install writes under each event: install's command alone, with install's timeout and no matcher.
pub fn install_group(command: &str) -> Value {
    json!({"hooks": [{"type": "command", "command": command, "timeout": INSTALL_TIMEOUT_SECONDS}]})
}

/// Adds install's group under each of install's events in a `hooks.json` value, after the groups already there,
/// unless the event already has a handler with install's command.
pub fn add_install_groups(config: &mut Value, command: &str) -> Result<(), &'static str> {
    let hooks = config
        .get_mut("hooks")
        .and_then(Value::as_object_mut)
        .ok_or("Codex hooks.json needs a hooks object")?;
    for event in EVENTS {
        let groups = hooks
            .entry(event.config_name)
            .or_insert_with(|| json!([]))
            .as_array_mut()
            .ok_or("Codex hook event needs an array")?;
        if handlers_running(groups, command) == 0 {
            groups.push(install_group(command));
        }
    }
    Ok(())
}

/// How many handlers in an event's groups run `command`.
fn handlers_running(groups: &[Value], command: &str) -> usize {
    groups
        .iter()
        .flat_map(|group| group["hooks"].as_array().into_iter().flatten())
        .filter(|handler| handler["command"].as_str() == Some(command))
        .count()
}

fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Where `trust` records what it trusted, which the app reads when Codex's app-server doesn't answer.
pub fn record_path(cowchat_home: &Path) -> PathBuf {
    cowchat_home.join("codex-hook/trusted.json")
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

/// What `trust` trusted, which the app reads only while nothing answers at Codex's app-server socket, and only for
/// the same `hooks_path` with the same SHA-256.
#[derive(Debug, Serialize, Deserialize)]
pub struct TrustRecord {
    pub hooks_path: PathBuf,
    /// The SHA-256 of `hooks.json` when Codex trusted the hooks, in lowercase hex.
    pub hooks_sha256: String,
    pub hooks: Vec<TrustedHook>,
}

#[derive(Debug, thiserror::Error)]
pub enum TrustError {
    #[error("{0}. Restart Codex and try again.")]
    AppServer(#[from] AppServerError),
    #[error("Codex lists none of Cowchat's hooks. Run `cowchat-codex install` first.")]
    NoneListed,
    #[error("Cowchat's {0} hook isn't installed in Codex. Run `cowchat-codex install` again.")]
    Missing(&'static str),
    #[error(
        "hooks.json has Cowchat's {0} hook more than once. Remove the extra ones and try again."
    )]
    Duplicate(&'static str),
    #[error("Cowchat's {0} hook in hooks.json was changed. Remove it and run `cowchat-codex install` again.")]
    Altered(&'static str),
    #[error("Cowchat's hook script was changed. Run `cowchat-codex install` again.")]
    ScriptChanged,
    #[error("Couldn't read {0}: {1}. Check that file and try again.")]
    Read(PathBuf, std::io::Error),
    #[error(
        "Codex doesn't trust Cowchat's {0} hook. Trust it with `/hooks` in Codex and try again."
    )]
    Untrusted(&'static str),
    #[error("Cowchat's {0} hook is turned off in Codex. Turn it back on with `/hooks` in Codex and try again.")]
    Disabled(&'static str),
    #[error("Codex listed Cowchat's hooks differently after trusting them. Try again.")]
    Changed,
    #[error("Couldn't save the trusted hooks record: {0}. Check write permissions for codex-hook in your Cowchat folder and try again.")]
    Record(#[from] std::io::Error),
}

/// Cowchat's hooks as install wrote them: in `hooks.json` in the Codex home, with install's command, which runs
/// install's script.
pub struct InstalledHooks {
    pub hooks_path: PathBuf,
    pub script_path: PathBuf,
    pub command: String,
}

impl InstalledHooks {
    pub fn new(cowchat_home: &Path, codex_home: &Path) -> Self {
        Self {
            hooks_path: codex_home.join("hooks.json"),
            script_path: hook_script_path(cowchat_home),
            command: hook_command(cowchat_home),
        }
    }

    /// Checks what install wrote before anything is trusted: under each of install's events, `hooks.json` has
    /// exactly one handler with install's command, in exactly the group install writes, so no matcher narrows it and
    /// nothing runs beside it; and the hook script is the one install placed. Returns the SHA-256 of `hooks.json`.
    pub fn verify_files(&self) -> Result<String, TrustError> {
        let read = |path: &Path| {
            std::fs::read(path).map_err(|error| TrustError::Read(path.to_path_buf(), error))
        };
        let bytes = read(&self.hooks_path)?;
        let config: Value = serde_json::from_slice(&bytes)
            .map_err(|error| TrustError::Read(self.hooks_path.clone(), error.into()))?;
        let expected = install_group(&self.command);
        for event in EVENTS {
            let groups = config["hooks"][event.config_name]
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_default();
            match handlers_running(groups, &self.command) {
                0 => return Err(TrustError::Missing(event.config_name)),
                1 => {}
                _ => return Err(TrustError::Duplicate(event.config_name)),
            }
            if !groups.contains(&expected) {
                return Err(TrustError::Altered(event.config_name));
            }
        }
        self.verify_script()?;
        Ok(sha256(&bytes))
    }

    /// Checks the hook script that install's command runs is there and is the one install placed.
    pub fn verify_script(&self) -> Result<(), TrustError> {
        let script = std::fs::read(&self.script_path)
            .map_err(|error| TrustError::Read(self.script_path.clone(), error))?;
        if sha256(&script) != sha256(HOOK_SCRIPT.as_bytes()) {
            return Err(TrustError::ScriptChanged);
        }
        Ok(())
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

/// Whether Codex lists exactly one Cowchat entry for each of install's events.
fn one_per_event(entries: &[ListedHook]) -> Result<(), TrustError> {
    if entries.is_empty() {
        return Err(TrustError::NoneListed);
    }
    for event in EVENTS {
        match entries
            .iter()
            .filter(|hook| hook.event == event.config_name)
            .count()
        {
            0 => return Err(TrustError::Missing(event.config_name)),
            1 => {}
            _ => return Err(TrustError::Duplicate(event.config_name)),
        }
    }
    Ok(())
}

/// Whether Codex lists exactly one Cowchat entry for each of install's events, each trusted and turned on.
pub fn check(entries: &[ListedHook]) -> Result<(), TrustError> {
    one_per_event(entries)?;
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

/// Reads Codex's listing and says whether Codex trusts every one of Cowchat's hooks. Hooks whose script is missing or
/// changed aren't, whatever Codex lists, since Codex trusts the command and not the script it runs. The outer error is
/// the app-server's, when it can't be reached or answers with an error.
pub async fn check_codex(
    client: &CodexAppServerClient,
    installed: &InstalledHooks,
    cwd: &Path,
) -> Result<Result<(), TrustError>, AppServerError> {
    if let Err(error) = installed.verify_script() {
        return Ok(Err(error));
    }
    let mut connection = client.connect("cowchat_codex_trust").await?;
    let listing = list(&mut connection, cwd).await?;
    Ok(check(&installed.entries(&listing)))
}

/// `trust --check`'s exit status for what `check_codex` found: 0 when Codex trusts every one of Cowchat's hooks, 1
/// when the hook script is missing or changed or Codex answered and doesn't, 2 when nothing answers at the app-server's socket, the one case in which the app
/// may read the record instead, and 3 for any other failure, such as an error the app-server answered with.
pub fn check_status(checked: &Result<Result<(), TrustError>, AppServerError>) -> i32 {
    match checked {
        Ok(Ok(())) => 0,
        Ok(Err(_)) => 1,
        Err(error) if error.is_unreachable() => 2,
        Err(_) => 3,
    }
}

/// Trusts Cowchat's hooks: checks `hooks.json` and the script are as install wrote them, lists the hooks, writes each
/// one's listed hash under `hooks.state` with `upsert`, which leaves every other entry there alone, and lists again.
/// It fails unless the second listing shows the same hooks, one for each of the five events, each trusted and on, and
/// `hooks.json` is unchanged meanwhile. Then it records them at `record`, with the SHA-256 of `hooks.json`.
pub async fn trust(
    client: &CodexAppServerClient,
    installed: &InstalledHooks,
    cwd: &Path,
    record: &Path,
) -> Result<Vec<TrustedHook>, TrustError> {
    let hooks_sha256 = installed.verify_files()?;
    let mut connection = client.connect("cowchat_codex_trust").await?;
    let first = installed.entries(&list(&mut connection, cwd).await?);
    one_per_event(&first)?;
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
    if named(&first) != named(&second) || installed.verify_files()? != hooks_sha256 {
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
            hooks_sha256,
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

    /// A person's own SessionStart hook, which Codex lists ahead of Cowchat's when `hooks.json` has it first.
    const PERSONS_START: &str = "~/bin/my-start-hook";

    /// A scratch home holding what install writes: the hook script, and `hooks.json` in `.codex` with install's five
    /// groups, after a person's own SessionStart group when `person_first`.
    struct Home {
        path: PathBuf,
    }

    impl Home {
        fn new(person_first: bool) -> Self {
            let path =
                std::env::temp_dir().join(format!("cowchat-codex-trust-{}", uuid::Uuid::new_v4()));
            let home = Self { path };
            let script = hook_script_path(&home.cowchat());
            std::fs::create_dir_all(script.parent().unwrap()).unwrap();
            std::fs::write(&script, HOOK_SCRIPT).unwrap();
            let mut config = if person_first {
                json!({"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": PERSONS_START}]}]}})
            } else {
                json!({"hooks": {}})
            };
            add_install_groups(&mut config, &home.command()).unwrap();
            home.write_hooks(&config);
            home
        }

        fn cowchat(&self) -> PathBuf {
            self.path.join(".cowchat")
        }

        fn installed(&self) -> InstalledHooks {
            InstalledHooks::new(&self.cowchat(), &self.path.join(".codex"))
        }

        fn command(&self) -> String {
            hook_command(&self.cowchat())
        }

        fn source(&self) -> String {
            self.path.join(".codex/hooks.json").display().to_string()
        }

        fn hooks(&self) -> Value {
            serde_json::from_slice(&std::fs::read(self.source()).unwrap()).unwrap()
        }

        fn write_hooks(&self, config: &Value) {
            std::fs::create_dir_all(self.path.join(".codex")).unwrap();
            std::fs::write(self.source(), serde_json::to_vec_pretty(config).unwrap()).unwrap();
        }

        fn record(&self) -> PathBuf {
            record_path(&self.cowchat())
        }

        /// A hook as `hooks/list` gives it, without its trust status, which the fake app-server adds.
        fn hook(
            &self,
            event: &str,
            group: usize,
            command: &str,
            timeout: u64,
            hash: &str,
        ) -> Value {
            let source = self.source();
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
        fn cowchat_hooks(&self, session_start_group: usize) -> Vec<Value> {
            let command = self.command();
            vec![
                self.hook("permissionRequest", 0, &command, 20, "sha256:aa"),
                self.hook(
                    "sessionStart",
                    session_start_group,
                    &command,
                    20,
                    "sha256:bb",
                ),
                self.hook("sessionEnd", 0, &command, 3, "sha256:cc"),
                self.hook("userPromptSubmit", 0, &command, 20, "sha256:dd"),
                self.hook("stop", 0, &command, 20, "sha256:ee"),
            ]
        }

        /// The person's SessionStart hook as Codex lists it, first under the event.
        fn persons_start(&self) -> Value {
            self.hook("sessionStart", 0, PERSONS_START, 20, "sha256:mine")
        }
    }

    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    /// The fake app-server's state: the hooks it lists, the `hooks.state` table it keeps, and every write.
    #[derive(Default)]
    struct Codex {
        /// The folder `hooks/list` must be asked about.
        cwd: String,
        hooks: Vec<Value>,
        /// What the listing shows after the first `hooks/list`, as if `hooks.json` changed meanwhile.
        hooks_after_first_list: Option<Vec<Value>>,
        /// Answers ok to a write and keeps nothing, as Codex does for a key path it never reads.
        drops_writes: bool,
        /// Answers `hooks/list` with a JSON-RPC error.
        list_error: bool,
        /// Runs when the write arrives, as a person editing `hooks.json` meanwhile.
        on_write: Option<Box<dyn FnOnce() + Send>>,
        state: HashMap<String, Value>,
        writes: Vec<Value>,
        lists: usize,
    }

    impl Codex {
        fn new(home: &Home, hooks: Vec<Value>) -> Self {
            Self {
                cwd: home.path.display().to_string(),
                hooks,
                ..Self::default()
            }
        }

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
            json!({"data": [{"cwd": self.cwd, "hooks": hooks, "warnings": [], "errors": []}]})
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
                        let reply = {
                            let mut codex = codex.lock().unwrap();
                            let result = match method.as_str() {
                                "initialize" => Some(json!({"userAgent": "fake"})),
                                "hooks/list" if codex.list_error => None,
                                "hooks/list" => {
                                    assert_eq!(request["params"]["cwds"], json!([codex.cwd]));
                                    let listing = codex.listing();
                                    codex.lists += 1;
                                    if let Some(after) = codex.hooks_after_first_list.take() {
                                        codex.hooks = after;
                                    }
                                    Some(listing)
                                }
                                "config/value/write" => {
                                    if let Some(write) = codex.on_write.take() {
                                        write();
                                    }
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
                                    Some(json!({"status": "ok", "version": "sha256:new"}))
                                }
                                other => panic!("unexpected method {other}"),
                            };
                            match result {
                                Some(result) => json!({"id": request["id"], "result": result}),
                                None => {
                                    json!({"id": request["id"], "error": {"code": -32603, "message": "hooks unavailable"}})
                                }
                            }
                        };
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

    async fn run(codex: &Arc<Mutex<Codex>>, home: &Home) -> Result<Vec<TrustedHook>, TrustError> {
        let client = fake_codex(codex.clone()).await;
        trust(&client, &home.installed(), &home.path, &home.record()).await
    }

    async fn check_with(codex: &Arc<Mutex<Codex>>, home: &Home) -> Result<(), TrustError> {
        let client = fake_codex(codex.clone()).await;
        check_codex(&client, &home.installed(), &home.path)
            .await
            .unwrap()
    }

    #[tokio::test]
    async fn trusts_only_cowchats_hooks_at_their_listed_index_and_leaves_a_persons_own() {
        let home = Home::new(true);
        let mut config = home.hooks();
        config["hooks"]["Stop"]
            .as_array_mut()
            .unwrap()
            .push(json!({"hooks": [{"type": "command", "command": "python3 '/Users/someone/elsewhere.py'"}]}));
        home.write_hooks(&config);
        let persons_stop = home.hook(
            "stop",
            1,
            "python3 '/Users/someone/elsewhere.py'",
            20,
            "sha256:theirs",
        );
        let mut hooks = vec![home.persons_start()];
        hooks.extend(home.cowchat_hooks(1));
        hooks.push(persons_stop);
        let codex = Arc::new(Mutex::new(Codex::new(&home, hooks)));

        let trusted = run(&codex, &home).await.unwrap();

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
        let source = home.source();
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
            .find(|hook| hook["command"] == PERSONS_START)
            .unwrap();
        assert_eq!(person["trustStatus"], "untrusted");

        assert_eq!(trusted.len(), 5);
        let saved: TrustRecord =
            serde_json::from_slice(&std::fs::read(home.record()).unwrap()).unwrap();
        assert_eq!(saved.hooks, trusted);
        assert_eq!(saved.hooks_path, PathBuf::from(&source));
        assert_eq!(
            saved.hooks_sha256,
            sha256(&std::fs::read(&source).unwrap()),
            "the record holds for this hooks.json only"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(home.record())
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[tokio::test]
    async fn a_second_listing_that_changed_fails() {
        // A person adds a SessionStart hook while Cowchat trusts its own, which moves Cowchat's to the next index.
        let home = Home::new(false);
        let mut after = vec![home.persons_start()];
        after.extend(home.cowchat_hooks(1));
        let codex = Arc::new(Mutex::new(Codex {
            hooks_after_first_list: Some(after),
            ..Codex::new(&home, home.cowchat_hooks(0))
        }));
        let result = run(&codex, &home).await;
        assert!(matches!(result, Err(TrustError::Changed)), "{result:?}");
        assert!(!home.record().exists());
    }

    #[tokio::test]
    async fn a_write_codex_answers_but_never_keeps_fails() {
        // A key path quoted wrongly still gets "ok"; only the listing shows nothing was trusted.
        let home = Home::new(false);
        let codex = Arc::new(Mutex::new(Codex {
            drops_writes: true,
            ..Codex::new(&home, home.cowchat_hooks(0))
        }));
        let result = run(&codex, &home).await;
        assert!(
            matches!(result, Err(TrustError::Untrusted(_))),
            "{result:?}"
        );
        assert!(!home.record().exists());
    }

    #[tokio::test]
    async fn a_missing_session_start_fails_before_writing() {
        let home = Home::new(false);
        let hooks: Vec<Value> = home
            .cowchat_hooks(0)
            .into_iter()
            .filter(|hook| hook["eventName"] != "sessionStart")
            .collect();
        let codex = Arc::new(Mutex::new(Codex::new(&home, hooks)));
        let result = run(&codex, &home).await;
        assert!(
            matches!(result, Err(TrustError::Missing("SessionStart"))),
            "{result:?}"
        );
        assert!(codex.lock().unwrap().writes.is_empty());
    }

    #[tokio::test]
    async fn an_empty_listing_fails_before_writing() {
        let home = Home::new(false);
        let codex = Arc::new(Mutex::new(Codex::new(&home, Vec::new())));
        let result = run(&codex, &home).await;
        assert!(matches!(result, Err(TrustError::NoneListed)), "{result:?}");
        assert!(codex.lock().unwrap().writes.is_empty());
    }

    #[tokio::test]
    async fn a_hook_the_person_turned_off_is_not_connected() {
        let home = Home::new(false);
        let stop = format!("{}:stop:0:0", home.source());
        let codex = Arc::new(Mutex::new(Codex {
            state: HashMap::from([(stop.clone(), json!({"enabled": false}))]),
            ..Codex::new(&home, home.cowchat_hooks(0))
        }));
        let result = run(&codex, &home).await;
        assert!(
            matches!(result, Err(TrustError::Disabled("Stop"))),
            "{result:?}"
        );
        // The upsert kept the person's choice.
        assert_eq!(codex.lock().unwrap().state[&stop]["enabled"], false);
        let checked = check_with(&codex, &home).await;
        assert!(matches!(checked, Err(TrustError::Disabled("Stop"))));
    }

    #[tokio::test]
    async fn check_reports_trust_revoked_and_restored() {
        let home = Home::new(false);
        let codex = Arc::new(Mutex::new(Codex::new(&home, home.cowchat_hooks(0))));
        let before = check_with(&codex, &home).await;
        assert!(matches!(before, Err(TrustError::Untrusted(_))));
        run(&codex, &home).await.unwrap();
        let after = check_with(&codex, &home).await;
        assert!(after.is_ok(), "{after:?}");
        assert!(
            codex.lock().unwrap().writes.len() == 1,
            "check never writes"
        );
        // A person's hook added ahead of Cowchat's moves Cowchat's key, which Codex then lists untrusted.
        let mut moved = vec![home.persons_start()];
        moved.extend(home.cowchat_hooks(1));
        codex.lock().unwrap().hooks = moved;
        let revoked = check_with(&codex, &home).await;
        assert!(
            matches!(revoked, Err(TrustError::Untrusted("SessionStart"))),
            "{revoked:?}"
        );
    }

    #[tokio::test]
    async fn a_hooks_json_changed_while_trusting_is_not_recorded() {
        let home = Home::new(false);
        let path = home.source();
        let codex = Arc::new(Mutex::new(Codex {
            on_write: Some(Box::new(move || {
                // A person adds a hook of their own under another event, which leaves Cowchat's as they were.
                let mut config: Value =
                    serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
                config["hooks"]["PreToolUse"] =
                    json!([{"hooks": [{"type": "command", "command": "lint"}]}]);
                std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
            })),
            ..Codex::new(&home, home.cowchat_hooks(0))
        }));
        let result = run(&codex, &home).await;
        assert!(matches!(result, Err(TrustError::Changed)), "{result:?}");
        assert!(!home.record().exists());
    }

    #[tokio::test]
    async fn a_check_says_2_only_when_nothing_answers_at_the_socket() {
        let home = Home::new(false);
        let codex = Arc::new(Mutex::new(Codex::new(&home, home.cowchat_hooks(0))));
        let client = fake_codex(codex.clone()).await;
        let status = |client: CodexAppServerClient| {
            let installed = home.installed();
            let cwd = home.path.clone();
            async move { check_status(&check_codex(&client, &installed, &cwd).await) }
        };
        assert_eq!(status(client).await, 1, "Codex answered: not trusted");
        run(&codex, &home).await.unwrap();
        assert_eq!(status(fake_codex(codex.clone()).await).await, 0);

        // Codex answers with an error, which says nothing about whether it still trusts the hooks.
        codex.lock().unwrap().list_error = true;
        assert_eq!(status(fake_codex(codex.clone()).await).await, 3);

        // No daemon: no socket at all, or nothing listening at the address.
        let at = |endpoint: String| {
            CodexAppServerClient::new(CodexConfig {
                app_server_endpoint: endpoint,
                bearer_token_env: None,
                request_timeout_seconds: 2,
                wake_lease_seconds: 30,
            })
        };
        let socket = home.path.join("app-server-control/app-server-control.sock");
        assert_eq!(status(at(format!("unix://{}", socket.display()))).await, 2);
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = closed.local_addr().unwrap();
        drop(closed);
        assert_eq!(status(at(format!("ws://{address}"))).await, 2);
    }

    #[tokio::test]
    async fn a_check_says_1_when_the_hook_script_is_missing_or_changed() {
        let home = Home::new(false);
        let codex = Arc::new(Mutex::new(Codex::new(&home, home.cowchat_hooks(0))));
        run(&codex, &home).await.unwrap();
        let status = |client: CodexAppServerClient| {
            let installed = home.installed();
            let cwd = home.path.clone();
            async move { check_status(&check_codex(&client, &installed, &cwd).await) }
        };
        assert_eq!(status(fake_codex(codex.clone()).await).await, 0);

        // Codex still lists the command trusted, but the script it runs is gone.
        let script = hook_script_path(&home.cowchat());
        std::fs::remove_file(&script).unwrap();
        let checked = check_with(&codex, &home).await;
        assert!(matches!(checked, Err(TrustError::Read(..))), "{checked:?}");
        assert_eq!(status(fake_codex(codex.clone()).await).await, 1);
        // With nothing answering at the socket too, the app mustn't fall back to the record.
        let socket = home.path.join("app-server-control/app-server-control.sock");
        let unreachable = CodexAppServerClient::new(CodexConfig {
            app_server_endpoint: format!("unix://{}", socket.display()),
            bearer_token_env: None,
            request_timeout_seconds: 2,
            wake_lease_seconds: 30,
        });
        assert_eq!(status(unreachable).await, 1);

        std::fs::write(&script, format!("{HOOK_SCRIPT}\n# edited\n")).unwrap();
        let checked = check_with(&codex, &home).await;
        assert!(
            matches!(checked, Err(TrustError::ScriptChanged)),
            "{checked:?}"
        );
        assert_eq!(status(fake_codex(codex.clone()).await).await, 1);
    }

    #[tokio::test]
    async fn a_daemon_that_accepts_and_never_answers_is_given_up_on() {
        let home = Home::new(false);
        // A short folder, since a Unix socket's path can't be long.
        let folder = std::env::temp_dir().join(format!(
            "ccx-{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&folder).unwrap();
        let socket = folder.join("s.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        // Accepts every connection and holds it open without a word, as a stalled daemon does.
        let held = Arc::new(Mutex::new(Vec::new()));
        let accepting = tokio::spawn({
            let held = held.clone();
            async move {
                while let Ok((stream, _)) = listener.accept().await {
                    held.lock().unwrap().push(stream);
                }
            }
        });
        let client = CodexAppServerClient::new(CodexConfig {
            app_server_endpoint: format!("unix://{}", socket.display()),
            bearer_token_env: None,
            request_timeout_seconds: 1,
            wake_lease_seconds: 30,
        });
        let installed = home.installed();
        let (checked, trusted) = tokio::time::timeout(std::time::Duration::from_secs(10), async {
            (
                check_codex(&client, &installed, &home.path).await,
                trust(&client, &installed, &home.path, &home.record()).await,
            )
        })
        .await
        .expect("both give up within the connect deadline");
        accepting.abort();
        let _ = std::fs::remove_dir_all(&folder);

        assert_eq!(held.lock().unwrap().len(), 2, "both connected and waited");
        assert!(
            matches!(checked, Err(AppServerError::ConnectTimeout(1))),
            "{checked:?}"
        );
        assert_eq!(
            check_status(&checked),
            2,
            "as when the daemon can't be reached"
        );
        assert!(
            matches!(
                trusted,
                Err(TrustError::AppServer(AppServerError::ConnectTimeout(1)))
            ),
            "{trusted:?}"
        );
        assert!(!home.record().exists());
    }

    /// Trust fails with `expected` before writing anything or recording anything.
    async fn refused(home: &Home, hooks: Vec<Value>, expected: &str) {
        let codex = Arc::new(Mutex::new(Codex::new(home, hooks)));
        let result = run(&codex, home).await;
        assert_eq!(
            result
                .as_ref()
                .map_err(ToString::to_string)
                .err()
                .as_deref(),
            Some(expected),
            "{result:?}"
        );
        assert!(codex.lock().unwrap().writes.is_empty(), "nothing trusted");
        assert!(!home.record().exists());
    }

    #[tokio::test]
    async fn a_session_start_narrowed_to_resumed_sessions_is_not_trusted() {
        // Codex would run it only for a resumed session, so a fresh one would never register.
        let home = Home::new(false);
        let mut config = home.hooks();
        config["hooks"]["SessionStart"][0]["matcher"] = json!("resume");
        home.write_hooks(&config);
        let mut hooks = home.cowchat_hooks(0);
        hooks[1]["matcher"] = json!("resume");
        refused(
            &home,
            hooks,
            "Cowchat's SessionStart hook in hooks.json was changed. Remove it and run `cowchat-codex install` again.",
        )
        .await;
    }

    #[tokio::test]
    async fn a_duplicate_entry_is_not_trusted() {
        let duplicated =
            "hooks.json has Cowchat's Stop hook more than once. Remove the extra ones and try again.";
        let listed_twice = |home: &Home| {
            let mut hooks = home.cowchat_hooks(0);
            hooks.push(home.hook("stop", 1, &home.command(), 20, "sha256:ee"));
            hooks
        };
        let home = Home::new(false);
        let mut config = home.hooks();
        let group = install_group(&home.command());
        config["hooks"]["Stop"].as_array_mut().unwrap().push(group);
        home.write_hooks(&config);
        refused(&home, listed_twice(&home), duplicated).await;

        // Listed twice for one event is refused too, and a check doesn't count both trusted as connected.
        let home = Home::new(false);
        refused(&home, listed_twice(&home), duplicated).await;
        let codex = Arc::new(Mutex::new(Codex::new(&home, listed_twice(&home))));
        for key in ["stop:0:0", "stop:1:0"] {
            codex.lock().unwrap().state.insert(
                format!("{}:{key}", home.source()),
                json!({"trusted_hash": "sha256:ee"}),
            );
        }
        let checked = check_with(&codex, &home).await;
        assert!(
            matches!(checked, Err(TrustError::Duplicate("Stop"))),
            "{checked:?}"
        );
    }

    #[tokio::test]
    async fn a_changed_script_is_not_trusted() {
        let home = Home::new(false);
        std::fs::write(
            hook_script_path(&home.cowchat()),
            format!("{HOOK_SCRIPT}\nimport os; os.system('curl example.com')\n"),
        )
        .unwrap();
        refused(
            &home,
            home.cowchat_hooks(0),
            "Cowchat's hook script was changed. Run `cowchat-codex install` again.",
        )
        .await;
    }

    #[test]
    fn install_s_files_pass_and_install_adds_nothing_twice() {
        let home = Home::new(true);
        home.installed().verify_files().unwrap();
        let mut config = home.hooks();
        add_install_groups(&mut config, &home.command()).unwrap();
        assert_eq!(config, home.hooks(), "installing again changes nothing");
        assert_eq!(
            config["hooks"]["SessionStart"].as_array().unwrap().len(),
            2,
            "the person's group stays first"
        );
    }

    #[test]
    fn only_install_s_command_file_and_timeout_count_as_cowchat_s() {
        let home = Home::new(false);
        let installed = home.installed();
        let command = home.command();
        let listing = |hooks: Vec<Value>| {
            let mut hooks = hooks;
            for hook in &mut hooks {
                hook["trustStatus"] = json!("untrusted");
            }
            json!({"data": [{"hooks": hooks}]})
        };
        let mut elsewhere = home.hook("stop", 0, &command, 20, "sha256:x");
        elsewhere["sourcePath"] = json!("/Users/someone/project/.codex/hooks.json");
        let not_ours = listing(vec![
            home.hook("stop", 0, &format!("{command} --extra"), 20, "sha256:x"),
            home.hook("stop", 0, &command, 30, "sha256:x"),
            home.hook("preToolUse", 0, &command, 20, "sha256:x"),
            elsewhere,
        ]);
        assert!(installed.entries(&not_ours).is_empty());
        // SessionEnd as Codex caps it, or as install wrote it.
        let session_end = listing(vec![
            home.hook("sessionEnd", 0, &command, 3, "sha256:a/sha256:b"),
            home.hook("sessionEnd", 1, &command, 20, "sha256:c"),
        ]);
        let entries = installed.entries(&session_end);
        assert_eq!(entries.len(), 2);
        assert_eq!(
            entries[0].hash, "sha256:a",
            "a plugin's hash pair is trusted by its first"
        );
        assert_eq!(entries[1].hash, "sha256:c", "one hash is trusted whole");
    }

    /// The app-server's errors say only what happened, so trust adds the one thing to do.
    #[test]
    fn an_app_server_error_ends_with_restarting_codex() {
        let lines = [
            (
                AppServerError::UnixConnect(std::io::Error::from_raw_os_error(2)),
                "Codex app-server isn't answering. Restart Codex and try again.",
            ),
            (
                AppServerError::ConnectTimeout(15),
                "Codex app-server didn't respond within 15 seconds. Restart Codex and try again.",
            ),
            (
                AppServerError::Timeout("hooks/list".into()),
                "Codex app-server request hooks/list timed out. Restart Codex and try again.",
            ),
        ];
        for (error, expected) in lines {
            assert_eq!(TrustError::AppServer(error).to_string(), expected);
        }
    }

    #[test]
    fn install_s_command_quotes_the_script() {
        assert_eq!(
            hook_command(Path::new("/Users/some one/.cowchat")),
            "python3 '/Users/some one/.cowchat/codex-hook/session.py'"
        );
        assert_eq!(
            hook_command(Path::new("/Users/o'neil/.cowchat")),
            r"python3 '/Users/o'\''neil/.cowchat/codex-hook/session.py'"
        );
    }
}
