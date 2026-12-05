use dashmap::DashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// Max API keys a single client IP may mint per [`SIGNUP_WINDOW`]. Open signup
/// stays self-serve, but a client can't spam unlimited keys to dodge per-key limits.
const SIGNUP_MAX_PER_WINDOW: u32 = 10;
const SIGNUP_WINDOW: Duration = Duration::from_secs(3600);
const SESSION_MAX_PER_WINDOW: u32 = 120;
const SESSION_WINDOW: Duration = Duration::from_secs(60);

/// Max blob uploads a single API key may perform per [`UPLOAD_WINDOW`].
pub(crate) const UPLOAD_MAX_PER_WINDOW: u32 = 60;
const UPLOAD_WINDOW: Duration = Duration::from_secs(3600);

/// Per-bucket event counter within a sliding reset window.
struct CountWindow {
    count: u32,
    window_start: Instant,
}

/// Per-key usage tracking.
pub struct KeyUsage {
    pub agent_count: AtomicU64,
    pub msg_count: AtomicU64,
    pub msg_window_start: std::sync::Mutex<Instant>,
}

impl KeyUsage {
    fn new() -> Self {
        Self {
            agent_count: AtomicU64::new(0),
            msg_count: AtomicU64::new(0),
            msg_window_start: std::sync::Mutex::new(Instant::now()),
        }
    }
}

/// Rate limits for a tier.
#[derive(Debug, Clone)]
pub struct TierLimits {
    pub max_agents: u64,
    pub max_messages_per_minute: u64,
    pub max_rooms: u64,
    /// Max bytes of message `content` as sent. Measured post-encryption, so the
    /// cap is set generously: `cow1:` ciphertext is base64 (~33% larger than the
    /// plaintext). This is a DoS guard against giant payloads, not a UX limit.
    pub max_message_bytes: usize,
    /// Days of message history retained before the background purge deletes it.
    /// `None` = retained indefinitely (enterprise). Doubles as the disk guard on
    /// the lowest tier and as an upsell lever on higher ones.
    pub history_retention_days: Option<u32>,
}

impl TierLimits {
    pub fn free() -> Self {
        Self {
            max_agents: 20,
            max_messages_per_minute: 200,
            max_rooms: 50,
            max_message_bytes: 64 * 1024,
            history_retention_days: Some(14),
        }
    }

    pub fn pro() -> Self {
        Self {
            max_agents: 200,
            max_messages_per_minute: 2000,
            max_rooms: 500,
            max_message_bytes: 256 * 1024,
            history_retention_days: Some(90),
        }
    }

    pub fn for_tier(tier: &str) -> Self {
        match tier {
            "pro" => Self::pro(),
            _ => Self::free(),
        }
    }
}

/// Tracks per-key usage for rate limiting.
pub struct RateLimiter {
    usage: DashMap<String, KeyUsage>,
    /// Per-IP API-key creation throttle (gates open signup against key-spam).
    signups: DashMap<String, CountWindow>,
    /// Per-IP member challenge throttle.
    sessions: DashMap<String, CountWindow>,
    /// Per-key blob-upload throttle.
    uploads: DashMap<String, CountWindow>,
    max_rooms: Option<u64>,
}

const SESSION_BUCKET_CAP: usize = 4_096;

fn try_register_window(
    windows: &DashMap<String, CountWindow>,
    bucket: &str,
    max: u32,
    window: Duration,
) -> bool {
    let mut w = windows
        .entry(bucket.to_string())
        .or_insert_with(|| CountWindow {
            count: 0,
            window_start: Instant::now(),
        });
    if w.window_start.elapsed() > window {
        w.count = 0;
        w.window_start = Instant::now();
    }
    if w.count >= max {
        return false;
    }
    w.count += 1;
    true
}

impl RateLimiter {
    pub fn new(max_rooms: Option<u64>) -> Self {
        Self {
            usage: DashMap::new(),
            signups: DashMap::new(),
            sessions: DashMap::new(),
            uploads: DashMap::new(),
            max_rooms,
        }
    }

    pub fn limits_for_tier(&self, tier: &str) -> TierLimits {
        let mut limits = TierLimits::for_tier(tier);
        if let Some(max_rooms) = self.max_rooms {
            limits.max_rooms = max_rooms;
        }
        limits
    }

    /// Record a key-creation attempt from `ip` and return whether it's allowed.
    /// Counts against a per-IP window; denies once the window cap is hit.
    pub fn try_register_signup(&self, ip: &str) -> bool {
        try_register_window(&self.signups, ip, SIGNUP_MAX_PER_WINDOW, SIGNUP_WINDOW)
    }

    pub fn try_register_session(&self, ip: &str) -> bool {
        if self.sessions.len() >= SESSION_BUCKET_CAP {
            self.sessions
                .retain(|_, window| window.window_start.elapsed() <= SESSION_WINDOW);
            if !self.sessions.contains_key(ip) && self.sessions.len() >= SESSION_BUCKET_CAP {
                return false;
            }
        }
        try_register_window(&self.sessions, ip, SESSION_MAX_PER_WINDOW, SESSION_WINDOW)
    }

