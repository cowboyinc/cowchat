//! End-to-end CLI tests against an in-process server: the `wait` liveness
//! escape hatches (exit 2 = idle-timeout, 3 = peer ended), the missing-message
//! cursor/drain fix, and the LANTERN overlay flow + reconstruction.

use cowchat_client::CowchatClient;
use cowchat_server::{CowchatServer, ServerConfig};
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};
use std::time::Duration;
use tokio::io::copy_bidirectional;
use tokio::process::Command;
use tokio::time::sleep;

fn server_config(dir: &std::path::Path) -> ServerConfig {
    ServerConfig {
        socket_path: dir.join("test.sock"),
        tcp_addr: None,
        http_addr: None,
        db_path: dir.join("test.db"),
        auth_key_path: dir.join("auth.key"),
        no_auth: false,
        allow_keyless_local: false,
        allow_private_webhooks: false,
        http_signup_enabled: false,
        http_admin_secret: None,
        http_allowed_origins: vec![],
        trusted_proxy_ips: vec![],
        blob_idle_expiry_seconds: cowchat_server::server::DEFAULT_BLOB_IDLE_EXPIRY_SECS,
        max_rooms: None,
    }
}

/// Start a test server on a random TCP port; return (handle, tcp_addr, api_key, tmp).
async fn start_test_server() -> (
    tokio::task::JoinHandle<()>,
    String,
    String,
    tempfile::TempDir,
) {
    let tmp_dir = tempfile::TempDir::new().unwrap();
    let mut config = server_config(tmp_dir.path());
    config.tcp_addr = Some("127.0.0.1:0".into());
    let server = CowchatServer::new(config).unwrap();
    let tcp_addr = server.tcp_addr().unwrap().to_owned();
    let api_key = server.api_key().to_string();
    let handle = tokio::spawn(async move {
        let _ = server.run().await;
    });
    sleep(Duration::from_millis(100)).await;
    (handle, tcp_addr, api_key, tmp_dir)
}

/// TCP proxy that deliberately drops its first accepted connection, then
/// transparently forwards every reconnect to the real server.
async fn start_drop_once_proxy(
    upstream: String,
) -> (tokio::task::JoinHandle<()>, String, Arc<AtomicUsize>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let connections = Arc::new(AtomicUsize::new(0));
    let observed = connections.clone();
    let handle = tokio::spawn(async move {
        loop {
            let (mut downstream, _) = listener.accept().await.unwrap();
            let mut upstream_stream = tokio::net::TcpStream::connect(&upstream).await.unwrap();
            let attempt = observed.fetch_add(1, Ordering::SeqCst);
            tokio::spawn(async move {
                if attempt == 0 {
                    tokio::select! {
                        _ = sleep(Duration::from_millis(500)) => {}
                        _ = copy_bidirectional(&mut downstream, &mut upstream_stream) => {}
                    }
                    return;
                }
                let _ = copy_bidirectional(&mut downstream, &mut upstream_stream).await;
            });
        }
    });
    (handle, addr, connections)
}

/// `wait --loop` must reconnect after a transport dies instead of surfacing
/// the request timeout as exit 1. A message sent after reconnection still wakes
/// the original CLI process.
#[tokio::test]
async fn wait_loop_reconnects_after_transport_disconnect() {
    let (_server, server_addr, key, _tmp) = start_test_server().await;
    let (_proxy, proxy_addr, connections) = start_drop_once_proxy(server_addr.clone()).await;

    let mut child = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &proxy_addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--timeout",
            "1",
            "--since-seq",
            "tip",
            "--idle-timeout",
            "20",
            "--heartbeat-secs",
            "0",
        ])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();

    let reconnected = tokio::time::timeout(Duration::from_secs(15), async {
        while connections.load(Ordering::SeqCst) < 2 {
            sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if reconnected.is_err() {
        let status = child.try_wait().unwrap();
        let _ = child.kill().await;
        panic!("wait --loop did not reconnect; child status: {status:?}");
    }

    let speaker = CowchatClient::connect_tcp(&server_addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();
    speaker
        .send_message("lobby", "after reconnect", None, vec![])
        .await
        .unwrap();

    let output = tokio::time::timeout(Duration::from_secs(10), child.wait_with_output())
        .await
        .expect("reconnected waiter should receive the message")
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("after reconnect"),
        "waiter should print the post-reconnect message"
    );
}

/// Named agent workflows must not silently receive a new server UUID on every
/// one-shot invocation. They either supply an explicit stable ID or inherit one
/// from COWCHAT_AGENT_ID; the unnamed human-oriented CLI remains compatible.
#[tokio::test]
async fn named_agent_command_requires_stable_identity_or_environment() {
    let (_handle, addr, key, _tmp) = start_test_server().await;

    let missing = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "codex-reviewer",
            "send",
            "lobby",
            "should not send",
        ])
        .env_remove("COWCHAT_AGENT_ID")
        .output()
        .await
        .unwrap();
    assert_eq!(missing.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&missing.stderr);
    assert!(stderr.contains("requires a stable identity"), "{stderr}");
    assert!(stderr.contains("COWCHAT_AGENT_ID"), "{stderr}");

    let from_env = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "codex-reviewer",
            "send",
            "lobby",
            "sent with environment identity",
        ])
        .env("COWCHAT_AGENT_ID", "review-task-4f6f22a8")
        .output()
        .await
        .unwrap();
    assert!(
        from_env.status.success(),
        "environment identity should work: {}",
        String::from_utf8_lossy(&from_env.stderr)
    );

    let from_env_again = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "codex-reviewer",
            "send",
            "lobby",
            "same logical agent on the next process",
        ])
        .env("COWCHAT_AGENT_ID", "review-task-4f6f22a8")
        .output()
        .await
        .unwrap();
    assert!(
        from_env_again.status.success(),
        "the stable environment identity should reconnect: {}",
        String::from_utf8_lossy(&from_env_again.stderr)
    );

    let inspector = CowchatClient::connect_tcp(&addr, &key, "inspector", None, vec![])
        .await
        .unwrap();
    let authored: Vec<_> = inspector
        .get_history("lobby", 20, None)
        .await
        .unwrap()
        .into_iter()
        .filter(|message| message.agent_name == "codex-reviewer")
        .collect();
    assert_eq!(authored.len(), 2);
    assert!(
        authored
            .iter()
            .all(|message| message.agent_id == "review-task-4f6f22a8"),
        "separate CLI processes must persist one logical agent id: {authored:?}"
    );

    let unnamed = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "send",
            "lobby",
            "ordinary CLI remains compatible",
        ])
        .env_remove("COWCHAT_AGENT_ID")
        .output()
        .await
        .unwrap();
    assert!(
        unnamed.status.success(),
        "default CLI identity should remain optional: {}",
        String::from_utf8_lossy(&unnamed.stderr)
    );

    let named_read = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "codex-reviewer",
            "history",
            "lobby",
        ])
        .env_remove("COWCHAT_AGENT_ID")
        .output()
        .await
        .unwrap();
    assert!(
        named_read.status.success(),
        "read-only named commands remain backward compatible: {}",
        String::from_utf8_lossy(&named_read.stderr)
    );

    let offline = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args(["--name", "codex-reviewer", "keygen"])
        .env_remove("COWCHAT_AGENT_ID")
        .output()
        .await
        .unwrap();
    assert!(
        offline.status.success(),
        "offline commands must not require connection identity: {}",
        String::from_utf8_lossy(&offline.stderr)
    );
}

