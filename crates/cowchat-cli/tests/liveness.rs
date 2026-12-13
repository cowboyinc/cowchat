//! End-to-end CLI tests against Core's server: `wait` cursors and drains across
//! rooms, purged ranges, inline charts, mentions, `history --around` and tags.

mod support;

use cowchat_client::CowchatClient;
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};
use std::time::Duration;
use support::{CowchatServer, ServerConfig};
use tokio::process::Command;

/// Start a test server on a random TCP port; return (server, tcp_addr, api_key, tmp).
async fn start_test_server() -> (CowchatServer, String, String, tempfile::TempDir) {
    let tmp_dir = tempfile::TempDir::new().unwrap();

    let config = ServerConfig {
        socket_path: tmp_dir.path().join("test.sock"),
        tcp_addr: Some("127.0.0.1:0".into()),
        http_addr: None,
        db_path: tmp_dir.path().join("test.db"),
        auth_key_path: tmp_dir.path().join("auth.key"),
        no_auth: false,
        allow_keyless_local: false,
        allow_private_webhooks: false,
        http_signup_enabled: false,
        http_admin_secret: None,
        http_allowed_origins: vec![],
        max_rooms: None,
    };
    let server = CowchatServer::start(config).await;
    let tcp_addr = server.tcp_addr().unwrap().to_owned();
    let api_key = server.api_key().to_string();
    (server, tcp_addr, api_key, tmp_dir)
}

/// A one-shot `wait --since-seq` whose `--only-from` filter rejects the oldest
/// backlog message must keep reading past it within `--timeout`, not report
/// "Timed out after Ns" at once.
#[tokio::test]
async fn wait_since_seq_skips_filtered_backlog_within_timeout() {
    let (_server, addr, key, _tmp) = start_test_server().await;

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

#[tokio::test]
async fn multi_room_wait_keeps_independent_cursors_after_restart() {
    let (_server, addr, key, tmp) = start_test_server().await;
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
    let (_server, addr, key, tmp) = start_test_server().await;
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

#[tokio::test]
async fn export_and_history_name_the_purged_range() {
    let (_server, addr, key, tmp) = start_test_server().await;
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
    drop(server);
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
    drop(server);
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
    drop(server);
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
    drop(server);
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
    drop(server);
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
    drop(server);
}
