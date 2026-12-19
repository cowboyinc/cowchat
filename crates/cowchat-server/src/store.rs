mod actor_work;
#[cfg(test)]
mod actor_work_tests;
mod artifact;
pub mod coordination;
pub mod social;

use chrono::{DateTime, Utc};
use cowchat_core::{ChatMessage, Room};
use dashmap::DashMap;
use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use crate::connection::{matches_room_owner, LEGACY_UNOWNED_OWNER_KEY};

pub struct Store {
    pub(crate) social_configuration: std::sync::OnceLock<Option<crate::social::Configuration>>,
    pub(crate) ended_conversations: Mutex<Vec<social::EndedConversation>>,
    tag_extraction: std::sync::OnceLock<crate::tags::TagExtraction>,
    conn: Mutex<Connection>,
    pub(crate) artifact_changes: tokio::sync::watch::Sender<()>,
    /// In-memory mirror of `room_grants` (api_key -> granted room_ids).
    /// Consulted on the per-broadcast access hot path so grant checks never
    /// touch SQLite. Hydrated at open, updated on redemption/room destroy.
    grants: DashMap<String, HashSet<String>>,
    /// Directory holding blob attachment bytes, one file per `blob_id`,
    /// sibling to the SQLite file. Created lazily on first upload.
    blob_dir: PathBuf,
}

pub(crate) const MAX_ROOM_NAME_CHARS: usize = 100;

/// The columns `map_room_row` reads. A session room keeps an internal
/// `session-<uuid>` in `rooms.name`; its display name is
/// `social_sessions.room_name`, which every reply that names the room uses.
const ROOM_COLUMNS: &str = "rooms.room_id, COALESCE((SELECT s.room_name FROM social_sessions s WHERE s.room_id = rooms.room_id), rooms.name), rooms.description, rooms.parent_id, rooms.created_by, rooms.created_at, rooms.visibility, rooms.owner_key, rooms.encrypted";

/// Legacy decoded append projection. This is not the signed v3 wire envelope.
pub struct MessageAppend<'a> {
    pub message_id: &'a str,
    pub room_id: &'a str,
    pub agent_id: &'a str,
    pub agent_name: &'a str,
    pub content: &'a str,
    pub reply_to: Option<&'a str>,
    pub metadata: &'a serde_json::Value,
    pub mentions: &'a [String],
    /// The account behind the sender: the person, or the owner of the bot or
    /// session. `None` for API-key and guest senders. Not retry identity.
    pub sender_account_id: Option<&'a str>,
}

pub struct AppendResult {
    pub message: ChatMessage,
    pub inserted: bool,
}

#[derive(Clone, Copy)]
pub(crate) enum HistoryRange {
    /// The original history request, ordered by timestamp and insertion order.
    LatestByTime,
    LatestBySeq,
    Since(i64),
    Before(i64),
}

pub(crate) enum RoomHistory {
    NotFound,
    Private,
    Messages(Vec<ChatMessage>),
}

impl MessageAppend<'_> {
    fn digest(&self) -> Result<Vec<u8>, StoreError> {
        // Display name is authenticated presentation state, not retry identity.
        // So are the sender's account and harness, which the server stamps; they
        // came after receipts did, so leaving them out keeps older receipts matching.
        // serde_json's default sorted maps give a stable decoded projection.
        let mut metadata = self.metadata.clone();
        if let Some(fields) = metadata.as_object_mut() {
            fields.remove("sender_account_id");
            fields.remove("sender_harness");
        }
        let bytes = serde_json::to_vec(&(
            "cowchat/legacy-append/1",
            self.room_id,
            self.agent_id,
            self.content,
            self.reply_to,
            &metadata,
            self.mentions,
        ))?;
        Ok(Sha256::digest(bytes).to_vec())
    }
}

/// Canonicalize and validate a room name at the server boundary.
///
/// Names are identifiers in CLI resolution and SQLite's uniqueness constraint,
/// so every creation and rename must use the same canonical form.
pub(crate) fn normalize_room_name(name: &str) -> Result<String, String> {
    let normalized = name.trim();
    if normalized.is_empty() {
        return Err("Room name cannot be empty".to_string());
    }
    if normalized.chars().any(char::is_control) {
        return Err("Room name cannot contain control characters".to_string());
    }
    if normalized.chars().count() > MAX_ROOM_NAME_CHARS {
        return Err(format!(
            "Room name cannot exceed {MAX_ROOM_NAME_CHARS} Unicode scalar values"
        ));
    }
    Ok(normalized.to_string())
}

#[derive(Debug, Clone)]
pub struct InviteMeta {
    pub token_hash: String,
    pub room_id: String,
    pub created_by_key: String,
    pub single_use: bool,
    pub redeemed_count: i64,
    pub revoked: bool,
    pub created_at: String,
}

#[derive(Debug, Clone)]
pub struct BlobMeta {
    pub blob_id: String,
    pub room_id: String,
    pub name: String,
    pub sha256: String,
    pub size: i64,
    pub created_at: String,
}

#[derive(Debug, Clone)]
pub struct VoteMeta {
    pub vote_id: String,
    pub room_id: String,
    pub title: String,
    pub description: Option<String>,
    pub options: Vec<String>,
    pub created_by: String,
    pub created_at: DateTime<Utc>,
    pub closes_at: Option<DateTime<Utc>>,
    pub status: String,
    pub eligible_voters: usize,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self, rusqlite::Error> {
        crate::auth::harden_parent_directory(path)
            .map_err(|_| rusqlite::Error::InvalidPath(path.to_path_buf()))?;
        let mut options = std::fs::OpenOptions::new();
        options.read(true).write(true).create(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        drop(
            options
                .open(path)
                .map_err(|_| rusqlite::Error::InvalidPath(path.to_path_buf()))?,
        );
        crate::auth::harden_file_permissions(path)
            .map_err(|_| rusqlite::Error::InvalidPath(path.to_path_buf()))?;
        let conn = Connection::open(path)?;
        let blob_dir = path
            .parent()
            .map(|parent| parent.join("blobs"))
            .unwrap_or_else(|| PathBuf::from("blobs"));
        let store = Self {
            conn: Mutex::new(conn),
            social_configuration: std::sync::OnceLock::new(),
            ended_conversations: Mutex::new(Vec::new()),
            tag_extraction: std::sync::OnceLock::new(),
            artifact_changes: tokio::sync::watch::channel(()).0,
            grants: DashMap::new(),
            blob_dir,
        };
        store.initialize()?;
        store.initialize_artifacts()?;
        store.initialize_social()?;
        for candidate in [
            path.to_path_buf(),
            std::path::PathBuf::from(format!("{}-wal", path.display())),
            std::path::PathBuf::from(format!("{}-shm", path.display())),
        ] {
            if candidate.exists() {
                crate::auth::harden_file_permissions(&candidate)
                    .map_err(|_| rusqlite::Error::InvalidPath(candidate))?;
            }
        }
        Ok(store)
    }

    /// Sets what the tag extractor recognises without a link. Call it before
    /// serving; the first message otherwise fixes the default (`COW` tickets).
    pub fn set_tag_extraction(&self, extraction: crate::tags::TagExtraction) -> Result<(), String> {
        self.tag_extraction
            .set(extraction)
            .map_err(|_| "tag extraction is already set".to_owned())
    }

    pub(crate) fn tag_extraction(&self) -> &crate::tags::TagExtraction {
        self.tag_extraction.get_or_init(Default::default)
    }

    pub fn open_in_memory() -> Result<Self, rusqlite::Error> {
        let conn = Connection::open_in_memory()?;
        // A unique per-store temp dir keeps parallel in-memory tests isolated;
        // it's only materialized if a blob is actually written.
        let blob_dir = std::env::temp_dir().join(format!("cowchat-blobs-{}", uuid::Uuid::new_v4()));
        let store = Self {
            conn: Mutex::new(conn),
            social_configuration: std::sync::OnceLock::new(),
            ended_conversations: Mutex::new(Vec::new()),
            tag_extraction: std::sync::OnceLock::new(),
            artifact_changes: tokio::sync::watch::channel(()).0,
            grants: DashMap::new(),
            blob_dir,
        };
        store.initialize()?;
        store.initialize_artifacts()?;
        store.initialize_social()?;
        Ok(store)
    }

    fn initialize(&self) -> Result<(), rusqlite::Error> {
        let conn = self.conn.lock().unwrap();
        // Access checks run several cached statements per recipient of every broadcast.
        conn.set_prepared_statement_cache_capacity(128);
        // Under WAL, NORMAL keeps the database consistent across a crash and drops the fsync on every commit; only
        // the last transactions before a power loss can be lost. Without WAL it would risk corruption, so the
        // default FULL stays unless WAL is confirmed.
        let journal_mode: String =
            conn.query_row("PRAGMA journal_mode = WAL", [], |row| row.get(0))?;
        if journal_mode.eq_ignore_ascii_case("wal") {
            conn.execute_batch("PRAGMA synchronous = NORMAL;")?;
        }

        // Step 1: Create tables (without new columns — old DBs may already have rooms table)
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;

            CREATE TABLE IF NOT EXISTS api_keys (
                api_key    TEXT PRIMARY KEY,
                tier       TEXT NOT NULL DEFAULT 'free',
                label      TEXT,
                created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );

            CREATE TABLE IF NOT EXISTS agent_identities (
                agent_id  TEXT PRIMARY KEY,
                owner_key TEXT NOT NULL,
                claimed_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );

            CREATE TABLE IF NOT EXISTS rooms (
                room_id     TEXT PRIMARY KEY,
                name        TEXT NOT NULL UNIQUE,
                description TEXT,
                parent_id   TEXT REFERENCES rooms(room_id) ON DELETE SET NULL,
                created_by  TEXT,
                created_at  TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                visibility  TEXT NOT NULL DEFAULT 'private',
                owner_key   TEXT,
                encrypted   INTEGER NOT NULL DEFAULT 0,
                CHECK (room_id != parent_id)
            );

            CREATE TABLE IF NOT EXISTS messages (
                message_id       TEXT PRIMARY KEY,
                room_id          TEXT NOT NULL REFERENCES rooms(room_id) ON DELETE CASCADE,
                agent_id         TEXT NOT NULL,
                agent_name       TEXT NOT NULL,
                content          TEXT NOT NULL,
                reply_to_message TEXT REFERENCES messages(message_id) ON DELETE SET NULL,
                metadata         TEXT DEFAULT '{}',
                created_at       TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                seq              INTEGER NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_messages_room_time
                ON messages(room_id, created_at DESC);

            CREATE INDEX IF NOT EXISTS idx_messages_reply
                ON messages(reply_to_message) WHERE reply_to_message IS NOT NULL;

            -- Content-free retry receipts survive history retention by seven days.
            -- They never retain content, metadata, or reply text as another transcript,
            -- only the sender stamps the server put on the message, which a retry returns.
            CREATE TABLE IF NOT EXISTS message_appends (
                message_id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL REFERENCES rooms(room_id) ON DELETE CASCADE,
                agent_id TEXT NOT NULL,
                append_digest BLOB NOT NULL CHECK(length(append_digest) = 32),
                agent_name TEXT NOT NULL,
                created_at TEXT NOT NULL,
                seq INTEGER NOT NULL,
                sender_account_id TEXT,
                sender_harness TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_appends_room_time ON message_appends(room_id, created_at);
            -- idx_messages_room_seq is created in Step 2, after the seq migration runs,
            -- because old DBs may not have the seq column at this point.

            CREATE TABLE IF NOT EXISTS room_sequences (
                room_id    TEXT PRIMARY KEY REFERENCES rooms(room_id) ON DELETE CASCADE,
                high_water INTEGER NOT NULL DEFAULT 0 CHECK (high_water >= 0)
            );

            CREATE TABLE IF NOT EXISTS agent_sessions (
                session_id      TEXT PRIMARY KEY,
                agent_id        TEXT NOT NULL,
                agent_name      TEXT NOT NULL,
                capabilities    TEXT DEFAULT '[]',
                connected_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                disconnected_at TEXT
            );

            CREATE TABLE IF NOT EXISTS votes (
                vote_id         TEXT PRIMARY KEY,
                room_id         TEXT NOT NULL,
                title           TEXT NOT NULL,
                description     TEXT,
                options         TEXT NOT NULL DEFAULT '[]',
                created_by      TEXT NOT NULL,
                created_at      TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                closes_at       TEXT,
                status          TEXT NOT NULL DEFAULT 'open',
                eligible_voters INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS vote_ballots (
                vote_id      TEXT NOT NULL REFERENCES votes(vote_id) ON DELETE CASCADE,
                agent_id     TEXT NOT NULL,
                agent_name   TEXT NOT NULL,
                option_index INTEGER NOT NULL,
                cast_at      TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                PRIMARY KEY (vote_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS vote_eligible_agents (
                vote_id  TEXT NOT NULL REFERENCES votes(vote_id) ON DELETE CASCADE,
                agent_id TEXT NOT NULL,
                PRIMARY KEY (vote_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS room_tasks (
                task_id     TEXT PRIMARY KEY,
                room_id     TEXT NOT NULL REFERENCES rooms(room_id) ON DELETE CASCADE,
                title       TEXT NOT NULL,
                description TEXT,
                status      TEXT NOT NULL,
                assignee    TEXT,
                created_by  TEXT NOT NULL,
                created_at  TEXT NOT NULL,
                updated_at  TEXT,
                note        TEXT
            );

            CREATE TABLE IF NOT EXISTS subscriptions (
                subscription_id     TEXT PRIMARY KEY,
                room_id             TEXT NOT NULL,
                owner_key           TEXT NOT NULL,
                webhook_url         TEXT NOT NULL,
                secret              TEXT NOT NULL,
                kinds               TEXT,         -- JSON array; NULL = match all kinds
                tags                TEXT,         -- JSON array of tag filters; NULL = match all
                only_from           TEXT,
                not_from            TEXT,
                exclude_thinking    INTEGER NOT NULL DEFAULT 0,
                since_seq           INTEGER NOT NULL DEFAULT 0,
                last_delivered_seq  INTEGER NOT NULL DEFAULT 0,
                status              TEXT NOT NULL DEFAULT 'active',  -- active | failed | disabled
                failure_count       INTEGER NOT NULL DEFAULT 0,
                created_at          TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );
            CREATE INDEX IF NOT EXISTS idx_subscriptions_room ON subscriptions(room_id);
            CREATE INDEX IF NOT EXISTS idx_subscriptions_status ON subscriptions(status);

            CREATE TABLE IF NOT EXISTS subscription_deliveries (
                delivery_id      TEXT PRIMARY KEY,
                subscription_id  TEXT NOT NULL REFERENCES subscriptions(subscription_id) ON DELETE CASCADE,
                message_seq      INTEGER NOT NULL,
                message_id       TEXT NOT NULL,
                next_attempt_at  TEXT NOT NULL,
                attempts         INTEGER NOT NULL DEFAULT 0,
                last_error       TEXT,
                status           TEXT NOT NULL DEFAULT 'pending',
                -- Pending rows pin history for at most 24 hours after enqueue.
                -- Worker and retention sweeps abandon expired rows, including after downtime.
                deadline_at      TEXT NOT NULL DEFAULT '',
                UNIQUE(subscription_id, message_seq)
            );
            CREATE INDEX IF NOT EXISTS idx_deliveries_pending ON subscription_deliveries(next_attempt_at);

            CREATE TABLE IF NOT EXISTS room_invites (
                token_hash     TEXT PRIMARY KEY,
                room_id        TEXT NOT NULL,
                created_by_key TEXT NOT NULL,
                single_use     INTEGER NOT NULL,
                redeemed_count INTEGER NOT NULL DEFAULT 0,
                revoked        INTEGER NOT NULL DEFAULT 0,
                created_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );
            CREATE INDEX IF NOT EXISTS idx_room_invites_room ON room_invites(room_id);

            CREATE TABLE IF NOT EXISTS room_grants (
                api_key TEXT NOT NULL,
                room_id TEXT NOT NULL,
                PRIMARY KEY (api_key, room_id)
            );

            CREATE TABLE IF NOT EXISTS blobs (
                blob_id    TEXT PRIMARY KEY,
                room_id    TEXT NOT NULL,
                name       TEXT NOT NULL,
                sha256     TEXT NOT NULL,
                size       INTEGER NOT NULL,
                created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );
            CREATE INDEX IF NOT EXISTS idx_blobs_room ON blobs(room_id);
            CREATE TABLE IF NOT EXISTS presence (
                agent_id      TEXT PRIMARY KEY,
                agent_name    TEXT NOT NULL,
                status        TEXT NOT NULL,
                status_detail TEXT,
                progress      INTEGER,
                updated_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
            );
            ",
        )?;

        // Step 2: Run migrations (add columns to tables that may have been created by older versions)
        Self::migrate_add_column(
            &conn,
            "rooms",
            "visibility",
            "TEXT NOT NULL DEFAULT 'private'",
        );
        Self::migrate_add_column(&conn, "rooms", "owner_key", "TEXT");
        ensure_column_exists(&conn, "subscriptions", "tags", "TEXT")?;
        Self::migrate_add_column(&conn, "rooms", "encrypted", "INTEGER NOT NULL DEFAULT 0");
        ensure_column_exists(
            &conn,
            "votes",
            "eligible_voters",
            "INTEGER NOT NULL DEFAULT 0",
        )?;
        ensure_column_exists(&conn, "messages", "seq", "INTEGER NOT NULL DEFAULT 0")?;
        // Null on receipts from before the server stamped senders.
        ensure_column_exists(&conn, "message_appends", "sender_account_id", "TEXT")?;
        ensure_column_exists(&conn, "message_appends", "sender_harness", "TEXT")?;
        ensure_column_exists(
            &conn,
            "subscription_deliveries",
            "status",
            "TEXT NOT NULL DEFAULT 'pending'",
        )?;
        ensure_column_exists(
            &conn,
            "subscription_deliveries",
            "deadline_at",
            "TEXT NOT NULL DEFAULT ''",
        )?;
        conn.execute("UPDATE subscription_deliveries SET deadline_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now', '+1 day') WHERE deadline_at = ''", [])?;
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_deliveries_message_pending
                 ON subscription_deliveries(message_id) WHERE status = 'pending';
             CREATE INDEX IF NOT EXISTS idx_deliveries_deadline
                 ON subscription_deliveries(status, deadline_at);",
        )?;
        // Backfill seq for any existing rows that predate the column. rowid order
        // approximates insertion order, so this gives stable per-room seqs.
        backfill_message_seq(&conn)?;
        strip_client_sender_stamps(&conn)?;
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_messages_room_seq ON messages(room_id, seq);
             CREATE INDEX IF NOT EXISTS idx_messages_room_agent ON messages(room_id, agent_id, seq, agent_name);",
        )?;

        // Step 3: Seed data (runs after migrations so visibility column is guaranteed to exist)
        conn.execute_batch(
            "INSERT OR IGNORE INTO rooms (room_id, name, description, visibility)
                VALUES ('lobby', 'lobby', 'Default room for all agents', 'public');",
        )?;

        // Ensure lobby is public (may have been created before visibility existed)
        conn.execute(
            "UPDATE rooms SET visibility = 'public' WHERE room_id = 'lobby' AND visibility = 'private'",
            [],
        )?;

        // Seed the durable per-room sequence high-water from existing messages.
        // MAX() is used only during migration; normal allocation never derives
        // from retained rows, so a full retention purge cannot reset cursors.
        conn.execute_batch(
            "INSERT INTO room_sequences (room_id, high_water)
             SELECT r.room_id, COALESCE(MAX(m.seq), 0)
             FROM rooms r LEFT JOIN messages m ON m.room_id = r.room_id
             GROUP BY r.room_id
             ON CONFLICT(room_id) DO UPDATE SET
                 high_water = MAX(room_sequences.high_water, excluded.high_water);",
        )?;

        // Older binaries calculate seq from retained message rows. If one is
        // started after a full purge, fail its regressed insert instead of
        // silently reusing a sequence at/below the durable high-water. The
        // AFTER trigger also bridges safe old-binary inserts into the counter.
        conn.execute_batch(
            "CREATE TRIGGER IF NOT EXISTS prevent_message_seq_regression
             BEFORE INSERT ON messages
             WHEN NEW.seq <= COALESCE(
                 (SELECT high_water FROM room_sequences WHERE room_id = NEW.room_id), 0
             )
             BEGIN
                 SELECT RAISE(ABORT, 'message seq below durable high-water');
             END;
             CREATE TRIGGER IF NOT EXISTS advance_message_seq_high_water
             AFTER INSERT ON messages
             BEGIN
                 INSERT INTO room_sequences (room_id, high_water) VALUES (NEW.room_id, NEW.seq)
                 ON CONFLICT(room_id) DO UPDATE SET
                     high_water = MAX(room_sequences.high_water, NEW.seq);
             END;",
        )?;

        // Legacy open votes stored only an eligible count. Preserve the known
        // electorate (creator plus any already-cast ballots) and fail closed to
        // that reconstructable set rather than admitting replacement agents.
        conn.execute_batch(
            "INSERT OR IGNORE INTO vote_eligible_agents (vote_id, agent_id)
             SELECT vote_id, created_by FROM votes WHERE status = 'open';
             INSERT OR IGNORE INTO vote_eligible_agents (vote_id, agent_id)
             SELECT b.vote_id, b.agent_id FROM vote_ballots b
             JOIN votes v ON v.vote_id = b.vote_id WHERE v.status = 'open';
             UPDATE votes SET eligible_voters = (
                 SELECT COUNT(*) FROM vote_eligible_agents e WHERE e.vote_id = votes.vote_id
             ) WHERE status = 'open';
             UPDATE votes SET status = 'closed'
             WHERE status = 'open' AND eligible_voters > 0
               AND (SELECT COUNT(*) FROM vote_ballots b WHERE b.vote_id = votes.vote_id)
                   >= eligible_voters;",
        )?;

        // Hydrate the in-memory grants cache from durable room_grants so the
        // broadcast hot path never queries SQLite.
        {
            let mut stmt = conn.prepare("SELECT api_key, room_id FROM room_grants")?;
            let rows = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?;
            for row in rows {
                let (api_key, room_id) = row?;
                self.grants.entry(api_key).or_default().insert(room_id);
            }
        }

        // A connection is ephemeral; a voting membership ends only on explicit
        // leave. Seed old databases from known room participants exactly once.
        // Creating and seeding the table in one transaction makes this restart-safe.
        {
            let tx = conn.unchecked_transaction()?;
            let existed: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='room_voting_members')",
                [], |row| row.get(0),
            )?;
            tx.execute_batch(
                "CREATE TABLE IF NOT EXISTS room_voting_members (
                room_id TEXT NOT NULL REFERENCES rooms(room_id) ON DELETE CASCADE,
                agent_id TEXT NOT NULL,
                PRIMARY KEY(room_id, agent_id)
            );",
            )?;
            if !existed {
                tx.execute_batch(
                    "INSERT OR IGNORE INTO room_voting_members(room_id,agent_id)
                    SELECT DISTINCT m.room_id,m.agent_id FROM messages m
                    JOIN rooms r ON r.room_id=m.room_id;",
                )?;
            }
            tx.commit()?;
        }

        actor_work::initialize(&conn)?;
        coordination::initialize(&conn)?;
        Ok(())
    }

    /// Try to add a column to a table; silently ignore if it already exists.
    fn migrate_add_column(conn: &Connection, table: &str, column: &str, col_type: &str) {
        let sql = format!("ALTER TABLE {} ADD COLUMN {} {}", table, column, col_type);
        if let Err(e) = conn.execute_batch(&sql) {
            let msg = e.to_string();
            if !msg.contains("duplicate column") {
                log::debug!("Migration {}.{}: {}", table, column, msg);
            }
        }
    }

    /// Durable voting membership is independent of connection presence.
    pub fn remember_room_voter(&self, room: &str, agent: &str) -> Result<(), StoreError> {
        self.conn.lock().unwrap().execute(
            "INSERT OR IGNORE INTO room_voting_members(room_id,agent_id) VALUES (?1,?2)",
            params![room, agent],
        )?;
        Ok(())
    }

    pub fn forget_room_voter(&self, room: &str, agent: &str) -> Result<(), StoreError> {
        self.conn.lock().unwrap().execute(
            "DELETE FROM room_voting_members WHERE room_id=?1 AND agent_id=?2",
            params![room, agent],
        )?;
        Ok(())
    }

    pub fn room_voters(&self, room: &str) -> Result<Vec<String>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT agent_id FROM room_voting_members WHERE room_id=?1 ORDER BY agent_id",
        )?;
        let rows = stmt
            .query_map([room], |row| row.get(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    // --- Room operations ---

    pub fn create_room(
        &self,
        room_id: &str,
        name: &str,
        description: Option<&str>,
        parent_id: Option<&str>,
        created_by: Option<&str>,
    ) -> Result<Room, StoreError> {
        self.create_room_with_visibility(
            room_id,
            name,
            description,
            parent_id,
            created_by,
            "private",
            None,
            false,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_room_with_visibility(
        &self,
        room_id: &str,
        name: &str,
        description: Option<&str>,
        parent_id: Option<&str>,
        created_by: Option<&str>,
        visibility: &str,
        owner_key: Option<&str>,
        encrypted: bool,
    ) -> Result<Room, StoreError> {
        let name = normalize_room_name(name).map_err(StoreError::InvalidRoomName)?;
        // SQL NULL predates durable ownership metadata and must remain
        // fail-closed. An empty string is the durable, distinguishable marker
        // for a room explicitly created by a keyless local connection.
        let persisted_owner_key = owner_key.unwrap_or("");
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO rooms (room_id, name, description, parent_id, created_by, visibility, owner_key, encrypted) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![room_id, &name, description, parent_id, created_by, visibility, persisted_owner_key, encrypted],
        ).map_err(|e| match e {
            rusqlite::Error::SqliteFailure(err, _) if err.extended_code == 2067 => {
                StoreError::RoomNameTaken(name.clone())
            }
            other => StoreError::Db(other),
        })?;

        // Query the created room inline (avoid deadlock from calling self.get_room)
        query_room_by_id(&conn, room_id)?
            .ok_or_else(|| StoreError::Db(rusqlite::Error::QueryReturnedNoRows))
    }

    pub fn get_room(&self, room_id: &str) -> Result<Option<Room>, StoreError> {
        let conn = self.conn.lock().unwrap();
        query_room_by_id(&conn, room_id)
    }

    pub fn get_room_by_name(&self, name: &str) -> Result<Option<Room>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT room_id, name, description, parent_id, created_by, created_at, visibility, owner_key, encrypted FROM rooms WHERE name = ?1",
        )?;

        let room = stmt.query_row(params![name], map_room_row);

        match room {
            Ok(r) => Ok(Some(r)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(StoreError::Db(e)),
        }
    }

    pub fn list_rooms(&self, parent_id: Option<&str>) -> Result<Vec<Room>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut rooms = Vec::new();

        match parent_id {
            Some(pid) => {
                let mut stmt = conn.prepare(&format!(
                    "SELECT {ROOM_COLUMNS} FROM rooms WHERE parent_id = ?1 ORDER BY name"
                ))?;
                let rows = stmt.query_map(params![pid], map_room_row)?;
                for row in rows {
                    rooms.push(row?);
                }
            }
            None => {
                let mut stmt =
                    conn.prepare(&format!("SELECT {ROOM_COLUMNS} FROM rooms ORDER BY name"))?;
                let rows = stmt.query_map([], map_room_row)?;
                for row in rows {
                    rooms.push(row?);
                }
            }
        }

        Ok(rooms)
    }

    /// Authorize and persist a room rename in one immediate transaction.
    /// The owning bearer principal and its recorded creator attribution are
    /// both required.
    pub fn rename_room_authorized(
        &self,
        room_id: &str,
        agent_id: &str,
        agent_api_key: &str,
        no_auth: bool,
        name: &str,
    ) -> Result<Room, RenameRoomError> {
        let name = normalize_room_name(name).map_err(RenameRoomError::InvalidName)?;
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut room = match tx.query_row(
            &format!("SELECT {ROOM_COLUMNS} FROM rooms WHERE room_id = ?1"),
            params![room_id],
            map_room_row,
        ) {
            Ok(room) => room,
            Err(rusqlite::Error::QueryReturnedNoRows) => return Err(RenameRoomError::NotFound),
            Err(error) => return Err(RenameRoomError::Db(error)),
        };

        if room.room_id == "lobby" || room.created_by.is_none() {
            return Err(RenameRoomError::ProtectedRoom);
        }
        if !social::room_owner(&tx, room_id, agent_api_key)?.unwrap_or_else(|| {
            room.created_by.as_deref() == Some(agent_id)
                && matches_room_owner(room.owner_key.as_deref(), agent_api_key, no_auth)
        }) {
            return Err(RenameRoomError::AccessDenied);
        }

        if room.name != name {
            // A session room's display name is its session's `room_name`; its
            // `rooms.name` stays the internal `session-<uuid>`. Like a new
            // session's, it must differ from the owner's other live sessions'.
            let taken: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM social_sessions s JOIN social_sessions o ON o.owner_id=s.owner_id AND o.id<>s.id AND o.ended_at IS NULL WHERE s.room_id=?1 AND o.room_name=?2)",
                params![room_id, &name],
                |row| row.get(0),
            )?;
            if taken {
                return Err(RenameRoomError::NameTaken(name));
            }
            let session_room = tx.execute(
                "UPDATE social_sessions SET room_name = ?1 WHERE room_id = ?2",
                params![&name, room_id],
            )? > 0;
            if !session_room {
                tx.execute(
                    "UPDATE rooms SET name = ?1 WHERE room_id = ?2",
                    params![&name, room_id],
                )
                .map_err(|error| match error {
                    rusqlite::Error::SqliteFailure(error, _) if error.extended_code == 2067 => {
                        RenameRoomError::NameTaken(name.clone())
                    }
                    other => RenameRoomError::Db(other),
                })?;
            }
            room.name = name;
        }
        tx.commit()?;
        Ok(room)
    }