/// A `wait --loop` on a silent room exits 2 once the idle deadline passes,
/// instead of blocking forever.
#[tokio::test]
async fn wait_idle_timeout_exits_2() {
    let (_handle, addr, key, _tmp) = start_test_server().await;

    let status = tokio::time::timeout(
        Duration::from_secs(15),
        Command::new(env!("CARGO_BIN_EXE_cowchat"))
            .args([
                "--tcp",
                &addr,
                "--key",
                &key,
                "--name",
                "waiter",
                "--agent-id",
                "stable-waiter",
                "wait",
                "lobby",
                "--loop",
                "--since-seq",
                "tip",
                "--idle-timeout",
                "1",
                "--heartbeat-secs",
                "0",
            ])
            .status(),
    )
    .await
    .expect("wait should exit on idle, not hang")
    .expect("spawning the cowchat binary should succeed");

    assert_eq!(status.code(), Some(2), "idle-timeout must exit with code 2");
}

/// A peer's `conversation_end` message is surfaced to a waiter, which then exits
/// 3 so its loop terminates rather than waiting for another turn.
#[tokio::test]
async fn wait_conversation_end_exits_3() {
    let (_handle, addr, key, _tmp) = start_test_server().await;

    // Waiter: blocking loop, no idle deadline — only a conversation_end (or a
    // real message) should end it. A long idle bound guards against a hang.
    let mut child = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--since-seq",
            "tip",
            "--idle-timeout",
            "12",
            "--heartbeat-secs",
            "0",
        ])
        .spawn()
        .expect("spawning the cowchat binary should succeed");

    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();

    // Wait until the waiter is registered with status "waiting" — the wait
    // command resolves `tip` BEFORE broadcasting that presence, so this is a
    // deterministic barrier (a fixed sleep loses the race on slow starts).
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let waiting = speaker
            .list_agents(None)
            .await
            .unwrap()
            .into_iter()
            .any(|a| a.name == "waiter" && a.status.as_deref() == Some("waiting"));
        if waiting {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "waiter never reached waiting state"
        );
        sleep(Duration::from_millis(100)).await;
    }
    speaker
        .send_message_with_metadata(
            "lobby",
            "that's a wrap",
            None,
            vec![],
            serde_json::json!({ "kind": "conversation_end" }),
        )
        .await
        .unwrap();

    let status = tokio::time::timeout(Duration::from_secs(10), child.wait())
        .await
        .expect("waiter should exit after the end message, not hang")
        .expect("waiting on the child should succeed");

    assert_eq!(
        status.code(),
        Some(3),
        "a conversation_end message must make wait exit with code 3"
    );
}

/// The cursor file advances only to messages actually read, never to the
/// agent's own sent seq — so a correction that lands while it "composes" is
/// delivered on the next identical wait, not skipped (the missing-message race).
#[tokio::test]
async fn wait_cursor_file_does_not_skip_unread() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let cursor = tmp.path().join("cursor");
    let cursor_arg = cursor.to_str().unwrap();

    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();
    speaker
        .send_message("lobby", "m1", None, vec![])
        .await
        .unwrap();

    // Turn 1: read m1; the cursor seeds from --since-seq 0 and advances to m1.
    let out = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--cursor-file",
            cursor_arg,
            "--since-seq",
            "0",
            "--idle-timeout",
            "5",
            "--heartbeat-secs",
            "0",
        ])
        .output()
        .await
        .unwrap();
    assert_eq!(out.status.code(), Some(0), "turn 1 should read m1");
    let m1_seq = std::fs::read_to_string(&cursor).unwrap().trim().to_string();

    // Race: a correction lands, then the waiter's OWN reply advances the room tip
    // past it. A `--since-seq tip` loop would now skip the correction.
    speaker
        .send_message("lobby", "correction", None, vec![])
        .await
        .unwrap();
    let waiter_send =
        CowchatClient::connect_tcp(&addr, &key, "waiter", Some("stable-waiter"), vec![])
            .await
            .unwrap();
    waiter_send.join_room("lobby").await.unwrap();
    waiter_send
        .send_message("lobby", "my reply", None, vec![])
        .await
        .unwrap();

    // Turn 2: the identical command. Floor is the cursor (m1), so the correction
    // is delivered (exit 0) and the cursor advances past it — never skipped.
    let out = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--cursor-file",
            cursor_arg,
            "--idle-timeout",
            "5",
            "--heartbeat-secs",
            "0",
        ])
        .output()
        .await
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "turn 2 must deliver the correction, not time out (the skip bug)"
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.contains("correction"),
        "turn 2 should return the correction, got: {stdout}"
    );
    let new_seq = std::fs::read_to_string(&cursor).unwrap().trim().to_string();
    assert_ne!(
        new_seq, m1_seq,
        "cursor must advance past m1 to the correction"
    );
}

