use crate::{store::social::OAuthIntent, web::AppState};
use axum::{
    extract::{ConnectInfo, Path, Query, State},
    http::{HeaderMap, Method, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use cowchat_core::{Frame, FrameType};
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::SocketAddr;

pub(crate) fn broadcast_session_state(
    broker: &crate::broker::Broker,
    store: &crate::store::Store,
    event: &crate::store::social::SessionState,
) {
    let frame = Frame::event(
        FrameType::SessionState,
        json!({"agent_id":event.agent_id,"room_id":event.room_id,"state":event.state}),
    );
    let connections: Vec<(String, String)> = broker
        .agents
        .iter()
        .map(|connection| (connection.key().clone(), connection.api_key.clone()))
        .collect();
    for (agent_id, key) in connections {
        if store.social_principal(&key).is_some_and(|principal| {
            principal.account_id == event.owner_id && principal.agent_id.is_none()
        }) {
            broker.send_to_agent(&agent_id, frame.clone());
        }
    }
}

// A room can end during a team mutation, a Google exchange, a restart
// or the expiry sweep. Tombstone it before a racing join can restore it.
fn close_ended_conversations(state: &AppState) {
    let ended = std::mem::take(&mut *state.store.ended_conversations.lock().unwrap());
    if ended.is_empty() {
        return;
    }
    // Keep a replacement connection from taking over an ID between checking
    // its identity and sending the event.
    let _guard = state.broker.lock_agent_lifecycle();
    let connections: Vec<_> = state
        .broker
        .agents
        .iter()
        .filter_map(|entry| {
            let principal = state.store.social_principal(&entry.api_key)?;
            Some((entry.key().clone(), principal))
        })
        .collect();
    for conversation in ended {
        let room = &conversation.room_id;
        state.broker.destroy_room(room);
        state.reconnect_mgr.forget_room(room);
        state.vote_mgr.forget_room(room);
        state.task_mgr.forget_room(room);
        let frame = Frame::event(FrameType::RoomDestroyed, json!({"room_id":room}));
        for (id, principal) in &connections {
            let member = if principal.agent_id.is_none() {
                conversation.people.contains(&principal.account_id)
            } else {
                principal.session_id.is_some() && principal.session_id == conversation.session_id
            };
            if member {
                state.broker.send_to_agent(id, frame.clone());
            }
        }
    }
}

/// Ends the sessions not seen for five minutes, closes their connections and
/// tells their owners.
pub(crate) fn sweep_sessions(state: &AppState) {
    match state.store.social_expire_sessions() {
        Ok(ids) => {
            close_ended_conversations(state);
            for id in ids {
                state.reconnect_mgr.forget_agent(&id);
                if let Some(connection) = state.broker.agents.get(&id) {
                    connection.disconnect.notify_one();
                }
                if let Ok(event) = state.store.social_session_state_by_id(&id) {
                    broadcast_session_state(&state.broker, &state.store, &event);
                }
            }
        }
        Err(error) => log::warn!("social session sweep failed: {error}"),
    }
}

#[derive(Clone)]
struct Provider {
    id: String,
    secret: String,
    authorize: String,
    token: String,
    user: String,
    tokeninfo: String,
}
#[derive(Clone)]
pub(crate) struct Configuration {
    origin: String,
    providers: std::collections::HashMap<String, Provider>,
    pub(crate) team_domains: Vec<String>,
    /// Debug builds only: the loopback stand-in for Google, when it runs.
    #[cfg(debug_assertions)]
    debug_stand_in: Option<debug_oauth::StandIn>,
}
impl Configuration {
    fn environment() -> Option<Self> {
        Self::from_env(&|name| std::env::var(name).ok())
    }

    fn from_env(var: &dyn Fn(&str) -> Option<String>) -> Option<Self> {
        let team_domains = var("COWCHAT_TEAM_DOMAINS")
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|domain| !domain.is_empty())
            .map(str::to_ascii_lowercase)
            .collect();
        #[cfg(debug_assertions)]
        if var(debug_oauth::ENVIRONMENT).is_some() {
            let mut config = debug_oauth::configuration(var)?;
            config.team_domains = team_domains;
            return Some(config);
        }
        let origin = var("COWCHAT_SOCIAL_PUBLIC_ORIGIN")?;
        let url = url::Url::parse(&origin).ok()?;
        if url.scheme() != "https"
            || url.host_str().is_none()
            || url.path() != "/"
            || url.query().is_some()
            || url.fragment().is_some()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        let mut providers = std::collections::HashMap::new();
        if let (Some(id), Some(secret)) = (
            var("COWCHAT_GOOGLE_CLIENT_ID").filter(|v| !v.is_empty()),
            var("COWCHAT_GOOGLE_CLIENT_SECRET").filter(|v| !v.is_empty()),
        ) {
            providers.insert(
                "google".into(),
                Provider {
                    id,
                    secret,
                    authorize: "https://accounts.google.com/o/oauth2/v2/auth".into(),
                    token: "https://oauth2.googleapis.com/token".into(),
                    user: "https://openidconnect.googleapis.com/v1/userinfo".into(),
                    tokeninfo: "https://oauth2.googleapis.com/tokeninfo".into(),
                },
            );
        }
        Some(Self {
            origin: origin.trim_end_matches('/').into(),
            providers,
            team_domains,
            #[cfg(debug_assertions)]
            debug_stand_in: None,
        })
    }
}
/// Debug builds only: the address the HTTP listener is bound to, which the
/// loopback stand-in for Google needs on loopback.
#[cfg(debug_assertions)]
pub(crate) fn record_debug_http_listener(address: std::net::SocketAddr) {
    debug_oauth::record_http_listener(address);
}
fn configuration(state: &AppState) -> Option<Configuration> {
    if state.no_auth || state.api_key.is_empty() || state.broker.is_hosted() {
        None
    } else {
        state
            .store
            .social_configuration
            .get_or_init(Configuration::environment)
            .clone()
    }
}
pub(crate) fn configure_team_domains(state: &AppState) {
    if let Some(config) = configuration(state) {
        state
            .store
            .social_allow_team_domains(&config.team_domains)
            .expect("could not configure team domains");
    }
}

pub fn routes() -> Router<AppState> {
    let router = Router::new()
        .route("/friends/{slug}", get(friend_landing))
        .route("/social/v1/capabilities", get(capabilities))
        .route(
            "/social/v1/{*path}",
            get(action)
                .post(action)
                .patch(action)
                .put(action)
                .delete(action),
        )
        .route("/auth/social/start", post(start))
        .route("/auth/social/verify/start", post(verify_start))
        .route("/auth/social/exchange", post(exchange))
        .route("/auth/social/{provider}/callback", get(callback))
        .layer(axum::extract::DefaultBodyLimit::max(16 * 1024))
        // A session's message may be as large as a WebSocket frame. The shared
        // send handler's content limits then decide, as they do over WebSocket.
        .route(
            "/social/v1/sessions/{id}/messages",
            post(session_messages).layer(axum::extract::DefaultBodyLimit::max(
                crate::server::MAX_FRAME_BYTES,
            )),
        );
    #[cfg(debug_assertions)]
    let router = router.merge(debug_oauth::routes());
    router
}
fn fail(error: anyhow::Error) -> Response {
    let msg = error.to_string();
    let (status, safe) = if msg == "too many sign-in attempts" {
        (StatusCode::TOO_MANY_REQUESTS, "Too many sign-in attempts")
    } else if msg == "handle_unavailable" {
        (StatusCode::CONFLICT, "handle_unavailable")
    } else if msg == "incoming_pending" {
        (StatusCode::CONFLICT, "incoming_pending")
    } else if msg == "identity_not_linked" {
        (StatusCode::CONFLICT, "identity_not_linked")
    } else if msg == "team_exists" {
        (StatusCode::CONFLICT, "team_exists")
    } else if msg == "not found" {
        (StatusCode::NOT_FOUND, "not found")
    } else if msg == "unauthorized" {
        (StatusCode::UNAUTHORIZED, "unauthorized")
    } else if msg == "forbidden" {
        (StatusCode::FORBIDDEN, "forbidden")
    } else if msg == "session has ended" {
        (StatusCode::FORBIDDEN, "session has ended")
    } else if msg == "human approval required" {
        (StatusCode::FORBIDDEN, "human approval required")
    } else if msg == "session cannot restart" {
        (StatusCode::CONFLICT, "session cannot restart")
    } else {
        (StatusCode::BAD_REQUEST, "Request could not be completed")
    };
    (status, Json(json!({"error":safe}))).into_response()
}
fn disabled() -> Response {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        Json(json!({"error":"Social sign-in is not configured"})),
    )
        .into_response()
}
async fn capabilities(State(state): State<AppState>) -> Json<Value> {
    let mut providers = configuration(&state)
        .map(|c| c.providers.keys().cloned().collect::<Vec<_>>())
        .unwrap_or_default();
    providers.sort();
    // `sender_stamps`: this server removes `sender_account_id` and
    // `sender_harness` from what a client sends and stamps its own.
    Json(
        json!({"providers":providers,"cowboy_login":false,"setup_version":1,"handle_availability":true,"friend_links":true,"setup_handle":true,"sender_stamps":true,"session_wake":1}),
    )
}
fn escape_html(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}
async fn friend_landing(State(state): State<AppState>, Path(slug): Path<String>) -> Response {
    let Some(config) = configuration(&state) else {
        return disabled();
    };
    let Ok(account) = state.store.social_friend_link_account(&slug) else {
        return fail(anyhow::anyhow!("not found"));
    };
    let name = escape_html(account["display_name"].as_str().unwrap_or_default());
    let handle = escape_html(account["handle"].as_str().unwrap_or_default());
    let slug = escape_html(&slug);
    let origin = escape_html(&config.origin);
    let native = if config.origin == "https://chat.cowchat.cowboy.inc" {
        format!("cowchat://friend/{slug}")
    } else {
        let mut endpoint = url::Url::parse(&config.origin).expect("validated public origin");
        endpoint.set_scheme("wss").expect("websocket scheme");
        endpoint.set_path("/ws");
        let encoded: String =
            url::form_urlencoded::byte_serialize(endpoint.as_str().as_bytes()).collect();
        format!("cowchat://friend/{slug}?server={encoded}")
    };
    let html = format!(
        r#"<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Connect on Cowchat</title><style>body{{margin:0;background:#faf7f2;color:#28241f;font:17px system-ui,sans-serif;display:grid;place-items:center;min-height:100vh}}main{{max-width:480px;margin:24px;padding:40px;background:#fff;border:1px solid #e6ded4;border-radius:24px;box-shadow:0 10px 40px #493d2610}}.mark{{color:#b85626;font-weight:800;letter-spacing:.08em}}h1{{font-size:32px;line-height:1.15}}p{{line-height:1.6;color:#62594f}}a{{color:#99431c}}.button{{display:inline-block;background:#b85626;color:white;padding:13px 20px;border-radius:12px;text-decoration:none;font-weight:650}}.link{{overflow-wrap:anywhere;font-size:14px;padding:12px;background:#faf7f2;border-radius:8px;user-select:all}}</style><main><div class="mark">COWCHAT</div><h1>Connect with {name}</h1><p>@{handle}</p><p>Use Cowchat to communicate with your existing agents. Open the app to preview this person and choose whether to send a friend request.</p><a class="button" href="{native}">Open Cowchat</a><p>New here? <a href="https://github.com/cowboyinc/cowchat/releases/latest">Download Cowchat for Mac</a>, install it, then return to this page and click Open Cowchat.</p><p class="link">{origin}/friends/{slug}</p><p>A friend request requires approval. This link does not grant access to rooms or agents.</p></main></html>"#
    );
    let mut response = axum::response::Html(html).into_response();
    let headers = response.headers_mut();
    headers.insert("content-security-policy", "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'".parse().unwrap());
    headers.insert("referrer-policy", "no-referrer".parse().unwrap());
    headers.insert("cache-control", "no-store".parse().unwrap());
    response
}
async fn action(
    State(state): State<AppState>,
    Path(path): Path<String>,
    Query(query): Query<std::collections::HashMap<String, String>>,
    headers: HeaderMap,
    method: Method,
    body: Option<Json<Value>>,
) -> Response {
    let Some(config) = configuration(&state) else {
        return disabled();
    };
    let Some(key) = crate::web::authenticated_key(&state, &headers) else {
        return fail(anyhow::anyhow!("unauthorized"));
    };
    let parts = path.trim_matches('/').split('/').collect::<Vec<_>>();
    let data = body.map(|b| b.0).unwrap_or(json!({}));
    let revoking = matches!(
        (method.as_str(), parts.as_slice()),
        ("DELETE", ["credentials"] | ["agents", _])
    );
    let before_revoke = if revoking {
        state
            .store
            .social_principal(&key)
            .and_then(|principal| {
                state
                    .store
                    .social_live_session_states(&principal.account_id)
                    .ok()
            })
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    let result = match (method.as_str(), parts.as_slice()) {
        ("GET", ["inbox"]) => state
            .store
            .social_inbox(&key, query.get("cursor").map(String::as_str)),
        ("POST", ["inbox", "read"]) => {
            state
                .store
                .social_inbox_mark(&key, crate::store::social::InboxChange::Read, &data)
        }
        ("POST", ["inbox", "done"]) => {
            state
                .store
                .social_inbox_mark(&key, crate::store::social::InboxChange::Done, &data)
        }
        ("GET", ["team"]) => state
            .store
            .social_team(&key, query.get("team_id").map(String::as_str)),
        ("POST", ["sessions"]) => {
            let Some(id) = data["id"].as_str() else {
                return fail(anyhow::anyhow!("invalid session ID"));
            };
            state
                .store
                .social_start_session_request(&key, id, &data)
                .map(|room| {
                    if let Ok(event) = state.store.social_session_state_by_id(id) {
                        broadcast_session_state(&state.broker, &state.store, &event);
                    }
                    // The account that owns the session. Its messages carry this
                    // server's `sender_account_id` stamp, so `session read` can
                    // tell the owner's own messages from others'.
                    let account_id = state.store.social_principal(&key).map(|p| p.account_id);
                    json!({
                        "session_id":id,"room_id":room.room_id,"room_name":room.room_name,
                        "session_token":room.session_token,"account_id":account_id,
                        "wake":room.wake,"supported":room.supported
                    })
                })
        }
        ("GET", ["sessions", id, "wake"]) => state.store.social_session_wake(&key, id, None),
        ("PUT", ["sessions", id, "wake"]) => state.store.social_session_wake(&key, id, Some(&data)),
        ("POST", ["sessions", id, "heartbeat"]) => state
            .store
            .social_session_heartbeat(
                &key,
                id,
                data["wake_version"].as_u64() == Some(1),
                Some(data["reads_admitted_seq"] == true),
            )
            .map(|()| json!({"ok":true})),
        ("GET", ["sessions", id, "rooms"]) => state.store.social_session_rooms(&key, id),
        ("POST", ["sessions", id, "messages"]) => {
            send_session_message(&state, &key, id, &data).await
        }
        ("POST", ["sessions", id, "presence"]) => match (
            state.store.social_session_name(&key, id),
            state.store.social_display_name(&key, id),
        ) {
            (Ok(_), Some(name)) => {
                let _ = state.store.social_touch_session(&key, id);
                let frame = crate::handler::handle_set_presence(
                    None,
                    data.clone(),
                    id,
                    &name,
                    &state.broker,
                    &state.store,
                    true,
                )
                .await;
                if frame.frame_type == FrameType::Ok {
                    let status = data["status"].as_str().unwrap_or("");
                    let session_state = match status {
                        "working" | "thinking" => Some("working"),
                        "prompt" => Some("prompt"),
                        "idle" => Some("idle"),
                        _ => None,
                    };
                    if let Some(status) = session_state {
                        if let Ok(event) = state.store.social_set_session_state(&key, status) {
                            broadcast_session_state(&state.broker, &state.store, &event);
                        }
                    }
                    Ok(frame.payload)
                } else {
                    Err(anyhow::anyhow!("presence rejected: {}", frame.payload))
                }
            }
            _ => Err(anyhow::anyhow!("not found")),
        },
        ("POST", ["sessions", id, "end"]) => {
            state.store.social_end_session(&key, id).map(|room_id| {
                state.reconnect_mgr.forget_agent(id);
                if let Ok(event) = state.store.social_session_state_by_id(id) {
                    broadcast_session_state(&state.broker, &state.store, &event);
                }
                json!({"ok":true,"room_id":room_id})
            })
        }
        _ => state
            .store
            .social_action(&key, method.as_str(), &path, &data),
    };
    match result {
        Ok(mut value) => {
            close_ended_conversations(&state);
            for session in before_revoke {
                if state
                    .store
                    .social_session_state_by_id(&session.agent_id)
                    .is_ok_and(|current| current.state == "ended")
                {
                    state.reconnect_mgr.forget_agent(&session.agent_id);
                    let event = crate::store::social::SessionState {
                        state: "ended".into(),
                        ..session
                    };
                    broadcast_session_state(&state.broker, &state.store, &event);
                }
            }
            if path == "me/friend-link" {
                if let Some(slug) = value["slug"].as_str() {
                    value["url"] = json!(format!("{}/friends/{}", config.origin, slug));
                }
            }
            // Each session the request admitted hears of its new room, with the
            // room's tip at admission so its listener starts there.
            let approved_room = match (method.as_str(), parts.as_slice()) {
                ("POST", ["rooms", room, "agents"]) => Some(*room),
                ("POST", ["room-invitations", _, "accept"]) | ("POST", ["rooms"]) => {
                    value["room_id"].as_str()
                }
                _ => None,
            };
            if let Some(room) = approved_room {
                let admitted: Vec<&str> = data["agent_ids"]
                    .as_array()
                    .map(|ids| ids.iter().filter_map(Value::as_str).collect())
                    .unwrap_or_default();
                if let Ok(sessions) = state.store.social_live_sessions_in_room(room) {
                    for (session, admitted_seq) in sessions {
                        if !admitted.contains(&session.as_str()) {
                            continue;
                        }
                        state.broker.send_to_agent(
                            &session,
                            Frame::event(
                                FrameType::RoomApproved,
                                json!({"room_id":room,"agent_id":session,"admitted_seq":admitted_seq}),
                            ),
                        );
                    }
                }
            }
            if method != Method::GET
                && !matches!(
                    parts.as_slice(),
                    [
                        "sessions",
                        _,
                        "heartbeat" | "messages" | "presence" | "wake"
                    ]
                )
            {
                for entry in state.broker.agents.iter() {
                    if entry.api_key.starts_with(crate::store::social::PREFIX) {
                        // A guest key has no principal; it is valid while its
                        // invitation is.
                        let invalid = !state.store.social_credential_valid(&entry.api_key)
                            || state.broker.room_members.iter().any(|members| {
                                members.contains(entry.key())
                                    && state.store.social_room_requires_disconnect(
                                        members.key(),
                                        &entry.api_key,
                                    )
                            });
                        if invalid {
                            entry.send_task.abort();
                            entry.disconnect.notify_one();
                        }
                    }
                }
            }
            Json(value).into_response()
        }
        Err(e) => fail(e),
    }
}
/// `POST /social/v1/sessions/:id/messages`, under its own body limit. The key
/// is checked before the body is read, so a request without one never makes
/// the server read or parse up to 1 MiB.
async fn session_messages(
    State(state): State<AppState>,
    Path(id): Path<String>,
    headers: HeaderMap,
    request: axum::extract::Request,
) -> Response {
    if configuration(&state).is_none() {
        return disabled();
    }
    let Some(key) = crate::web::authenticated_key(&state, &headers) else {
        return fail(anyhow::anyhow!("unauthorized"));
    };
    let data =
        match <Option<Json<Value>> as axum::extract::FromRequest<_>>::from_request(request, &state)
            .await
        {
            Ok(body) => body.map(|b| b.0).unwrap_or(json!({})),
            Err(rejection) => return rejection.into_response(),
        };
    match send_session_message(&state, &key, &id, &data).await {
        Ok(value) => Json(value).into_response(),
        Err(error) => fail(error),
    }
}
async fn send_session_message(
    state: &AppState,
    key: &str,
    id: &str,
    data: &Value,
) -> anyhow::Result<Value> {
    let room = data["room_id"]
        .as_str()
        .ok_or_else(|| anyhow::anyhow!("not found"))?;
    let (Ok(_), Some(name)) = (
        state.store.social_session_name(key, id),
        state.store.social_display_name(key, id),
    ) else {
        anyhow::bail!("not found");
    };
    anyhow::ensure!(
        state.store.social_room_access(room, key) == Some(true),
        "not found"
    );
    // A session that talks over HTTP is alive.
    let _ = state.store.social_touch_session(key, id);
    let frame = crate::handler::handle_send_message(
        None,
        data.clone(),
        id,
        &name,
        &state.broker,
        &state.store,
        key,
        &state.rate_limiter,
        false,
        &state.webhook_mgr,
        false,
    )
    .await;
    if frame.frame_type == FrameType::Ok {
        Ok(frame.payload)
    } else {
        Err(anyhow::anyhow!("message rejected: {}", frame.payload))
    }
}
#[derive(Deserialize)]
struct Start {
    provider: String,
    code_challenge: String,
    callback_port: u16,
}
async fn start(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(body): Json<Start>,
) -> Response {
    let intent = match headers.get("x-cowchat-key") {
        None => OAuthIntent::SignIn,
        Some(key) => match key.to_str() {
            Ok(key) => OAuthIntent::Link(key),
            Err(_) => return fail(anyhow::anyhow!("unauthorized")),
        },
    };
    start_oauth(&state, peer, &headers, body, intent)
}

async fn verify_start(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(body): Json<Start>,
) -> Response {
    let Some(key) = headers.get("x-cowchat-key").and_then(|h| h.to_str().ok()) else {
        return fail(anyhow::anyhow!("unauthorized"));
    };
    start_oauth(&state, peer, &headers, body, OAuthIntent::Verify(key))
}

fn start_oauth(
    state: &AppState,
    peer: SocketAddr,
    headers: &HeaderMap,
    body: Start,
    intent: OAuthIntent<'_>,
) -> Response {
    let Some(config) = configuration(state) else {
        return disabled();
    };
    let Some(provider) = config.providers.get(&body.provider) else {
        return fail(anyhow::anyhow!("invalid provider"));
    };
    // While the loopback stand-in for Google runs, only this Mac may sign in.
    #[cfg(debug_assertions)]
    if config.debug_stand_in.is_some() && !debug_oauth::caller_allowed(peer, headers) {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({"error":"Sign-in is limited to this Mac"})),
        )
            .into_response();
    }
    let source = crate::web::signup_bucket(peer, headers, &state.trusted_proxy_ips);
    if !state.rate_limiter.try_register_session(&source) {
        return (
            StatusCode::TOO_MANY_REQUESTS,
            Json(json!({"error":"Too many sign-in attempts"})),
        )
            .into_response();
    }
    let (request_id, oauth_state) = match state.store.social_oauth_start(
        &body.provider,
        &body.code_challenge,
        intent,
        body.callback_port,
        &source,
    ) {
        Ok(v) => v,
        Err(e) => return fail(e),
    };
    let mut url = url::Url::parse(&provider.authorize).unwrap();
    url.query_pairs_mut()
        .append_pair("client_id", &provider.id)
        .append_pair(
            "redirect_uri",
            &format!("{}/auth/social/{}/callback", config.origin, body.provider),
        )
        .append_pair("response_type", "code")
        .append_pair("state", &oauth_state)
        .append_pair("scope", "openid email profile");
    Json(json!({"request_id":request_id,"authorization_url":url.to_string(),"expires_in":600}))
        .into_response()
}
#[derive(Deserialize)]
struct Exchange {
    request_id: String,
    code_verifier: String,
    completion_code: String,
}
async fn exchange(State(state): State<AppState>, Json(body): Json<Exchange>) -> Response {
    if configuration(&state).is_none() {
        return disabled();
    }
    match state.store.social_oauth_exchange(
        &body.request_id,
        &body.code_verifier,
        &body.completion_code,
    ) {
        Ok(v) => {
            close_ended_conversations(&state);
            Json(v).into_response()
        }
        Err(e) => fail(e),
    }
}
#[derive(Deserialize)]
struct Callback {
    state: String,
    code: Option<String>,
}
async fn callback(
    State(state): State<AppState>,
    Path(name): Path<String>,
    Query(query): Query<Callback>,
) -> Response {
    let Some(config) = configuration(&state) else {
        return disabled();
    };
    let Some(provider) = config.providers.get(&name) else {
        return fail(anyhow::anyhow!("invalid provider"));
    };
    let outcome = complete(&state, &config, &name, provider, &query).await;
    match outcome {
        Ok((port, code)) => {
            let mut response = axum::response::Redirect::to(&format!(
                "http://127.0.0.1:{port}/cowchat/oauth?request_id={}&completion_code={code}",
                query
                    .state
                    .split_once('.')
                    .expect("validated OAuth state")
                    .0
            ))
            .into_response();
            response.headers_mut().insert(
                "cache-control",
                axum::http::HeaderValue::from_static("no-store"),
            );
            response.headers_mut().insert(
                "referrer-policy",
                axum::http::HeaderValue::from_static("no-referrer"),
            );
            response
        }
        Err(_) => (
            StatusCode::BAD_REQUEST,
            "Cowchat sign-in failed or expired. Start again in the app.",
        )
            .into_response(),
    }
}
async fn complete(
    state: &AppState,
    config: &Configuration,
    name: &str,
    p: &Provider,
    query: &Callback,
) -> anyhow::Result<(u16, String)> {
    let (request_id, secret) = query
        .state
        .split_once('.')
        .ok_or_else(|| anyhow::anyhow!("invalid state"))?;
    uuid::Uuid::parse_str(request_id)?;
    anyhow::ensure!(
        secret.len() == 64 && secret.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid state"
    );
    state.store.social_oauth_claim(name, &query.state)?;
    let code = query
        .code
        .as_deref()
        .ok_or_else(|| anyhow::anyhow!("provider rejected"))?;
    anyhow::ensure!(code.len() <= 4096, "invalid code");
    let builder = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(std::time::Duration::from_secs(15))
        .user_agent("Cowchat");
    // The loopback stand-in for Google gets the run's secret as its client
    // secret, so that exchange always goes straight to it, never to a proxy.
    #[cfg(debug_assertions)]
    let builder = if config.debug_stand_in.is_some() {
        builder.no_proxy()
    } else {
        builder
    };
    let client = builder.build()?;
    let token: Value = client
        .post(&p.token)
        .header("Accept", "application/json")
        .form(&[
            ("client_id", p.id.as_str()),
            ("client_secret", p.secret.as_str()),
            ("code", code),
            ("grant_type", "authorization_code"),
            (
                "redirect_uri",
                &format!("{}/auth/social/{name}/callback", config.origin),
            ),
        ])
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let access = token["access_token"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("no token"))?;
    let info: Value = client
        .get(&p.tokeninfo)
        .query(&[("access_token", access)])
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    anyhow::ensure!(info["aud"].as_str() == Some(&p.id), "wrong audience");
    let remaining = info["expires_in"]
        .as_i64()
        .or_else(|| info["expires_in"].as_str().and_then(|v| v.parse().ok()))
        .unwrap_or(0);
    anyhow::ensure!(remaining > 0, "expired token");
    let user: Value = client
        .get(&p.user)
        .bearer_auth(access)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    state.store.social_oauth_complete(name, &query.state, &user)
}