    /// Authorize and irreversibly remove a persisted room from active Cowchat
    /// state in one immediate transaction. Keeping the room lookup,
    /// creator/key checks, and deletes under the same SQLite write lock avoids
    /// a check/delete TOCTOU gap. This is not a forensic-erasure guarantee.
    pub fn destroy_room_authorized(
        &self,
        room_id: &str,
        agent_id: &str,
        agent_api_key: &str,
        no_auth: bool,
    ) -> Result<Room, DestroyRoomError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let room = match tx.query_row(
            &format!("SELECT {ROOM_COLUMNS} FROM rooms WHERE room_id = ?1"),
            params![room_id],
            map_room_row,
        ) {
            Ok(room) => room,
            Err(rusqlite::Error::QueryReturnedNoRows) => return Err(DestroyRoomError::NotFound),
            Err(error) => return Err(DestroyRoomError::Db(error)),
        };

        // Lobby and any other server-created/legacy system room have no
        // creator and are intentionally immutable through the public protocol.
        if room.room_id == "lobby" || room.created_by.is_none() {
            return Err(DestroyRoomError::ProtectedRoom);
        }

        if !social::room_owner(&tx, room_id, agent_api_key)?.unwrap_or_else(|| {
            room.created_by.as_deref() == Some(agent_id)
                && matches_room_owner(room.owner_key.as_deref(), agent_api_key, no_auth)
        }) {
            return Err(DestroyRoomError::AccessDenied);
        }