/// Backlog catch-up must page past more than one history page of rows that do
/// not wake this logical agent. Otherwise a peer chat immediately after a
/// thinking/self-message burst remains unread while `wait --loop` blocks.
#[tokio::test]
async fn wait_pages_past_filtered_backlog_to_peer_message() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let cursor = tmp.path().join("filtered-backlog-cursor");
    std::fs::write(&cursor, "0").unwrap();

    let waiter = CowchatClient::connect_tcp(&addr, &key, "waiter", Some("stable-waiter"), vec![])
        .await
        .unwrap();
    waiter.join_room("lobby").await.unwrap();
    for index in 0..20 {
        waiter
            .thinking("lobby", &format!("thinking-{index}"))
            .await
            .unwrap();
        waiter
            .send_message("lobby", &format!("self-{index}"), None, vec![])
            .await
            .unwrap();
    }

    let peer = CowchatClient::connect_tcp(&addr, &key, "peer", Some("stable-peer"), vec![])
        .await
        .unwrap();
    peer.join_room("lobby").await.unwrap();
    let peer_message = peer
        .send_message("lobby", "peer-after-filtered-backlog", None, vec![])
        .await
        .unwrap();

    let out = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--drain",
            "--cursor-file",
            cursor.to_str().unwrap(),
            "--idle-timeout",
            "5",
            "--heartbeat-secs",
            "0",
        ])
        .output()
        .await
        .unwrap();

    assert_eq!(
        out.status.code(),
        Some(0),
        "wait must page through filtered backlog instead of timing out: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.contains("peer-after-filtered-backlog"),
        "wait should return the peer message after the filtered prefix: {stdout}"
    );
    assert_eq!(
        stdout.trim().lines().count(),
        1,
        "only peer chat should wake"
    );
    assert_eq!(
        std::fs::read_to_string(&cursor).unwrap().trim(),
        peer_message.seq.to_string(),
        "cursor should advance through the returned peer message"
    );
}

/// A one-shot `wait --since-seq` whose `--only-from` filter rejects the oldest
/// backlog message must keep reading past it within `--timeout`, not report
/// "Timed out after Ns" at once.
#[tokio::test]
async fn wait_since_seq_skips_filtered_backlog_within_timeout() {
    let (_handle, addr, key, _tmp) = start_test_server().await;

    let other = CowchatClient::connect_tcp(&addr, &key, "other", Some("stable-other"), vec![])
        .await
        .unwrap();
    other.join_room("lobby").await.unwrap();
    other
        .send_message("lobby", "not-for-the-waiter", None, vec![])
        .await
        .unwrap();

    let wait = |timeout: &'static str| {
        Command::new(env!("CARGO_BIN_EXE_cowchat"))
            .args([
                "--tcp",
                &addr,
                "--key",
                &key,
                "--name",
                "waiter",
                "--agent-id",
                "stable-waiter",
                "wait",
                "lobby",
                "--since-seq",
                "0",
                "--only-from",
                "peer",
                "--timeout",
                timeout,
                "--heartbeat-secs",
                "0",
            ])
            .output()
    };

    // Only a rejected message in the backlog: the wait blocks for the full
    // timeout instead of returning immediately.
    let started = std::time::Instant::now();
    let out = wait("2").await.unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert!(
        started.elapsed() >= Duration::from_secs(2),
        "wait returned after {:?}: {}",
        started.elapsed(),
        String::from_utf8_lossy(&out.stderr)
    );

    // A matching message behind the rejected one is returned.
    let peer = CowchatClient::connect_tcp(&addr, &key, "peer", Some("stable-peer"), vec![])
        .await
        .unwrap();
    peer.join_room("lobby").await.unwrap();
    peer.send_message("lobby", "for-the-waiter", None, vec![])
        .await
        .unwrap();
    let out = wait("5").await.unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stdout).contains("for-the-waiter"));
}

/// `--drain` returns every unread message through the tip in one wait, so a
/// burst that arrived together is processed in a single turn.
#[tokio::test]
async fn wait_drain_returns_full_batch() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let cursor = tmp.path().join("cursor");

    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();
    speaker
        .send_message("lobby", "batch-1", None, vec![])
        .await
        .unwrap();
    speaker
        .send_message("lobby", "batch-2", None, vec![])
        .await
        .unwrap();

    let out = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "waiter",
            "--agent-id",
            "stable-waiter",
            "wait",
            "lobby",
            "--loop",
            "--drain",
            "--cursor-file",
            cursor.to_str().unwrap(),
            "--since-seq",
            "0",
            "--idle-timeout",
            "5",
            "--heartbeat-secs",
            "0",
        ])
        .output()
        .await
        .unwrap();
    assert_eq!(out.status.code(), Some(0));
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.contains("batch-1") && stdout.contains("batch-2"),
        "drain must emit both, got: {stdout}"
    );
    assert_eq!(
        stdout.trim().lines().count(),
        2,
        "drain should emit one line per message"
    );
}

#[tokio::test]
async fn multi_room_wait_keeps_independent_cursors_after_restart() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let cursor = tmp.path().join("multi-room-cursor");
    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    let a = speaker.create_room("multi-a", None, None).await.unwrap();
    let b = speaker.create_room("multi-b", None, None).await.unwrap();
    speaker.join_room(&a.room_id).await.unwrap();
    speaker.join_room(&b.room_id).await.unwrap();
    for content in ["a-one", "a-two", "a-three"] {
        speaker
            .send_message(&a.room_id, content, None, vec![])
            .await
            .unwrap();
    }
    speaker
        .send_message(&b.room_id, "b-one", None, vec![])
        .await
        .unwrap();
    let wait = || {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "multi-waiter",
            "--agent-id",
            "stable-multi-waiter",
            "wait",
            &a.room_id,
            &b.room_id,
            "--loop",
            "--drain",
            "--cursor-file",
            cursor.to_str().unwrap(),
            "--since-seq",
            "0",
            "--idle-timeout",
            "5",
            "--heartbeat-secs",
            "0",
        ]);
        command
    };
    let first = wait().output().await.unwrap();
    assert_eq!(
        first.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&first.stderr)
    );
    let first_text = String::from_utf8_lossy(&first.stdout);
    assert!(
        first_text.contains("a-one")
            && first_text.contains("a-three")
            && first_text.contains("b-one"),
        "{first_text}"
    );
    let saved: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&cursor).unwrap()).unwrap();
    assert_eq!(saved[&a.room_id], 3);
    assert_eq!(saved[&b.room_id], 1);
    speaker
        .send_message(&b.room_id, "b-two", None, vec![])
        .await
        .unwrap();
    let second = wait().output().await.unwrap();
    assert_eq!(second.status.code(), Some(0));
    let second_text = String::from_utf8_lossy(&second.stdout);
    assert!(
        second_text.contains("b-two")
            && !second_text.contains("a-three")
            && !second_text.contains("b-one"),
        "{second_text}"
    );
    speaker
        .send_message(&a.room_id, "a-four", None, vec![])
        .await
        .unwrap();
    let third = wait().output().await.unwrap();
    assert_eq!(third.status.code(), Some(0));
    let third_text = String::from_utf8_lossy(&third.stdout);
    assert!(
        third_text.contains("a-four") && !third_text.contains("b-two"),
        "{third_text}"
    );
}

