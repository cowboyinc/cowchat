//! The CLI's HTTP clients. Neither follows a redirect, so a key header never
//! reaches a host the command didn't name.

use std::time::Duration;

/// Session start, end, heartbeat, presence and room lookups. Hooks run these,
/// so a slow server must not hold up the agent.
pub(crate) const SHORT: Duration = Duration::from_secs(5);
/// Messages, artifacts, invite redemption, and files up to 25 MiB.
pub(crate) const FILES: Duration = Duration::from_secs(60);

pub(crate) fn client(timeout: Duration) -> Result<reqwest::Client, reqwest::Error> {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(timeout)
        .build()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn clients_do_not_follow_redirects() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = [0u8; 1024];
                let _ = socket.read(&mut request).await.unwrap();
                socket
                    .write_all(
                        b"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/elsewhere\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    )
                    .await
                    .unwrap();
            }
        });
        for timeout in [SHORT, FILES] {
            let response = client(timeout)
                .unwrap()
                .get(format!("http://{address}/"))
                .header("x-cowchat-key", "secret")
                .send()
                .await
                .unwrap();
            assert_eq!(response.status(), reqwest::StatusCode::FOUND);
        }
        server.await.unwrap();
    }
}