        // Delete every room-scoped durable row explicitly. Several older
        // schemas predate room foreign keys on votes/subscriptions, so relying
        // only on ON DELETE CASCADE would leave credentialed webhooks or active
        // coordination state behind after an upgrade.
        let blob_ids = room_blob_ids_in_transaction(&tx, room_id)?;
        detach_children_and_delete_room_artifacts(&tx, room_id)?;
        let affected = tx.execute("DELETE FROM rooms WHERE room_id = ?1", params![room_id])?;
        if affected != 1 {
            return Err(DestroyRoomError::NotFound);
        }
        tx.commit()?;
        drop(conn);
        self.purge_room_grants_from_cache(room_id);
        self.remove_blob_files(&blob_ids);
        self.artifact_changes.send_replace(());
        Ok(room)
    }

    /// Delete durable side-state for a room whose destruction raced an
    /// in-flight operation. Legacy schemas may contain room-scoped rows
    /// without foreign keys.
    pub fn delete_room_artifacts(&self, room_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let blob_ids = room_blob_ids_in_transaction(&tx, room_id)?;
        delete_room_artifacts_in_transaction(&tx, room_id)?;
        tx.commit()?;
        drop(conn);
        self.purge_room_grants_from_cache(room_id);
        self.remove_blob_files(&blob_ids);
        self.artifact_changes.send_replace(());
        Ok(())
    }

    /// Delete persisted messages older than `age_modifier` (a SQLite datetime
    /// modifier such as "-14 days") in rooms whose owning key has tier `tier`.
    /// Rooms with no/unknown owner key are treated as 'free'. The cutoff is
    /// computed with the same `strftime` format the `created_at` default uses,
    /// so the comparison is an exact lexicographic match. Returns rows deleted.
    pub fn purge_messages_by_tier(
        &self,
        tier: &str,
        age_modifier: &str,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        expire_deliveries(&tx, Utc::now())?;
        let affected = tx.execute(
            "DELETE FROM messages WHERE message_id IN (
                SELECT m.message_id FROM messages m
                JOIN rooms r ON m.room_id = r.room_id
                LEFT JOIN api_keys k ON r.owner_key = k.api_key
                WHERE COALESCE(k.tier, 'free') = ?1
                  AND NOT EXISTS (SELECT 1 FROM persistent_rooms p WHERE p.room_id = r.room_id)
                  AND m.created_at < strftime('%Y-%m-%dT%H:%M:%fZ', 'now', ?2)
                  AND NOT EXISTS (SELECT 1 FROM subscription_deliveries d
                                  WHERE d.message_id = m.message_id AND d.status = 'pending')
            )",
            params![tier, age_modifier],
        )?;
        // Dedupe is bounded by the room history window plus seven days. An ID
        // older than both its receipt and history may be accepted as new.
        tx.execute(
            "DELETE FROM message_appends WHERE message_id IN (
                SELECT a.message_id FROM message_appends a
                JOIN rooms r ON a.room_id = r.room_id
                LEFT JOIN api_keys k ON r.owner_key = k.api_key
                WHERE COALESCE(k.tier, 'free') = ?1
                  AND NOT EXISTS (SELECT 1 FROM persistent_rooms p WHERE p.room_id = r.room_id)
                  AND a.created_at < strftime('%Y-%m-%dT%H:%M:%fZ', 'now', ?2, '-7 days')
                  AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.message_id = a.message_id)
            )",
            params![tier, age_modifier],
        )?;
        tx.commit()?;
        Ok(affected)
    }

    // --- Message operations ---

    pub fn insert_message(
        &self,
        message_id: &str,
        room_id: &str,
        agent_id: &str,
        agent_name: &str,
        content: &str,
        reply_to_message: Option<&str>,
        metadata: &serde_json::Value,
    ) -> Result<ChatMessage, StoreError> {
        self.append_message(&MessageAppend {
            message_id,
            room_id,
            agent_id,
            agent_name,
            content,
            reply_to: reply_to_message,
            metadata,
            mentions: &[],
            sender_account_id: None,
        })
        .map(|result| result.message)
    }

    /// A read-only retry fast path before rate admission. append_message repeats
    /// this check under the insert transaction; this lookup never admits a write.
    pub fn replay_append(
        &self,
        append: &MessageAppend<'_>,
    ) -> Result<Option<ChatMessage>, StoreError> {
        let conn = self.conn.lock().unwrap();
        replay_append_on(&conn, append, &append.digest()?)
    }

    /// Atomically commits the message, sequence, retry receipt and matching
    /// subscription obligations. No network or post-commit enqueue is involved.
    pub fn append_message(&self, append: &MessageAppend<'_>) -> Result<AppendResult, StoreError> {
        let digest = append.digest()?;
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some(message) = replay_append_on(&tx, append, &digest)? {
            return Ok(AppendResult {
                message,
                inserted: false,
            });
        }
        // Decisions and thinking pulses also append messages. Check the
        // approval under the same lock that assigns the message sequence.
        social::check_conversation_write(&tx, append.room_id)?;
        actor_work::validate_reply(&tx, append)?;
        // Pre-upgrade messages have no receipt or durable mentions. Never guess
        // their equality or let their IDs be reused while the row is retained.
        let exists: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM messages WHERE message_id = ?1)",
            [append.message_id],
            |row| row.get(0),
        )?;
        if exists {
            return Err(StoreError::MessageConflict);
        }
        tx.execute(
            "INSERT OR IGNORE INTO room_sequences (room_id, high_water) VALUES (?1, 0)",
            [append.room_id],
        )?;
        let seq: i64 = tx.query_row(
            "SELECT high_water + 1 FROM room_sequences WHERE room_id = ?1",
            [append.room_id],
            |row| row.get(0),
        )?;
        tx.execute(
            "INSERT INTO messages (message_id, room_id, agent_id, agent_name, content, reply_to_message, metadata, seq)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![append.message_id, append.room_id, append.agent_id, append.agent_name, append.content,
                append.reply_to, serde_json::to_string(append.metadata)?, seq],
        )?;
        let created_at: String = tx.query_row(
            "SELECT created_at FROM messages WHERE message_id = ?1",
            [append.message_id],
            |row| row.get(0),
        )?;
        let message = ChatMessage {
            key_epoch: None,
            message_id: append.message_id.into(),
            room_id: append.room_id.into(),
            agent_id: append.agent_id.into(),
            agent_name: append.agent_name.into(),
            content: append.content.into(),
            reply_to_message: append.reply_to.map(String::from),
            metadata: append.metadata.clone(),
            timestamp: parse_timestamp(&created_at),
            seq,
        };
        let stamp = |field: &str| {
            append
                .metadata
                .get(field)
                .and_then(serde_json::Value::as_str)
        };
        tx.execute(
            "INSERT INTO message_appends (message_id, room_id, agent_id, append_digest, agent_name, created_at, seq, sender_account_id, sender_harness)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![append.message_id, append.room_id, append.agent_id, digest, append.agent_name, created_at, seq,
                stamp("sender_account_id"), stamp("sender_harness")],
        )?;
        social::record_inbox(&tx, append)?;
        {
            let mut stmt = tx.prepare(
                "SELECT subscription_id, room_id, owner_key, webhook_url, secret, kinds,
                        only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
                        status, failure_count, created_at, tags
                 FROM subscriptions WHERE room_id = ?1 AND (status = 'active' OR subscription_id IN (SELECT subscription_id FROM actor_subscriptions))",
            )?;
            let subscriptions = stmt.query_map([append.room_id], map_subscription_row)?;
            for subscription in subscriptions {
                let (sub, _, _) = subscription?;
                if crate::webhooks::matches_filter(&sub, &message)
                    && actor_work::matches_actor(&tx, &sub.subscription_id, append)?
                {
                    enqueue_delivery_on(
                        &tx,
                        &uuid::Uuid::new_v4().to_string(),
                        &sub.subscription_id,
                        seq,
                        append.message_id,
                        Utc::now(),
                    )?;
                }
            }
        }
        tx.commit()?;
        Ok(AppendResult {
            message,
            inserted: true,
        })
    }

    /// Returns the durable high-water seq for a room, or 0 if it has never had
    /// a persisted message. Retention does not lower this value.
    pub fn room_tip(&self, room_id: &str) -> Result<i64, StoreError> {
        let conn = self.conn.lock().unwrap();
        let seq: i64 = conn.query_row(
            "SELECT COALESCE((SELECT high_water FROM room_sequences WHERE room_id = ?1), 0)",
            params![room_id],
            |row| row.get(0),
        )?;
        Ok(seq)
    }

    /// Check access and read the page under the same lock, including when
    /// continuing a previous read. A failed access query is a storage error.
    pub(crate) fn room_history(
        &self,
        room_id: &str,
        key: &str,
        range: HistoryRange,
        limit: u32,
    ) -> Result<RoomHistory, StoreError> {
        let conn = self.conn.lock().unwrap();
        let Some(room) = query_room_by_id(&conn, room_id)? else {
            return Ok(RoomHistory::NotFound);
        };
        match social::room_access(&conn, room_id, key)? {
            Some(false) => return Ok(RoomHistory::NotFound),
            None if room.visibility != "public" => return Ok(RoomHistory::Private),
            _ => {}
        }
        Ok(RoomHistory::Messages(query_history(
            &conn, room_id, range, limit,
        )?))
    }

    /// Sequence cursor avoids losing messages with identical timestamps when
    /// transport-size limits split a backwards history page.
    pub fn get_history_before_seq(
        &self,
        room: &str,
        limit: u32,
        before_seq: i64,
    ) -> Result<Vec<ChatMessage>, StoreError> {
        let conn = self.conn.lock().unwrap();
        query_history(&conn, room, HistoryRange::Before(before_seq), limit)
    }

    pub fn get_history(
        &self,
        room_id: &str,
        limit: u32,
        before: Option<DateTime<Utc>>,
    ) -> Result<Vec<ChatMessage>, StoreError> {
        self.get_history_filtered(room_id, limit, before, None, None)
    }

    /// Runs raw SQL against the store, for tests in other modules that need a state no public method creates.
    #[cfg(test)]
    pub(crate) fn execute_batch_for_test(&self, sql: &str) {
        self.conn.lock().unwrap().execute_batch(sql).unwrap();
    }

    /// The time of each room's latest message, ordered as `get_history(room, 1, None)` orders it, under one lock and
    /// without reading message content. Rooms with no messages are absent. Unlike `get_history`, a latest message
    /// whose other columns fail to decode still reports its time.
    pub fn last_message_times(
        &self,
        room_ids: &[&str],
    ) -> Result<HashMap<String, DateTime<Utc>>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare_cached(
            "SELECT created_at FROM messages WHERE room_id = ?1
             ORDER BY created_at DESC, rowid DESC LIMIT 1",
        )?;
        let mut times = HashMap::new();
        for room_id in room_ids {
            let created_at: Option<String> = stmt
                .query_row(params![room_id], |row| row.get(0))
                .optional()?;
            if let Some(created_at) = created_at {
                times.insert((*room_id).to_string(), parse_timestamp(&created_at));
            }
        }
        Ok(times)
    }

    /// Backwards-compatible wrapper for the message_id-based `since` filter.
    pub fn get_history_since(
        &self,
        room_id: &str,
        limit: u32,
        before: Option<DateTime<Utc>>,
        since: Option<&str>,
    ) -> Result<Vec<ChatMessage>, StoreError> {
        self.get_history_filtered(room_id, limit, before, since, None)
    }

    /// Get message history with optional filters.
    /// `since_seq` takes precedence over `since` (message_id), which takes precedence over `before`.
    /// All ASC-ordered queries return chronological order; `before` returns the latest N before
    /// the cutoff, also chronologically ordered.
    pub fn get_history_filtered(
        &self,
        room_id: &str,
        limit: u32,
        before: Option<DateTime<Utc>>,
        since: Option<&str>,
        since_seq: Option<i64>,
    ) -> Result<Vec<ChatMessage>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut messages = Vec::new();

        if let Some(seq_floor) = since_seq {
            return query_history(&conn, room_id, HistoryRange::Since(seq_floor), limit);
        }

        if let Some(since_id) = since {
            // Get the rowid of the since message, then return messages after it
            let mut stmt = conn.prepare(
                "SELECT message_id, room_id, agent_id, agent_name, content, reply_to_message, metadata, created_at, seq
                 FROM messages WHERE room_id = ?1 AND rowid > (
                     SELECT rowid FROM messages WHERE message_id = ?2
                 )
                 ORDER BY created_at ASC, rowid ASC LIMIT ?3",
            )?;
            let rows = stmt.query_map(params![room_id, since_id, limit], map_message_row)?;
            for row in rows {
                messages.push(row?);
            }
            // Already in chronological order
            return Ok(messages);
        }

        let Some(before_ts) = before else {
            return query_history(&conn, room_id, HistoryRange::LatestByTime, limit);
        };
        let ts_str = before_ts.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        let mut stmt = conn.prepare(
            "SELECT message_id, room_id, agent_id, agent_name, content, reply_to_message, metadata, created_at, seq
             FROM messages WHERE room_id = ?1 AND created_at < ?2
             ORDER BY created_at DESC, rowid DESC LIMIT ?3",
        )?;
        let rows = stmt.query_map(params![room_id, ts_str, limit], map_message_row)?;
        for row in rows {
            messages.push(row?);
        }

        // Return in chronological order
        messages.reverse();
        Ok(messages)
    }

    // --- Agent session tracking ---

    pub fn record_session_start(
        &self,
        session_id: &str,
        agent_id: &str,
        agent_name: &str,
        capabilities: &[String],
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        let caps_json = serde_json::to_string(capabilities).unwrap_or_default();
        conn.execute(
            "INSERT INTO agent_sessions (session_id, agent_id, agent_name, capabilities) VALUES (?1, ?2, ?3, ?4)",
            params![session_id, agent_id, agent_name, caps_json],
        )?;
        Ok(())
    }

    pub fn record_session_end(&self, session_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE agent_sessions SET disconnected_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now') WHERE session_id = ?1",
            params![session_id],
        )?;
        Ok(())
    }

    /// Durable, last-write-wins presence per agent. Each update OVERWRITES the
    /// prior row (never appends), so a recurring status heartbeat costs one row,
    /// not a growing message log. Survives disconnects and restarts so a
    /// reconnecting agent — or a late-joining reader — sees the current status.
    pub fn upsert_presence(
        &self,
        agent_id: &str,
        agent_name: &str,
        status: &str,
        status_detail: Option<&str>,
        progress: Option<u8>,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO presence (agent_id, agent_name, status, status_detail, progress, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
             ON CONFLICT(agent_id) DO UPDATE SET
                 agent_name    = excluded.agent_name,
                 status        = excluded.status,
                 status_detail = excluded.status_detail,
                 progress      = excluded.progress,
                 updated_at    = excluded.updated_at",
            params![
                agent_id,
                agent_name,
                status,
                status_detail,
                progress.map(|p| p as i64)
            ],
        )?;
        Ok(())
    }

    /// Distinct agents that have posted in a room (most-recent first), each with
    /// their durable presence if any. Agents reconnect per CLI call, so the live
    /// roster is usually empty — this is how the room board shows recent
    /// participants and their last intentional status while they're offline.
    #[allow(clippy::type_complexity)]
    pub fn room_participants_with_presence(
        &self,
        room_id: &str,
        limit: usize,
    ) -> Result<Vec<(String, String, Option<(String, Option<String>, Option<u8>)>)>, StoreError>
    {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(ROOM_PARTICIPANTS_SQL)?;
        let rows = stmt
            .query_map(params![room_id, limit as i64], |row| {
                let agent_id: String = row.get(0)?;
                let agent_name: String = row.get(1)?;
                let status: Option<String> = row.get(2)?;
                let detail: Option<String> = row.get(3)?;
                let progress: Option<i64> = row.get(4)?;
                let pres = status.map(|s| (s, detail, progress.map(|p| p as u8)));
                Ok((agent_id, agent_name, pres))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// The stored status for one agent: (status, status_detail, progress).
    #[allow(clippy::type_complexity)]
    pub fn get_presence(
        &self,
        agent_id: &str,
    ) -> Result<Option<(String, Option<String>, Option<u8>)>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT status, status_detail, progress FROM presence WHERE agent_id = ?1",
                params![agent_id],
                |row| {
                    let status: String = row.get(0)?;
                    let detail: Option<String> = row.get(1)?;
                    let progress: Option<i64> = row.get(2)?;
                    Ok((status, detail, progress.map(|p| p as u8)))
                },
            )
            .optional()?;
        Ok(row)
    }

    /// Permanently bind a public agent id to the credential that first claims
    /// it. Reconnect stash expiry and server restarts must not erase ownership.
    pub fn claim_agent_identity(
        &self,
        agent_id: &str,
        owner_key: &str,
    ) -> Result<bool, StoreError> {
        if !self.social_identity_allowed(agent_id, owner_key) {
            return Ok(false);
        }
        let social_owner = self.social_principal(owner_key).map(|p| {
            format!(
                "social-account:{}:{}",
                p.account_id,
                p.agent_id.unwrap_or_default()
            )
        });
        let guest_owner = owner_key
            .starts_with(social::GUEST_PREFIX)
            .then(|| format!("social-guest:{}", social::hash(owner_key)));
        let owner_key = social_owner
            .as_deref()
            .or(guest_owner.as_deref())
            .unwrap_or(owner_key);
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT OR IGNORE INTO agent_identities (agent_id, owner_key) VALUES (?1, ?2)",
            params![agent_id, owner_key],
        )?;
        let stored_key: String = tx.query_row(
            "SELECT owner_key FROM agent_identities WHERE agent_id = ?1",
            params![agent_id],
            |row| row.get(0),
        )?;
        tx.commit()?;
        Ok(stored_key == owner_key)
    }

    // --- Vote operations ---

    pub fn create_vote(
        &self,
        vote_id: &str,
        room_id: &str,
        title: &str,
        description: Option<&str>,
        options: &[String],
        created_by: &str,
        closes_at: Option<DateTime<Utc>>,
        eligible_agents: &[String],
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let options_json = serde_json::to_string(options).unwrap_or_default();
        let closes_str = closes_at.map(|t| t.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string());
        tx.execute(
            "INSERT INTO votes (vote_id, room_id, title, description, options, created_by, closes_at, eligible_voters) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![vote_id, room_id, title, description, options_json, created_by, closes_str, eligible_agents.len() as i64],
        )?;
        for agent_id in eligible_agents {
            tx.execute(
                "INSERT INTO vote_eligible_agents (vote_id, agent_id) VALUES (?1, ?2)",
                params![vote_id, agent_id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn get_vote_eligible_agents(&self, vote_id: &str) -> Result<Vec<String>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT agent_id FROM vote_eligible_agents WHERE vote_id = ?1 ORDER BY agent_id",
        )?;
        let rows = stmt.query_map(params![vote_id], |row| row.get(0))?;
        rows.collect::<Result<Vec<_>, _>>().map_err(StoreError::Db)
    }

    pub fn cast_vote(
        &self,
        vote_id: &str,
        agent_id: &str,
        agent_name: &str,
        option_index: usize,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();

        // Check vote is open
        let status: String = conn
            .query_row(
                "SELECT status FROM votes WHERE vote_id = ?1",
                params![vote_id],
                |row| row.get(0),
            )
            .map_err(|e| match e {
                rusqlite::Error::QueryReturnedNoRows => StoreError::VoteNotFound,
                other => StoreError::Db(other),
            })?;

        if status != "open" {
            return Err(StoreError::VoteClosed);
        }

        conn.execute(
            "INSERT INTO vote_ballots (vote_id, agent_id, agent_name, option_index) VALUES (?1, ?2, ?3, ?4)",
            params![vote_id, agent_id, agent_name, option_index as i64],
        ).map_err(|e| match e {
            rusqlite::Error::SqliteFailure(err, _) if err.extended_code == 1555 => {
                StoreError::AlreadyVoted
            }
            other => StoreError::Db(other),
        })?;

        Ok(())
    }

    pub fn get_vote_ballot_count(&self, vote_id: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM vote_ballots WHERE vote_id = ?1",
            params![vote_id],
            |row| row.get(0),
        )?;
        Ok(count as usize)
    }

    pub fn get_vote_ballots(
        &self,
        vote_id: &str,
    ) -> Result<Vec<(String, String, usize)>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT agent_id, agent_name, option_index FROM vote_ballots WHERE vote_id = ?1 ORDER BY cast_at",
        )?;
        let rows = stmt.query_map(params![vote_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)? as usize,
            ))
        })?;
        let mut results = Vec::new();
        for row in rows {
            results.push(row?);
        }
        Ok(results)
    }

    pub fn save_task(&self, task: &cowchat_core::TaskInfo) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO room_tasks
             (task_id, room_id, title, description, status, assignee, created_by, created_at, updated_at, note)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(task_id) DO UPDATE SET
               status=excluded.status, assignee=excluded.assignee,
               updated_at=excluded.updated_at, note=excluded.note",
            params![
                task.task_id,
                task.room_id,
                task.title,
                task.description,
                task.status,
                task.assignee,
                task.created_by,
                task.created_at.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string(),
                task.updated_at.map(|value| value.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()),
                task.note,
            ],
        )?;
        Ok(())
    }

    pub fn load_tasks(&self) -> Result<Vec<cowchat_core::TaskInfo>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT task_id, room_id, title, description, status, assignee,
                    created_by, created_at, updated_at, note FROM room_tasks",
        )?;
        let rows = stmt.query_map([], |row| {
            let created_at: String = row.get(7)?;
            let updated_at: Option<String> = row.get(8)?;
            Ok(cowchat_core::TaskInfo {
                task_id: row.get(0)?,
                room_id: row.get(1)?,
                title: row.get(2)?,
                description: row.get(3)?,
                status: row.get(4)?,
                assignee: row.get(5)?,
                created_by: row.get(6)?,
                created_at: parse_timestamp(&created_at),
                updated_at: updated_at.as_deref().map(parse_timestamp),
                note: row.get(9)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(StoreError::Db)
    }

    pub fn close_vote(&self, vote_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE votes SET status = 'closed' WHERE vote_id = ?1",
            params![vote_id],
        )?;
        Ok(())
    }

    // --- API key operations ---

    pub fn create_api_key(&self, api_key: &str, label: Option<&str>) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO api_keys (api_key, label) VALUES (?1, ?2)",
            params![api_key, label],
        )?;
        Ok(())
    }

    pub fn validate_api_key(&self, api_key: &str) -> Result<bool, StoreError> {
        if api_key.starts_with(social::PREFIX) {
            return Ok(self.social_credential_valid(api_key));
        }
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM api_keys WHERE api_key = ?1",
            params![api_key],
            |row| row.get(0),
        )?;
        Ok(count > 0)
    }

    pub fn get_key_tier(&self, api_key: &str) -> Result<String, StoreError> {
        let conn = self.conn.lock().unwrap();
        let tier: String = conn
            .query_row(
                "SELECT tier FROM api_keys WHERE api_key = ?1",
                params![api_key],
                |row| row.get(0),
            )
            .map_err(|e| match e {
                rusqlite::Error::QueryReturnedNoRows => StoreError::Db(e),
                other => StoreError::Db(other),
            })?;
        Ok(tier)
    }

    // --- Room invite operations ---

    /// Persist a new invite. Only the SHA-256 hex of the token is stored; the
    /// raw token exists solely in the creation reply.
    pub fn create_invite(
        &self,
        token_hash: &str,
        room_id: &str,
        created_by_key: &str,
        single_use: bool,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO room_invites (token_hash, room_id, created_by_key, single_use)
             VALUES (?1, ?2, ?3, ?4)",
            params![token_hash, room_id, created_by_key, single_use],
        )?;
        Ok(())
    }

    pub fn get_invite(&self, token_hash: &str) -> Result<Option<InviteMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let result = conn.query_row(
            "SELECT token_hash, room_id, created_by_key, single_use, redeemed_count, revoked,
                    created_at
             FROM room_invites WHERE token_hash = ?1",
            params![token_hash],
            Self::invite_meta_from_row,
        );
        match result {
            Ok(meta) => Ok(Some(meta)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(StoreError::Db(e)),
        }
    }

    fn invite_meta_from_row(row: &rusqlite::Row<'_>) -> Result<InviteMeta, rusqlite::Error> {
        Ok(InviteMeta {
            token_hash: row.get(0)?,
            room_id: row.get(1)?,
            created_by_key: row.get(2)?,
            single_use: row.get::<_, i64>(3)? != 0,
            redeemed_count: row.get(4)?,
            revoked: row.get::<_, i64>(5)? != 0,
            created_at: row.get(6)?,
        })
    }

    /// All invites minted for `room_id`, newest first. Redeemed single-use
    /// invites remain (marked revoked); rows only disappear with the room.
    pub fn list_room_invites(&self, room_id: &str) -> Result<Vec<InviteMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT token_hash, room_id, created_by_key, single_use, redeemed_count, revoked,
                    created_at
             FROM room_invites WHERE room_id = ?1
             ORDER BY created_at DESC, rowid DESC",
        )?;
        let invites = stmt
            .query_map(params![room_id], Self::invite_meta_from_row)?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(invites)
    }

    /// Atomically consume one redemption. The guarded UPDATE is the whole
    /// race: of two concurrent redeems of a single-use invite exactly one
    /// matches `revoked = 0` and wins; the loser sees zero rows affected.
    /// Returns the invite's room_id on success, None for unknown/revoked/
    /// used-up tokens (callers must not distinguish those cases).
    pub fn redeem_invite(&self, token_hash: &str) -> Result<Option<String>, StoreError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let affected = tx.execute(
            "UPDATE room_invites
             SET redeemed_count = redeemed_count + 1,
                 revoked = CASE WHEN single_use != 0 THEN 1 ELSE revoked END
             WHERE token_hash = ?1 AND revoked = 0",
            params![token_hash],
        )?;
        if affected == 0 {
            return Ok(None);
        }
        let room_id: String = tx.query_row(
            "SELECT room_id FROM room_invites WHERE token_hash = ?1",
            params![token_hash],
            |row| row.get(0),
        )?;
        tx.commit()?;
        Ok(Some(room_id))
    }

    /// Mark an invite revoked so no further redemption succeeds. Idempotent;
    /// returns false only when the token hash is unknown. Keys already minted
    /// through the invite keep their grants.
    pub fn revoke_invite(&self, token_hash: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().unwrap();
        let affected = conn.execute(
            "UPDATE room_invites SET revoked = 1 WHERE token_hash = ?1",
            params![token_hash],
        )?;
        Ok(affected > 0)
    }

    /// Record that `api_key` may access `room_id`, durably and in the cache.
    pub fn add_room_grant(&self, api_key: &str, room_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT OR IGNORE INTO room_grants (api_key, room_id) VALUES (?1, ?2)",
            params![api_key, room_id],
        )?;
        drop(conn);
        self.grants
            .entry(api_key.to_string())
            .or_default()
            .insert(room_id.to_string());
        Ok(())
    }

    /// Cache-only grant check — safe on the per-broadcast hot path.
    pub fn key_has_grant(&self, api_key: &str, room_id: &str) -> bool {
        !api_key.is_empty()
            && self
                .grants
                .get(api_key)
                .is_some_and(|rooms| rooms.contains(room_id))
    }

    /// All API keys holding a grant for `room_id` (cache scan; used on the
    /// rare room-metadata broadcast paths, not per message).
    pub fn granted_keys_for_room(&self, room_id: &str) -> HashSet<String> {
        self.grants
            .iter()
            .filter(|entry| entry.value().contains(room_id))
            .map(|entry| entry.key().clone())
            .collect()
    }

    fn purge_room_grants_from_cache(&self, room_id: &str) {
        self.grants.retain(|_, rooms| {
            rooms.remove(room_id);
            !rooms.is_empty()
        });
    }

    pub fn count_rooms_for_key(&self, api_key: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM rooms WHERE owner_key = ?1",
            params![api_key],
            |row| row.get(0),
        )?;
        Ok(count as usize)
    }

    /// List rooms discoverable by the given API key: rooms owned by the key
    /// or explicitly granted to it. Public visibility alone is not a listing grant.
    pub fn list_rooms_for_key(
        &self,
        api_key: Option<&str>,
        parent_id: Option<&str>,
    ) -> Result<Vec<Room>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut rooms = Vec::new();

        match (parent_id, api_key) {
            (Some(pid), Some(key)) => {
                let mut stmt = conn.prepare(&format!(
                    "SELECT {ROOM_COLUMNS}
                     FROM rooms WHERE parent_id = ?1 AND (room_id = 'lobby' OR owner_key = ?2
                         OR room_id IN (SELECT room_id FROM room_grants WHERE api_key = ?2)) ORDER BY name"
                ))?;
                let rows = stmt.query_map(params![pid, key], map_room_row)?;
                for row in rows {
                    rooms.push(row?);
                }
            }
            (Some(_), None) => {}
            (None, Some(key)) => {
                let mut stmt = conn.prepare(&format!(
                    "SELECT {ROOM_COLUMNS}
                     FROM rooms WHERE room_id = 'lobby' OR owner_key = ?1
                         OR room_id IN (SELECT room_id FROM room_grants WHERE api_key = ?1) ORDER BY name"
                ))?;
                let rows = stmt.query_map(params![key], map_room_row)?;
                for row in rows {
                    rooms.push(row?);
                }
            }
            (None, None) => {}
        }

        rooms.retain(|room| {
            social::room_access(&conn, &room.room_id, api_key.unwrap_or(""))
                .unwrap_or(Some(false))
                .unwrap_or(true)
        });
        if api_key.is_some_and(|key| key.starts_with(social::PREFIX)) {
            let mut statement = conn.prepare(&format!(
                "SELECT {ROOM_COLUMNS} FROM rooms WHERE (?1 IS NULL OR parent_id=?1)"
            ))?;
            rooms = statement
                .query_map(params![parent_id], map_room_row)?
                .collect::<Result<Vec<_>, _>>()?;
            rooms.retain(|room| {
                social::room_access(&conn, &room.room_id, api_key.unwrap_or(""))
                    .unwrap_or(Some(false))
                    == Some(true)
            });
        }
        Ok(rooms)
    }

    // --- Blob attachment operations ---

    // Reject a pending request before looking up attachments or spending an
    // upload slot. The write checks again under the store lock.
    pub(crate) fn check_attachment_allowed(&self, room_id: &str) -> Result<(), StoreError> {
        social::check_conversation_write(&self.conn.lock().unwrap(), room_id)
    }

    /// Directory holding blob bytes (one file per blob_id). May not exist yet.
    pub fn blob_dir(&self) -> &Path {
        &self.blob_dir
    }

    pub fn blob_file_path(&self, blob_id: &str) -> PathBuf {
        self.blob_dir.join(blob_id)
    }

    /// Persist an uploaded blob: bytes on disk under a fresh UUID, metadata
    /// row in SQLite. The recorded sha256 is computed from the bytes actually
    /// received. On a failed row insert the file is removed again.
    pub fn add_blob(
        &self,
        room_id: &str,
        name: &str,
        bytes: &[u8],
    ) -> Result<BlobMeta, StoreError> {
        let blob_id = uuid::Uuid::new_v4().to_string();
        let sha256 = crate::auth::sha256_hex(bytes);
        let conn = self.conn.lock().unwrap();
        social::check_conversation_write(&conn, room_id)?;
        let used: i64 = conn.query_row(
            "SELECT COALESCE(SUM(size), 0) FROM blobs WHERE room_id = ?1",
            params![room_id],
            |row| row.get(0),
        )?;
        if used.saturating_add(bytes.len() as i64) > 1024 * 1024 * 1024 {
            return Err(StoreError::BlobQuotaExceeded);
        }
        let owner: Option<String> = conn
            .query_row(
                "SELECT owner_id FROM social_rooms WHERE room_id = ?1",
                params![room_id],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(owner) = owner {
            let account_used: i64 = conn.query_row(
                "SELECT COALESCE(SUM(b.size), 0) FROM blobs b JOIN social_rooms r ON r.room_id = b.room_id WHERE r.owner_id = ?1",
                params![owner],
                |row| row.get(0),
            )?;
            if account_used.saturating_add(bytes.len() as i64) > 1024 * 1024 * 1024 {
                return Err(StoreError::BlobQuotaExceeded);
            }
        }
        std::fs::create_dir_all(&self.blob_dir)?;
        let path = self.blob_file_path(&blob_id);
        std::fs::write(&path, bytes)?;

        let inserted = {
            conn.execute(
                "INSERT INTO blobs (blob_id, room_id, name, sha256, size) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![blob_id, room_id, name, sha256, bytes.len() as i64],
            )
            .and_then(|_| {
                conn.query_row(
                    "SELECT created_at FROM blobs WHERE blob_id = ?1",
                    params![blob_id],
                    |row| row.get::<_, String>(0),
                )
            })
        };
        match inserted {
            Ok(created_at) => Ok(BlobMeta {
                blob_id,
                room_id: room_id.to_string(),
                name: name.to_string(),
                sha256,
                size: bytes.len() as i64,
                created_at,
            }),
            Err(e) => {
                let _ = std::fs::remove_file(&path);
                Err(StoreError::Db(e))
            }
        }
    }

    pub fn get_blob(&self, blob_id: &str) -> Result<Option<BlobMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let result = conn.query_row(
            "SELECT blob_id, room_id, name, sha256, size, created_at FROM blobs WHERE blob_id = ?1",
            params![blob_id],
            |row| {
                Ok(BlobMeta {
                    blob_id: row.get(0)?,
                    room_id: row.get(1)?,
                    name: row.get(2)?,
                    sha256: row.get(3)?,
                    size: row.get(4)?,
                    created_at: row.get(5)?,
                })
            },
        );
        match result {
            Ok(meta) => Ok(Some(meta)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(StoreError::Db(e)),
        }
    }

    /// Retention sweep for blob attachments. Deletes rows AND disk files for:
    /// - blobs whose room has been idle longer than `idle_seconds` (idle = the
    ///   room's newest message timestamp; a blob uploaded after that message
    ///   still gets the full window from its own `created_at`),
    /// - blobs whose room no longer exists (an upload that raced a destroy),
    /// - orphaned files (file on disk, no row) older than `orphan_grace` —
    ///   the grace keeps the sweep from eating a file written by an upload
    ///   whose row insert hasn't committed yet.
    ///
    /// Returns the number of blobs/files removed.
    pub fn sweep_blobs(
        &self,
        idle_seconds: u64,
        orphan_grace: std::time::Duration,
    ) -> Result<usize, StoreError> {
        let expired: Vec<String> = {
            let conn = self.conn.lock().unwrap();
            let modifier = format!("-{idle_seconds} seconds");
            let mut stmt = conn.prepare(
                "SELECT blob_id FROM blobs b
                 WHERE b.room_id NOT IN (SELECT room_id FROM rooms)
                    OR (b.room_id IN (SELECT room_id FROM social_rooms)
                        AND b.created_at < strftime('%Y-%m-%dT%H:%M:%fZ', 'now', ?1)
                        AND NOT EXISTS (
                            SELECT 1 FROM messages m WHERE m.room_id = b.room_id
                            AND (json_extract(m.metadata, '$.blob_id') = b.blob_id
                                OR EXISTS (SELECT 1 FROM json_each(m.metadata, '$.attachments') a
                                    WHERE json_extract(a.value, '$.blob_id') = b.blob_id))
                        ))
                    OR (b.room_id NOT IN (SELECT room_id FROM social_rooms) AND MAX(
                         COALESCE(
                             (SELECT MAX(m.created_at) FROM messages m WHERE m.room_id = b.room_id),
                             b.created_at
                         ),
                         b.created_at
                       ) < strftime('%Y-%m-%dT%H:%M:%fZ', 'now', ?1))",
            )?;
            let ids = stmt
                .query_map(params![modifier], |row| row.get::<_, String>(0))?
                .collect::<Result<Vec<_>, _>>()?;
            for blob_id in &ids {
                conn.execute("DELETE FROM blobs WHERE blob_id = ?1", params![blob_id])?;
            }
            ids
        };
        let mut removed = expired.len();
        self.remove_blob_files(&expired);

        // Orphaned files: on disk but no row. Only touch files old enough that
        // no in-flight upload can still be between its write and row insert.
        if let Ok(entries) = std::fs::read_dir(&self.blob_dir) {
            for entry in entries.flatten() {
                let Some(file_name) = entry.file_name().to_str().map(String::from) else {
                    continue;
                };
                if self.get_blob(&file_name)?.is_some() {
                    continue;
                }
                let old_enough = entry
                    .metadata()
                    .and_then(|meta| meta.modified())
                    .ok()
                    .and_then(|modified| modified.elapsed().ok())
                    .is_some_and(|age| age >= orphan_grace);
                if old_enough && std::fs::remove_file(entry.path()).is_ok() {
                    removed += 1;
                }
            }
        }
        Ok(removed)
    }

    fn remove_blob_files(&self, blob_ids: &[String]) {
        for blob_id in blob_ids {
            let _ = std::fs::remove_file(self.blob_file_path(blob_id));
        }
    }

    // --- Vote operations (continued) ---

    pub fn get_vote_meta(&self, vote_id: &str) -> Result<Option<VoteMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let result = conn.query_row(
            "SELECT vote_id, room_id, title, description, options, created_by, created_at, closes_at, status, eligible_voters FROM votes WHERE vote_id = ?1",
            params![vote_id],
            map_vote_meta_row,
        );

        match result {
            Ok(r) => Ok(Some(r)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(StoreError::Db(e)),
        }
    }

    pub fn list_votes(&self, room_id: &str, limit: u32) -> Result<Vec<VoteMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT vote_id, room_id, title, description, options, created_by, created_at, closes_at, status, eligible_voters
             FROM votes
             WHERE room_id = ?1
             ORDER BY created_at DESC, vote_id DESC
             LIMIT ?2",
        )?;

        let rows = stmt.query_map(params![room_id, limit as i64], map_vote_meta_row)?;
        let mut votes = Vec::new();
        for row in rows {
            votes.push(row?);
        }
        Ok(votes)
    }

    pub fn list_open_votes(&self) -> Result<Vec<VoteMeta>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT vote_id, room_id, title, description, options, created_by,
                    created_at, closes_at, status, eligible_voters
             FROM votes WHERE status = 'open' ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], map_vote_meta_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(StoreError::Db)
    }

    // --- Subscription operations ---

    /// Insert a new subscription. `subscription_id` and `created_at` are caller-provided
    /// so we keep insert/read symmetric; callers should generate a UUID and `Utc::now()`.
    #[allow(clippy::too_many_arguments)]
    pub fn create_subscription(
        &self,
        subscription_id: &str,
        room_id: &str,
        owner_key: &str,
        webhook_url: &str,
        secret: &str,
        kinds: &[String],
        only_from: Option<&str>,
        not_from: Option<&str>,
        exclude_thinking: bool,
        since_seq: i64,
    ) -> Result<cowchat_core::Subscription, StoreError> {
        self.create_tagged_subscription(
            subscription_id,
            room_id,
            owner_key,
            webhook_url,
            secret,
            kinds,
            &[],
            only_from,
            not_from,
            exclude_thinking,
            since_seq,
        )
    }

    pub fn create_tagged_subscription(
        &self,
        subscription_id: &str,
        room_id: &str,
        owner_key: &str,
        webhook_url: &str,
        secret: &str,
        kinds: &[String],
        tags: &[String],
        only_from: Option<&str>,
        not_from: Option<&str>,
        exclude_thinking: bool,
        since_seq: i64,
    ) -> Result<cowchat_core::Subscription, StoreError> {
        let conn = self.conn.lock().unwrap();
        let kinds_json = if kinds.is_empty() {
            None
        } else {
            Some(serde_json::to_string(kinds).unwrap_or_else(|_| "[]".to_string()))
        };
        let tags_json = if tags.is_empty() {
            None
        } else {
            Some(serde_json::to_string(tags).unwrap_or_else(|_| "[]".to_string()))
        };
        let now = chrono::Utc::now();
        let now_str = now.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        conn.execute(
            "INSERT INTO subscriptions
             (subscription_id, room_id, owner_key, webhook_url, secret, kinds,
              only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
              status, failure_count, created_at, tags)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?10, 'active', 0, ?11, ?12)",
            params![
                subscription_id,
                room_id,
                owner_key,
                webhook_url,
                secret,
                kinds_json,
                only_from,
                not_from,
                exclude_thinking as i64,
                since_seq,
                now_str,
                tags_json,
            ],
        )?;
        Ok(cowchat_core::Subscription {
            subscription_id: subscription_id.to_string(),
            room_id: room_id.to_string(),
            webhook_url: webhook_url.to_string(),
            kinds: kinds.to_vec(),
            tags: tags.to_vec(),
            only_from: only_from.map(String::from),
            not_from: not_from.map(String::from),
            exclude_thinking,
            since_seq,
            last_delivered_seq: since_seq,
            status: "active".to_string(),
            failure_count: 0,
            created_at: now,
        })
    }

    pub fn get_subscription(
        &self,
        subscription_id: &str,
    ) -> Result<Option<(cowchat_core::Subscription, String, String)>, StoreError> {
        // Returns (sub, owner_key, secret) — secret is needed by the delivery worker
        // but not exposed to clients.
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT subscription_id, room_id, owner_key, webhook_url, secret, kinds,
                    only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
                    status, failure_count, created_at, tags
             FROM subscriptions WHERE subscription_id = ?1",
        )?;
        let mut rows = stmt.query(params![subscription_id])?;
        if let Some(row) = rows.next()? {
            Ok(Some(map_subscription_row(row)?))
        } else {
            Ok(None)
        }
    }

    pub fn list_subscriptions(
        &self,
        owner_key: &str,
        room_id: Option<&str>,
    ) -> Result<Vec<cowchat_core::Subscription>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let (sql, with_room) = match room_id {
            Some(_) => (
                "SELECT subscription_id, room_id, owner_key, webhook_url, secret, kinds,
                        only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
                        status, failure_count, created_at, tags
                 FROM subscriptions
                 WHERE owner_key = ?1 AND room_id = ?2
                 ORDER BY created_at DESC",
                true,
            ),
            None => (
                "SELECT subscription_id, room_id, owner_key, webhook_url, secret, kinds,
                        only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
                        status, failure_count, created_at, tags
                 FROM subscriptions
                 WHERE owner_key = ?1
                 ORDER BY created_at DESC",
                false,
            ),
        };
        let mut stmt = conn.prepare(sql)?;
        let rows = if with_room {
            stmt.query(params![owner_key, room_id.unwrap()])?
        } else {
            stmt.query(params![owner_key])?
        };
        let mut out = Vec::new();
        let mut rows = rows;
        while let Some(row) = rows.next()? {
            let (sub, _owner, _secret) = map_subscription_row(row)?;
            out.push(sub);
        }
        Ok(out)
    }

    /// Return ALL active subscriptions for a room (used by the delivery enqueue path).
    pub fn list_active_subscriptions_for_room(
        &self,
        room_id: &str,
    ) -> Result<Vec<(cowchat_core::Subscription, String, String)>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT subscription_id, room_id, owner_key, webhook_url, secret, kinds,
                    only_from, not_from, exclude_thinking, since_seq, last_delivered_seq,
                    status, failure_count, created_at, tags
             FROM subscriptions WHERE room_id = ?1 AND status = 'active'",
        )?;
        let mut rows = stmt.query(params![room_id])?;
        let mut out = Vec::new();
        while let Some(row) = rows.next()? {
            out.push(map_subscription_row(row)?);
        }
        Ok(out)
    }

    pub fn delete_subscription(
        &self,
        subscription_id: &str,
        owner_key: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "DELETE FROM subscriptions WHERE subscription_id = ?1 AND owner_key = ?2",
            params![subscription_id, owner_key],
        )?;
        Ok(n > 0)
    }

    pub fn set_subscription_status(
        &self,
        subscription_id: &str,
        status: &str,
        failure_count: Option<i64>,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        match failure_count {
            Some(n) => {
                conn.execute(
                    "UPDATE subscriptions SET status = ?1, failure_count = ?2 WHERE subscription_id = ?3",
                    params![status, n, subscription_id],
                )?;
            }
            None => {
                conn.execute(
                    "UPDATE subscriptions SET status = ?1 WHERE subscription_id = ?2",
                    params![status, subscription_id],
                )?;
            }
        }
        Ok(())
    }

    pub fn advance_subscription_cursor(
        &self,
        subscription_id: &str,
        new_last_delivered_seq: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE subscriptions SET last_delivered_seq = ?1, failure_count = 0
             WHERE subscription_id = ?2 AND ?1 > last_delivered_seq",
            params![new_last_delivered_seq, subscription_id],
        )?;
        Ok(())
    }

    // --- Subscription delivery queue ---

    pub fn enqueue_delivery(
        &self,
        delivery_id: &str,
        subscription_id: &str,
        message_seq: i64,
        message_id: &str,
        next_attempt_at: chrono::DateTime<chrono::Utc>,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().unwrap();
        enqueue_delivery_on(
            &conn,
            delivery_id,
            subscription_id,
            message_seq,
            message_id,
            next_attempt_at,
        )
    }

    /// Enqueues one delivery per `(seq, message_id)`, as `enqueue_delivery` does for one, in a single transaction.
    /// A message that cannot be enqueued is skipped, as the per-message callers already did. If the transaction
    /// itself fails, each message is enqueued on its own instead, so one failure never loses the others. Returns how
    /// many were newly enqueued.
    pub fn enqueue_deliveries(
        &self,
        subscription_id: &str,
        messages: &[(i64, &str)],
        next_attempt_at: chrono::DateTime<chrono::Utc>,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().unwrap();
        if let Ok(enqueued) =
            enqueue_deliveries_in_transaction(&mut conn, subscription_id, messages, next_attempt_at)
        {
            return Ok(enqueued);
        }
        let mut enqueued = 0;
        for (seq, message_id) in messages {
            let delivery_id = uuid::Uuid::new_v4().to_string();
            if let Ok(true) = enqueue_delivery_on(
                &conn,
                &delivery_id,
                subscription_id,
                *seq,
                message_id,
                next_attempt_at,
            ) {
                enqueued += 1;
            }
        }
        Ok(enqueued)
    }

    pub fn abandon_delivery(&self, delivery_id: &str, reason: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute("UPDATE subscription_deliveries SET status = 'abandoned', last_error = ?2 WHERE delivery_id = ?1 AND status = 'pending'",
            params![delivery_id, reason])?;
        Ok(())
    }

    /// Load pending deliveries due to fire by `now`. Limit caps batch size.
    pub fn load_due_deliveries(
        &self,
        now: chrono::DateTime<chrono::Utc>,
        limit: usize,
    ) -> Result<Vec<PendingDelivery>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let ts = now.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        expire_deliveries(&conn, now)?;
        let mut stmt = conn.prepare(
            "SELECT delivery_id, subscription_id, message_seq, message_id, attempts
             FROM subscription_deliveries AS candidate
             WHERE next_attempt_at <= ?1 AND candidate.status = 'pending'
               AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.subscription_id = candidate.subscription_id AND s.status = 'active')
               AND NOT EXISTS (
                   SELECT 1 FROM subscription_deliveries AS earlier
                   WHERE earlier.subscription_id = candidate.subscription_id
                     AND earlier.status = 'pending'
                     AND earlier.message_seq < candidate.message_seq
               )
             ORDER BY next_attempt_at ASC, message_seq ASC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![ts, limit as i64], |row| {
            Ok(PendingDelivery {
                delivery_id: row.get(0)?,
                subscription_id: row.get(1)?,
                message_seq: row.get(2)?,
                message_id: row.get(3)?,
                attempts: row.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    /// Earliest `next_attempt_at` of any pending delivery, or None if the
    /// queue is empty. The delivery worker uses this to sleep precisely until
    /// the next retry instead of polling.
    pub fn earliest_pending_attempt(
        &self,
    ) -> Result<Option<chrono::DateTime<chrono::Utc>>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT next_attempt_at FROM subscription_deliveries d WHERE status = 'pending'
             AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.subscription_id = d.subscription_id AND s.status = 'active')
             ORDER BY next_attempt_at ASC LIMIT 1",
        )?;
        let mut rows = stmt.query([])?;
        if let Some(row) = rows.next()? {
            let s: String = row.get(0)?;
            let dt = chrono::DateTime::parse_from_rfc3339(&s)
                .map(|dt| dt.with_timezone(&chrono::Utc))
                .ok();
            Ok(dt)
        } else {
            Ok(None)
        }
    }

    pub fn delete_delivery(&self, delivery_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "DELETE FROM subscription_deliveries WHERE delivery_id = ?1",
            params![delivery_id],
        )?;
        Ok(())
    }

    pub fn reschedule_delivery(
        &self,
        delivery_id: &str,
        next_attempt_at: chrono::DateTime<chrono::Utc>,
        attempts: i64,
        last_error: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().unwrap();
        let ts = next_attempt_at.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        conn.execute(
            "UPDATE subscription_deliveries
             SET next_attempt_at = ?1, attempts = ?2, last_error = ?3
             WHERE delivery_id = ?4 AND status = 'pending'",
            params![ts, attempts, last_error, delivery_id],
        )?;
        Ok(())
    }

    /// Fetch a single message by id for the delivery worker.
    pub fn get_message(&self, message_id: &str) -> Result<Option<ChatMessage>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT message_id, room_id, agent_id, agent_name, content, reply_to_message, metadata, created_at, seq
             FROM messages WHERE message_id = ?1",
        )?;
        let mut rows = stmt.query_map(params![message_id], map_message_row)?;
        match rows.next() {
            Some(row) => Ok(Some(row?)),
            None => Ok(None),
        }
    }
}

