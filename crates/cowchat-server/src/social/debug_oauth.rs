//! Debug builds only: a stand-in Google on loopback, so a debug build of the
//! Mac app can sign in to a server on this Mac through its real sign-in code.
//!
//! It turns on only when all of these hold:
//!
//! - `COWCHAT_DEBUG_FAKE_OAUTH=<login>:<display name>` names the person it
//!   signs in by default.
//! - `COWCHAT_DEBUG_FAKE_OAUTH_SECRET` holds a random secret of at least 32
//!   characters for this run. The authorize request must carry it in the
//!   `x-cowchat-debug-oauth-secret` header, and every code is signed with it, so
//!   another account on the same Mac can't sign in.
//! - `COWCHAT_SOCIAL_PUBLIC_ORIGIN` is `http://127.0.0.1:<port>/`,
//!   `http://[::1]:<port>/` or `http://localhost:<port>/`, naming the address
//!   the HTTP listener is bound to, which is on loopback. The server's own
//!   calls to the stand-in therefore reach this server and no other, and they
//!   never go through a proxy.
//!
//! The default person has a verified `<login>@example.test` email and no
//! Workspace domain. Set COWCHAT_DEBUG_FAKE_OAUTH_EMAIL,
//! COWCHAT_DEBUG_FAKE_OAUTH_EMAIL_VERIFIED (true or false) and
//! COWCHAT_DEBUG_FAKE_OAUTH_HD to change those claims.
//!
//! The Google endpoints below and both start routes answer only callers on
//! loopback whose request no proxy forwarded. A seed script can append
//! `login`, `name`, `email`, `email_verified` and `hd` to the authorize URL.
//! A new login gets its own defaults. Only the login determines the subject.
//! A release build compiles none of this.

use super::{Configuration, Provider};
use crate::web::AppState;
use axum::{
    extract::{ConnectInfo, Form, Query, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Redirect, Response},
    routing::{get, post},
    Json, Router,
};
use base64::Engine;
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{collections::HashMap, net::SocketAddr, sync::OnceLock};

pub(super) const ENVIRONMENT: &str = "COWCHAT_DEBUG_FAKE_OAUTH";
pub(super) const SECRET_ENVIRONMENT: &str = "COWCHAT_DEBUG_FAKE_OAUTH_SECRET";
const SECRET_HEADER: &str = "x-cowchat-debug-oauth-secret";
const CLIENT_ID: &str = "cowchat-debug";

/// The address the server's HTTP listener is bound to, which the stand-in
/// needs on loopback.
static HTTP_LISTENER: OnceLock<SocketAddr> = OnceLock::new();

pub(crate) fn record_http_listener(address: SocketAddr) {
    let _ = HTTP_LISTENER.set(address);
}

/// What the stand-in signs in with: its default person and the run's secret.
#[derive(Clone)]
pub(crate) struct StandIn {
    person: Person,
    secret: String,
}

/// The person the stand-in signs in.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
pub(crate) struct Person {
    login: String,
    name: String,
    email: String,
    email_verified: bool,
    hd: Option<String>,
}

impl Person {
    fn new(login: &str, name: &str) -> Option<Self> {
        let valid_login = (1..=39).contains(&login.len())
            && login
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
        let name = name.trim();
        (valid_login && !name.is_empty() && name.chars().count() <= 100).then(|| Self {
            login: login.into(),
            name: name.into(),
            email: format!("{login}@example.test"),
            email_verified: true,
            hd: None,
        })
    }

    /// Keep the same subject when a person's email or display name changes.
    fn id(&self) -> u64 {
        let digest = Sha256::digest(self.login.to_ascii_lowercase().as_bytes());
        digest[..6]
            .iter()
            .fold(0u64, |id, byte| (id << 8) | u64::from(*byte))
    }

    /// A code naming the person, signed with the run's secret.
    fn code(&self, secret: &str) -> String {
        let body = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(serde_json::to_vec(self).expect("person serializes"));
        let signature = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(
            signer(secret)
                .chain_update(body.as_bytes())
                .finalize()
                .into_bytes(),
        );
        format!("{body}.{signature}")
    }

