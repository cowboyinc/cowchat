//! Real Cowchat server, CLI, listener processes and a disposable Codex control socket.
//! The debug loopback clock shortens the hour-long wait and the turn deadlines.
#![cfg(all(unix, debug_assertions))]

use base64::Engine;
use cowchat_client::CowchatClient;
use cowchat_server::{store::Store, CowchatServer, ServerConfig};
use futures_util::{SinkExt, StreamExt};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use sha2::Digest;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};
use tokio::net::UnixListener;
use tokio::process::{Child, Command};
use tokio::time::{sleep, timeout};
use tokio_tungstenite::{accept_async, tungstenite::Message};
use uuid::Uuid;

const BRIDGE: &str = env!("CARGO_BIN_EXE_cowchat-codex");

// Cargo only supplies CARGO_BIN_EXE for binaries in the package being tested.
// Ask it for the sibling CLI once, even on a clean 'cargo test -p cowchat-codex'.
fn cli() -> &'static Path {
    static CLI: OnceLock<PathBuf> = OnceLock::new();
    CLI.get_or_init(|| {
        std::env::set_var("COWCHAT_SOCIAL_PUBLIC_ORIGIN", "https://chat.example");
        let output = std::process::Command::new(env!("CARGO"))
            .env_clear()
            .envs(
                std::env::vars_os()
                    .filter(|(key, _)| !key.as_encoded_bytes().starts_with(b"ORCA_")),
            )
            .args([
                "build",
                "--locked",
                "-p",
                "cowchat-cli",
                "--message-format=json-render-diagnostics",
            ])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout)
            .unwrap()
            .lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .find(|message| {
                message["target"]["name"] == "cowchat" && message["executable"].is_string()
            })
            .map(|message| PathBuf::from(message["executable"].as_str().unwrap()))
            .unwrap()
    })
}

#[derive(Default)]
struct Daemon {
    active: bool,
    offline: bool,
    read_error: Option<Value>,
    reject: bool,
    lose_reply: bool,
    pending: Option<Value>,
    reads: usize,
    active_reads: usize,
    lost_connections: usize,
    lists: usize,
    adds: Vec<String>,
    updates: usize,
    resumes: usize,
}

impl Daemon {
    fn text(&self) -> &str {
        self.pending.as_ref().unwrap()["input"][0]["text"]
            .as_str()
            .unwrap()
    }

    fn take(&mut self, active: bool) {
        assert!(self.pending.take().is_some());
        self.active = active;
    }

    fn reply(&mut self, request: &Value) -> Option<Value> {
        if self.offline {
            self.lost_connections += 1;
            return None;
        }
        let id = &request["id"];
        let params = &request["params"];
        let result = match request["method"].as_str().unwrap() {
            "initialize" => json!({}),
            "thread/read" => {
                self.reads += 1;
                if let Some(error) = &self.read_error {
                    return Some(json!({"id":id,"error":error}));
                }
                self.active_reads += usize::from(self.active);
                let status = if self.active { "active" } else { "idle" };
                json!({"thread":{"id":params["threadId"],"status":{"type":status}}})
            }
            "thread/queue/list" => {
                self.lists += 1;
                json!({"data":self.pending.iter().collect::<Vec<_>>(),"nextCursor":null})
            }
            "thread/queue/add" => {
                self.adds
                    .push(params["input"][0]["text"].as_str().unwrap().to_owned());
                if self.reject {
                    self.active = true;
                    self.reject = false;
                    return Some(json!({"id":id,"error":{"code":-32600,"message":"try again"}}));
                }
                assert!(self.pending.is_none(), "added a second pending submission");
                self.pending =
                    Some(json!({"id":format!("q{}", self.adds.len()),"input":params["input"]}));
                if self.lose_reply {
                    self.lose_reply = false;
                    return None;
                }
                json!({"queuedSubmission":self.pending})
            }
            "thread/queue/update" => {
                self.updates += 1;
                let item = self.pending.as_mut().unwrap();
                assert_eq!(params["queuedSubmissionId"], item["id"]);
                item["input"] = params["input"].clone();
                json!({"queuedSubmission":item})
            }
            "thread/resume" => {
                self.resumes += 1;
                return Some(json!({"id":id,"error":{"code":-32600,"message":"active writer"}}));
            }
            other => panic!("unexpected RPC {other}"),
        };
        Some(json!({"id":id,"result":result}))
    }
}

async fn serve(socket: UnixListener, state: Arc<Mutex<Daemon>>) {
    while let Ok((stream, _)) = socket.accept().await {
        let state = state.clone();
        tokio::spawn(async move {
            let Ok(mut ws) = accept_async(stream).await else {
                return;
            };
            while let Some(Ok(Message::Text(text))) = ws.next().await {
                let request: Value = serde_json::from_str(&text).unwrap();
                if request["method"] == "initialized" {
                    continue;
                }
                let Some(reply) = state.lock().unwrap().reply(&request) else {
                    break;
                };
                if ws
                    .send(Message::Text(reply.to_string().into()))
                    .await
                    .is_err()
                {
                    break;
                }
            }
        });
    }
}