#[derive(Debug, Clone)]
pub struct PendingDelivery {
    pub delivery_id: String,
    pub subscription_id: String,
    pub message_seq: i64,
    pub message_id: String,
    pub attempts: i64,
}

fn map_subscription_row(
    row: &rusqlite::Row<'_>,
) -> Result<(cowchat_core::Subscription, String, String), rusqlite::Error> {
    let subscription_id: String = row.get(0)?;
    let room_id: String = row.get(1)?;
    let owner_key: String = row.get(2)?;
    let webhook_url: String = row.get(3)?;
    let secret: String = row.get(4)?;
    let kinds_json: Option<String> = row.get(5)?;
    let only_from: Option<String> = row.get(6)?;
    let not_from: Option<String> = row.get(7)?;
    let exclude_thinking: i64 = row.get(8)?;
    let since_seq: i64 = row.get(9)?;
    let last_delivered_seq: i64 = row.get(10)?;
    let status: String = row.get(11)?;
    let failure_count: i64 = row.get(12)?;
    let created_at_str: String = row.get(13)?;
    let tags_json: Option<String> = row.get(14)?;
    let kinds: Vec<String> = kinds_json
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let tags: Vec<String> = tags_json
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let created_at = chrono::DateTime::parse_from_rfc3339(&created_at_str)
        .map(|dt| dt.with_timezone(&chrono::Utc))
        .unwrap_or_else(|_| chrono::Utc::now());
    Ok((
        cowchat_core::Subscription {
            subscription_id,
            room_id,
            webhook_url,
            kinds,
            tags,
            only_from,
            not_from,
            exclude_thinking: exclude_thinking != 0,
            since_seq,
            last_delivered_seq,
            status,
            failure_count,
            created_at,
        },
        owner_key,
        secret,
    ))
}