    /// The person a code names, when the run's secret signed it.
    fn from_code(code: &str, secret: &str) -> Option<Self> {
        let (body, signature) = code.split_once('.')?;
        let signature = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(signature)
            .ok()?;
        signer(secret)
            .chain_update(body.as_bytes())
            .verify_slice(&signature)
            .ok()?;
        let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(body)
            .ok()?;
        let person: Self = serde_json::from_slice(&bytes).ok()?;
        Self::new(&person.login, &person.name)?;
        Some(person)
    }
}

fn signer(secret: &str) -> Hmac<Sha256> {
    Hmac::<Sha256>::new_from_slice(secret.as_bytes()).expect("HMAC takes any key length")
}

/// The configuration the environment asks for, or None when it doesn't ask
/// for the stand-in or any of its conditions fails.
pub(super) fn configuration(var: &dyn Fn(&str) -> Option<String>) -> Option<Configuration> {
    let identity = var(ENVIRONMENT).filter(|v| !v.is_empty())?;
    let origin = var("COWCHAT_SOCIAL_PUBLIC_ORIGIN").unwrap_or_default();
    let secret = var(SECRET_ENVIRONMENT).unwrap_or_default();
    let Some(mut config) =
        configuration_for(&origin, &identity, &secret, HTTP_LISTENER.get().copied())
    else {
        log::error!(
            "{ENVIRONMENT} needs <login>:<name>, {SECRET_ENVIRONMENT} of at least 32 characters, \
             COWCHAT_SOCIAL_PUBLIC_ORIGIN on loopback http such as http://127.0.0.1:19231/, \
             and --http bound to loopback; the stand-in sign-in is off"
        );
        return None;
    };
    let person = &mut config.debug_stand_in.as_mut()?.person;
    if let Some(email) = var("COWCHAT_DEBUG_FAKE_OAUTH_EMAIL") {
        person.email = email;
    }
    if let Some(verified) = var("COWCHAT_DEBUG_FAKE_OAUTH_EMAIL_VERIFIED") {
        let Ok(verified) = verified.parse() else {
            log::error!("COWCHAT_DEBUG_FAKE_OAUTH_EMAIL_VERIFIED must be true or false");
            return None;
        };
        person.email_verified = verified;
    }
    person.hd = var("COWCHAT_DEBUG_FAKE_OAUTH_HD").filter(|hd| !hd.is_empty());
    Some(config)
}

pub(super) fn configuration_for(
    origin: &str,
    identity: &str,
    secret: &str,
    listener: Option<SocketAddr>,
) -> Option<Configuration> {
    let listener = listener.filter(|address| address.ip().is_loopback())?;
    if secret.len() < 32 {
        return None;
    }
    let url = url::Url::parse(origin).ok()?;
    // The origin names the listener itself: its address, or localhost for it.
    let names_listener = match url.host()? {
        url::Host::Domain(domain) => domain == "localhost",
        url::Host::Ipv4(ip) => std::net::IpAddr::V4(ip) == listener.ip(),
        url::Host::Ipv6(ip) => std::net::IpAddr::V6(ip) == listener.ip(),
    } && url.port_or_known_default() == Some(listener.port());
    if url.scheme() != "http"
        || !names_listener
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let (login, name) = identity.split_once(':')?;
    let person = Person::new(login, name)?;
    let origin = origin.trim_end_matches('/').to_owned();
    let provider = Provider {
        id: CLIENT_ID.into(),
        secret: secret.into(),
        authorize: format!("{origin}/debug/oauth/authorize"),
        token: format!("{origin}/debug/oauth/token"),
        user: format!("{origin}/debug/oauth/user"),
        tokeninfo: format!("{origin}/debug/oauth/tokeninfo"),
    };
    Some(Configuration {
        origin,
        providers: HashMap::from([("google".to_owned(), provider)]),
        team_domains: Vec::new(),
        debug_stand_in: Some(StandIn {
            person,
            secret: secret.into(),
        }),
    })
}

/// Whether a request may reach the stand-in: it comes from loopback and no
/// proxy forwarded it.
pub(super) fn caller_allowed(peer: SocketAddr, headers: &HeaderMap) -> bool {
    peer.ip().is_loopback()
        && !headers.contains_key("x-forwarded-for")
        && !headers.contains_key("forwarded")
}

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/debug/oauth/authorize", get(authorize))
        .route("/debug/oauth/token", post(token))
        .route("/debug/oauth/tokeninfo", get(tokeninfo))
        .route("/debug/oauth/user", get(user))
}

