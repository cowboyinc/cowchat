//! Two Claude Code sessions on one server. Only the turns are scripted.
use super::*;
use cowchat_core::ChatMessage;
use serde::Serialize;
use serde_json::{json, Value};
use tokio::process::Child;

const ROUNDUP_MINUTES: i64 = 60;

#[derive(Serialize)]
struct Wake {
    wake_id: String,
    kind: String,
    read_count: usize,
    // From each server timestamp to observing exit 2, before reading any page.
    delivery_latency_ms: std::collections::BTreeMap<String, i64>,
}

struct Agent<'a> {
    claude: Claude<'a>,
    id: String,
    wake_file: PathBuf,
    listener: Option<Child>,
    wakes: Vec<Wake>,
}

fn rendered(message: &ChatMessage) -> String {
    format!(
        "[{}] [{}] #{} {}: {}",
        message.room_id,
        message.timestamp.format("%H:%M:%S"),
        message.seq,
        message.agent_name,
        message.content
    )
}

/// How `session read --wake` prints a message: one its session's owner sent
/// starts with the owner mark.
fn read_line(message: &ChatMessage, owner: &str) -> String {
    let line = rendered(message);
    if message.metadata["sender_kind"] == "person" && message.metadata["sender_account_id"] == owner
    {
        format!("[from your user, verified] {line}")
    } else {
        line
    }
}

async fn quiet_exit(child: Child) {
    let output = finished(child, 10).await;
    assert!(
        output.status.success(),
        "unexpected wake: {}",
        stderr(&output)
    );
    assert!(output.stdout.is_empty() && output.stderr.is_empty());
}

impl<'a> Agent<'a> {
    async fn start(social: &'a Social, mode: &str) -> Self {
        let claude = Claude::new(social);
        let context = context_of(&claude.session_hook("start", Some(mode)));
        assert!(!context.contains("Couldn't"), "{context}");
        let env = claude.exports();
        assert_eq!(env["COWCHAT_URL"], social.url);
        let listener = claude.listener("SessionStart").await;
        Self {
            claude,
            id: env["COWCHAT_AGENT_ID"].clone(),
            wake_file: PathBuf::from(&env["COWCHAT_WAKE_FILE"]),
            listener: Some(listener),
            wakes: Vec::new(),
        }
    }

    async fn stop(&mut self) {
        self.claude.hook("idle");
        let next = self.claude.listener("Stop").await;
        // A post that didn't wake us still requires a real Stop takeover.
        if let Some(previous) = self.listener.replace(next) {
            quiet_exit(previous).await;
        }
    }

    fn assert_running(&mut self) {
        let listener = self.listener.as_mut().unwrap();
        if let Some(status) = listener.try_wait().unwrap() {
            panic!("listener for {} exited early with {status}", self.id);
        }
    }