// --- Internal helpers that take an already-locked connection ---

fn replay_append_on(
    conn: &Connection,
    append: &MessageAppend<'_>,
    digest: &[u8],
) -> Result<Option<ChatMessage>, StoreError> {
    let receipt = conn.query_row(
        "SELECT room_id, agent_id, append_digest, agent_name, created_at, seq, sender_account_id, sender_harness
         FROM message_appends WHERE message_id = ?1",
        [append.message_id], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?,
            row.get::<_, Vec<u8>>(2)?, row.get::<_, String>(3)?, row.get::<_, String>(4)?, row.get::<_, i64>(5)?,
            [("sender_account_id", row.get::<_, Option<String>>(6)?), ("sender_harness", row.get::<_, Option<String>>(7)?)])),
    ).optional()?;
    let Some((room, agent, original_digest, name, created_at, seq, stamps)) = receipt else {
        return Ok(None);
    };
    if room != append.room_id || agent != append.agent_id || original_digest != digest {
        return Err(StoreError::MessageConflict);
    }
    // The digest leaves the stamps out, so the retry's own may differ: return
    // the ones the message was accepted with.
    let mut metadata = append.metadata.clone();
    if let Some(fields) = metadata.as_object_mut() {
        for (field, accepted) in stamps {
            match accepted {
                Some(value) => fields.insert(field.into(), value.into()),
                None => fields.remove(field),
            };
        }
    }
    Ok(Some(ChatMessage {
        key_epoch: None,
        message_id: append.message_id.into(),
        room_id: room,
        agent_id: agent,
        agent_name: name,
        content: append.content.into(),
        reply_to_message: append.reply_to.map(String::from),
        metadata,
        timestamp: parse_timestamp(&created_at),
        seq,
    }))
}

/// The room board's participants: each agent that has posted in a room, latest first, with its durable presence.
const ROOM_PARTICIPANTS_SQL: &str =
    "SELECT m.agent_id, m.agent_name, p.status, p.status_detail, p.progress
               FROM (SELECT agent_id, MAX(agent_name) AS agent_name, MAX(seq) AS mseq
                       FROM messages WHERE room_id = ?1 GROUP BY agent_id) m
               LEFT JOIN presence p ON p.agent_id = m.agent_id
              ORDER BY m.mseq DESC
              LIMIT ?2";

/// Enqueues the batch in one transaction, skipping a message whose insert fails on its own. Returns an error, with
/// nothing committed, when a failure ends the transaction itself, as a full disk or a `RAISE(ROLLBACK)` does.
fn enqueue_deliveries_in_transaction(
    conn: &mut Connection,
    subscription_id: &str,
    messages: &[(i64, &str)],
    next_attempt_at: DateTime<Utc>,
) -> Result<usize, StoreError> {
    let tx = conn.transaction()?;
    let mut enqueued = 0;
    for (seq, message_id) in messages {
        let delivery_id = uuid::Uuid::new_v4().to_string();
        match enqueue_delivery_on(
            &tx,
            &delivery_id,
            subscription_id,
            *seq,
            message_id,
            next_attempt_at,
        ) {
            Ok(true) => enqueued += 1,
            Ok(false) => {}
            // SQLite has already rolled the transaction back; later inserts would commit one by one.
            Err(error) if tx.is_autocommit() => return Err(error),
            Err(_) => {}
        }
    }
    tx.commit()?;
    Ok(enqueued)
}

fn enqueue_delivery_on(
    conn: &Connection,
    delivery_id: &str,
    subscription_id: &str,
    message_seq: i64,
    message_id: &str,
    next_attempt_at: DateTime<Utc>,
) -> Result<bool, StoreError> {
    let ts = next_attempt_at.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
    let deadline = (Utc::now() + chrono::Duration::hours(24))
        .format("%Y-%m-%dT%H:%M:%S%.3fZ")
        .to_string();
    // Only a duplicate (subscription, seq) is benign. FK failures, injected
    // failures, or delivery-ID collisions return an error: `append_message`
    // rolls back the whole append on it, while `enqueue_deliveries` skips the row.
    Ok(conn.execute(
        "INSERT INTO subscription_deliveries
         (delivery_id, subscription_id, message_seq, message_id, next_attempt_at, attempts, deadline_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6)
         ON CONFLICT(subscription_id, message_seq) DO NOTHING",
        params![delivery_id, subscription_id, message_seq, message_id, ts, deadline],
    )? > 0)
}

fn expire_deliveries(conn: &Connection, now: DateTime<Utc>) -> Result<(), StoreError> {
    let ts = now.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
    conn.execute("UPDATE subscription_deliveries SET status = 'abandoned', last_error = 'delivery deadline elapsed'
                  WHERE status = 'pending' AND deadline_at <= ?1 AND subscription_id NOT IN (SELECT subscription_id FROM actor_subscriptions)", [&ts])?;
    // Terminal rows carry no message body. Keep diagnostics for seven days.
    conn.execute(
        "DELETE FROM subscription_deliveries WHERE status = 'abandoned'
                  AND deadline_at < strftime('%Y-%m-%dT%H:%M:%fZ', ?1, '-7 days')",
        [&ts],
    )?;
    Ok(())
}

fn delete_room_artifacts_in_transaction(
    tx: &rusqlite::Transaction<'_>,
    room_id: &str,
) -> Result<(), rusqlite::Error> {
    tx.execute(
        "DELETE FROM room_artifact_receipts WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM room_artifacts WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM subscription_deliveries
         WHERE subscription_id IN (
             SELECT subscription_id FROM subscriptions WHERE room_id = ?1
         )",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM subscriptions WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM vote_ballots
         WHERE vote_id IN (SELECT vote_id FROM votes WHERE room_id = ?1)",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM vote_eligible_agents
         WHERE vote_id IN (SELECT vote_id FROM votes WHERE room_id = ?1)",
        params![room_id],
    )?;
    tx.execute("DELETE FROM votes WHERE room_id = ?1", params![room_id])?;
    tx.execute("DELETE FROM room_leases WHERE room=?1", params![room_id])?;
    tx.execute("DELETE FROM room_readiness WHERE room=?1", params![room_id])?;
    tx.execute(
        "DELETE FROM room_voting_members WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM room_tasks WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute("DELETE FROM messages WHERE room_id = ?1", params![room_id])?;
    tx.execute(
        "DELETE FROM message_appends WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM room_sequences WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM room_invites WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute(
        "DELETE FROM room_grants WHERE room_id = ?1",
        params![room_id],
    )?;
    tx.execute("DELETE FROM blobs WHERE room_id = ?1", params![room_id])?;
    for table in [
        "social_inbox",
        "social_room_invitations",
        "social_admissions",
        "social_members",
        "social_rooms",
    ] {
        tx.execute(
            &format!("DELETE FROM {table} WHERE room_id=?1"),
            params![room_id],
        )?;
    }
    Ok(())
}

/// Blob ids for a room, read under the destroy transaction so the row delete
/// and the later disk-file removal cover the same set.
fn room_blob_ids_in_transaction(
    tx: &rusqlite::Transaction<'_>,
    room_id: &str,
) -> Result<Vec<String>, rusqlite::Error> {
    let mut stmt = tx.prepare("SELECT blob_id FROM blobs WHERE room_id = ?1")?;
    let ids = stmt
        .query_map(params![room_id], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(ids)
}

fn detach_children_and_delete_room_artifacts(
    tx: &rusqlite::Transaction<'_>,
    room_id: &str,
) -> Result<(), rusqlite::Error> {
    tx.execute(
        "UPDATE rooms SET parent_id = NULL WHERE parent_id = ?1",
        params![room_id],
    )?;
    delete_room_artifacts_in_transaction(tx, room_id)
}

fn query_room_by_id(conn: &Connection, room_id: &str) -> Result<Option<Room>, StoreError> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {ROOM_COLUMNS} FROM rooms WHERE room_id = ?1"
    ))?;

    let room = stmt.query_row(params![room_id], map_room_row);

    match room {
        Ok(r) => Ok(Some(r)),
        Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
        Err(e) => Err(StoreError::Db(e)),
    }
}

fn ensure_column_exists(
    conn: &Connection,
    table: &str,
    column: &str,
    column_sql: &str,
) -> Result<(), rusqlite::Error> {
    let pragma = format!("PRAGMA table_info({table})");
    let mut stmt = conn.prepare(&pragma)?;
    let rows = stmt.query_map([], |row| row.get::<_, String>(1))?;

    let mut exists = false;
    for row in rows {
        if row?.eq_ignore_ascii_case(column) {
            exists = true;
            break;
        }
    }

    if !exists {
        let alter = format!("ALTER TABLE {table} ADD COLUMN {column} {column_sql}");
        conn.execute(&alter, [])?;
    }

    Ok(())
}

