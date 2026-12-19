//! Sessions, guests and limits (plan task 2), checked over HTTP and WebSocket.
use super::tests::{call, connect, fixture, frame, login, Socket};
use super::*;

fn key(login: &Value) -> &str {
    login["device_key"].as_str().unwrap()
}

#[tokio::test]
async fn a_guest_stays_connected_while_another_account_writes() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8101", None).await;
    let other = login(&base, "github", "8102", None).await;
    let room = call(
        &base,
        key(&owner),
        "POST",
        "rooms",
        json!({"name":"guests"}),
    )
    .await;
    let room_id = room["room_id"].as_str().unwrap();
    let invite = "cguest_invite_for_test";
    let guest_key = "csoc_guest_for_test";
    state
        .store
        .create_social_guest_invite(room_id, key(&owner), invite)
        .unwrap();
    state
        .store
        .redeem_social_guest_invite(invite, guest_key)
        .unwrap()
        .unwrap();
    let (mut guest, ok) = connect(&base, guest_key, "outside-agent").await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let joined = frame(&mut guest, FrameType::JoinRoom, json!({"room_id":room_id})).await;
    assert_eq!(joined.frame_type, FrameType::Ok, "{joined:?}");

    call(
        &base,
        key(&other),
        "POST",
        "rooms",
        json!({"name":"unrelated"}),
    )
    .await;
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert!(state.broker.agents.contains_key("outside-agent"));
    let sent = frame(
        &mut guest,
        FrameType::SendMessage,
        json!({"room_id":room_id,"content":"still here"}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn session_rooms_do_not_count_toward_the_room_limit() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8201", None).await;
    let account = owner["account"]["id"].as_str().unwrap();
    // As in today's databases: each session room is a `chat` social room.
    state.store.social_add_session_rooms_for_test(account, 100);
    call(
        &base,
        key(&owner),
        "POST",
        "rooms",
        json!({"name":"after a hundred sessions"}),
    )
    .await;
    call(
        &base,
        key(&owner),
        "POST",
        "setup",
        json!({"display_name":"Owner"}),
    )
    .await;
    for task in tasks {
        task.abort();
    }
}

/// A bot with a mint-only key, as the Mac sets one up for the hooks.
async fn mint_bot(base: &str, owner_key: &str) -> String {
    call(
        base,
        owner_key,
        "POST",
        "agents",
        json!({"name":"Worker","mint_only":true}),
    )
    .await["api_key"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn session_body(id: &str) -> Value {
    json!({"id":id,"name":"worker","harness":"claude","folder":"repo","branch":"main"})
}

/// Starts (or restarts) a session and returns its token.
async fn start(base: &str, mint_key: &str, id: &str) -> (String, String) {
    let session = call(base, mint_key, "POST", "sessions", session_body(id)).await;
    (
        session["session_token"].as_str().unwrap().to_owned(),
        session["room_id"].as_str().unwrap().to_owned(),
    )
}

/// Registers over WebSocket as `id` with `key`, as `cowchat wait` does.
async fn register(base: &str, key: &str, id: &str) -> (Socket, Frame) {
    register_reporting(base, key, id, "claude").await
}

/// Registers as `register` does, reporting `harness`.
async fn register_reporting(base: &str, key: &str, id: &str, harness: &str) -> (Socket, Frame) {
    let (mut socket, _) =
        tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
            .await
            .unwrap();
    let reply = frame(
        &mut socket,
        FrameType::Register,
        json!({
            "name":"worker","agent_id":id,"key":key,"reconnect":true,
            "protocol_version":cowchat_core::PROTOCOL_VERSION,
            "capabilities":[format!("cowchat.session.v1:{}", json!({"harness":harness,"folder":"repo","branch":"main"}))],
        }),
    )
    .await;
    (socket, reply)
}

async fn until_gone(state: &AppState, id: &str) {
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while state.broker.agents.contains_key(id) {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("connection must close");
}

fn owner_state(rooms: &Value, room_id: &str) -> Value {
    rooms["rooms"]
        .as_array()
        .unwrap()
        .iter()
        .find(|room| room["room_id"] == room_id)
        .unwrap()["session"]["state"]
        .clone()
}

#[tokio::test]
async fn a_session_ended_while_connected_restarts_idle_and_reconnects_at_once() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8301", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (first_token, room_id) = start(&base, &mint, &id).await;
    let (_socket, ok) = register(&base, &first_token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    call(
        &base,
        &first_token,
        "POST",
        &format!("sessions/{id}/presence"),
        json!({"status":"prompt","status_detail":"permission"}),
    )
    .await;

    // The session ends itself while its WebSocket is open. The disconnect
    // cleanup runs after the end and must not leave a stash behind.
    call(
        &base,
        &first_token,
        "POST",
        &format!("sessions/{id}/end"),
        json!({}),
    )
    .await;
    until_gone(&state, &id).await;
    assert!(!state.reconnect_mgr.is_stashed(&id));

    let (second_token, restarted_room) = start(&base, &mint, &id).await;
    assert_eq!(restarted_room, room_id);
    let rooms = call(&base, key(&owner), "GET", "rooms", json!({})).await;
    assert_eq!(owner_state(&rooms, &room_id), "idle");
    let (_socket, ok) = register(&base, &second_token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_restarted_session_reclaims_its_stash_and_siblings_cannot() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8401", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let sibling = format!("session:{}", uuid::Uuid::new_v4());
    let (first_token, _) = start(&base, &mint, &id).await;
    let (sibling_token, _) = start(&base, &mint, &sibling).await;

    // A dropped connection leaves a stash, then a restart whose reply was lost
    // gives the session a new token.
    let (socket, ok) = register(&base, &first_token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    drop(socket);
    until_gone(&state, &id).await;
    assert!(state.reconnect_mgr.is_stashed(&id));
    let (second_token, _) = start(&base, &mint, &id).await;

    // Neither a sibling session nor the mint-only key can take its place.
    for key in [sibling_token.as_str(), mint.as_str()] {
        let (_, refused) = register(&base, key, &id).await;
        assert_eq!(refused.frame_type, FrameType::Error, "{refused:?}");
    }
    let (_live, ok) = register(&base, &second_token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    assert_eq!(ok.payload["reconnected"], true, "{ok:?}");

    // Nor can they take over its live connection.
    for key in [sibling_token.as_str(), mint.as_str()] {
        let (_, refused) = register(&base, key, &id).await;
        assert_eq!(refused.frame_type, FrameType::Error, "{refused:?}");
    }
    assert!(state.broker.agents.contains_key(&id));
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn ending_or_expiring_a_session_clears_its_stash() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8501", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    for expire in [false, true] {
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let (token, _) = start(&base, &mint, &id).await;
        let (socket, ok) = register(&base, &token, &id).await;
        assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
        drop(socket);
        until_gone(&state, &id).await;
        assert!(state.reconnect_mgr.is_stashed(&id));
        if expire {
            state.store.social_age_session_for_test(&id);
            sweep_sessions(&state.store, &state.broker, &state.reconnect_mgr);
        } else {
            call(
                &base,
                &token,
                "POST",
                &format!("sessions/{id}/end"),
                json!({}),
            )
            .await;
        }
        assert!(!state.reconnect_mgr.is_stashed(&id), "expire: {expire}");
    }
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_session_takes_over_its_own_connection_at_the_connection_limit() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8601", None).await;
    let bot = call(
        &base,
        key(&owner),
        "POST",
        "agents",
        json!({"name":"Worker"}),
    )
    .await;
    let mint = bot["api_key"].as_str().unwrap().to_owned();
    let mut sessions = Vec::new();
    let mut sockets = Vec::new();
    for _ in 0..40 {
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let (token, _) = start(&base, &mint, &id).await;
        let (socket, ok) = register(&base, &token, &id).await;
        assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
        sockets.push(socket);
        sessions.push((id, token));
    }
    assert_eq!(state.broker.agents.len(), 40);
    // A 41st connection of the bot, here the bot itself, is still refused.
    let (_, refused) = connect(&base, &mint, bot["agent"]["id"].as_str().unwrap()).await;
    assert_eq!(refused.payload["code"], "rate_limit_agents", "{refused:?}");
    // Taking over one's own live connection replaces it rather than adding one.
    let (id, token) = &sessions[0];
    let (_replacement, ok) = register(&base, token, id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn presence_sends_one_session_state_and_both_endpoints_refresh_last_seen() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8701", None).await;
    let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
    let human =
        cowchat_client::CowchatClient::connect_ws(&ws_url, key(&owner), "Owner", None, vec![])
            .await
            .unwrap();
    let mut events = human.subscribe();
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (token, room_id) = start(&base, &mint, &id).await;
    let (_online, ok) = register(&base, &token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    while events.try_recv().is_ok() {}

    state.store.social_age_session_for_test(&id);
    call(
        &base,
        &token,
        "POST",
        &format!("sessions/{id}/presence"),
        json!({"status":"prompt","status_detail":"permission"}),
    )
    .await;
    assert!(state.store.social_seen_within_for_test(&id, 5));
    let mut states = Vec::new();
    let _ = tokio::time::timeout(std::time::Duration::from_millis(300), async {
        loop {
            let frame = events.recv().await.unwrap().frame;
            if frame.frame_type == FrameType::SessionState {
                states.push(frame.payload);
            }
        }
    })
    .await;
    assert_eq!(
        states,
        [json!({"agent_id":id,"room_id":room_id,"state":"prompt"})]
    );

    state.store.social_age_session_for_test(&id);
    call(
        &base,
        &token,
        "POST",
        &format!("sessions/{id}/messages"),
        json!({"room_id":room_id,"content":"working"}),
    )
    .await;
    assert!(state.store.social_seen_within_for_test(&id, 5));
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn the_same_large_chart_goes_over_websocket_and_session_http() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8801", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (token, room_id) = start(&base, &mint, &id).await;
    let mut png = vec![0u8; 150 * 1024];
    png[..16].copy_from_slice(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR");
    png[16..20].copy_from_slice(&64u32.to_be_bytes());
    png[20..24].copy_from_slice(&64u32.to_be_bytes());
    let chart = crate::chart::Chart::encode("Build times", &png).unwrap();
    assert!(chart.len() > 200 * 1024, "{}", chart.len());
    let message = json!({"room_id":room_id,"content":chart,"metadata":{"type":"chart"}});

    let (mut socket, ok) = register(&base, &token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let sent = frame(&mut socket, FrameType::SendMessage, message.clone()).await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    let posted = call(
        &base,
        &token,
        "POST",
        &format!("sessions/{id}/messages"),
        message,
    )
    .await;
    assert_eq!(posted["content"].as_str().unwrap().len(), chart.len());

    // Other social routes keep their 16 KiB body limit.
    let oversized = reqwest::Client::new()
        .post(format!("{base}/social/v1/rooms"))
        .header("x-cowchat-key", key(&owner))
        .json(&json!({"name":"x".repeat(17 * 1024)}))
        .send()
        .await
        .unwrap();
    assert_eq!(oversized.status(), StatusCode::PAYLOAD_TOO_LARGE);
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn the_session_message_route_checks_the_key_before_reading_the_body() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "8811", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (token, _) = start(&base, &mint, &id).await;
    let post = |key: Option<&str>| {
        let mut request = reqwest::Client::new()
            .post(format!("{base}/social/v1/sessions/{id}/messages"))
            .header("content-type", "application/json")
            .body("{not json");
        if let Some(key) = key {
            request = request.header("x-cowchat-key", key);
        }
        request.send()
    };
    // Without a key the body is never parsed, so its broken JSON goes unseen.
    assert_eq!(post(None).await.unwrap().status(), StatusCode::UNAUTHORIZED);
    assert_eq!(
        post(Some("csoc_unknown")).await.unwrap().status(),
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        post(Some(&token)).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );
    for task in tasks {
        task.abort();
    }
}

/// What a client sends to claim it is someone else: the fields the server
/// stamps, set to another account and harness, and the mark of a brief row.
fn forged(room_id: &str, content: &str, other_account: &str) -> Value {
    json!({"room_id":room_id,"content":content,"metadata":{
        "sender_kind":"person","sender_account_id":other_account,"sender_harness":"codex",
        "too_large":true,
    }})
}

/// Names `login` as `handle` and `display_name`.
async fn name(base: &str, login: &Value, handle: &str, display_name: &str) -> String {
    call(
        base,
        key(login),
        "PATCH",
        "me",
        json!({"handle":handle,"display_name":display_name}),
    )
    .await;
    login["account"]["id"].as_str().unwrap().to_owned()
}

/// Sends `message` as an agent connected with `key` and `id`, after joining.
async fn send_as(base: &str, key: &str, id: &str, message: Value) -> Frame {
    let (mut socket, ok) = connect(base, key, id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let room_id = message["room_id"].clone();
    let joined = frame(&mut socket, FrameType::JoinRoom, json!({"room_id":room_id})).await;
    assert_eq!(joined.frame_type, FrameType::Ok, "{joined:?}");
    let sent = frame(&mut socket, FrameType::SendMessage, message).await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    sent
}

#[tokio::test]
async fn people_bots_and_sessions_are_named_and_stamped_by_the_server() {
    let (_state, base, tasks) = fixture().await;
    // An app trusts the stamps below only from a server that says it makes them.
    let capabilities: Value = reqwest::get(format!("{base}/social/v1/capabilities"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(capabilities["sender_stamps"], true, "{capabilities}");
    assert_eq!(
        capabilities["sender_stamps_every_start"], true,
        "{capabilities}"
    );
    let chad = login(&base, "github", "9001", None).await;
    let ryan = login(&base, "github", "9002", None).await;
    let chad_id = name(&base, &chad, "chad", "Chad DePue").await;
    let ryan_id = name(&base, &ryan, "ryan", "Ryan Chan").await;

    // A person: the display name alone, their account, and no harness.
    let worker = call(
        &base,
        key(&chad),
        "POST",
        "agents",
        json!({"name":"Reviewer"}),
    )
    .await;
    let worker_id = worker["agent"]["id"].as_str().unwrap();
    let room = call(
        &base,
        key(&chad),
        "POST",
        "rooms",
        json!({"name":"chad-work","agent_ids":[worker_id]}),
    )
    .await;
    let room_id = room["room_id"].as_str().unwrap();
    let sent = send_as(
        &base,
        key(&chad),
        "chad-mac",
        forged(room_id, "from chad", &ryan_id),
    )
    .await;
    assert_eq!(sent.payload["agent_name"], "Chad DePue");
    let metadata = &sent.payload["metadata"];
    assert_eq!(metadata["sender_kind"], "person");
    assert_eq!(metadata["sender_account_id"], chad_id.as_str());
    assert!(metadata.get("sender_harness").is_none(), "{metadata}");
    assert!(metadata.get("too_large").is_none(), "{metadata}");

    // A bot: its owner's handle and its name, its owner, and no harness.
    let sent = send_as(
        &base,
        worker["api_key"].as_str().unwrap(),
        worker_id,
        forged(room_id, "from the bot", &ryan_id),
    )
    .await;
    assert_eq!(sent.payload["agent_name"], "@chad/Reviewer");
    let metadata = &sent.payload["metadata"];
    assert_eq!(metadata["sender_kind"], "agent");
    assert_eq!(metadata["sender_account_id"], chad_id.as_str());
    assert!(metadata.get("sender_harness").is_none(), "{metadata}");

    // A session: its owner's handle and its room's name, its owner, and its
    // harness, over WebSocket and over HTTP.
    let mint = mint_bot(&base, key(&chad)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let session = call(
        &base,
        &mint,
        "POST",
        "sessions",
        json!({"id":id,"name":"Claude · cowchat","harness":"claude","folder":"cowchat","branch":"inbox-badges"}),
    )
    .await;
    // The session learns which account owns it, to tell that person's own
    // messages from everyone else's.
    assert_eq!(session["account_id"], chad_id.as_str());
    let token = session["session_token"].as_str().unwrap();
    let session_room = session["room_id"].as_str().unwrap();
    let expected = format!("@chad/{}", session["room_name"].as_str().unwrap());
    let (mut socket, ok) = register(&base, token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let over_socket = frame(
        &mut socket,
        FrameType::SendMessage,
        forged(session_room, "over the socket", &ryan_id),
    )
    .await;
    assert_eq!(over_socket.frame_type, FrameType::Ok, "{over_socket:?}");
    let over_http = call(
        &base,
        token,
        "POST",
        &format!("sessions/{id}/messages"),
        forged(session_room, "over HTTP", &ryan_id),
    )
    .await;
    for sent in [&over_socket.payload, &over_http] {
        assert_eq!(sent["agent_name"], expected.as_str());
        assert_eq!(sent["metadata"]["sender_kind"], "agent");
        assert_eq!(sent["metadata"]["sender_account_id"], chad_id.as_str());
        assert_eq!(sent["metadata"]["sender_harness"], "claude");
    }

    // Another person's bot named like Chad reads as Ryan's.
    let lookalike = call(
        &base,
        key(&ryan),
        "POST",
        "agents",
        json!({"name":"Chad DePue"}),
    )
    .await;
    let lookalike_id = lookalike["agent"]["id"].as_str().unwrap();
    let ryan_room = call(
        &base,
        key(&ryan),
        "POST",
        "rooms",
        json!({"name":"ryan-work","agent_ids":[lookalike_id]}),
    )
    .await;
    let sent = send_as(
        &base,
        lookalike["api_key"].as_str().unwrap(),
        lookalike_id,
        forged(ryan_room["room_id"].as_str().unwrap(), "hello", &chad_id),
    )
    .await;
    assert_eq!(sent.payload["agent_name"], "@ryan/Chad DePue");
    assert_eq!(
        sent.payload["metadata"]["sender_account_id"],
        ryan_id.as_str()
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn guest_and_api_key_messages_carry_no_sender_whatever_they_send() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "9101", None).await;
    let owner_id = owner["account"]["id"].as_str().unwrap();
    let room = call(
        &base,
        key(&owner),
        "POST",
        "rooms",
        json!({"name":"guests"}),
    )
    .await;
    let room_id = room["room_id"].as_str().unwrap();
    let invite = "cguest_invite_for_sender_test";
    let guest_key = "csoc_guest_for_sender_test";
    state
        .store
        .create_social_guest_invite(room_id, key(&owner), invite)
        .unwrap();
    state
        .store
        .redeem_social_guest_invite(invite, guest_key)
        .unwrap()
        .unwrap();
    let guest = send_as(
        &base,
        guest_key,
        "outside-agent",
        forged(room_id, "from a guest", owner_id),
    )
    .await;
    let metadata = &guest.payload["metadata"];
    assert_eq!(metadata["sender_kind"], "agent");
    assert!(metadata.get("sender_account_id").is_none(), "{metadata}");
    assert!(metadata.get("sender_harness").is_none(), "{metadata}");

    let api_key = send_as(
        &base,
        "master",
        "api-key-agent",
        forged("lobby", "from an API key", owner_id),
    )
    .await;
    let metadata = &api_key.payload["metadata"];
    for field in ["sender_kind", "sender_account_id", "sender_harness"] {
        assert!(metadata.get(field).is_none(), "{field}: {metadata}");
    }
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_display_name_starting_with_at_is_refused() {
    let (_state, base, tasks) = fixture().await;
    let person = login(&base, "github", "9201", None).await;
    let refused = |path: &'static str, method: &'static str, body: Value| {
        reqwest::Client::new()
            .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
            .header("x-cowchat-key", key(&person))
            .json(&body)
            .send()
    };
    for (path, method, body) in [
        (
            "me",
            "PATCH",
            json!({"handle":"chad","display_name":"@ryan/Worker"}),
        ),
        ("setup", "POST", json!({"display_name":" @chad"})),
        // A zero-width space before the "@" doesn't show.
        (
            "me",
            "PATCH",
            json!({"handle":"chad","display_name":"\u{200b}@ryan/Worker"}),
        ),
        ("setup", "POST", json!({"display_name":"\u{200b}@chad"})),
    ] {
        let response = refused(path, method, body).await.unwrap();
        assert_eq!(response.status(), StatusCode::BAD_REQUEST, "{path}");
    }
    let me = call(&base, key(&person), "GET", "me", json!({})).await;
    assert_eq!(
        me["account"]["display_name"],
        person["account"]["display_name"]
    );
    assert_eq!(
        call(&base, key(&person), "GET", "setup", json!({})).await,
        json!({"setup":null})
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_receipt_from_before_the_sender_stamps_replays_to_its_first_sequence() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "9301", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (token, room_id) = start(&base, &mint, &id).await;
    let (mut socket, ok) = register(&base, &token, &id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let message =
        json!({"room_id":room_id,"content":"before the upgrade","message_id":"sent-once"});
    let first = frame(&mut socket, FrameType::SendMessage, message.clone()).await;
    assert_eq!(first.frame_type, FrameType::Ok, "{first:?}");
    assert_eq!(first.payload["metadata"]["sender_harness"], "claude");

    // The reply was lost before the upgrade; the client retries after it.
    state
        .store
        .social_receipt_from_before_sender_stamps_for_test("sent-once");
    let retried = frame(&mut socket, FrameType::SendMessage, message).await;
    assert_eq!(retried.frame_type, FrameType::Ok, "{retried:?}");
    assert_eq!(retried.payload["seq"], first.payload["seq"]);
    // It was accepted without stamps, so it comes back without them.
    for field in ["sender_account_id", "sender_harness"] {
        assert!(retried.payload["metadata"].get(field).is_none(), "{field}");
    }
    let next = frame(
        &mut socket,
        FrameType::SendMessage,
        json!({"room_id":room_id,"content":"after the upgrade"}),
    )
    .await;
    assert_eq!(
        next.payload["seq"].as_i64(),
        first.payload["seq"].as_i64().map(|seq| seq + 1)
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_session_keeps_the_harness_it_first_registered_with() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "9401", None).await;
    let mint = mint_bot(&base, key(&owner)).await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let (token, room_id) = start(&base, &mint, &id).await;
    let harness = || state.store.social_session_harness(&id);
    assert_eq!(harness().as_deref(), Some("claude"));

    // Its own token registers again, reporting another harness.
    let (socket, ok) = register_reporting(&base, &token, &id, "codex").await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    drop(socket);
    assert_eq!(harness().as_deref(), Some("claude"));

    // The key that minted it starts it again while it's live, then after it ends.
    let as_codex =
        json!({"id":id,"name":"worker","harness":"codex","folder":"repo","branch":"main"});
    let restarted = call(&base, &mint, "POST", "sessions", as_codex.clone()).await;
    assert_eq!(harness().as_deref(), Some("claude"));
    call(
        &base,
        restarted["session_token"].as_str().unwrap(),
        "POST",
        &format!("sessions/{id}/end"),
        json!({}),
    )
    .await;
    let restarted = call(&base, &mint, "POST", "sessions", as_codex).await;
    assert_eq!(harness().as_deref(), Some("claude"));

    let sent = call(
        &base,
        restarted["session_token"].as_str().unwrap(),
        "POST",
        &format!("sessions/{id}/messages"),
        json!({"room_id":room_id,"content":"still claude"}),
    )
    .await;
    assert_eq!(sent["metadata"]["sender_harness"], "claude");
    for task in tasks {
        task.abort();
    }
}