    async fn ready(&mut self, human: &CowchatClient, room: &str) {
        // The explicit idle presence sent by Stop overrides the waiter's
        // transient "waiting" status. Only a joined socket has connected_at.
        for _ in 0..200 {
            self.assert_running();
            if human
                .list_agents(Some(room))
                .await
                .unwrap()
                .iter()
                .any(|agent| agent.agent_id == self.id && agent.connected_at.is_some())
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("{} did not join {room}", self.id);
    }

    // Silence counts only once the listener has processed this exact post.
    async fn quiet_through(&mut self, message: &ChatMessage) {
        for _ in 0..200 {
            self.assert_running();
            let state = wake_state(&self.wake_file);
            assert_eq!(
                state["unread"],
                json!([]),
                "unexpected wake for {}",
                self.id
            );
            if state["rooms"][&message.room_id]["scanned"]
                .as_i64()
                .is_some_and(|seq| seq >= message.seq)
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        panic!("{} did not scan {}", self.id, message.message_id);
    }

    async fn command(&self, args: &[&str]) -> String {
        let output = self.claude.session().args(args).output().await.unwrap();
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        String::from_utf8(output.stdout).unwrap()
    }

    async fn status(&self) -> Value {
        serde_json::from_str(&self.command(&["wake"]).await).unwrap()
    }

    async fn owner_sets(&self, mode: &str) {
        let social = self.claude.social;
        let result: Value = reqwest::Client::new()
            .put(format!(
                "http://{}/social/v1/sessions/{}/wake",
                social.addr, self.id
            ))
            .header("x-cowchat-key", &social.device_key)
            .json(&json!({"mode":mode}))
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(result["wake"]["mode"], mode);
        assert_eq!(result["wake"]["set_by"], "owner");
    }

    async fn post(&self, room: &str, text: &str, mention: Option<&str>) -> ChatMessage {
        let mut args = vec!["reply", room, text];
        if let Some(id) = mention {
            args.extend(["--mention", id]);
        }
        let receipt = self.command(&args).await;
        // There is only one writer at each step. Resolve the CLI receipt
        // against the stored message to get the server's real message ID.
        let message = self
            .claude
            .social
            .store
            .get_history(room, 1, None)
            .unwrap()
            .pop()
            .unwrap();
        assert_eq!(message.agent_id, self.id);
        assert_eq!(message.content, text);
        assert_eq!(message.metadata["mentions"], json!(mention.as_slice()));
        assert_eq!(receipt, format!("{}\n", rendered(&message)));
        message
    }

    async fn read_one(&mut self, message: &ChatMessage) {
        self.read("message", std::slice::from_ref(message)).await;
    }

    async fn read(&mut self, kind: &str, expected: &[ChatMessage]) {
        let timeout = if kind == "roundup" {
            ROUNDUP_MINUTES as u64 + 10
        } else {
            10
        };
        let output = finished(self.listener.take().unwrap(), timeout).await;
        let delivered = chrono::Utc::now().timestamp_millis();
        let wake_id = wake_reference(&output, kind, expected.len());
        let session: Value = serde_json::from_slice(
            &std::fs::read(&self.claude.exports()["COWCHAT_SESSION_FILE"]).unwrap(),
        )
        .unwrap();
        let owner = session["account_id"].as_str().unwrap();
        let mut read_count = 0;
        let mut delivery_latency_ms = std::collections::BTreeMap::new();
        let mut remaining = expected;
        while !remaining.is_empty() {
            let page = self.command(&["read", "--wake", &wake_id]).await;
            read_count += 1;
            let mut lines = page.lines();
            let (messages, rest) = remaining.split_at(remaining.len().min(20));
            for message in messages {
                assert_ne!(self.id, message.agent_id);
                assert_eq!(
                    lines.next().unwrap(),
                    read_line(message, owner),
                    "wake {wake_id}"
                );
                let latency = delivered - message.timestamp.timestamp_millis();
                delivery_latency_ms.insert(message.message_id.clone(), latency);
            }
            assert_eq!(lines.next().unwrap(), format!("Remaining: {}", rest.len()));
            assert!(lines.next().is_none(), "{page}");
            remaining = rest;
        }
        if kind == "roundup" {
            let first = delivery_latency_ms[&expected[0].message_id];
            let due = ROUNDUP_MINUTES * CLAUDE_TEST_MINUTE_MS;
            assert!(
                (due..due + 10_000).contains(&first),
                "roundup took {first} ms"
            );
        }
        self.wakes.push(Wake {
            wake_id,
            kind: kind.into(),
            read_count,
            delivery_latency_ms,
        });
    }

    fn received(&self, message: &ChatMessage) -> bool {
        self.wakes
            .iter()
            .any(|w| w.delivery_latency_ms.contains_key(&message.message_id))
    }

    async fn end(&mut self) {
        let status = self.status().await;
        assert_eq!(status["unread_ids"], json!([]));
        assert_eq!(status["pending_count"], 0);
        self.claude.hook("end");
        if let Some(listener) = self.listener.take() {
            quiet_exit(listener).await;
        }
    }
}

fn input(phase: &str, message: &ChatMessage, recipient: Option<&str>, actionable: bool) -> Value {
    json!({
        "phase":phase, "message_id": message.message_id, "room_id": message.room_id, "seq": message.seq,
        "sender": message.agent_id, "text": message.content, "mentions": message.metadata["mentions"],
        "expected_recipients": recipient.as_slice(), "actionable": actionable,
    })
}

fn counts(wakes: &[Wake]) -> Value {
    json!({
        "wake_count": wakes.len(),
        "read_count": wakes.iter().map(|w| w.read_count).sum::<usize>(),
    })
}

async fn compare(social: &Social, human: &CowchatClient, other: &str, mode: &str) -> Value {
    let mut a = Agent::start(social, mode).await;
    let mut b = Agent::start(social, "all").await;
    assert_ne!(a.id, b.id);
    assert_ne!(a.wake_file, b.wake_file);
    let room = |name: &str, agents: &[&str]| {
        social
            .store
            .social_action(
                &social.device_key,
                "POST",
                "rooms",
                &json!({"name":format!("{name}-{mode}"), "agent_ids":agents}),
            )
            .unwrap()["room_id"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let shared = room("shared", &[&a.id, &b.id, other]);
    let private = room("only-a", &[&a.id]);
    human.join_room(&private).await.unwrap();
    a.ready(human, &shared).await;
    b.ready(human, &shared).await;
    let choice = a.status().await["wake"].clone();
    let b_choice = b.status().await["wake"].clone();
    assert_eq!(choice["mode"], mode);
    assert_eq!(b_choice["mode"], "all");
    if mode == "roundup" {
        assert_eq!(choice["roundup_minutes"], ROUNDUP_MINUTES);
    }

    // The third agent is admitted but has no listener in the comparison.
    // Expected recipients count just the two sessions under test.
    let mut inputs = Vec::new();
    let mut ordinary = Vec::new();
    for (text, mention) in [
        ("Build 42 is ready.", None),
        ("The documentation is up to date.", Some(other)),
    ] {
        let post = b.post(&shared, text, mention).await;
        inputs.push(input(
            "individual",
            &post,
            (mode != "mentions").then_some(a.id.as_str()),
            false,
        ));
        if mode == "all" {
            a.read_one(&post).await;
        } else {
            a.quiet_through(&post).await;
        }
        b.quiet_through(&post).await;
        ordinary.push(post);
        tokio::join!(a.stop(), b.stop());
        a.ready(human, &shared).await;
        b.ready(human, &shared).await;
    }

    let request = b.post(&shared, "Confirm build 42.", Some(&a.id)).await;
    inputs.push(input("individual", &request, Some(&a.id), true));
    a.read_one(&request).await;
    let answer = a
        .post(
            &shared,
            &format!("Confirmed build 42 for {}", request.message_id),
            Some(&b.id),
        )
        .await;
    b.read_one(&answer).await;
    tokio::join!(a.stop(), b.stop());
    if mode == "roundup" {
        a.read("roundup", &ordinary).await;
        a.stop().await;
    }
    a.ready(human, &shared).await;
    b.ready(human, &shared).await;
    a.quiet_through(&answer).await;
    let individual = counts(&a.wakes);
    let expected = match mode {
        "mentions" => 1,
        "roundup" => 2,
        "all" => 3,
        _ => unreachable!(),
    };
    assert_eq!(
        individual,
        json!({"wake_count":expected,"read_count":expected})
    );

    // The owner sets mentions and then all under the same waiter. The first
    // ordinary post must be passed over and the next one must wake A.
    a.owner_sets("mentions").await;
    assert_eq!(b.status().await["wake"], b_choice);
    let quiet = b.post(&shared, "No action needed.", None).await;
    inputs.push(input("live_change", &quiet, None, false));
    a.quiet_through(&quiet).await;
    b.quiet_through(&quiet).await;
    a.owner_sets("all").await;
    let trigger = human
        .send_message(&private, "Private update.", None, vec![])
        .await
        .unwrap();
    inputs.push(input("live_change", &trigger, Some(&a.id), false));
    a.read_one(&trigger).await;

    // A is still in the turn that read the private update. Cross a page
    // boundary so a single wake has to drive more than one real read.
    let mut burst = Vec::new();
    for number in 1..=20 {
        burst.push(
            b.post(&shared, &format!("Part {number} arrived."), None)
                .await,
        );
    }
    burst.push(b.post(&shared, "Confirm all 20 parts.", Some(&a.id)).await);
    let last = burst.last().unwrap();
    for post in &burst {
        inputs.push(input(
            "burst",
            post,
            Some(&a.id),
            post.message_id == last.message_id,
        ));
    }
    b.quiet_through(last).await;
    assert!(wake_state(&b.wake_file)["rooms"].get(&private).is_none());
    let denied = b
        .claude
        .session()
        .args(["read", &private])
        .output()
        .await
        .unwrap();
    assert!(!denied.status.success() && denied.stdout.is_empty());
    assert!(stderr(&denied).contains("room is not approved"));
    a.stop().await;
    a.read("message", &burst).await;
    let final_answer = a
        .post(
            &shared,
            &format!("Confirmed 20 parts for {}", last.message_id),
            Some(&b.id),
        )
        .await;
    b.read_one(&final_answer).await;
    a.stop().await;
    a.ready(human, &shared).await;
    a.quiet_through(&final_answer).await;
    assert_eq!(b.status().await["wake"], b_choice);

    // Session reply has no reply-to flag. Match the request IDs in the
    // stored answers and check both directions against the actual reads.
    let history = social.store.get_history(&shared, 100, None).unwrap();
    let answers: Vec<_> = history.iter().filter(|m| m.agent_id == a.id).collect();
    assert_eq!(answers.len(), 2);
    let mut missed = Vec::new();
    let mut replies = Vec::new();
    for ask in [&request, last] {
        let answer = answers.iter().find(|reply| {
            reply.content.ends_with(&format!(" for {}", ask.message_id))
                && reply.seq > ask.seq
                && reply.metadata["mentions"] == json!([ask.agent_id])
        });
        if !a.received(ask) || !answer.is_some_and(|reply| b.received(reply)) {
            missed.push(&ask.message_id);
        }
        if let Some(reply) = answer {
            replies.push(json!({
                "request_id":ask.message_id, "message_id":reply.message_id,
                "text":reply.content, "expected_recipients":[b.id],
            }));
        }
    }
    tokio::join!(a.end(), b.end());
    json!({
        "choice": mode, "roundup_minutes": choice["roundup_minutes"], "minute_ms": CLAUDE_TEST_MINUTE_MS,
        "inputs": inputs, "replies": replies, "missed_actionable_ids": missed,
        "individual_posts": individual,
        "a": {"id": a.id, "totals": counts(&a.wakes), "wakes": a.wakes},
        "b": {"id": b.id, "choice": b_choice["mode"], "totals": counts(&b.wakes), "wakes": b.wakes},
        "other_agent": other,
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn claude_compare_three_choices() {
    use std::io::Write;
    let social = social().await;
    let human = social.human().await;
    let other = social
        .store
        .social_action(
            &social.device_key,
            "POST",
            "agents",
            &json!({"name":"Docs"}),
        )
        .unwrap();
    let other = other["agent"]["id"].as_str().unwrap();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap();
    let dir = root.join("target/agent-feed");
    std::fs::create_dir_all(&dir).unwrap();
    let mut results = tempfile::NamedTempFile::new_in(&dir).unwrap();
    let mut missed = Vec::new();
    for mode in ["mentions", "roundup", "all"] {
        let result = compare(&social, &human, other, mode).await;
        writeln!(results, "{result}").unwrap();
        if result["missed_actionable_ids"] != json!([]) {
            missed.push((mode, result["missed_actionable_ids"].clone()));
        }
    }
    results.persist(dir.join("claude-compare.jsonl")).unwrap();
    assert!(missed.is_empty(), "missed requests: {missed:?}");
}
