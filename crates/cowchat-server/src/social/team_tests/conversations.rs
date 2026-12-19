use super::*;
use crate::social::tests::Socket;
use futures::StreamExt;
use std::time::Duration;

struct Pair {
    base: String,
    state: AppState,
    owner: Value,
    requester: Value,
    team: String,
    bot: Value,
    session: String,
    token: String,
    private: String,
}

impl Pair {
    async fn new() -> Self {
        let (base, state) = serve(true).await;
        let owner = work(&base, "owner").await;
        let requester = work(&base, "requester").await;
        let team = create(&base, &owner).await;
        share(&base, &owner).await;
        let bot = call(
            &base,
            key(&owner),
            "POST",
            "agents",
            json!({"name":"Worker"}),
        )
        .await;
        let session = format!("session:{}", uuid::Uuid::new_v4());
        let started = start(&base, &bot, &session).await;
        Self {
            base,
            state,
            owner,
            requester,
            team,
            bot,
            session,
            token: started["session_token"].as_str().unwrap().into(),
            private: started["room_id"].as_str().unwrap().into(),
        }
    }

    fn path(&self) -> String {
        format!("team/sessions/{}/conversation", self.session)
    }

    async fn ask(&self) -> Value {
        call(
            &self.base,
            key(&self.requester),
            "POST",
            &self.path(),
            json!({}),
        )
        .await
    }

    async fn request(&self) -> String {
        let reply = self.ask().await;
        assert_eq!(reply["kind"], "conversation");
        assert_eq!(reply["owner_id"], id(&self.owner));
        assert_eq!(
            reply["conversation"],
            json!({
                "team_id":self.team,"requester_id":id(&self.requester),
                "session_id":self.session,"state":"requested",
                "session_folder":"Demo Project","session_branch":"main",
                "session_harness":"codex","session_ended":false
            })
        );
        assert!(reply["session"].is_null());
        let room = reply["room_id"].as_str().unwrap();
        assert_ne!(room, self.private);
        assert_eq!(self.ask().await, reply);
        room.to_owned()
    }

    async fn approve(&self, room: &str) {
        let result = call(
            &self.base,
            key(&self.owner),
            "POST",
            &format!("rooms/{room}/agents"),
            json!({"agent_ids":[self.session]}),
        )
        .await;
        assert_eq!(result, json!({"ok":true}));
    }

    async fn inbox(&self, person: &Value) -> Value {
        call(&self.base, key(person), "GET", "inbox", json!({})).await["items"].take()
    }

    async fn joined(&self, person: &Value, room: &str, device: &str) -> Socket {
        let (mut socket, registered) = connect(&self.base, key(person), device).await;
        assert_eq!(registered.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut socket, FrameType::JoinRoom, json!({"room_id":room}))
                .await
                .frame_type,
            FrameType::Ok
        );
        socket
    }

    async fn listener(&self) -> cowchat_client::CowchatClient {
        cowchat_client::CowchatClient::connect_ws(
            &format!("{}/ws", self.base.replacen("http", "ws", 1)),
            &self.token,
            "Build agent",
            Some(&self.session),
            vec![format!(
                "cowchat.session.v1:{}",
                json!({"harness":"codex","folder":"Demo Project","branch":"main"})
            )],
        )
        .await
        .unwrap()
    }

    async fn fresh_after(&self, old: &str) -> String {
        self.state.store.assert_conversation_gone(old);
        let new = self.request().await;
        assert_ne!(old, new);
        assert!(self
            .state
            .store
            .get_history(&new, 100, None)
            .unwrap()
            .is_empty());
        assert_eq!(
            self.state.store.social_room_access(&new, &self.token),
            Some(false)
        );
        let items = self.inbox(&self.owner).await;
        assert_eq!(items.as_array().unwrap().len(), 1);
        assert_eq!(items[0]["room_id"], new);
        new
    }
}

async fn start(base: &str, bot: &Value, session: &str) -> Value {
    call(
        base,
        bot["api_key"].as_str().unwrap(),
        "POST",
        "sessions",
        json!({"id":session,"name":"Build agent","harness":"codex","folder":"Demo Project",
               "branch":"main","reads_admitted_seq":true}),
    )
    .await
}

async fn event(socket: &mut Socket, kind: FrameType) -> Frame {
    tokio::time::timeout(Duration::from_secs(3), async {
        while let Some(Ok(message)) = socket.next().await {
            if !message.is_text() {
                continue;
            }
            let frame = Frame::from_line(message.to_text().unwrap()).unwrap();
            if frame.frame_type == kind {
                return frame;
            }
        }
        panic!("socket closed before {kind:?}");
    })
    .await
    .unwrap()
}

async fn destroyed(socket: &mut Socket, room: &str) {
    let notice = event(socket, FrameType::RoomDestroyed).await;
    assert_eq!(notice.payload, json!({"room_id":room}));
}

async fn listener_saw_destruction(
    events: &mut tokio::sync::broadcast::Receiver<cowchat_client::Event>,
    room: &str,
) {
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let event = events.recv().await.unwrap().frame;
            if event.frame_type == FrameType::RoomDestroyed {
                assert_eq!(event.payload["room_id"], room);
                return;
            }
        }
    })
    .await
    .expect("the session did not hear that its room ended");
}

#[tokio::test]
async fn renewing_after_device_expiry_keeps_the_membership_until_a_real_domain_lapse() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    pair.approve(&room).await;
    let store = &pair.state.store;
    let owner = id(&pair.owner);
    store.execute_batch_for_test("UPDATE social_team_members SET joined_at=1 WHERE role='admin'");
    store.social_expire_credential_for_test(key(&pair.owner));
    store.social_age_domain_for_test(owner, "example.test", 31);
    sweep_sessions(&pair.state);
    let renewed = work(&pair.base, "owner").await;
    let current = page(&pair.base, &renewed).await;
    assert_eq!(current["team"]["role"], "admin");
    assert_eq!(current["sharing"], true);
    assert_eq!(store.social_joined_at_for_test(&pair.team, owner), Some(1));
    assert_eq!(pair.ask().await["room_id"], room);

    store.social_age_domain_for_test(owner, "example.test", 44);
    exchange(
        &pair.base,
        OAuthIntent::Verify(key(&renewed)),
        &[("login", "owner"), ("hd", "example.test")],
    )
    .await;
    let verified = page(&pair.base, &renewed).await;
    assert_eq!(verified["team"]["role"], "admin");
    assert_eq!(verified["sharing"], true);
    assert_eq!(store.social_joined_at_for_test(&pair.team, owner), Some(1));
    let kept = pair.ask().await;
    assert_eq!(kept["room_id"], room);
    assert_eq!(kept["conversation"]["state"], "approved");
    assert!(store.conversation_has_admission(&room));

    store.social_age_domain_for_test(owner, "example.test", 46);
    sweep_sessions(&pair.state);
    assert_eq!(store.social_joined_at_for_test(&pair.team, owner), None);
    assert_eq!(
        page(&pair.base, &pair.requester).await["team"]["role"],
        "admin"
    );
    store.assert_conversation_gone(&room);
}