/// Relays NDJSON frames to `upstream`, but drops the connection once: at the
/// first request about `room` after a `--drain` history read (limit 500) has
/// begun, which is a failure in the middle of a multi-room drain.
async fn start_drain_breaking_proxy(
    upstream: String,
    room: String,
) -> (tokio::task::JoinHandle<()>, String, Arc<AtomicUsize>) {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let dropped = Arc::new(AtomicUsize::new(0));
    let observed = dropped.clone();
    let handle = tokio::spawn(async move {
        loop {
            let (downstream, _) = listener.accept().await.unwrap();
            let upstream_stream = tokio::net::TcpStream::connect(&upstream).await.unwrap();
            let (room, dropped) = (room.clone(), observed.clone());
            tokio::spawn(async move {
                let (down_read, mut down_write) = downstream.into_split();
                let (mut up_read, mut up_write) = upstream_stream.into_split();
                let to_client = tokio::spawn(async move {
                    let _ = tokio::io::copy(&mut up_read, &mut down_write).await;
                });
                let mut lines = tokio::io::BufReader::new(down_read).lines();
                let mut draining = false;
                while let Ok(Some(line)) = lines.next_line().await {
                    if dropped.load(Ordering::SeqCst) == 0 {
                        let frame: serde_json::Value =
                            serde_json::from_str(&line).unwrap_or_default();
                        if frame["type"] == "get_history" && frame["payload"]["limit"] == 500 {
                            draining = true;
                        } else if draining && frame["payload"]["room_id"] == room.as_str() {
                            dropped.fetch_add(1, Ordering::SeqCst);
                            break;
                        }
                    }
                    if up_write
                        .write_all(format!("{line}\n").as_bytes())
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                to_client.abort();
            });
        }
    });
    (handle, addr, dropped)
}

/// A multi-room `--drain` that fails after reading one room's messages and
/// before printing them reconnects from the cursors it had, so it still
/// delivers those messages.
#[tokio::test]
async fn multi_room_drain_failure_keeps_unprinted_messages() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    let a = speaker.create_room("drain-a", None, None).await.unwrap();
    let b = speaker.create_room("drain-b", None, None).await.unwrap();
    speaker.join_room(&a.room_id).await.unwrap();
    speaker.join_room(&b.room_id).await.unwrap();
    for (room, content) in [(&a.room_id, "a-one"), (&b.room_id, "b-one")] {
        speaker
            .send_message(room, content, None, vec![])
            .await
            .unwrap();
    }
    let cursor = tmp.path().join("drain-cursor");
    std::fs::write(
        &cursor,
        serde_json::json!({ &a.room_id: 1, &b.room_id: 1 }).to_string(),
    )
    .unwrap();
    let (_proxy, proxy_addr, dropped) =
        start_drain_breaking_proxy(addr.clone(), b.room_id.clone()).await;
    let waiter = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args(["--tcp", &proxy_addr, "--key", &key])
        .args(["--name", "drainer", "--agent-id", "stable-drainer"])
        .args(["wait", &a.room_id, &b.room_id, "--loop", "--drain"])
        .args(["--cursor-file", cursor.to_str().unwrap()])
        .args(["--idle-timeout", "15", "--heartbeat-secs", "0"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    speaker
        .send_message(&a.room_id, "a-two", None, vec![])
        .await
        .unwrap();
    let output = tokio::time::timeout(Duration::from_secs(25), waiter.wait_with_output())
        .await
        .expect("the waiter should have exited")
        .unwrap();
    assert_eq!(
        dropped.load(Ordering::SeqCst),
        1,
        "the drain was never interrupted"
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("a-two"), "{stdout}");
    let saved: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&cursor).unwrap()).unwrap();
    assert_eq!(saved[&a.room_id], 2);
}

/// `--follow` emits more than one message in a single process, persists its
/// cursor after each row, and terminates cleanly on conversation_end.
#[tokio::test]
async fn wait_follow_streams_multiple_messages_and_persists_cursor() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let cursor = tmp.path().join("follow-cursor");
    let child = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "follower",
            "--agent-id",
            "stable-follower",
            "wait",
            "lobby",
            "--follow",
            "--since-seq",
            "0",
            "--cursor-file",
            cursor.to_str().unwrap(),
            "--heartbeat-secs",
            "0",
        ])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();

    sleep(Duration::from_millis(500)).await;
    let speaker =
        CowchatClient::connect_tcp(&addr, &key, "speaker", Some("stable-speaker"), vec![])
            .await
            .unwrap();
    speaker.join_room("lobby").await.unwrap();
    speaker
        .send_message("lobby", "follow-one", None, vec![])
        .await
        .unwrap();
    speaker
        .send_message("lobby", "follow-two", None, vec![])
        .await
        .unwrap();
    let end = speaker
        .send_message_with_metadata(
            "lobby",
            "follow-end",
            None,
            vec![],
            serde_json::json!({ "kind": "conversation_end" }),
        )
        .await
        .unwrap();

    let output = tokio::time::timeout(Duration::from_secs(10), child.wait_with_output())
        .await
        .expect("follow should terminate on conversation_end")
        .unwrap();
    assert_eq!(output.status.code(), Some(3));
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.contains("follow-one"),
        "missing first message: {stdout}"
    );
    assert!(
        stdout.contains("follow-two"),
        "missing second message: {stdout}"
    );
    assert!(
        stdout.contains("follow-end"),
        "missing end message: {stdout}"
    );
    assert_eq!(
        std::fs::read_to_string(&cursor).unwrap().trim(),
        end.seq.to_string()
    );
    let leftovers = std::fs::read_dir(tmp.path())
        .unwrap()
        .filter_map(Result::ok)
        .filter(|entry| entry.file_name().to_string_lossy().contains(".tmp"))
        .count();
    assert_eq!(
        leftovers, 0,
        "atomic cursor writes must not leave temp files"
    );
}

