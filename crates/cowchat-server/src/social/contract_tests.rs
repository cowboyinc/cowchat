//! The wire contract the apps and hooks build against
//! (`docs/plans/cowchat-wire-contract.md`), checked over HTTP and WebSocket.
use super::tests::{call, connect, fixture, frame, login, Socket};
use super::*;
use futures::{SinkExt, StreamExt};

fn key(login: &Value) -> &str {
    login["device_key"].as_str().unwrap()
}

fn id(login: &Value) -> &str {
    login["account"]["id"].as_str().unwrap()
}

async fn status(base: &str, key: &str, method: &str, path: &str, body: Value) -> StatusCode {
    reqwest::Client::new()
        .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
        .header("x-cowchat-key", key)
        .json(&body)
        .send()
        .await
        .unwrap()
        .status()
}

async fn befriend(base: &str, a: &Value, b: &Value) {
    let request = call(
        base,
        key(a),
        "POST",
        "friend-requests",
        json!({"handle":b["account"]["handle"]}),
    )
    .await;
    call(
        base,
        key(b),
        "POST",
        &format!(
            "friend-requests/{}/accept",
            request["request"]["id"].as_str().unwrap()
        ),
        json!({}),
    )
    .await;
}

/// A bot with a mint-only key, as the Mac sets one up for the hooks.
async fn mint_bot(base: &str, owner_key: &str, name: &str) -> (String, String) {
    let bot = call(
        base,
        owner_key,
        "POST",
        "agents",
        json!({"name":name,"mint_only":true}),
    )
    .await;
    (
        bot["agent"]["id"].as_str().unwrap().to_owned(),
        bot["api_key"].as_str().unwrap().to_owned(),
    )
}

async fn start(base: &str, mint_key: &str, branch: &str) -> (String, Value) {
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let session = call(
        base,
        mint_key,
        "POST",
        "sessions",
        registration(&id, branch),
    )
    .await;
    (id, session)
}

fn registration(id: &str, branch: &str) -> Value {
    json!({"id":id,"name":"worker","harness":"claude","folder":"repo","branch":branch})
}

fn token(session: &Value) -> &str {
    session["session_token"].as_str().unwrap()
}

fn room(session: &Value) -> &str {
    session["room_id"].as_str().unwrap()
}

/// Registers a session over WebSocket with its token, as `cowchat wait` does.
async fn session_socket(base: &str, token: &str, id: &str) -> (Socket, Frame) {
    let (mut socket, _) =
        tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
            .await
            .unwrap();
    let reply = frame(
        &mut socket,
        FrameType::Register,
        json!({
            "name":"worker","agent_id":id,"key":token,"reconnect":true,
            "protocol_version":cowchat_core::PROTOCOL_VERSION,
            "capabilities":[format!("cowchat.session.v1:{}", json!({"harness":"claude","folder":"repo","branch":"main"}))],
        }),
    )
    .await;
    (socket, reply)
}

async fn say(base: &str, session_token: &str, id: &str, body: Value) -> Value {
    call(
        base,
        session_token,
        "POST",
        &format!("sessions/{id}/messages"),
        body,
    )
    .await
}

async fn inbox(base: &str, key: &str, cursor: &str) -> Value {
    call(
        base,
        key,
        "GET",
        &format!("inbox?cursor={cursor}"),
        json!({}),
    )
    .await
}

fn messages(page: &Value) -> Vec<&Value> {
    page["items"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|item| item["kind"] != "invitation")
        .collect()
}

fn names(listed: &Value) -> Vec<(String, String)> {
    listed["rooms"]
        .as_array()
        .unwrap()
        .iter()
        .map(|room| {
            (
                room["room_id"].as_str().unwrap().to_owned(),
                room["name"].as_str().unwrap().to_owned(),
            )
        })
        .collect()
}

fn is_rfc3339(value: &Value) -> bool {
    value
        .as_str()
        .is_some_and(|text| chrono::DateTime::parse_from_rfc3339(text).is_ok())
}

/// Invites `friend` into `room` and accepts with `agent_ids`.
async fn add_person(base: &str, owner: &Value, room: &str, friend: &Value, agent_ids: Value) {
    let invitation = call(
        base,
        key(owner),
        "POST",
        &format!("rooms/{room}/invitations"),
        json!({"friend_id":id(friend)}),
    )
    .await;
    call(
        base,
        key(friend),
        "POST",
        &format!(
            "room-invitations/{}/accept",
            invitation["id"].as_str().unwrap()
        ),
        json!({"agent_ids":agent_ids}),
    )
    .await;
}

