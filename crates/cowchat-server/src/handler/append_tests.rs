use super::*;
use dashmap::DashMap;

#[tokio::test]
async fn append_handler_retry_has_original_response_without_broadcast_mentions_turn_or_quota_effects(
) {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let broker = Arc::new(Broker::new(
        Arc::new(DashMap::new()),
        Arc::new(DashMap::new()),
    ));
    let (sender, mut received) = tokio::sync::mpsc::channel(32);
    broker.agents.insert(
        "peer".into(),
        crate::connection::AgentConnection::new(
            serde_json::from_value(serde_json::json!({"agent_id":"peer", "name":"Peer"})).unwrap(),
            "session".into(),
            sender,
            tokio::spawn(async {}),
            tokio::spawn(async {}),
            Arc::new(tokio::sync::Notify::new()),
            "key".into(),
        ),
    );
    broker.join_room("sender", "lobby", || true).unwrap();
    broker.join_room("peer", "lobby", || true).unwrap();
    let limiter = Arc::new(RateLimiter::new(None));
    let webhooks = Arc::new(crate::webhooks::WebhookManager::new(store.clone(), true));
    let payload = serde_json::json!({"room_id":"lobby", "message_id":"stable", "content":"hello", "mentions":["peer"]});
    let first = handle_send_message(
        Some("1"),
        payload.clone(),
        "sender",
        "Sender",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(first.frame_type, FrameType::Ok);
    assert_eq!(first.payload["message_id"], "stable");
    let mut first_events = Vec::new();
    while let Ok(event) = received.try_recv() {
        first_events.push(event.frame_type);
    }
    assert!(first_events.contains(&FrameType::MessageReceived));
    assert!(first_events.contains(&FrameType::Mention));
    // Set the turn back to sender so an accidental retry advance is observable.
    broker.advance_turn_from("lobby", "peer");
    let retry = handle_send_message(
        Some("2"),
        payload.clone(),
        "sender",
        "Renamed sender",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(retry.payload, first.payload);
    assert!(received.try_recv().is_err());
    assert_eq!(broker.turn_holder("lobby").as_deref(), Some("sender"));
    let mut two_messages = TierLimits::for_tier("free");
    two_messages.max_messages_per_minute = 2;
    assert!(limiter.check_message_rate("key", &two_messages));
    let limits = TierLimits::for_tier("free");
    for _ in 1..limits.max_messages_per_minute {
        limiter.increment_message("key");
    }
    assert!(!limiter.check_message_rate("key", &limits));
    let full_retry = handle_send_message(
        Some("3"),
        payload.clone(),
        "sender",
        "Sender",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(full_retry.payload, first.payload);
    let mut conflict = payload.clone();
    conflict["content"] = serde_json::json!("changed");
    let response = handle_send_message(
        Some("4"),
        conflict,
        "sender",
        "Sender",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(response.payload["code"], "message_conflict");
    let other_sender = handle_send_message(
        Some("5"),
        payload.clone(),
        "peer",
        "Peer",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(other_sender.payload["code"], "message_conflict");
    let unjoined = handle_send_message(
        Some("6"),
        payload.clone(),
        "outsider",
        "Outside",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(unjoined.payload["code"], "not_in_room");
    assert_eq!(store.room_tip("lobby").unwrap(), 1);
    assert!(received.try_recv().is_err());
    // Legacy omitted-ID requests still mint a new ID on each distinct send.
    let mut legacy = payload;
    legacy.as_object_mut().unwrap().remove("message_id");
    let a = handle_send_message(
        None,
        legacy.clone(),
        "sender",
        "Sender",
        &broker,
        &store,
        "",
        &limiter,
        true,
        &webhooks,
        true,
    )
    .await;
    let b = handle_send_message(
        None, legacy, "sender", "Sender", &broker, &store, "", &limiter, true, &webhooks, true,
    )
    .await;
    assert_ne!(a.payload["message_id"], b.payload["message_id"]);
    assert_eq!(store.room_tip("lobby").unwrap(), 3);
}

/// Mention IDs of 40 bytes each, `count` of them.
fn long_mentions(count: usize) -> Vec<String> {
    (0..count).map(|index| format!("{index:040}")).collect()
}

/// Metadata in a room that is not an account room whose stored form, with
/// `mentions`, is `bytes` long.
fn stored_metadata_of(bytes: usize, mentions: &[String]) -> serde_json::Value {
    let mut stored = serde_json::json!({"note": ""});
    if !mentions.is_empty() {
        stored["mentions"] = serde_json::json!(mentions);
    }
    let empty = serde_json::to_vec(&stored).unwrap().len();
    serde_json::json!({"note": "x".repeat(bytes - empty)})
}

/// The 16 KiB metadata limit measures the metadata as stored. Mentions are
/// stored in it, so they count, and only when there are any.
#[tokio::test]
async fn mentions_count_toward_the_metadata_limit() {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let broker = Arc::new(Broker::new(
        Arc::new(DashMap::new()),
        Arc::new(DashMap::new()),
    ));
    broker.join_room("sender", "lobby", || true).unwrap();
    let limiter = Arc::new(RateLimiter::new(None));
    let webhooks = Arc::new(crate::webhooks::WebhookManager::new(store.clone(), true));
    let send = |metadata: serde_json::Value, mentions: &[String]| {
        handle_send_message(
            None,
            serde_json::json!({"room_id":"lobby","content":"hello","metadata":metadata,"mentions":mentions}),
            "sender",
            "Sender",
            &broker,
            &store,
            "key",
            &limiter,
            false,
            &webhooks,
            true,
        )
    };
    let mentions = long_mentions(200);
    let limit = 16 * 1024;

    let exact = send(stored_metadata_of(limit, &[]), &[]).await;
    assert_eq!(exact.frame_type, FrameType::Ok, "{:?}", exact.payload);
    let exact = send(stored_metadata_of(limit, &mentions), &mentions).await;
    assert_eq!(exact.frame_type, FrameType::Ok, "{:?}", exact.payload);
    assert_eq!(
        exact.payload["metadata"]["mentions"],
        serde_json::json!(mentions)
    );

    let over = send(stored_metadata_of(limit + 1, &mentions), &mentions).await;
    assert_eq!(over.frame_type, FrameType::Error);
    assert_eq!(over.payload["code"], "invalid_payload", "{}", over.payload);
    let over = send(stored_metadata_of(limit + 1, &[]), &[]).await;
    assert_eq!(over.payload["code"], "invalid_payload", "{}", over.payload);
    assert_eq!(store.room_tip("lobby").unwrap(), 2);
}

/// A row stored before mentions counted toward the metadata limit can be too
/// large for a frame. Bounded history still pages past it, leaving out the
/// mentions that made it too large.
#[tokio::test]
async fn bounded_history_leaves_out_the_mentions_of_a_row_too_large_for_a_frame() {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let mentions = long_mentions(30_000);
    for (message_id, mentions) in [("oversized", mentions.as_slice()), ("after", &[])] {
        let mut metadata = serde_json::json!({"note": "kept"});
        if !mentions.is_empty() {
            metadata["mentions"] = serde_json::json!(mentions);
        }
        store
            .append_message(&crate::store::MessageAppend {
                message_id,
                room_id: "lobby",
                agent_id: "sender",
                agent_name: "Sender",
                content: "hello",
                reply_to: None,
                metadata: &metadata,
                mentions,
                sender_account_id: None,
            })
            .unwrap();
    }

    let reply = handle_get_history(
        Some("history"),
        serde_json::json!({"room_id":"lobby","limit":10,"bounded_pages":true}),
        &store,
        "key",
        false,
    )
    .await;
    assert_eq!(
        reply.frame_type,
        FrameType::HistoryResult,
        "{}",
        reply.payload
    );
    assert!(reply.to_line().unwrap().len() < crate::server::MAX_FRAME_BYTES);
    let messages = reply.payload["messages"].as_array().unwrap();
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["message_id"], "oversized");
    assert!(messages[0]["metadata"].get("mentions").is_none());
    assert_eq!(messages[0]["metadata"]["note"], "kept");
    assert_eq!(messages[1]["message_id"], "after");
    assert_eq!(reply.payload["has_more"], false);
}

/// A message committed before its mentions counted toward the metadata limit
/// still gets its receipt when the sender retries it.
#[tokio::test]
async fn a_retry_of_a_message_committed_before_the_limit_gets_its_receipt() {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let broker = Arc::new(Broker::new(
        Arc::new(DashMap::new()),
        Arc::new(DashMap::new()),
    ));
    broker.join_room("sender", "lobby", || true).unwrap();
    let limiter = Arc::new(RateLimiter::new(None));
    let webhooks = Arc::new(crate::webhooks::WebhookManager::new(store.clone(), true));
    // About 21 KiB of mentions, stored as the send path stored them then.
    let mentions = long_mentions(500);
    let committed = store
        .append_message(&crate::store::MessageAppend {
            message_id: "before-the-limit",
            room_id: "lobby",
            agent_id: "sender",
            agent_name: "Sender",
            content: "hello",
            reply_to: None,
            metadata: &serde_json::json!({"mentions": mentions}),
            mentions: &mentions,
            sender_account_id: None,
        })
        .unwrap()
        .message;

    let retry = handle_send_message(
        Some("retry"),
        serde_json::json!({"room_id":"lobby","message_id":"before-the-limit","content":"hello","mentions":mentions}),
        "sender",
        "Sender",
        &broker,
        &store,
        "key",
        &limiter,
        false,
        &webhooks,
        true,
    )
    .await;
    assert_eq!(retry.frame_type, FrameType::Ok, "{}", retry.payload);
    assert_eq!(retry.payload["seq"], committed.seq);
    assert_eq!(store.room_tip("lobby").unwrap(), 1);
}

/// A row whose mentions make it large still keeps them when the reply with
/// it alone fits in a frame.
#[tokio::test]
async fn bounded_history_keeps_mentions_that_fit_in_a_reply() {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let mentions = long_mentions(24_300);
    store
        .append_message(&crate::store::MessageAppend {
            message_id: "large",
            room_id: "lobby",
            agent_id: "sender",
            agent_name: "Sender",
            content: "hello",
            reply_to: None,
            metadata: &serde_json::json!({"mentions": mentions}),
            mentions: &mentions,
            sender_account_id: None,
        })
        .unwrap();
    let stored = store
        .get_history_filtered("lobby", 10, None, None, None)
        .unwrap();
    let body = serde_json::to_vec(&stored[0]).unwrap().len();
    // Within the 4 KiB the reply used to keep back, and well clear of a frame.
    assert!(body + 4096 > crate::server::MAX_FRAME_BYTES, "{body}");
    assert!(body + 1024 < crate::server::MAX_FRAME_BYTES, "{body}");

    let reply = handle_get_history(
        Some("history"),
        serde_json::json!({"room_id":"lobby","limit":10,"bounded_pages":true}),
        &store,
        "key",
        false,
    )
    .await;
    assert_eq!(reply.frame_type, FrameType::HistoryResult);
    assert!(reply.to_line().unwrap().len() <= crate::server::MAX_FRAME_BYTES);
    assert_eq!(
        reply.payload["messages"][0]["metadata"]["mentions"],
        serde_json::json!(mentions)
    );
}

/// A row too large for a reply even without its mentions, here from a name
/// registered before names were capped, goes out in brief. The page still
/// holds its neighbours and pages past it.
#[tokio::test]
async fn bounded_history_sends_a_row_too_large_for_any_reply_in_brief() {
    let store = Arc::new(Store::open_in_memory().unwrap());
    let long_name = "n".repeat(crate::server::MAX_FRAME_BYTES);
    for (message_id, agent_name) in [
        ("before", "Sender"),
        ("too-large", long_name.as_str()),
        ("after", "Sender"),
    ] {
        store
            .append_message(&crate::store::MessageAppend {
                message_id,
                room_id: "lobby",
                agent_id: "sender",
                agent_name,
                content: "hello",
                reply_to: None,
                metadata: &serde_json::json!({"sender_kind":"agent","note":"dropped"}),
                mentions: &[],
                sender_account_id: None,
            })
            .unwrap();
    }

    let reply = handle_get_history(
        Some("history"),
        serde_json::json!({"room_id":"lobby","limit":10,"bounded_pages":true}),
        &store,
        "key",
        false,
    )
    .await;
    assert_eq!(
        reply.frame_type,
        FrameType::HistoryResult,
        "{}",
        reply.payload["message"]
    );
    assert!(reply.to_line().unwrap().len() <= crate::server::MAX_FRAME_BYTES);
    let messages = reply.payload["messages"].as_array().unwrap();
    let ids: Vec<_> = messages
        .iter()
        .map(|m| m["message_id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, ["before", "too-large", "after"]);
    let brief = &messages[1];
    assert_eq!(brief["seq"], 2);
    assert_eq!(brief["agent_id"], "sender");
    assert_eq!(brief["agent_name"], "n".repeat(100));
    assert_eq!(brief["content"], "This message is too large to show.");
    assert_eq!(
        brief["metadata"],
        serde_json::json!({"sender_kind":"agent","too_large":true})
    );
    assert!(messages[0]["metadata"].get("too_large").is_none());
    assert_eq!(messages[2]["content"], "hello");
    assert_eq!(reply.payload["has_more"], false);
}
