//! Core's `cowchat-server`, run as a child process for the CLI tests.
//!
//! The server is Core's (cowboyinc/core), not this workspace's.
//! `COWCHAT_SERVER_BIN` names the binary, which must be the release
//! `cowchat-server.env` pins; CI fetches it with `scripts/fetch-core-server.sh`.
//! Tests talk to it as users do, over TCP, the Unix socket or HTTP.
//!
//! Where a test needs state that no request can make (a completed social
//! sign-in, an expired session, a purged message), it writes the server's
//! SQLite file directly. That couples these tests to Core's schema on purpose:
//! when the pin moves to a server whose schema differs, they fail loudly.

#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// How a test's server is started, as the flags of `cowchat-server serve`.
/// `127.0.0.1:0` lets the server pick a free port; the address it bound is
/// read from its log.
pub struct ServerConfig {
    pub socket_path: PathBuf,
    pub tcp_addr: Option<String>,
    pub http_addr: Option<String>,
    pub db_path: PathBuf,
    pub auth_key_path: PathBuf,
    pub no_auth: bool,
    pub allow_keyless_local: bool,
    pub allow_private_webhooks: bool,
    pub http_signup_enabled: bool,
    pub http_admin_secret: Option<String>,
    pub http_allowed_origins: Vec<String>,
    pub max_rooms: Option<u64>,
}

/// A running server. Dropping it kills the process.
pub struct CowchatServer {
    child: Child,
    tcp_addr: Option<String>,
    http_addr: Option<String>,
    api_key: String,
}

/// The pinned binary, checked once against the pinned version.
pub fn server_bin() -> PathBuf {
    static BIN: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    BIN.get_or_init(|| {
        let bin = std::env::var_os("COWCHAT_SERVER_BIN")
            .map(PathBuf::from)
            .expect(
            "set COWCHAT_SERVER_BIN to Core's cowchat-server, the release cowchat-server.env pins \
             (scripts/fetch-core-server.sh fetches it)",
        );
        let pin = include_str!("../../../../cowchat-server.env");
        let version = pin
            .lines()
            .find_map(|line| line.strip_prefix("COWCHAT_SERVER_VERSION="))
            .expect("cowchat-server.env names COWCHAT_SERVER_VERSION");
        let out = Command::new(&bin).arg("--version").output().unwrap();
        assert_eq!(
            String::from_utf8_lossy(&out.stdout).trim(),
            format!("cowchat-server {version}"),
            "COWCHAT_SERVER_BIN is not the pinned server"
        );
        bin
    })
    .clone()
}

/// The address a listener bound, from the line the server logs for it at
/// info ("Listening on TCP: …", "HTTP/WebSocket listening on …").
fn logged_addr(log: &str, prefix: &str) -> Option<String> {
    log.lines()
        .find_map(|line| line.split_once(prefix))
        .map(|(_, addr)| addr.trim().to_owned())
}

