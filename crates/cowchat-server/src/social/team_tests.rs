use super::debug_oauth::flow_tests::{exchange, serve, sign_in};
use super::tests::{assert_no_marker, call, connect, frame, team_session};
use super::*;

fn key(person: &Value) -> &str {
    person["device_key"].as_str().unwrap()
}

fn id(person: &Value) -> &str {
    person["account"]["id"].as_str().unwrap()
}

async fn work(base: &str, login: &str) -> Value {
    sign_in(base, &[("login", login), ("hd", "Example.TEST")]).await
}

async fn create(base: &str, owner: &Value) -> String {
    let team = call(
        base,
        key(owner),
        "POST",
        "teams",
        json!({"name":"Cowboy","domain":"example.test"}),
    )
    .await;
    team["team"]["id"].as_str().unwrap().to_owned()
}

async fn page(base: &str, person: &Value) -> Value {
    call(base, key(person), "GET", "team", json!({})).await
}

async fn list(base: &str, person: &Value) -> Value {
    call(base, key(person), "GET", "teams", json!({})).await
}

async fn share(base: &str, person: &Value) {
    call(
        base,
        key(person),
        "PUT",
        "team/sharing",
        json!({"sharing":true}),
    )
    .await;
}

async fn refused(
    base: &str,
    key: &str,
    method: &str,
    path: &str,
    body: Value,
    expected: StatusCode,
) -> Value {
    let response = reqwest::Client::new()
        .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
        .header("x-cowchat-key", key)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = response.status();
    let reply: Value = response.json().await.unwrap();
    assert_eq!(status, expected, "{method} {path}: {reply}");
    reply
}

#[test]
fn only_explicit_domains_are_allowed() {
    for (setting, expected) in [
        (None, vec![]),
        (Some(",  ,"), vec![]),
        (
            Some(" Work.TEST, ,example.test ,"),
            vec!["work.test", "example.test"],
        ),
    ] {
        let config = Configuration::from_env(&|name| match name {
            "COWCHAT_SOCIAL_PUBLIC_ORIGIN" => Some("https://chat.example".into()),
            "COWCHAT_TEAM_DOMAINS" => setting.map(str::to_owned),
            _ => None,
        })
        .unwrap();
        assert_eq!(config.team_domains, expected);
    }
}