    /// Record a blob or inline-chart upload for `api_key` and return whether it's allowed.
    pub fn try_register_upload(&self, api_key: &str) -> bool {
        try_register_window(&self.uploads, api_key, UPLOAD_MAX_PER_WINDOW, UPLOAD_WINDOW)
    }

    fn get_or_create(&self, api_key: &str) -> dashmap::mapref::one::Ref<'_, String, KeyUsage> {
        // One atomic entry: a check then an insert let a second first caller
        // replace the usage the first had already counted.
        if let Some(usage) = self.usage.get(api_key) {
            return usage;
        }
        self.usage
            .entry(api_key.to_string())
            .or_insert_with(KeyUsage::new)
            .downgrade()
    }

    pub fn check_agent_limit(&self, api_key: &str, limits: &TierLimits) -> bool {
        let usage = self.get_or_create(api_key);
        usage.agent_count.load(Ordering::Relaxed) < limits.max_agents
    }

    pub fn check_message_rate(&self, api_key: &str, limits: &TierLimits) -> bool {
        let usage = self.get_or_create(api_key);
        let mut window = usage.msg_window_start.lock().unwrap();

        // Reset window if older than 1 minute
        if window.elapsed() > Duration::from_secs(60) {
            *window = Instant::now();
            usage.msg_count.store(0, Ordering::Relaxed);
        }

        usage.msg_count.load(Ordering::Relaxed) < limits.max_messages_per_minute
    }

    pub fn increment_message(&self, api_key: &str) {
        let usage = self.get_or_create(api_key);
        usage.msg_count.fetch_add(1, Ordering::Relaxed);
    }

    pub fn add_agent(&self, api_key: &str) {
        let usage = self.get_or_create(api_key);
        usage.agent_count.fetch_add(1, Ordering::Relaxed);
    }

    pub fn remove_agent(&self, api_key: &str) {
        if let Some(usage) = self.usage.get(api_key) {
            // Saturate in one atomic step: a load then a subtract let two
            // removals at one wrap the count to u64::MAX.
            let _ = usage
                .agent_count
                .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                    count.checked_sub(1)
                });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signup_throttle_caps_per_ip() {
        let rl = RateLimiter::new(None);
        for _ in 0..SIGNUP_MAX_PER_WINDOW {
            assert!(rl.try_register_signup("1.2.3.4"));
        }
        // Over the cap for this IP.
        assert!(!rl.try_register_signup("1.2.3.4"));
        // A different IP has its own budget.
        assert!(rl.try_register_signup("5.6.7.8"));
    }

    #[test]
    fn concurrent_removals_never_wrap_the_connection_count() {
        let limiter = std::sync::Arc::new(RateLimiter::new(None));
        let limits = TierLimits::free();
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let limiter = limiter.clone();
                let limits = limits.clone();
                std::thread::spawn(move || {
                    let mut wrapped = false;
                    for _ in 0..20_000 {
                        limiter.add_agent("key");
                        limiter.remove_agent("key");
                        // A second cleanup of the same connection, as racing
                        // disconnect paths do.
                        limiter.remove_agent("key");
                        // At most eight connections are ever open, under the
                        // limit of 20, unless the count wrapped below zero.
                        wrapped |= !limiter.check_agent_limit("key", &limits);
                    }
                    wrapped
                })
            })
            .collect();
        let wrapped = threads.into_iter().any(|thread| thread.join().unwrap());
        assert!(!wrapped, "the connection count wrapped below zero");
    }

    #[test]
    fn simultaneous_first_connections_of_a_key_are_all_counted() {
        let limits = TierLimits {
            max_agents: 4,
            ..TierLimits::free()
        };
        for round in 0..300 {
            let limiter = std::sync::Arc::new(RateLimiter::new(None));
            let start = std::sync::Arc::new(std::sync::Barrier::new(4));
            let key = format!("key-{round}");
            let threads: Vec<_> = (0..4)
                .map(|_| {
                    let (limiter, start, key) = (limiter.clone(), start.clone(), key.clone());
                    std::thread::spawn(move || {
                        start.wait();
                        limiter.add_agent(&key);
                    })
                })
                .collect();
            for thread in threads {
                thread.join().unwrap();
            }
            assert!(
                !limiter.check_agent_limit(&key, &limits),
                "round {round}: a first connection was not counted"
            );
        }
    }

    #[test]
    fn upload_throttle_caps_per_key() {
        let rl = RateLimiter::new(None);
        for _ in 0..UPLOAD_MAX_PER_WINDOW {
            assert!(rl.try_register_upload("key-a"));
        }
        // Over the cap for this key.
        assert!(!rl.try_register_upload("key-a"));
        // A different key has its own budget.
        assert!(rl.try_register_upload("key-b"));
    }
}