/// The stand-in's configuration, when this server runs it and the caller may
/// reach it.
fn running(
    state: &AppState,
    peer: SocketAddr,
    headers: &HeaderMap,
) -> Result<(Configuration, StandIn), StatusCode> {
    let config = super::configuration(state).ok_or(StatusCode::NOT_FOUND)?;
    let stand_in = config.debug_stand_in.clone().ok_or(StatusCode::NOT_FOUND)?;
    if !caller_allowed(peer, headers) {
        return Err(StatusCode::FORBIDDEN);
    }
    Ok((config, stand_in))
}

#[derive(Deserialize)]
struct Authorize {
    client_id: String,
    redirect_uri: String,
    state: String,
    login: Option<String>,
    name: Option<String>,
    email: Option<String>,
    email_verified: Option<bool>,
    hd: Option<String>,
}

/// Google's consent page, answered at once for a request that carries the
/// run's secret: back to the server's callback with a signed code that names
/// the person.
async fn authorize(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(query): Query<Authorize>,
) -> Response {
    let (config, stand_in) = match running(&state, peer, &headers) {
        Ok(running) => running,
        Err(status) => return status.into_response(),
    };
    let secret = headers.get(SECRET_HEADER).and_then(|v| v.to_str().ok());
    if secret != Some(stand_in.secret.as_str()) {
        return (StatusCode::UNAUTHORIZED, "missing or wrong secret").into_response();
    }
    if query.client_id != CLIENT_ID
        || query.redirect_uri != format!("{}/auth/social/google/callback", config.origin)
    {
        return (StatusCode::BAD_REQUEST, "unknown client or redirect").into_response();
    }
    let mut person = match &query.login {
        Some(login) => match Person::new(login, query.name.as_deref().unwrap_or(login)) {
            Some(person) => person,
            None => return (StatusCode::BAD_REQUEST, "invalid login or name").into_response(),
        },
        None => stand_in.person,
    };
    if let Some(email) = query.email {
        person.email = email;
    }
    if let Some(verified) = query.email_verified {
        person.email_verified = verified;
    }
    if let Some(hd) = query.hd {
        person.hd = (!hd.is_empty()).then_some(hd);
    }
    let mut target = url::Url::parse(&query.redirect_uri).expect("checked redirect");
    target
        .query_pairs_mut()
        .append_pair("state", &query.state)
        .append_pair("code", &person.code(&stand_in.secret));
    Redirect::to(target.as_str()).into_response()
}

#[derive(Deserialize)]
struct Token {
    client_id: String,
    client_secret: String,
    code: String,
}

async fn token(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Form(form): Form<Token>,
) -> Response {
    let stand_in = match running(&state, peer, &headers) {
        Ok((_, stand_in)) => stand_in,
        Err(status) => return status.into_response(),
    };
    if form.client_id != CLIENT_ID
        || form.client_secret != stand_in.secret
        || Person::from_code(&form.code, &stand_in.secret).is_none()
    {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error":"bad_verification_code"})),
        )
            .into_response();
    }
    Json(json!({"access_token":form.code,"token_type":"bearer"})).into_response()
}

#[derive(Deserialize)]
struct TokenInfo {
    access_token: String,
}

async fn tokeninfo(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(query): Query<TokenInfo>,
) -> Result<Json<serde_json::Value>, StatusCode> {
    let (_, stand_in) = running(&state, peer, &headers)?;
    Person::from_code(&query.access_token, &stand_in.secret).ok_or(StatusCode::UNAUTHORIZED)?;
    Ok(Json(json!({"aud":CLIENT_ID,"expires_in":600})))
}

