//! Debug builds only: a stand-in GitHub on loopback, so a debug build of the
//! Mac app can sign in to a server on this Mac through its real sign-in code.
//!
//! `COWCHAT_DEBUG_FAKE_OAUTH=<login>:<display name>` turns it on, together
//! with `COWCHAT_SOCIAL_PUBLIC_ORIGIN` set to `http://127.0.0.1:<port>/`,
//! `http://[::1]:<port>/` or `http://localhost:<port>/`. The server then offers
//! GitHub sign-in whose authorize, token and user endpoints are the routes
//! below, on the server itself. Authorize signs in the configured person at
//! once, or the person named by the `login` and `name` query parameters, which
//! a seed script appends. Any other origin leaves it off. A release build
//! compiles none of this.

use super::{Configuration, Provider};
use crate::web::AppState;
use axum::{
    extract::{Form, Query, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Redirect, Response},
    routing::{get, post},
    Json, Router,
};
use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::HashMap;

pub(super) const ENVIRONMENT: &str = "COWCHAT_DEBUG_FAKE_OAUTH";
const CLIENT_ID: &str = "cowchat-debug";

/// The person the stand-in signs in.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
pub(crate) struct Person {
    login: String,
    name: String,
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
        })
    }

    /// GitHub's numeric user id, stable for a login.
    fn id(&self) -> u64 {
        let digest = Sha256::digest(self.login.to_ascii_lowercase().as_bytes());
        digest[..6]
            .iter()
            .fold(0u64, |id, byte| (id << 8) | u64::from(*byte))
    }

    fn code(&self) -> String {
        base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(serde_json::to_vec(self).expect("person serializes"))
    }

    fn from_code(code: &str) -> Option<Self> {
        let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(code)
            .ok()?;
        let person: Self = serde_json::from_slice(&bytes).ok()?;
        Self::new(&person.login, &person.name)
    }
}

/// The configuration the environment asks for, or None when it doesn't ask
/// for the stand-in or names an origin off loopback.
pub(super) fn configuration() -> Option<Configuration> {
    let identity = std::env::var(ENVIRONMENT).ok().filter(|v| !v.is_empty())?;
    let origin = std::env::var("COWCHAT_SOCIAL_PUBLIC_ORIGIN").unwrap_or_default();
    let config = configuration_for(&origin, &identity);
    if config.is_none() {
        log::error!(
            "{ENVIRONMENT} needs <login>:<name> and COWCHAT_SOCIAL_PUBLIC_ORIGIN on loopback \
             http, such as http://127.0.0.1:19231/; the stand-in sign-in is off"
        );
    }
    config
}

pub(super) fn configuration_for(origin: &str, identity: &str) -> Option<Configuration> {
    let url = url::Url::parse(origin).ok()?;
    let loopback = match url.host()? {
        url::Host::Domain(domain) => domain == "localhost",
        url::Host::Ipv4(ip) => ip == std::net::Ipv4Addr::LOCALHOST,
        url::Host::Ipv6(ip) => ip == std::net::Ipv6Addr::LOCALHOST,
    };
    if url.scheme() != "http"
        || !loopback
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
        secret: CLIENT_ID.into(),
        authorize: format!("{origin}/debug/oauth/authorize"),
        token: format!("{origin}/debug/oauth/token"),
        user: format!("{origin}/debug/oauth/user"),
        tokeninfo: None,
    };
    Some(Configuration {
        origin,
        providers: HashMap::from([("github".to_owned(), provider)]),
        debug_person: Some(person),
    })
}

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/debug/oauth/authorize", get(authorize))
        .route("/debug/oauth/token", post(token))
        .route("/debug/oauth/user", get(user))
}

/// The stand-in's configuration, when this server runs it.
fn running(state: &AppState) -> Option<(Configuration, Person)> {
    let config = super::configuration(state)?;
    let person = config.debug_person.clone()?;
    Some((config, person))
}

fn not_found() -> Response {
    StatusCode::NOT_FOUND.into_response()
}