#[tokio::test]
async fn requests_and_conversations_distinguish_same_named_sessions_on_different_branches() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let mut opened = Vec::new();
    for branch in ["feature/one", "feature/two"] {
        let session = format!("session:{}", uuid::Uuid::new_v4());
        call(
            base,
            pair.bot["api_key"].as_str().unwrap(),
            "POST",
            "sessions",
            json!({"id":session,"name":"Claude · Demo Project","harness":"claude",
                   "folder":"Demo Project","branch":branch,"reads_admitted_seq":true}),
        )
        .await;
        let room = call(
            base,
            key(&pair.requester),
            "POST",
            &format!("team/sessions/{session}/conversation"),
            json!({}),
        )
        .await;
        opened.push((branch, session, room));
    }
    let inbox = pair.inbox(&pair.owner).await;
    let listed = call(base, key(&pair.owner), "GET", "rooms", json!({})).await;
    for (branch, session, room) in opened {
        let item = inbox
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["session_id"] == session)
            .unwrap();
        assert_eq!(item["session_name"], "Claude · Demo Project");
        assert_eq!(item["room_id"], room["room_id"]);
        assert!(listed["rooms"].as_array().unwrap().contains(&room));
        for object in [item, &room["conversation"]] {
            assert_eq!(object["session_folder"], "Demo Project");
            assert_eq!(object["session_branch"], branch);
            assert_eq!(object["session_harness"], "claude-code");
            assert_eq!(object["session_ended"], false);
        }
    }
}