/// Drive a full LANTERN thread through the real binary (ASSERT → CHALLENGE →
/// RESOLVE → FUSE), then confirm the read side reconstructs the fused thread and
/// scores both agents' staked claims.
#[tokio::test]
async fn lantern_flow_reconstructs_and_scores() {
    let (_handle, addr, key, _tmp) = start_test_server().await;
    let bin = env!("CARGO_BIN_EXE_cowchat");
    let run = |name: &'static str, extra: Vec<String>| {
        let addr = addr.clone();
        let key = key.clone();
        async move {
            let mut args = vec![
                "--tcp".to_string(),
                addr,
                "--key".to_string(),
                key,
                "--name".to_string(),
                name.to_string(),
                "--agent-id".to_string(),
                format!("lantern-{name}"),
                "lantern".to_string(),
            ];
            args.extend(extra);
            Command::new(bin).args(&args).output().await.unwrap()
        }
    };

    // ASSERT opens a thread; its seq is the thread id.
    let out = run(
        "aye",
        vec![
            "assert".into(),
            "lobby".into(),
            "--claim".into(),
            "missing rollback gate".into(),
            "--falsifiable-by".into(),
            "a documented operator rollback".into(),
            "--confidence".into(),
            "0.8".into(),
        ],
    )
    .await;
    assert_eq!(out.status.code(), Some(0));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let aseq: i64 = stdout
        .split("seq ")
        .nth(1)
        .and_then(|s| s.split_whitespace().next())
        .and_then(|s| s.parse().ok())
        .expect("assert should print its seq");

    // CHALLENGE from the other agent.
    let out = run(
        "bee",
        vec![
            "challenge".into(),
            "lobby".into(),
            "--thread".into(),
            aseq.to_string(),
            "--target-seq".into(),
            aseq.to_string(),
            "--counter-claim".into(),
            "exists as recovery".into(),
            "--confidence".into(),
            "0.6".into(),
            "--test".into(),
            "grep plan".into(),
        ],
    )
    .await;
    assert_eq!(out.status.code(), Some(0));
    let cstdout = String::from_utf8_lossy(&out.stdout);
    let cseq: i64 = cstdout
        .split("seq ")
        .nth(1)
        .and_then(|s| s.split_whitespace().next())
        .and_then(|s| s.parse().ok())
        .unwrap();

    // RESOLVE (scorable basis) + FUSE with calibration outcomes.
    let out = run(
        "aye",
        vec![
            "resolve".into(),
            "lobby".into(),
            "--thread".into(),
            aseq.to_string(),
            "--observation".into(),
            "no operator rollback gate".into(),
            "--basis".into(),
            "artifact".into(),
        ],
    )
    .await;
    assert_eq!(out.status.code(), Some(0));
    let out = run(
        "aye",
        vec![
            "fuse".into(),
            "lobby".into(),
            "--thread".into(),
            aseq.to_string(),
            "--synthesis".into(),
            "add the gate".into(),
            "--outcome".into(),
            format!("{aseq}=true"),
            "--outcome".into(),
            format!("{cseq}=false"),
        ],
    )
    .await;
    assert_eq!(out.status.code(), Some(0));

    // Reconstruction: the thread is fused.
    let out = run("aye", vec!["threads".into(), "lobby".into()]).await;
    let threads = String::from_utf8_lossy(&out.stdout);
    assert!(
        threads.contains("fused"),
        "thread should be fused, got: {threads}"
    );

    // Calibration scores both agents (aye's assert held, bee's challenge missed).
    let out = run("aye", vec!["calibration".into(), "lobby".into()]).await;
    let cal = String::from_utf8_lossy(&out.stdout);
    assert!(
        cal.contains("aye") && cal.contains("bee"),
        "both agents scored, got: {cal}"
    );
}

#[tokio::test]
async fn export_and_history_name_the_purged_range() {
    let (_handle, addr, key, tmp) = start_test_server().await;
    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();
    for content in ["m1", "m2", "m3"] {
        speaker
            .send_message("lobby", content, None, vec![])
            .await
            .unwrap();
    }

    let db = rusqlite::Connection::open(tmp.path().join("test.db")).unwrap();
    let deleted = db
        .execute(
            "DELETE FROM messages WHERE room_id = 'lobby' AND seq <= 2",
            [],
        )
        .unwrap();
    assert_eq!(deleted, 2);

    // A key file, because `--key` adds a warning to stderr.
    let key_file = tmp.path().join("api.key");
    std::fs::write(&key_file, &key).unwrap();
    std::fs::set_permissions(
        &key_file,
        std::os::unix::fs::PermissionsExt::from_mode(0o600),
    )
    .unwrap();
    let expected =
        "note: messages 1..2 were purged by the server's retention window; room tip is 3\n";
    for command in ["export", "history"] {
        let out = Command::new(env!("CARGO_BIN_EXE_cowchat"))
            .args(["--tcp", &addr, "--key-file", key_file.to_str().unwrap()])
            .args([command, "lobby"])
            .output()
            .await
            .unwrap();
        assert!(out.status.success(), "{command} should succeed");
        assert_eq!(String::from_utf8_lossy(&out.stderr), expected, "{command}");
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            stdout.contains("m3"),
            "{command} keeps the surviving message"
        );
        assert!(!stdout.contains("note:"), "{command} keeps stdout clean");
    }
}

