use super::*;

fn update(id: i64, chat: i64, bot: bool, text: &str) -> Value {
    json!({"update_id":id,"message":{"chat":{"id":chat},"from":{"id":42,"is_bot":bot},"text":text}})
}

fn fixture_bridge(path: PathBuf, room: &str) -> RoomBridge {
    RoomBridge {
        room: room.into(),
        secret: b"secret".to_vec(),
        state_file: path,
        mentions: vec!["actor".into()],
        skip_room_seq: None,
    }
}

#[test]
fn inbound_allowlist_encrypts_sender_and_message_and_preserves_mentions() {
    let bridge = fixture_bridge(PathBuf::new(), "room");
    let accepted = bridge.prepare(
        inbound(
            &update(10, -99, false, "private text"),
            -99,
            "bridge",
            "123",
        )
        .unwrap()
        .unwrap(),
        Some(json!(11)),
    );
    assert_eq!(
        accepted.message.message_id.as_deref(),
        Some("telegram:bridge:123:10")
    );
    assert_eq!(accepted.message.mentions, vec!["actor"]);
    assert_eq!(
        cowchat_core::crypto::decrypt(b"secret", "room", &accepted.message.content).unwrap(),
        "Telegram user 42: private text"
    );
    assert!(!serde_json::to_string(&accepted)
        .unwrap()
        .contains("private text"));
    for rejected in [
        update(11, -100, false, "other chat"),
        update(12, -99, true, "bot echo"),
        json!({"update_id":13,"edited_message":{"text":"edited"}}),
    ] {
        assert!(inbound(&rejected, -99, "bridge", "123").unwrap().is_none());
    }
    assert!(inbound(
        &update(i64::MAX, -99, false, "overflow"),
        -99,
        "bridge",
        "123"
    )
    .is_err());
}

#[test]
fn chunks_preserve_unicode_without_exceeding_telegram_limit() {
    let text = "🐎<&>".repeat(3000);
    let split = chunks(&text);
    assert_eq!(split.concat(), text);
    assert!(split.iter().all(|part| part.encode_utf16().count() <= 4000));
}

#[test]
fn state_lock_excludes_second_bridge_and_atomic_save_contains_no_plaintext() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("cursor.tmp");
    let lock_path = sidecar(&path, ".lock");
    let lock = private_file(&lock_path).unwrap();
    lock.try_lock().unwrap();
    let second = private_file(&lock_path).unwrap();
    assert!(second.try_lock().is_err());
    let state = State {
        binding: "mapping".into(),
        external_cursor: None,
        reported_block: None,
        room_seq: 0,
        pending: Some(
            fixture_bridge(path.clone(), "room").prepare(
                inbound(&update(1, 7, false, "secret text"), 7, "bridge", "123")
                    .unwrap()
                    .unwrap(),
                Some(json!(2)),
            ),
        ),
    };
    save(&path, &state).unwrap();
    let bytes = std::fs::read(&path).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("secret text"));
    let restored: State = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(
        restored.pending.unwrap().message.content,
        state.pending.unwrap().message.content
    );
    drop(lock);
    second.try_lock().unwrap();
}