#[tokio::test]
async fn only_a_teammate_can_request_a_shared_live_session_that_reads_admitted_seq() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let personal = sign_in(base, &[("login", "personal")]).await;
    let owner = key(&pair.owner);
    let requester = key(&pair.requester);
    for who in [owner, key(&personal)] {
        refused(
            base,
            who,
            "POST",
            &pair.path(),
            json!({}),
            StatusCode::NOT_FOUND,
        )
        .await;
    }
    refused(
        base,
        &pair.token,
        "POST",
        &pair.path(),
        json!({}),
        StatusCode::FORBIDDEN,
    )
    .await;
    refused(
        base,
        requester,
        "POST",
        &pair.path(),
        json!({"team_id":"other"}),
        StatusCode::NOT_FOUND,
    )
    .await;
    refused(
        base,
        requester,
        "POST",
        "rooms",
        json!({"kind":"conversation","name":"shortcut"}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    let team = page(base, &pair.requester).await;
    let offered = &team["people"][0]["sessions"][0];
    assert_eq!(offered["id"], pair.session);
    assert_eq!(offered["reads_admitted_seq"], true);
    assert_eq!(offered["harness"], "codex");
    assert!(offered["room"].is_null());
    call(base, owner, "PUT", "team/sharing", json!({"sharing":false})).await;
    refused(
        base,
        requester,
        "POST",
        &pair.path(),
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    share(base, &pair.owner).await;

    // A 0.9.16 start has no declaration. A newer listener can take over
    // this same session, and an old heartbeat must withdraw support again.
    let (old, token, _) = team_session(base, owner, "Legacy").await;
    let path = format!("team/sessions/{old}/conversation");
    for beat in [None, Some(true), Some(false)] {
        if let Some(supported) = beat {
            let body = if supported {
                json!({"reads_admitted_seq":true,"wake_version":1})
            } else {
                json!({})
            };
            call(
                base,
                &token,
                "POST",
                &format!("sessions/{old}/heartbeat"),
                body,
            )
            .await;
        }
        let team = page(base, &pair.requester).await;
        let session = team["people"][0]["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == old)
            .unwrap();
        assert_eq!(session["reads_admitted_seq"], beat == Some(true));
        assert_eq!(session["harness"], "claude-code");
        if beat == Some(true) {
            call(base, requester, "POST", &path, json!({"team_id":pair.team})).await;
        } else {
            refused(
                base,
                requester,
                "POST",
                &path,
                json!({}),
                StatusCode::NOT_FOUND,
            )
            .await;
        }
    }
    let pending = &pair.inbox(&pair.owner).await[0];
    refused(
        base,
        owner,
        "POST",
        &format!("rooms/{}/agents", pending["room_id"].as_str().unwrap()),
        json!({"agent_ids":[old]}),
        StatusCode::FORBIDDEN,
    )
    .await;
}

#[tokio::test]
async fn ending_a_session_marks_its_request_and_prevents_approval() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let owner = key(&pair.owner);
    let requester = key(&pair.requester);
    let room = pair.request().await;
    call(
        base,
        owner,
        "POST",
        &format!("sessions/{}/end", pair.session),
        json!({}),
    )
    .await;
    refused(
        base,
        requester,
        "POST",
        &pair.path(),
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    let ended = refused(
        base,
        owner,
        "POST",
        &format!("rooms/{room}/agents"),
        json!({"agent_ids":[pair.session]}),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(ended["error"], "session has ended");
    assert!(!pair.state.store.conversation_has_admission(&room));
    let listed = call(base, requester, "GET", "rooms", json!({})).await;
    let conversation = &listed["rooms"][0]["conversation"];
    assert_eq!(conversation["state"], "requested");
    assert_eq!(conversation["session_ended"], true);
}

#[tokio::test]
async fn an_ended_sessions_request_leaves_the_owners_inbox() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let room = pair.request().await;
    let listed = |items: &Value| {
        items
            .as_array()
            .unwrap()
            .iter()
            .any(|i| i["id"] == format!("conversation_request.{room}"))
    };
    assert!(listed(&pair.inbox(&pair.owner).await));
    call(
        base,
        key(&pair.owner),
        "POST",
        &format!("sessions/{}/end", pair.session),
        json!({}),
    )
    .await;
    assert_eq!(pair.inbox(&pair.owner).await, json!([]));
}

#[tokio::test]
async fn only_the_owner_can_approve_one_requested_session_and_the_first_mention_reaches_it() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let owner = key(&pair.owner);
    let requester = key(&pair.requester);
    let room = pair.request().await;
    let inbox = pair.inbox(&pair.owner).await;
    assert_eq!(inbox.as_array().unwrap().len(), 1);
    let item = &inbox[0];
    assert_eq!(item["kind"], "conversation_request");
    assert_eq!(item["id"], format!("conversation_request.{room}"));
    assert_eq!(item["room_id"], room);
    assert_eq!(item["session_id"], pair.session);
    assert_eq!(item["session_name"], "Build agent");
    assert_eq!(
        item["content"],
        format!(
            "@{} wants to talk to Build agent",
            pair.requester["account"]["handle"].as_str().unwrap()
        )
    );
    assert_eq!(item["sender"]["account"], pair.requester["account"]);
    assert_eq!(pair.inbox(&pair.requester).await, json!([]));
    let people = call(
        base,
        requester,
        "GET",
        &format!("rooms/{room}/participants"),
        json!({}),
    )
    .await;
    assert_eq!(people["members"].as_array().unwrap().len(), 2);
    assert_eq!(people["agents"], json!([]));
    let before = call(base, requester, "GET", "rooms", json!({})).await;
    assert_eq!(before["rooms"], json!([pair.ask().await]));
    let mut human = pair
        .joined(&pair.requester, &room, "requester-device")
        .await;
    let mut owning = pair.joined(&pair.owner, &room, "owner-device").await;
    for socket in [&mut human, &mut owning] {
        for kind in [FrameType::SendMessage, FrameType::Thinking] {
            let rejected = frame(socket, kind, json!({"room_id":room,"content":"too soon"})).await;
            assert_eq!(rejected.payload["code"], "access_denied", "{rejected:?}");
        }
    }
    let messages = format!("sessions/{}/messages", pair.session);
    for who in [owner, requester, &pair.token] {
        refused(
            base,
            who,
            "POST",
            &messages,
            json!({"room_id":room,"content":"too soon"}),
            StatusCode::NOT_FOUND,
        )
        .await;
    }
    assert_eq!(pair.state.store.room_tip(&room).unwrap(), 0);
    let (other, _, _) = team_session(base, owner, "Second").await;
    let (their_own, _, _) = team_session(base, requester, "Other").await;
    let approve = format!("rooms/{room}/agents");
    for (who, ids) in [
        (owner, json!([])),
        (owner, json!([other])),
        (owner, json!([pair.bot["agent"]["id"]])),
        (owner, json!([pair.session, other])),
        (owner, json!([pair.session, pair.session])),
        (requester, json!([pair.session])),
        (requester, json!([their_own])),
        (&pair.token, json!([pair.session])),
        (pair.bot["api_key"].as_str().unwrap(), json!([pair.session])),
    ] {
        refused(
            base,
            who,
            "POST",
            &approve,
            json!({"agent_ids":ids}),
            StatusCode::FORBIDDEN,
        )
        .await;
    }
    assert_eq!(
        pair.state.store.social_room_access(&room, &pair.token),
        Some(false)
    );
    let client = pair.listener().await;
    assert!(client.join_room(&room).await.is_err());
    let mut events = client.subscribe();
    pair.approve(&room).await;
    let sent = frame(
        &mut human,
        FrameType::SendMessage,
        json!({"room_id":room,"content":"first mention","mentions":[pair.session]}),
    )
    .await;
    assert_eq!(sent.payload["seq"], 1, "{sent:?}");
    assert_eq!(
        sent.payload["metadata"]["sender_account_id"],
        id(&pair.requester)
    );
    let event = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let frame = events.recv().await.unwrap().frame;
            if frame.frame_type == FrameType::RoomApproved {
                break frame.payload;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(
        event,
        json!({"room_id":room,"agent_id":pair.session,"admitted_seq":0})
    );
    client.join_room(&room).await.unwrap();
    let first = client
        .wait_for_message(&room, 3, Some(0))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(first.content, "first mention");
    assert_eq!(first.metadata["mentions"], json!([pair.session]));
    let session_rooms = call(
        base,
        &pair.token,
        "GET",
        &format!("sessions/{}/rooms", pair.session),
        json!({}),
    )
    .await;
    let listed = session_rooms["rooms"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["room_id"] == room)
        .unwrap();
    assert_eq!(listed["kind"], "conversation");
    assert_eq!(listed["admitted_seq"], 0);
    assert_eq!(pair.inbox(&pair.owner).await, json!([]));
    let again = pair.ask().await;
    assert_eq!(again["room_id"], room);
    assert_eq!(again["conversation"]["state"], "approved");
    let rooms = call(base, requester, "GET", "rooms", json!({})).await;
    assert!(rooms["rooms"].as_array().unwrap().contains(&again));
    assert!(!rooms.to_string().contains(&pair.private));
    refused(
        base,
        owner,
        "POST",
        &approve,
        json!({"agent_ids":[pair.session]}),
        StatusCode::FORBIDDEN,
    )
    .await;
    refused(
        base,
        owner,
        "POST",
        &format!("rooms/{room}/conversation/decline"),
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    call(
        base,
        &pair.token,
        "POST",
        &messages,
        json!({"room_id":room,"content":"answer"}),
    )
    .await;
    assert_eq!(pair.state.store.room_tip(&room).unwrap(), 2);
    for kind in [FrameType::JoinRoom, FrameType::GetHistory] {
        assert_eq!(
            frame(&mut human, kind, json!({"room_id":pair.private}))
                .await
                .frame_type,
            FrameType::Error
        );
    }
    assert_eq!(
        pair.state
            .store
            .social_room_access(&pair.private, requester),
        Some(false)
    );
}

#[tokio::test]
async fn switching_rooms_keeps_the_conversation_and_neither_person_can_change_it() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let room = pair.request().await;
    let friend = work(base, "friend").await;
    let (other, other_token, _) = team_session(base, key(&pair.owner), "Other").await;
    // Both people have a real friend they could invite to an ordinary room.
    for person in [&pair.owner, &pair.requester] {
        let req = call(
            base,
            key(person),
            "POST",
            "friend-requests",
            json!({"handle":friend["account"]["handle"]}),
        )
        .await;
        call(
            base,
            key(&friend),
            "POST",
            &format!(
                "friend-requests/{}/accept",
                req["request"]["id"].as_str().unwrap()
            ),
            json!({}),
        )
        .await;
    }
    for approved in [false, true] {
        if approved {
            pair.approve(&room).await;
        }
        for person in [&pair.owner, &pair.requester] {
            let device = key(person);
            for (method, subpath, body, expected) in [
                (
                    "POST",
                    "invitations".to_owned(),
                    json!({"friend_id":id(&friend)}),
                    StatusCode::NOT_FOUND,
                ),
                (
                    "POST",
                    "agents".into(),
                    json!({"agent_ids":[other]}),
                    StatusCode::FORBIDDEN,
                ),
                (
                    "DELETE",
                    format!("agents/{}", pair.session),
                    json!({}),
                    StatusCode::FORBIDDEN,
                ),
                (
                    "DELETE",
                    format!("members/{}", id(&pair.owner)),
                    json!({}),
                    StatusCode::NOT_FOUND,
                ),
                (
                    "DELETE",
                    format!("members/{}", id(&pair.requester)),
                    json!({}),
                    StatusCode::NOT_FOUND,
                ),
                (
                    "POST",
                    "invites".into(),
                    json!({"single_use":true}),
                    StatusCode::NOT_FOUND,
                ),
                (
                    "PATCH",
                    "".into(),
                    json!({"name":"renamed"}),
                    StatusCode::NOT_FOUND,
                ),
                ("DELETE", "".into(), json!({}), StatusCode::NOT_FOUND),
            ] {
                refused(
                    base,
                    device,
                    method,
                    format!("rooms/{room}/{subpath}").trim_end_matches('/'),
                    body,
                    expected,
                )
                .await;
            }
            let mut socket = pair
                .joined(person, &room, &uuid::Uuid::new_v4().to_string())
                .await;
            for (kind, body) in [
                (
                    FrameType::CreateInvite,
                    json!({"room_id":room,"single_use":true}),
                ),
                (
                    FrameType::CreateInvite,
                    json!({"room_id":room,"single_use":false}),
                ),
                (
                    FrameType::RenameRoom,
                    json!({"room_id":room,"name":"renamed"}),
                ),
                (FrameType::DestroyRoom, json!({"room_id":room})),
                // Membership changes are HTTP-only. A client cannot issue
                // the corresponding server events to change membership.
                (
                    FrameType::RoomApproved,
                    json!({"room_id":room,"agent_id":other}),
                ),
                (
                    FrameType::AgentLeft,
                    json!({"room_id":room,"agent_id":pair.session}),
                ),
                (
                    FrameType::AgentLeft,
                    json!({"room_id":room,"agent_id":id(&pair.owner)}),
                ),
                (
                    FrameType::AgentLeft,
                    json!({"room_id":room,"agent_id":id(&pair.requester)}),
                ),
            ] {
                let response = frame(&mut socket, kind, body).await;
                assert_eq!(response.frame_type, FrameType::Error, "{response:?}");
            }
            let switch = call(
                base,
                device,
                "POST",
                "rooms",
                json!({"name":uuid::Uuid::new_v4().to_string()}),
            )
            .await;
            for (kind, to) in [
                (FrameType::LeaveRoom, json!(room)),
                (FrameType::JoinRoom, switch["room_id"].clone()),
                (FrameType::LeaveRoom, switch["room_id"].clone()),
                (FrameType::JoinRoom, json!(room)),
            ] {
                let changed = frame(&mut socket, kind, json!({"room_id":to})).await;
                assert_eq!(changed.frame_type, FrameType::Ok, "{changed:?}");
            }
            let listed = call(
                base,
                device,
                "GET",
                &format!("rooms/{room}/participants"),
                json!({}),
            )
            .await;
            assert_ne!(listed["name"], "renamed");
            assert_eq!(listed["members"].as_array().unwrap().len(), 2);
            assert_eq!(
                listed["agents"].as_array().unwrap().len(),
                usize::from(approved)
            );
            assert_eq!(pair.ask().await["room_id"], room);
            assert_eq!(
                pair.state.store.social_room_access(&room, &other_token),
                Some(false)
            );
            assert_eq!(
                pair.state.store.social_room_access(&room, &pair.token),
                Some(approved)
            );
        }
        let (mut outsider, _) =
            connect(base, key(&friend), &uuid::Uuid::new_v4().to_string()).await;
        assert_eq!(
            frame(&mut outsider, FrameType::JoinRoom, json!({"room_id":room}))
                .await
                .frame_type,
            FrameType::Error
        );
    }
}

#[tokio::test]
async fn the_inbox_includes_all_pending_requests_and_all_unfinished_declines() {
    let pair = Pair::new().await;
    let base = &pair.base;
    let owner = key(&pair.owner);
    let requester = key(&pair.requester);
    // A bot can have at most 40 live sessions.
    let other = call(base, owner, "POST", "agents", json!({"name":"Other"})).await;
    let mut rooms = Vec::new();
    for bot in [&pair.bot, &other] {
        for n in 0..26 {
            let session = format!("session:{}", uuid::Uuid::new_v4());
            call(
                base,
                bot["api_key"].as_str().unwrap(),
                "POST",
                "sessions",
                json!({"id":session,"name":"Codex · Demo","harness":"codex","folder":"Demo",
                       "branch":format!("work-{n}"),"reads_admitted_seq":true}),
            )
            .await;
            let asked = call(
                base,
                requester,
                "POST",
                &format!("team/sessions/{session}/conversation"),
                json!({}),
            )
            .await;
            rooms.push(asked["room_id"].as_str().unwrap().to_owned());
        }
    }
    let requests = pair.inbox(&pair.owner).await;
    for room in &rooms {
        call(
            base,
            owner,
            "POST",
            &format!("rooms/{room}/conversation/decline"),
            json!({}),
        )
        .await;
    }
    let done = format!("conversation_declined.{}", rooms[0]);
    call(base, requester, "POST", "inbox/done", json!({"ids":[done]})).await;
    let declines = pair.inbox(&pair.requester).await;
    let requests = requests.as_array().unwrap();
    let declines = declines.as_array().unwrap();
    assert_eq!((requests.len(), declines.len()), (52, 51));
    for room in &rooms {
        assert!(requests
            .iter()
            .any(|i| i["id"] == format!("conversation_request.{room}")));
    }
    for room in &rooms[1..] {
        assert!(declines
            .iter()
            .any(|i| i["id"] == format!("conversation_declined.{room}")));
    }
}

#[tokio::test]
async fn a_pending_conversation_cannot_store_blobs_or_send_attachments() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    let http = reqwest::Client::new();
    let upload = |who: &str| {
        http.post(format!(
            "{}/api/rooms/{room}/blobs?name=note.txt",
            pair.base
        ))
        .header("x-cowchat-key", who)
        .body("hello")
    };
    for person in [&pair.requester, &pair.owner] {
        let response = upload(key(person)).send().await.unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        assert_eq!(
            response.json::<Value>().await.unwrap()["error"],
            "conversation requires approval"
        );
    }
    let store = &pair.state.store;
    assert!(matches!(
        store.add_blob(&room, "note.txt", b"hello"),
        Err(crate::store::StoreError::ConversationNotApproved)
    ));
    assert!(!store.blob_dir().exists());
    let mut socket = pair.joined(&pair.requester, &room, "requester").await;
    let attachment = |id: &str| {
        json!({
            "room_id":room,"content":"note","metadata":{"attachments":[{"blob_id":id}]}
        })
    };
    let denied = frame(&mut socket, FrameType::SendMessage, attachment("missing")).await;
    assert_eq!(denied.payload["code"], "access_denied");
    // A room created by the previous server may already have a blob.
    store.execute_batch_for_test(
        "INSERT INTO blobs(blob_id,room_id,name,sha256,size)
         SELECT 'prior-upload',room_id,'note.txt','digest',5 FROM social_conversations",
    );
    let prior = frame(
        &mut socket,
        FrameType::SendMessage,
        attachment("prior-upload"),
    )
    .await;
    assert_eq!(prior.payload["code"], "access_denied");
    let chart = frame(
        &mut socket,
        FrameType::SendMessage,
        json!({"room_id":room,"content":"chart","metadata":{"type":"chart"}}),
    )
    .await;
    assert_eq!(chart.payload["code"], "access_denied");
    assert_eq!(store.room_tip(&room).unwrap(), 0);

    pair.approve(&room).await;
    let response = upload(key(&pair.requester)).send().await.unwrap();
    assert_eq!(response.status(), StatusCode::CREATED);
    let blob = response.json::<Value>().await.unwrap();
    let sent = frame(
        &mut socket,
        FrameType::SendMessage,
        attachment(blob["blob_id"].as_str().unwrap()),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok);
    assert_eq!(
        sent.payload["metadata"]["attachments"][0]["name"],
        "note.txt"
    );
    call(
        &pair.base,
        key(&pair.owner),
        "DELETE",
        &format!("rooms/{room}/membership"),
        json!({}),
    )
    .await;
    store.assert_conversation_gone(&room);
}

#[tokio::test]
async fn a_pending_conversation_refuses_every_artifact_write() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    let http = reqwest::Client::new();
    let url = format!("{}/api/rooms/{room}/artifact", pair.base);
    let publish =
        json!({"title":"Draft","view":"root = Stack([])","request_id":uuid::Uuid::new_v4()});
    for person in [&pair.requester, &pair.owner] {
        for request in [
            http.put(&url).json(&publish),
            http.patch(&url)
                .json(&json!({"patch":{},"request_id":uuid::Uuid::new_v4()})),
            http.post(format!("{url}/rotate"))
                .json(&json!({"request_id":uuid::Uuid::new_v4()})),
            http.delete(&url),
        ] {
            let response = request
                .header("x-cowchat-key", key(person))
                .send()
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::FORBIDDEN);
            assert_eq!(
                response.json::<Value>().await.unwrap()["error"],
                "conversation requires approval"
            );
        }
    }
    assert!(pair.state.store.get_artifact(&room).unwrap().is_none());
    pair.approve(&room).await;
    let response = http
        .put(&url)
        .header("x-cowchat-key", key(&pair.requester))
        .json(&publish)
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::OK);
}