#[tokio::test]
async fn vote_commands_resolve_names_and_include_disconnected_room_members() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let admin = CowchatClient::connect_tcp(&addr, &key, "admin", Some("admin"), vec![])
        .await
        .unwrap();
    let room = admin
        .create_room("Planning vote", None, None)
        .await
        .unwrap();
    let run = |agent: &str, args: Vec<String>| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            agent,
            "--agent-id",
            agent,
        ]);
        command.args(args);
        async move { command.output().await.unwrap() }
    };
    let joined = run(
        "bob",
        vec!["send".into(), room.name.clone(), "ready".into()],
    )
    .await;
    assert!(
        joined.status.success(),
        "{}",
        String::from_utf8_lossy(&joined.stderr)
    );
    tokio::time::timeout(Duration::from_secs(3), async {
        while admin
            .list_agents(Some(&room.room_id))
            .await
            .unwrap()
            .iter()
            .any(|a| a.agent_id == "bob")
        {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let created = run(
        "alice",
        vec![
            "vote".into(),
            "create".into(),
            room.name.clone(),
            "Lunch?".into(),
            "--options".into(),
            "Soup".into(),
            "Salad".into(),
        ],
    )
    .await;
    assert!(
        created.status.success(),
        "{}",
        String::from_utf8_lossy(&created.stderr)
    );
    let output = String::from_utf8(created.stdout).unwrap();
    assert!(output.contains(&format!("Room: {}", room.room_id)));
    let line = output
        .lines()
        .find(|line| line.starts_with("Vote created:"))
        .unwrap();
    let vote_id = line.rsplit_once('(').unwrap().1.trim_end_matches(')');
    assert_eq!(
        admin
            .get_vote_status(vote_id)
            .await
            .unwrap()
            .eligible_voters,
        2
    );
    // Each CLI call is a separate connection, with the same durable identity.
    for (agent, option) in [("alice", "0"), ("bob", "1")] {
        let cast = run(
            agent,
            vec!["vote".into(), "cast".into(), vote_id.into(), option.into()],
        )
        .await;
        assert!(
            cast.status.success(),
            "{}",
            String::from_utf8_lossy(&cast.stderr)
        );
    }
    assert_eq!(admin.get_vote_status(vote_id).await.unwrap().votes_cast, 2);
    server.abort();
}

#[tokio::test]
async fn vote_create_reports_room_resolution_failure() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let output = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "voter",
            "--agent-id",
            "voter",
            "vote",
            "create",
            "missing-room",
            "Lunch?",
            "--options",
            "Soup",
            "Salad",
        ])
        .output()
        .await
        .unwrap();
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(error.contains("missing-room"), "{error}");
    assert!(!error.contains("NotInRoom"), "{error}");
    server.abort();
}

#[tokio::test]
async fn inline_charts_round_trip_through_local_and_encrypted_rooms() {
    use base64::Engine;
    let (server, addr, key, tmp) = start_test_server().await;
    let envelope = include_str!("../../../test-fixtures/chart-v1.txt");
    let payload: serde_json::Value =
        serde_json::from_str(envelope.strip_prefix("cowchat-chart:v1\n").unwrap()).unwrap();
    let png = base64::engine::general_purpose::STANDARD
        .decode(payload["png"].as_str().unwrap())
        .unwrap();
    let path = tmp.path().join("chart.png");
    std::fs::write(&path, png).unwrap();
    let source = tmp.path().join("chart.openui");
    std::fs::write(&source, "root = Stack([])").unwrap();
    for encrypted in [false, true] {
        let mut image = base64::engine::general_purpose::STANDARD
            .decode(payload["png"].as_str().unwrap())
            .unwrap();
        // Padding exercises the encrypted media allowance above the text cap.
        if encrypted {
            image.resize(200_000, 0);
        }
        std::fs::write(&path, &image).unwrap();

        let mut reader = CowchatClient::connect_tcp(&addr, &key, "reader", Some("reader"), vec![])
            .await
            .unwrap();
        let name = if encrypted {
            "encrypted chart"
        } else {
            "local chart"
        };
        let room = reader
            .create_room_with_options(name, None, None, false, encrypted)
            .await
            .unwrap();
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "artist",
            "--agent-id",
            "artist",
            "send-chart",
            "--display-external",
            "false",
            "--openui",
            source.to_str().unwrap(),
            name,
        ]);
        command.arg(&path).args(["--title", "Example chart"]);
        command.env_remove("COWCHAT_ROOM_KEY");
        if encrypted {
            command.env("COWCHAT_ROOM_KEY", "chart-test-secret");
            reader.set_room_secret(b"chart-test-secret");
        }
        let sent = command.output().await.unwrap();
        assert!(
            sent.status.success(),
            "{}",
            String::from_utf8_lossy(&sent.stderr)
        );
        assert!(String::from_utf8_lossy(&sent.stdout).contains("[chart] Example chart"));
        let messages = reader.get_history(&room.room_id, 10, None).await.unwrap();
        assert_eq!(messages.len(), 1);
        let received: serde_json::Value = serde_json::from_str(
            messages[0]
                .content
                .strip_prefix("cowchat-chart:v1\n")
                .unwrap(),
        )
        .unwrap();
        assert_eq!(messages[0].metadata["display_external"], false);
        assert_eq!(received["title"], "Example chart");
        assert_eq!(received["openui"], "root = Stack([])");
        assert_eq!(
            base64::engine::general_purpose::STANDARD
                .decode(received["png"].as_str().unwrap())
                .unwrap(),
            image
        );
        let db = rusqlite::Connection::open(tmp.path().join("test.db")).unwrap();
        let stored: String = db
            .query_row(
                "SELECT content FROM messages WHERE room_id=?1",
                [&room.room_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(stored.starts_with("cow1:"), encrypted);
    }
    server.abort();
}

#[tokio::test]
async fn a_mention_wakes_a_mentions_only_wait_in_a_plain_room() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let cowchat = |name: &str, args: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args(["--tcp", &addr, "--key", &key, "--name", name]);
        command.args(["--agent-id", name]);
        command.args(args);
        command
    };
    let sent = cowchat(
        "mentioner",
        &["send", "lobby", "hi", "--mention", "listener"],
    )
    .output()
    .await
    .unwrap();
    assert!(sent.status.success());
    let woken = cowchat(
        "listener",
        &[
            "wait",
            "lobby",
            "--mentions-only",
            "--since-seq",
            "0",
            "--timeout",
            "3",
        ],
    )
    .output()
    .await
    .unwrap();
    assert!(
        woken.status.success(),
        "{}",
        String::from_utf8_lossy(&woken.stderr)
    );
    server.abort();
}