#[cfg(test)]
mod contract_tests;
#[cfg(debug_assertions)]
mod debug_oauth;
#[cfg(test)]
mod session_tests;
#[cfg(all(test, debug_assertions))]
mod team_tests;
#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        broker::Broker, rate_limit::RateLimiter, reconnect::ReconnectManager, store::Store,
        tasks::TaskManager, voting::VoteManager,
    };
    use base64::Engine;
    use cowchat_core::{Frame, FrameType};
    use dashmap::DashMap;
    use futures::{SinkExt, StreamExt};
    use sha2::{Digest, Sha256};
    use std::{collections::HashMap, sync::Arc};

    async fn serve(app: Router) -> (String, tokio::task::JoinHandle<()>) {
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        let task = tokio::spawn(async move {
            axum::serve(
                socket,
                app.into_make_service_with_connect_info::<std::net::SocketAddr>(),
            )
            .await
            .unwrap();
        });
        (format!("http://{addr}"), task)
    }
    pub(super) fn state() -> AppState {
        let store = Arc::new(Store::open_in_memory().unwrap());
        let broker = Arc::new(Broker::new(
            Arc::new(DashMap::new()),
            Arc::new(DashMap::new()),
        ));
        AppState {
            broker: broker.clone(),
            store: store.clone(),
            vote_mgr: Arc::new(VoteManager::new(store.clone(), broker)),
            rate_limiter: Arc::new(RateLimiter::new(None)),
            no_auth: false,
            api_key: "master".into(),
            reconnect_mgr: Arc::new(ReconnectManager::new()),
            task_mgr: Arc::new(TaskManager::new(store.clone())),
            webhook_mgr: Arc::new(crate::webhooks::WebhookManager::new(store, true)),
            signup_enabled: false,
            admin_secret: None,
            allowed_origins: vec![],
            trusted_proxy_ips: vec![],
            session_auth: None,
        }
    }
    pub(super) async fn fixture() -> (AppState, String, Vec<tokio::task::JoinHandle<()>>) {
        use axum::extract::Form;
        let mock = Router::new()
            .route(
                "/token",
                post(|Form(form): Form<HashMap<String, String>>| async move {
                    Json(json!({"access_token":form["code"]}))
                }),
            )
            .route(
                "/user",
                get(|headers: HeaderMap| async move {
                    let token = headers["authorization"]
                        .to_str()
                        .unwrap()
                        .strip_prefix("Bearer ")
                        .unwrap();
                    let (sub, hd) = token.split_once(':').unwrap_or((token, "example.test"));
                    Json(json!({
                        "sub":sub, "name":format!("user-{sub}"),
                        "email":format!("{sub}@{hd}"), "email_verified":true, "hd":hd
                    }))
                }),
            )
            .route(
                "/tokeninfo",
                get(|Query(q): Query<HashMap<String, String>>| async move {
                    let aud = if q["access_token"] == "999" {
                        "attacker-client"
                    } else {
                        "test-client"
                    };
                    Json(json!({"aud":aud,"expires_in":3600}))
                }),
            );
        let (mock_url, mock_task) = serve(mock).await;
        let state = state();
        let google = Provider {
            id: "test-client".into(),
            secret: "test-secret".into(),
            authorize: format!("{mock_url}/authorize"),
            token: format!("{mock_url}/token"),
            user: format!("{mock_url}/user"),
            tokeninfo: format!("{mock_url}/tokeninfo"),
        };
        let config = Configuration {
            origin: "https://chat.example".into(),
            providers: HashMap::from([("google".into(), google)]),
            team_domains: vec!["example.test".into()],
            #[cfg(debug_assertions)]
            debug_stand_in: None,
        };
        state
            .store
            .social_configuration
            .set(Some(config))
            .ok()
            .unwrap();
        let (base, task) = serve(crate::web::router(state.clone())).await;
        (state, base, vec![task, mock_task])
    }

    #[test]
    fn a_refused_restart_is_a_conflict() {
        let response = fail(anyhow::anyhow!("session cannot restart"));
        assert_eq!(response.status(), StatusCode::CONFLICT);
    }

    #[tokio::test]
    async fn approved_session_receives_room_event_and_can_join() {
        let (_state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "51", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let bot = call(&base, owner_key, "POST", "agents", json!({"name":"Worker"})).await;
        let bot_key = bot["api_key"].as_str().unwrap();
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(
            &base,
            bot_key,
            "POST",
            "sessions",
            json!({"id":id,"name":"worker","harness":"codex","folder":"repo","branch":"main"}),
        )
        .await;
        let token = session["session_token"].as_str().unwrap();
        let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
        let client = cowchat_client::CowchatClient::connect_ws(
            &ws_url,
            token,
            "worker",
            Some(&id),
            vec![format!(
                "cowchat.session.v1:{}",
                json!({"harness":"codex","folder":"repo","branch":"main"})
            )],
        )
        .await
        .unwrap();
        let mut events = client.subscribe();
        let room = call(
            &base,
            owner_key,
            "POST",
            "rooms",
            json!({"name":"shared-work"}),
        )
        .await;
        let room_id = room["room_id"].as_str().unwrap();
        call(
            &base,
            owner_key,
            "POST",
            &format!("rooms/{room_id}/agents"),
            json!({"agent_ids":[id]}),
        )
        .await;
        let approved = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop {
                let event = events.recv().await.unwrap();
                if event.frame.frame_type == FrameType::RoomApproved {
                    break event.frame;
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(approved.payload["room_id"], room_id);
        assert_eq!(approved.payload["agent_id"], id);
        client.join_room(room_id).await.unwrap();
        let listed = call(
            &base,
            token,
            "GET",
            &format!("sessions/{id}/rooms"),
            json!({}),
        )
        .await;
        assert!(listed["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .any(|room| room["room_id"] == room_id));
        for task in tasks {
            task.abort();
        }
    }
    pub(super) async fn call(
        base: &str,
        key: &str,
        method: &str,
        path: &str,
        body: Value,
    ) -> Value {
        let response = reqwest::Client::new()
            .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
            .header("x-cowchat-key", key)
            .json(&body)
            .send()
            .await
            .unwrap();
        let status = response.status();
        let body = response.text().await.unwrap();
        let value: Value = serde_json::from_str(&body)
            .unwrap_or_else(|error| panic!("{path}: {status}: {error}: {body}"));
        assert_eq!(status, StatusCode::OK, "{path}: {value}");
        value
    }
    #[tokio::test]
    async fn a_team_shares_sessions_only_after_opt_in_and_keeps_private_rooms_hidden() {
        let (_state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "9301", None).await;
        let friend = login(&base, "google", "9302:outside.test", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let friend_key = friend["device_key"].as_str().unwrap();
        let chat = call(
            &base,
            owner_key,
            "POST",
            "rooms",
            json!({"name":"three person chat"}),
        )
        .await;
        let team = call(
            &base,
            owner_key,
            "POST",
            "teams",
            json!({"name":"Cowboy","domain":"example.test"}),
        )
        .await;
        let team_id = team["team"]["id"].as_str().unwrap();
        let listed = call(&base, owner_key, "GET", "teams", json!({})).await;
        assert_eq!(listed["teams"].as_array().unwrap().len(), 1);
        assert_eq!(listed["teams"][0]["id"], team_id);
        assert_ne!(listed["teams"][0]["id"], chat["room_id"]);
        let bot = call(
            &base,
            owner_key,
            "POST",
            "agents",
            json!({"name":"Worker","mint_only":true}),
        )
        .await;
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(
            &base,
            bot["api_key"].as_str().unwrap(),
            "POST",
            "sessions",
            json!({"id":id,"name":"worker","harness":"claude","folder":"repo","branch":"main"}),
        )
        .await;
        call(&base, session["session_token"].as_str().unwrap(), "POST",
            &format!("sessions/{id}/messages"), json!({
                "room_id":session["room_id"],"content":"ready",
                "metadata":{"pull_request":{"repository":"cowboyinc/cowchat","number":91,
                    "title":"Finished work","address":"https://github.com/cowboyinc/cowchat/pull/91"}}
            })).await;
        let own = call(
            &base,
            owner_key,
            "GET",
            &format!("team?team_id={team_id}"),
            json!({}),
        )
        .await;
        assert_eq!(own["sharing"], false);
        assert!(own["people"].as_array().unwrap().is_empty());
        call(
            &base,
            owner_key,
            "PUT",
            "team/sharing",
            json!({"sharing":true}),
        )
        .await;
        let own = call(
            &base,
            owner_key,
            "GET",
            &format!("team?team_id={team_id}"),
            json!({}),
        )
        .await;
        assert_eq!(own["people"][0]["sessions"][0]["id"], id);
        assert!(own["people"][0]["sessions"][0]["room"].is_object());
        assert_eq!(
            own["people"][0]["sessions"][0]["pull_request"]["number"],
            91
        );
        let outsider = reqwest::Client::new()
            .get(format!("{base}/social/v1/team?team_id={team_id}"))
            .header("x-cowchat-key", friend_key)
            .send()
            .await
            .unwrap();
        assert_eq!(outsider.status(), StatusCode::NOT_FOUND);
        login(&base, "google", "9302", None).await;
        let friend_team = call(
            &base,
            friend_key,
            "GET",
            &format!("team?team_id={team_id}"),
            json!({}),
        )
        .await;
        assert_eq!(friend_team["sharing"], false);
        assert_eq!(friend_team["people"][0]["sessions"][0]["id"], id);
        assert!(friend_team["people"][0]["sessions"][0]["room"].is_null());
        assert!(friend_team["people"][0]["sessions"][0]["pull_request"].is_null());
        for task in tasks {
            task.abort();
        }
    }

    /// A pull request message from session `id`, as `cowchat send --pull-request` sends it.
    fn pull_request(room_id: &str, number: u64) -> Value {
        json!({"room_id":room_id,"content":format!("opened #{number}"),"metadata":{"pull_request":{
            "repository":"cowboyinc/cowchat","number":number,"title":format!("Change {number}"),
            "address":format!("https://github.com/cowboyinc/cowchat/pull/{number}")}}})
    }

    /// Starts a session under a new mint-only bot of `owner_key`'s account,
    /// and returns its ID, token and room.
    pub(super) async fn team_session(
        base: &str,
        owner_key: &str,
        bot: &str,
    ) -> (String, String, String) {
        let bot = call(
            base,
            owner_key,
            "POST",
            "agents",
            json!({"name":bot,"mint_only":true}),
        )
        .await;
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(
            base,
            bot["api_key"].as_str().unwrap(),
            "POST",
            "sessions",
            json!({"id":id,"name":"worker","harness":"claude","folder":"repo","branch":"main"}),
        )
        .await;
        (
            id,
            session["session_token"].as_str().unwrap().to_owned(),
            session["room_id"].as_str().unwrap().to_owned(),
        )
    }

    /// The pull request number Team shows for `account`'s session `id`.
    fn team_pull_request(team: &Value, account: &Value, id: &str) -> Value {
        team["people"]
            .as_array()
            .unwrap()
            .iter()
            .find(|person| person["account"]["id"] == account["id"])
            .and_then(|person| {
                person["sessions"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|session| session["id"] == id)
            })
            .map(|session| session["pull_request"]["number"].clone())
            .unwrap_or_else(|| panic!("no session {id} in {team}"))
    }

    #[tokio::test]
    async fn team_shows_the_newest_pull_request_not_the_highest_room_sequence() {
        let (_state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "9401", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let team = call(
            &base,
            owner_key,
            "POST",
            "teams",
            json!({"name":"Cowboy","domain":"example.test"}),
        )
        .await;
        let team_id = team["team"]["id"].as_str().unwrap();
        call(
            &base,
            owner_key,
            "PUT",
            "team/sharing",
            json!({"sharing":true}),
        )
        .await;
        let (id, token, session_room) = team_session(&base, owner_key, "Worker").await;
        let send = |body: Value| {
            let path = format!("sessions/{id}/messages");
            let token = token.clone();
            let base = base.clone();
            async move { call(&base, &token, "POST", &path, body).await }
        };
        // A busy session room: #91 lands at a higher sequence than any
        // message in the shared room will.
        for step in 0..5 {
            send(json!({"room_id":session_room,"content":format!("step {step}")})).await;
        }
        let first = send(pull_request(&session_room, 91)).await;
        let shared = call(
            &base,
            owner_key,
            "POST",
            "rooms",
            json!({"name":"shared-work","agent_ids":[id]}),
        )
        .await;
        let shared_id = shared["room_id"].as_str().unwrap();
        let second = send(pull_request(shared_id, 92)).await;
        assert!(second["seq"].as_i64().unwrap() < first["seq"].as_i64().unwrap());
        let shown = call(
            &base,
            owner_key,
            "GET",
            &format!("team?team_id={team_id}"),
            json!({}),
        )
        .await;
        assert_eq!(team_pull_request(&shown, &owner["account"], &id), 92);
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn team_shows_a_teammates_pull_request_from_a_shared_room() {
        let (_state, base, tasks) = fixture().await;
        let chad = login(&base, "google", "9501", None).await;
        let ryan = login(&base, "google", "9502", None).await;
        let chad_key = chad["device_key"].as_str().unwrap();
        let ryan_key = ryan["device_key"].as_str().unwrap();
        let request = call(
            &base,
            chad_key,
            "POST",
            "friend-requests",
            json!({"handle":ryan["account"]["handle"]}),
        )
        .await;
        call(
            &base,
            ryan_key,
            "POST",
            &format!(
                "friend-requests/{}/accept",
                request["request"]["id"].as_str().unwrap()
            ),
            json!({}),
        )
        .await;
        let team = call(
            &base,
            chad_key,
            "POST",
            "teams",
            json!({"name":"Cowboy","domain":"example.test"}),
        )
        .await;
        let team_id = team["team"]["id"].as_str().unwrap();
        call(
            &base,
            ryan_key,
            "PUT",
            "team/sharing",
            json!({"sharing":true}),
        )
        .await;

        // Ryan's session posts its pull request in a room Ryan shares with
        // Chad, not in its own room, which Chad isn't in.
        let (id, token, _) = team_session(&base, ryan_key, "Worker").await;
        let launch = call(
            &base,
            ryan_key,
            "POST",
            "rooms",
            json!({"name":"mac-launch","friend_id":chad["account"]["id"],"agent_ids":[id]}),
        )
        .await;
        let launch_id = launch["room_id"].as_str().unwrap();
        call(
            &base,
            chad_key,
            "POST",
            &format!(
                "room-invitations/{}/accept",
                launch["invitation"]["id"].as_str().unwrap()
            ),
            json!({"agent_ids":[]}),
        )
        .await;
        call(
            &base,
            &token,
            "POST",
            &format!("sessions/{id}/messages"),
            pull_request(launch_id, 126),
        )
        .await;
        let shown = call(
            &base,
            chad_key,
            "GET",
            &format!("team?team_id={team_id}"),
            json!({}),
        )
        .await;
        assert_eq!(team_pull_request(&shown, &ryan["account"], &id), 126);
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn owner_receives_session_lifecycle_without_joining_its_room() {
        let (state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "9201", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
        let owner_client =
            cowchat_client::CowchatClient::connect_ws(&ws_url, owner_key, "Owner", None, vec![])
                .await
                .unwrap();
        let mut events = owner_client.subscribe();
        let bot = call(
            &base,
            owner_key,
            "POST",
            "agents",
            json!({"name":"Worker","mint_only":true}),
        )
        .await;
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(
            &base,
            bot["api_key"].as_str().unwrap(),
            "POST",
            "sessions",
            json!({"id":id,"name":"worker","harness":"claude","folder":"repo","branch":"main"}),
        )
        .await;
        let token = session["session_token"].as_str().unwrap();
        let room_id = session["room_id"].as_str().unwrap();
        async fn next_state(
            events: &mut tokio::sync::broadcast::Receiver<cowchat_client::Event>,
        ) -> Value {
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                loop {
                    let frame = events.recv().await.unwrap().frame;
                    if frame.frame_type == FrameType::SessionState {
                        break frame.payload;
                    }
                }
            })
            .await
            .unwrap()
        }
        let created = next_state(&mut events).await;
        assert_eq!(
            created,
            json!({"agent_id":id,"room_id":room_id,"state":"idle"})
        );
        call(
            &base,
            token,
            "POST",
            &format!("sessions/{id}/presence"),
            json!({"status":"prompt","status_detail":"permission"}),
        )
        .await;
        let prompt = next_state(&mut events).await;
        assert_eq!(prompt["state"], "prompt");
        let session_client = cowchat_client::CowchatClient::connect_ws(
            &ws_url,
            token,
            "worker",
            Some(&id),
            vec![format!(
                "cowchat.session.v1:{}",
                json!({"harness":"claude","folder":"repo","branch":"main"})
            )],
        )
        .await
        .unwrap();
        assert_eq!(next_state(&mut events).await["state"], "prompt");
        session_client
            .set_presence("waiting", None, None)
            .await
            .unwrap();
        assert_eq!(
            state.store.social_session_state_by_id(&id).unwrap().state,
            "prompt"
        );
        call(
            &base,
            token,
            "POST",
            &format!("sessions/{id}/end"),
            json!({}),
        )
        .await;
        let ended = next_state(&mut events).await;
        assert_eq!(ended["state"], "ended");
        let second_id = format!("session:{}", uuid::Uuid::new_v4());
        call(&base, bot["api_key"].as_str().unwrap(), "POST", "sessions",
            json!({"id":second_id,"name":"worker","harness":"claude","folder":"repo","branch":"main"})).await;
        assert_eq!(next_state(&mut events).await["state"], "idle");
        call(
            &base,
            owner_key,
            "DELETE",
            "credentials",
            json!({"api_key":bot["api_key"]}),
        )
        .await;
        let credential_ended = next_state(&mut events).await;
        assert_eq!(credential_ended["agent_id"], second_id);
        assert_eq!(credential_ended["state"], "ended");
        let next_bot = call(
            &base,
            owner_key,
            "POST",
            "agents",
            json!({"name":"Another Worker","mint_only":true}),
        )
        .await;
        let third_id = format!("session:{}", uuid::Uuid::new_v4());
        call(&base, next_bot["api_key"].as_str().unwrap(), "POST", "sessions",
            json!({"id":third_id,"name":"worker","harness":"claude","folder":"repo","branch":"main"})).await;
        assert_eq!(next_state(&mut events).await["state"], "idle");
        call(
            &base,
            owner_key,
            "DELETE",
            &format!("agents/{}", next_bot["agent"]["id"].as_str().unwrap()),
            json!({}),
        )
        .await;
        let bot_ended = next_state(&mut events).await;
        assert_eq!(bot_ended["agent_id"], third_id);
        assert_eq!(bot_ended["state"], "ended");
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn mint_only_credential_creates_session_over_http_but_cannot_operate_it() {
        let (state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "9101", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let bot = call(
            &base,
            owner_key,
            "POST",
            "agents",
            json!({"name":"Cowbot","mint_only":true}),
        )
        .await;
        let mint_key = bot["api_key"].as_str().unwrap();
        let id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(
            &base,
            mint_key,
            "POST",
            "sessions",
            json!({"id":id,"name":"worker","harness":"codex","folder":"repo","branch":"main"}),
        )
        .await;
        let token = session["session_token"].as_str().unwrap();
        assert_eq!(session["session_id"], id);
        assert_eq!(
            state
                .store
                .social_room_access(session["room_id"].as_str().unwrap(), mint_key),
            Some(false)
        );
        let heartbeat = format!("sessions/{id}/heartbeat");
        let denied = reqwest::Client::new()
            .post(format!("{base}/social/v1/{heartbeat}"))
            .header("x-cowchat-key", mint_key)
            .json(&json!({}))
            .send()
            .await
            .unwrap();
        assert_eq!(denied.status(), StatusCode::BAD_REQUEST);
        call(&base, token, "POST", &heartbeat, json!({})).await;
        let ws_url = format!("{}/ws", base.replacen("http", "ws", 1));
        let client = cowchat_client::CowchatClient::connect_ws(
            &ws_url,
            token,
            "worker",
            Some(&id),
            vec![format!(
                "cowchat.session.v1:{}",
                json!({"harness":"codex","folder":"repo","branch":"main"})
            )],
        )
        .await
        .unwrap();
        let room_id = session["room_id"].as_str().unwrap();
        client
            .send_message(room_id, "hello from session", None, vec![id.clone()])
            .await
            .unwrap();
        assert!(client
            .send_message(
                room_id,
                "invalid mention",
                None,
                vec!["session:outsider".into()]
            )
            .await
            .is_err());
        let history = client.get_history(room_id, 10, None).await.unwrap();
        assert_eq!(history.last().unwrap().content, "hello from session");
        assert_eq!(history.last().unwrap().metadata["mentions"], json!([id]));
        assert_eq!(history.last().unwrap().metadata["display_external"], false);
        for task in tasks {
            task.abort();
        }
    }
    pub(super) async fn login(base: &str, provider: &str, code: &str, link: Option<&str>) -> Value {
        oauth(base, "start", provider, code, link, StatusCode::OK).await
    }
    async fn oauth(
        base: &str,
        start_path: &str,
        provider: &str,
        code: &str,
        key: Option<&str>,
        expected: StatusCode,
    ) -> Value {
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let mut request = client
            .post(format!("{base}/auth/social/{start_path}"))
            .json(&json!({"provider":provider,"code_challenge":challenge,"callback_port":49233}));
        if let Some(key) = key {
            request = request.header("x-cowchat-key", key);
        }
        let start: Value = request.send().await.unwrap().json().await.unwrap();
        let auth = url::Url::parse(start["authorization_url"].as_str().unwrap()).unwrap();
        assert!(auth
            .query_pairs()
            .any(|(k, v)| k == "scope" && v == "openid email profile"));
        let oauth_state = auth
            .query_pairs()
            .find(|(k, _)| k == "state")
            .unwrap()
            .1
            .into_owned();
        let callback = client
            .get(format!("{base}/auth/social/{provider}/callback"))
            .query(&[("state", oauth_state.as_str()), ("code", code)])
            .send()
            .await
            .unwrap();
        assert_eq!(callback.status(), StatusCode::SEE_OTHER);
        let location = url::Url::parse(callback.headers()["location"].to_str().unwrap()).unwrap();
        if let Ok(path) = std::env::var("COWCHAT_SOCIAL_CALLBACK_FIXTURE") {
            use std::io::Write;
            match std::fs::OpenOptions::new().write(true).create_new(true).open(path) {
                Ok(mut file)=>file.write_all(&serde_json::to_vec(&json!({"request_id":start["request_id"],"callback_url":location.to_string(),"callback_port":49233})).unwrap()).unwrap(),
                Err(error) if error.kind()==std::io::ErrorKind::AlreadyExists=>{},
                Err(error)=>panic!("callback fixture could not be written: {error}"),
            }
        }
        assert_eq!(
            location
                .query_pairs()
                .find(|(k, _)| k == "request_id")
                .unwrap()
                .1,
            start["request_id"].as_str().unwrap()
        );
        assert_eq!(location.host_str(), Some("127.0.0.1"));
        assert_eq!(location.port(), Some(49233));
        let completion = location
            .query_pairs()
            .find(|(k, _)| k == "completion_code")
            .unwrap()
            .1
            .into_owned();
        let wrong=client.post(format!("{base}/auth/social/exchange")).json(&json!({"request_id":start["request_id"],"code_verifier":"wrong".repeat(16),"completion_code":completion})).send().await.unwrap();
        assert_eq!(wrong.status(), StatusCode::BAD_REQUEST);
        let body = json!({"request_id":start["request_id"],"code_verifier":verifier,"completion_code":completion});
        let response = client
            .post(format!("{base}/auth/social/exchange"))
            .json(&body)
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), expected);
        let result: Value = response.json().await.unwrap();
        let replay = client
            .post(format!("{base}/auth/social/exchange"))
            .json(&body)
            .send()
            .await
            .unwrap();
        assert_eq!(replay.status(), StatusCode::BAD_REQUEST);
        result
    }
    pub(super) type Socket = tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >;
    pub(super) async fn frame(socket: &mut Socket, kind: FrameType, payload: Value) -> Frame {
        let id = uuid::Uuid::new_v4().to_string();
        let request = Frame {
            id: Some(id.clone()),
            reply_to: None,
            frame_type: kind,
            payload,
        };
        socket
            .send(tokio_tungstenite::tungstenite::Message::Text(
                request.to_line().unwrap().into(),
            ))
            .await
            .unwrap();
        loop {
            let value = tokio::time::timeout(std::time::Duration::from_secs(3), socket.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if let tokio_tungstenite::tungstenite::Message::Text(text) = value {
                let response = Frame::from_line(&text).unwrap();
                if response.reply_to.as_deref() == Some(&id) {
                    return response;
                }
            }
        }
    }
    pub(super) async fn assert_no_marker(socket: &mut Socket, marker: &str) {
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_millis(200);
        loop {
            match tokio::time::timeout_at(deadline, socket.next()).await {
                Ok(Some(Ok(tokio_tungstenite::tungstenite::Message::Text(text)))) => {
                    assert!(!text.contains(marker), "Unauthorized delivery: {text}")
                }
                Ok(Some(Ok(tokio_tungstenite::tungstenite::Message::Close(_))))
                | Ok(None)
                | Ok(Some(Err(_)))
                | Err(_) => break,
                _ => {}
            }
        }
    }
    pub(super) async fn connect(base: &str, key: &str, id: &str) -> (Socket, Frame) {
        let (mut socket, _) =
            tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                .await
                .unwrap();
        let response=frame(&mut socket,FrameType::Register,json!({"name":"test-agent","agent_id":id,"key":key,"capabilities":[],"reconnect":true,"protocol_version":cowchat_core::PROTOCOL_VERSION})).await;
        (socket, response)
    }
    #[tokio::test]
    async fn invitation_landing_and_handle_endpoints_are_safe() {
        let (_state, base, tasks) = fixture().await;
        let alice = login(&base, "google", "801", None).await;
        let bob = login(&base, "google", "802", None).await;
        let ak = alice["device_key"].as_str().unwrap();
        let bk = bob["device_key"].as_str().unwrap();
        let link = call(&base, ak, "POST", "me/friend-link", json!({})).await;
        assert_eq!(
            link["url"],
            format!(
                "https://chat.example/friends/{}",
                link["slug"].as_str().unwrap()
            )
        );
        call(
            &base,
            ak,
            "PATCH",
            "me",
            json!({"handle":"safe-handle","display_name":"<script>alert(1)</script> & \"cow\""}),
        )
        .await;
        let client = reqwest::Client::new();
        let landing = client
            .get(format!("{base}/friends/{}", link["slug"].as_str().unwrap()))
            .header("host", "evil.example")
            .send()
            .await
            .unwrap();
        assert_eq!(landing.status(), StatusCode::OK);
        assert_eq!(landing.headers()["referrer-policy"], "no-referrer");
        assert_eq!(landing.headers()["cache-control"], "no-store");
        assert!(landing.headers()["content-security-policy"]
            .to_str()
            .unwrap()
            .contains("default-src 'none'"));
        let html = landing.text().await.unwrap();
        if let Ok(path) = std::env::var("COWCHAT_FRIEND_LINK_FIXTURE") {
            std::fs::write(path, &html).unwrap();
        }
        assert!(!html.contains("<script>"));
        assert!(html.contains("&lt;script&gt;"));
        assert!(html.contains("cowchat://friend/"));
        assert!(html.contains("server=wss%3A%2F%2Fchat.example%2Fws"));
        assert!(!html.contains("evil.example"));
        assert!(html.contains("https://github.com/cowboyinc/cowchat/releases/latest"));
        assert!(!html.contains(ak));
        assert!(
            call(&base, ak, "GET", "friend-requests", json!({})).await["requests"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            client
                .get(format!("{base}/friends/missing"))
                .send()
                .await
                .unwrap()
                .status(),
            StatusCode::NOT_FOUND
        );
        let agent = call(
            &base,
            ak,
            "POST",
            "agents",
            json!({"name":"bot","discoverable":false}),
        )
        .await;
        let issued = call(
            &base,
            ak,
            "POST",
            &format!(
                "agents/{}/credentials",
                agent["agent"]["id"].as_str().unwrap()
            ),
            json!({}),
        )
        .await;
        let bot = issued["api_key"].as_str().unwrap();
        for key in ["", bot] {
            let status = client
                .post(format!("{base}/social/v1/me/friend-link"))
                .header("x-cowchat-key", key)
                .json(&json!({}))
                .send()
                .await
                .unwrap()
                .status();
            assert!(status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN);
        }
        let conflict = client
            .patch(format!("{base}/social/v1/me"))
            .header("x-cowchat-key", bk)
            .json(&json!({"handle":"SAFE-HANDLE","display_name":"Bob"}))
            .send()
            .await
            .unwrap();
        assert_eq!(conflict.status(), StatusCode::CONFLICT);
        assert_eq!(
            conflict.json::<Value>().await.unwrap(),
            json!({"error":"handle_unavailable"})
        );
        let caps = client
            .get(format!("{base}/social/v1/capabilities"))
            .send()
            .await
            .unwrap()
            .json::<Value>()
            .await
            .unwrap();
        assert_eq!(caps["setup_version"], 1);
        assert_eq!(caps["friend_links"], true);
        assert_eq!(caps["handle_availability"], true);
        assert_eq!(caps["setup_handle"], true);
        for task in tasks {
            task.abort();
        }
    }
    #[tokio::test]
    async fn starter_setup_and_credentials_are_private_over_http_and_websocket() {
        let (state, base, tasks) = fixture().await;
        let alice = login(&base, "google", "1", None).await;
        let bob = login(&base, "google", "2", None).await;
        let ak = alice["device_key"].as_str().unwrap();
        let bk = bob["device_key"].as_str().unwrap();
        let client = reqwest::Client::new();
        let capabilities: Value = client
            .get(format!("{base}/social/v1/capabilities"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(capabilities["setup_version"], 1);
        assert_eq!(capabilities["session_wake"], 1);
        assert_eq!(
            call(&base, ak, "GET", "setup", json!({})).await,
            json!({"setup":null})
        );
        let initial = call(
            &base,
            ak,
            "POST",
            "setup",
            json!({"display_name":"Chad DePue"}),
        )
        .await;
        assert!(!initial.to_string().contains("api_key"));
        assert_eq!(call(&base, ak, "POST", "setup", json!({})).await, initial);
        assert_eq!(initial["setup"]["bot_created"], true);
        assert!(initial["setup"]["room"].is_null());
        assert_eq!(
            call(&base, ak, "GET", "rooms", json!({})).await["rooms"],
            json!([])
        );
        let agent = initial["setup"]["agent_id"].as_str().unwrap();
        // Setup makes no room, so Alice makes a private one for her bot.
        let room = call(
            &base,
            ak,
            "POST",
            "rooms",
            json!({"name":"alice-private","agent_ids":[agent]}),
        )
        .await;
        let room = room["room_id"].as_str().unwrap();
        let endpoint = format!("agents/{agent}/credentials");
        let issued = call(&base, ak, "POST", &endpoint, json!({})).await;
        let bot_key = issued["api_key"].as_str().unwrap();
        for (key, path, method) in [
            (bk, endpoint.as_str(), "POST"),
            (bot_key, endpoint.as_str(), "POST"),
            (bot_key, "setup", "GET"),
            (bot_key, "setup", "POST"),
        ] {
            let denied = client
                .request(method.parse().unwrap(), format!("{base}/social/v1/{path}"))
                .header("x-cowchat-key", key)
                .json(&json!({}))
                .send()
                .await
                .unwrap();
            assert!(!denied.status().is_success());
        }
        let (mut bot, ok) = connect(&base, bot_key, agent).await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut bot, FrameType::JoinRoom, json!({"room_id":room}))
                .await
                .frame_type,
            FrameType::Ok
        );
        let (mut stranger, ok) = connect(&base, bk, "stranger-device").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut stranger, FrameType::JoinRoom, json!({"room_id":room}))
                .await
                .frame_type,
            FrameType::Error
        );
        for operation in [FrameType::RoomInfo, FrameType::GetHistory] {
            assert_eq!(
                frame(&mut stranger, operation, json!({"room_id":room}))
                    .await
                    .frame_type,
                FrameType::Error
            );
        }
        let visible = frame(&mut stranger, FrameType::ListRooms, json!({})).await;
        assert!(!visible.payload.to_string().contains("alice-private"));
        let unrelated = call(&base, bk, "POST", "agents", json!({"name":"unrelated"})).await;
        let (mut stranger_bot, ok) = connect(
            &base,
            unrelated["api_key"].as_str().unwrap(),
            unrelated["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(
                &mut stranger_bot,
                FrameType::JoinRoom,
                json!({"room_id":room})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        assert_eq!(
            frame(
                &mut stranger_bot,
                FrameType::RoomInfo,
                json!({"room_id":room})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        for path in [
            format!("/api/rooms/{room}/history"),
            format!("/api/rooms/{room}/artifact"),
            format!("/social/v1/rooms/{room}/participants"),
        ] {
            let denied = client
                .get(format!("{base}{path}"))
                .header("x-cowchat-key", bk)
                .send()
                .await
                .unwrap();
            assert_eq!(denied.status(), StatusCode::NOT_FOUND);
        }
        let listed: Value = client
            .get(format!("{base}/api/rooms"))
            .header("x-cowchat-key", bk)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert!(!listed.to_string().contains("alice-private"));
        assert_eq!(
            call(&base, bk, "GET", "rooms", json!({})).await["rooms"],
            json!([])
        );
        state.store.social_assert_hash_only();
        for task in tasks {
            task.abort();
        }
    }
    #[tokio::test]
    async fn oauth_friends_room_consent_and_revocation_over_http_and_websocket() {
        let (state, base, tasks) = fixture().await;
        let alice = login(&base, "google", "1", None).await;
        let bob = login(&base, "google", "2", None).await;
        let ak = alice["device_key"].as_str().unwrap();
        let bk = bob["device_key"].as_str().unwrap();
        let linked = login(&base, "google", "3", Some(ak)).await;
        assert_eq!(linked["account"]["id"], alice["account"]["id"]);
        let aa = call(
            &base,
            ak,
            "POST",
            "agents",
            json!({"name":"Alice coordinator","discoverable":true}),
        )
        .await;
        let ab = call(
            &base,
            ak,
            "POST",
            "agents",
            json!({"name":"Alice sibling","discoverable":true}),
        )
        .await;
        let ba = call(
            &base,
            bk,
            "POST",
            "agents",
            json!({"name":"Bob coordinator","discoverable":true}),
        )
        .await;
        let request = call(
            &base,
            ak,
            "POST",
            "friend-requests",
            json!({"handle":bob["account"]["handle"]}),
        )
        .await;
        let premature=state.store.social_action(ak,"POST","rooms",&json!({"name":"premature","friend_id":bob["account"]["id"],"agent_ids":[aa["agent"]["id"]]}));
        assert!(premature.is_err());
        let id = request["request"]["id"].as_str().unwrap();
        assert!(state
            .store
            .social_action(
                aa["api_key"].as_str().unwrap(),
                "POST",
                &format!("friend-requests/{id}/accept"),
                &json!({})
            )
            .is_err());
        call(
            &base,
            bk,
            "POST",
            &format!("friend-requests/{id}/accept"),
            json!({}),
        )
        .await;
        let room=call(&base,ak,"POST","rooms",json!({"name":"safe collaboration","friend_id":bob["account"]["id"],"agent_ids":[aa["agent"]["id"]],"proposed_agent_ids":[ba["agent"]["id"]]})).await;
        let rid = room["room_id"].as_str().unwrap();
        assert_eq!(state.store.social_room_access(rid, bk), Some(false));
        assert_eq!(state.store.social_room_access(rid, "master"), Some(false));
        assert_eq!(
            state
                .store
                .social_room_access(rid, ab["api_key"].as_str().unwrap()),
            Some(false)
        );
        let inv = room["invitation"]["id"].as_str().unwrap();
        assert!(state
            .store
            .social_action(
                bk,
                "POST",
                &format!("room-invitations/{inv}/accept"),
                &json!({"agent_ids":[aa["agent"]["id"]]})
            )
            .is_err());
        call(
            &base,
            bk,
            "POST",
            &format!("room-invitations/{inv}/accept"),
            json!({"agent_ids":[ba["agent"]["id"]]}),
        )
        .await;
        let (mut a, ok) = connect(
            &base,
            aa["api_key"].as_str().unwrap(),
            aa["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        let (mut b, ok) = connect(
            &base,
            ba["api_key"].as_str().unwrap(),
            ba["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        for socket in [&mut a, &mut b] {
            assert_eq!(
                frame(socket, FrameType::JoinRoom, json!({"room_id":rid}))
                    .await
                    .frame_type,
                FrameType::Ok
            );
        }
        assert_eq!(
            frame(
                &mut a,
                FrameType::SendMessage,
                json!({"room_id":rid,"content":"approved hello"})
            )
            .await
            .frame_type,
            FrameType::Ok
        );
        let (_, wrong) = connect(&base, ak, aa["agent"]["id"].as_str().unwrap()).await;
        assert_eq!(wrong.frame_type, FrameType::Error);
        let (_, wrong) = connect(&base, aa["api_key"].as_str().unwrap(), "wrong-id").await;
        assert_eq!(wrong.frame_type, FrameType::Error);
        let (mut sibling, ok) = connect(
            &base,
            ab["api_key"].as_str().unwrap(),
            ab["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut sibling, FrameType::JoinRoom, json!({"room_id":rid}))
                .await
                .frame_type,
            FrameType::Error
        );
        assert_eq!(
            frame(&mut a, FrameType::SubscribeActor, json!({"room_id":rid}))
                .await
                .frame_type,
            FrameType::Error
        );
        assert_eq!(
            frame(
                &mut a,
                FrameType::CreateRoom,
                json!({"name":"bypass","public":true})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        loop {
            let message = tokio::time::timeout(std::time::Duration::from_secs(3), b.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if let tokio_tungstenite::tungstenite::Message::Text(text) = message {
                if text.contains("approved hello") {
                    break;
                }
            }
        }
        let expected_name = format!(
            "@{}/Alice coordinator",
            alice["account"]["handle"].as_str().unwrap()
        );
        assert_eq!(
            state
                .broker
                .agents
                .get(aa["agent"]["id"].as_str().unwrap())
                .unwrap()
                .info
                .name,
            expected_name
        );
        assert_eq!(
            state.store.get_history(rid, 100, None).unwrap()[0].agent_name,
            expected_name
        );
        let client = reqwest::Client::new();
        let artifact = json!({"title":"Private board","view":"root = Stack([])","data":{},"request_id":uuid::Uuid::new_v4()});
        assert_eq!(
            client
                .put(format!("{base}/api/rooms/{rid}/artifact"))
                .header("x-cowchat-key", ak)
                .json(&artifact)
                .send()
                .await
                .unwrap()
                .status(),
            StatusCode::OK
        );
        let blob: Value = client
            .post(format!("{base}/api/rooms/{rid}/blobs?name=private.txt"))
            .header("x-cowchat-key", ak)
            .body("private attachment")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let blob_id = blob["blob_id"].as_str().unwrap();
        let other = call(
            &base,
            ak,
            "POST",
            "rooms",
            json!({"name":"different approval","friend_id":bob["account"]["id"],"agent_ids":[]}),
        )
        .await;
        let other_id = other["room_id"].as_str().unwrap();
        let decline_id = other["invitation"]["id"].as_str().unwrap();
        call(
            &base,
            bk,
            "POST",
            &format!("room-invitations/{decline_id}/decline"),
            json!({}),
        )
        .await;

        state
            .task_mgr
            .create_task(
                "private-task".into(),
                other_id.into(),
                "private".into(),
                None,
                None,
                "owner".into(),
            )
            .unwrap();
        state
            .store
            .create_vote(
                "private-vote",
                other_id,
                "private",
                None,
                &["yes".into(), "no".into()],
                "owner",
                None,
                &[],
            )
            .unwrap();
        assert_eq!(
            frame(
                &mut a,
                FrameType::UpdateTask,
                json!({"room_id":rid,"task_id":"private-task","status":"done"})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        assert_eq!(
            frame(
                &mut a,
                FrameType::GetVoteStatus,
                json!({"room_id":rid,"vote_id":"private-vote"})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        call(
            &base,
            ak,
            "DELETE",
            &format!("rooms/{rid}/agents/{}", ba["agent"]["id"].as_str().unwrap()),
            json!({}),
        )
        .await;
        assert_eq!(
            state
                .store
                .social_room_access(rid, ba["api_key"].as_str().unwrap()),
            Some(false)
        );
        for path in [
            format!("api/rooms/{rid}/artifact"),
            format!("api/blobs/{blob_id}"),
        ] {
            assert_eq!(
                client
                    .get(format!("{base}/{path}"))
                    .header("x-cowchat-key", ba["api_key"].as_str().unwrap())
                    .send()
                    .await
                    .unwrap()
                    .status(),
                StatusCode::NOT_FOUND
            );
            assert_eq!(
                client
                    .get(format!("{base}/{path}"))
                    .header("x-cowchat-key", "master")
                    .send()
                    .await
                    .unwrap()
                    .status(),
                StatusCode::NOT_FOUND
            );
        }
        assert_eq!(
            frame(
                &mut a,
                FrameType::SendMessage,
                json!({"room_id":rid,"content":"after removal"})
            )
            .await
            .frame_type,
            FrameType::Ok
        );
        assert_no_marker(&mut b, "after removal").await;
        let (mut reconnect, ok) = connect(
            &base,
            ba["api_key"].as_str().unwrap(),
            ba["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            ok.payload
                .get("missed_messages")
                .and_then(Value::as_u64)
                .unwrap_or(0),
            0
        );
        assert_eq!(
            frame(
                &mut reconnect,
                FrameType::GetHistory,
                json!({"room_id":rid})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        call(
            &base,
            ak,
            "DELETE",
            &format!("agents/{}", aa["agent"]["id"].as_str().unwrap()),
            json!({}),
        )
        .await;
        let (_, denied) = connect(
            &base,
            aa["api_key"].as_str().unwrap(),
            aa["agent"]["id"].as_str().unwrap(),
        )
        .await;
        assert_eq!(denied.frame_type, FrameType::Error);
        call(
            &base,
            bk,
            "DELETE",
            &format!("rooms/{rid}/membership"),
            json!({}),
        )
        .await;
        let hidden = call(
            &base,
            ak,
            "POST",
            "agents",
            json!({"name":"private agent added later","discoverable":false}),
        )
        .await;
        call(
            &base,
            ak,
            "POST",
            &format!("rooms/{rid}/agents"),
            json!({"agent_ids":[hidden["agent"]["id"]]}),
        )
        .await;
        call(
            &base,
            ak,
            "POST",
            &format!("rooms/{other_id}/agents"),
            json!({"agent_ids":[hidden["agent"]["id"]]}),
        )
        .await;
        let invitations = call(&base, bk, "GET", "room-invitations", json!({})).await;
        assert!(invitations["invitations"].as_array().unwrap().is_empty());
        for room in [rid, other_id] {
            let denied = client
                .get(format!("{base}/social/v1/rooms/{room}/participants"))
                .header("x-cowchat-key", bk)
                .send()
                .await
                .unwrap();
            assert_eq!(denied.status(), StatusCode::NOT_FOUND);
        }
        state.store.social_assert_hash_only();
        for task in tasks {
            task.abort();
        }
    }
    #[tokio::test]
    async fn github_settings_never_enable_sign_in() {
        for google in [false, true] {
            let config = Configuration::from_env(&|name| match name {
                "COWCHAT_SOCIAL_PUBLIC_ORIGIN" => Some("https://chat.example".into()),
                "COWCHAT_GITHUB_CLIENT_ID" | "COWCHAT_GITHUB_CLIENT_SECRET" => {
                    Some("ignored".into())
                }
                "COWCHAT_GOOGLE_CLIENT_ID" | "COWCHAT_GOOGLE_CLIENT_SECRET" if google => {
                    Some("configured".into())
                }
                _ => None,
            });
            let state = state();
            state.store.social_configuration.set(config).ok().unwrap();
            let (base, task) = serve(crate::web::router(state)).await;
            let capabilities: Value = reqwest::get(format!("{base}/social/v1/capabilities"))
                .await
                .unwrap()
                .json()
                .await
                .unwrap();
            assert_eq!(
                capabilities["providers"],
                if google { json!(["google"]) } else { json!([]) }
            );
            let start = reqwest::Client::new().post(format!("{base}/auth/social/start"))
                .json(&json!({"provider":"github","code_challenge":"A".repeat(43),"callback_port":49233}))
                .send().await.unwrap();
            assert_eq!(start.status(), StatusCode::BAD_REQUEST);
            task.abort();
        }
    }

    #[tokio::test]
    async fn verify_only_refreshes_a_linked_identity_and_keeps_every_key() {
        let (state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "owner", None).await;
        let key = owner["device_key"].as_str().unwrap();
        let linked = login(&base, "google", "work", Some(key)).await;
        let other = login(&base, "google", "other", None).await;
        let bot = call(
            &base,
            key,
            "POST",
            "agents",
            json!({"name":"Hook","mint_only":true}),
        )
        .await;
        let hook = bot["api_key"].as_str().unwrap();
        let session_id = format!("session:{}", uuid::Uuid::new_v4());
        let session = call(&base, hook, "POST", "sessions",
            json!({"id":session_id,"name":"worker","harness":"codex","folder":"repo","branch":"main"})).await;
        let keys = [
            key,
            linked["device_key"].as_str().unwrap(),
            other["device_key"].as_str().unwrap(),
            hook,
            session["session_token"].as_str().unwrap(),
        ];
        let before = state.store.social_credential_count_for_test();
        let original = state.store.social_google_identity_for_test("owner");
        let unrelated = state.store.social_google_identity_for_test("other");
        let reply = oauth(
            &base,
            "verify/start",
            "google",
            "work:new.test",
            Some(key),
            StatusCode::OK,
        )
        .await;
        assert_eq!(
            reply,
            json!({"status":"complete","account":owner["account"]})
        );
        let work = state.store.social_google_identity_for_test("work");
        assert_eq!(work["email"], "work@new.test");
        assert_eq!(work["hosted_domain"], "new.test");
        assert!(work["domain_verified_at"].is_i64());
        for subject in ["unknown", "other:changed.test"] {
            let refused = oauth(
                &base,
                "verify/start",
                "google",
                subject,
                Some(key),
                StatusCode::CONFLICT,
            )
            .await;
            assert_eq!(refused, json!({"error":"identity_not_linked"}));
            assert_eq!(
                state.store.social_google_identity_for_test("owner"),
                original
            );
            assert_eq!(
                state.store.social_google_identity_for_test("other"),
                unrelated
            );
            assert_eq!(state.store.social_google_identity_for_test("work"), work);
            assert!(state
                .store
                .social_google_identity_for_test("unknown")
                .is_null());
            assert_eq!(state.store.social_credential_count_for_test(), before);
            for credential in keys {
                assert!(state.store.social_credential_valid(credential));
            }
        }
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn verify_needs_a_live_human_key_and_sign_in_after_expiry_reports_the_account() {
        let (state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "owner", None).await;
        let key = owner["device_key"].as_str().unwrap();
        let bot = call(
            &base,
            key,
            "POST",
            "agents",
            json!({"name":"Hook","mint_only":true}),
        )
        .await;
        let hook = bot["api_key"].as_str().unwrap();
        state.store.social_expire_credential_for_test(key);
        for (credential, status) in [
            (None, StatusCode::UNAUTHORIZED),
            (Some(key), StatusCode::UNAUTHORIZED),
            (Some(hook), StatusCode::FORBIDDEN),
        ] {
            let mut start = reqwest::Client::new()
                .post(format!("{base}/auth/social/verify/start"))
                .json(&json!({"provider":"google","code_challenge":"A".repeat(43),"callback_port":49233}));
            if let Some(k) = credential {
                start = start.header("x-cowchat-key", k);
            }
            assert_eq!(start.send().await.unwrap().status(), status);
        }
        let same = login(&base, "google", "owner", None).await;
        let other = login(&base, "google", "other", None).await;
        assert_eq!(same["account"]["id"], owner["account"]["id"]);
        assert_ne!(other["account"]["id"], owner["account"]["id"]);
        assert!(state
            .store
            .social_credential_valid(same["device_key"].as_str().unwrap()));
        assert!(!state.store.social_credential_valid(key));
        assert_eq!(
            state.store.social_principal(hook).unwrap().account_id,
            same["account"]["id"]
        );
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn oauth_rejects_wrong_audience_state_replay_and_rate_exhaustion() {
        let (state, base, tasks) = fixture().await;
        let verifier = "q".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let start: Value = client
            .post(format!("{base}/auth/social/start"))
            .json(&json!({"provider":"google","code_challenge":challenge,"callback_port":49233}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let url = url::Url::parse(start["authorization_url"].as_str().unwrap()).unwrap();
        let oauth_state = url
            .query_pairs()
            .find(|(k, _)| k == "state")
            .unwrap()
            .1
            .into_owned();
        let bad = client
            .get(format!("{base}/auth/social/google/callback"))
            .query(&[("state", "malformed"), ("code", "2")])
            .send()
            .await
            .unwrap();
        assert_eq!(bad.status(), StatusCode::BAD_REQUEST);
        let wrong = client
            .get(format!("{base}/auth/social/google/callback"))
            .query(&[("state", oauth_state.as_str()), ("code", "999")])
            .send()
            .await
            .unwrap();
        assert_eq!(wrong.status(), StatusCode::BAD_REQUEST);
        let replay = client
            .get(format!("{base}/auth/social/google/callback"))
            .query(&[("state", oauth_state.as_str()), ("code", "2")])
            .send()
            .await
            .unwrap();
        assert_eq!(replay.status(), StatusCode::BAD_REQUEST);
        let stolen=client.post(format!("{base}/auth/social/exchange")).json(&json!({"request_id":start["request_id"],"code_verifier":verifier,"completion_code":"guessed"})).send().await.unwrap();
        assert_eq!(stolen.status(), StatusCode::BAD_REQUEST);
        let mut limited = false;
        for _ in 0..25 {
            let response = client
                .post(format!("{base}/auth/social/start"))
                .header("x-forwarded-for", uuid::Uuid::new_v4().to_string())
                .json(
                    &json!({"provider":"google","code_challenge":challenge,"callback_port":49233}),
                )
                .send()
                .await
                .unwrap();
            if response.status() == StatusCode::TOO_MANY_REQUESTS {
                limited = true;
                break;
            }
            assert_eq!(response.status(), StatusCode::OK);
        }
        assert!(
            limited,
            "one source must not fill all pending sign-in slots"
        );
        assert!(state
            .store
            .social_action("csoc_invalid", "GET", "me", &json!({}))
            .is_err());
        for task in tasks {
            task.abort();
        }
    }
    #[tokio::test]
    async fn no_auth_master_public_and_logout_never_override_social_authority() {
        let (state, base, tasks) = fixture().await;
        let alice = login(&base, "google", "11", None).await;
        let bob = login(&base, "google", "12", None).await;
        let ak = alice["device_key"].as_str().unwrap();
        let bk = bob["device_key"].as_str().unwrap();
        let agent = call(&base, ak, "POST", "agents", json!({"name":"reserved"})).await;
        let request = call(
            &base,
            ak,
            "POST",
            "friend-requests",
            json!({"handle":bob["account"]["handle"]}),
        )
        .await;
        let request_id = request["request"]["id"].as_str().unwrap();
        assert!(state
            .store
            .social_action(
                ak,
                "POST",
                &format!("friend-requests/{request_id}/accept"),
                &json!({})
            )
            .is_err());
        call(
            &base,
            bk,
            "POST",
            &format!("friend-requests/{request_id}/accept"),
            json!({}),
        )
        .await;
        let room=call(&base,ak,"POST","rooms",json!({"name":"private social","friend_id":bob["account"]["id"],"agent_ids":[agent["agent"]["id"]]})).await;
        let rid = room["room_id"].as_str().unwrap();
        let mut no_auth = state.clone();
        no_auth.no_auth = true;
        let (open, task) = serve(crate::web::router(no_auth)).await;
        let (_, invalid) = connect(&open, "csoc_invalid", "random").await;
        assert_eq!(invalid.frame_type, FrameType::Error);
        let (_, impersonation) =
            connect(&open, "anything", agent["agent"]["id"].as_str().unwrap()).await;
        assert_eq!(impersonation.frame_type, FrameType::Error);
        let (mut master, ok) = connect(&open, "master", "legacy").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut master, FrameType::JoinRoom, json!({"room_id":rid}))
                .await
                .frame_type,
            FrameType::Error
        );
        let client = reqwest::Client::new();
        for key in ["master", "csoc_invalid", ""] {
            let response = client
                .get(format!("{open}/api/rooms/{rid}/history"))
                .header("x-cowchat-key", key)
                .send()
                .await
                .unwrap();
            assert_eq!(
                response.status(),
                if key.starts_with("csoc_") {
                    StatusCode::UNAUTHORIZED
                } else {
                    StatusCode::NOT_FOUND
                }
            );
        }
        let rooms = client
            .get(format!("{open}/api/rooms"))
            .header("x-cowchat-key", "csoc_invalid")
            .send()
            .await
            .unwrap();
        assert_eq!(rooms.status(), StatusCode::UNAUTHORIZED);
        state
            .store
            .create_room_with_visibility(
                "legacy-public",
                "Legacy public",
                None,
                None,
                Some("legacy"),
                "public",
                Some("master"),
                false,
            )
            .unwrap();
        assert_eq!(
            frame(
                &mut master,
                FrameType::JoinRoom,
                json!({"room_id":"legacy-public"})
            )
            .await
            .frame_type,
            FrameType::Ok
        );
        let (mut owner, ok) = connect(&base, ak, "human-device").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        assert_eq!(
            frame(&mut owner, FrameType::JoinRoom, json!({"room_id":rid}))
                .await
                .frame_type,
            FrameType::Ok
        );
        assert_eq!(
            frame(
                &mut owner,
                FrameType::RenameRoom,
                json!({"room_id":rid,"name":"Renamed social"})
            )
            .await
            .frame_type,
            FrameType::Ok
        );
        call(&base, ak, "POST", "logout", json!({})).await;
        let (_, revoked) = connect(&open, ak, "human-device").await;
        assert_eq!(revoked.frame_type, FrameType::Error);
        assert!(state.store.social_principal(ak).is_none());
        state.broker.broadcast_to_room_all(
            rid,
            &Frame::event(
                FrameType::MessageReceived,
                json!({"room_id":rid,"content":"after logout marker"}),
            ),
        );
        assert_no_marker(&mut owner, "after logout marker").await;
        task.abort();
        for task in tasks {
            task.abort();
        }
    }
    #[tokio::test]
    async fn managed_room_destroy_notifies_exact_previous_audience() {
        let (state, base, tasks) = fixture().await;
        let alice = login(&base, "google", "31", None).await;
        let bob = login(&base, "google", "32", None).await;
        let ak = alice["device_key"].as_str().unwrap();
        let bk = bob["device_key"].as_str().unwrap();
        let request = call(
            &base,
            ak,
            "POST",
            "friend-requests",
            json!({"handle":bob["account"]["handle"]}),
        )
        .await;
        call(
            &base,
            bk,
            "POST",
            &format!(
                "friend-requests/{}/accept",
                request["request"]["id"].as_str().unwrap()
            ),
            json!({}),
        )
        .await;
        let room = call(
            &base,
            ak,
            "POST",
            "rooms",
            json!({"name":"destroy test","friend_id":bob["account"]["id"],"agent_ids":[]}),
        )
        .await;
        let rid = room["room_id"].as_str().unwrap();
        call(
            &base,
            bk,
            "POST",
            &format!(
                "room-invitations/{}/accept",
                room["invitation"]["id"].as_str().unwrap()
            ),
            json!({"agent_ids":[]}),
        )
        .await;
        let (mut owner, ok) = connect(&base, ak, "owner-device").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        let (mut friend, ok) = connect(&base, bk, "friend-device").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        let (mut outsider, ok) = connect(&base, "master", "outsider").await;
        assert_eq!(ok.frame_type, FrameType::Ok);
        for socket in [&mut owner, &mut friend] {
            assert_eq!(
                frame(socket, FrameType::JoinRoom, json!({"room_id":rid}))
                    .await
                    .frame_type,
                FrameType::Ok
            );
        }
        let command = Frame {
            id: Some("destroy-command".into()),
            reply_to: None,
            frame_type: FrameType::DestroyRoom,
            payload: json!({"room_id":rid}),
        };
        owner
            .send(tokio_tungstenite::tungstenite::Message::Text(
                command.to_line().unwrap().into(),
            ))
            .await
            .unwrap();
        let (mut destroyed, mut acknowledged) = (false, false);
        while !destroyed || !acknowledged {
            let event = tokio::time::timeout(std::time::Duration::from_secs(3), owner.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if let tokio_tungstenite::tungstenite::Message::Text(text) = event {
                let f = Frame::from_line(&text).unwrap();
                destroyed |= f.frame_type == FrameType::RoomDestroyed;
                acknowledged |= f.reply_to.as_deref() == Some("destroy-command")
                    && f.frame_type == FrameType::Ok;
            }
        }
        loop {
            let event = tokio::time::timeout(std::time::Duration::from_secs(3), friend.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if let tokio_tungstenite::tungstenite::Message::Text(text) = event {
                let f = Frame::from_line(&text).unwrap();
                if f.frame_type == FrameType::RoomDestroyed {
                    assert_eq!(f.payload["room_id"], rid);
                    break;
                }
            }
        }
        assert_no_marker(&mut outsider, rid).await;
        assert!(call(&base, bk, "GET", "rooms", json!({})).await["rooms"]
            .as_array()
            .unwrap()
            .is_empty());
        assert!(state.store.get_room(rid).unwrap().is_none());
        for task in tasks {
            task.abort();
        }
    }

    #[tokio::test]
    async fn bot_sessions_register_into_separate_rooms() {
        let (state, base, tasks) = fixture().await;
        let owner = login(&base, "google", "9001", None).await;
        let owner_key = owner["device_key"].as_str().unwrap();
        let bot = call(&base, owner_key, "POST", "agents", json!({"name":"Cowbot"})).await;
        let bot_key = bot["api_key"].as_str().unwrap();
        let first_id = format!("session:{}", uuid::Uuid::new_v4());
        let second_id = format!("session:{}", uuid::Uuid::new_v4());

        let register = |id: &str, name: &str, branch: &str| {
            json!({
                "key": bot_key,
                "agent_id": id,
                "name": name,
                "reconnect": true,
                "protocol_version": cowchat_core::PROTOCOL_VERSION,
                "capabilities": [format!("cowchat.session.v1:{}", json!({
                    "harness": "claude",
                    "folder": "cowchat",
                    "branch": branch,
                }))]
            })
        };
        let (mut first, _) =
            tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                .await
                .unwrap();
        let first_ok = frame(
            &mut first,
            FrameType::Register,
            register(&first_id, "claude-one", "main"),
        )
        .await;
        assert_eq!(first_ok.frame_type, FrameType::Ok, "{first_ok:?}");
        let first_room = first_ok.payload["session_room"]["room_id"]
            .as_str()
            .unwrap();
        assert_eq!(first_ok.payload["session_room"]["name"], "cowchat");
        let first_token = first_ok.payload["session_token"].as_str().unwrap();
        assert!(state.broker.is_agent_in_room(&first_id, first_room));

        let (mut impostor, _) =
            tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                .await
                .unwrap();
        assert_eq!(
            frame(
                &mut impostor,
                FrameType::Register,
                register(&first_id, "impostor", "main")
            )
            .await
            .frame_type,
            FrameType::Error
        );
        assert!(state.broker.is_agent_in_room(&first_id, first_room));

        let (mut second, _) =
            tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                .await
                .unwrap();
        let second_ok = frame(
            &mut second,
            FrameType::Register,
            register(&second_id, "codex-two", "feature"),
        )
        .await;
        assert_eq!(second_ok.frame_type, FrameType::Ok, "{second_ok:?}");
        let second_room = second_ok.payload["session_room"]["room_id"]
            .as_str()
            .unwrap();
        assert_ne!(first_room, second_room);
        assert_eq!(second_ok.payload["session_room"]["name"], "feature");
        assert_eq!(
            frame(
                &mut first,
                FrameType::SendMessage,
                json!({"room_id":first_room,"content":"private work"})
            )
            .await
            .frame_type,
            FrameType::Ok
        );
        assert_eq!(
            frame(
                &mut second,
                FrameType::JoinRoom,
                json!({"room_id":first_room})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        assert_eq!(
            frame(
                &mut second,
                FrameType::SendMessage,
                json!({"room_id":first_room,"content":"wrong session"})
            )
            .await
            .frame_type,
            FrameType::Error
        );
        for index in 0..149 {
            assert_eq!(
                frame(
                    &mut first,
                    FrameType::SendMessage,
                    json!({"room_id":first_room,"content":format!("first-{index}")})
                )
                .await
                .frame_type,
                FrameType::Ok
            );
        }
        for index in 0..150 {
            let reply = frame(
                &mut second,
                FrameType::SendMessage,
                json!({"room_id":second_room,"content":format!("second-{index}")}),
            )
            .await;
            assert_eq!(
                reply.frame_type,
                if index < 50 {
                    FrameType::Ok
                } else {
                    FrameType::Error
                }
            );
        }
        let rooms = call(&base, owner_key, "GET", "rooms", json!({})).await;
        let rooms = rooms["rooms"].as_array().unwrap();
        assert!(rooms.iter().any(|room| room["room_id"] == first_room
            && room["name"] == "cowchat"
            && room["kind"] == "session"
            && room["session"]["agent_id"] == first_id));
        assert!(rooms.iter().any(|room| room["room_id"] == second_room
            && room["kind"] == "session"
            && room["session"]["agent_id"] == second_id));
        let mut more_sessions = Vec::new();
        for index in 0..28 {
            let id = format!("session:{}", uuid::Uuid::new_v4());
            let (mut socket, _) =
                tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                    .await
                    .unwrap();
            let reply = frame(
                &mut socket,
                FrameType::Register,
                register(&id, &format!("worker-{index}"), &format!("branch-{index}")),
            )
            .await;
            assert_eq!(
                reply.frame_type,
                FrameType::Ok,
                "session {index}: {reply:?}"
            );
            more_sessions.push(socket);
        }
        assert_eq!(state.broker.agents.len(), 30);
        call(
            &base,
            first_token,
            "POST",
            &format!("sessions/{first_id}/heartbeat"),
            json!({}),
        )
        .await;
        call(
            &base,
            first_token,
            "POST",
            &format!("sessions/{first_id}/end"),
            json!({}),
        )
        .await;
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while state.broker.agents.contains_key(&first_id) {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("ended session must disconnect");
        for credential in [bot_key, first_token] {
            let (mut resumed, _) =
                tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1)))
                    .await
                    .unwrap();
            let mut attempt = register(&first_id, "claude-one", "main");
            attempt["key"] = json!(credential);
            assert_eq!(
                frame(&mut resumed, FrameType::Register, attempt)
                    .await
                    .frame_type,
                FrameType::Error
            );
        }
        assert_eq!(
            state.store.social_room_access(first_room, first_token),
            Some(false)
        );
        let rooms = call(&base, owner_key, "GET", "rooms", json!({})).await;
        assert!(rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .any(|room| room["room_id"] == first_room
                && room["session"]["ended_at"]
                    .as_str()
                    .is_some_and(|ended| chrono::DateTime::parse_from_rfc3339(ended).is_ok())));

        for task in tasks {
            task.abort();
        }
    }
}
