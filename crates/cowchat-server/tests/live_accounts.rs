//! Signs in two people for a live run against a local server, as in task 5 of
//! `docs/plans/cowchat-wire-contract.md`. The server creates accounts only
//! through Google sign-in, so this runs the store's sign-in steps
//! with a made-up provider identity, as `crates/cowchat-cli/tests/hosted_key.rs`
//! does. Everything after sign-in (friends, bots, keys, rooms) goes through the
//! running server's HTTP API.
//!
//! ```sh
//! COWCHAT_LIVE_DIR=target/live cargo test -p cowchat-server --test live_accounts -- --ignored
//! ```
//!
//! It opens `$COWCHAT_LIVE_DIR/server.db` and writes `<name>.json` beside it
//! for each person, holding the account and its device key, mode 0600.
use base64::Engine;
use cowchat_server::store::social::OAuthIntent;
use sha2::Digest;
use std::os::unix::fs::PermissionsExt;

#[test]
#[ignore = "sets up a live run; needs COWCHAT_LIVE_DIR"]
fn sign_in_live_accounts() {
    let dir = std::path::PathBuf::from(
        std::env::var("COWCHAT_LIVE_DIR").expect("set COWCHAT_LIVE_DIR to the live run's folder"),
    );
    std::fs::create_dir_all(&dir).unwrap();
    let store = cowchat_server::store::Store::open(&dir.join("server.db")).unwrap();
    let verifier = "v".repeat(64);
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(sha2::Sha256::digest(verifier.as_bytes()));
    for (subject, name) in [("live-patrick", "Patrick"), ("live-chad", "Chad")] {
        let (request, state) = store
            .social_oauth_start("google", &challenge, OAuthIntent::SignIn, 49233, "live-run")
            .unwrap();
        store.social_oauth_claim("google", &state).unwrap();
        let (_, code) = store
            .social_oauth_complete(
                "google",
                &state,
                &serde_json::json!({"sub":subject,"name":name}),
            )
            .unwrap();
        let login = store
            .social_oauth_exchange(&request, &verifier, &code)
            .unwrap();
        let path = dir.join(format!("{}.json", name.to_lowercase()));
        std::fs::write(&path, login.to_string()).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
}