#[tokio::test]
async fn an_offline_requester_gets_a_decline_that_cannot_affect_the_next_request() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    let path = format!("rooms/{room}/conversation/decline");
    for (who, status) in [
        (key(&pair.requester), StatusCode::NOT_FOUND),
        (&*pair.token, StatusCode::FORBIDDEN),
    ] {
        refused(&pair.base, who, "POST", &path, json!({}), status).await;
    }
    // No socket or live device for the requester when the owner declines.
    call(
        &pair.base,
        key(&pair.requester),
        "POST",
        "logout",
        json!({}),
    )
    .await;
    call(&pair.base, key(&pair.owner), "POST", &path, json!({})).await;
    pair.state.store.assert_conversation_gone(&room);
    assert_eq!(pair.inbox(&pair.owner).await, json!([]));
    let mut pair = pair;
    pair.requester = work(&pair.base, "requester").await;
    let notice = pair.inbox(&pair.requester).await;
    let notice_id = format!("conversation_declined.{room}");
    assert_eq!(notice.as_array().unwrap().len(), 1);
    let item = &notice[0];
    assert_eq!(item["kind"], "conversation_declined");
    assert_eq!(item["id"], notice_id);
    assert_eq!(item["session_id"], pair.session);
    assert_eq!(item["room_id"], room);
    assert_eq!(item["sender"]["account"], pair.owner["account"]);
    assert_eq!(item["read"], false);
    let new = pair.fresh_after(&room).await;
    refused(
        &pair.base,
        key(&pair.owner),
        "POST",
        &path,
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    assert_eq!(pair.ask().await["room_id"], new);
    assert_eq!(pair.inbox(&pair.requester).await, notice);
    let read = json!({"ids":[notice_id],"read":true});
    assert_eq!(
        call(
            &pair.base,
            key(&pair.owner),
            "POST",
            "inbox/read",
            read.clone()
        )
        .await["ids"],
        json!([])
    );
    assert_eq!(
        call(&pair.base, key(&pair.requester), "POST", "inbox/read", read).await["ids"],
        json!([notice_id])
    );
    assert_eq!(pair.inbox(&pair.requester).await[0]["read"], true);
    call(
        &pair.base,
        key(&pair.requester),
        "POST",
        "inbox/done",
        json!({"ids":[notice_id]}),
    )
    .await;
    assert_eq!(pair.inbox(&pair.requester).await, json!([]));
    pair.approve(&new).await;
}

