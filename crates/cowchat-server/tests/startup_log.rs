#![cfg(unix)]
//! `serve --http` tells remote clients where the API key lives, and never
//! writes the key itself to the log.

use std::{
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn serve_with_http_logs_the_key_path_not_the_key() {
    let temporary = tempfile::TempDir::new().unwrap();
    let key_file = temporary.path().join("auth.key");
    let mut server = ChildGuard(
        Command::new(env!("CARGO_BIN_EXE_cowchat-server"))
            .args(["serve", "--no-tcp", "--socket"])
            .arg(temporary.path().join("cowchat.sock"))
            .arg("--db")
            .arg(temporary.path().join("cowchat.db"))
            .arg("--key-file")
            .arg(&key_file)
            .args(["--http", "127.0.0.1:0"])
            .env("RUST_LOG", "info")
            .env("TOKIO_WORKER_THREADS", "2")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("real cowchat-server should launch"),
    );

    // Everything `serve` logs up to its HTTP listener line is startup log.
    let (lines_tx, lines_rx) = mpsc::channel();
    let stderr = server.0.stderr.take().unwrap();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if lines_tx.send(line).is_err() {
                break;
            }
        }
    });
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut log = String::new();
    while !log.contains("HTTP/WebSocket listening on") {
        let remaining = deadline.saturating_duration_since(Instant::now());
        let line = lines_rx
            .recv_timeout(remaining)
            .unwrap_or_else(|_| panic!("HTTP listener did not come up: {log}"));
        log.push_str(&line);
        log.push('\n');
    }

    let key = std::fs::read_to_string(&key_file).unwrap();
    let key = key.trim();
    assert!(!key.is_empty());
    assert!(
        !log.contains(key),
        "the startup log must not contain the API key"
    );
    assert!(
        log.contains(&format!(
            "Remote HTTP/WebSocket clients need the API key in {}",
            key_file.display()
        )),
        "the startup log names the key file: {log}"
    );
}