impl CowchatServer {
    /// Starts the server and waits until its key file is written and every
    /// listener it was given accepts connections.
    pub async fn start(config: ServerConfig) -> CowchatServer {
        let mut command = Command::new(server_bin());
        command
            .arg("serve")
            .arg("--socket")
            .arg(&config.socket_path)
            .arg("--db")
            .arg(&config.db_path)
            .arg("--key-file")
            .arg(&config.auth_key_path)
            .env_remove("COWCHAT_MAX_ROOMS")
            .env("RUST_LOG", "info");
        match &config.tcp_addr {
            Some(addr) => command.args(["--tcp", addr]),
            None => command.arg("--no-tcp"),
        };
        if let Some(addr) = &config.http_addr {
            command.args(["--http", addr]);
        }
        if config.no_auth {
            command.arg("--no-auth");
        }
        if !config.allow_keyless_local {
            command.arg("--require-local-auth");
        }
        if config.allow_private_webhooks {
            command.arg("--allow-private-webhooks");
        }
        if config.http_signup_enabled {
            command.arg("--enable-http-signup");
        }
        if let Some(secret) = &config.http_admin_secret {
            command.args(["--http-admin-secret", secret]);
        }
        for origin in &config.http_allowed_origins {
            command.args(["--http-origin", origin]);
        }
        if let Some(max) = config.max_rooms {
            command.args(["--max-rooms", &max.to_string()]);
        }
        let log = config.db_path.with_extension("server.log");
        let output = std::fs::File::create(&log).unwrap();
        command
            .stdin(Stdio::null())
            .stdout(output.try_clone().unwrap())
            .stderr(output);
        let mut server = CowchatServer {
            child: command.spawn().unwrap(),
            tcp_addr: None,
            http_addr: None,
            api_key: String::new(),
        };
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(status) = server.child.try_wait().unwrap() {
                panic!(
                    "cowchat-server exited ({status}): {}",
                    std::fs::read_to_string(&log).unwrap_or_default()
                );
            }
            let text = std::fs::read_to_string(&log).unwrap_or_default();
            if config.tcp_addr.is_some() && server.tcp_addr.is_none() {
                server.tcp_addr = logged_addr(&text, "Listening on TCP: ");
            }
            if config.http_addr.is_some() && server.http_addr.is_none() {
                server.http_addr = logged_addr(&text, "HTTP/WebSocket listening on ");
            }
            if server.ready(&config) {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "cowchat-server did not start: {}",
                std::fs::read_to_string(&log).unwrap_or_default()
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        server.api_key = std::fs::read_to_string(&config.auth_key_path)
            .unwrap()
            .trim()
            .to_owned();
        server
    }

    fn ready(&self, config: &ServerConfig) -> bool {
        let listening = |wanted: &Option<String>, bound: &Option<String>| {
            wanted.is_none()
                || bound
                    .as_ref()
                    .is_some_and(|addr| std::net::TcpStream::connect(addr).is_ok())
        };
        std::fs::metadata(&config.auth_key_path).is_ok_and(|m| m.len() > 0)
            && Path::new(&config.socket_path).exists()
            && listening(&config.tcp_addr, &self.tcp_addr)
            && listening(&config.http_addr, &self.http_addr)
    }

    pub fn tcp_addr(&self) -> Option<&str> {
        self.tcp_addr.as_deref()
    }

    pub fn http_addr(&self) -> Option<&str> {
        self.http_addr.as_deref()
    }

    pub fn api_key(&self) -> &str {
        &self.api_key
    }
}

impl Drop for CowchatServer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A plain HTTP/1.0 JSON request to the test server, without a runtime.
fn http_json(
    addr: &str,
    method: &str,
    path: &str,
    bearer: Option<&str>,
    body: &serde_json::Value,
) -> (u16, serde_json::Value) {
    use std::io::{Read, Write};
    let body = body.to_string();
    let auth = bearer
        .map(|key| format!("Authorization: Bearer {key}\r\n"))
        .unwrap_or_default();
    let mut stream = std::net::TcpStream::connect(addr).unwrap();
    write!(
        stream,
        "{method} {path} HTTP/1.0\r\nHost: {addr}\r\n{auth}Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
    let mut response = Vec::new();
    stream.read_to_end(&mut response).unwrap();
    let response = String::from_utf8_lossy(&response);
    let (head, body) = response.split_once("\r\n\r\n").unwrap_or((&response, ""));
    let status = head
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse().ok())
        .unwrap_or(0);
    (
        status,
        serde_json::from_str(body).unwrap_or(serde_json::Value::Null),
    )
}

/// Signs a person in with GitHub without GitHub. The server must have social
/// sign-in on (`COWCHAT_SOCIAL_PUBLIC_ORIGIN` set before it starts).
///
/// Writes the row the server's OAuth start, claim and provider callback leave
/// behind (`social_oauth`, Core's schema), then completes the sign-in through
/// the server's real `POST /auth/social/exchange`. Returns the exchange's JSON:
/// `device_key` and `account`.
pub fn sign_in(http_addr: &str, db_path: &Path, subject: &str, label: &str) -> serde_json::Value {
    use base64::Engine;
    use sha2::Digest;
    let hash = |value: &str| hex::encode(sha2::Sha256::digest(value.as_bytes()));
    let request = uuid::Uuid::new_v4().to_string();
    let state = uuid::Uuid::new_v4().to_string();
    let completion = uuid::Uuid::new_v4().to_string();
    let verifier = "v".repeat(64);
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(sha2::Sha256::digest(verifier.as_bytes()));
    rusqlite::Connection::open(db_path)
        .unwrap()
        .execute(
            "INSERT INTO social_oauth(request_hash,state_hash,provider,challenge,callback_port,\
             source_hash,completion_hash,provider_subject,provider_label,expires,claimed) \
             VALUES(?1,?2,'github',?3,49233,?4,?5,?6,?7,unixepoch()+600,1)",
            rusqlite::params![
                hash(&request),
                hash(&state),
                challenge,
                hash("test-source"),
                hash(&completion),
                subject,
                label
            ],
        )
        .unwrap();
    let (status, value) = http_json(
        http_addr,
        "POST",
        "/auth/social/exchange",
        None,
        &serde_json::json!({
            "request_id": request,
            "code_verifier": verifier,
            "completion_code": completion,
        }),
    );
    assert_eq!(status, 200, "social sign-in exchange: {value}");
    value
}

/// A message as the server stored it.
#[derive(Clone, Debug)]
pub struct Message {
    pub message_id: String,
    pub agent_id: String,
    pub agent_name: String,
    pub content: String,
    pub reply_to_message: Option<String>,
    pub metadata: serde_json::Value,
    pub seq: i64,
}

/// An agent's presence: status, detail and progress.
pub type Presence = (String, Option<String>, Option<i64>);

/// What the old in-process tests read from and did to the server's store,
/// done through the running server's HTTP API or, where no request can do it,
/// its SQLite file (Core's schema).
pub struct Store {
    db_path: PathBuf,
    http_addr: String,
}

impl Store {
    pub fn new(db_path: &Path, http_addr: &str) -> Store {
        Store {
            db_path: db_path.to_owned(),
            http_addr: http_addr.to_owned(),
        }
    }