#[derive(Deserialize)]
struct Authorize {
    client_id: String,
    redirect_uri: String,
    state: String,
    login: Option<String>,
    name: Option<String>,
}

/// GitHub's consent page, answered at once: back to the server's callback
/// with a code that names the person.
async fn authorize(State(state): State<AppState>, Query(query): Query<Authorize>) -> Response {
    let Some((config, default)) = running(&state) else {
        return not_found();
    };
    if query.client_id != CLIENT_ID
        || query.redirect_uri != format!("{}/auth/social/github/callback", config.origin)
    {
        return (StatusCode::BAD_REQUEST, "unknown client or redirect").into_response();
    }
    let person = match &query.login {
        Some(login) => match Person::new(login, query.name.as_deref().unwrap_or(login)) {
            Some(person) => person,
            None => return (StatusCode::BAD_REQUEST, "invalid login or name").into_response(),
        },
        None => default,
    };
    let mut target = url::Url::parse(&query.redirect_uri).expect("checked redirect");
    target
        .query_pairs_mut()
        .append_pair("state", &query.state)
        .append_pair("code", &person.code());
    Redirect::to(target.as_str()).into_response()
}

#[derive(Deserialize)]
struct Token {
    client_id: String,
    code: String,
}

async fn token(State(state): State<AppState>, Form(form): Form<Token>) -> Response {
    if running(&state).is_none() {
        return not_found();
    }
    if form.client_id != CLIENT_ID || Person::from_code(&form.code).is_none() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error":"bad_verification_code"})),
        )
            .into_response();
    }
    Json(json!({"access_token":form.code,"token_type":"bearer"})).into_response()
}