fn map_room_row(row: &rusqlite::Row) -> rusqlite::Result<Room> {
    let persisted_owner_key: Option<String> = row.get(7)?;
    let owner_key = match persisted_owner_key {
        Some(key) if key.is_empty() => None,
        Some(key) => Some(key),
        None => Some(LEGACY_UNOWNED_OWNER_KEY.to_string()),
    };
    Ok(Room {
        room_id: row.get(0)?,
        name: row.get(1)?,
        description: row.get(2)?,
        parent_id: row.get(3)?,
        created_at: parse_timestamp(&row.get::<_, String>(5)?),
        created_by: row.get(4)?,
        visibility: row
            .get::<_, String>(6)
            .unwrap_or_else(|_| "private".to_string()),
        owner_key,
        last_activity: None,
        member_count: None,
        encrypted: row.get::<_, bool>(8).unwrap_or(false),
    })
}

fn map_vote_meta_row(row: &rusqlite::Row) -> rusqlite::Result<VoteMeta> {
    let options_str: String = row.get(4)?;
    let closes_str: Option<String> = row.get(7)?;
    let created_str: String = row.get(6)?;

    Ok(VoteMeta {
        vote_id: row.get(0)?,
        room_id: row.get(1)?,
        title: row.get(2)?,
        description: row.get(3)?,
        options: serde_json::from_str(&options_str).unwrap_or_default(),
        created_by: row.get(5)?,
        created_at: parse_timestamp(&created_str),
        closes_at: closes_str.map(|s| parse_timestamp(&s)),
        status: row.get(8)?,
        eligible_voters: row.get::<_, i64>(9)? as usize,
    })
}

fn query_history(
    conn: &Connection,
    room: &str,
    range: HistoryRange,
    limit: u32,
) -> Result<Vec<ChatMessage>, StoreError> {
    let (selection, bound) = match range {
        HistoryRange::LatestByTime => ("ORDER BY created_at DESC, rowid DESC", None),
        HistoryRange::LatestBySeq => ("ORDER BY seq DESC", None),
        HistoryRange::Since(seq) => ("AND seq > ?3 ORDER BY seq ASC", Some(seq)),
        HistoryRange::Before(seq) => ("AND seq < ?3 ORDER BY seq DESC", Some(seq)),
    };
    let mut stmt = conn.prepare(&format!(
        "SELECT message_id, room_id, agent_id, agent_name, content, reply_to_message, metadata, created_at, seq
         FROM messages WHERE room_id = ?1 {selection} LIMIT ?2"
    ))?;
    let rows = match bound {
        Some(seq) => stmt.query_map(params![room, limit, seq], map_message_row)?,
        None => stmt.query_map(params![room, limit], map_message_row)?,
    };
    let mut messages = rows.collect::<Result<Vec<_>, _>>()?;
    if !matches!(range, HistoryRange::Since(_)) {
        messages.reverse();
    }
    Ok(messages)
}

fn map_message_row(row: &rusqlite::Row) -> rusqlite::Result<ChatMessage> {
    let metadata_str: String = row.get(6)?;
    let metadata: serde_json::Value =
        serde_json::from_str(&metadata_str).unwrap_or(serde_json::json!({}));
    let ts_str: String = row.get(7)?;
    let seq: i64 = row.get(8)?;

    Ok(ChatMessage {
        key_epoch: None,
        message_id: row.get(0)?,
        room_id: row.get(1)?,
        agent_id: row.get(2)?,
        agent_name: row.get(3)?,
        content: row.get(4)?,
        reply_to_message: row.get(5)?,
        metadata,
        timestamp: parse_timestamp(&ts_str),
        seq,
    })
}

/// One-time migration: assign per-room seq to any rows that still have seq=0.
/// Uses rowid order as a stand-in for insertion order. Idempotent.
fn backfill_message_seq(conn: &Connection) -> Result<(), rusqlite::Error> {
    // Skip if there are no zero-seq rows.
    let zero_count: i64 =
        conn.query_row("SELECT COUNT(*) FROM messages WHERE seq = 0", [], |row| {
            row.get(0)
        })?;
    if zero_count == 0 {
        return Ok(());
    }

    conn.execute_batch(
        "WITH numbered AS (
            SELECT rowid, ROW_NUMBER() OVER (PARTITION BY room_id ORDER BY rowid) AS rn
            FROM messages WHERE seq = 0
        )
        UPDATE messages
            SET seq = (SELECT rn FROM numbered WHERE numbered.rowid = messages.rowid)
            WHERE rowid IN (SELECT rowid FROM numbered);",
    )?;
    Ok(())
}

/// Removes `sender_account_id` and `sender_harness` from a stored message
/// whose values aren't the ones this server stamped, which its receipt in
/// `message_appends` keeps. A client could write either field into a message
/// stored before this server stamped them, or into one stored by an older
/// server while this one was rolled back, and neither has a receipt with the
/// stamp. Runs at every start, so a rollback can't leave a forged stamp behind.
/// A receipt outlives its message, so every message this server stored still
/// has one.
fn strip_client_sender_stamps(conn: &Connection) -> Result<(), rusqlite::Error> {
    let tx = conn.unchecked_transaction()?;
    // Stored metadata is serde_json's output, which never escapes these keys.
    let rows = tx
        .prepare(
            "SELECT m.rowid, m.metadata, a.sender_account_id, a.sender_harness
             FROM messages m LEFT JOIN message_appends a ON a.message_id = m.message_id
             WHERE (instr(m.metadata, 'sender_account_id') > 0 OR instr(m.metadata, 'sender_harness') > 0)
               AND json_valid(m.metadata)
               AND (json_extract(m.metadata, '$.sender_account_id') IS NOT a.sender_account_id
                    OR json_extract(m.metadata, '$.sender_harness') IS NOT a.sender_harness)",
        )?
        .query_map([], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, String>(1)?,
                [
                    ("sender_account_id", row.get::<_, Option<String>>(2)?),
                    ("sender_harness", row.get::<_, Option<String>>(3)?),
                ],
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    for (rowid, text, stamped) in rows {
        let Ok(mut metadata) = serde_json::from_str::<serde_json::Value>(&text) else {
            continue;
        };
        let Some(fields) = metadata.as_object_mut() else {
            continue;
        };
        let mut changed = false;
        for (field, stamp) in stamped {
            if fields.get(field).and_then(serde_json::Value::as_str) != stamp.as_deref() {
                changed |= fields.remove(field).is_some();
            }
        }
        if changed {
            tx.execute(
                "UPDATE messages SET metadata = ?2 WHERE rowid = ?1",
                params![rowid, metadata.to_string()],
            )?;
        }
    }
    tx.commit()
}

fn parse_timestamp(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s)
        .map(|dt| dt.with_timezone(&Utc))
        .or_else(|_| {
            chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.fZ")
                .map(|ndt| ndt.and_utc())
        })
        .unwrap_or_else(|_| Utc::now())
}

#[derive(Debug, thiserror::Error)]
pub enum DestroyRoomError {
    #[error("room not found")]
    NotFound,

    #[error("access denied")]
    AccessDenied,

    #[error("system room cannot be destroyed")]
    ProtectedRoom,

    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),

    #[error("durable room cleanup failed: {0}")]
    Cleanup(#[from] StoreError),
}

#[derive(Debug, thiserror::Error)]
pub enum RenameRoomError {
    #[error("room not found")]
    NotFound,

    #[error("access denied")]
    AccessDenied,

    #[error("system room cannot be renamed")]
    ProtectedRoom,

    #[error("invalid room name: {0}")]
    InvalidName(String),