async fn user(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Response {
    let stand_in = match running(&state, peer, &headers) {
        Ok((_, stand_in)) => stand_in,
        Err(status) => return status.into_response(),
    };
    let person = headers
        .get("authorization")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .and_then(|code| Person::from_code(code, &stand_in.secret));
    match person {
        Some(person) => {
            let mut user = json!({
                "sub":person.id().to_string(), "name":person.name,
                "email":person.email, "email_verified":person.email_verified
            });
            if let Some(hd) = person.hd {
                user["hd"] = json!(hd);
            }
            Json(user).into_response()
        }
        None => StatusCode::UNAUTHORIZED.into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SECRET: &str = "0123456789abcdef0123456789abcdef";

    fn loopback() -> Option<SocketAddr> {
        Some("127.0.0.1:19231".parse().unwrap())
    }

    #[test]
    fn loopback_http_origins_turn_it_on() {
        for (origin, listener) in [
            ("http://127.0.0.1:19231/", "127.0.0.1:19231"),
            ("http://127.0.0.1:19231", "127.0.0.1:19231"),
            ("http://[::1]:19231/", "[::1]:19231"),
            ("http://localhost:19231/", "127.0.0.1:19231"),
            ("http://localhost:19231/", "[::1]:19231"),
        ] {
            let config =
                configuration_for(origin, "chad:Chad DePue", SECRET, listener.parse().ok())
                    .unwrap_or_else(|| panic!("{origin} should be allowed"));
            assert_eq!(config.origin, origin.trim_end_matches('/'));
            let google = &config.providers["google"];
            assert_eq!(
                google.authorize,
                format!("{}/debug/oauth/authorize", config.origin)
            );
            assert_eq!(config.providers.len(), 1);
        }
    }

    #[test]
    fn other_hosts_and_schemes_leave_it_off() {
        for origin in [
            "https://127.0.0.1:19231/",
            "http://127.0.0.2:19231/",
            "http://10.0.0.5:19231/",
            "http://192.168.1.20/",
            "http://chat.cowchat.cowboy.inc/",
            "http://localhost.example.com/",
            "http://user@127.0.0.1:19231/",
            "http://127.0.0.1:19231/path",
            "http://127.0.0.1:19231/?q=1",
            "ws://127.0.0.1:19231/",
            "",
        ] {
            assert!(
                configuration_for(origin, "chad:Chad DePue", SECRET, loopback()).is_none(),
                "{origin} should be refused"
            );
        }
    }

    #[test]
    fn the_origin_must_name_the_listener_itself() {
        for (origin, listener) in [
            ("http://127.0.0.1:19999/", "127.0.0.1:19231"),
            ("http://127.0.0.1/", "127.0.0.1:19231"),
            ("http://[::1]:19231/", "127.0.0.1:19231"),
            ("http://127.0.0.1:19231/", "[::1]:19231"),
            ("http://localhost:19999/", "127.0.0.1:19231"),
        ] {
            assert!(
                configuration_for(origin, "chad:Chad DePue", SECRET, listener.parse().ok())
                    .is_none(),
                "{origin} on {listener} should be refused"
            );
        }
    }

    #[test]
    fn a_listener_off_loopback_leaves_it_off() {
        let origin = "http://127.0.0.1:19231/";
        for listener in ["0.0.0.0:19231", "[::]:19231", "192.168.1.20:19231"] {
            assert!(
                configuration_for(origin, "chad:Chad DePue", SECRET, listener.parse().ok())
                    .is_none(),
                "{listener} should be refused"
            );
        }
        assert!(configuration_for(origin, "chad:Chad DePue", SECRET, None).is_none());
        assert!(configuration_for(
            "http://[::1]:19231/",
            "chad:Chad DePue",
            SECRET,
            "[::1]:19231".parse().ok()
        )
        .is_some());
    }

    #[test]
    fn it_needs_a_secret_for_the_run() {
        let origin = "http://127.0.0.1:19231/";
        assert!(configuration_for(origin, "chad:Chad DePue", "", loopback()).is_none());
        assert!(configuration_for(origin, "chad:Chad DePue", "short", loopback()).is_none());
    }

    #[test]
    fn identity_must_name_a_login_and_a_name() {
        let origin = "http://127.0.0.1:19231/";
        for identity in ["chad", ":Chad DePue", "chad:", "chad depue:Chad"] {
            assert!(configuration_for(origin, identity, SECRET, loopback()).is_none());
        }
    }

    #[test]
    fn only_loopback_callers_that_no_proxy_forwarded_reach_it() {
        let empty = HeaderMap::new();
        for peer in ["127.0.0.1:50000", "[::1]:50000"] {
            assert!(caller_allowed(peer.parse().unwrap(), &empty), "{peer}");
        }
        for peer in ["192.168.1.20:50000", "10.0.0.5:50000", "[fe80::1]:50000"] {
            assert!(!caller_allowed(peer.parse().unwrap(), &empty), "{peer}");
        }
        for header in ["x-forwarded-for", "forwarded"] {
            let mut forwarded = HeaderMap::new();
            forwarded.insert(header, "203.0.113.9".parse().unwrap());
            assert!(!caller_allowed(
                "127.0.0.1:50000".parse().unwrap(),
                &forwarded
            ));
        }
    }

    #[test]
    fn a_code_names_one_person_and_needs_the_secret_that_signed_it() {
        let chad = Person::new("chad", "Chad DePue").unwrap();
        assert_eq!(
            Person::from_code(&chad.code(SECRET), SECRET),
            Some(chad.clone())
        );
        assert!(
            Person::from_code(&chad.code(SECRET), "another secret of thirty-two chars").is_none()
        );
        let unsigned = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(serde_json::to_vec(&chad).unwrap());
        assert!(Person::from_code(&unsigned, SECRET).is_none());
        assert!(Person::from_code(&format!("{unsigned}.AAAA"), SECRET).is_none());
        assert_eq!(chad.id(), Person::new("CHAD", "Chad").unwrap().id());
        assert_ne!(chad.id(), Person::new("ryan", "Ryan Chan").unwrap().id());
        assert!(chad.id() < 1 << 53);
    }

    #[test]
    fn the_environment_with_a_bad_origin_offers_no_providers() {
        let environment = |origin: &'static str| {
            move |name: &str| -> Option<String> {
                match name {
                    ENVIRONMENT => Some("chad:Chad DePue".into()),
                    SECRET_ENVIRONMENT => Some(SECRET.into()),
                    "COWCHAT_SOCIAL_PUBLIC_ORIGIN" => Some(origin.into()),
                    "COWCHAT_GOOGLE_CLIENT_ID" | "COWCHAT_GOOGLE_CLIENT_SECRET" => {
                        Some("real".into())
                    }
                    _ => None,
                }
            }
        };
        for origin in ["https://chat.example/", "http://10.0.0.5:19231/", ""] {
            let config = Configuration::from_env(&environment(origin));
            assert!(
                config.is_none_or(|config| config.providers.is_empty()),
                "{origin} offered providers"
            );
        }
    }
}

#[cfg(test)]
pub(super) mod flow_tests {
    use super::*;
    use crate::store::social::OAuthIntent;
    use axum::http::StatusCode;
    use serde_json::Value;

    const SECRET: &str = "0123456789abcdef0123456789abcdef";

    pub(in crate::social) async fn serve(stand_in: bool) -> (String, AppState) {
        let state = super::super::tests::state();
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = socket.local_addr().unwrap();
        let base = format!("http://{address}");
        let mut config = stand_in
            .then(|| {
                configuration_for(
                    &format!("{base}/"),
                    "chad:Chad DePue",
                    SECRET,
                    Some(address),
                )
            })
            .flatten();
        if let Some(config) = &mut config {
            config.team_domains = vec!["example.test".into(), "work.test".into()];
        }
        state.store.social_configuration.set(config).ok().unwrap();
        let app = crate::web::router(state.clone());
        tokio::spawn(async move {
            axum::serve(
                socket,
                app.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .await
            .unwrap();
        });
        (base, state)
    }

    fn client() -> reqwest::Client {
        reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap()
    }

    fn location(response: &reqwest::Response) -> url::Url {
        url::Url::parse(response.headers()["location"].to_str().unwrap()).unwrap()
    }

    fn pair(url: &url::Url, name: &str) -> String {
        url.query_pairs()
            .find(|(key, _)| key == name)
            .unwrap()
            .1
            .into_owned()
    }

    /// Starts a sign-in as the app does and returns the verifier, the request
    /// id and the stand-in's authorize URL.
    async fn start(base: &str) -> (String, Value, url::Url) {
        start_with(base, OAuthIntent::SignIn).await
    }

    async fn start_with(base: &str, intent: OAuthIntent<'_>) -> (String, Value, url::Url) {
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let request = match intent {
            OAuthIntent::SignIn => client().post(format!("{base}/auth/social/start")),
            OAuthIntent::Link(key) => client()
                .post(format!("{base}/auth/social/start"))
                .header("x-cowchat-key", key),
            OAuthIntent::Verify(key) => client()
                .post(format!("{base}/auth/social/verify/start"))
                .header("x-cowchat-key", key),
        };
        let start: Value = request
            .json(&json!({"provider":"google","code_challenge":challenge,"callback_port":49233}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let authorize = url::Url::parse(start["authorization_url"].as_str().unwrap()).unwrap();
        (verifier, start, authorize)
    }

    /// Signs in as the app does, with the browser's part done by following
    /// the redirects, and returns the exchange's reply.
    pub(in crate::social) async fn sign_in(base: &str, claims: &[(&str, &str)]) -> Value {
        exchange(base, OAuthIntent::SignIn, claims).await
    }

    pub(in crate::social) async fn exchange(
        base: &str,
        intent: OAuthIntent<'_>,
        claims: &[(&str, &str)],
    ) -> Value {
        let (verifier, start, mut authorize) = start_with(base, intent).await;
        assert_eq!(
            authorize.as_str().split('?').next().unwrap(),
            format!("{base}/debug/oauth/authorize")
        );
        assert_eq!(pair(&authorize, "scope"), "openid email profile");
        authorize
            .query_pairs_mut()
            .extend_pairs(claims.iter().copied());
        let consent = client()
            .get(authorize)
            .header(SECRET_HEADER, SECRET)
            .send()
            .await
            .unwrap();
        assert_eq!(consent.status(), StatusCode::SEE_OTHER);
        let callback = location(&consent);
        assert!(callback
            .as_str()
            .starts_with(&format!("{base}/auth/social/google/callback?")));
        let back = client().get(callback).send().await.unwrap();
        assert_eq!(back.status(), StatusCode::SEE_OTHER);
        let app = location(&back);
        assert_eq!(app.host_str(), Some("127.0.0.1"));
        assert_eq!(app.port(), Some(49233));
        client()
            .post(format!("{base}/auth/social/exchange"))
            .json(
                &json!({"request_id":start["request_id"],"code_verifier":verifier,
                "completion_code":pair(&app, "completion_code")}),
            )
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    }

    #[tokio::test]
    async fn sign_in_runs_end_to_end_on_loopback() {
        let (base, _state) = serve(true).await;
        let capabilities: Value = reqwest::get(format!("{base}/social/v1/capabilities"))
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(capabilities["providers"], json!(["google"]));

        let chad = sign_in(&base, &[]).await;
        assert_eq!(chad["status"], "complete");
        assert!(chad["device_key"].as_str().unwrap().starts_with("csoc_"));
        assert_eq!(chad["account"]["display_name"], "Chad DePue");
        let again = sign_in(&base, &[]).await;
        assert_eq!(again["account"]["id"], chad["account"]["id"]);

        let ryan = sign_in(&base, &[("login", "ryan"), ("name", "Ryan Chan")]).await;
        assert_eq!(ryan["account"]["display_name"], "Ryan Chan");
        assert_ne!(ryan["account"]["id"], chad["account"]["id"]);
    }

    #[tokio::test]
    async fn the_stand_in_signs_the_claims_for_each_google_account() {
        let (base, state) = serve(true).await;
        for (login, verified, hd, domain) in [
            ("chad", "true", Some("Work.test"), Some("work.test")),
            ("ryan", "true", Some("work.test"), Some("work.test")),
            ("sam", "true", None, None),
            ("ryan", "false", Some("work.test"), None),
        ] {
            let email = format!("{login}@work.test");
            let mut claims = vec![
                ("login", login),
                ("email", &email),
                ("email_verified", verified),
            ];
            if let Some(hd) = hd {
                claims.push(("hd", hd));
            }
            let reply = sign_in(&base, &claims).await;
            let subject = Person::new(login, login).unwrap().id().to_string();
            let saved = state.store.social_google_identity_for_test(&subject);
            assert_eq!(saved["account_id"], reply["account"]["id"]);
            assert_eq!(saved["email"], email);
            assert_eq!(saved["hosted_domain"], json!(domain));
            assert_eq!(saved["domain_verified_at"].is_i64(), domain.is_some());
        }
    }

    #[tokio::test]
    async fn authorize_needs_the_secret() {
        let (base, _state) = serve(true).await;
        let (_, _, authorize) = start(&base).await;
        let missing = client().get(authorize.clone()).send().await.unwrap();
        assert_eq!(missing.status(), StatusCode::UNAUTHORIZED);
        let wrong = client()
            .get(authorize)
            .header(SECRET_HEADER, "fedcba9876543210fedcba9876543210")
            .send()
            .await
            .unwrap();
        assert_eq!(wrong.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn a_forged_code_never_signs_anyone_in() {
        let (base, _state) = serve(true).await;
        let (_, _, authorize) = start(&base).await;
        let forged = Person::new("ryan", "Ryan Chan")
            .unwrap()
            .code("someone else's secret of 32 chars!");
        let info = client()
            .get(format!("{base}/debug/oauth/tokeninfo"))
            .query(&[("access_token", &forged)])
            .send()
            .await
            .unwrap();
        assert_eq!(info.status(), StatusCode::UNAUTHORIZED);
        let callback = client()
            .get(format!("{base}/auth/social/google/callback"))
            .query(&[("state", pair(&authorize, "state")), ("code", forged)])
            .send()
            .await
            .unwrap();
        assert_eq!(callback.status(), StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn a_forwarded_caller_is_refused() {
        let (base, _state) = serve(true).await;
        let (_, _, authorize) = start(&base).await;
        let consent = client()
            .get(authorize)
            .header(SECRET_HEADER, SECRET)
            .header("x-forwarded-for", "203.0.113.9")
            .send()
            .await
            .unwrap();
        assert_eq!(consent.status(), StatusCode::FORBIDDEN);
        let start = client()
            .post(format!("{base}/auth/social/start"))
            .header("x-forwarded-for", "203.0.113.9")
            .json(
                &json!({"provider":"google","code_challenge":"x".repeat(43),"callback_port":49233}),
            )
            .send()
            .await
            .unwrap();
        assert_eq!(start.status(), StatusCode::FORBIDDEN);
        let verify = client()
            .post(format!("{base}/auth/social/verify/start"))
            .header("x-cowchat-key", "csoc_test")
            .header("forwarded", "for=203.0.113.9")
            .json(
                &json!({"provider":"google","code_challenge":"A".repeat(43),"callback_port":49233}),
            )
            .send()
            .await
            .unwrap();
        assert_eq!(verify.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn the_routes_answer_nothing_without_the_stand_in() {
        let (base, _state) = serve(false).await;
        let authorize = client()
            .get(format!(
                "{base}/debug/oauth/authorize?client_id=cowchat-debug&redirect_uri=x&state=s"
            ))
            .header(SECRET_HEADER, SECRET)
            .send()
            .await
            .unwrap();
        assert_eq!(authorize.status(), StatusCode::NOT_FOUND);
        let user = client()
            .get(format!("{base}/debug/oauth/user"))
            .bearer_auth(Person::new("chad", "Chad").unwrap().code(SECRET))
            .send()
            .await
            .unwrap();
        assert_eq!(user.status(), StatusCode::NOT_FOUND);
        let info = client()
            .get(format!("{base}/debug/oauth/tokeninfo"))
            .query(&[(
                "access_token",
                Person::new("chad", "Chad").unwrap().code(SECRET),
            )])
            .send()
            .await
            .unwrap();
        assert_eq!(info.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn authorize_refuses_another_redirect() {
        let (base, _state) = serve(true).await;
        let response = client()
            .get(format!("{base}/debug/oauth/authorize"))
            .header(SECRET_HEADER, SECRET)
            .query(&[
                ("client_id", "cowchat-debug"),
                (
                    "redirect_uri",
                    "https://attacker.example/auth/social/google/callback",
                ),
                ("state", "s"),
            ])
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    }
}