async fn user(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if running(&state).is_none() {
        return not_found();
    }
    let person = headers
        .get("authorization")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .and_then(Person::from_code);
    match person {
        Some(person) => {
            Json(json!({"id":person.id(),"login":person.login,"name":person.name})).into_response()
        }
        None => StatusCode::UNAUTHORIZED.into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loopback_http_origins_turn_it_on() {
        for origin in [
            "http://127.0.0.1:19231/",
            "http://127.0.0.1:19231",
            "http://[::1]:19231/",
            "http://localhost:19231/",
        ] {
            let config = configuration_for(origin, "chad:Chad DePue")
                .unwrap_or_else(|| panic!("{origin} should be allowed"));
            assert_eq!(config.origin, origin.trim_end_matches('/'));
            let github = &config.providers["github"];
            assert_eq!(
                github.authorize,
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
                configuration_for(origin, "chad:Chad DePue").is_none(),
                "{origin} should be refused"
            );
        }
    }

    #[test]
    fn identity_must_name_a_login_and_a_name() {
        let origin = "http://127.0.0.1:19231/";
        assert!(configuration_for(origin, "chad").is_none());
        assert!(configuration_for(origin, ":Chad DePue").is_none());
        assert!(configuration_for(origin, "chad:").is_none());
        assert!(configuration_for(origin, "chad depue:Chad").is_none());
    }

    #[test]
    fn a_code_names_one_person_with_a_stable_id() {
        let chad = Person::new("chad", "Chad DePue").unwrap();
        assert_eq!(Person::from_code(&chad.code()), Some(chad.clone()));
        assert_eq!(chad.id(), Person::new("CHAD", "Chad").unwrap().id());
        assert_ne!(chad.id(), Person::new("ryan", "Ryan Chan").unwrap().id());
        assert!(chad.id() < 1 << 53);
        assert!(Person::from_code("not-a-code").is_none());
    }
}

#[cfg(test)]
mod flow_tests {
    use super::*;
    use axum::http::StatusCode;
    use serde_json::Value;

    async fn serve(origin_for: impl FnOnce(&str) -> Option<Configuration>) -> (String, AppState) {
        let state = super::super::tests::state();
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", socket.local_addr().unwrap());
        state
            .store
            .social_configuration
            .set(origin_for(&base))
            .ok()
            .unwrap();
        let app = crate::web::router(state.clone());
        tokio::spawn(async move {
            axum::serve(
                socket,
                app.into_make_service_with_connect_info::<std::net::SocketAddr>(),
            )
            .await
            .unwrap();
        });
        (base, state)
    }

    fn location(response: &reqwest::Response) -> url::Url {
        url::Url::parse(response.headers()["location"].to_str().unwrap()).unwrap()
    }

    /// Signs in as the app does, with the browser's part done by following
    /// the redirects, and returns the exchange's reply.
    async fn sign_in(base: &str, person: Option<(&str, &str)>) -> Value {
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let start: Value = client
            .post(format!("{base}/auth/social/start"))
            .json(&json!({"provider":"github","code_challenge":challenge,"callback_port":49233}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let mut authorize = url::Url::parse(start["authorization_url"].as_str().unwrap()).unwrap();
        assert_eq!(
            authorize.as_str().split('?').next().unwrap(),
            format!("{base}/debug/oauth/authorize")
        );
        if let Some((login, name)) = person {
            authorize
                .query_pairs_mut()
                .append_pair("login", login)
                .append_pair("name", name);
        }
        let consent = client.get(authorize).send().await.unwrap();
        assert_eq!(consent.status(), StatusCode::SEE_OTHER);
        let callback = location(&consent);
        assert!(callback
            .as_str()
            .starts_with(&format!("{base}/auth/social/github/callback?")));
        let back = client.get(callback).send().await.unwrap();
        assert_eq!(back.status(), StatusCode::SEE_OTHER);
        let app = location(&back);
        assert_eq!(app.host_str(), Some("127.0.0.1"));
        assert_eq!(app.port(), Some(49233));
        let completion = app
            .query_pairs()
            .find(|(k, _)| k == "completion_code")
            .unwrap()
            .1
            .into_owned();
        client
            .post(format!("{base}/auth/social/exchange"))
            .json(&json!({"request_id":start["request_id"],"code_verifier":verifier,"completion_code":completion}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    }

    #[tokio::test]
    async fn sign_in_runs_end_to_end_on_loopback() {
        let (base, _state) =
            serve(|base| configuration_for(&format!("{base}/"), "chad:Chad DePue")).await;
        let capabilities: Value = reqwest::get(format!("{base}/social/v1/capabilities"))
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(capabilities["providers"], json!(["github"]));

        let chad = sign_in(&base, None).await;
        assert_eq!(chad["status"], "complete");
        assert!(chad["device_key"].as_str().unwrap().starts_with("csoc_"));
        assert_eq!(chad["account"]["display_name"], "Chad DePue");
        let again = sign_in(&base, None).await;
        assert_eq!(again["account"]["id"], chad["account"]["id"]);

        let ryan = sign_in(&base, Some(("ryan", "Ryan Chan"))).await;
        assert_eq!(ryan["account"]["display_name"], "Ryan Chan");
        assert_ne!(ryan["account"]["id"], chad["account"]["id"]);
    }

    #[tokio::test]
    async fn the_routes_answer_nothing_without_the_stand_in() {
        let (base, _state) = serve(|_| None).await;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let authorize = client
            .get(format!(
                "{base}/debug/oauth/authorize?client_id=cowchat-debug&redirect_uri=x&state=s"
            ))
            .send()
            .await
            .unwrap();
        assert_eq!(authorize.status(), StatusCode::NOT_FOUND);
        let user = client
            .get(format!("{base}/debug/oauth/user"))
            .bearer_auth(Person::new("chad", "Chad").unwrap().code())
            .send()
            .await
            .unwrap();
        assert_eq!(user.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn authorize_refuses_another_redirect() {
        let (base, _state) =
            serve(|base| configuration_for(&format!("{base}/"), "chad:Chad DePue")).await;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let response = client
            .get(format!("{base}/debug/oauth/authorize"))
            .query(&[
                ("client_id", "cowchat-debug"),
                (
                    "redirect_uri",
                    "https://attacker.example/auth/social/github/callback",
                ),
                ("state", "s"),
            ])
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    }
}
