//! A WebSocket is a notification that history may have changed. SQLite
//! records which intervals to fetch, never a token, sender or message body.
//! Only a successful, flushed read consumes a frozen interval.

use crate::{
    http,
    session::{self, BoundSession, SessionRecord},
    Cli,
};
use cowchat_client::CowchatClient;
use cowchat_core::{ChatMessage, FrameType};
use rusqlite::{params, Connection, OpenFlags, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, VecDeque},
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::broadcast;
use uuid::Uuid;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, clap::ValueEnum, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Mode {
    Mentions,
    Roundup,
    All,
}

#[derive(clap::Subcommand)]
pub(crate) enum Action {
    /// Keep or lower the rate. Only the owner can raise it.
    Set {
        mode: Mode,
        /// Roundup interval in minutes (15, 30 or 60). Defaults to 60.
        #[arg(long)]
        roundup_minutes: Option<u8>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Choice {
    mode: Mode,
    roundup_minutes: Option<u8>,
}

impl Choice {
    pub(crate) fn new(mode: Mode, minutes: Option<u8>) -> Result<Self> {
        let roundup_minutes = match (mode, minutes) {
            (Mode::Roundup, None) => Some(60),
            (Mode::Roundup, Some(15 | 30 | 60)) | (Mode::Mentions | Mode::All, None) => minutes,
            _ => return Err("use --roundup-minutes 15, 30 or 60 only with roundup".into()),
        };
        Ok(Self {
            mode,
            roundup_minutes,
        })
    }
}

#[derive(PartialEq, Eq)]
struct Access {
    rooms: BTreeMap<String, Option<i64>>,
    choice: Choice,
    wake: Value,
    supported: bool,
}

async fn access(record: &SessionRecord) -> Result<Access> {
    probe_access(record)
        .await?
        .ok_or_else(|| "the server returned no session wake setting".into())
}

/// Older servers list approved rooms without a wake setting. A recent
/// server can return a setting with supported=false between waiters.
async fn probe_access(record: &SessionRecord) -> Result<Option<Access>> {
    let mut body = session::session_rooms(&record.id, &record.url, &record.session_token).await?;
    let approved = body["rooms"].as_array().ok_or("missing approved rooms")?;
    if body["wake"].is_null() {
        return Ok(None);
    }
    let choice: Choice = serde_json::from_value(body["wake"].clone())?;
    if Choice::new(choice.mode, choice.roundup_minutes)? != choice {
        return Err("invalid saved roundup interval".into());
    }
    let mut rooms = BTreeMap::new();
    for room in approved {
        let id = room["room_id"]
            .as_str()
            .filter(|id| !id.is_empty())
            .ok_or("missing room ID")?;
        let admitted = match room.get("admitted_seq") {
            Some(Value::Null) => None,
            Some(n) => Some(n.as_i64().filter(|&n| n >= 0).ok_or("invalid admission")?),
            None => return Err("missing admission".into()),
        };
        if rooms.insert(id.to_owned(), admitted).is_some() {
            return Err("duplicate approved room".into());
        }
    }
    if !rooms.contains_key(&record.room_id) {
        return Err("the bound session's own room is not approved".into());
    }
    Ok(Some(Access {
        rooms,
        choice,
        wake: body["wake"].take(),
        supported: body["supported"].as_bool().ok_or("missing wake support")?,
    }))
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

// A loopback integration test kills the child at these boundaries. A bounded
// pause also lets the child finish if the test itself is interrupted.
fn test_pause(_record: &SessionRecord, _point: &str) {
    #[cfg(debug_assertions)]
    if minute_ms(_record) < 60_000
        && crate::env_non_empty("COWCHAT_TEST_WAKE_PAUSE").as_deref() == Some(_point)
    {
        eprintln!("paused at {_point}");
        std::thread::sleep(Duration::from_secs(10));
    }
}

fn minute_ms(_record: &SessionRecord) -> i64 {
    // The comparison runs a real server and CLI on loopback. Release builds
    // and hosted servers always use the real minute.
    #[cfg(debug_assertions)]
    if _record.url.starts_with("ws://127.0.0.1:") {
        if let Some(ms) = crate::env_non_empty("COWCHAT_TEST_MINUTE_MS")
            .and_then(|s| s.parse().ok())
            .filter(|ms| (100..=60_000).contains(ms))
        {
            return ms;
        }
    }
    60_000
}

#[derive(Default, Serialize, Deserialize)]
struct State {
    rooms: BTreeMap<String, Room>,
    last_roundup_ms: Option<i64>,
    deadline_ms: Option<i64>,
    unread: VecDeque<Batch>,
}

#[derive(Serialize, Deserialize)]
struct Room {
    admitted: Option<i64>,
    scanned: i64,
    pending: Option<Pending>,
}

#[derive(Serialize, Deserialize)]
struct Pending {
    first_ms: i64,
    after: i64,
    // The plain waiter advanced through these (exclusive, inclusive] intervals.
    skipped: Vec<(i64, i64)>,
}

#[derive(Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Message,
    Roundup,
}

#[derive(Serialize, Deserialize)]
struct Batch {
    id: Uuid,
    kind: Kind,
    ranges: BTreeMap<String, Range>,
    #[serde(default)]
    announcements: u64,
    retry_at_ms: Option<i64>,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
enum Rule {
    Immediate,
    Ordinary,
    // Before this boundary we have already delivered any mentions.
    All { previous_scan: i64 },
}

#[derive(Serialize, Deserialize)]
struct Range {
    after: i64,
    through: i64,
    skipped: Vec<(i64, i64)>,
    rule: Rule,
    count: usize,
    // The per-room suffix follows display order even across a clock rollback.
    position: Option<(i64, i64)>,
}

impl Range {
    fn eligible(&self, record: &SessionRecord, message: &ChatMessage) -> bool {
        let seq = message.seq;
        if seq <= self.after
            || seq > self.through
            || message.agent_id == record.id
            || matches!(
                message.metadata["type"].as_str(),
                Some("thinking" | "system")
            )
            || self
                .position
                .is_some_and(|pos| (message.timestamp.timestamp_millis(), seq) <= pos)
        {
            return false;
        }
        let immediate = crate::wakes_on_mention(message, Some(&record.id), Some(&record.room_id));
        let ordinary = !immediate && message.room_id != record.room_id;
        match self.rule {
            Rule::Immediate => immediate,
            Rule::Ordinary => ordinary,
            Rule::All { previous_scan } => ordinary || (seq > previous_scan && immediate),
        }
    }

    /// Skip entire fallback intervals at the query boundary. A single
    /// room's frozen range may span several trips through the old waiter.
    async fn visit(
        &self,
        record: &SessionRecord,
        room: &str,
        mut visit: impl FnMut(ChatMessage),
    ) -> Result<()> {
        let mut after = self.after;
        for &(end, next) in self
            .skipped
            .iter()
            .chain([(self.through, self.through)].iter())
        {
            if after < end {
                session::visit_history(
                    record,
                    room,
                    Some(after),
                    usize::MAX,
                    Some(end),
                    &mut visit,
                )
                .await?;
            }
            after = next;
        }
        Ok(())
    }

    async fn count_matches(
        &self,
        record: &SessionRecord,
        room: &str,
        mut visit: impl FnMut(ChatMessage),
    ) -> Result<usize> {
        let mut count = 0;
        self.visit(record, room, |msg| {
            if self.eligible(record, &msg) {
                count += 1;
                visit(msg);
            }
        })
        .await?;
        Ok(count)
    }
}

impl Batch {
    fn notice(&self) -> Value {
        let count: usize = self.ranges.values().map(|r| r.count).sum();
        json!({"wake_id": self.id, "kind": self.kind, "count": count})
    }
}

impl Room {
    fn range(&self, through: i64, rule: Rule) -> Range {
        let pending = self
            .pending
            .as_ref()
            .filter(|_| !matches!(rule, Rule::Immediate));
        Range {
            after: pending.map_or(self.scanned, |p| p.after),
            skipped: pending.map(|p| p.skipped.clone()).unwrap_or_default(),
            through,
            rule,
            count: 0,
            position: None,
        }
    }

    fn import(&mut self, cursor: i64) {
        if cursor > self.scanned {
            if let Some(pending) = self.pending.as_mut() {
                pending.skipped.push((self.scanned, cursor));
            }
            self.scanned = cursor;
        }
    }
}

impl State {
    fn next_announcement(&self) -> Option<Uuid> {
        let now = now_ms();
        self.unread
            .iter()
            .find(|batch| batch.retry_at_ms.is_none_or(|due| now >= due))
            .map(|batch| batch.id)
    }

    fn reconcile(&mut self, access: &Access, minute: i64) {
        self.rooms
            .retain(|id, room| access.rooms.get(id) == Some(&room.admitted));
        for batch in &mut self.unread {
            batch.ranges.retain(|id, _| self.rooms.contains_key(id));
        }
        self.unread.retain(|batch| !batch.ranges.is_empty());
        if access.choice.mode == Mode::Mentions {
            for room in self.rooms.values_mut() {
                room.pending = None;
            }
        }
        self.schedule(access.choice, minute);
    }

    fn schedule(&mut self, choice: Choice, minute: i64) {
        self.deadline_ms = choice.roundup_minutes.and_then(|minutes| {
            let first = self
                .rooms
                .values()
                .filter_map(|r| r.pending.as_ref().map(|p| p.first_ms))
                .min()?;
            Some(first.max(self.last_roundup_ms.unwrap_or(first)) + i64::from(minutes) * minute)
        });
    }
}

// One transaction replaces a bounded description of the whole session.
// A reader holds BEGIN IMMEDIATE through the HTTP reads and stdout flush.
// The plain listener can read the last committed scan positions read-only.
struct Database {
    conn: Connection,
    _in_use: fs::File,
}

fn private_directory(path: &Path) -> Result<()> {
    let parent = path.parent().ok_or("missing wake directory")?;
    let metadata = fs::symlink_metadata(parent)?;
    if !metadata.is_dir() {
        return Err("wake directory must not be a symlink".into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.mode() & 0o777 != 0o700 || metadata.uid() != unsafe { libc::geteuid() } {
            return Err("wake directory must be private (0700)".into());
        }
    }
    Ok(())
}

impl Database {
    fn open(path: &Path, record: &SessionRecord) -> Result<Self> {
        private_directory(path)?;
        let mut options = fs::OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        }
        let mut lock = path.as_os_str().to_owned();
        lock.push(".use.lock");
        let file = options.open(lock)?;
        let meta = options.open(path)?.metadata()?;
        if !meta.is_file() {
            return Err("invalid wake file".into());
        }
        #[cfg(unix)]
        {
            use std::os::unix::{fs::MetadataExt, io::AsRawFd};
            if meta.mode() & 0o777 != 0o600
                || meta.nlink() != 1
                || meta.uid() != unsafe { libc::geteuid() }
            {
                return Err("wake file must be private (0600)".into());
            }
            // Pruning takes an exclusive lock. Use a separate inode because
            // flock on the database conflicts with SQLite's locks on macOS.
            if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } != 0 {
                return Err(io::Error::last_os_error().into());
            }
        }
        let conn = Connection::open_with_flags(
            path.parent()
                .unwrap()
                .canonicalize()?
                .join(path.file_name().ok_or("invalid wake file")?),
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        conn.busy_timeout(Duration::from_secs(60))?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS delivery (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            server TEXT NOT NULL, session_id TEXT NOT NULL, state TEXT NOT NULL
        )",
        )?;
        conn.execute(
            "INSERT OR IGNORE INTO delivery VALUES(1,?1,?2,?3)",
            params![
                record.url,
                record.id,
                serde_json::to_string(&State::default())?
            ],
        )?;
        let owned: bool = conn.query_row(
            "SELECT server=?1 AND session_id=?2 FROM delivery WHERE singleton=1",
            params![record.url, record.id],
            |row| row.get(0),
        )?;
        if !owned {
            return Err("wake file belongs to another server or session".into());
        }
        Ok(Self {
            conn,
            _in_use: file,
        })
    }

    fn begin(&mut self) -> Result<(Transaction<'_>, State)> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let state: String =
            tx.query_row("SELECT state FROM delivery WHERE singleton=1", [], |r| {
                r.get(0)
            })?;
        Ok((tx, serde_json::from_str(&state)?))
    }
}

fn commit(tx: Transaction<'_>, state: &State) -> Result<()> {
    tx.execute(
        "UPDATE delivery SET state=?1 WHERE singleton=1 AND state<>?1",
        [serde_json::to_string(state)?],
    )?;
    tx.commit()?;
    Ok(())
}

fn single_link_file(meta: &fs::Metadata) -> bool {
    #[cfg(unix)]
    if std::os::unix::fs::MetadataExt::nlink(meta) != 1 {
        return false;
    }
    meta.is_file()
}

/// An inherited path can confirm a Codex mapping, but cannot supply or
/// replace either file. Check this before opening the database or its locks.
fn codex_path(mapped: Option<&Path>, variable: &str, suffix: &str) -> Result<Option<PathBuf>> {
    if std::env::var_os(variable)
        .filter(|value| !value.is_empty())
        .is_some_and(|value| Some(Path::new(&value)) != mapped)
    {
        return Err(format!("{variable} and CODEX_SESSION_ID name different files").into());
    }
    let Some(path) = mapped else {
        return Ok(None);
    };
    let invalid = || format!("expected a {suffix} file in codex-sessions without links");
    if path.parent() != Some(session::codex_directory().as_path())
        || !path.to_str().is_some_and(|name| name.ends_with(suffix))
    {
        return Err(invalid().into());
    }
    match fs::symlink_metadata(path) {
        Ok(meta) if !single_link_file(&meta) => return Err(invalid().into()),
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error.into()),
        _ => {}
    }
    Ok(Some(path.to_owned()))
}

fn wake_file(bound: &BoundSession) -> Result<Option<PathBuf>> {
    match &bound.codex {
        Some(mapping) => codex_path(
            mapping.wake_file.as_deref(),
            "COWCHAT_WAKE_FILE",
            ".wake.sqlite",
        ),
        None => Ok(crate::env_non_empty("COWCHAT_WAKE_FILE").map(PathBuf::from)),
    }
}

fn print_line(out: &mut impl Write, text: &str) -> Result<()> {
    writeln!(out, "{text}")?;
    out.flush()?;
    Ok(())
}

pub(crate) async fn inspect(bound: &BoundSession, action: Option<&Action>) -> Result<()> {
    let record = &bound.record;
    if let Some(Action::Set {
        mode,
        roundup_minutes,
    }) = action
    {
        let choice = Choice::new(*mode, *roundup_minutes)?;
        let endpoint = session::http_url(
            &record.url,
            &format!("/social/v1/sessions/{}/wake", record.id),
        )?;
        let response = http::client(http::SHORT)?
            .put(endpoint)
            .header("x-cowchat-key", &record.session_token)
            .json(&choice)
            .send()
            .await?;
        if !response.status().is_success() {
            return Err(format!("setting session wake failed: {}", response.status()).into());
        }
        let saved: Value = response.json().await?;
        if serde_json::from_value::<Choice>(saved["wake"].clone())? != choice {
            return Err("the server did not confirm the requested wake choice".into());
        }
        return print_line(&mut io::stdout().lock(), &saved.to_string());
    }

    let file = wake_file(bound)?;
    let Some(access) = probe_access(record).await? else {
        eprintln!("Error: the server returned no session wake setting");
        std::process::exit(session::NO_WAKE_EXIT_CODE);
    };
    let mut state = State::default();
    if let Some(path) = file {
        let mut db = Database::open(&path, record)?;
        let (_tx, stored) = db.begin()?;
        state = stored;
    }
    state.reconcile(&access, minute_ms(record));
    let mut count = 0;
    for (id, room) in &state.rooms {
        if room.pending.is_some() {
            count += room
                .range(room.scanned, Rule::Ordinary)
                .count_matches(record, id, |_| {})
                .await?;
        }
    }
    let unread: Vec<_> = state.unread.iter().map(|batch| batch.id).collect();
    let status = json!({"wake": access.wake, "supported": access.supported,
        "pending_count": count, "deadline_ms": state.deadline_ms, "unread_ids": unread});
    print_line(&mut io::stdout().lock(), &status.to_string())
}

pub(crate) async fn read(bound: &BoundSession, id: Uuid) -> Result<()> {
    let record = &bound.record;
    let path = wake_file(bound)?.ok_or(if bound.codex.is_some() {
        "the Codex session mapping has no wake_file"
    } else {
        "session read --wake requires COWCHAT_WAKE_FILE"
    })?;
    let mut db = Database::open(&path, record)?;
    let (tx, mut state) = db.begin()?;
    if !state.unread.iter().any(|batch| batch.id == id) {
        return Err("wake is unknown or already read".into());
    }
    let mut before = access(record).await?;
    let (messages, expired) = loop {
        state.reconcile(&before, minute_ms(record));
        let Some(batch) = state.unread.iter_mut().find(|batch| batch.id == id) else {
            break (BTreeMap::new(), 0);
        };
        let mut page = BTreeMap::new();
        let mut counts = BTreeMap::new();
        for (room, range) in &batch.ranges {
            let found = range
                .count_matches(record, room, |msg| {
                    page.insert((msg.timestamp, msg.room_id.clone(), msg.seq), msg);
                    if page.len() > 20 {
                        page.pop_last();
                    }
                })
                .await;
            counts.insert(room.clone(), found);
        }
        // A revocation during pagination invalidates already fetched rows.
        // Retry only if a confirmed removal cuts down the frozen room set.
        let after = access(record).await?;
        if batch
            .ranges
            .keys()
            .any(|room| before.rooms.get(room) != after.rooms.get(room))
        {
            before = after;
            continue;
        }
        let mut expired = 0;
        for (room, count) in counts {
            let count = count?;
            let range = batch.ranges.get_mut(&room).ok_or("unexpected wake room")?;
            expired += range
                .count
                .checked_sub(count)
                .ok_or("wake history changed")?;
            range.count = count;
        }
        break (page, expired);
    };
    let mut remaining = 0;
    let mut output = String::new();
    let owner = session::owner(record).await;
    let conversations = if messages.is_empty() {
        BTreeMap::new()
    } else {
        let rooms = session::session_rooms(&record.id, &record.url, &record.session_token).await?;
        session::conversation_rooms(&rooms)
    };
    let mut noted = std::collections::BTreeSet::new();
    if let Some(batch) = state.unread.iter_mut().find(|batch| batch.id == id) {
        for message in messages.values() {
            if let Some(name) = conversations.get(&message.room_id) {
                if noted.insert(message.room_id.clone()) {
                    output.push_str(&session::conversation_note(&message.room_id, name));
                    output.push('\n');
                }
            }
            let range = batch
                .ranges
                .get_mut(&message.room_id)
                .ok_or("unexpected wake room")?;
            range.position = Some((message.timestamp.timestamp_millis(), message.seq));
            range.count -= 1;
            output.push_str(&session::session_line(message, owner));
            output.push('\n');
        }
        batch.ranges.retain(|_, range| range.count != 0);
        remaining = batch.ranges.values().map(|range| range.count).sum();
        // A successful page gives the remaining work a fresh set of attempts.
        // A failed flush or commit rolls this back with the read positions.
        batch.announcements = 0;
        batch.retry_at_ms = None;
    }
    state.unread.retain(|batch| !batch.ranges.is_empty());
    if expired > 0 {
        output.push_str(&format!("Expired: {expired}\n"));
    }
    output.push_str(&format!("Remaining: {remaining}"));
    test_pause(record, "before-read-flush");
    print_line(&mut io::stdout().lock(), &output)?;
    test_pause(record, "after-read-flush");
    commit(tx, &state)?;
    test_pause(record, "after-read-commit");
    Ok(())
}

fn fallback_path(path: &Path, bound: &BoundSession) -> Result<PathBuf> {
    if let Some(mapping) = &bound.codex {
        return codex_path(
            mapping.cursor.as_deref(),
            "COWCHAT_FALLBACK_CURSOR",
            ".cursor",
        )?
        .ok_or_else(|| "the Codex session mapping has no fallback cursor".into());
    }
    let parent = path.parent().ok_or("missing cursor directory")?;
    let cursor = match crate::env_non_empty("COWCHAT_FALLBACK_CURSOR") {
        Some(cursor) => PathBuf::from(cursor),
        None => {
            let stem = path
                .file_name()
                .and_then(|name| name.to_str())
                .ok_or("invalid wake filename")?;
            path.with_file_name(format!(
                "{}.cursor",
                stem.strip_suffix(".wake.sqlite").unwrap_or(stem)
            ))
        }
    };
    if cursor.parent() != Some(parent)
        || cursor.extension().is_none_or(|s| s != "cursor")
        || cursor == path
    {
        return Err("fallback cursor must be a separate .cursor in the wake directory".into());
    }
    Ok(cursor)
}

pub(crate) fn fallback_positions(path: &Path) -> Result<Option<BTreeMap<String, Value>>> {
    // The cursor may have been replaced since the waiter started.
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    #[cfg(not(unix))]
    if path.is_symlink() {
        return Err("invalid fallback cursor file".into());
    }
    match options.open(path) {
        Ok(file) if single_link_file(&file.metadata()?) => {
            Ok(Some(serde_json::from_reader(io::BufReader::new(file))?))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
        _ => Err("invalid fallback cursor file".into()),
    }
}

/// The previous Codex listener can keep updating its own file after the
/// hook copies it. Keep reading that file even after importing and removing
/// the copy. A replacement ID has its own stem and cannot inherit the old ID.
pub(crate) fn other_codex_cursor(cursor: &Path) -> Option<PathBuf> {
    if cursor.parent() != Some(session::codex_directory().as_path()) {
        return None;
    }
    let name = cursor.file_name()?.to_str()?;
    if name.ends_with(".cursor") {
        Some(cursor.with_extension("cursor.json"))
    } else if name.ends_with(".cursor.json") {
        Some(cursor.with_extension(""))
    } else {
        None
    }
}

/// Start at admission, including in the session's own room. The server
/// records zero there at registration, before the first waiter can connect.
/// Only this transition imports the plain waiter's cursor. A retry after
/// commit but before unlink is harmless because positions only increase.
async fn seed(
    db: &mut Database,
    client: &CowchatClient,
    record: &SessionRecord,
    approvals: &Access,
    cursor: &Path,
) -> Result<()> {
    let _lock = crate::lock_cursor(cursor)?;
    let positions = fallback_positions(cursor)?;
    let legacy = other_codex_cursor(cursor)
        .as_deref()
        .map(fallback_positions)
        .transpose()?
        .flatten();
    let (tx, mut state) = db.begin()?;
    state.reconcile(approvals, minute_ms(record));
    for (id, &admitted) in &approvals.rooms {
        let imported = positions
            .iter()
            .chain(&legacy)
            .filter_map(|saved| saved.get(id)?.as_i64())
            .filter(|&seq| seq >= admitted.unwrap_or(0))
            .max();
        if state
            .rooms
            .get(id)
            .is_some_and(|room| imported.is_none_or(|seq| seq <= room.scanned))
        {
            continue;
        }
        let tip = client.room_tip(id).await?;
        let imported = imported.filter(|&seq| seq <= tip);
        let room = state.rooms.entry(id.clone()).or_insert(Room {
            admitted,
            scanned: imported.or(admitted).unwrap_or(tip),
            pending: None,
        });
        if let Some(cursor) = imported {
            room.import(cursor);
        }
    }
    commit(tx, &state)?;
    if positions.is_some() {
        fs::remove_file(cursor)?;
    }
    Ok(())
}

async fn scan(
    db: &mut Database,
    client: &CowchatClient,
    record: &SessionRecord,
    approvals: &Access,
) -> Result<(Option<Uuid>, Option<i64>)> {
    let (tx, mut state) = db.begin()?;
    let minute = minute_ms(record);
    state.reconcile(approvals, minute);
    if let Some(id) = state.next_announcement() {
        return Ok((Some(id), None));
    }
    let choice = approvals.choice;
    let mut ranges = BTreeMap::new();
    let mut tips = BTreeMap::new();
    let mut advanced = false;
    let mut new_message = false;
    for id in state.rooms.keys() {
        tips.insert(id.clone(), client.room_tip(id).await?);
    }
    for (id, room) in &mut state.rooms {
        let tip = tips[id];
        if tip < room.scanned {
            return Err("room tip precedes the saved scan".into());
        }
        advanced |= tip > room.scanned;
        let rule = if choice.mode == Mode::All {
            Rule::All {
                previous_scan: room.scanned,
            }
        } else {
            Rule::Immediate
        };
        let mut range = room.range(tip, rule);
        if range.after < tip {
            let ordinary = room.range(tip, Rule::Ordinary);
            let mut count = 0;
            range
                .visit(record, id, |message| {
                    let eligible = range.eligible(record, &message);
                    let other = !eligible && ordinary.eligible(record, &message);
                    if message.seq > room.scanned && (eligible || other) {
                        new_message = true;
                    }
                    if eligible {
                        count += 1;
                    } else if choice.mode == Mode::Roundup && room.pending.is_none() && other {
                        room.pending = Some(Pending {
                            first_ms: message.timestamp.timestamp_millis(),
                            after: message.seq - 1,
                            skipped: Vec::new(),
                        });
                    }
                })
                .await?;
            range.count = count;
        }
        if range.count > 0 {
            ranges.insert(id.clone(), range);
        }
        if choice.mode == Mode::All {
            room.pending = None;
        }
        room.scanned = tip;
    }

    state.schedule(choice, minute);
    let mut kind = Kind::Message;
    // Immediate work takes precedence. Even an overdue roundup keeps its
    // original deadline while a mention is being handled.
    if ranges.is_empty() && state.deadline_ms.is_some_and(|due| due <= now_ms()) {
        kind = Kind::Roundup;
        for (id, room) in &mut state.rooms {
            if room.pending.is_none() {
                continue;
            }
            let mut range = room.range(room.scanned, Rule::Ordinary);
            range.count = range.count_matches(record, id, |_| {}).await?;
            if range.count > 0 {
                ranges.insert(id.clone(), range);
            }
            room.pending = None;
        }
        state.deadline_ms = None;
        if !ranges.is_empty() {
            state.last_roundup_ms = Some(now_ms());
        }
    }

    // A change racing the tip sample could also discard an ordinary post
    // under a stale mentions-only choice. Verify before advancing past it.
    if advanced || !ranges.is_empty() {
        let confirmed = access(record).await?;
        if confirmed.rooms != approvals.rooms || confirmed.choice != choice {
            // Reclassify the same history under the newly observed choice.
            return Ok((None, Some(now_ms())));
        }
    }
    // Each blocked ID gets one retry. Advancing the scan in this transaction
    // keeps subsequent starts from reusing the same arrival.
    if new_message {
        for batch in &mut state.unread {
            batch.retry_at_ms = None;
        }
    }
    let frozen = !ranges.is_empty();
    if frozen {
        state.unread.push_back(Batch {
            id: Uuid::new_v4(),
            kind,
            ranges,
            announcements: 0,
            retry_at_ms: None,
        });
        test_pause(record, "before-freeze-commit");
    }
    commit(tx, &state)?;
    if frozen {
        test_pause(record, "after-freeze-commit");
    }
    let deadline = state
        .unread
        .iter()
        .filter_map(|b| b.retry_at_ms)
        .chain(state.deadline_ms)
        .min();
    Ok((state.next_announcement(), deadline))
}

async fn listen(db: &mut Database, cli: &Cli, cursor: &Path) -> Result<Uuid> {
    let record = session::bound_session()?.record;
    let client = crate::connect(cli).await?;
    let mut events = client.subscribe();
    let mut approvals = access(&record).await?;
    seed(db, &client, &record, &approvals, cursor).await?;
    for id in approvals.rooms.keys() {
        client.join_room(id).await?;
    }
    client.set_presence("waiting", None, None).await?;
    let minute = Duration::from_millis(minute_ms(&record) as u64);
    session::send_heartbeat(&record.url, &record, json!({"wake_version": 1})).await?;
    let renew = async {
        loop {
            tokio::time::sleep(minute).await;
            session::send_heartbeat(&record.url, &record, json!({"wake_version": 1})).await?;
        }
    };
    let receive = async {
        loop {
            let (id, deadline) = scan(db, &client, &record, &approvals).await?;
            if let Some(id) = id {
                return Ok(id);
            }
            let refresh = minute / 2;
            let delay = deadline.map_or(refresh, |ms| {
                refresh.min(Duration::from_millis(
                    ms.saturating_sub(now_ms()).max(0) as u64
                ))
            });
            let timer = tokio::time::sleep(delay);
            tokio::pin!(timer);
            loop {
                tokio::select! {
                    _ = &mut timer => break,
                    event = events.recv() => match event {
                        Ok(event) if matches!(event.frame.frame_type, FrameType::RoomApproved | FrameType::MessageReceived) => break,
                        Ok(_) => continue,
                        Err(broadcast::error::RecvError::Lagged(_)) => break,
                        Err(broadcast::error::RecvError::Closed) => return Err("wake connection closed".into()),
                    }
                }
            }
            // The next approval snapshot and room tips cover this entire
            // burst. Leave events that arrive during those requests queued.
            for _ in 0..events.len().min(256) {
                match events.try_recv() {
                    Err(broadcast::error::TryRecvError::Closed) => {
                        return Err("wake connection closed".into())
                    }
                    Err(broadcast::error::TryRecvError::Empty) => break,
                    _ => {}
                }
            }
            let next = access(&record).await?;
            if next.rooms != approvals.rooms {
                seed(db, &client, &record, &next, cursor).await?;
                for (id, admitted) in &next.rooms {
                    if approvals.rooms.get(id) != Some(admitted) {
                        client.join_room(id).await?;
                    }
                }
            }
            approvals = next;
        }
    };
    tokio::select! {
        biased;
        result = renew => result,
        result = receive => result,
    }
}

/// A hook terminated by SIGKILL cannot stop its child. Don't leave that
/// waiter renewing the session or preventing a new listener from taking over.
pub(crate) async fn listener_exited() {
    #[cfg(unix)]
    if let Some(parent) =
        crate::env_non_empty("COWCHAT_LISTENER_PID").and_then(|pid| pid.parse::<libc::pid_t>().ok())
    {
        while unsafe { libc::getppid() } == parent {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        return;
    }
    std::future::pending().await
}

pub(crate) async fn wait(
    cli: &Cli,
    rooms: &[String],
    path: &Path,
    loop_: bool,
    timeout: u64,
    idle_timeout: u64,
) -> Result<()> {
    let bound = session::bound_session().map_err(|error| {
        if session::is_gone(error.as_ref()) {
            session::over(&error)
        } else {
            error
        }
    })?;
    let record = &bound.record;
    if rooms != [record.room_id.as_str()]
        || crate::resolve_agent_id(cli).as_ref() != Some(&record.id)
        || cli.url.as_ref() != Some(&record.url)
        || (cli.name != "cli" && cli.name != record.name)
    {
        return Err("--session-wake requires the bound session and its own room ID".into());
    }
    let file = wake_file(&bound)?.filter(|file| file == path).ok_or(
        "--session-wake requires --cursor-file to match COWCHAT_WAKE_FILE or the Codex mapping",
    )?;
    let path = file.as_path();
    let fallback = fallback_path(path, &bound)?;
    private_directory(path)?;
    let _lock = crate::lock_cursor(path)?;
    let mut db = Database::open(path, record)?;
    let run = async {
        let mut delay = 1;
        loop {
            match listen(&mut db, cli, &fallback).await {
                Ok(id) => {
                    // Serialize the announcement with readers. A concurrent
                    // read may have reduced the count or finished the batch.
                    let (tx, mut state) = db.begin()?;
                    let Some(batch) = state.unread.iter_mut().find(|b| b.id == id) else {
                        continue;
                    };
                    test_pause(record, "before-wait-flush");
                    print_line(&mut io::stdout().lock(), &batch.notice().to_string())?;
                    test_pause(record, "after-wait-flush");
                    batch.announcements += 1;
                    if batch.announcements >= 3 {
                        batch.retry_at_ms = Some(now_ms() + 60 * minute_ms(record));
                    }
                    return commit(tx, &state);
                }
                Err(error) if !loop_ => return Err(error),
                Err(error) => {
                    match crate::revive_session(cli).await {
                        Ok(true) => {
                            delay = 1;
                            continue;
                        }
                        Err(refused) if session::is_gone(refused.as_ref()) => {
                            return Err(session::over(&refused))
                        }
                        _ => {}
                    }
                    eprintln!("wake wait failed: {error}. Retrying in {delay}s");
                    tokio::time::sleep(Duration::from_secs(delay)).await;
                    delay = (delay * 2).min(30);
                }
            }
        }
    };
    let seconds = if loop_ { idle_timeout } else { timeout };
    tokio::select! {
        _ = listener_exited() => Ok(()),
        result = run => result,
        _ = tokio::time::sleep(Duration::from_secs(seconds)), if seconds != 0 => {
            std::process::exit(if loop_ { 2 } else { 1 });
        }
    }
}