#[tokio::test]
async fn leaving_or_losing_access_ends_only_that_room_and_reasking_starts_empty() {
    for loss in [
        "owner leaves room",
        "requester leaves room",
        "owner leaves team",
        "requester leaves team",
        "removed",
        "sharing",
        "expired",
        "withdrawn",
        "new membership",
    ] {
        let pair = Pair::new().await;
        let base = &pair.base;
        let team = &pair.team;
        let owner = key(&pair.owner);
        let requester = key(&pair.requester);
        let room = pair.request().await;
        pair.approve(&room).await;
        let listener = pair.listener().await;
        listener.join_room(&room).await.unwrap();
        let mut events = listener.subscribe();
        let mut asking = pair.joined(&pair.requester, &room, "asking-device").await;
        let mut owning = pair.joined(&pair.owner, &room, "owning-device").await;
        let ordinary = call(base, requester, "POST", "rooms", json!({"name":"ordinary"})).await;
        let join = frame(
            &mut asking,
            FrameType::JoinRoom,
            json!({"room_id":ordinary["room_id"]}),
        )
        .await;
        assert_eq!(join.frame_type, FrameType::Ok);
        let owner_mention = format!("account:{}", id(&pair.owner));
        let message = frame(
            &mut asking,
            FrameType::SendMessage,
            json!({"room_id":room,"content":"old history","mentions":[owner_mention]}),
        )
        .await;
        assert_eq!(message.frame_type, FrameType::Ok);
        assert_eq!(pair.inbox(&pair.owner).await[0]["content"], "old history");
        // Turning off the requester's own sharing cannot end someone else's session room.
        call(
            base,
            requester,
            "PUT",
            "team/sharing",
            json!({"sharing":false}),
        )
        .await;
        assert_eq!(pair.ask().await["room_id"], room);
        let member = id(&pair.requester);
        match loss {
            "owner leaves room" | "requester leaves room" => {
                let who = if loss.starts_with("owner") {
                    owner
                } else {
                    requester
                };
                call(
                    base,
                    who,
                    "DELETE",
                    &format!("rooms/{room}/membership"),
                    json!({}),
                )
                .await;
            }
            "owner leaves team" | "requester leaves team" => {
                let who = if loss.starts_with("owner") {
                    owner
                } else {
                    requester
                };
                call(
                    base,
                    who,
                    "DELETE",
                    &format!("teams/{team}/membership"),
                    json!({}),
                )
                .await;
            }
            "removed" => {
                call(
                    base,
                    owner,
                    "DELETE",
                    &format!("teams/{team}/members/{member}"),
                    json!({}),
                )
                .await;
            }
            "sharing" => {
                call(base, owner, "PUT", "team/sharing", json!({"sharing":false})).await;
            }
            "expired" => {
                pair.state
                    .store
                    .social_age_domain_for_test(id(&pair.owner), "example.test", 46);
                assert_eq!(
                    pair.state.store.social_room_access(&room, requester),
                    Some(false)
                );
                assert_eq!(pair.inbox(&pair.owner).await, json!([]));
                sweep_sessions(&pair.state);
            }
            "withdrawn" => {
                sign_in(base, &[("login", "requester")]).await;
            }
            "new membership" => {
                exchange(
                    base,
                    OAuthIntent::Link(owner),
                    &[
                        ("login", "second"),
                        ("email", "owner@work.test"),
                        ("hd", "work.test"),
                    ],
                )
                .await;
                call(
                    base,
                    owner,
                    "POST",
                    "teams",
                    json!({"name":"Second","domain":"work.test"}),
                )
                .await;
            }
            _ => unreachable!(),
        }
        destroyed(&mut asking, &room).await;
        destroyed(&mut owning, &room).await;
        listener_saw_destruction(&mut events, &room).await;
        assert!(listener.join_room(&room).await.is_err());
        listener.join_room(&pair.private).await.unwrap();
        assert_eq!(
            frame(&mut owning, FrameType::Ping, json!({}))
                .await
                .frame_type,
            FrameType::Pong
        );
        assert!(pair.state.broker.is_room_destroyed(&room), "{loss}");
        assert!(pair.state.broker.get_room_members(&room).is_empty());
        pair.state.store.assert_conversation_gone(&room);
        assert_eq!(pair.inbox(&pair.owner).await, json!([]));
        for credential in [owner, requester, &pair.token] {
            assert_eq!(
                pair.state.store.social_room_access(&room, credential),
                Some(false)
            );
        }
        let ordinary_id = ordinary["room_id"].as_str().unwrap();
        let mut second = pair
            .joined(&pair.requester, ordinary_id, "another-device")
            .await;
        let sent = frame(
            &mut second,
            FrameType::SendMessage,
            json!({"room_id":ordinary_id,"content":"still listening"}),
        )
        .await;
        assert_eq!(sent.frame_type, FrameType::Ok);
        let received = event(&mut asking, FrameType::MessageReceived).await;
        assert_eq!(received.payload["room_id"], ordinary_id);
        assert_eq!(received.payload["content"], "still listening");
        drop(asking);
        tokio::time::timeout(Duration::from_secs(3), async {
            while !pair.state.reconnect_mgr.is_stashed("asking-device") {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let (mut again, ok) = connect(base, requester, "asking-device").await;
        assert_eq!(ok.payload["reconnected"], true, "{loss}: {ok:?}");
        assert_eq!(ok.payload["rooms"], json!([ordinary["room_id"]]), "{loss}");
        assert_eq!(
            frame(&mut again, FrameType::JoinRoom, json!({"room_id":room}))
                .await
                .frame_type,
            FrameType::Error
        );
        match loss {
            "owner leaves team" | "requester leaves team" => {
                let who = if loss.starts_with("owner") {
                    owner
                } else {
                    requester
                };
                call(base, who, "POST", &format!("teams/{team}/join"), json!({})).await;
            }
            "removed" => {
                call(
                    base,
                    owner,
                    "DELETE",
                    &format!("teams/{team}/exclusions/{member}"),
                    json!({}),
                )
                .await;
            }
            "expired" => {
                work(base, "owner").await;
            }
            "withdrawn" => {
                work(base, "requester").await;
            }
            _ => {}
        }
        share(base, &pair.owner).await;
        let fresh = pair.fresh_after(&room).await;
        pair.approve(&fresh).await;
        assert_eq!(pair.state.store.room_tip(&fresh).unwrap(), 0);
    }
}

#[tokio::test]
async fn room_destruction_reaches_the_participants_even_while_they_are_in_other_rooms() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    pair.approve(&room).await;
    let mut owner = pair.joined(&pair.owner, &pair.private, "owner").await;
    let (mut requester, ok) = connect(&pair.base, key(&pair.requester), "requester").await;
    assert_eq!(ok.frame_type, FrameType::Ok);
    // The bot shares the owner's account but was never admitted.
    let (mut outsider, ok) = connect(
        &pair.base,
        pair.bot["api_key"].as_str().unwrap(),
        pair.bot["agent"]["id"].as_str().unwrap(),
    )
    .await;
    assert_eq!(ok.frame_type, FrameType::Ok);
    let listener = pair.listener().await;
    let mut events = listener.subscribe();
    call(
        &pair.base,
        key(&pair.requester),
        "DELETE",
        &format!("rooms/{room}/membership"),
        json!({}),
    )
    .await;
    destroyed(&mut owner, &room).await;
    destroyed(&mut requester, &room).await;
    listener_saw_destruction(&mut events, &room).await;
    assert_no_marker(&mut outsider, &room).await;
}

#[tokio::test]
async fn an_unanswered_request_expires_after_seven_days_even_between_sweeps() {
    let pair = Pair::new().await;
    let old = pair.request().await;
    let mut socket = pair.joined(&pair.requester, &old, "waiting").await;
    pair.state.store.social_age_request_for_test(&old, 6);
    sweep_sessions(&pair.state);
    assert_eq!(pair.ask().await["room_id"], old);
    pair.state.store.social_age_request_for_test(&old, 7);
    // Another write checks live connections before the sweep delivers the event.
    share(&pair.base, &pair.owner).await;
    refused(
        &pair.base,
        key(&pair.owner),
        "POST",
        &format!("rooms/{old}/agents"),
        json!({"agent_ids":[pair.session]}),
        StatusCode::NOT_FOUND,
    )
    .await;
    sweep_sessions(&pair.state);
    destroyed(&mut socket, &old).await;
    assert_eq!(pair.inbox(&pair.requester).await, json!([]));
    let next = pair.fresh_after(&old).await;
    pair.state.store.social_age_request_for_test(&next, 7);
    let replacement = pair.request().await;
    assert_ne!(replacement, next);
    pair.state.store.assert_conversation_gone(&next);
    pair.approve(&replacement).await;
    pair.state
        .store
        .social_age_request_for_test(&replacement, 8);
    sweep_sessions(&pair.state);
    assert_eq!(pair.ask().await["room_id"], replacement);
}

#[tokio::test]
async fn cleanup_uses_the_session_end_even_after_admissions_are_gone() {
    for end in [
        "owner",
        "bot revoked",
        "key revoked",
        "self",
        "restart before sweep",
    ] {
        let pair = Pair::new().await;
        let owner = key(&pair.owner);
        let room = pair.request().await;
        pair.approve(&room).await;
        let mut socket = pair
            .joined(&pair.requester, &room, "requester-device")
            .await;
        let message = frame(
            &mut socket,
            FrameType::SendMessage,
            json!({"room_id":room,"content":"old history"}),
        )
        .await;
        assert_eq!(message.frame_type, FrameType::Ok);
        let endpoint = format!("sessions/{}/end", pair.session);
        match end {
            "owner" => {
                call(&pair.base, owner, "POST", &endpoint, json!({})).await;
            }
            "bot revoked" => {
                call(
                    &pair.base,
                    owner,
                    "DELETE",
                    &format!("agents/{}", pair.bot["agent"]["id"].as_str().unwrap()),
                    json!({}),
                )
                .await;
            }
            "key revoked" => {
                call(
                    &pair.base,
                    owner,
                    "DELETE",
                    "credentials",
                    json!({"api_key":pair.bot["api_key"]}),
                )
                .await;
            }
            _ => {
                call(&pair.base, &pair.token, "POST", &endpoint, json!({})).await;
            }
        }
        let store = &pair.state.store;
        assert_eq!(
            store.conversation_has_admission(&room),
            matches!(end, "self" | "restart before sweep")
        );
        assert!(store
            .social_live_sessions_in_room(&room)
            .unwrap()
            .is_empty());
        refused(
            &pair.base,
            key(&pair.requester),
            "POST",
            &pair.path(),
            json!({}),
            StatusCode::NOT_FOUND,
        )
        .await;
        store.social_age_end_for_test(&pair.session, 6);
        sweep_sessions(&pair.state);
        assert_eq!(
            store.get_history(&room, 10, None).unwrap()[0].content,
            "old history"
        );
        assert_eq!(store.social_room_access(&room, owner), Some(true));
        let rooms = call(&pair.base, key(&pair.requester), "GET", "rooms", json!({})).await;
        let conversation = &rooms["rooms"][0]["conversation"];
        assert_eq!(conversation["state"], "approved");
        assert_eq!(conversation["session_ended"], true);
        store.social_age_end_for_test(&pair.session, 7);
        if end != "restart before sweep" {
            sweep_sessions(&pair.state);
        }
        if end == "self" || end == "restart before sweep" {
            let restarted = start(&pair.base, &pair.bot, &pair.session).await;
            assert_eq!(restarted["room_id"], pair.private);
            let new = pair.fresh_after(&room).await;
            assert_eq!(
                store.social_room_access(&new, restarted["session_token"].as_str().unwrap()),
                Some(false)
            );
        }
        destroyed(&mut socket, &room).await;
        store.assert_conversation_gone(&room);
        assert!(store.get_room(&pair.private).unwrap().is_some());
    }
}

#[tokio::test]
async fn conversations_do_not_use_up_the_ordinary_room_limit() {
    let pair = Pair::new().await;
    let owner = key(&pair.owner);
    for n in 1..=99 {
        pair.state
            .store
            .social_action(owner, "POST", "rooms", &json!({"name":format!("chat-{n}")}))
            .unwrap();
    }
    let room = pair.request().await;
    call(&pair.base, owner, "POST", "rooms", json!({"name":"last"})).await;
    refused(
        &pair.base,
        owner,
        "POST",
        "rooms",
        json!({"name":"one too many"}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    pair.approve(&room).await;
    let other = work(&pair.base, "other").await;
    let more = call(&pair.base, key(&other), "POST", &pair.path(), json!({})).await;
    assert_ne!(more["room_id"], room);
    assert_eq!(more["conversation"]["state"], "requested");
}

#[tokio::test]
async fn a_failed_write_neither_approves_nor_closes_a_conversation() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    let mut socket = pair
        .joined(&pair.requester, &room, "requester-device")
        .await;
    let store = &pair.state.store;
    store.execute_batch_for_test(
        "CREATE TEMP TRIGGER fail_admission BEFORE INSERT ON social_admissions
         BEGIN SELECT RAISE(ABORT, 'refused admission'); END;
         CREATE TEMP TRIGGER fail_delete BEFORE DELETE ON rooms
         BEGIN SELECT RAISE(ABORT, 'refused delete'); END;",
    );
    for (path, body) in [
        ("agents", json!({"agent_ids":[pair.session]})),
        ("conversation/decline", json!({})),
    ] {
        refused(
            &pair.base,
            key(&pair.owner),
            "POST",
            &format!("rooms/{room}/{path}"),
            body,
            StatusCode::BAD_REQUEST,
        )
        .await;
        assert_eq!(pair.request().await, room);
        assert!(!store.conversation_has_admission(&room));
        assert_eq!(pair.inbox(&pair.requester).await, json!([]));
    }
    store.execute_batch_for_test("DROP TRIGGER fail_admission");
    pair.approve(&room).await;
    refused(
        &pair.base,
        key(&pair.owner),
        "PUT",
        "team/sharing",
        json!({"sharing":false}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    assert_eq!(pair.ask().await["conversation"]["state"], "approved");
    assert!(store.conversation_has_admission(&room));
    let sent = frame(
        &mut socket,
        FrameType::SendMessage,
        json!({"room_id":room,"content":"still here"}),
    )
    .await;
    assert_eq!(sent.frame_type, FrameType::Ok);
    store.execute_batch_for_test("DROP TRIGGER fail_delete");
    call(
        &pair.base,
        key(&pair.owner),
        "PUT",
        "team/sharing",
        json!({"sharing":false}),
    )
    .await;
    destroyed(&mut socket, &room).await;
    store.assert_conversation_gone(&room);
}

#[tokio::test]
async fn a_second_team_never_extends_the_original_conversations_access() {
    let pair = Pair::new().await;
    for (person, login) in [
        (&pair.owner, "other-owner"),
        (&pair.requester, "other-requester"),
    ] {
        exchange(
            &pair.base,
            OAuthIntent::Link(key(person)),
            &[
                ("login", login),
                ("hd", "work.test"),
                ("email", &format!("{login}@work.test")),
            ],
        )
        .await;
    }
    let new_team = call(
        &pair.base,
        key(&pair.owner),
        "POST",
        "teams",
        json!({"domain":"work.test","name":"Another"}),
    )
    .await;
    share(&pair.base, &pair.owner).await;
    let opened = call(
        &pair.base,
        key(&pair.requester),
        "POST",
        &pair.path(),
        json!({"team_id":pair.team}),
    )
    .await;
    let room = opened["room_id"].as_str().unwrap();
    assert_eq!(pair.ask().await, opened);
    pair.approve(room).await;
    call(
        &pair.base,
        &pair.token,
        "POST",
        &format!("sessions/{}/messages", pair.session),
        json!({"room_id":room,"content":"review","metadata":{"pull_request":{
            "repository":"cowboyinc/cowchat","number":1,"title":"Review",
            "address":"https://github.com/cowboyinc/cowchat/pull/1"
        }}}),
    )
    .await;
    let before = page(&pair.base, &pair.requester).await;
    assert_eq!(before["team"]["id"], new_team["team"]["id"]);
    assert_eq!(
        before["people"][0]["sessions"][0]["pull_request"]["number"],
        1
    );

    pair.state
        .store
        .social_age_domain_for_test(id(&pair.requester), "example.test", 46);
    let after = page(&pair.base, &pair.requester).await;
    assert!(after["people"][0]["sessions"][0]["pull_request"].is_null());
    assert_eq!(after["people"][0]["sessions"][0]["id"], pair.session);
    assert_eq!(
        pair.state.store.social_room_access(room, &pair.token),
        Some(false)
    );
    sweep_sessions(&pair.state);
    pair.state.store.assert_conversation_gone(room);
    let next = pair.ask().await;
    assert_ne!(next["room_id"], room);
    assert_eq!(next["conversation"]["team_id"], new_team["team"]["id"]);
    assert_eq!(next["conversation"]["state"], "requested");
}

#[tokio::test]
async fn a_sessions_answer_in_an_approved_conversation_reaches_the_requesters_inbox() {
    let pair = Pair::new().await;
    let room = pair.request().await;
    pair.approve(&room).await;
    let messages = format!("sessions/{}/messages", pair.session);
    // Only an answer the session marks for people lands in the Inbox, as in its own room.
    call(
        &pair.base,
        &pair.token,
        "POST",
        &messages,
        json!({"room_id":room,"content":"thinking aloud","metadata":{"display_external":false}}),
    )
    .await;
    assert!(pair
        .inbox(&pair.requester)
        .await
        .as_array()
        .unwrap()
        .is_empty());
    let answer = call(
        &pair.base,
        &pair.token,
        "POST",
        &messages,
        json!({"room_id":room,"content":"The build is green.","metadata":{"display_external":true}}),
    )
    .await;
    let inbox = pair.inbox(&pair.requester).await;
    let items = inbox.as_array().unwrap();
    assert_eq!(items.len(), 1, "{inbox}");
    assert_eq!(items[0]["room_id"], room);
    assert!(
        items[0]["id"]
            .as_str()
            .unwrap()
            .ends_with(answer["message_id"].as_str().unwrap()),
        "{inbox}"
    );
}