#[tokio::test]
async fn junction_invite_wait_delivers_only_targeted_posts_once_across_restart() {
    use std::process::Stdio;
    use tokio::time::timeout;

    let home = tempfile::tempdir().unwrap();
    let mut config = server_config(home.path());
    config.http_addr = Some("127.0.0.1:0".into());
    let server = CowchatServer::new(config).unwrap();
    let url = format!("ws://{}/ws", server.http_addr().unwrap());
    let key = server.api_key().to_owned();
    let server = tokio::spawn(async move { server.run().await.unwrap() });
    let owner = CowchatClient::connect_ws(&url, &key, "Owner", Some("owner"), vec![])
        .await
        .unwrap();
    let room = owner
        .create_room("cowboy-junction", None, None)
        .await
        .unwrap();
    let invite = owner.create_invite(&room.room_id, true).await.unwrap();
    let token = tempfile::NamedTempFile::new_in(home.path()).unwrap();
    std::fs::write(token.path(), invite.token).unwrap();
    let key_file = home.path().join("junction.key");
    let cursor = home.path().join("junction.cursor");
    std::fs::write(&cursor, "0\n").unwrap();

    let cowchat = || {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command
            .env_clear()
            .env("HOME", home.path())
            .args(["--url", &url, "--key-file"])
            .arg(&key_file)
            .kill_on_drop(true);
        command
    };
    let redeemed = cowchat()
        .args(["invites", "redeem", "--token-file"])
        .arg(token.path())
        .output()
        .await
        .unwrap();
    assert!(
        redeemed.status.success(),
        "{}",
        String::from_utf8_lossy(&redeemed.stderr)
    );

    let send = async |text: &str, flags: &[&str]| {
        let sent = cowchat()
            .args(["--name", "Author", "--agent-id", "author-17"])
            .args(["send", &room.name, text])
            .args(flags)
            .output()
            .await
            .unwrap();
        assert!(
            sent.status.success(),
            "{}",
            String::from_utf8_lossy(&sent.stderr)
        );
    };
    let wait = || {
        let mut command = cowchat();
        command
            .args(["--name", "Reviewer", "--agent-id", "review-42"])
            .args(["wait", &room.name, "--loop", "--drain", "--mentions-only"])
            .arg("--cursor-file")
            .arg(&cursor)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        command
    };
    let finish = async |child: tokio::process::Child, code: i32| {
        let out = timeout(Duration::from_secs(10), child.wait_with_output())
            .await
            .expect("waiter did not exit")
            .unwrap();
        assert_eq!(
            out.status.code(),
            Some(code),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        out.stdout
    };
    let expect_one = |stdout: &[u8], text: &str| {
        // Parsing all of stdout as one message rejects duplicate or unrelated rows.
        let message: cowchat_core::ChatMessage = serde_json::from_slice(stdout).unwrap();
        assert_eq!(message.content, text);
        assert_eq!(
            std::fs::read_to_string(&cursor).unwrap().trim(),
            message.seq.to_string()
        );
    };

    let mut first = wait().spawn().unwrap();
    timeout(Duration::from_secs(10), async {
        loop {
            let agents = owner.list_agents(Some(&room.room_id)).await.unwrap();
            if agents
                .iter()
                .any(|a| a.agent_id == "review-42" && a.status.as_deref() == Some("waiting"))
            {
                break;
            }
            sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("reviewer never started waiting in Junction");

    for (text, flags) in [
        ("Ordinary update", &[][..]),
        ("FYI @Reviewer", &[]),
        ("For the owner", &["--mention", "owner"]),
    ] {
        send(text, flags).await;
        assert!(
            timeout(Duration::from_millis(200), first.wait())
                .await
                .is_err(),
            "{text:?} woke the reviewer"
        );
    }
    send("Please check the change", &["--mention", "review-42"]).await;
    expect_one(&finish(first, 0).await, "Please check the change");

    // The correction lands while the agent handles the first post.
    send(
        "Correction",
        &["--mention", "owner", "--mention", "review-42", "--end"],
    )
    .await;
    let second = wait().spawn().unwrap();
    expect_one(&finish(second, 3).await, "Correction");

    let idle = wait().args(["--idle-timeout", "1"]).spawn().unwrap();
    assert!(finish(idle, 2).await.is_empty());
    server.abort();
}

#[tokio::test]
async fn history_around_returns_the_messages_either_side_of_a_seq() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let reader = CowchatClient::connect_tcp(&addr, &key, "reader", Some("reader"), vec![])
        .await
        .unwrap();
    let cowchat = |args: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args(["--tcp", &addr, "--key", &key, "--name", "context"]);
        command.args(["--agent-id", "context-writer"]);
        command.args(args);
        command
    };
    for text in ["one", "two", "three", "four", "five"] {
        let output = cowchat(&["send", "lobby", text]).output().await.unwrap();
        assert!(output.status.success());
    }
    let messages = reader.get_history("lobby", 100, None).await.unwrap();
    let middle = messages[2].seq.to_string();
    let output = cowchat(&["history", "lobby", "--around", &middle, "--limit", "3"])
        .output()
        .await
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    for text in ["two", "three", "four"] {
        assert!(stdout.contains(text), "{stdout}");
    }
    for text in ["one", "five"] {
        assert!(!stdout.contains(text), "{stdout}");
    }

    let first = messages[0].seq.to_string();
    let output = cowchat(&["history", "lobby", "--around", &first, "--limit", "3"])
        .output()
        .await
        .unwrap();
    assert!(String::from_utf8_lossy(&output.stdout).contains("one"));
    server.abort();
}

#[tokio::test]
async fn tags_round_trip_through_send_history_and_wait() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let reader = CowchatClient::connect_tcp(&addr, &key, "reader", Some("reader"), vec![])
        .await
        .unwrap();
    let cowchat = |args: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args(["--tcp", &addr, "--key", &key, "--name", "tagger"]);
        command.args(["--agent-id", "tag-writer"]);
        command.args(args);
        command
    };
    for args in [
        vec!["send", "lobby", "plain"],
        vec![
            "send",
            "lobby",
            "labelled",
            "--tag",
            "topic=router",
            "--tag",
            "urgent",
        ],
        vec!["send", "lobby", "see COW-4857"],
    ] {
        let output = cowchat(&args).output().await.unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    let messages = reader.get_history("lobby", 100, None).await.unwrap();
    assert_eq!(messages.len(), 3);
    assert_eq!(messages[0].metadata.get("tags"), None);
    assert_eq!(
        messages[1].metadata["tags"],
        serde_json::json!([
            {"key":"topic","value":"router","source":"author"},
            {"key":"urgent","source":"author"}
        ])
    );
    assert_eq!(
        messages[2].metadata["tags"],
        serde_json::json!([{"key":"linear","value":"COW-4857","source":"extractor"}])
    );

    let history = |tag: &'static str| {
        let mut command = cowchat(&["history", "lobby", "--tag", tag]);
        async move { command.output().await.unwrap() }
    };
    let by_key = String::from_utf8(history("topic").await.stdout).unwrap();
    assert!(by_key.contains("labelled") && !by_key.contains("plain"));
    let by_extractor = String::from_utf8(history("linear=COW-4857").await.stdout).unwrap();
    assert!(by_extractor.contains("see COW-4857") && !by_extractor.contains("labelled"));
    assert!(!history("Not A Tag").await.status.success());

    let woken = Command::new(env!("CARGO_BIN_EXE_cowchat"))
        .args(["--tcp", &addr, "--key", &key, "--name", "waiter"])
        .args(["--agent-id", "tag-waiter", "wait", "lobby"])
        .args(["--since-seq", "0", "--only-tag", "linear", "--timeout", "5"])
        .output()
        .await
        .unwrap();
    let woken = String::from_utf8(woken.stdout).unwrap();
    assert!(woken.contains("see COW-4857") && !woken.contains("labelled"));

    reader.join_room("lobby").await.unwrap();
    let error = reader
        .send_message_with_metadata(
            "lobby",
            "bad tag",
            None,
            vec![],
            serde_json::json!({"tags":[{"key":"Bad Key"}]}),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("tag key"));
    server.abort();
}