    fn db(&self) -> rusqlite::Connection {
        let db = rusqlite::Connection::open(&self.db_path).unwrap();
        db.busy_timeout(Duration::from_secs(5)).unwrap();
        db
    }

    /// A signed-in person's social action, through `/social/v1/<path>`.
    pub fn social_action(
        &self,
        device_key: &str,
        method: &str,
        path: &str,
        body: &serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        let (status, value) = http_json(
            &self.http_addr,
            method,
            &format!("/social/v1/{path}"),
            Some(device_key),
            body,
        );
        if (200..300).contains(&status) {
            Ok(value)
        } else {
            Err(format!("social {method} {path}: {status} {value}"))
        }
    }

    /// The room's latest `limit` messages, oldest first.
    pub fn get_history(
        &self,
        room_id: &str,
        limit: u32,
        _before: Option<()>,
    ) -> Result<Vec<Message>, rusqlite::Error> {
        let db = self.db();
        let mut stmt = db.prepare(
            "SELECT message_id, agent_id, agent_name, content, reply_to_message, metadata, seq FROM messages \
             WHERE room_id = ?1 ORDER BY created_at DESC, rowid DESC LIMIT ?2",
        )?;
        let mut messages = stmt
            .query_map(rusqlite::params![room_id, limit], |row| {
                let metadata: Option<String> = row.get(5)?;
                Ok(Message {
                    message_id: row.get(0)?,
                    agent_id: row.get(1)?,
                    agent_name: row.get(2)?,
                    content: row.get(3)?,
                    reply_to_message: row.get(4)?,
                    metadata: metadata
                        .and_then(|text| serde_json::from_str(&text).ok())
                        .unwrap_or(serde_json::Value::Null),
                    seq: row.get(6)?,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        messages.reverse();
        Ok(messages)
    }

    /// The agent's presence, if it has one.
    pub fn get_presence(&self, agent_id: &str) -> Result<Option<Presence>, rusqlite::Error> {
        use rusqlite::OptionalExtension;
        self.db()
            .query_row(
                "SELECT status, status_detail, progress FROM presence WHERE agent_id = ?1",
                [agent_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()
    }

    /// Whether the server holds the blob.
    pub fn get_blob(&self, blob_id: &str) -> Result<Option<String>, rusqlite::Error> {
        use rusqlite::OptionalExtension;
        self.db()
            .query_row(
                "SELECT blob_id FROM blobs WHERE blob_id = ?1",
                [blob_id],
                |row| row.get(0),
            )
            .optional()
    }

    /// Whether the server would show the agent's presence in the room
    /// (`Store::room_presence_allowed` in Core).
    pub fn room_presence_allowed(&self, room: &str, agent_id: &str) -> bool {
        let db = self.db();
        let managed: bool = db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1)",
                [room],
                |row| row.get(0),
            )
            .unwrap();
        if !managed {
            return true;
        }
        db.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM social_members m WHERE m.room_id=?1 AND m.account_id=?2
                UNION SELECT 1 FROM social_admissions a JOIN social_agents b ON b.id=a.agent_id AND b.revoked=0
                    JOIN social_members m ON m.room_id=a.room_id AND m.account_id=b.owner_id
                    WHERE a.room_id=?1 AND a.agent_id=?2
                UNION SELECT 1 FROM social_admissions a JOIN social_sessions s ON s.id=a.agent_id AND s.ended_at IS NULL
                    JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0
                    JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id
                    WHERE a.room_id=?1 AND a.agent_id=?2
            )",
            rusqlite::params![room, agent_id],
            |row| row.get(0),
        )
        .unwrap()
    }

    /// Ends a session the way the running server does after a long sleep.
    /// Only `last_seen` is backdated; the server's own sweep, which runs once
    /// a minute, ends the session. A heartbeat in the meantime makes it fresh
    /// again, so the backdate repeats until the sweep has ended it (or a
    /// restart has replaced its token). The server must then refuse `token`,
    /// the session's old one, over HTTP.
    pub async fn expire_session(&self, id: &str, token: &str) {
        let digest: Option<String> = self
            .db()
            .query_row(
                "SELECT token_digest FROM social_sessions WHERE id=?1",
                [id],
                |row| row.get(0),
            )
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(150);
        loop {
            let db = self.db();
            db.execute(
                "UPDATE social_sessions SET last_seen=unixepoch()-301 \
                 WHERE id=?1 AND ended_at IS NULL AND token_digest IS ?2",
                rusqlite::params![id, digest],
            )
            .unwrap();
            let swept: bool = db
                .query_row(
                    "SELECT ended_at IS NOT NULL OR token_digest IS NOT ?2 \
                     FROM social_sessions WHERE id=?1",
                    rusqlite::params![id, digest],
                    |row| row.get(0),
                )
                .unwrap();
            if swept {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "the server never swept session {id}"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let heartbeat = self.social_action(
            token,
            "POST",
            &format!("sessions/{id}/heartbeat"),
            &serde_json::json!({}),
        );
        assert!(
            heartbeat.is_err(),
            "the server still takes the expired session's token: {heartbeat:?}"
        );
    }
}
