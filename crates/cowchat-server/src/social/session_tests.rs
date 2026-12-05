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

#[allow(dead_code)]
async fn unused(_: &mut Socket) {}
