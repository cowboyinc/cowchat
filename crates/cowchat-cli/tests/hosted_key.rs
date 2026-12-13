use std::os::unix::fs::PermissionsExt;

#[tokio::test]
async fn session_start_rejects_wrong_server_metadata_and_permissions() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let session_id = format!("session:{}", uuid::Uuid::new_v4());
    let suffix = session_id.strip_prefix("session:").unwrap();
    let sessions = home.join(".cowchat/sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let record = serde_json::json!({
        "url":"wss://chat.example/ws", "id":session_id, "name":"worker",
        "harness":"codex", "folder":"repo", "branch":"main",
        "room_id":"room-1", "room_name":"repo", "session_token":"csoc_token"
    });
    let path = sessions.join(format!("{suffix}.json"));
    std::fs::write(&path, record.to_string()).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let run = |url: &'static str, folder: &'static str| {
        tokio::process::Command::new(env!("CARGO_BIN_EXE_cowchat"))
            .args([
                "--url",
                url,
                "--name",
                "worker",
                "session",
                "start",
                "--id",
                &session_id,
                "--harness",
                "codex",
                "--folder",
                folder,
                "--branch",
                "main",
            ])
            .env("HOME", home)
            .env("COWCHAT_SESSION_FILE", &path)
            .output()
    };
    assert!(!run("wss://other.example/ws", "repo")
        .await
        .unwrap()
        .status
        .success());
    assert!(!run("wss://chat.example/ws", "other")
        .await
        .unwrap()
        .status
        .success());
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!run("wss://chat.example/ws", "repo")
        .await
        .unwrap()
        .status
        .success());
}
