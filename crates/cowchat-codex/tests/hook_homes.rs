#![cfg(unix)]

use cowchat_codex::trust::{EVENTS, HOOK_SCRIPT};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::PathBuf;
use std::process::Stdio;
use tokio::io::AsyncWriteExt;
use tokio::net::UnixListener;
use tokio::process::Command;
use tokio_tungstenite::{accept_async, tungstenite::Message};

const BRIDGE: &str = env!("CARGO_BIN_EXE_cowchat-codex");

struct Home {
    user: PathBuf,
    cowchat: PathBuf,
    codex: PathBuf,
    empty_override: bool,
}

impl Home {
    fn new() -> Self {
        let user = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&user).unwrap();
        Self {
            cowchat: user.join("chat's files"),
            codex: user.join("codex"),
            user,
            empty_override: false,
        }
    }

    fn command(&self, binary: &str) -> Command {
        let mut command = Command::new(binary);
        command
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap())
            .env("HOME", &self.user)
            .env("CODEX_HOME", &self.codex)
            .env(
                "COWCHAT_HOME",
                if self.empty_override {
                    std::path::Path::new("")
                } else {
                    &self.cowchat
                },
            )
            .current_dir(&self.user);
        command
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.user).unwrap();
    }
}

#[tokio::test]
async fn install_without_an_override_uses_the_users_cowchat_folder() {
    let home = Home::new();
    let result = home
        .command(BRIDGE)
        .env_remove("COWCHAT_HOME")
        .arg("install")
        .output()
        .await
        .unwrap();
    assert!(result.status.success(), "{result:?}");
    assert!(home.user.join(".cowchat/codex-hook/session.py").is_file());
    assert!(!home.cowchat.exists());
}

#[tokio::test]
async fn relative_homes_are_refused_before_install_or_trust() {
    let home = Home::new();
    for args in [&["install"][..], &["trust"], &["trust", "--check"]] {
        let result = home
            .command(BRIDGE)
            .args(args)
            .env("COWCHAT_HOME", "relative")
            .output()
            .await
            .unwrap();
        assert_eq!(
            result.status.code(),
            Some(if args.contains(&"--check") { 3 } else { 1 })
        );
        assert!(String::from_utf8_lossy(&result.stderr)
            .contains("COWCHAT_HOME must be an absolute path"));
        assert_eq!(fs::read_dir(&home.user).unwrap().count(), 0);
    }
}

#[tokio::test]
async fn install_and_trust_share_the_override_and_the_hook_runs_from_another_directory() {
    check_install_and_trust(Home::new()).await;
}

#[tokio::test]
async fn install_and_trust_treat_an_empty_override_as_unset() {
    let mut home = Home::new();
    home.cowchat = home.user.join(".cowchat");
    home.empty_override = true;
    check_install_and_trust(home).await;
}

