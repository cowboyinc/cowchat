//! Debug builds only: the server's token exchange with its loopback stand-in
//! for GitHub carries the run's secret, so it never goes through a proxy, even
//! with `HTTP_PROXY` set. The real server runs as a child process with the
//! proxy in its environment, and a listener stands in for the proxy and counts
//! the connections it gets.
#![cfg(all(unix, debug_assertions))]

use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    io::Read,
    net::TcpListener,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

const SECRET: &str = "0123456789abcdef0123456789abcdef";
const SECRET_HEADER: &str = "x-cowchat-debug-oauth-secret";

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap()
}

fn pair(url: &url::Url, name: &str) -> String {
    url.query_pairs()
        .find(|(key, _)| key == name)
        .unwrap()
        .1
        .into_owned()
}

#[tokio::test]
async fn the_stand_in_exchange_ignores_http_proxy() {
    // A listener that stands in for the proxy and counts who connects.
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let connections = Arc::new(AtomicUsize::new(0));
    let seen = connections.clone();
    std::thread::spawn(move || {
        for stream in proxy.incoming().flatten() {
            seen.fetch_add(1, Ordering::SeqCst);
            let mut stream = stream;
            let mut buffer = [0u8; 1024];
            let _ = stream.read(&mut buffer);
        }
    });

    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let home = tempfile::tempdir().unwrap();
    let proxy_url = format!("http://127.0.0.1:{proxy_port}");
    let _server = ChildGuard(
        Command::new(env!("CARGO_BIN_EXE_cowchat-server"))
            .args(["serve", "--no-tcp", "--http", &format!("127.0.0.1:{port}")])
            .arg("--socket")
            .arg(home.path().join("cowchat.sock"))
            .arg("--db")
            .arg(home.path().join("cowchat.db"))
            .arg("--key-file")
            .arg(home.path().join("auth.key"))
            .env("HOME", home.path())
            .env("RUST_LOG", "error")
            .env("HTTP_PROXY", &proxy_url)
            .env("http_proxy", &proxy_url)
            .env("ALL_PROXY", &proxy_url)
            .env_remove("NO_PROXY")
            .env_remove("no_proxy")
            .env(
                "COWCHAT_SOCIAL_PUBLIC_ORIGIN",
                format!("http://127.0.0.1:{port}/"),
            )
            .env("COWCHAT_DEBUG_FAKE_OAUTH", "chad:Chad DePue")
            .env("COWCHAT_DEBUG_FAKE_OAUTH_SECRET", SECRET)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("cowchat-server should launch"),
    );
    let base = format!("http://127.0.0.1:{port}");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let capabilities = client()
            .get(format!("{base}/social/v1/capabilities"))
            .send()
            .await;
        if let Ok(response) = capabilities {
            let body: Value = response.json().await.unwrap_or_default();
            if body["providers"] == json!(["github"]) {
                break;
            }
        }
        assert!(Instant::now() < deadline, "the server never offered GitHub");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let verifier = "v".repeat(64);
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(Sha256::digest(verifier.as_bytes()));
    let start: Value = client()
        .post(format!("{base}/auth/social/start"))
        .json(&json!({"provider":"github","code_challenge":challenge,"callback_port":49233}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let authorize = url::Url::parse(start["authorization_url"].as_str().unwrap()).unwrap();
    let consent = client()
        .get(authorize)
        .header(SECRET_HEADER, SECRET)
        .send()
        .await
        .unwrap();
    assert_eq!(consent.status(), reqwest::StatusCode::SEE_OTHER);
    let callback = url::Url::parse(consent.headers()["location"].to_str().unwrap()).unwrap();
    // The server exchanges the code with the stand-in here.
    let back = client().get(callback).send().await.unwrap();
    assert_eq!(back.status(), reqwest::StatusCode::SEE_OTHER);
    let app = url::Url::parse(back.headers()["location"].to_str().unwrap()).unwrap();
    let exchanged: Value = client()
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
        .unwrap();
    assert_eq!(exchanged["status"], "complete");
    assert_eq!(connections.load(Ordering::SeqCst), 0, "the proxy was used");
}