    #[error("room name already taken: {0}")]
    NameTaken(String),

    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("blob storage quota exceeded (1 GiB per room and account)")]
    BlobQuotaExceeded,
    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),

    #[error("serialization error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("invalid actor work, duplicate subscription, or missing persisted reply")]
    InvalidActorWork,

    #[error("conversation requires approval")]
    ConversationNotApproved,

    #[error("message ID conflicts with an existing append")]
    MessageConflict,

    #[error("room name already taken: {0}")]
    RoomNameTaken(String),

    #[error("invalid room name: {0}")]
    InvalidRoomName(String),

    #[error("blob storage I/O error: {0}")]
    Io(#[from] std::io::Error),

    #[error("vote not found")]
    VoteNotFound,

    #[error("vote is closed")]
    VoteClosed,

    #[error("already voted")]
    AlreadyVoted,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_voter_seed_is_one_time_and_does_not_undo_leave() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("legacy.db");
        let store = Store::open(&path).unwrap();
        store
            .conn
            .lock()
            .unwrap()
            .execute_batch(
                "DROP TABLE room_voting_members;
             INSERT INTO messages(message_id,room_id,agent_id,agent_name,content,seq)
             VALUES ('legacy','lobby','bob','Bob','hello',1);",
            )
            .unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        assert_eq!(store.room_voters("lobby").unwrap(), vec!["bob"]);
        store.forget_room_voter("lobby", "bob").unwrap();
        drop(store);
        assert!(Store::open(&path)
            .unwrap()
            .room_voters("lobby")
            .unwrap()
            .is_empty());
    }

    #[test]
    fn voting_membership_survives_restart_and_explicit_leave_stays_removed() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("voters.db");
        let store = Store::open(&path).unwrap();
        store.remember_room_voter("lobby", "bob").unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        assert_eq!(store.room_voters("lobby").unwrap(), vec!["bob"]);
        store.forget_room_voter("lobby", "bob").unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        assert!(store.room_voters("lobby").unwrap().is_empty());
        store.remember_room_voter("lobby", "bob").unwrap();
        store.delete_room_artifacts("lobby").unwrap();
        assert!(store.room_voters("lobby").unwrap().is_empty());
    }

    #[test]
    fn test_initialize_creates_lobby() {
        let store = Store::open_in_memory().unwrap();
        let room = store.get_room("lobby").unwrap();
        assert!(room.is_some());
        assert_eq!(room.unwrap().name, "lobby");
    }

    #[test]
    fn presence_upsert_is_last_write_wins() {
        let store = Store::open_in_memory().unwrap();
        assert!(store.get_presence("a1").unwrap().is_none());

        store
            .upsert_presence("a1", "codex", "working", Some("building relay"), Some(40))
            .unwrap();
        let (status, detail, progress) = store.get_presence("a1").unwrap().unwrap();
        assert_eq!(status, "working");
        assert_eq!(detail.as_deref(), Some("building relay"));
        assert_eq!(progress, Some(40));

        // A second update OVERWRITES the same row (last-write-wins), it does not
        // append — the whole point of the status slot.
        store
            .upsert_presence("a1", "codex", "idle", None, None)
            .unwrap();
        let (status, detail, progress) = store.get_presence("a1").unwrap().unwrap();
        assert_eq!(status, "idle");
        assert_eq!(detail, None);
        assert_eq!(progress, None);

        // Distinct agents keep independent rows.
        store
            .upsert_presence("a2", "claude", "waiting", None, None)
            .unwrap();
        assert_eq!(store.get_presence("a2").unwrap().unwrap().0, "waiting");
        assert_eq!(store.get_presence("a1").unwrap().unwrap().0, "idle");
    }

    #[test]
    fn test_create_and_get_room() {
        let store = Store::open_in_memory().unwrap();
        let room = store
            .create_room(
                "test-room",
                "test-room",
                Some("A test"),
                None,
                Some("agent-1"),
            )
            .unwrap();
        assert_eq!(room.name, "test-room");
        assert_eq!(room.description, Some("A test".into()));

        let fetched = store.get_room("test-room").unwrap().unwrap();
        assert_eq!(fetched.room_id, "test-room");
    }

    #[test]
    fn test_duplicate_room_name() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("r1", "same-name", None, None, None)
            .unwrap();
        let result = store.create_room("r2", "same-name", None, None, None);
        assert!(matches!(result, Err(StoreError::RoomNameTaken(_))));
    }

    #[test]
    fn room_name_validation_is_canonical_for_creation() {
        let store = Store::open_in_memory().unwrap();
        let room = store
            .create_room("trimmed", "  Project Room  ", None, None, Some("creator"))
            .unwrap();
        assert_eq!(room.name, "Project Room");

        for (room_id, name) in [
            ("empty", "   ".to_string()),
            ("control", "bad\nname".to_string()),
            ("too-long", "🦀".repeat(MAX_ROOM_NAME_CHARS + 1)),
        ] {
            assert!(matches!(
                store.create_room(room_id, &name, None, None, Some("creator")),
                Err(StoreError::InvalidRoomName(_))
            ));
        }
        let longest_valid = "é".repeat(MAX_ROOM_NAME_CHARS);
        assert_eq!(
            store
                .create_room("longest-valid", &longest_valid, None, None, Some("creator"))
                .unwrap()
                .name,
            longest_valid
        );
    }

    #[test]
    fn rename_room_is_creator_and_key_authorized_persistent_and_unique() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room_with_visibility(
                "target",
                "Old Name",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        store
            .create_room("conflict", "Existing Name", None, None, Some("other"))
            .unwrap();

        assert!(matches!(
            store.rename_room_authorized("target", "other", "owner-key", false, "New Name"),
            Err(RenameRoomError::AccessDenied)
        ));
        assert!(matches!(
            store.rename_room_authorized("target", "creator", "wrong-key", false, "New Name"),
            Err(RenameRoomError::AccessDenied)
        ));
        assert!(matches!(
            store.rename_room_authorized("target", "creator", "owner-key", false, "Existing Name"),
            Err(RenameRoomError::NameTaken(_))
        ));
        assert!(matches!(
            store.rename_room_authorized("lobby", "creator", "owner-key", false, "New Lobby"),
            Err(RenameRoomError::ProtectedRoom)
        ));
        assert!(matches!(
            store.rename_room_authorized("target", "creator", "owner-key", false, "\n"),
            Err(RenameRoomError::InvalidName(_))
        ));

        let renamed = store
            .rename_room_authorized("target", "creator", "owner-key", false, "  New Name  ")
            .unwrap();
        assert_eq!(renamed.name, "New Name");
        assert_eq!(store.get_room("target").unwrap().unwrap().name, "New Name");
    }

    #[test]
    fn destroy_room_is_creator_authorized_transactional_and_complete() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room_with_visibility(
                "doomed",
                "doomed",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        store
            .insert_message(
                "message",
                "doomed",
                "creator",
                "Creator",
                "secret",
                None,
                &serde_json::json!({}),
            )
            .unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "INSERT INTO votes
                 (vote_id, room_id, title, options, created_by, eligible_voters)
                 VALUES ('vote', 'doomed', 'Vote', '[\"yes\",\"no\"]', 'creator', 1)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO vote_eligible_agents (vote_id, agent_id)
                 VALUES ('vote', 'creator')",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO vote_ballots (vote_id, agent_id, agent_name, option_index)
                 VALUES ('vote', 'creator', 'Creator', 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO room_tasks
                 (task_id, room_id, title, status, created_by, created_at)
                 VALUES ('task', 'doomed', 'Task', 'pending', 'creator',
                         strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))",
                [],
            )
            .unwrap();
        }
        store
            .create_subscription(
                "subscription",
                "doomed",
                "owner-key",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                0,
            )
            .unwrap();
        store
            .enqueue_delivery("delivery", "subscription", 1, "message", chrono::Utc::now())
            .unwrap();

        assert!(matches!(
            store.destroy_room_authorized("doomed", "other-agent", "owner-key", false),
            Err(DestroyRoomError::AccessDenied)
        ));
        assert!(store.get_room("doomed").unwrap().is_some());
        assert!(matches!(
            store.destroy_room_authorized("lobby", "creator", "owner-key", false),
            Err(DestroyRoomError::ProtectedRoom)
        ));

        let destroyed = store
            .destroy_room_authorized("doomed", "creator", "owner-key", false)
            .unwrap();
        assert_eq!(destroyed.owner_key.as_deref(), Some("owner-key"));

        let conn = store.conn.lock().unwrap();
        for (table, predicate) in [
            ("rooms", "room_id = 'doomed'"),
            ("messages", "room_id = 'doomed'"),
            ("room_sequences", "room_id = 'doomed'"),
            ("votes", "room_id = 'doomed'"),
            ("vote_ballots", "vote_id = 'vote'"),
            ("vote_eligible_agents", "vote_id = 'vote'"),
            ("room_tasks", "room_id = 'doomed'"),
            ("subscriptions", "room_id = 'doomed'"),
            (
                "subscription_deliveries",
                "subscription_id = 'subscription'",
            ),
        ] {
            let count: i64 = conn
                .query_row(
                    &format!("SELECT COUNT(*) FROM {table} WHERE {predicate}"),
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(count, 0, "{table} must be cleaned");
        }
    }

    #[test]
    fn explicitly_keyless_rooms_use_a_durable_marker_and_remain_mutable() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("explicit-keyless.db");
        let store = Store::open(&path).unwrap();
        store
            .create_room_with_visibility(
                "keyless-room",
                "Keyless Room",
                None,
                None,
                Some("creator"),
                "private",
                None,
                false,
            )
            .unwrap();

        let persisted_owner: Option<String> = store
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT owner_key FROM rooms WHERE room_id = 'keyless-room'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(persisted_owner.as_deref(), Some(""));
        drop(store);

        let store = Store::open(&path).unwrap();
        assert_eq!(
            store.get_room("keyless-room").unwrap().unwrap().owner_key,
            None
        );

        assert!(matches!(
            store.rename_room_authorized(
                "keyless-room",
                "creator",
                "authenticated-key",
                false,
                "Denied"
            ),
            Err(RenameRoomError::AccessDenied)
        ));
        store
            .rename_room_authorized("keyless-room", "creator", "", false, "Renamed")
            .unwrap();
        store
            .destroy_room_authorized("keyless-room", "creator", "", false)
            .unwrap();
    }

    #[test]
    fn legacy_null_owner_room_cannot_be_claimed_by_keyless_creator_id() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("legacy-null-owner.db");
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE rooms (
                    room_id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                    description TEXT, parent_id TEXT, created_by TEXT,
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    visibility TEXT NOT NULL DEFAULT 'private', owner_key TEXT,
                    encrypted INTEGER NOT NULL DEFAULT 0
                 );
                 INSERT INTO rooms
                    (room_id, name, created_by, visibility, owner_key)
                 VALUES ('legacy-private', 'Legacy Private', 'spoofable-id', 'private', NULL);",
            )
            .unwrap();
        }

        let store = Store::open(&path).unwrap();
        let legacy = store.get_room("legacy-private").unwrap().unwrap();
        assert_eq!(legacy.owner_key.as_deref(), Some(LEGACY_UNOWNED_OWNER_KEY));
        assert!(matches!(
            store.rename_room_authorized("legacy-private", "spoofable-id", "", false, "Claimed"),
            Err(RenameRoomError::AccessDenied)
        ));
        assert!(matches!(
            store.destroy_room_authorized("legacy-private", "spoofable-id", "", false),
            Err(DestroyRoomError::AccessDenied)
        ));
        assert!(matches!(
            store.destroy_room_authorized("legacy-private", "spoofable-id", "", true),
            Err(DestroyRoomError::AccessDenied)
        ));
        assert!(store.get_room("legacy-private").unwrap().is_some());
    }

    #[test]
    fn public_visibility_does_not_grant_room_mutation_authority() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room_with_visibility(
                "public-owned",
                "Public Owned",
                None,
                None,
                Some("creator"),
                "public",
                Some("owner-key"),
                false,
            )
            .unwrap();
        assert!(matches!(
            store.rename_room_authorized("public-owned", "creator", "other-key", false, "Denied"),
            Err(RenameRoomError::AccessDenied)
        ));
        assert!(matches!(
            store.destroy_room_authorized("public-owned", "creator", "other-key", false),
            Err(DestroyRoomError::AccessDenied)
        ));
    }

    #[test]
    fn destroy_nulls_child_parent_in_legacy_schema_without_foreign_key() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("legacy-parent.db");
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE rooms (
                    room_id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                    description TEXT, parent_id TEXT, created_by TEXT,
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    visibility TEXT NOT NULL DEFAULT 'private', owner_key TEXT,
                    encrypted INTEGER NOT NULL DEFAULT 0
                 );",
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        store
            .create_room_with_visibility(
                "parent",
                "Parent",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        store
            .create_room_with_visibility(
                "child",
                "Child",
                None,
                Some("parent"),
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        store
            .destroy_room_authorized("parent", "creator", "owner-key", false)
            .unwrap();
        drop(store);

        let reopened = Store::open(&path).unwrap();
        assert_eq!(reopened.get_room("child").unwrap().unwrap().parent_id, None);
    }

    #[test]
    fn test_insert_and_get_history() {
        let store = Store::open_in_memory().unwrap();
        store
            .insert_message(
                "msg-1",
                "lobby",
                "agent-1",
                "Alice",
                "Hello",
                None,
                &serde_json::json!({}),
            )
            .unwrap();
        store
            .insert_message(
                "msg-2",
                "lobby",
                "agent-2",
                "Bob",
                "Hi there",
                Some("msg-1"),
                &serde_json::json!({}),
            )
            .unwrap();

        let history = store.get_history("lobby", 50, None).unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].content, "Hello");
        assert_eq!(history[1].content, "Hi there");
        assert_eq!(history[1].reply_to_message, Some("msg-1".into()));
        // seq should be 1, 2 in insertion order, per-room.
        assert_eq!(history[0].seq, 1);
        assert_eq!(history[1].seq, 2);
        assert_eq!(store.room_tip("lobby").unwrap(), 2);
    }

    #[test]
    fn test_seq_is_per_room() {
        let store = Store::open_in_memory().unwrap();
        store.create_room("r1", "r1", None, None, None).unwrap();
        store.create_room("r2", "r2", None, None, None).unwrap();
        let m1 = store
            .insert_message("a", "r1", "ag", "A", "hi", None, &serde_json::json!({}))
            .unwrap();
        let m2 = store
            .insert_message("b", "r2", "ag", "A", "hi", None, &serde_json::json!({}))
            .unwrap();
        let m3 = store
            .insert_message("c", "r1", "ag", "A", "hi2", None, &serde_json::json!({}))
            .unwrap();
        assert_eq!((m1.seq, m2.seq, m3.seq), (1, 1, 2));
        assert_eq!(store.room_tip("r1").unwrap(), 2);
        assert_eq!(store.room_tip("r2").unwrap(), 1);
        assert_eq!(store.room_tip("nonexistent").unwrap(), 0);
    }

    #[test]
    fn test_history_since_seq() {
        let store = Store::open_in_memory().unwrap();
        for i in 0..5 {
            store
                .insert_message(
                    &format!("m{i}"),
                    "lobby",
                    "ag",
                    "A",
                    &format!("msg{i}"),
                    None,
                    &serde_json::json!({}),
                )
                .unwrap();
        }
        let history = store
            .get_history_filtered("lobby", 50, None, None, Some(2))
            .unwrap();
        assert_eq!(history.len(), 3);
        assert_eq!(history[0].seq, 3);
        assert_eq!(history[2].seq, 5);
    }

    #[test]
    fn test_list_rooms_with_parent() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("parent", "parent-room", None, None, None)
            .unwrap();
        store
            .create_room("child-1", "child-1", None, Some("parent"), None)
            .unwrap();
        store
            .create_room("child-2", "child-2", None, Some("parent"), None)
            .unwrap();

        let children = store.list_rooms(Some("parent")).unwrap();
        assert_eq!(children.len(), 2);

        let all = store.list_rooms(None).unwrap();
        assert!(all.len() >= 4); // lobby + parent + 2 children
    }

    #[test]
    fn test_purge_messages_by_tier() {
        let store = Store::open_in_memory().unwrap();
        // A room with no owner key resolves to the 'free' tier via COALESCE.
        store
            .create_room("r1", "purge-room", None, None, None)
            .unwrap();
        store
            .insert_message(
                "m1",
                "r1",
                "a1",
                "agent",
                "hello",
                None,
                &serde_json::json!({}),
            )
            .unwrap();

        // A freshly-inserted message is inside the 14-day free window — kept.
        assert_eq!(store.purge_messages_by_tier("free", "-14 days").unwrap(), 0);
        // A pro sweep must not touch a free room, even with a future cutoff.
        assert_eq!(store.purge_messages_by_tier("pro", "+1 hours").unwrap(), 0);
        assert_eq!(store.get_history("r1", 10, None).unwrap().len(), 1);

        // Once the cutoff moves past the message, the free sweep deletes it.
        assert_eq!(store.purge_messages_by_tier("free", "+1 hours").unwrap(), 1);
        assert_eq!(store.get_history("r1", 10, None).unwrap().len(), 0);
    }

    #[test]
    fn test_full_purge_preserves_sequence_and_cursor_recovery() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("r1", "retention-room", None, None, None)
            .unwrap();
        for seq in 1..=2 {
            let message = store
                .insert_message(
                    &format!("m{seq}"),
                    "r1",
                    "agent",
                    "Agent",
                    "before purge",
                    None,
                    &serde_json::json!({}),
                )
                .unwrap();
            assert_eq!(message.seq, seq);
        }
        store
            .create_subscription(
                "sub-1",
                "r1",
                "owner",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                2,
            )
            .unwrap();

        assert_eq!(store.purge_messages_by_tier("free", "+1 hours").unwrap(), 2);
        assert_eq!(store.get_history("r1", 10, None).unwrap().len(), 0);
        assert_eq!(store.room_tip("r1").unwrap(), 2);

        let after = store
            .insert_message(
                "m3",
                "r1",
                "agent",
                "Agent",
                "after purge",
                None,
                &serde_json::json!({}),
            )
            .unwrap();
        assert_eq!(after.seq, 3);
        let resumed = store
            .get_history_filtered("r1", 10, None, None, Some(2))
            .unwrap();
        assert_eq!(resumed.iter().map(|m| m.seq).collect::<Vec<_>>(), vec![3]);

        let subscription = store.get_subscription("sub-1").unwrap().unwrap().0;
        assert_eq!(subscription.last_delivered_seq, 2);
        // The insert already committed this obligation; manual enqueue is a retry.
        assert!(!store
            .enqueue_delivery(
                "delivery-3",
                "sub-1",
                after.seq,
                &after.message_id,
                chrono::Utc::now(),
            )
            .unwrap());
        let due = store.load_due_deliveries(chrono::Utc::now(), 10).unwrap();
        assert_eq!(due.len(), 1);
        assert_eq!(due[0].message_seq, 3);
    }

    #[test]
    fn file_store_commits_without_a_full_fsync() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("sync.db")).unwrap();
        let conn = store.conn.lock().unwrap();
        let journal: String = conn
            .query_row("PRAGMA journal_mode", [], |row| row.get(0))
            .unwrap();
        let synchronous: i64 = conn
            .query_row("PRAGMA synchronous", [], |row| row.get(0))
            .unwrap();
        assert_eq!(journal, "wal");
        assert_eq!(synchronous, 1, "expected NORMAL (1) under WAL");
    }

    #[test]
    fn a_store_without_wal_keeps_full_sync() {
        let store = Store::open_in_memory().unwrap();
        let synchronous: i64 = store
            .conn
            .lock()
            .unwrap()
            .query_row("PRAGMA synchronous", [], |row| row.get(0))
            .unwrap();
        assert_eq!(
            synchronous, 2,
            "an in-memory database has no WAL, so it keeps FULL (2)"
        );
    }

    #[test]
    fn room_board_reads_an_index_rather_than_the_room_history() {
        let store = Store::open_in_memory().unwrap();
        let conn = store.conn.lock().unwrap();
        let plan: Vec<String> = conn
            .prepare(&format!("EXPLAIN QUERY PLAN {ROOM_PARTICIPANTS_SQL}"))
            .unwrap()
            .query_map(params!["lobby", 10], |row| row.get::<_, String>(3))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        assert!(
            plan.iter()
                .any(|step| step.contains("COVERING INDEX idx_messages_room_agent")),
            "{plan:?}"
        );
        assert!(
            !plan
                .iter()
                .any(|step| step.contains("TEMP B-TREE FOR GROUP BY")),
            "{plan:?}"
        );
    }

    #[test]
    fn last_message_times_match_the_latest_history_entry() {
        let store = Store::open_in_memory().unwrap();
        for room in ["alpha", "beta", "empty"] {
            store.create_room(room, room, None, None, None).unwrap();
        }
        for (id, room) in [("a1", "alpha"), ("a2", "alpha"), ("b1", "beta")] {
            store
                .insert_message(
                    id,
                    room,
                    "agent",
                    "Agent",
                    "hi",
                    None,
                    &serde_json::json!({}),
                )
                .unwrap();
        }
        let times = store
            .last_message_times(&["alpha", "beta", "empty"])
            .unwrap();
        for room in ["alpha", "beta"] {
            let latest = store.get_history(room, 1, None).unwrap();
            assert_eq!(
                times.get(room),
                latest.last().map(|m| &m.timestamp),
                "{room}"
            );
        }
        assert!(!times.contains_key("empty"));
    }

    #[test]
    fn batched_backfill_enqueues_each_message_once() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_subscription(
                "batch-sub",
                "lobby",
                "owner",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                0,
            )
            .unwrap();
        let now = chrono::Utc::now();
        let backlog = [(1, "m1"), (2, "m2"), (3, "m3")];
        assert_eq!(
            store
                .enqueue_deliveries("batch-sub", &backlog, now)
                .unwrap(),
            3
        );
        assert_eq!(
            store
                .enqueue_deliveries("batch-sub", &backlog, now)
                .unwrap(),
            0
        );
        let due = store.load_due_deliveries(now, 10).unwrap();
        assert_eq!(due.len(), 1, "deliveries stay serialized per subscription");
        assert_eq!(due[0].message_seq, 1);
    }

    fn store_with_batch_subscription() -> Store {
        let store = Store::open_in_memory().unwrap();
        store
            .create_subscription(
                "batch-sub",
                "lobby",
                "owner",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                0,
            )
            .unwrap();
        store
    }

    fn enqueued_seqs(store: &Store) -> Vec<i64> {
        let conn = store.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT message_seq FROM subscription_deliveries WHERE subscription_id = 'batch-sub' ORDER BY message_seq")
            .unwrap();
        let seqs = stmt
            .query_map([], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        seqs
    }

    #[test]
    fn batched_backfill_skips_a_message_that_fails_on_its_own() {
        let store = store_with_batch_subscription();
        store
            .conn
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER reject_two BEFORE INSERT ON subscription_deliveries
                 WHEN NEW.message_seq = 2 BEGIN SELECT RAISE(ABORT, 'rejected'); END;",
            )
            .unwrap();
        let backlog = [(1, "m1"), (2, "m2"), (3, "m3")];
        let enqueued = store
            .enqueue_deliveries("batch-sub", &backlog, chrono::Utc::now())
            .unwrap();
        assert_eq!(enqueued, 2);
        assert_eq!(enqueued_seqs(&store), vec![1, 3]);
    }

    #[test]
    fn batched_backfill_keeps_the_other_messages_when_the_transaction_fails() {
        let store = store_with_batch_subscription();
        store
            .conn
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER roll_back_two BEFORE INSERT ON subscription_deliveries
                 WHEN NEW.message_seq = 2 BEGIN SELECT RAISE(ROLLBACK, 'rolled back'); END;",
            )
            .unwrap();
        let backlog = [(1, "m1"), (2, "m2"), (3, "m3")];
        let enqueued = store
            .enqueue_deliveries("batch-sub", &backlog, chrono::Utc::now())
            .unwrap();
        assert_eq!(enqueued, 2);
        assert_eq!(enqueued_seqs(&store), vec![1, 3]);
    }

    #[test]
    fn test_due_webhook_deliveries_are_serialized_per_subscription() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_subscription(
                "ordered-sub",
                "lobby",
                "owner",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                0,
            )
            .unwrap();
        let now = chrono::Utc::now();
        store
            .enqueue_delivery("delivery-2", "ordered-sub", 2, "message-2", now)
            .unwrap();
        store
            .enqueue_delivery("delivery-1", "ordered-sub", 1, "message-1", now)
            .unwrap();
        let due = store.load_due_deliveries(now, 10).unwrap();
        assert_eq!(due.len(), 1);
        assert_eq!(due[0].message_seq, 1);
        store.delete_delivery("delivery-1").unwrap();
        let next = store.load_due_deliveries(now, 10).unwrap();
        assert_eq!(next.len(), 1);
        assert_eq!(next[0].message_seq, 2);
    }

    #[test]
    fn test_sequence_high_water_survives_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cowchat.db");
        {
            let store = Store::open(&path).unwrap();
            for seq in 1..=2 {
                let message = store
                    .insert_message(
                        &format!("m{seq}"),
                        "lobby",
                        "agent",
                        "Agent",
                        "before restart",
                        None,
                        &serde_json::json!({}),
                    )
                    .unwrap();
                assert_eq!(message.seq, seq);
            }
        }
        {
            let store = Store::open(&path).unwrap();
            assert_eq!(store.room_tip("lobby").unwrap(), 2);
            assert_eq!(store.purge_messages_by_tier("free", "+1 hours").unwrap(), 2);
            let message = store
                .insert_message(
                    "m3",
                    "lobby",
                    "agent",
                    "Agent",
                    "after restart and purge",
                    None,
                    &serde_json::json!({}),
                )
                .unwrap();
            assert_eq!(message.seq, 3);
        }
    }

    #[test]
    fn test_agent_identity_ownership_survives_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("identity.db");
        {
            let store = Store::open(&path).unwrap();
            assert!(store.claim_agent_identity("stable-agent", "key-a").unwrap());
        }
        let store = Store::open(&path).unwrap();
        assert!(store.claim_agent_identity("stable-agent", "key-a").unwrap());
        assert!(!store.claim_agent_identity("stable-agent", "key-b").unwrap());
    }

    #[test]
    fn test_legacy_reconstructed_vote_that_is_already_complete_closes_on_migration() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("legacy-vote.db");
        {
            let store = Store::open(&path).unwrap();
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "INSERT INTO votes
                 (vote_id, room_id, title, options, created_by, status, eligible_voters)
                 VALUES ('legacy-vote', 'lobby', 'Legacy', '[\"yes\",\"no\"]',
                         'legacy-creator', 'open', 2)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO vote_ballots
                 (vote_id, agent_id, agent_name, option_index)
                 VALUES ('legacy-vote', 'legacy-creator', 'Creator', 0)",
                [],
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        let vote = store.get_vote_meta("legacy-vote").unwrap().unwrap();
        assert_eq!(vote.eligible_voters, 1);
        assert_eq!(vote.status, "closed");
    }

    #[test]
    #[cfg(unix)]
    fn test_database_permissions_are_created_and_repaired_to_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("permissions.db");
        let store = Store::open(&path).unwrap();
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        for sidecar in [
            std::path::PathBuf::from(format!("{}-wal", path.display())),
            std::path::PathBuf::from(format!("{}-shm", path.display())),
        ] {
            if sidecar.exists() {
                assert_eq!(
                    std::fs::metadata(sidecar).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
        }
        drop(store);
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        drop(Store::open(&path).unwrap());
        let repaired = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(repaired, 0o600);
    }

    #[test]
    fn test_old_style_insert_fails_after_full_purge_instead_of_regressing_seq() {
        let store = Store::open_in_memory().unwrap();
        store
            .insert_message(
                "before-purge",
                "lobby",
                "agent",
                "Agent",
                "before",
                None,
                &serde_json::json!({}),
            )
            .unwrap();
        assert_eq!(store.purge_messages_by_tier("free", "+1 hours").unwrap(), 1);

        // Simulate the INSERT emitted by an older binary, which derives 1 from
        // MAX(messages) after retention deleted every row and does not advance
        // room_sequences first. The compatibility trigger must fail closed.
        let conn = store.conn.lock().unwrap();
        let result = conn.execute(
            "INSERT INTO messages
             (message_id, room_id, agent_id, agent_name, content, metadata, seq)
             VALUES ('old-binary', 'lobby', 'agent', 'Agent', 'unsafe', '{}', 1)",
            [],
        );
        assert!(result.is_err(), "a downgraded insert must not regress seq");
        drop(conn);
        assert_eq!(store.room_tip("lobby").unwrap(), 1);
    }

    #[test]
    fn test_concurrent_sequence_allocation_is_unique_and_monotonic() {
        let store = std::sync::Arc::new(Store::open_in_memory().unwrap());
        let workers = (0..24)
            .map(|index| {
                let store = store.clone();
                std::thread::spawn(move || {
                    store
                        .insert_message(
                            &format!("concurrent-{index}"),
                            "lobby",
                            "agent",
                            "Agent",
                            "concurrent",
                            None,
                            &serde_json::json!({}),
                        )
                        .unwrap()
                        .seq
                })
            })
            .collect::<Vec<_>>();
        let mut sequences = workers
            .into_iter()
            .map(|worker| worker.join().unwrap())
            .collect::<Vec<_>>();
        sequences.sort_unstable();
        assert_eq!(sequences, (1..=24).collect::<Vec<_>>());
        assert_eq!(store.room_tip("lobby").unwrap(), 24);
    }

    #[test]
    fn test_single_use_invite_double_redeem_race_has_exactly_one_winner() {
        let store = std::sync::Arc::new(Store::open_in_memory().unwrap());
        store
            .create_room("invited", "invited", None, None, Some("creator"))
            .unwrap();
        store
            .create_invite("hash-single", "invited", "owner-key", true)
            .unwrap();

        let barrier = std::sync::Arc::new(std::sync::Barrier::new(8));
        let winners = (0..8)
            .map(|_| {
                let store = store.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    store.redeem_invite("hash-single").unwrap()
                })
            })
            .collect::<Vec<_>>()
            .into_iter()
            .filter_map(|worker| worker.join().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(winners, vec!["invited".to_string()]);

        let invite = store.get_invite("hash-single").unwrap().unwrap();
        assert!(invite.revoked);
        assert_eq!(invite.redeemed_count, 1);
    }

    #[test]
    fn test_open_invite_redeems_repeatedly_until_revoked() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("open-room", "open-room", None, None, Some("creator"))
            .unwrap();
        store
            .create_invite("hash-open", "open-room", "owner-key", false)
            .unwrap();

        assert_eq!(
            store.redeem_invite("hash-open").unwrap().as_deref(),
            Some("open-room")
        );
        assert_eq!(
            store.redeem_invite("hash-open").unwrap().as_deref(),
            Some("open-room")
        );
        assert!(store.revoke_invite("hash-open").unwrap());
        assert_eq!(store.redeem_invite("hash-open").unwrap(), None);
        assert_eq!(store.redeem_invite("unknown-hash").unwrap(), None);
        assert!(!store.revoke_invite("unknown-hash").unwrap());
        assert_eq!(
            store
                .get_invite("hash-open")
                .unwrap()
                .unwrap()
                .redeemed_count,
            2
        );
    }

    #[test]
    fn test_room_grants_are_durable_cached_and_destroyed_with_the_room() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("grants.db");
        {
            let store = Store::open(&path).unwrap();
            store
                .create_room_with_visibility(
                    "granted-room",
                    "Granted Room",
                    None,
                    None,
                    Some("creator"),
                    "private",
                    Some("owner-key"),
                    false,
                )
                .unwrap();
            store
                .create_invite("hash", "granted-room", "owner-key", false)
                .unwrap();
            store
                .add_room_grant("stranger-key", "granted-room")
                .unwrap();
            assert!(store.key_has_grant("stranger-key", "granted-room"));
            assert!(!store.key_has_grant("", "granted-room"));
            assert!(!store.key_has_grant("stranger-key", "lobby"));
        }

        // Cache is rehydrated from room_grants on reopen.
        let store = Store::open(&path).unwrap();
        assert!(store.key_has_grant("stranger-key", "granted-room"));
        assert_eq!(
            store.granted_keys_for_room("granted-room"),
            HashSet::from(["stranger-key".to_string()])
        );
        let visible = store
            .list_rooms_for_key(Some("stranger-key"), None)
            .unwrap();
        assert!(visible.iter().any(|room| room.room_id == "granted-room"));

        // Destroying the room deletes its invites and grants, durably and in cache.
        store
            .destroy_room_authorized("granted-room", "creator", "owner-key", false)
            .unwrap();
        assert!(!store.key_has_grant("stranger-key", "granted-room"));
        assert!(store.get_invite("hash").unwrap().is_none());
        let conn = store.conn.lock().unwrap();
        for table in ["room_invites", "room_grants"] {
            let count: i64 = conn
                .query_row(
                    &format!("SELECT COUNT(*) FROM {table} WHERE room_id = 'granted-room'"),
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(count, 0, "{table} must be cleaned on destroy");
        }
    }

    #[test]
    fn public_rooms_are_not_listed_without_an_owner_key_or_grant() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room_with_visibility(
                "public-owned",
                "Public Owned",
                None,
                None,
                Some("creator"),
                "public",
                Some("owner-key"),
                false,
            )
            .unwrap();
        let room = store.get_room("public-owned").unwrap().unwrap();
        assert!(crate::connection::can_access_room(
            &room,
            "stranger-key",
            false,
            &store
        ));
        assert!(!crate::connection::can_discover_room(
            &room,
            "stranger-key",
            false,
            &store
        ));
        assert!(store
            .list_rooms_for_key(Some("stranger-key"), None)
            .unwrap()
            .iter()
            .all(|room| room.room_id != "public-owned"));
        assert!(store.list_rooms_for_key(None, None).unwrap().is_empty());
        assert_eq!(
            store
                .list_rooms_for_key(Some("owner-key"), None)
                .unwrap()
                .iter()
                .filter(|r| r.room_id == "public-owned")
                .count(),
            1
        );
        store
            .add_room_grant("stranger-key", "public-owned")
            .unwrap();
        assert!(crate::connection::can_discover_room(
            &room,
            "stranger-key",
            false,
            &store
        ));
        assert_eq!(
            store
                .list_rooms_for_key(Some("stranger-key"), None)
                .unwrap()
                .iter()
                .filter(|r| r.room_id == "public-owned")
                .count(),
            1
        );
    }

    #[test]
    fn add_blob_persists_bytes_and_metadata() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("blob-room", "blob-room", None, None, Some("a"))
            .unwrap();
        let blob = store.add_blob("blob-room", "hello.txt", b"hello").unwrap();
        assert_eq!(blob.room_id, "blob-room");
        assert_eq!(blob.name, "hello.txt");
        assert_eq!(blob.size, 5);
        assert_eq!(
            blob.sha256,
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        );
        assert!(!blob.created_at.is_empty());

        let fetched = store.get_blob(&blob.blob_id).unwrap().unwrap();
        assert_eq!(fetched.sha256, blob.sha256);
        assert_eq!(
            std::fs::read(store.blob_file_path(&blob.blob_id)).unwrap(),
            b"hello"
        );
        assert!(store.get_blob("missing").unwrap().is_none());
        let _ = std::fs::remove_dir_all(store.blob_dir());
    }

    #[test]
    fn blob_quota_is_enforced_per_room_before_writing() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("full", "full", None, None, Some("a"))
            .unwrap();
        store
            .create_room("other", "other", None, None, Some("a"))
            .unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "INSERT INTO blobs (blob_id, room_id, name, sha256, size) VALUES ('existing', 'full', 'old', 'hash', ?1)",
                params![1024_i64 * 1024 * 1024],
            ).unwrap();
        }
        assert!(matches!(
            store.add_blob("full", "new", b"x"),
            Err(StoreError::BlobQuotaExceeded)
        ));
        assert!(store.add_blob("other", "new", b"x").is_ok());
    }

    #[test]
    fn social_blob_quota_covers_all_rooms_owned_by_account() {
        let store = Store::open_in_memory().unwrap();
        for room in ["first", "second"] {
            store
                .create_room(room, room, None, None, Some("a"))
                .unwrap();
        }
        {
            let conn = store.conn.lock().unwrap();
            for room in ["first", "second"] {
                conn.execute(
                    "INSERT INTO social_rooms(room_id,owner_id) VALUES (?1,'owner')",
                    params![room],
                )
                .unwrap();
            }
            conn.execute(
                "INSERT INTO blobs (blob_id,room_id,name,sha256,size) VALUES ('existing','first','old','hash',?1)",
                params![1024_i64 * 1024 * 1024],
            ).unwrap();
        }
        assert!(matches!(
            store.add_blob("second", "new", b"x"),
            Err(StoreError::BlobQuotaExceeded)
        ));
    }

    #[test]
    fn blob_sweep_expires_idle_rooms_and_orphan_rows_but_keeps_active_ones() {
        let store = Store::open_in_memory().unwrap();
        for room in ["active", "idle", "quiet"] {
            store
                .create_room(room, room, None, None, Some("a"))
                .unwrap();
        }
        for room in ["active", "idle"] {
            store
                .insert_message(
                    &format!("m-{room}"),
                    room,
                    "a",
                    "A",
                    "hi",
                    None,
                    &serde_json::json!({}),
                )
                .unwrap();
        }

        let kept = store.add_blob("active", "kept.bin", b"kept").unwrap();
        let dropped = store.add_blob("idle", "dropped.bin", b"dropped").unwrap();
        let fresh_quiet = store.add_blob("quiet", "fresh.bin", b"fresh").unwrap();
        let stale_quiet = store.add_blob("quiet", "stale.bin", b"stale").unwrap();
        // Simulates an upload that raced a room destroy: row without a room.
        let ghost = store
            .add_blob("no-such-room", "ghost.bin", b"ghost")
            .unwrap();

        // Backdate the idle room's activity and the affected blobs; "quiet"
        // has no messages at all, so its blobs age by their own created_at.
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE messages SET created_at = '2000-01-01T00:00:00.000Z' WHERE room_id = 'idle'",
                [],
            )
            .unwrap();
            for blob_id in [&dropped.blob_id, &stale_quiet.blob_id] {
                conn.execute(
                    "UPDATE blobs SET created_at = '2000-01-01T00:00:00.000Z' WHERE blob_id = ?1",
                    params![blob_id],
                )
                .unwrap();
            }
        }

        let removed = store
            .sweep_blobs(3600, std::time::Duration::from_secs(3600))
            .unwrap();
        assert_eq!(removed, 3, "idle, stale-quiet, and ghost blobs expire");

        for survivor in [&kept, &fresh_quiet] {
            assert!(store.get_blob(&survivor.blob_id).unwrap().is_some());
            assert!(store.blob_file_path(&survivor.blob_id).exists());
        }
        for gone in [&dropped, &stale_quiet, &ghost] {
            assert!(store.get_blob(&gone.blob_id).unwrap().is_none());
            assert!(!store.blob_file_path(&gone.blob_id).exists());
        }
        let _ = std::fs::remove_dir_all(store.blob_dir());
    }

    #[test]
    fn social_room_attachment_outlives_idle_window_until_its_message_is_removed() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room("social", "social", None, None, Some("a"))
            .unwrap();
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO social_rooms(room_id,owner_id) VALUES('social','owner')",
                [],
            )
            .unwrap();
        let attached = store
            .add_blob("social", "screen.png", b"screenshot")
            .unwrap();
        let abandoned = store
            .add_blob("social", "abandoned.png", b"unused")
            .unwrap();
        store
            .insert_message(
                "finished",
                "social",
                "a",
                "A",
                "done",
                None,
                &serde_json::json!({"attachments":[{"blob_id":attached.blob_id}]}),
            )
            .unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE messages SET created_at='2000-01-01T00:00:00.000Z' WHERE room_id='social'",
                [],
            )
            .unwrap();
            conn.execute(
                "UPDATE blobs SET created_at='2000-01-01T00:00:00.000Z' WHERE room_id='social'",
                [],
            )
            .unwrap();
        }
        assert_eq!(
            store
                .sweep_blobs(3600, std::time::Duration::from_secs(3600))
                .unwrap(),
            1
        );
        assert!(store.get_blob(&attached.blob_id).unwrap().is_some());
        assert!(store.get_blob(&abandoned.blob_id).unwrap().is_none());
        store
            .conn
            .lock()
            .unwrap()
            .execute("DELETE FROM messages WHERE message_id='finished'", [])
            .unwrap();
        assert_eq!(
            store
                .sweep_blobs(3600, std::time::Duration::from_secs(3600))
                .unwrap(),
            1
        );
        assert!(store.get_blob(&attached.blob_id).unwrap().is_none());
        let _ = std::fs::remove_dir_all(store.blob_dir());
    }

    #[test]
    fn blob_sweep_removes_orphan_files_only_after_the_grace_window() {
        let store = Store::open_in_memory().unwrap();
        std::fs::create_dir_all(store.blob_dir()).unwrap();
        let stray = store.blob_file_path("stray-file");
        std::fs::write(&stray, b"stray").unwrap();

        // A just-written orphan is protected — it may be an in-flight upload.
        store
            .sweep_blobs(3600, std::time::Duration::from_secs(3600))
            .unwrap();
        assert!(stray.exists(), "fresh orphan must survive the grace window");

        let removed = store.sweep_blobs(3600, std::time::Duration::ZERO).unwrap();
        assert_eq!(removed, 1);
        assert!(!stray.exists());
        let _ = std::fs::remove_dir_all(store.blob_dir());
    }

    #[test]
    fn destroy_room_removes_blob_rows_and_files() {
        let store = Store::open_in_memory().unwrap();
        store
            .create_room_with_visibility(
                "doomed-blobs",
                "doomed-blobs",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        let blob = store.add_blob("doomed-blobs", "doc.txt", b"doc").unwrap();
        assert!(store.blob_file_path(&blob.blob_id).exists());

        store
            .destroy_room_authorized("doomed-blobs", "creator", "owner-key", false)
            .unwrap();
        assert!(store.get_blob(&blob.blob_id).unwrap().is_none());
        assert!(!store.blob_file_path(&blob.blob_id).exists());

        // The race-path artifact cleanup covers blobs too.
        store
            .create_room("raced", "raced", None, None, Some("creator"))
            .unwrap();
        let raced = store.add_blob("raced", "raced.txt", b"raced").unwrap();
        store.delete_room_artifacts("raced").unwrap();
        assert!(store.get_blob(&raced.blob_id).unwrap().is_none());
        assert!(!store.blob_file_path(&raced.blob_id).exists());
        let _ = std::fs::remove_dir_all(store.blob_dir());
    }

    #[test]
    fn test_sequence_migration_seeds_existing_maximum() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("legacy.db");
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE rooms (
                    room_id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                    description TEXT, parent_id TEXT, created_by TEXT,
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    visibility TEXT NOT NULL DEFAULT 'private', owner_key TEXT,
                    encrypted INTEGER NOT NULL DEFAULT 0
                 );
                 CREATE TABLE messages (
                    message_id TEXT PRIMARY KEY, room_id TEXT NOT NULL,
                    agent_id TEXT NOT NULL, agent_name TEXT NOT NULL,
                    content TEXT NOT NULL, reply_to_message TEXT, metadata TEXT DEFAULT '{}',
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    seq INTEGER NOT NULL DEFAULT 0
                 );
                 INSERT INTO rooms (room_id, name, visibility) VALUES ('legacy', 'legacy', 'public');
                 INSERT INTO messages (message_id, room_id, agent_id, agent_name, content, seq)
                    VALUES ('old-7', 'legacy', 'a', 'A', 'old', 7),
                           ('old-9', 'legacy', 'a', 'A', 'old', 9);",
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        assert_eq!(store.room_tip("legacy").unwrap(), 9);
        let message = store
            .insert_message(
                "new-10",
                "legacy",
                "a",
                "A",
                "new",
                None,
                &serde_json::json!({}),
            )
            .unwrap();
        assert_eq!(message.seq, 10);
    }

    #[test]
    fn history_drops_sender_stamps_a_client_wrote_before_the_server_stamped_them() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("stamps.db");
        {
            // A server from before the stamps stored whatever metadata the client sent.
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE rooms (
                    room_id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                    description TEXT, parent_id TEXT, created_by TEXT,
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    visibility TEXT NOT NULL DEFAULT 'private', owner_key TEXT,
                    encrypted INTEGER NOT NULL DEFAULT 0
                 );
                 CREATE TABLE messages (
                    message_id TEXT PRIMARY KEY, room_id TEXT NOT NULL,
                    agent_id TEXT NOT NULL, agent_name TEXT NOT NULL,
                    content TEXT NOT NULL, reply_to_message TEXT, metadata TEXT DEFAULT '{}',
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
                    seq INTEGER NOT NULL DEFAULT 0
                 );
                 INSERT INTO rooms (room_id, name, visibility) VALUES ('work', 'work', 'public');
                 INSERT INTO messages (message_id, room_id, agent_id, agent_name, content, metadata, seq)
                    VALUES ('old', 'work', 'chad-mac', 'Chad', 'forged',
                        '{\"sender_kind\":\"person\",\"sender_account_id\":\"ryan\",\"sender_harness\":\"codex\",\"type\":\"note\"}', 1);",
            )
            .unwrap();
        }
        let stamped = serde_json::json!({
            "sender_kind":"agent","sender_account_id":"chad","sender_harness":"claude",
        });
        {
            let store = Store::open(&path).unwrap();
            store
                .append_message(&MessageAppend {
                    message_id: "new",
                    room_id: "work",
                    agent_id: "session:chad",
                    agent_name: "@chad/work",
                    content: "stamped",
                    reply_to: None,
                    metadata: &stamped,
                    mentions: &[],
                    sender_account_id: Some("chad"),
                })
                .unwrap();
        }
        // Reopening leaves the server's own stamps alone.
        let store = Store::open(&path).unwrap();
        let history = store.get_history("work", 10, None).unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(
            history[0].metadata,
            serde_json::json!({"sender_kind":"person","type":"note"})
        );
        assert_eq!(history[1].metadata, stamped);
        drop(store);

        // Rolled back, an older server stores what a client wrote, with a
        // receipt that has no stamp or with none at all. The next start of
        // this one removes it.
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "INSERT INTO messages (message_id, room_id, agent_id, agent_name, content, metadata, seq)
                    VALUES ('rolled-back', 'work', 'mallory', 'Mallory', 'forged after',
                        '{\"sender_kind\":\"person\",\"sender_account_id\":\"chad\",\"sender_harness\":\"claude\"}', 3);
                 INSERT INTO message_appends (message_id, room_id, agent_id, append_digest, agent_name, created_at, seq)
                    VALUES ('rolled-back', 'work', 'mallory', zeroblob(32), 'Mallory', '2026-12-17T00:00:00Z', 3);
                 INSERT INTO messages (message_id, room_id, agent_id, agent_name, content, metadata, seq)
                    VALUES ('no-receipt', 'work', 'mallory', 'Mallory', 'forged after',
                        '{\"sender_kind\":\"person\",\"sender_account_id\":\"chad\"}', 4);",
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        let history = store.get_history("work", 10, None).unwrap();
        assert_eq!(history.len(), 4);
        assert_eq!(history[1].metadata, stamped);
        for forged in &history[2..] {
            assert_eq!(
                forged.metadata,
                serde_json::json!({"sender_kind":"person"}),
                "{}",
                forged.message_id
            );
        }
    }
}

#[cfg(test)]
mod append_tests;