fn private(path: &Path, text: &str) {
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, text).unwrap();
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).unwrap();
    fs::rename(tmp, path).unwrap();
}

fn script(path: &Path, body: &str) {
    fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

fn command(home: &Path, program: &Path) -> Command {
    let mut cmd = Command::new(program);
    cmd.env_clear()
        .env("HOME", home)
        .env("CODEX_HOME", home.join("codex"))
        .env(
            "PATH",
            std::env::join_paths([home, Path::new("/bin"), Path::new("/usr/bin")]).unwrap(),
        )
        .current_dir(home)
        .kill_on_drop(true);
    cmd
}

async fn checked(command: &mut Command) -> String {
    let out = command.output().await.unwrap();
    assert!(out.status.success(), "{out:?}");
    String::from_utf8(out.stdout).unwrap()
}

async fn until(what: &str, mut found: impl FnMut() -> bool) {
    timeout(Duration::from_secs(12), async {
        while !found() {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting for {what}"));
}

async fn exited(child: &mut Child) {
    let status = timeout(Duration::from_secs(4), child.wait())
        .await
        .expect("listener did not exit")
        .unwrap();
    assert!(status.success(), "{status}");
}

struct Fixture {
    home: tempfile::TempDir,
    store: Store,
    human: CowchatClient,
    key: String,
    record: Value,
    room: String,
    token: String,
    mapping: PathBuf,
    cursor: PathBuf,
    wake: PathBuf,
    parent: Child,
    daemon: Arc<Mutex<Daemon>>,
    tasks: [tokio::task::JoinHandle<()>; 2],
}

impl Drop for Fixture {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

impl Fixture {
    async fn new() -> Self {
        let real = cli();
        let home = tempfile::Builder::new()
            .prefix("cw")
            .tempdir_in("/tmp")
            .unwrap();
        let root = home.path();
        let db_path = root.join("server.db");
        let store = Store::open(&db_path).unwrap();
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(sha2::Sha256::digest(verifier.as_bytes()));
        let (request, state) = store
            .social_oauth_start("github", &challenge, None, 49233, "test-source")
            .unwrap();
        store.social_oauth_claim("github", &state).unwrap();
        let (_, code) = store
            .social_oauth_complete("github", &state, "owner", "Owner")
            .unwrap();
        let owner = store
            .social_oauth_exchange(&request, &verifier, &code)
            .unwrap();
        let key = owner["device_key"].as_str().unwrap().to_owned();
        let bot = store
            .social_action(
                &key,
                "POST",
                "agents",
                &json!({"name":"Cowbot","mint_only":true}),
            )
            .unwrap();
        let server = CowchatServer::new(ServerConfig {
            socket_path: root.join("server.sock"),
            tcp_addr: None,
            http_addr: Some("127.0.0.1:0".into()),
            db_path,
            auth_key_path: root.join("server-auth.key"),
            no_auth: false,
            allow_keyless_local: false,
            allow_private_webhooks: false,
            http_signup_enabled: false,
            http_admin_secret: None,
            http_allowed_origins: vec![],
            trusted_proxy_ips: vec![],
            blob_idle_expiry_seconds: cowchat_server::server::DEFAULT_BLOB_IDLE_EXPIRY_SECS,
            max_rooms: None,
        })
        .unwrap();
        let url = format!("ws://{}/ws", server.http_addr().unwrap());
        let cowchat = tokio::spawn(async move { server.run().await.unwrap() });
        let dir = root.join(".cowchat/codex-sessions");
        fs::create_dir_all(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        private(
            &root.join(".cowchat/hosted-bot.json"),
            &json!({"url":url,"api_key":bot["api_key"],"kind":"mint_only"}).to_string(),
        );
        let id = format!("session:{}", Uuid::new_v4());
        let started: Value = serde_json::from_str(
            &checked(command(root, real).args([
                "--url",
                &url,
                "--name",
                "Codex test",
                "session",
                "start",
                "--id",
                &id,
                "--harness",
                "codex",
                "--folder",
                "repo",
                "--wake",
                "roundup",
                "--roundup-minutes",
                "60",
            ]))
            .await,
        )
        .unwrap();
        let room = started["room_id"].as_str().unwrap().to_owned();
        let mut file: Value =
            serde_json::from_slice(&fs::read(started["session_file"].as_str().unwrap()).unwrap())
                .unwrap();
        let token = file["session_token"].as_str().unwrap().to_owned();
        file["url"] = json!("ws://127.0.0.1:1/ws");
        private(&root.join("offline.json"), &file.to_string());
        let human = CowchatClient::connect_ws(&url, &key, "owner", None, vec![])
            .await
            .unwrap();
        human.join_room(&room).await.unwrap();

        let control = root.join("codex/app-server-control");
        fs::create_dir_all(&control).unwrap();
        let socket = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
        let daemon = Arc::new(Mutex::new(Daemon::default()));
        let codex = tokio::spawn(serve(socket, daemon.clone()));
        let parent = command(root, Path::new("/bin/sleep"))
            .arg("300")
            .spawn()
            .unwrap();
        let pid = parent.id().unwrap();
        // The sandbox has no ps. Give each real test process a stable start
        // marker only while it is alive. Signal zero never sends a signal.
        script(
            &root.join("ps"),
            r#"
[ "$1 $2 $3" = "-o lstart= -p" ] || exit 2
kill -0 "$4" 2>/dev/null || exit 1
echo "start $4"
"#,
        );
        // The shim logs launches, simulates old versions and can point a
        // probe at an unreachable server. Waiters always exec the real CLI.
        script(
            &root.join("cowchat"),
            r#"
echo "$*" >> "$HOME/calls"
if [ "$1 $2" = "wait --help" ]; then
    [ ! -e "$HOME/old" ] || { echo "wait --mentions-only"; exit 0; }
    [ ! -e "$HOME/broken" ] || exit 1
elif [ "$1 $2" = "session wake" ]; then
    [ ! -e "$HOME/unsupported" ] || exit 5
    [ ! -e "$HOME/offline" ] || export COWCHAT_SESSION_FILE="$HOME/offline.json"
elif [ "$7" = "wait" ]; then
    echo "$$ $COWCHAT_LISTENER_PID $COWCHAT_FALLBACK_CURSOR $COWCHAT_WAKE_FILE $*" >> "$HOME/waits"
    # The old CLI has no listener-specific handling of --since-seq tip.
    [ ! -e "$HOME/old" ] || unset COWCHAT_LISTENER_PID
fi
exec "$REAL_CLI" "$@"
"#,
        );

        let mapping = dir.join("thread.json");
        let cursor = mapping.with_extension("cursor");
        let wake = mapping.with_extension("wake.sqlite");
        let record = json!({"thread_id":Uuid::new_v4(),"id":id,"name":"Codex test",
            "session_file":started["session_file"],"parent_pid":pid,"parent_started":format!("start {pid}"),
            "cursor":cursor,"wake_file":wake,"ended":false});
        private(&mapping, &record.to_string());
        Self {
            home,
            store,
            human,
            key,
            record,
            room,
            token,
            mapping,
            cursor,
            wake,
            parent,
            daemon,
            tasks: [cowchat, codex],
        }
    }

    fn daemon(&self) -> MutexGuard<'_, Daemon> {
        self.daemon.lock().unwrap()
    }

    fn listen(&self, minute_ms: u64) -> Child {
        command(self.home.path(), Path::new(BRIDGE))
            .env("REAL_CLI", cli())
            .env("COWCHAT_CLI_BINARY", self.home.path().join("cowchat"))
            .env("COWCHAT_TEST_MINUTE_MS", minute_ms.to_string())
            .args(["listen-session", "--mapping"])
            .arg(&self.mapping)
            .spawn()
            .unwrap()
    }

    fn waits(&self) -> Vec<String> {
        fs::read_to_string(self.home.path().join("waits"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    fn calls(&self, part: &str) -> usize {
        fs::read_to_string(self.home.path().join("calls"))
            .unwrap_or_default()
            .lines()
            .filter(|line| line.contains(part))
            .count()
    }

    fn flag(&self, name: &str, on: bool) {
        let path = self.home.path().join(name);
        if on {
            fs::write(path, "").unwrap();
        } else {
            fs::remove_file(path).unwrap();
        }
    }

    fn publish(&self, ended: bool) {
        let mut record = self.record.clone();
        if ended {
            record["ended"] = json!(true);
            record["session_file"] = Value::Null;
        }
        private(&self.mapping, &record.to_string());
    }

    async fn stop(&self, child: &mut Child) {
        self.publish(true);
        exited(child).await;
    }

    fn supported(&self) -> bool {
        self.store
            .social_session_rooms(&self.token, self.record["id"].as_str().unwrap())
            .unwrap()["supported"]
            == true
    }

    async fn waiting(&self) {
        until("a version 1 heartbeat", || self.supported()).await;
    }

    async fn queued(&self, n: usize) {
        until("a queued submission", || self.daemon().resumes >= n).await;
    }

    fn state(&self) -> Value {
        let conn =
            Connection::open_with_flags(&self.wake, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let text: String = conn
            .query_row("SELECT state FROM delivery", [], |row| row.get(0))
            .unwrap();
        serde_json::from_str(&text).unwrap()
    }

    async fn session(&self, args: &[&str]) -> String {
        checked(
            command(self.home.path(), cli())
                .env(
                    "COWCHAT_SESSION_FILE",
                    self.record["session_file"].as_str().unwrap(),
                )
                .env("COWCHAT_WAKE_FILE", &self.wake)
                .env("COWCHAT_FALLBACK_CURSOR", &self.cursor)
                .arg("session")
                .args(args),
        )
        .await
    }

    async fn read(&self, id: &str) -> String {
        self.session(&["read", "--wake", id]).await
    }

    async fn send(&self, room: &str, text: &str, mention: bool) -> i64 {
        let mentions = if mention {
            vec![self.record["id"].as_str().unwrap().to_owned()]
        } else {
            vec![]
        };
        self.human
            .send_message(room, text, None, mentions)
            .await
            .unwrap()
            .seq
    }

    async fn shared(&self) -> String {
        let room = self
            .store
            .social_action(&self.key, "POST", "rooms", &json!({"name":"shared"}))
            .unwrap();
        let id = room["room_id"].as_str().unwrap();
        self.store
            .social_action(
                &self.key,
                "POST",
                &format!("rooms/{id}/agents"),
                &json!({"agent_ids":[self.record["id"]]}),
            )
            .unwrap();
        self.human.join_room(id).await.unwrap();
        id.to_owned()
    }
}

#[tokio::test]
async fn waiter_renews_and_only_reannounces_an_unread_batch_after_the_turn() {
    let f = Fixture::new().await;
    let mut listener = f.listen(500);
    f.waiting().await;
    let first = f.waits();
    assert_eq!(first.len(), 1);
    assert!(first[0].contains(&format!(
        " {} {} {} --url ",
        listener.id().unwrap(),
        f.cursor.display(),
        f.wake.display()
    )));
    assert!(first[0].ends_with(&format!(
        "--name Codex test --agent-id {} wait {} --approved-rooms --session-wake \
         --loop --heartbeat-secs 0 --idle-timeout 30 --cursor-file {}",
        f.record["id"].as_str().unwrap(),
        f.room,
        f.wake.display()
    )));
    let beats = f.calls("session heartbeat");
    sleep(Duration::from_millis(650)).await;
    assert_eq!(f.calls("session heartbeat"), beats);
    f.send(&f.room, "a private message", false).await;
    f.queued(1).await;
    let state = f.state();
    let id = state["unread"][0]["id"].as_str().unwrap();
    let text = f.daemon().text().to_owned();
    assert_eq!(text.lines().count(), 1);
    assert!(text.starts_with("Cowchat message (1) for this session."));
    assert!(text.contains(&format!(
        "{} session read --wake {id}",
        f.home
            .path()
            .join("cowchat")
            .canonicalize()
            .unwrap()
            .display()
    )));
    assert!(!text.contains("private message"));
    // Age only the wake claim, just as the server does after 150 seconds.
    Connection::open(f.home.path().join("server.db"))
        .unwrap()
        .execute(
            "UPDATE social_sessions SET wake_seen_at=unixepoch()-151 WHERE id=?1",
            [f.record["id"].as_str().unwrap()],
        )
        .unwrap();
    until("unversioned heartbeat while queued", || {
        f.calls("session heartbeat") > beats
    })
    .await;
    assert_eq!(f.waits(), first);
    assert!(!f.supported());
    f.daemon().take(true);
    until("active turn", || f.daemon().active_reads > 1).await;
    sleep(Duration::from_millis(350)).await;
    assert_eq!(f.waits(), first);
    assert_eq!(f.daemon().adds.len(), 1);
    f.daemon().active = false;
    f.queued(2).await;
    assert_eq!(f.daemon().text(), text);
    assert!(f.supported());
    assert_eq!(f.state()["unread"][0]["announcements"], 2);
    assert!(f.read(id).await.contains("a private message"));
    let left = Instant::now();
    f.daemon().take(false);
    until("a new waiter with no visible turn", || f.waits().len() == 3).await;
    assert!(left.elapsed() >= Duration::from_millis(250));
    assert_eq!(f.daemon().adds.len(), 2);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn fifteen_minute_limit_resumes_waiting_and_merges_a_different_batch() {
    let f = Fixture::new().await;
    let mut listener = f.listen(150);
    f.waiting().await;
    f.send(&f.room, "one", false).await;
    let started = Instant::now();
    f.queued(1).await;
    let first = f.state()["unread"][0]["id"].as_str().unwrap().to_owned();
    assert!(f.read(&first).await.contains("one"));
    f.send(&f.room, "two", false).await;
    f.queued(2).await;
    assert!(started.elapsed() >= Duration::from_millis(2250));
    let second = f.state()["unread"][0]["id"].as_str().unwrap().to_owned();
    assert_ne!(first, second);
    assert_eq!(f.daemon().adds.len(), 1);
    assert_eq!(f.daemon().updates, 1);
    assert_eq!(f.daemon().text().lines().count(), 2);
    for id in [first, second] {
        assert_eq!(f.daemon().text().matches(&id).count(), 1);
    }
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn a_rejected_call_waits_for_idle_and_retries_without_another_announcement() {
    let f = Fixture::new().await;
    f.daemon().reject = true;
    let mut listener = f.listen(500);
    f.waiting().await;
    f.send(&f.room, "rejected", false).await;
    until("retry checks the active turn", || {
        f.daemon().active_reads >= 3
    })
    .await;
    assert_eq!(f.daemon().adds.len(), 1);
    assert_eq!(f.waits().len(), 1);
    f.daemon().active = false;
    f.queued(1).await;
    let calls = f.daemon().adds.clone();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0], calls[1]);
    assert_eq!(f.calls("session wake"), 2);
    assert_eq!(f.waits().len(), 1);
    assert_eq!(f.state()["unread"][0]["announcements"], 1);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn lost_reply_finds_the_same_pending_id_without_rewriting_it() {
    let f = Fixture::new().await;
    f.daemon().lose_reply = true;
    let mut listener = f.listen(500);
    f.waiting().await;
    f.send(&f.room, "lost response", false).await;
    f.queued(1).await;
    assert!(f.daemon().lists >= 2);
    assert_eq!(f.daemon().adds.len(), 1);
    assert_eq!(f.daemon().updates, 0);
    assert_eq!(f.daemon().text().lines().count(), 1);
    assert_eq!(f.calls("session wake"), 2);
    assert_eq!(f.waits().len(), 1);
    assert_eq!(f.state()["unread"][0]["announcements"], 1);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn a_completed_read_cancels_a_pending_retry() {
    let f = Fixture::new().await;
    f.daemon().reject = true;
    let mut listener = f.listen(500);
    f.waiting().await;
    f.send(&f.room, "read already", false).await;
    until("a rejected call", || f.daemon().active).await;
    let batch = f.state();
    let id = batch["unread"][0]["id"].as_str().unwrap();
    assert!(f.read(id).await.contains("read already"));
    f.daemon().active = false;
    until("waiting after the completed read", || f.waits().len() == 2).await;
    assert_eq!(f.daemon().adds.len(), 1);
    assert_eq!(f.calls("session wake"), 2);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn switching_to_mentions_and_back_preserves_pending_and_unread_without_replaying_traffic() {
    let f = Fixture::new().await;
    let shared = f.shared().await;
    let tip = f.send(&f.room, "after registration", false).await;
    f.send(&shared, "earlier pending", false).await;
    let first_seq = f.send(&shared, "first mention", true).await;
    let mut first = f.listen(500);
    f.queued(1).await;
    let original = f.state();
    let unread = original["unread"][0]["id"].as_str().unwrap();
    assert!(f.daemon().text().contains(unread));
    f.stop(&mut first).await;
    f.daemon().take(false);

    // A downgraded server answered without a wake choice. Read the old
    // positions straight from SQLite before starting the plain waiter.
    f.flag("unsupported", true);
    f.publish(false);
    let mut plain = f.listen(500);
    until("the mentions-only waiter", || f.waits().len() == 2).await;
    let cursor: Value = serde_json::from_slice(&fs::read(&f.cursor).unwrap()).unwrap();
    assert_eq!(cursor[&shared], first_seq);
    assert_eq!(cursor[&f.room], tip);
    assert!(f.waits()[1].contains("--mentions-only --since-seq tip"));
    f.send(&shared, "during fallback", false).await;
    let seq = f.send(&shared, "fallback mention", true).await;
    f.queued(2).await;
    let room_line = f.daemon().text().to_owned();
    assert!(room_line.contains(&format!("session read {shared} --since-seq {}", seq - 1)));
    assert_eq!(room_line.lines().count(), 1);
    let plain_read = f
        .session(&["read", &shared, "--since-seq", &(seq - 1).to_string()])
        .await;
    assert!(plain_read.contains("fallback mention"));
    f.stop(&mut plain).await;

    f.send(&shared, "after fallback", false).await;
    f.send(&shared, "next mention", true).await;
    f.flag("unsupported", false);
    f.publish(false);
    let mut upgraded = f.listen(100);
    f.queued(3).await;
    assert!(!f.cursor.exists());
    assert_eq!(f.daemon().updates, 1);
    assert_eq!(f.daemon().text().lines().count(), 2);
    assert!(f.daemon().text().starts_with(&room_line));
    assert!(f.daemon().text().contains(unread));
    let first_read = f.read(unread).await;
    f.daemon().take(false);
    f.queued(4).await;
    let next = f.state();
    let next_id = next["unread"][0]["id"].as_str().unwrap();
    assert_ne!(next_id, unread);
    let second_read = f.read(next_id).await;
    f.daemon().take(false);
    f.queued(5).await;
    assert!(f.daemon().text().starts_with("Cowchat roundup (2)"));
    let roundup = f.read(f.state()["unread"][0]["id"].as_str().unwrap()).await;
    let all = format!("{first_read}\n{plain_read}\n{second_read}\n{roundup}");
    for text in [
        "after registration",
        "earlier pending",
        "first mention",
        "fallback mention",
        "after fallback",
        "next mention",
    ] {
        assert_eq!(all.matches(text).count(), 1, "{all}");
    }
    assert!(!all.contains("during fallback"), "{all}");
    assert!(!f.cursor.exists());
    f.stop(&mut upgraded).await;
}

#[tokio::test]
async fn only_a_definite_answer_changes_the_mode_on_idle_exit() {
    let f = Fixture::new().await;
    f.flag("offline", true);
    let mut listener = f.listen(100);
    until("initial probe", || f.calls("session wake") == 1).await;
    sleep(Duration::from_millis(250)).await;
    assert!(f.waits().is_empty(), "unreachable server selected a mode");
    f.flag("offline", false);
    f.waiting().await;
    f.flag("offline", true);
    until("second wake waiter", || f.waits().len() >= 2).await;
    assert!(f.waits()[1].contains("--session-wake"));
    assert_eq!(f.calls("session wake"), 3);
    f.flag("offline", false);
    f.flag("unsupported", true);
    until("downgrade on exit 5", || f.waits().len() >= 3).await;
    assert!(f.waits()[2].contains("--mentions-only"));
    f.flag("unsupported", false);
    until("upgrade while still listening", || {
        f.waits().len() >= 4 && !f.cursor.exists()
    })
    .await;
    assert!(f.waits()[3].contains("--session-wake"));
    assert_eq!(f.calls("session wake"), 5);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn failed_help_retries_and_an_old_cli_starts_at_registration() {
    let f = Fixture::new().await;
    let seq = f.send(&f.room, "before the first wait", false).await;
    f.flag("broken", true);
    let mut listener = f.listen(100);
    until("failed help", || f.calls("wait --help") == 1).await;
    sleep(Duration::from_millis(250)).await;
    assert!(f.waits().is_empty());
    f.flag("broken", false);
    f.flag("old", true);
    until("old CLI waiter", || !f.waits().is_empty()).await;
    assert!(f.waits()[0].contains("--mentions-only --since-seq tip"));
    assert_eq!(f.calls("session wake"), 0);
    assert_eq!(f.calls("rooms tip"), 0);
    assert!(!f.supported());
    assert!(!f.wake.exists());
    f.queued(1).await;
    assert!(f.daemon().text().contains(&format!(
        "session read {} --since-seq {}",
        f.room,
        seq - 1
    )));
    f.daemon().take(false);
    f.send(&f.room, "new message", false).await;
    f.queued(2).await;
    assert!(f
        .daemon()
        .text()
        .contains(&format!("session read {} --since-seq {seq}", f.room)));
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn old_mapping_keeps_its_existing_json_cursor() {
    let mut f = Fixture::new().await;
    f.record.as_object_mut().unwrap().remove("wake_file");
    f.record.as_object_mut().unwrap().remove("cursor");
    f.publish(false);
    let legacy = f.mapping.with_extension("cursor.json");
    let tip = f.send(&f.room, "seen before", false).await;
    private(&legacy, &json!({&f.room:tip}).to_string());
    f.send(&f.room, "after legacy cursor", false).await;
    let mut listener = f.listen(500);
    f.queued(1).await;
    assert_eq!(f.calls("wait --help"), 0);
    assert_eq!(f.calls("session wake"), 0);
    assert!(f.waits()[0].contains("--mentions-only"));
    until("legacy cursor committed", || {
        let saved: Value = serde_json::from_slice(&fs::read(&legacy).unwrap()).unwrap();
        saved[&f.room] == tip + 1
    })
    .await;
    assert!(f.daemon().text().contains(&format!("--since-seq {tip}")));
    assert!(!f.wake.exists() && !f.cursor.exists());
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn a_plain_waiter_delivers_a_message_accepted_before_the_listener_starts() {
    let f = Fixture::new().await;
    f.flag("unsupported", true);
    let seq = f.send(&f.room, "before the first wait", false).await;
    let mut listener = f.listen(500);
    f.queued(1).await;
    assert!(f.daemon().text().contains(&format!(
        "session read {} --since-seq {}",
        f.room,
        seq - 1
    )));
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn a_handover_during_a_rejected_room_call_keeps_the_mention_for_the_new_waiter() {
    let f = Fixture::new().await;
    f.flag("unsupported", true);
    f.daemon().reject = true;
    let mut first = f.listen(500);
    // Connecting already puts the session in its room. Wait for the plain
    // waiter to publish its starting position in its private copy.
    until("the plain waiter's starting cursor", || {
        let waits = f.waits();
        let Some((_, path)) = waits
            .first()
            .and_then(|line| line.rsplit_once(" --cursor-file "))
        else {
            return false;
        };
        fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .is_some_and(|positions| positions[&f.room] == 0)
    })
    .await;
    assert!(!f.cursor.exists());
    let seq = f.send(&f.room, "pending during handover", false).await;
    until("the rejected call", || !f.daemon().adds.is_empty()).await;
    assert!(f.daemon().active);
    let saved: Value = serde_json::from_slice(&fs::read(&f.cursor).unwrap()).unwrap();
    assert_eq!(saved[&f.room], seq - 1);
    f.flag("unsupported", false);
    let mut resumed = f.listen(500);
    exited(&mut first).await;
    f.daemon().active = false;
    f.queued(1).await;
    assert!(f.daemon().text().starts_with("Cowchat message (1)"));
    let read = f.read(f.state()["unread"][0]["id"].as_str().unwrap()).await;
    assert_eq!(read.matches("pending during handover").count(), 1);
    assert!(!f.cursor.exists());
    f.stop(&mut resumed).await;
}

fn waiter_pid(launch: &str) -> i32 {
    launch.split_whitespace().next().unwrap().parse().unwrap()
}

fn alive(pid: i32) -> bool {
    // SAFETY: the positive PID comes from our own waiter. Signal 0 only checks for existence.
    assert!(pid > 0);
    unsafe { libc::kill(pid, 0) == 0 }
}

#[tokio::test]
async fn ending_or_losing_the_recorded_parent_reaps_the_waiter() {
    let mut f = Fixture::new().await;
    let mut first = f.listen(500);
    f.waiting().await;
    let pid = waiter_pid(&f.waits()[0]);
    assert!(alive(pid));
    f.stop(&mut first).await;
    assert!(!alive(pid));

    f.publish(false);
    let mut second = f.listen(500);
    until("resumed waiter", || f.waits().len() == 2).await;
    let pid = waiter_pid(&f.waits()[1]);
    assert!(alive(pid));
    f.parent.kill().await.unwrap();
    exited(&mut second).await;
    assert!(!alive(pid));
}

#[tokio::test]
async fn a_new_token_file_for_the_same_id_also_stops_the_waiter() {
    let mut f = Fixture::new().await;
    let mut listener = f.listen(500);
    f.waiting().await;
    let token = f.home.path().join("replacement.json");
    fs::copy(f.record["session_file"].as_str().unwrap(), &token).unwrap();
    f.record["session_file"] = json!(token);
    f.publish(false);
    exited(&mut listener).await;
    assert!(!alive(waiter_pid(&f.waits()[0])));
}

#[tokio::test]
async fn replacement_id_uses_its_own_files_and_leaves_the_previous_positions_alone() {
    let mut f = Fixture::new().await;
    let mut first = f.listen(500);
    f.waiting().await;
    let pid = waiter_pid(&f.waits()[0]);
    let old_wake = f.wake.clone();
    let old_cursor = f.cursor.clone();
    let uuid = Uuid::new_v4();
    let id = format!("session:{uuid}");
    let url = serde_json::from_slice::<Value>(
        &fs::read(f.record["session_file"].as_str().unwrap()).unwrap(),
    )
    .unwrap()["url"]
        .clone();
    let started: Value = serde_json::from_str(
        &checked(command(f.home.path(), cli()).args([
            "--url",
            url.as_str().unwrap(),
            "--name",
            "Codex test",
            "session",
            "start",
            "--id",
            &id,
            "--harness",
            "codex",
            "--folder",
            "repo",
        ]))
        .await,
    )
    .unwrap();
    let room = started["room_id"].as_str().unwrap().to_owned();
    f.human.join_room(&room).await.unwrap();
    f.cursor = f.mapping.with_extension(format!("{uuid}.cursor"));
    f.wake = f.mapping.with_extension(format!("{uuid}.wake.sqlite"));
    f.record["session_file"] = started["session_file"].clone();
    f.record["id"] = json!(id);
    f.record["cursor"] = json!(f.cursor);
    f.record["wake_file"] = json!(f.wake);
    f.publish(false);
    exited(&mut first).await;
    assert!(!alive(pid));
    private(&old_cursor, "untouched");
    let previous = fs::read(&old_wake).unwrap();
    let tip = f.send(&room, "old", false).await;
    private(&f.cursor, &json!({&room:tip}).to_string());
    f.send(&room, "new", false).await;
    let mut second = f.listen(500);
    f.queued(1).await;
    assert!(f.waits()[1].contains(&format!("{} {}", f.cursor.display(), f.wake.display())));
    assert!(f.waits()[1].ends_with(f.wake.to_str().unwrap()));
    assert!(!f.cursor.exists());
    let read = f.read(f.state()["unread"][0]["id"].as_str().unwrap()).await;
    assert!(read.contains("new") && !read.contains("old"), "{read}");
    assert_eq!(fs::read_to_string(&old_cursor).unwrap(), "untouched");
    assert_eq!(fs::read(&old_wake).unwrap(), previous);
    f.stop(&mut second).await;
}

#[tokio::test]
async fn an_overlapping_resume_takes_over_but_a_dead_requester_does_not() {
    let f = Fixture::new().await;
    let mut first = f.listen(15_000);
    f.waiting().await;
    let pid = waiter_pid(&f.waits()[0]);
    let request = f.mapping.with_extension("listener.next");
    let mut gone = command(f.home.path(), Path::new("/usr/bin/true"))
        .spawn()
        .unwrap();
    let dead = gone.id().unwrap();
    gone.wait().await.unwrap();
    private(&request, &format!("{dead} start {dead}"));
    sleep(Duration::from_millis(620)).await;
    assert!(first.try_wait().unwrap().is_none() && alive(pid));
    private(
        &request,
        &format!("{} previous start", f.parent.id().unwrap()),
    );
    sleep(Duration::from_millis(620)).await;
    assert!(first.try_wait().unwrap().is_none() && alive(pid));

    // Both publications fall between the incumbent's checks. Nothing about
    // the binding changed, so it must see the new listener's live request.
    f.publish(true);
    f.publish(false);
    let mut resumed = f.listen(500);
    let new_pid = resumed.id().unwrap();
    until("a live takeover request", || {
        fs::read_to_string(&request).is_ok_and(|s| s.starts_with(&format!("{new_pid} ")))
    })
    .await;
    exited(&mut first).await;
    assert!(!alive(pid));
    until("new listener's waiter", || f.waits().len() == 2).await;
    assert!(f.waits()[1].contains(&format!(" {new_pid} ")));
    f.send(&f.room, "after resume", false).await;
    f.queued(1).await;
    assert_eq!(f.daemon().adds.len(), 1);
    f.stop(&mut resumed).await;
}

#[tokio::test]
async fn daemon_recovers_during_wait_and_during_the_active_turn() {
    let f = Fixture::new().await;
    let mut listener = f.listen(500);
    f.waiting().await;
    f.daemon().offline = true;
    until("failed probe while waiting", || {
        f.daemon().lost_connections > 0
    })
    .await;
    assert_eq!(f.waits().len(), 1);
    assert!(alive(waiter_pid(&f.waits()[0])));
    f.daemon().offline = false;
    f.send(&f.room, "delivery", false).await;
    f.queued(1).await;
    f.daemon().take(true);
    until("active turn", || f.daemon().active_reads > 0).await;
    f.daemon().offline = true;
    let before = f.daemon().lost_connections;
    until("failed probes while active", || {
        f.daemon().lost_connections >= before + 3
    })
    .await;
    let reads = f.daemon().active_reads;
    f.daemon().offline = false;
    until("recovered active probe", || f.daemon().active_reads > reads).await;
    assert_eq!(f.waits().len(), 1);
    f.daemon().active = false;
    f.queued(2).await;
    assert_eq!(f.waits().len(), 2);
    f.stop(&mut listener).await;
}

#[tokio::test]
async fn only_the_exact_thread_read_error_for_this_thread_stops_the_listener() {
    let f = Fixture::new().await;
    let mut listener = f.listen(200);
    f.waiting().await;
    let expected = format!(
        "thread not loaded: {}",
        f.record["thread_id"].as_str().unwrap()
    );
    for (code, message) in [
        (-32600, format!("thread not loaded: {}", Uuid::new_v4())),
        (-32601, expected.clone()),
        (-32600, format!("{expected} temporarily")),
        (-32600, "internal failure".to_owned()),
    ] {
        let reads = f.daemon().reads;
        f.daemon().read_error = Some(json!({"code":code,"message":message}));
        until("two more probes", || f.daemon().reads >= reads + 2).await;
        assert_eq!(f.waits().len(), 1);
        assert!(alive(waiter_pid(&f.waits()[0])));
    }
    f.daemon().read_error = Some(json!({"code":-32600,"message":expected}));
    exited(&mut listener).await;
    assert!(!alive(waiter_pid(&f.waits()[0])));
}