#[tokio::test]
async fn session_rooms_use_their_display_name_in_every_reply() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7101", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (session_id, session) = start(&base, &mint, "pmandia/fix-auth").await;
    assert_eq!(session["room_name"], "fix-auth");
    let room_id = room(&session).to_owned();
    let expected = (room_id.clone(), "fix-auth".to_owned());

    let (mut human, ok) = connect(&base, key(&owner), "owner-device").await;
    assert_eq!(ok.frame_type, FrameType::Ok);
    let listed = frame(&mut human, FrameType::ListRooms, json!({})).await;
    assert!(names(&listed.payload).contains(&expected), "{listed:?}");
    assert!(!listed.payload.to_string().contains("session-"));
    let info = frame(&mut human, FrameType::RoomInfo, json!({"room_id":room_id})).await;
    assert_eq!(info.payload["room"]["name"], "fix-auth");

    // A room name is not an ID. The CLI looks a name up in `list_rooms` when
    // `room_info` answers RoomNotFound, for people, sessions and guests alike.
    let by_name = frame(
        &mut human,
        FrameType::RoomInfo,
        json!({"room_id":"fix-auth"}),
    )
    .await;
    assert_eq!(by_name.payload["code"], "room_not_found", "{by_name:?}");
    let (mut agent, ok) = session_socket(&base, token(&session), &session_id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    assert_eq!(ok.payload["session_room"]["name"], "fix-auth");
    let listed = frame(&mut agent, FrameType::ListRooms, json!({})).await;
    assert!(names(&listed.payload).contains(&expected));
    let by_name = frame(
        &mut agent,
        FrameType::RoomInfo,
        json!({"room_id":"fix-auth"}),
    )
    .await;
    assert_eq!(by_name.payload["code"], "room_not_found");

    let api: Value = reqwest::Client::new()
        .get(format!("{base}/api/rooms"))
        .header("x-cowchat-key", key(&owner))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(names(&api).contains(&expected), "{api}");
    let participants = call(
        &base,
        key(&owner),
        "GET",
        &format!("rooms/{room_id}/participants"),
        json!({}),
    )
    .await;
    assert_eq!(participants["name"], "fix-auth");

    // Renaming the room renames it for the session too.
    let renamed = frame(
        &mut human,
        FrameType::RenameRoom,
        json!({"room_id":room_id,"name":"auth-review"}),
    )
    .await;
    assert_eq!(renamed.frame_type, FrameType::Ok, "{renamed:?}");
    assert_eq!(renamed.payload["name"], "auth-review");
    let rooms = call(&base, key(&owner), "GET", "rooms", json!({})).await;
    assert!(names(&rooms).contains(&(room_id.clone(), "auth-review".to_owned())));
    let listed = frame(&mut agent, FrameType::ListRooms, json!({})).await;
    assert!(names(&listed.payload).contains(&(room_id.clone(), "auth-review".to_owned())));
    assert_eq!(
        state.store.get_room(&room_id).unwrap().unwrap().name,
        "auth-review"
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn two_session_rooms_cannot_be_renamed_to_one_name() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7111", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (_, first) = start(&base, &mint, "first").await;
    let (_, second) = start(&base, &mint, "second").await;
    let (mut human, _) = connect(&base, key(&owner), "owner-device").await;
    let rename = |room: &str| json!({"room_id":room,"name":"shared"});
    let renamed = frame(&mut human, FrameType::RenameRoom, rename(room(&first))).await;
    assert_eq!(renamed.frame_type, FrameType::Ok, "{renamed:?}");
    let refused = frame(&mut human, FrameType::RenameRoom, rename(room(&second))).await;
    assert_eq!(refused.payload["code"], "room_name_taken", "{refused:?}");
    // The first room may keep its own name.
    let again = frame(&mut human, FrameType::RenameRoom, rename(room(&first))).await;
    assert_eq!(again.frame_type, FrameType::Ok, "{again:?}");
    let rooms = call(&base, key(&owner), "GET", "rooms", json!({})).await;
    let listed = names(&rooms);
    assert!(listed.contains(&(room(&first).to_owned(), "shared".to_owned())));
    assert!(listed.contains(&(room(&second).to_owned(), "second".to_owned())));
    for task in tasks {
        task.abort();
    }
}

fn assert_wake(reply: &Value, choice: &Value, setter: &str, supported: bool) {
    let wake = &reply["wake"];
    assert!(is_rfc3339(&wake["set_at"]), "{wake}");
    assert_eq!(
        wake,
        &json!({
            "mode":choice["mode"],"roundup_minutes":choice["roundup_minutes"],
            "set_by":setter,"set_at":wake["set_at"]
        })
    );
    assert_eq!(reply["supported"], supported);
}

#[tokio::test]
async fn only_the_owner_can_increase_the_session_wake_rate() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7251", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let path = format!("sessions/{session_id}/wake");
    let rates = [
        json!({"mode":"all","roundup_minutes":null}),
        json!({"mode":"roundup","roundup_minutes":15}),
        json!({"mode":"roundup","roundup_minutes":30}),
        json!({"mode":"roundup","roundup_minutes":60}),
        json!({"mode":"mentions"}),
    ];
    assert_wake(&session, &rates[4], "launcher", false);
    let initial = call(&base, token(&session), "GET", &path, json!({})).await;
    assert_eq!(initial["wake"], session["wake"]);
    for (from, original) in rates.iter().enumerate() {
        for (to, requested) in rates.iter().enumerate() {
            for actor in ["owner", "session"] {
                let before = call(&base, key(&owner), "PUT", &path, original.clone()).await;
                assert_wake(&before, original, "owner", false);
                let writer = if actor == "owner" {
                    key(&owner)
                } else {
                    token(&session)
                };
                if actor == "session" && to < from {
                    assert_eq!(
                        status(&base, writer, "PUT", &path, requested.clone()).await,
                        StatusCode::FORBIDDEN
                    );
                    assert_eq!(
                        call(&base, key(&owner), "GET", &path, json!({})).await,
                        before
                    );
                } else {
                    let saved = call(&base, writer, "PUT", &path, requested.clone()).await;
                    assert_wake(&saved, requested, actor, false);
                    assert_eq!(
                        call(&base, token(&session), "GET", &path, json!({})).await,
                        saved
                    );
                }
            }
        }
    }
    for task in tasks {
        task.abort();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn competing_wake_writes_use_the_rate_at_the_time_of_the_write() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7257", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (id, session) = start(&base, &mint, "main").await;
    let path = format!("sessions/{id}/wake");
    let all = || call(&base, key(&owner), "PUT", &path, json!({"mode":"all"}));
    let mentions = || call(&base, key(&owner), "PUT", &path, json!({"mode":"mentions"}));
    let roundup = || {
        status(
            &base,
            token(&session),
            "PUT",
            &path,
            json!({"mode":"roundup","roundup_minutes":30}),
        )
    };
    let current = || call(&base, key(&owner), "GET", &path, json!({}));

    all().await;
    assert_eq!(roundup().await, StatusCode::OK);
    let saved = mentions().await;
    assert_eq!(current().await, saved);
    all().await;
    let saved = mentions().await;
    assert_eq!(roundup().await, StatusCode::FORBIDDEN);
    assert_eq!(current().await, saved);

    // Both orders of arrival are valid, but the owner always ends up last:
    // once mentions commits, the session's change would raise the rate.
    all().await;
    let (saved, result) = tokio::join!(mentions(), roundup());
    assert!(matches!(result, StatusCode::OK | StatusCode::FORBIDDEN));
    assert_eq!(current().await, saved);
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn invalid_wakes_are_rejected_at_launch_and_on_edit() {
    let (_state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7252", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let path = format!("sessions/{session_id}/wake");
    let mut launch = registration(&format!("session:{}", uuid::Uuid::new_v4()), "other");
    for bad in [
        Value::Null,
        json!({}),
        json!({"mode":"unknown"}),
        json!({"mode":"roundup"}),
        json!({"mode":"roundup","roundup_minutes":null}),
        json!({"mode":"roundup","roundup_minutes":5}),
        json!({"mode":"roundup","roundup_minutes":15.5}),
        json!({"mode":"roundup","roundup_minutes":"30"}),
        json!({"mode":"mentions","roundup_minutes":15}),
        json!({"mode":"all","roundup_minutes":false}),
        json!({"mode":"all","roundup_minutes":60}),
    ] {
        launch["wake"] = bad.clone();
        assert_eq!(
            status(&base, &mint, "POST", "sessions", launch.clone()).await,
            StatusCode::BAD_REQUEST,
            "{bad}"
        );
        for writer in [key(&owner), token(&session)] {
            assert_eq!(
                status(&base, writer, "PUT", &path, bad.clone()).await,
                StatusCode::BAD_REQUEST,
                "{bad}"
            );
        }
    }
    assert_eq!(
        call(&base, key(&owner), "GET", &path, json!({})).await["wake"],
        session["wake"]
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn session_wake_rejects_other_credentials_even_for_a_room_owner() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7253", None).await;
    let peer = login(&base, "github", "7254", None).await;
    befriend(&base, &owner, &peer).await;
    let (bot, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let full = call(
        &base,
        key(&owner),
        "POST",
        &format!("agents/{bot}/credentials"),
        json!({}),
    )
    .await;
    let bot_key = full["api_key"].as_str().unwrap();
    let (_, sibling) = start(&base, &mint, "other").await;
    let session_id = format!("session:{}", uuid::Uuid::new_v4());
    let mut launch = registration(&session_id, "main");
    launch["wake"] = json!({"mode":"all","set_by":"owner","set_at":"2000-01-01T00:00:00Z"});
    assert_eq!(
        status(&base, bot_key, "POST", "sessions", launch.clone()).await,
        StatusCode::FORBIDDEN
    );
    let session = call(&base, &mint, "POST", "sessions", launch).await;
    assert_wake(&session, &json!({"mode":"all"}), "launcher", false);
    assert_ne!(session["wake"]["set_at"], "2000-01-01T00:00:00Z");

    let shared = call(&base, key(&peer), "POST", "rooms", json!({"name":"shared"})).await;
    add_person(&base, &peer, room(&shared), &owner, json!([session_id])).await;
    let path = format!("sessions/{session_id}/wake");
    for (credential, expected) in [
        ("csoc_invalid", StatusCode::UNAUTHORIZED),
        ("master", StatusCode::UNAUTHORIZED),
        (bot_key, StatusCode::FORBIDDEN),
        (&mint, StatusCode::FORBIDDEN),
        (token(&sibling), StatusCode::FORBIDDEN),
        (key(&peer), StatusCode::NOT_FOUND),
    ] {
        for method in ["GET", "PUT"] {
            assert_eq!(
                status(&base, credential, method, &path, json!({"mode":"mentions"})).await,
                expected
            );
        }
    }
    assert_eq!(
        call(&base, key(&owner), "GET", &path, json!({})).await["wake"],
        session["wake"]
    );
    state.store.social_expire_credential_for_test(key(&owner));
    assert_eq!(
        status(&base, key(&owner), "PUT", &path, json!({"mode":"mentions"})).await,
        StatusCode::UNAUTHORIZED
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn wake_support_expires_even_while_ordinary_renewals_keep_the_session_live() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7255", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let (id, session) = start(&base, &mint, "main").await;
    let (_, sibling) = start(&base, &mint, "other").await;
    let heartbeat = format!("sessions/{id}/heartbeat");
    let wake = format!("sessions/{id}/wake");
    let rooms = format!("sessions/{id}/rooms");
    let version = json!({"wake_version":1});
    for other in [key(&owner), &mint, token(&sibling)] {
        assert!(!status(&base, other, "POST", &heartbeat, version.clone())
            .await
            .is_success());
    }
    for body in [
        json!({}),
        json!({"wake_version":2}),
        json!({"wake_version":"1"}),
    ] {
        call(&base, token(&session), "POST", &heartbeat, body).await;
    }
    assert_eq!(
        call(&base, key(&owner), "GET", &wake, json!({})).await["supported"],
        false
    );
    call(&base, token(&session), "POST", &heartbeat, version).await;
    call(&base, token(&session), "POST", &heartbeat, json!({})).await;
    let choice = json!({"mode":"roundup","roundup_minutes":60,"set_by":"session","set_at":"bogus"});
    let saved = call(&base, key(&owner), "PUT", &wake, choice.clone()).await;
    assert_wake(&saved, &choice, "owner", true);
    let approved = call(&base, token(&session), "GET", &rooms, json!({})).await;
    assert_eq!(approved["wake"], saved["wake"]);
    assert_eq!(approved["supported"], true);

    state.store.social_age_wake_for_test(&id);
    state.store.social_age_session_for_test(&id);
    call(&base, token(&session), "POST", &heartbeat, json!({})).await;
    assert!(state.store.social_seen_within_for_test(&id, 5));
    call(
        &base,
        token(&session),
        "POST",
        &format!("sessions/{id}/presence"),
        json!({"status":"working","wake_version":1}),
    )
    .await;
    let renewed = call(
        &base,
        token(&session),
        "POST",
        "sessions",
        registration(&id, "main"),
    )
    .await;
    assert_eq!(renewed["wake"], saved["wake"]);
    assert_eq!(renewed["supported"], false);
    let approved = call(&base, token(&session), "GET", &rooms, json!({})).await;
    assert_eq!(approved["supported"], false);
    let people = call(
        &base,
        key(&owner),
        "GET",
        &format!("rooms/{}/participants", room(&session)),
        json!({}),
    )
    .await;
    assert_eq!(people["session_wakes"][&id]["supported"], false);
    assert_eq!(people["session_wakes"][&id]["wake"], saved["wake"]);
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn wake_choice_survives_retry_rotation_expiry_and_resume() {
    let (state, base, tasks) = fixture().await;
    let owner = login(&base, "github", "7256", None).await;
    let (_, mint) = mint_bot(&base, key(&owner), "Worker").await;
    let id = format!("session:{}", uuid::Uuid::new_v4());
    let mut launch = registration(&id, "main");
    launch["wake"] = json!({"mode":"roundup","roundup_minutes":15});
    let first = call(&base, &mint, "POST", "sessions", launch.clone()).await;
    assert_wake(&first, &launch["wake"], "launcher", false);
    let heartbeat = format!("sessions/{id}/heartbeat");
    let path = format!("sessions/{id}/wake");
    let version = json!({"wake_version":1});
    call(&base, token(&first), "POST", &heartbeat, version.clone()).await;
    let saved = call(
        &base,
        token(&first),
        "PUT",
        &path,
        json!({"mode":"roundup","roundup_minutes":30}),
    )
    .await;
    assert_eq!(saved["wake"]["set_by"], "session");
    let renewed = call(&base, token(&first), "POST", "sessions", launch.clone()).await;
    assert_eq!(renewed["wake"], saved["wake"]);
    assert_eq!(renewed["supported"], true);

    // An existing ID ignores even an invalid launch choice. The mint key
    // replaces the token, so the old runner can no longer report support.
    launch["wake"] = json!({"mode":"invalid"});
    let retry = call(&base, &mint, "POST", "sessions", launch.clone()).await;
    assert_eq!(retry["wake"], saved["wake"]);
    assert_eq!(retry["supported"], false);
    assert_ne!(token(&first), token(&retry));
    assert_eq!(
        status(&base, token(&first), "POST", &heartbeat, version.clone()).await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        status(
            &base,
            token(&first),
            "PUT",
            &path,
            json!({"mode":"mentions"})
        )
        .await,
        StatusCode::UNAUTHORIZED
    );
    call(&base, token(&retry), "POST", &heartbeat, version.clone()).await;
    state.store.social_age_session_for_test(&id);
    assert_eq!(state.store.social_expire_sessions().unwrap(), [id.as_str()]);
    for method in ["GET", "PUT"] {
        assert_eq!(
            status(&base, key(&owner), method, &path, json!({"mode":"all"})).await,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            status(
                &base,
                token(&retry),
                method,
                &path,
                json!({"mode":"mentions"})
            )
            .await,
            StatusCode::UNAUTHORIZED
        );
    }
    let resumed = call(&base, &mint, "POST", "sessions", launch.clone()).await;
    assert_eq!(resumed["wake"], saved["wake"]);
    assert_eq!(resumed["supported"], false);
    let edited = call(&base, key(&owner), "PUT", &path, json!({"mode":"all"})).await;
    call(&base, token(&resumed), "POST", &heartbeat, version).await;
    call(
        &base,
        token(&resumed),
        "POST",
        &format!("sessions/{id}/end"),
        json!({}),
    )
    .await;
    let restarted = call(&base, &mint, "POST", "sessions", launch).await;
    assert_eq!(restarted["wake"], edited["wake"]);
    assert_eq!(restarted["supported"], false);
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn participants_list_live_admitted_sessions_and_invitations_say_ok() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7201", None).await;
    let bob = login(&base, "github", "7202", None).await;
    befriend(&base, &alice, &bob).await;
    let (alice_bot, alice_mint) = mint_bot(&base, key(&alice), "Alice bot").await;
    let (_, bob_mint) = mint_bot(&base, key(&bob), "Bob bot").await;
    let (alice_session, alice_room) = start(&base, &alice_mint, "feature/alpha").await;
    // Bob's session has never posted. Its harness and saved choice are
    // available even before the first versioned heartbeat.
    let bob_session = format!("session:{}", uuid::Uuid::new_v4());
    let mut launch = registration(&bob_session, "beta");
    launch["harness"] = json!("codex");
    launch["wake"] = json!({"mode":"all"});
    let bob_room = call(&base, &bob_mint, "POST", "sessions", launch).await;
    let room_id = room(&alice_room);

    let invitation = call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{room_id}/invitations"),
        json!({"friend_id":id(&bob)}),
    )
    .await;
    assert_eq!(invitation["ok"], true);
    assert_eq!(invitation["room_name"], "alpha");
    assert!(!invitation.to_string().contains("wake"));
    assert!(!inbox(&base, key(&bob), "")
        .await
        .to_string()
        .contains("wake"));
    assert_eq!(
        status(
            &base,
            key(&bob),
            "GET",
            &format!("rooms/{room_id}/participants"),
            json!({})
        )
        .await,
        StatusCode::NOT_FOUND
    );
    assert!(invitation["agents"].as_array().unwrap().contains(
        &json!({"id":alice_session,"owner_id":id(&alice),"name":"alpha","discoverable":false})
    ));
    call(
        &base,
        key(&bob),
        "POST",
        &format!(
            "room-invitations/{}/accept",
            invitation["id"].as_str().unwrap()
        ),
        json!({"agent_ids":[bob_session]}),
    )
    .await;

    for viewer in [&alice, &bob] {
        let participants = call(
            &base,
            key(viewer),
            "GET",
            &format!("rooms/{room_id}/participants"),
            json!({}),
        )
        .await;
        let agents = participants["agents"].as_array().unwrap();
        let wakes = &participants["session_wakes"];
        assert_eq!(wakes.as_object().unwrap().len(), 2);
        assert_eq!(
            wakes[&alice_session],
            json!({"harness":"claude","wake":alice_room["wake"],"supported":false})
        );
        assert_eq!(
            wakes[&bob_session],
            json!({"harness":"codex","wake":bob_room["wake"],"supported":false})
        );
        assert_wake(
            &wakes[&bob_session],
            &json!({"mode":"all"}),
            "launcher",
            false,
        );
        assert!(agents.contains(&json!({"id":alice_session,"owner_id":id(&alice),"name":"alpha","discoverable":false})), "{participants}");
        assert!(
            agents.contains(
                &json!({"id":bob_session,"owner_id":id(&bob),"name":"beta","discoverable":false})
            ),
            "{participants}"
        );
    }
    // The bot lists stay bot-only.
    let agents = call(&base, key(&alice), "GET", "agents", json!({})).await;
    assert_eq!(agents["agents"].as_array().unwrap().len(), 1);
    assert_eq!(agents["agents"][0]["id"], alice_bot);
    let friends = call(&base, key(&bob), "GET", "friends", json!({})).await;
    assert!(!friends.to_string().contains("session:"), "{friends}");

    // An ended session leaves the list.
    call(
        &base,
        token(&bob_room),
        "POST",
        &format!("sessions/{bob_session}/end"),
        json!({}),
    )
    .await;
    let participants = call(
        &base,
        key(&alice),
        "GET",
        &format!("rooms/{room_id}/participants"),
        json!({}),
    )
    .await;
    assert!(!participants.to_string().contains(&bob_session));
    assert!(participants.to_string().contains(&alice_session));
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn rooms_send_rfc3339_session_times_and_state_only_to_the_owner() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7301", None).await;
    let bob = login(&base, "github", "7302", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let room_id = room(&session);
    call(
        &base,
        token(&session),
        "POST",
        &format!("sessions/{session_id}/presence"),
        json!({"status":"working","status_detail":"building"}),
    )
    .await;
    add_person(&base, &alice, room_id, &bob, json!([])).await;

    let find = |rooms: &Value| {
        rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .find(|room| room["room_id"] == room_id)
            .unwrap()["session"]
            .clone()
    };
    let own = find(&call(&base, key(&alice), "GET", "rooms", json!({})).await);
    assert!(is_rfc3339(&own["started_at"]), "{own}");
    assert!(is_rfc3339(&own["last_seen"]), "{own}");
    assert!(own["ended_at"].is_null());
    assert_eq!(own["harness"], "claude-code");
    assert_eq!(own["state"], "working");
    let theirs = find(&call(&base, key(&bob), "GET", "rooms", json!({})).await);
    assert_eq!(theirs["harness"], "claude-code");
    assert!(theirs.get("state").is_none(), "{theirs}");

    call(
        &base,
        token(&session),
        "POST",
        &format!("sessions/{session_id}/end"),
        json!({}),
    )
    .await;
    let ended = find(&call(&base, key(&alice), "GET", "rooms", json!({})).await);
    assert!(is_rfc3339(&ended["ended_at"]), "{ended}");
    assert_eq!(ended["state"], "ended");
    for task in tasks {
        task.abort();
    }
}

async fn handover(base: &str, owner_key: &str, from: &str, to: &str) -> StatusCode {
    status(
        base,
        owner_key,
        "POST",
        "credentials/handover",
        json!({"from":from,"to":to}),
    )
    .await
}

#[tokio::test]
async fn a_handover_moves_a_mint_keys_sessions_without_ending_them() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7401", None).await;
    let (bot, first_key) = mint_bot(&base, key(&alice), "Worker").await;
    let (live_id, live) = start(&base, &first_key, "live").await;
    let (ended_id, ended) = start(&base, &first_key, "ended").await;
    call(
        &base,
        token(&ended),
        "POST",
        &format!("sessions/{ended_id}/end"),
        json!({}),
    )
    .await;
    let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
    let client = cowchat_client::CowchatClient::connect_ws(
        &ws_url,
        token(&live),
        "worker",
        Some(&live_id),
        vec![format!(
            "cowchat.session.v1:{}",
            json!({"harness":"claude","folder":"repo","branch":"live"})
        )],
    )
    .await
    .unwrap();

    // Renewal mints the new key on its own, then hands the old key's sessions
    // over to it.
    let endpoint = format!("agents/{bot}/credentials");
    let renewed = call(
        &base,
        key(&alice),
        "POST",
        &endpoint,
        json!({"mint_only":true}),
    )
    .await;
    assert!(is_rfc3339(&renewed["expires_at"]), "{renewed}");
    let expires =
        chrono::DateTime::parse_from_rfc3339(renewed["expires_at"].as_str().unwrap()).unwrap();
    assert!(expires > chrono::Utc::now() + chrono::Duration::days(29));
    let second_key = renewed["api_key"].as_str().unwrap().to_owned();
    let handed = call(
        &base,
        key(&alice),
        "POST",
        "credentials/handover",
        json!({"from":first_key,"to":second_key}),
    )
    .await;
    assert_eq!(handed, json!({"ok":true}));

    // The live session keeps running on its own token.
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert!(state.broker.agents.contains_key(&live_id));
    client
        .send_message(room(&live), "still here", None, vec![])
        .await
        .unwrap();
    call(
        &base,
        token(&live),
        "POST",
        &format!("sessions/{live_id}/heartbeat"),
        json!({}),
    )
    .await;
    // The ended session restarts into its room with the new key, not the old,
    // and the old key mints nothing more.
    let body =
        json!({"id":ended_id,"name":"worker","harness":"claude","folder":"repo","branch":"ended"});
    assert_ne!(
        status(&base, &first_key, "POST", "sessions", body.clone()).await,
        StatusCode::OK
    );
    let restarted = call(&base, &second_key, "POST", "sessions", body).await;
    assert_eq!(restarted["room_id"], room(&ended));

    // The reply was lost after the server committed, so the Mac asks again.
    assert_eq!(
        handover(&base, key(&alice), &first_key, &second_key).await,
        StatusCode::OK
    );

    // An expired key still hands its sessions over.
    let third = call(
        &base,
        key(&alice),
        "POST",
        &endpoint,
        json!({"mint_only":true}),
    )
    .await;
    let third_key = third["api_key"].as_str().unwrap().to_owned();
    state.store.social_expire_credential_for_test(&second_key);
    assert_eq!(
        handover(&base, key(&alice), &second_key, &third_key).await,
        StatusCode::OK
    );
    call(
        &base,
        token(&live),
        "POST",
        &format!("sessions/{live_id}/end"),
        json!({}),
    )
    .await;
    let again = call(
        &base,
        &third_key,
        "POST",
        "sessions",
        json!({"id":live_id,"name":"worker","harness":"claude","folder":"repo","branch":"live"}),
    )
    .await;
    assert_eq!(again["room_id"], room(&live));
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_handover_refuses_keys_of_another_bot_or_account_and_a_revoked_key() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7411", None).await;
    let bob = login(&base, "github", "7412", None).await;
    let (bot, old) = mint_bot(&base, key(&alice), "Worker").await;
    let (_, other_bot) = mint_bot(&base, key(&alice), "Other").await;
    let (_, bobs) = mint_bot(&base, key(&bob), "Worker").await;
    let endpoint = format!("agents/{bot}/credentials");
    let mint = |base: String, owner: String, endpoint: String| async move {
        call(&base, &owner, "POST", &endpoint, json!({"mint_only":true})).await["api_key"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let new = mint(base.clone(), key(&alice).to_owned(), endpoint.clone()).await;
    let (session_id, session) = start(&base, &old, "main").await;

    // Another bot's key, the same key twice, and a full bot key are refused.
    assert_eq!(
        handover(&base, key(&alice), &old, &other_bot).await,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        handover(&base, key(&alice), &old, &old).await,
        StatusCode::BAD_REQUEST
    );
    let full = call(&base, key(&alice), "POST", &endpoint, json!({})).await["api_key"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        handover(&base, key(&alice), &old, &full).await,
        StatusCode::BAD_REQUEST
    );
    // Another account's key, or one the server never made, is unknown here.
    assert_eq!(
        handover(&base, key(&alice), &old, &bobs).await,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        handover(&base, key(&bob), &old, &new).await,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        handover(&base, key(&alice), "csoc_unknown", &new).await,
        StatusCode::NOT_FOUND
    );
    // Only the person's own key may ask.
    assert_eq!(
        handover(&base, &new, &old, &new).await,
        StatusCode::FORBIDDEN
    );
    // The new key must be live: neither revoked nor expired.
    let revoked = mint(base.clone(), key(&alice).to_owned(), endpoint.clone()).await;
    call(
        &base,
        key(&alice),
        "DELETE",
        "credentials",
        json!({"api_key":revoked}),
    )
    .await;
    assert_eq!(
        handover(&base, key(&alice), &old, &revoked).await,
        StatusCode::BAD_REQUEST
    );
    let expired = mint(base.clone(), key(&alice).to_owned(), endpoint.clone()).await;
    state.store.social_expire_credential_for_test(&expired);
    assert_eq!(
        handover(&base, key(&alice), &old, &expired).await,
        StatusCode::BAD_REQUEST
    );

    // None of that moved the session or revoked the old key.
    let body =
        json!({"id":session_id,"name":"worker","harness":"claude","folder":"repo","branch":"main"});
    call(
        &base,
        token(&session),
        "POST",
        &format!("sessions/{session_id}/end"),
        json!({}),
    )
    .await;
    assert_eq!(
        call(&base, &old, "POST", "sessions", body).await["room_id"],
        room(&session)
    );

    // A key revoked with its sessions ended can't hand them over later.
    call(
        &base,
        key(&alice),
        "DELETE",
        "credentials",
        json!({"api_key":old}),
    )
    .await;
    assert_eq!(
        handover(&base, key(&alice), &old, &new).await,
        StatusCode::BAD_REQUEST
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn revoking_a_key_the_server_does_not_know_is_not_found() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7421", None).await;
    let bob = login(&base, "github", "7422", None).await;
    let (_, bobs) = mint_bot(&base, key(&bob), "Worker").await;
    for unknown in ["csoc_unknown", bobs.as_str()] {
        let response = reqwest::Client::new()
            .delete(format!("{base}/social/v1/credentials"))
            .header("x-cowchat-key", key(&alice))
            .json(&json!({"api_key":unknown}))
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(
            response.json::<Value>().await.unwrap(),
            json!({"error":"not found"})
        );
    }
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn approvals_record_the_room_tip_and_room_approved_carries_it() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7501", None).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
    let client = cowchat_client::CowchatClient::connect_ws(
        &ws_url,
        token(&session),
        "worker",
        Some(&session_id),
        vec![format!(
            "cowchat.session.v1:{}",
            json!({"harness":"claude","folder":"repo","branch":"main"})
        )],
    )
    .await
    .unwrap();
    let mut events = client.subscribe();
    async fn approved(
        events: &mut tokio::sync::broadcast::Receiver<cowchat_client::Event>,
    ) -> Value {
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop {
                let frame = events.recv().await.unwrap().frame;
                if frame.frame_type == FrameType::RoomApproved {
                    break frame.payload;
                }
            }
        })
        .await
        .unwrap()
    }

    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap();
    for index in 0..3 {
        state
            .store
            .insert_message(
                &uuid::Uuid::new_v4().to_string(),
                shared_id,
                "alice-device",
                "Alice",
                &format!("before {index}"),
                None,
                &json!({}),
            )
            .unwrap();
    }
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;
    let event = approved(&mut events).await;
    assert_eq!(
        event,
        json!({"room_id":shared_id,"agent_id":session_id,"admitted_seq":3})
    );
    let rooms = call(
        &base,
        token(&session),
        "GET",
        &format!("sessions/{session_id}/rooms"),
        json!({}),
    )
    .await;
    let seq = |rooms: &Value, room_id: &str| {
        rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .find(|room| room["room_id"] == room_id)
            .unwrap()["admitted_seq"]
            .clone()
    };
    assert_eq!(seq(&rooms, shared_id), 3);
    assert_eq!(seq(&rooms, room(&session)), 0);
    assert_eq!(rooms["wake"], session["wake"]);
    assert_eq!(rooms["supported"], false);

    // Admitting a session while creating a room tells it too.
    let created = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"created with session","agent_ids":[session_id]}),
    )
    .await;
    let event = approved(&mut events).await;
    assert_eq!(event["room_id"], created["room_id"]);
    assert_eq!(event["admitted_seq"], 0);

    // An admission from before the upgrade has no tip: the listener starts at
    // the room's current tip.
    state.store.social_clear_admitted_seq_for_test(shared_id);
    let rooms = call(
        &base,
        token(&session),
        "GET",
        &format!("sessions/{session_id}/rooms"),
        json!({}),
    )
    .await;
    assert!(seq(&rooms, shared_id).is_null());
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn inbox_lists_invitations_mentions_and_marked_session_messages() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7601", None).await;
    let bob = login(&base, "github", "7602", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "pmandia/inbox").await;
    let own_room = room(&session);

    // An open invitation leads the first page, with an RFC 3339 time.
    let invited = call(
        &base,
        key(&bob),
        "POST",
        "rooms",
        json!({"name":"bob-room","friend_id":id(&alice)}),
    )
    .await;
    let invitation_id = invited["invitation"]["id"].as_str().unwrap();

    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap();
    add_person(&base, &alice, shared_id, &bob, json!([])).await;
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;

    // Bob mentions Alice: a mention from a person.
    let (mut bob_socket, _) = connect(&base, key(&bob), "bob-device").await;
    frame(
        &mut bob_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    let sent = frame(
        &mut bob_socket,
        FrameType::SendMessage,
        json!({"room_id":shared_id,"content":"@alice look","mentions":[format!("account:{}", id(&alice))]}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    // Alice mentioning herself gives her nothing.
    let (mut alice_socket, _) = connect(&base, key(&alice), "alice-device").await;
    frame(
        &mut alice_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    let sent = frame(
        &mut alice_socket,
        FrameType::SendMessage,
        json!({"room_id":shared_id,"content":"note to self","mentions":[format!("account:{}", id(&alice))]}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    // Her session marks a message for her in its own room.
    say(
        &base,
        token(&session),
        &session_id,
        json!({"room_id":own_room,"content":"marked","metadata":{"display_external":true}}),
    )
    .await;
    // Marked and mentioning her is one item, a mention.
    say(
        &base,
        token(&session),
        &session_id,
        json!({"room_id":own_room,"content":"both","metadata":{"display_external":true},"mentions":[format!("account:{}", id(&alice))]}),
    )
    .await;
    // A message it does not mark is not an item.
    say(
        &base,
        token(&session),
        &session_id,
        json!({"room_id":own_room,"content":"working notes"}),
    )
    .await;
    // Her own session mentioning her in a shared room counts, once even when
    // the send is retried.
    let retried = json!({"room_id":shared_id,"content":"done","message_id":"retry-1","mentions":[format!("account:{}", id(&alice))]});
    say(&base, token(&session), &session_id, retried.clone()).await;
    say(&base, token(&session), &session_id, retried).await;

    let page = inbox(&base, key(&alice), "").await;
    assert!(page["next_cursor"].is_null(), "{page}");
    let first = &page["items"][0];
    assert_eq!(first["id"], format!("invitation.{invitation_id}"));
    assert_eq!(first["kind"], "invitation");
    assert_eq!(first["room_name"], "bob-room");
    assert!(is_rfc3339(&first["at"]), "{first}");
    assert_eq!(first["invitation"]["status"], "pending");
    let items = messages(&page);
    let summary: Vec<(&str, &str)> = items
        .iter()
        .map(|item| {
            (
                item["kind"].as_str().unwrap(),
                item["content"].as_str().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        summary,
        [
            ("mention", "done"),
            ("mention", "both"),
            ("marked", "marked"),
            ("mention", "@alice look"),
        ]
    );
    for item in &items {
        assert!(is_rfc3339(&item["at"]), "{item}");
        assert!(item["id"].as_str().unwrap().starts_with("message."));
    }
    let own_session = items[0];
    assert_eq!(own_session["id"], "message.retry-1");
    assert_eq!(own_session["room_id"], shared_id);
    assert_eq!(own_session["room_name"], "shared");
    assert_eq!(own_session["sender"]["kind"], "agent");
    assert_eq!(own_session["sender"]["agent_id"], session_id);
    assert_eq!(own_session["sender"]["name"], "inbox");
    assert_eq!(own_session["sender"]["account"]["id"], id(&alice));
    assert_eq!(items[2]["room_name"], "inbox");
    let person = items[3];
    assert_eq!(person["sender"]["kind"], "person");
    assert_eq!(person["sender"]["account"]["id"], id(&bob));
    assert_eq!(
        person["sender"]["name"],
        bob["account"]["display_name"].as_str().unwrap()
    );
    assert!(person["sender"]["agent_id"].is_null());

    // Bob's Inbox has none of Alice's items.
    assert!(inbox(&base, key(&bob), "").await["items"]
        .as_array()
        .unwrap()
        .is_empty());
    // Sessions and bots have no Inbox.
    assert_eq!(
        status(&base, token(&session), "GET", "inbox", json!({})).await,
        StatusCode::FORBIDDEN
    );
    for task in tasks {
        task.abort();
    }
}

/// A session that ends while its reconnect registers, right after the
/// reconnect claimed its stash, gets neither its rooms nor its connection
/// back, and its bot's connection slot is returned.
#[tokio::test]
async fn a_session_ended_while_its_reconnect_registers_leaves_nothing_behind() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7671", None).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let session_room = room(&session).to_owned();
    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap().to_owned();
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;
    let bot_slots = state.store.social_rate_limit_key(token(&session));
    let mut one_connection = crate::rate_limit::TierLimits::for_tier("free");
    one_connection.max_agents = 1;
    assert!(state
        .rate_limiter
        .check_agent_limit(&bot_slots, &one_connection));
    // The stash the session's last connection left.
    state.reconnect_mgr.stash_with_identity(
        session_id.clone(),
        "worker".into(),
        token(&session).into(),
        state.store.social_reconnect_identity(token(&session)),
        std::collections::HashSet::from([session_room.clone(), shared_id.clone()]),
    );
    // Alice ends the session, as `sessions/{id}/end` does, right after the
    // reconnect claims the stash.
    let (store, owner) = (state.store.clone(), key(&alice).to_owned());
    state
        .reconnect_mgr
        .set_after_claim(move |manager, agent_id| {
            store.social_end_session(&owner, agent_id).unwrap();
            manager.forget_agent(agent_id);
        });

    let (mut socket, _) =
        tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
            .await
            .unwrap();
    let register = Frame {
        id: Some("register".into()),
        reply_to: None,
        frame_type: FrameType::Register,
        payload: json!({
            "name":"worker","agent_id":session_id,"key":token(&session),"reconnect":true,
            "protocol_version":cowchat_core::PROTOCOL_VERSION,
            "capabilities":[format!("cowchat.session.v1:{}", json!({"harness":"claude","folder":"repo","branch":"main"}))],
        }),
    };
    socket
        .send(tokio_tungstenite::tungstenite::Message::Text(
            register.to_line().unwrap().into(),
        ))
        .await
        .unwrap();
    // The registration is refused: the connection closes without a reply.
    loop {
        let next = tokio::time::timeout(std::time::Duration::from_secs(10), socket.next())
            .await
            .expect("the connection closes");
        match next {
            Some(Ok(tokio_tungstenite::tungstenite::Message::Text(text))) => {
                panic!("the registration was answered: {text}")
            }
            Some(Ok(tokio_tungstenite::tungstenite::Message::Close(_))) | Some(Err(_)) | None => {
                break
            }
            Some(Ok(_)) => {}
        }
    }

    assert!(state.broker.agents.get(&session_id).is_none());
    for room_id in [&session_room, &shared_id] {
        assert!(!state.broker.is_agent_in_room(&session_id, room_id));
    }
    assert!(state
        .rate_limiter
        .check_agent_limit(&bot_slots, &one_connection));
    assert!(!state.reconnect_mgr.is_stashed(&session_id));
    for task in tasks {
        task.abort();
    }
}

/// Renaming a session's room renames its Inbox items only for the session's
/// owner. Anyone else keeps the name the session sent with.
#[tokio::test]
async fn a_renamed_session_keeps_its_sent_name_in_other_peoples_inbox() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7651", None).await;
    let bob = login(&base, "github", "7652", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "pmandia/review").await;
    assert_eq!(session["room_name"], "review");
    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap();
    add_person(&base, &alice, shared_id, &bob, json!([])).await;
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;
    let mentions = [
        format!("account:{}", id(&alice)),
        format!("account:{}", id(&bob)),
    ];
    say(
        &base,
        token(&session),
        &session_id,
        json!({"room_id":shared_id,"content":"take a look","mentions":mentions}),
    )
    .await;

    let (mut human, _) = connect(&base, key(&alice), "alice-device").await;
    let renamed = frame(
        &mut human,
        FrameType::RenameRoom,
        json!({"room_id":room(&session),"name":"secret-plans"}),
    )
    .await;
    assert_eq!(renamed.frame_type, FrameType::Ok, "{renamed:?}");

    let theirs = inbox(&base, key(&bob), "").await;
    let item = messages(&theirs)[0];
    assert_eq!(item["sender"]["agent_id"], session_id);
    assert_eq!(item["sender"]["name"], "review", "{item}");
    assert!(!theirs.to_string().contains("secret-plans"), "{theirs}");
    let own = inbox(&base, key(&alice), "").await;
    assert_eq!(messages(&own)[0]["sender"]["name"], "secret-plans", "{own}");
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn inbox_pages_by_cursor_and_drops_rooms_the_person_no_longer_reaches() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7701", None).await;
    let bob = login(&base, "github", "7702", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let mention_bob = format!("account:{}", id(&bob));

    // A room Bob is in, where Alice's session mentions him `count` times.
    let fill = |name: &'static str, count: usize| {
        let (base, alice, bob, session, session_id, mention_bob) = (
            base.clone(),
            alice.clone(),
            bob.clone(),
            session.clone(),
            session_id.clone(),
            mention_bob.clone(),
        );
        async move {
            let made = call(&base, key(&alice), "POST", "rooms", json!({"name":name})).await;
            let room_id = made["room_id"].as_str().unwrap().to_owned();
            add_person(&base, &alice, &room_id, &bob, json!([])).await;
            call(
                &base,
                key(&alice),
                "POST",
                &format!("rooms/{room_id}/agents"),
                json!({"agent_ids":[session_id]}),
            )
            .await;
            for index in 0..count {
                say(
                    &base,
                    token(&session),
                    &session_id,
                    json!({"room_id":room_id,"content":format!("{name} {index}"),"mentions":[mention_bob]}),
                )
                .await;
            }
            room_id
        }
    };

    let removed = fill("removed", 55).await;
    let page = inbox(&base, key(&bob), "").await;
    assert_eq!(messages(&page).len(), 50);
    let cursor = page["next_cursor"].as_str().unwrap().to_owned();
    assert_eq!(page["items"][0]["content"], "removed 54");
    let second = inbox(&base, key(&bob), &cursor).await;
    assert_eq!(messages(&second).len(), 5);
    assert_eq!(second["items"][4]["content"], "removed 0");
    assert!(second["next_cursor"].is_null());
    // Removed between the two pages: neither page shows the room again.
    call(
        &base,
        key(&alice),
        "DELETE",
        &format!("rooms/{removed}/members/{}", id(&bob)),
        json!({}),
    )
    .await;
    assert!(messages(&inbox(&base, key(&bob), &cursor).await).is_empty());
    assert!(messages(&inbox(&base, key(&bob), "").await).is_empty());
    assert_eq!(state.store.social_inbox_rows_for_test(&removed), 0);

    // Leaving, between two pages.
    let left = fill("left", 51).await;
    let page = inbox(&base, key(&bob), "").await;
    let cursor = page["next_cursor"].as_str().unwrap().to_owned();
    call(
        &base,
        key(&bob),
        "DELETE",
        &format!("rooms/{left}/membership"),
        json!({}),
    )
    .await;
    assert!(messages(&inbox(&base, key(&bob), &cursor).await).is_empty());
    assert!(messages(&inbox(&base, key(&bob), "").await).is_empty());
    assert_eq!(state.store.social_inbox_rows_for_test(&left), 0);

    // The room destroyed, between two pages.
    let destroyed = fill("destroyed", 51).await;
    let page = inbox(&base, key(&bob), "").await;
    let cursor = page["next_cursor"].as_str().unwrap().to_owned();
    let (mut owner, _) = connect(&base, key(&alice), "alice-device").await;
    let destroy = Frame {
        id: Some("destroy".into()),
        reply_to: None,
        frame_type: FrameType::DestroyRoom,
        payload: json!({"room_id":destroyed}),
    };
    owner
        .send(tokio_tungstenite::tungstenite::Message::Text(
            destroy.to_line().unwrap().into(),
        ))
        .await
        .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while state.store.get_room(&destroyed).unwrap().is_some() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(messages(&inbox(&base, key(&bob), &cursor).await).is_empty());
    assert!(messages(&inbox(&base, key(&bob), "").await).is_empty());
    assert_eq!(state.store.social_inbox_rows_for_test(&destroyed), 0);

    // The read itself checks membership and the message: rows whose
    // membership or message went another way stay hidden.
    let kept = fill("kept", 2).await;
    assert_eq!(messages(&inbox(&base, key(&bob), "").await).len(), 2);
    state.store.social_drop_member_for_test(&kept, id(&bob));
    assert!(messages(&inbox(&base, key(&bob), "").await).is_empty());
    assert_eq!(state.store.social_inbox_rows_for_test(&kept), 2);
    for task in tasks {
        task.abort();
    }
}

/// Marks items read, unread or done, as the Mac does.
async fn mark(base: &str, key: &str, path: &str, body: Value) -> Vec<String> {
    call(base, key, "POST", &format!("inbox/{path}"), body).await["ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|id| id.as_str().unwrap().to_owned())
        .collect()
}

/// Each message item's ID with whether it is read, in the list's order.
fn read_states(page: &Value) -> Vec<(String, bool)> {
    messages(page)
        .iter()
        .map(|item| {
            (
                item["id"].as_str().unwrap().to_owned(),
                item["read"].as_bool().unwrap(),
            )
        })
        .collect()
}

#[tokio::test]
async fn only_the_person_marks_their_inbox_read_or_done() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7801", None).await;
    let bob = login(&base, "github", "7802", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (_, session) = start(&base, &mint, "main").await;
    let bot = call(
        &base,
        key(&alice),
        "POST",
        "agents",
        json!({"name":"Helper"}),
    )
    .await;
    let bot_key = bot["api_key"].as_str().unwrap().to_owned();
    let shared = call(&base, key(&bob), "POST", "rooms", json!({"name":"shared"})).await;
    let shared_id = shared["room_id"].as_str().unwrap().to_owned();
    add_person(&base, &bob, &shared_id, &alice, json!([])).await;
    let invite = "cguest_invite_for_inbox_marks";
    let guest_key = "csoc_guest_for_inbox_marks";
    state
        .store
        .create_social_guest_invite(&shared_id, key(&bob), invite)
        .unwrap();
    state
        .store
        .redeem_social_guest_invite(invite, guest_key)
        .unwrap();
    let (mut bob_socket, _) = connect(&base, key(&bob), "bob-device").await;
    frame(
        &mut bob_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    let sent = frame(
        &mut bob_socket,
        FrameType::SendMessage,
        json!({"room_id":shared_id,"content":"@alice look","mentions":[format!("account:{}", id(&alice))]}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    let item = messages(&inbox(&base, key(&alice), "").await)[0]["id"]
        .as_str()
        .unwrap()
        .to_owned();

    // A session token, a bot's key, a mint-only key and a guest key are each
    // refused, for read and for done, and change nothing.
    for (credential, refused) in [
        (token(&session), StatusCode::FORBIDDEN),
        (bot_key.as_str(), StatusCode::FORBIDDEN),
        (mint.as_str(), StatusCode::FORBIDDEN),
        (guest_key, StatusCode::UNAUTHORIZED),
    ] {
        for (path, body) in [
            ("inbox/read", json!({"ids":[item],"read":true})),
            ("inbox/done", json!({"ids":[item]})),
            ("inbox/done", json!({"ids":[item],"done":false})),
        ] {
            assert_eq!(
                status(&base, credential, "POST", path, body).await,
                refused,
                "{path} with {credential}"
            );
        }
    }
    assert_eq!(
        read_states(&inbox(&base, key(&alice), "").await),
        [(item.clone(), false)]
    );

    // More than 100 IDs, an ID that isn't text, no `read`, and a `done` that
    // isn't true or false are refused.
    let many: Vec<String> = (0..101).map(|n| format!("message.{n}")).collect();
    for (path, body) in [
        ("inbox/read", json!({"ids":many,"read":true})),
        ("inbox/done", json!({"ids":many})),
        ("inbox/done", json!({"ids":many,"done":false})),
        ("inbox/done", json!({"ids":[1]})),
        ("inbox/read", json!({"ids":[item]})),
        ("inbox/done", json!({"ids":[item],"done":"no"})),
        ("inbox/done", json!({"ids":[item],"done":null})),
    ] {
        assert_eq!(
            status(&base, key(&alice), "POST", path, body).await,
            StatusCode::BAD_REQUEST,
            "{path}"
        );
    }
    let hundred: Vec<String> = (0..99)
        .map(|n| format!("message.{n}"))
        .chain([item.clone()])
        .collect();
    assert_eq!(
        mark(
            &base,
            key(&alice),
            "read",
            json!({"ids":hundred,"read":true})
        )
        .await,
        [item],
        "100 IDs are taken, and IDs of no row are ignored"
    );
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn marking_an_item_changes_only_the_persons_own_row() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7811", None).await;
    let bob = login(&base, "github", "7812", None).await;
    befriend(&base, &alice, &bob).await;
    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap().to_owned();
    add_person(&base, &alice, &shared_id, &bob, json!([])).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;
    let (mut alice_socket, _) = connect(&base, key(&alice), "alice-device").await;
    frame(
        &mut alice_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    // Alice's session mentions them both, so one item ID names a row of each,
    // and Alice mentions Bob.
    say(
        &base,
        token(&session),
        &session_id,
        json!({"room_id":shared_id,"content":"both of you","message_id":"both","mentions":[format!("account:{}", id(&alice)),format!("account:{}", id(&bob))]}),
    )
    .await;
    let to_bob = frame(
        &mut alice_socket,
        FrameType::SendMessage,
        json!({"room_id":shared_id,"content":"@bob yours","message_id":"to-bob","mentions":[format!("account:{}", id(&bob))]}),
    )
    .await;
    assert_eq!(to_bob.frame_type, FrameType::Ok, "{to_bob:?}");
    assert_eq!(
        read_states(&inbox(&base, key(&alice), "").await),
        [("message.both".to_owned(), false)]
    );
    let bobs = || async { read_states(&inbox(&base, key(&bob), "").await) };
    let untouched = [
        ("message.to-bob".to_owned(), false),
        ("message.both".to_owned(), false),
    ];
    assert_eq!(bobs().await, untouched);

    // Alice sends both IDs, and an invitation's: only her row of "both"
    // changes, and Bob's rows stay as they were.
    let ids = json!(["message.both", "message.to-bob", "invitation.x"]);
    assert_eq!(
        mark(&base, key(&alice), "read", json!({"ids":ids,"read":true})).await,
        ["message.both"]
    );
    assert_eq!(bobs().await, untouched);
    assert_eq!(
        read_states(&inbox(&base, key(&alice), "").await),
        [("message.both".to_owned(), true)]
    );
    assert_eq!(
        mark(&base, key(&alice), "done", json!({"ids":ids})).await,
        ["message.both"]
    );
    assert_eq!(bobs().await, untouched);
    assert!(messages(&inbox(&base, key(&alice), "").await).is_empty());

    // Bob marks his row of "both" done too. Alice brings hers back with
    // `done: false`, as Undo does: it returns read, as she left it, and Bob's
    // stays done. A repeated request changes nothing new.
    assert_eq!(
        mark(&base, key(&bob), "done", json!({"ids":["message.both"]})).await,
        ["message.both"]
    );
    let undo = json!({"ids":ids,"done":false});
    assert_eq!(
        mark(&base, key(&alice), "done", undo.clone()).await,
        ["message.both"]
    );
    assert_eq!(
        read_states(&inbox(&base, key(&alice), "").await),
        [("message.both".to_owned(), true)]
    );
    assert_eq!(bobs().await, [("message.to-bob".to_owned(), false)]);
    assert!(mark(&base, key(&alice), "done", undo).await.is_empty());
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn done_rows_leave_the_list_while_the_cursor_still_pages() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7821", None).await;
    let bob = login(&base, "github", "7822", None).await;
    befriend(&base, &alice, &bob).await;
    let (_, mint) = mint_bot(&base, key(&alice), "Worker").await;
    let (session_id, session) = start(&base, &mint, "main").await;
    let made = call(&base, key(&alice), "POST", "rooms", json!({"name":"busy"})).await;
    let room_id = made["room_id"].as_str().unwrap().to_owned();
    add_person(&base, &alice, &room_id, &bob, json!([])).await;
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{room_id}/agents"),
        json!({"agent_ids":[session_id]}),
    )
    .await;
    for index in 0..55 {
        say(
            &base,
            token(&session),
            &session_id,
            json!({"room_id":room_id,"content":format!("busy {index}"),"message_id":format!("m{index}"),"mentions":[format!("account:{}", id(&bob))]}),
        )
        .await;
    }
    let page = inbox(&base, key(&bob), "").await;
    assert_eq!(messages(&page).len(), 50);
    let cursor = page["next_cursor"].as_str().unwrap().to_owned();
    assert!(messages(&page)
        .iter()
        .all(|item| item["read"] == json!(false)));

    // Done on both pages, after the first was read: the second page, by the
    // same cursor, leaves out its own done rows and nothing else.
    let done = json!(["message.m54", "message.m30", "message.m3", "message.m0"]);
    assert_eq!(
        mark(&base, key(&bob), "done", json!({"ids":done}))
            .await
            .len(),
        4
    );
    let second = inbox(&base, key(&bob), &cursor).await;
    let contents: Vec<&str> = messages(&second)
        .iter()
        .map(|item| item["content"].as_str().unwrap())
        .collect();
    assert_eq!(contents, ["busy 4", "busy 2", "busy 1"]);
    assert!(second["next_cursor"].is_null());

    // From the top, the done rows are gone and the rest still pages.
    let first = inbox(&base, key(&bob), "").await;
    assert_eq!(messages(&first)[0]["content"], "busy 53");
    assert_eq!(messages(&first).len(), 50);
    let rest = inbox(&base, key(&bob), first["next_cursor"].as_str().unwrap()).await;
    assert_eq!(messages(&first).len() + messages(&rest).len(), 51);
    assert!(rest["next_cursor"].is_null());
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_repeated_mark_changes_nothing_new() {
    let (_state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7831", None).await;
    let bob = login(&base, "github", "7832", None).await;
    befriend(&base, &alice, &bob).await;
    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap().to_owned();
    add_person(&base, &alice, &shared_id, &bob, json!([])).await;
    let (mut bob_socket, _) = connect(&base, key(&bob), "bob-device").await;
    frame(
        &mut bob_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    let send = |message: &'static str| json!({"room_id":shared_id,"content":message,"message_id":message,"mentions":[format!("account:{}", id(&alice))]});
    for message in ["one", "two"] {
        let sent = frame(&mut bob_socket, FrameType::SendMessage, send(message)).await;
        assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    }
    let one = json!({"ids":["message.one"],"read":true});
    assert_eq!(
        mark(&base, key(&alice), "read", one.clone()).await,
        ["message.one"]
    );
    assert!(mark(&base, key(&alice), "read", one).await.is_empty());
    let unread = json!({"ids":["message.one"],"read":false});
    assert_eq!(
        mark(&base, key(&alice), "read", unread.clone()).await,
        ["message.one"]
    );
    assert!(mark(&base, key(&alice), "read", unread).await.is_empty());

    // Clear all sends the IDs it showed. A mention that came after, and a
    // retry of the same request, leave the newer item in the list.
    let shown = json!({"ids":["message.two","message.one"]});
    assert_eq!(
        mark(&base, key(&alice), "done", shown.clone()).await,
        ["message.two", "message.one"]
    );
    let sent = frame(&mut bob_socket, FrameType::SendMessage, send("three")).await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    assert!(mark(&base, key(&alice), "done", shown).await.is_empty());
    assert_eq!(
        read_states(&inbox(&base, key(&alice), "").await),
        [("message.three".to_owned(), false)]
    );
    // A done row can't be read again, so it isn't reported as changed.
    assert!(mark(
        &base,
        key(&alice),
        "read",
        json!({"ids":["message.one"],"read":true})
    )
    .await
    .is_empty());
    for task in tasks {
        task.abort();
    }
}

#[tokio::test]
async fn a_person_removes_their_own_session_from_a_room_they_do_not_own() {
    let (_state, base, tasks) = fixture().await;
    let patrick = login(&base, "github", "7801", None).await;
    let chad = login(&base, "github", "7802", None).await;
    let dana = login(&base, "github", "7803", None).await;
    befriend(&base, &patrick, &chad).await;
    befriend(&base, &patrick, &dana).await;
    let (_, mint) = mint_bot(&base, key(&chad), "Chad bot").await;
    let (session_id, session) = start(&base, &mint, "review").await;
    let room = call(
        &base,
        key(&patrick),
        "POST",
        "rooms",
        json!({"name":"patrick-room"}),
    )
    .await;
    let room_id = room["room_id"].as_str().unwrap();
    add_person(&base, &patrick, room_id, &chad, json!([session_id])).await;
    add_person(&base, &patrick, room_id, &dana, json!([])).await;
    let removal = format!("rooms/{room_id}/agents/{session_id}");
    let admitted = |rooms: &Value| {
        rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .any(|room| room["room_id"] == room_id)
    };
    let session_rooms = format!("sessions/{session_id}/rooms");
    assert!(admitted(
        &call(&base, token(&session), "GET", &session_rooms, json!({})).await
    ));

    // Another member who owns neither the room nor the session cannot.
    assert_eq!(
        status(&base, key(&dana), "DELETE", &removal, json!({})).await,
        StatusCode::NOT_FOUND
    );
    assert!(admitted(
        &call(&base, token(&session), "GET", &session_rooms, json!({})).await
    ));
    // The session's owner can.
    call(&base, key(&chad), "DELETE", &removal, json!({})).await;
    assert!(!admitted(
        &call(&base, token(&session), "GET", &session_rooms, json!({})).await
    ));
    let participants = call(
        &base,
        key(&patrick),
        "GET",
        &format!("rooms/{room_id}/participants"),
        json!({}),
    )
    .await;
    assert!(!participants.to_string().contains(&session_id));
    for task in tasks {
        task.abort();
    }
}

/// The reply of a route the apps call. When `COWCHAT_CONTRACT_FIXTURES_DIR` is
/// set, the reply's bytes are also written there as `file`, which CowchatKit's
/// `testServerContractFixturesDecode` reads (`scripts/test-social-contract.sh`).
async fn recorded(
    base: &str,
    key: &str,
    method: &str,
    path: &str,
    body: Value,
    file: &str,
) -> Value {
    let response = reqwest::Client::new()
        .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
        .header("x-cowchat-key", key)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.bytes().await.unwrap();
    assert_eq!(
        status,
        StatusCode::OK,
        "{path}: {}",
        String::from_utf8_lossy(&bytes)
    );
    if let Some(folder) =
        std::env::var_os("COWCHAT_CONTRACT_FIXTURES_DIR").filter(|folder| !folder.is_empty())
    {
        std::fs::write(std::path::Path::new(&folder).join(file), &bytes).unwrap();
    }
    serde_json::from_slice(&bytes).unwrap()
}

#[tokio::test]
async fn the_routes_the_apps_call_reply_in_the_contract_shape() {
    let (state, base, tasks) = fixture().await;
    let alice = login(&base, "github", "7901", None).await;
    let bob = login(&base, "github", "7902", None).await;
    befriend(&base, &alice, &bob).await;

    // Setup, then the hooks' key for the setup's bot, as the Mac makes them.
    call(
        &base,
        key(&alice),
        "POST",
        "setup",
        json!({"display_name":"Alice Example"}),
    )
    .await;
    let setup = recorded(&base, key(&alice), "GET", "setup", json!({}), "setup.json").await;
    let bot = setup["setup"]["agent_id"].as_str().unwrap();
    let credential = recorded(
        &base,
        key(&alice),
        "POST",
        &format!("agents/{bot}/credentials"),
        json!({"mint_only":true}),
        "credential-create.json",
    )
    .await;
    assert!(is_rfc3339(&credential["expires_at"]), "{credential}");
    let mint = credential["api_key"].as_str().unwrap();

    // One live session and one that has ended.
    let (live_id, live) = start(&base, mint, "pmandia/contract").await;
    let (ended_id, ended) = start(&base, mint, "pmandia/finished").await;
    let choice = json!({"mode":"roundup","roundup_minutes":60});
    let saved = call(
        &base,
        key(&alice),
        "PUT",
        &format!("sessions/{live_id}/wake"),
        choice.clone(),
    )
    .await;
    call(
        &base,
        token(&live),
        "POST",
        &format!("sessions/{live_id}/heartbeat"),
        json!({"wake_version":1}),
    )
    .await;
    call(
        &base,
        token(&ended),
        "POST",
        &format!("sessions/{ended_id}/end"),
        json!({}),
    )
    .await;

    // A renewed key takes the sessions over.
    let renewed = call(
        &base,
        key(&alice),
        "POST",
        &format!("agents/{bot}/credentials"),
        json!({"mint_only":true}),
    )
    .await;
    recorded(
        &base,
        key(&alice),
        "POST",
        "credentials/handover",
        json!({"from":mint,"to":renewed["api_key"]}),
        "credential-handover.json",
    )
    .await;

    // A team that shares Alice's sessions, one with a pull request.
    let team_room = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"Cowboy","kind":"team"}),
    )
    .await;
    add_person(&base, &alice, room(&team_room), &bob, json!([])).await;
    let (_, bob_mint) = mint_bot(&base, key(&bob), "Bob bot").await;
    let (private_id, _) = start(&base, &bob_mint, "private").await;
    call(
        &base,
        key(&alice),
        "PUT",
        "team/sharing",
        json!({"sharing":true}),
    )
    .await;
    say(
        &base,
        token(&live),
        &live_id,
        json!({"room_id":room(&live),"content":"ready","metadata":{"pull_request":{
            "repository":"cowboyinc/cowchat","number":91,"title":"Finished work",
            "address":"https://github.com/cowboyinc/cowchat/pull/91"}}}),
    )
    .await;

    // A shared room with the live session admitted, and Bob invited in.
    let shared = call(
        &base,
        key(&alice),
        "POST",
        "rooms",
        json!({"name":"shared"}),
    )
    .await;
    let shared_id = shared["room_id"].as_str().unwrap();
    call(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/agents"),
        json!({"agent_ids":[live_id]}),
    )
    .await;
    let invitation = recorded(
        &base,
        key(&alice),
        "POST",
        &format!("rooms/{shared_id}/invitations"),
        json!({"friend_id":id(&bob)}),
        "invitation-create.json",
    )
    .await;
    assert_eq!(invitation["ok"], true);
    call(
        &base,
        key(&bob),
        "POST",
        &format!(
            "room-invitations/{}/accept",
            invitation["id"].as_str().unwrap()
        ),
        json!({"agent_ids":[]}),
    )
    .await;
    let participants = recorded(
        &base,
        key(&alice),
        "GET",
        &format!("rooms/{shared_id}/participants"),
        json!({}),
        "participants.json",
    )
    .await;
    let visible = &participants["session_wakes"][&live_id];
    assert_eq!(visible["harness"], "claude");
    assert_eq!(visible["wake"], saved["wake"]);
    assert_wake(visible, &choice, "owner", true);
    assert!(!invitation.to_string().contains("wake"));
    assert!(
        participants["agents"]
            .as_array()
            .unwrap()
            .iter()
            .any(|agent| agent["id"] == live_id),
        "{participants}"
    );

    // Alice's Inbox: Bob's invitation to his room, his mention of her, and a
    // message her session marked for her.
    call(
        &base,
        key(&bob),
        "POST",
        "rooms",
        json!({"name":"bob-room","friend_id":id(&alice)}),
    )
    .await;
    let (mut bob_socket, _) = connect(&base, key(&bob), "bob-device").await;
    frame(
        &mut bob_socket,
        FrameType::JoinRoom,
        json!({"room_id":shared_id}),
    )
    .await;
    let sent = frame(
        &mut bob_socket,
        FrameType::SendMessage,
        json!({"room_id":shared_id,"content":"@alice look","mentions":[format!("account:{}", id(&alice))]}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok, "{sent:?}");
    say(
        &base,
        token(&live),
        &live_id,
        json!({"room_id":room(&live),"content":"marked","metadata":{"display_external":true}}),
    )
    .await;
    let first = call(&base, key(&alice), "GET", "inbox", json!({})).await;
    let mention = first["items"][2]["id"].as_str().unwrap().to_owned();
    let marked = first["items"][1]["id"].as_str().unwrap().to_owned();
    let read = recorded(
        &base,
        key(&alice),
        "POST",
        "inbox/read",
        json!({"ids":[mention],"read":true}),
        "inbox-read.json",
    )
    .await;
    assert_eq!(read["ids"], json!([mention]));
    let inbox = recorded(&base, key(&alice), "GET", "inbox", json!({}), "inbox.json").await;
    let kinds: Vec<(&str, &Value)> = inbox["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| (item["kind"].as_str().unwrap(), &item["read"]))
        .collect();
    assert_eq!(
        kinds,
        [
            ("invitation", &Value::Null),
            ("marked", &json!(false)),
            ("mention", &json!(true))
        ],
        "{inbox}"
    );
    let done = recorded(
        &base,
        key(&alice),
        "POST",
        "inbox/done",
        json!({"ids":[marked]}),
        "inbox-done.json",
    )
    .await;
    assert_eq!(done["ids"], json!([marked]));
    let undone = recorded(
        &base,
        key(&alice),
        "POST",
        "inbox/done",
        json!({"ids":[marked],"done":false}),
        "inbox-undone.json",
    )
    .await;
    assert_eq!(undone["ids"], json!([marked]));

    let team = recorded(&base, key(&alice), "GET", "team", json!({}), "team.json").await;
    assert_eq!(team["people"][0]["sessions"][0]["id"], live_id, "{team}");
    assert_eq!(
        team["people"][0]["sessions"][0]["room"]["room_id"],
        room(&live)
    );
    assert_eq!(
        team["people"][0]["sessions"][0]["pull_request"]["number"],
        91
    );
    let peer = call(&base, key(&bob), "GET", "team", json!({})).await;
    assert_eq!(team["sharing"], true);
    assert_eq!(peer["sharing"], false);
    for reply in [&team, &peer] {
        assert_eq!(reply["people"].as_array().unwrap().len(), 1);
        assert_eq!(reply["people"][0]["account"]["id"], id(&alice));
        assert!(!reply.to_string().contains(&private_id));
        let sessions = reply["people"][0]["sessions"].as_array().unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0]["id"], live_id);
        assert_eq!(sessions[0]["wake"], saved["wake"]);
        assert_wake(&sessions[0], &choice, "owner", true);
    }
    let private = &peer["people"][0]["sessions"][0];
    for field in ["room", "pull_request", "pull_request_at", "repository"] {
        assert!(private[field].is_null(), "{field}");
    }
    state.store.social_age_wake_for_test(&live_id);
    let stale = call(&base, key(&bob), "GET", "team", json!({})).await;
    assert_wake(&stale["people"][0]["sessions"][0], &choice, "owner", false);

    let rooms = recorded(&base, key(&alice), "GET", "rooms", json!({}), "rooms.json").await;
    let session = |id: &str| {
        rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .find(|room| room["session"]["agent_id"] == id)
            .unwrap_or_else(|| panic!("{id} is not listed: {rooms}"))["session"]
            .clone()
    };
    assert!(session(&live_id)["ended_at"].is_null());
    assert!(is_rfc3339(&session(&ended_id)["ended_at"]));
    for task in tasks {
        task.abort();
    }
}

/// Reads `socket` until a frame of `kind` arrives.
async fn event(socket: &mut Socket, kind: FrameType) -> Frame {
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        loop {
            if let Some(Ok(tokio_tungstenite::tungstenite::Message::Text(text))) =
                socket.next().await
            {
                let frame = Frame::from_line(&text).unwrap();
                if frame.frame_type == kind {
                    break frame;
                }
            }
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn another_persons_session_is_stamped_alike_on_messages_thinking_and_decisions() {
    let (state, base, tasks) = fixture().await;
    let chad = login(&base, "github", "7701", None).await;
    let ryan = login(&base, "github", "7702", None).await;
    befriend(&base, &chad, &ryan).await;
    let (_, mint) = mint_bot(&base, key(&ryan), "Ryan bot").await;
    let (session_id, session) = start(&base, &mint, "sidebar-search").await;
    let room = call(
        &base,
        key(&chad),
        "POST",
        "rooms",
        json!({"name":"planning"}),
    )
    .await;
    let room_id = room["room_id"].as_str().unwrap();
    add_person(&base, &chad, room_id, &ryan, json!([session_id])).await;

    // Chad has the room open.
    let (mut chads, ok) = connect(&base, key(&chad), "chad-mac").await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let joined = frame(&mut chads, FrameType::JoinRoom, json!({"room_id":room_id})).await;
    assert_eq!(joined.frame_type, FrameType::Ok, "{joined:?}");

    // Ryan's session says something, thinks, and decides as the room's leader.
    let (mut ryans, ok) = session_socket(&base, token(&session), &session_id).await;
    assert_eq!(ok.frame_type, FrameType::Ok, "{ok:?}");
    let joined = frame(&mut ryans, FrameType::JoinRoom, json!({"room_id":room_id})).await;
    assert_eq!(joined.frame_type, FrameType::Ok, "{joined:?}");
    let said = frame(
        &mut ryans,
        FrameType::SendMessage,
        json!({"room_id":room_id,"content":"Search is in review."}),
    )
    .await;
    assert_eq!(said.frame_type, FrameType::Ok, "{said:?}");
    let stamps = |metadata: &Value| {
        ["sender_kind", "sender_account_id", "sender_harness"].map(|field| metadata[field].clone())
    };
    let expected = stamps(&said.payload["metadata"]);
    assert_eq!(
        expected,
        [json!("agent"), json!(id(&ryan)), json!("claude")]
    );
    let thought = frame(
        &mut ryans,
        FrameType::Thinking,
        json!({"room_id":room_id,"content":"Checking the review."}),
    )
    .await;
    assert_eq!(thought.frame_type, FrameType::Ok, "{thought:?}");
    assert_eq!(stamps(&thought.payload["metadata"]), expected);
    state
        .vote_mgr
        .room_leaders
        .insert(room_id.to_owned(), session_id.clone());
    let decided = frame(
        &mut ryans,
        FrameType::Decision,
        json!({"room_id":room_id,"content":"Ship it Thursday."}),
    )
    .await;
    assert_eq!(decided.frame_type, FrameType::Ok, "{decided:?}");

    // Chad sees the decision live, and reads all three back, with the stamps
    // of Ryan's session's ordinary message.
    let made = event(&mut chads, FrameType::DecisionMade).await;
    assert_eq!(stamps(&made.payload["metadata"]), expected, "{made:?}");
    let history = frame(
        &mut chads,
        FrameType::GetHistory,
        json!({"room_id":room_id,"limit":10}),
    )
    .await;
    let messages = history.payload["messages"].as_array().unwrap();
    assert_eq!(messages.len(), 3, "{history:?}");
    for message in messages {
        assert_eq!(stamps(&message["metadata"]), expected, "{message}");
    }
    for task in tasks {
        task.abort();
    }
}