#[tokio::test]
async fn a_team_starts_with_the_current_verified_accounts_and_no_room() {
    let (base, state) = serve(true).await;
    let admin = work(&base, "admin").await;
    let member = work(&base, "member").await;
    let stale = work(&base, "stale").await;
    state
        .store
        .social_age_domain_for_test(id(&stale), "example.test", 46);
    // This personal account has an @example.test email too.
    let personal = sign_in(&base, &[("login", "personal")]).await;
    let outside = sign_in(
        &base,
        &[
            ("login", "other"),
            ("email", "user@sub.example.test"),
            ("hd", "sub.example.test"),
        ],
    )
    .await;
    let mismatched = sign_in(&base, &[("login", "mismatch"), ("hd", "work.test")]).await;
    for (person, domain) in [
        (&personal, "example.test"),
        (&outside, "sub.example.test"),
        (&admin, "work.test"),
        (&stale, "example.test"),
        (&mismatched, "work.test"),
    ] {
        refused(
            &base,
            key(person),
            "POST",
            "teams",
            json!({"name":"Fake","domain":domain}),
            StatusCode::FORBIDDEN,
        )
        .await;
    }
    refused(
        &base,
        key(&admin),
        "POST",
        "rooms",
        json!({"kind":"team","name":"Old"}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    refused(
        &base,
        key(&admin),
        "POST",
        "teams",
        json!({"domain":"example.test","name":" "}),
        StatusCode::BAD_REQUEST,
    )
    .await;

    // 0.9.16 lets anyone turn sharing on before they have a team.
    share(&base, &admin).await;
    share(&base, &member).await;
    let team = create(&base, &admin).await;
    let made = json!({"id":team,"name":"Cowboy","domain":"example.test","role":"admin"});
    assert_eq!(list(&base, &admin).await["teams"], json!([made]));
    let own = page(&base, &admin).await;
    assert_eq!(own["team"], made);
    assert_eq!(own["sharing"], false);
    assert_eq!(
        own["members"],
        json!([
            {"account":admin["account"],"role":"admin"},
            {"account":member["account"],"role":"member"}
        ])
    );
    let theirs = page(&base, &member).await;
    assert_eq!(theirs["team"]["role"], "member");
    assert_eq!(theirs["sharing"], false);
    assert!(theirs.get("members").is_none() && theirs.get("removed").is_none());
    for person in [&personal, &outside, &mismatched, &stale] {
        assert_eq!(list(&base, person).await["teams"], json!([]));
        refused(
            &base,
            key(person),
            "GET",
            &format!("team?team_id={team}"),
            json!({}),
            StatusCode::NOT_FOUND,
        )
        .await;
    }
    assert_eq!(
        call(&base, key(&admin), "GET", "rooms", json!({})).await["rooms"],
        json!([])
    );
    let conflict = refused(
        &base,
        key(&member),
        "POST",
        "teams",
        json!({"name":"Second","domain":"EXAMPLE.TEST"}),
        StatusCode::CONFLICT,
    )
    .await;
    assert_eq!(conflict["error"], "team_exists");
    share(&base, &member).await;
    let again = work(&base, "member").await;
    assert_eq!(page(&base, &again).await["sharing"], true);
    let joined = work(&base, "later").await;
    assert_eq!(page(&base, &joined).await["team"]["id"], team);
    assert_eq!(page(&base, &member).await["sharing"], true);
}

#[tokio::test]
async fn the_same_identity_must_still_hold_the_domain_and_be_fresh() {
    let (base, state) = serve(true).await;
    let admin = work(&base, "admin").await;
    let team = create(&base, &admin).await;
    let personal = sign_in(&base, &[("login", "home")]).await;
    let device = key(&personal);
    let office = [("login", "office"), ("hd", "example.test")];
    share(&base, &personal).await;
    let linked = exchange(&base, OAuthIntent::Link(device), &office).await;
    assert_eq!(id(&linked), id(&personal));
    assert_eq!(page(&base, &personal).await["team"]["id"], team);
    assert_eq!(page(&base, &personal).await["sharing"], false);
    share(&base, &personal).await;
    state
        .store
        .social_age_domain_for_test(id(&personal), "example.test", 44);
    sweep_sessions(&state);
    assert_eq!(page(&base, &personal).await["team"]["id"], team);
    state
        .store
        .social_age_domain_for_test(id(&personal), "example.test", 46);
    // The next sweep hasn't run. A fresh sign-in on the personal account
    // must not extend or replace the work verification.
    assert_eq!(list(&base, &personal).await["teams"], json!([]));
    let home = sign_in(&base, &[("login", "home")]).await;
    assert_eq!(id(&home), id(&personal));
    assert_eq!(list(&base, &home).await["teams"], json!([]));
    let verified = exchange(&base, OAuthIntent::Verify(device), &office).await;
    assert_eq!(verified["status"], "complete");
    assert!(verified.get("device_key").is_none());
    assert_eq!(page(&base, &personal).await["team"]["id"], team);
    assert_eq!(page(&base, &personal).await["sharing"], false);

    // A second qualifying identity keeps the membership even if the first
    // one loses its domain. Removing the last one takes effect at exchange.
    share(&base, &personal).await;
    exchange(
        &base,
        OAuthIntent::Link(device),
        &[("login", "backup"), ("hd", "example.test")],
    )
    .await;
    sign_in(&base, &[("login", "office")]).await;
    let still_in = page(&base, &personal).await;
    assert_eq!(still_in["team"]["id"], team);
    assert_eq!(still_in["sharing"], true);
    exchange(&base, OAuthIntent::Verify(device), &[("login", "backup")]).await;
    assert_eq!(list(&base, &personal).await["teams"], json!([]));
    assert_eq!(
        page(&base, &admin).await["members"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[tokio::test]
async fn two_domains_have_separate_roles_and_verifications_but_one_sharing_switch() {
    let (base, state) = serve(true).await;
    let alice = work(&base, "alice").await;
    let first = create(&base, &alice).await;
    let bob = work(&base, "bob").await;
    let (session, _, _) = team_session(&base, key(&alice), "Worker").await;
    share(&base, &alice).await;
    assert_eq!(
        page(&base, &bob).await["people"][0]["sessions"][0]["id"],
        session
    );

    let carol = sign_in(
        &base,
        &[
            ("login", "carol"),
            ("email", "carol@work.test"),
            ("hd", "work.test"),
        ],
    )
    .await;
    let other = call(
        &base,
        key(&carol),
        "POST",
        "teams",
        json!({"domain":"work.test","name":"Alpha"}),
    )
    .await;
    let second = other["team"]["id"].as_str().unwrap();
    let office = [
        ("login", "other-alice"),
        ("hd", "work.test"),
        ("email", "alice@work.test"),
    ];
    exchange(&base, OAuthIntent::Link(key(&alice)), &office).await;
    let listed = list(&base, &alice).await;
    assert_eq!(listed["teams"][0]["id"], second);
    assert_eq!(listed["teams"][0]["role"], "member");
    assert_eq!(listed["teams"][1]["id"], first);
    assert_eq!(listed["teams"][1]["role"], "admin");
    assert_eq!(page(&base, &alice).await["team"]["id"], second);
    assert_eq!(page(&base, &bob).await["people"], json!([]));
    assert_eq!(page(&base, &carol).await["people"], json!([]));
    refused(
        &base,
        key(&alice),
        "PATCH",
        &format!("teams/{second}"),
        json!({"name":"Oops"}),
        StatusCode::FORBIDDEN,
    )
    .await;

    share(&base, &alice).await;
    state
        .store
        .social_age_domain_for_test(id(&alice), "example.test", 46);
    assert_eq!(page(&base, &bob).await["people"], json!([]));
    // A verified work.test identity cannot renew the example.test membership.
    exchange(&base, OAuthIntent::Verify(key(&alice)), &office).await;
    assert_eq!(
        list(&base, &alice).await["teams"],
        json!([listed["teams"][0]])
    );
    assert_eq!(page(&base, &bob).await["team"]["role"], "admin");
    assert_eq!(
        page(&base, &carol).await["people"][0]["sessions"][0]["id"],
        session
    );
    call(
        &base,
        key(&alice),
        "PUT",
        "team/sharing",
        json!({"sharing":false}),
    )
    .await;
    assert_eq!(page(&base, &carol).await["people"], json!([]));
}

#[tokio::test]
async fn refreshing_after_a_lapse_before_the_sweep_is_a_rejoin() {
    let (base, state) = serve(true).await;
    let admin = work(&base, "admin").await;
    create(&base, &admin).await;
    let next = work(&base, "next").await;
    share(&base, &admin).await;
    state
        .store
        .social_age_domain_for_test(id(&admin), "example.test", 46);
    let again = work(&base, "admin").await;
    let reply = page(&base, &again).await;
    assert_eq!(reply["team"]["role"], "member");
    assert_eq!(reply["sharing"], false);
    assert_eq!(page(&base, &next).await["team"]["role"], "admin");
}

#[tokio::test]
async fn only_admins_can_manage_a_team_or_lift_a_removal() {
    let (base, _) = serve(true).await;
    let admin = work(&base, "admin").await;
    let member = work(&base, "member").await;
    let other = work(&base, "other").await;
    let team = create(&base, &admin).await;
    let path = format!("teams/{team}");
    let promote = format!("{path}/members/{}/admin", id(&member));
    let remove = format!("{path}/members/{}", id(&other));
    let restore = format!("{path}/exclusions/{}", id(&other));
    let rename = json!({"name":"New name"});
    let bot = call(
        &base,
        key(&admin),
        "POST",
        "agents",
        json!({"name":"Worker"}),
    )
    .await;
    for (method, route, body) in [
        ("PATCH", &path, rename.clone()),
        ("POST", &promote, json!({})),
        ("DELETE", &promote, json!({})),
        ("DELETE", &remove, json!({})),
    ] {
        refused(
            &base,
            key(&member),
            method,
            route,
            body.clone(),
            StatusCode::FORBIDDEN,
        )
        .await;
        let reply = refused(
            &base,
            bot["api_key"].as_str().unwrap(),
            method,
            route,
            body,
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(reply["error"], "human approval required");
    }
    refused(
        &base,
        key(&admin),
        "DELETE",
        &format!("{path}/members/{}", id(&admin)),
        json!({}),
        StatusCode::FORBIDDEN,
    )
    .await;
    share(&base, &other).await;
    call(&base, key(&admin), "DELETE", &remove, json!({})).await;
    let again = work(&base, "other").await;
    assert_eq!(list(&base, &again).await, json!({"teams":[],"left":[]}));
    refused(
        &base,
        key(&again),
        "POST",
        &format!("{path}/join"),
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    refused(
        &base,
        key(&member),
        "DELETE",
        &restore,
        json!({}),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(
        page(&base, &admin).await["removed"],
        json!([other["account"]])
    );
    call(&base, key(&admin), "POST", &promote, json!({})).await;
    call(&base, key(&member), "PATCH", &path, rename).await;
    call(&base, key(&member), "DELETE", &restore, json!({})).await;
    let restored = page(&base, &other).await;
    assert_eq!(restored["team"]["name"], "New name");
    assert_eq!(restored["team"]["role"], "member");
    assert_eq!(restored["sharing"], false);
    assert_eq!(page(&base, &member).await["removed"], json!([]));
    call(
        &base,
        key(&admin),
        "DELETE",
        &format!("{path}/membership"),
        json!({}),
    )
    .await;
    assert_eq!(page(&base, &other).await["team"]["role"], "member");
    assert_eq!(page(&base, &member).await["team"]["role"], "admin");
}

#[tokio::test]
async fn an_admin_can_be_demoted_unless_they_are_the_last_admin() {
    let (base, _) = serve(true).await;
    let admin = work(&base, "admin").await;
    let team = create(&base, &admin).await;
    let member = work(&base, "member").await;
    let role = format!("teams/{team}/members/{}/admin", id(&member));
    call(&base, key(&admin), "POST", &role, json!({})).await;
    assert_eq!(page(&base, &member).await["team"]["role"], "admin");
    call(&base, key(&admin), "DELETE", &role, json!({})).await;
    assert_eq!(page(&base, &member).await["team"]["role"], "member");
    refused(
        &base,
        key(&admin),
        "DELETE",
        &format!("teams/{team}/members/{}/admin", id(&admin)),
        json!({}),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(page(&base, &admin).await["team"]["role"], "admin");
}

#[tokio::test]
async fn removing_another_admin_requires_demoting_them_first() {
    let (base, _) = serve(true).await;
    let creator = work(&base, "creator").await;
    let team = create(&base, &creator).await;
    let other = work(&base, "other").await;
    call(
        &base,
        key(&creator),
        "POST",
        &format!("teams/{team}/members/{}/admin", id(&other)),
        json!({}),
    )
    .await;
    let path = format!("teams/{team}/members/{}", id(&creator));
    let error = refused(
        &base,
        key(&other),
        "DELETE",
        &path,
        json!({}),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(error["error"], "forbidden");
    assert_eq!(page(&base, &creator).await["team"]["role"], "admin");
    call(
        &base,
        key(&other),
        "DELETE",
        &format!("{path}/admin"),
        json!({}),
    )
    .await;
    call(&base, key(&other), "DELETE", &path, json!({})).await;
    assert_eq!(
        page(&base, &other).await["removed"],
        json!([creator["account"]])
    );
}

#[tokio::test]
async fn only_the_person_who_left_can_rejoin_and_the_oldest_member_succeeds_the_last_admin() {
    let (base, state) = serve(true).await;
    let admin = work(&base, "admin").await;
    let team = create(&base, &admin).await;
    let first = work(&base, "first").await;
    let second = work(&base, "second").await;
    let leave = format!("teams/{team}/membership");
    let join = format!("teams/{team}/join");
    share(&base, &admin).await;
    call(&base, key(&admin), "DELETE", &leave, json!({})).await;
    let again = work(&base, "admin").await;
    let listed = list(&base, &again).await;
    assert_eq!(listed["teams"], json!([]));
    assert_eq!(
        listed["left"],
        json!([{"id":team,"name":"Cowboy","domain":"example.test"}])
    );
    assert_eq!(page(&base, &first).await["team"]["role"], "admin");
    assert_eq!(page(&base, &second).await["team"]["role"], "member");
    refused(
        &base,
        key(&first),
        "DELETE",
        &format!("teams/{team}/exclusions/{}", id(&admin)),
        json!({}),
        StatusCode::NOT_FOUND,
    )
    .await;
    call(&base, key(&again), "POST", &join, json!({})).await;
    let rejoined = page(&base, &again).await;
    assert_eq!(rejoined["team"]["role"], "member");
    assert_eq!(rejoined["sharing"], false);
    assert_eq!(list(&base, &again).await["left"], json!([]));
    state
        .store
        .social_age_domain_for_test(id(&first), "example.test", 46);
    sweep_sessions(&state);
    assert_eq!(page(&base, &second).await["team"]["role"], "admin");
    assert_eq!(page(&base, &again).await["team"]["role"], "member");
    for person in [&again, &second] {
        call(&base, key(person), "DELETE", &leave, json!({})).await;
    }
    let back = work(&base, "first").await;
    assert_eq!(page(&base, &back).await["team"]["role"], "admin");
    assert_eq!(
        page(&base, &back).await["members"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[tokio::test]
async fn losing_access_hides_sessions_on_the_live_connection_and_after_reconnect() {
    for loss in ["removed", "left", "expired", "withdrawn"] {
        let (base, state) = serve(true).await;
        let owner = work(&base, "owner").await;
        let viewer = work(&base, "viewer").await;
        let team = create(&base, &owner).await;
        let (session, _, private) = team_session(&base, key(&owner), "Worker").await;
        share(&base, &owner).await;
        let device = key(&viewer);
        let room = call(&base, device, "POST", "rooms", json!({"name":"Unrelated"})).await;
        let ordinary = &room["room_id"];
        let (mut socket, registered) = connect(&base, device, "viewer-device").await;
        assert_eq!(registered.frame_type, FrameType::Ok);
        let joined = frame(
            &mut socket,
            FrameType::JoinRoom,
            json!({"room_id":ordinary}),
        )
        .await;
        assert_eq!(joined.frame_type, FrameType::Ok);
        let client = reqwest::Client::new();
        let team_url = format!("{base}/social/v1/team?team_id={team}");
        let before: Value = client
            .get(&team_url)
            .header("x-cowchat-key", device)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(before["people"][0]["sessions"][0]["id"], session);
        match loss {
            "removed" => {
                call(
                    &base,
                    key(&owner),
                    "DELETE",
                    &format!("teams/{team}/members/{}", id(&viewer)),
                    json!({}),
                )
                .await;
            }
            "left" => {
                call(
                    &base,
                    device,
                    "DELETE",
                    &format!("teams/{team}/membership"),
                    json!({}),
                )
                .await;
            }
            "expired" => {
                state
                    .store
                    .social_age_domain_for_test(id(&viewer), "example.test", 46);
                sweep_sessions(&state);
            }
            "withdrawn" => {
                sign_in(&base, &[("login", "viewer")]).await;
            }
            _ => unreachable!(),
        }
        let after = client
            .get(&team_url)
            .header("x-cowchat-key", device)
            .send()
            .await
            .unwrap();
        assert_eq!(after.status(), StatusCode::NOT_FOUND, "{loss}");
        // There is no conversation room yet. The session's private room must
        // stay inaccessible, and an ordinary room must survive the reconnect.
        state.broker.broadcast_to_room_all(
            &private,
            &Frame::event(
                FrameType::MessageReceived,
                json!({"room_id":private,"content":"private marker"}),
            ),
        );
        assert_no_marker(&mut socket, "private marker").await;
        drop(socket);
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            while !state.reconnect_mgr.is_stashed("viewer-device") {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let (mut socket, ok) = connect(&base, device, "viewer-device").await;
        assert_eq!(ok.payload["reconnected"], true, "{loss}: {ok:?}");
        assert_eq!(ok.payload["rooms"], json!([ordinary]));
        for room_id in [&team, &private] {
            let result = frame(&mut socket, FrameType::JoinRoom, json!({"room_id":room_id})).await;
            assert_eq!(result.frame_type, FrameType::Error, "{loss}: {result:?}");
        }
        refused(
            &base,
            device,
            "GET",
            &format!("team?team_id={team}"),
            json!({}),
            StatusCode::NOT_FOUND,
        )
        .await;
        assert_eq!(page(&base, &viewer).await["people"], json!([]));
        assert_eq!(list(&base, &viewer).await["teams"], json!([]));
    }
}

mod conversations;