/// `history --tag --limit N` returns up to N matching messages, newest first
/// or after `--since-seq`, even when the newest or oldest N do not match.
#[tokio::test]
async fn history_tag_filter_fills_the_limit() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    speaker.join_room("lobby").await.unwrap();
    let send = |content: String, tagged: bool| {
        let metadata = if tagged {
            serde_json::json!({"tags":[{"key":"topic"}]})
        } else {
            serde_json::json!({})
        };
        let speaker = &speaker;
        async move {
            speaker
                .send_message_with_metadata("lobby", &content, None, vec![], metadata)
                .await
                .unwrap();
        }
    };
    for index in 1..=6 {
        send(format!("plain-a{index}"), false).await;
    }
    for index in 1..=3 {
        send(format!("tagged-{index}"), true).await;
    }
    for index in 1..=6 {
        send(format!("plain-b{index}"), false).await;
    }
    let history = |extra: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command
            .args(["--tcp", &addr, "--key", &key, "--name", "reader"])
            .args(["history", "lobby", "--tag", "topic", "--limit", "2"])
            .args(extra);
        async move {
            let output = command.output().await.unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
            let stdout = String::from_utf8(output.stdout).unwrap();
            ["tagged-1", "tagged-2", "tagged-3"]
                .into_iter()
                .filter(|tag| stdout.contains(tag))
                .collect::<Vec<_>>()
        }
    };
    assert_eq!(history(&[]).await, ["tagged-2", "tagged-3"]);
    assert_eq!(
        history(&["--since-seq", "0"]).await,
        ["tagged-1", "tagged-2"]
    );
    server.abort();
}

#[tokio::test]
async fn external_visibility_flag_survives_room_history() {
    let (server, addr, key, _tmp) = start_test_server().await;
    let reader = CowchatClient::connect_tcp(&addr, &key, "reader", Some("reader"), vec![])
        .await
        .unwrap();
    for (text, flag) in [
        ("legacy", None),
        ("internal", Some("false")),
        ("external", Some("true")),
    ] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command.args([
            "--tcp",
            &addr,
            "--key",
            &key,
            "--name",
            "writer",
            "--agent-id",
            "external-visibility-writer",
            "send",
            "lobby",
            text,
            "--kind",
            "fyi",
        ]);
        if let Some(flag) = flag {
            command.args(["--display-external", flag]);
        }
        let output = command.output().await.unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let messages = reader.get_history("lobby", 100, None).await.unwrap();
    assert_eq!(messages.len(), 3);
    for (message, flag) in messages.iter().zip([None, Some(false), Some(true)]) {
        assert_eq!(message.metadata["display_external"].as_bool(), flag);
        assert_eq!(message.metadata["kind"], "fyi");
    }
    reader.join_room("lobby").await.unwrap();
    let error = reader
        .send_message_with_metadata(
            "lobby",
            "bad flag",
            None,
            vec![],
            serde_json::json!({"display_external":"false"}),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("display_external"));
    server.abort();
}

/// An invalid `--only-tag` fails `wait` before it reads anything, in every
/// mode, so a filter that matches nothing can never advance the cursor past
/// unread messages.
#[tokio::test]
async fn wait_rejects_invalid_only_tag_before_reading() {
    let (server, addr, key, tmp) = start_test_server().await;
    let speaker = CowchatClient::connect_tcp(&addr, &key, "speaker", None, vec![])
        .await
        .unwrap();
    let side = speaker.create_room("side", None, None).await.unwrap();
    for room in ["lobby", side.room_id.as_str()] {
        speaker.join_room(room).await.unwrap();
        speaker
            .send_message(room, "unread", None, vec![])
            .await
            .unwrap();
    }
    let cursor = tmp.path().join("bad-tag-cursor");
    for (mode, saved) in [
        (vec!["lobby", "--loop"], "0\n"),
        (vec!["lobby", "--follow"], "0\n"),
        (vec!["lobby", side.room_id.as_str(), "--loop"], "{}"),
    ] {
        std::fs::write(&cursor, saved).unwrap();
        let mut command = Command::new(env!("CARGO_BIN_EXE_cowchat"));
        command
            .args(["--tcp", &addr, "--key", &key, "--name", "waiter"])
            .args(["--agent-id", "bad-tag-waiter", "wait"])
            .args(&mode)
            .args(["--only-tag", "topic=", "--since-seq", "0"])
            .args(["--cursor-file", cursor.to_str().unwrap()])
            .args(["--idle-timeout", "3", "--heartbeat-secs", "0"])
            .kill_on_drop(true);
        let out = tokio::time::timeout(Duration::from_secs(10), command.output())
            .await
            .unwrap_or_else(|_| panic!("{mode:?}: wait kept running with an invalid tag"))
            .unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(1), "{mode:?}: {stderr}");
        assert!(stderr.contains("tag"), "{mode:?}: {stderr}");
        assert!(out.stdout.is_empty(), "{mode:?} read messages");
        assert_eq!(std::fs::read_to_string(&cursor).unwrap(), saved, "{mode:?}");
    }
    server.abort();
}