async fn check_install_and_trust(home: Home) {
    let cli = home
        .user
        .join("Applications/Cowchat.app/Contents/Helpers/cowchat");
    fs::create_dir_all(cli.parent().unwrap()).unwrap();
    fs::write(&cli, "#!/bin/sh\nexit 1\n").unwrap();
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(&home.cowchat).unwrap();
    let binding = home.cowchat.join("app-cli-binary");
    fs::write(&binding, cli.to_str().unwrap()).unwrap();
    fs::set_permissions(&binding, fs::Permissions::from_mode(0o600)).unwrap();

    let result = home.command(BRIDGE).arg("install").output().await.unwrap();
    assert!(result.status.success(), "{result:?}");
    let folder = home.cowchat.join("codex-hook");
    assert_eq!(
        fs::read_to_string(folder.join("session.py")).unwrap(),
        HOOK_SCRIPT
    );
    assert_eq!(
        fs::read_to_string(folder.join("binary")).unwrap(),
        fs::canonicalize(BRIDGE).unwrap().to_str().unwrap()
    );
    let rules = fs::read_to_string(home.codex.join("rules/cowchat.rules")).unwrap();
    assert!(
        rules.contains(cli.canonicalize().unwrap().to_str().unwrap()),
        "{rules}"
    );
    let path = home.codex.join("hooks.json");
    let config: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let command = &config["hooks"]["Stop"][0]["hooks"][0]["command"];

    // A Stop without a mapping reads the credentials and makes the private index, without starting a listener.
    fs::write(
        home.cowchat.join("hosted-bot.json"),
        r#"{"url":"wss://chat.example/ws"}"#,
    )
    .unwrap();
    let cwd = home.user.join("project");
    fs::create_dir(&cwd).unwrap();
    let mut hook = home
        .command("sh")
        .arg("-c")
        .arg(command.as_str().unwrap())
        .current_dir(&cwd)
        .stdin(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let stop = json!({"session_id": uuid::Uuid::new_v4(), "hook_event_name": "Stop"});
    hook.stdin
        .take()
        .unwrap()
        .write_all(stop.to_string().as_bytes())
        .await
        .unwrap();
    let result = hook.wait_with_output().await.unwrap();
    assert!(
        result.status.success() && result.stderr.is_empty(),
        "{result:?}"
    );
    assert!(home.cowchat.join("codex-sessions/.index-key").is_file());
    assert_eq!(fs::read_dir(cwd).unwrap().count(), 0);

    // The daemon normally links its control socket to a shorter path.
    let socket = home.user.join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let control = home.codex.join("app-server-control");
    fs::create_dir(&control).unwrap();
    symlink(socket, control.join("app-server-control.sock")).unwrap();
    let hooks = EVENTS.map(|event| {
        let step = &config["hooks"][event.config_name][0]["hooks"][0];
        json!({"eventName": event.listed_name, "key": event.listed_name, "handlerType": step["type"],
               "command": step["command"], "timeoutSec": step["timeout"], "sourcePath": path,
               "currentHash": "sha256:0", "enabled": true, "trustStatus": "untrusted"})
    });
    let server = tokio::spawn(serve_codex(listener, hooks));
    for args in [&["trust"][..], &["trust", "--check"]] {
        let result = home.command(BRIDGE).args(args).output().await.unwrap();
        assert!(result.status.success(), "{result:?}");
    }
    tokio::time::timeout(std::time::Duration::from_secs(2), server)
        .await
        .expect("trust and its check must both contact the test socket")
        .unwrap();
    let trusted: Value =
        serde_json::from_slice(&fs::read(folder.join("trusted.json")).unwrap()).unwrap();
    assert_eq!(trusted["hooks_path"], json!(path));
    assert_eq!(trusted["hooks"].as_array().unwrap().len(), EVENTS.len());
    assert_eq!(home.user.join(".cowchat").exists(), home.empty_override);
    assert!(!home.user.join(".codex").exists());
}

async fn serve_codex(listener: UnixListener, mut hooks: [Value; EVENTS.len()]) {
    for _ in 0..2 {
        let (stream, _) = listener.accept().await.unwrap();
        let mut ws = accept_async(stream).await.unwrap();
        while let Some(Ok(Message::Text(text))) = ws.next().await {
            let request: Value = serde_json::from_str(&text).unwrap();
            let result = match request["method"].as_str().unwrap() {
                "initialize" => json!({}),
                "initialized" => continue,
                "hooks/list" => json!({"data": [{"hooks": hooks}]}),
                "config/value/write" => {
                    for hook in &mut hooks {
                        let key = hook["key"].as_str().unwrap();
                        assert_eq!(
                            request["params"]["value"][key]["trusted_hash"],
                            hook["currentHash"]
                        );
                        hook["trustStatus"] = json!("trusted");
                    }
                    json!({"status":"ok"})
                }
                other => panic!("unexpected request {other}"),
            };
            let reply = json!({"id": request["id"], "result": result});
            ws.send(Message::Text(reply.to_string().into()))
                .await
                .unwrap();
        }
    }
}
