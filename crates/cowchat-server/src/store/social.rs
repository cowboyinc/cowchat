use super::Store;
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

mod conversations;
mod teams;

pub(crate) struct EndedConversation {
    pub room_id: String,
    pub people: Vec<String>,
    pub session_id: Option<String>,
}

pub const PREFIX: &str = "csoc_";
pub const GUEST_PREFIX: &str = "csoc_guest_";
pub const GUEST_INVITE_PREFIX: &str = "cguest_invite_";
pub const OWNER_PREFIX: &str = "\0cowchat:social:";

#[derive(Clone, Debug)]
pub struct Principal {
    pub account_id: String,
    pub agent_id: Option<String>,
    pub session_id: Option<String>,
    pub mint_only: bool,
}

pub enum OAuthIntent<'a> {
    SignIn,
    Link(&'a str),
    Verify(&'a str),
}

/// What `Store::social_inbox_mark` changes: whether rows are read, or that
/// they are done.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InboxChange {
    Read,
    Done,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionRoom {
    pub room_id: String,
    pub room_name: String,
    pub agent_name: String,
    pub session_token: Option<String>,
    pub wake: SessionWake,
    pub supported: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct SessionWake {
    pub mode: String,
    pub roundup_minutes: Option<i64>,
    pub set_by: Option<String>,
    pub set_at: Option<String>,
}

// A higher rank wakes more often. Validate the pair before comparing rates
// so that a missing or malformed interval never acts like a slower choice.
fn wake_rank(mode: &str, minutes: Option<i64>) -> anyhow::Result<u8> {
    match (mode, minutes) {
        ("mentions", None) => Ok(0),
        ("roundup", Some(60)) => Ok(1),
        ("roundup", Some(30)) => Ok(2),
        ("roundup", Some(15)) => Ok(3),
        ("all", None) => Ok(4),
        _ => anyhow::bail!("invalid wake choice"),
    }
}

fn wake_choice(body: &Value) -> anyhow::Result<(&str, Option<i64>, u8)> {
    let mode = string(body, "mode")?;
    let minutes = match &body["roundup_minutes"] {
        Value::Null => None,
        value => Some(
            value
                .as_i64()
                .ok_or_else(|| anyhow::anyhow!("invalid roundup minutes"))?,
        ),
    };
    Ok((mode, minutes, wake_rank(mode, minutes)?))
}

// All queries using these columns select live sessions. A versioned heartbeat
// records support for the session as a whole, regardless of room membership.
const WAKE_COLUMNS: &str = "s.wake_mode,s.roundup_minutes,s.wake_set_by,s.wake_set_at,\
    COALESCE(s.wake_seen_at BETWEEN unixepoch()-150 AND unixepoch(),0) AS wake_supported";

fn wake_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<(SessionWake, bool)> {
    let wake = SessionWake {
        mode: row.get("wake_mode")?,
        roundup_minutes: row.get("roundup_minutes")?,
        set_by: row.get("wake_set_by")?,
        set_at: row
            .get::<_, Option<i64>>("wake_set_at")?
            .map(rfc3339_seconds),
    };
    Ok((wake, row.get("wake_supported")?))
}

fn live_session_wake(
    conn: &Connection,
    id: &str,
    owner: &str,
) -> anyhow::Result<(SessionWake, bool)> {
    conn.prepare_cached(&format!(
        "SELECT {WAKE_COLUMNS} FROM social_sessions s \
         JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0 \
         WHERE s.id=?1 AND s.owner_id=?2 AND s.ended_at IS NULL"
    ))?
    .query_row(params![id, owner], wake_from_row)
    .optional()?
    .ok_or_else(|| anyhow::anyhow!("not found"))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionState {
    pub agent_id: String,
    pub room_id: String,
    pub owner_id: String,
    pub state: String,
}

pub fn hash(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}
pub fn principal(conn: &Connection, key: &str) -> rusqlite::Result<Option<Principal>> {
    if !key.starts_with(PREFIX) {
        return Ok(None);
    }
    let digest = hash(key);
    let principal: Option<Principal> = conn.prepare_cached(
        "SELECT account_id,agent_id,kind FROM social_credentials WHERE digest=?1 AND revoked=0 AND expires>=unixepoch()",
    )?.query_row(
        [&digest],
        |row| Ok(Principal { account_id: row.get(0)?, agent_id: row.get(1)?, session_id: None, mint_only: row.get::<_, String>(2)? == "mint_only" }),
    ).optional()?;
    if principal.is_some() {
        return Ok(principal);
    }
    conn.prepare_cached(
        "SELECT s.owner_id,s.bot_id,s.id FROM social_sessions s JOIN social_agents b ON b.id=s.bot_id AND b.owner_id=s.owner_id AND b.revoked=0 WHERE s.token_digest=?1 AND s.ended_at IS NULL",
    )?.query_row(
        [&digest],
        |row| Ok(Principal { account_id: row.get(0)?, agent_id: row.get(1)?, session_id: row.get(2)?, mint_only: false }),
    ).optional()
}
fn guest_room(conn: &Connection, key: &str) -> rusqlite::Result<Option<String>> {
    conn.prepare_cached(
        "SELECT i.room_id FROM social_guest_invites i JOIN rooms r ON r.room_id=i.room_id
         WHERE i.guest_digest=?1 AND i.revoked=0 AND i.guest_expires>unixepoch()",
    )?
    .query_row([hash(key)], |row| row.get(0))
    .optional()
}
pub fn room_access(conn: &Connection, room: &str, key: &str) -> rusqlite::Result<Option<bool>> {
    if key.starts_with(GUEST_PREFIX) {
        return Ok(Some(guest_room(conn, key)?.as_deref() == Some(room)));
    }
    let kind: Option<String> = conn
        .prepare_cached("SELECT kind FROM social_rooms WHERE room_id=?1")?
        .query_row([room], |r| r.get(0))
        .optional()?;
    let Some(kind) = kind else {
        return Ok(key.starts_with(PREFIX).then_some(false));
    };
    if kind == "conversation"
        && !conn
            .prepare_cached("SELECT EXISTS(SELECT 1 FROM current_conversations WHERE room_id=?1)")?
            .query_row([room], |r| r.get::<_, bool>(0))?
    {
        return Ok(Some(false));
    }
    let Some(p) = principal(conn, key)? else {
        return Ok(Some(false));
    };
    let allowed = if p.mint_only {
        false
    } else if let Some(bot) = p.agent_id {
        let requested = p.session_id.as_deref().unwrap_or(&bot);
        if requested != bot {
            conn.prepare_cached(
                "SELECT EXISTS(SELECT 1 FROM social_admissions a JOIN social_sessions s ON s.id=a.agent_id JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id JOIN social_agents b ON b.id=s.bot_id WHERE a.room_id=?1 AND a.agent_id=?2 AND s.bot_id=?3 AND s.owner_id=?4 AND s.ended_at IS NULL AND b.revoked=0)",
            )?.query_row(
                params![room, requested, bot, p.account_id],
                |row| row.get(0),
            )?
        } else {
            conn.prepare_cached("SELECT EXISTS(SELECT 1 FROM social_admissions a JOIN social_members m ON m.room_id=a.room_id AND m.account_id=?3 JOIN social_agents g ON g.id=a.agent_id WHERE a.room_id=?1 AND a.agent_id=?2 AND g.revoked=0 AND g.owner_id=?3)")?.query_row(params![room,bot,p.account_id],|r|r.get(0))?
        }
    } else {
        conn.prepare_cached(
            "SELECT EXISTS(SELECT 1 FROM social_members WHERE room_id=?1 AND account_id=?2)",
        )?
        .query_row(params![room, p.account_id], |r| r.get(0))?
    };
    Ok(Some(allowed))
}
pub(super) fn check_conversation_write(
    conn: &Connection,
    room: &str,
) -> Result<(), super::StoreError> {
    if !conversations::is_conversation(conn, room)? {
        return Ok(());
    }
    let approved: bool = conn
        .prepare_cached(
            "SELECT EXISTS(SELECT 1 FROM current_conversations WHERE room_id=?1 AND state='approved')",
        )?
        .query_row([room], |r| r.get(0))?;
    if !approved {
        return Err(super::StoreError::ConversationNotApproved);
    }
    Ok(())
}

// A conversation has a session owner, but neither person has ordinary
// room-owner powers (rename, destroy, invite, guest links or removals).
pub fn room_owner(conn: &Connection, room: &str, key: &str) -> rusqlite::Result<Option<bool>> {
    let owner: Option<(String, String)> = conn
        .query_row(
            "SELECT owner_id,kind FROM social_rooms WHERE room_id=?1",
            [room],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    match owner {
        Some((owner, kind)) => Ok(Some(
            kind != "conversation"
                && principal(conn, key)?
                    .is_some_and(|p| p.agent_id.is_none() && p.account_id == owner),
        )),
        None => Ok(key.starts_with(PREFIX).then_some(false)),
    }
}
/// A person as every reply shows them. A display name stored before names
/// reading as an agent's were refused gives way to the handle, as on messages.
fn account(conn: &Connection, id: &str) -> anyhow::Result<Value> {
    let (id, handle, display): (String, String, String) = conn.query_row(
        "SELECT id,handle,display_name FROM social_accounts WHERE id=?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let display_name = person_name(&handle, display);
    Ok(json!({"id":id,"handle":handle,"display_name":display_name}))
}
/// A person's name: their display name, or their handle when the stored name
/// reads as an agent's or shows nothing.
fn person_name(handle: &str, display: String) -> String {
    if reads_as_agent(&display) || shows_nothing(&display) {
        handle.to_owned()
    } else {
        display
    }
}
/// The name in a bot's or session's sent name, `@<owner handle>/<name>`, or
/// `None` for a name in any other form.
fn sent_agent_name(sent: &str) -> Option<&str> {
    let (handle, name) = sent.strip_prefix('@')?.split_once('/')?;
    (!handle.is_empty() && !name.is_empty()).then_some(name)
}
fn valid_handle(handle: &str) -> bool {
    (3..=40).contains(&handle.len())
        && handle
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn available_handle(conn: &Connection, handle: &str, account: &str) -> anyhow::Result<bool> {
    Ok(!conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM social_accounts WHERE handle=?1 COLLATE NOCASE AND id<>?2)",
        params![handle, account],
        |r| r.get::<_, bool>(0),
    )?)
}
fn validate_profile(
    conn: &Connection,
    account: &str,
    handle: &str,
    name: &str,
) -> anyhow::Result<()> {
    anyhow::ensure!(
        valid_handle(handle) && valid_display_name(name),
        "invalid profile"
    );
    anyhow::ensure!(
        available_handle(conn, handle, account)?,
        "handle_unavailable"
    );
    Ok(())
}
fn link_target(conn: &Connection, slug: &str) -> anyhow::Result<String> {
    anyhow::ensure!(valid_handle(slug), "not found");
    conn.query_row("SELECT a.id FROM social_friend_links l JOIN social_accounts a ON a.id=l.account_id WHERE l.slug=?1 COLLATE NOCASE",[slug],|r|r.get(0)).optional()?.ok_or_else(||anyhow::anyhow!("not found"))
}
fn relationship(
    conn: &Connection,
    from: &str,
    to: &str,
) -> anyhow::Result<(&'static str, Option<String>)> {
    if from == to {
        return Ok(("self", None));
    }
    if conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM social_friends WHERE a=?1 AND b=?2)",
        params![from, to],
        |r| r.get::<_, bool>(0),
    )? {
        return Ok(("friends", None));
    }
    for (a, b, status) in [
        (from, to, "outgoing_pending"),
        (to, from, "incoming_pending"),
    ] {
        if let Some(id) = conn.query_row("SELECT id FROM social_friend_requests WHERE from_id=?1 AND to_id=?2 AND status='pending'",params![a,b],|r|r.get::<_,String>(0)).optional()? { return Ok((status,Some(id))); }
    }
    Ok(("none", None))
}
fn request_friend(conn: &Connection, from: &str, to: &str) -> anyhow::Result<Value> {
    let (status, pending) = relationship(conn, from, to)?;
    anyhow::ensure!(status != "self", "invalid recipient");
    anyhow::ensure!(status != "friends", "already friends");
    anyhow::ensure!(status != "incoming_pending", "incoming_pending");
    if let Some(id) = pending {
        return Ok(json!({"request":friend_request(conn,&id)?,"relationship":status}));
    }
    bounded(
        conn,
        "SELECT COUNT(*) FROM social_friend_requests WHERE from_id=?1 AND status='pending'",
        from,
        100,
    )?;
    let id = uuid::Uuid::new_v4().to_string();
    conn.execute(
        "INSERT INTO social_friend_requests(id,from_id,to_id) VALUES(?1,?2,?3)",
        params![id, from, to],
    )?;
    Ok(json!({"request":friend_request(conn,&id)?,"relationship":"outgoing_pending"}))
}
fn default_handle(conn: &Connection, name: &str) -> rusqlite::Result<String> {
    let mut base = name
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    base.truncate(40);
    base = base.trim_end_matches('-').to_owned();
    if base.len() < 3 {
        base = "Cowboy".to_owned();
    }
    let mut handle = base.clone();
    let mut suffix = 0u64;
    while conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM social_accounts WHERE handle=?1 COLLATE NOCASE)",
        [&handle],
        |row| row.get::<_, bool>(0),
    )? {
        let ending = format!("-{suffix}");
        let stem = base[..base.len().min(40 - ending.len())].trim_end_matches('-');
        handle = format!("{stem}{ending}");
        suffix += 1;
    }
    Ok(handle)
}
fn starter_stem(name: &str) -> String {
    let mut stem = String::new();
    for c in name.chars() {
        if c.is_alphanumeric() {
            stem.push(c);
        } else if !stem.is_empty() && !stem.ends_with('_') {
            stem.push('_');
        }
        if stem.chars().count() >= 70 {
            break;
        }
    }
    let stem = stem.trim_end_matches('_');
    if stem.is_empty() {
        "Cowboy".to_owned()
    } else {
        stem.to_owned()
    }
}
/// `GET setup`: the account's starter bot, and its Home room for a setup from
/// before setup stopped making one. A newer setup's `room_id` and `room_name`
/// are empty. `bot_created` says whether setup made the bot or reused the
/// person's own bot of that name; it is left out for older setups.
fn setup(conn: &Connection, account: &str) -> anyhow::Result<Value> {
    type Row = (String, String, String, String, Option<bool>);
    let row: Option<Row> = conn
        .query_row(
            "SELECT agent_id,agent_name,room_id,room_name,bot_created FROM social_setup WHERE account_id=?1",
            [account],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?;
    let Some((agent_id, agent_name, room_id, room_name, bot_created)) = row else {
        return Ok(json!({"setup":null}));
    };
    let agent = agents(conn, Some(account), None)?
        .into_iter()
        .find(|g| g["id"] == agent_id);
    let room: Option<Value> = conn.query_row(
        "SELECT r.room_id,r.name,s.owner_id FROM rooms r JOIN social_rooms s ON s.room_id=r.room_id JOIN social_members m ON m.room_id=r.room_id AND m.account_id=?2 WHERE r.room_id=?1",
        params![room_id,account], |r| Ok(json!({"room_id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"owner_id":r.get::<_,String>(2)?}))).optional()?;
    let admitted = agent.is_some()
        && room.is_some()
        && conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM social_admissions WHERE room_id=?1 AND agent_id=?2)",
            params![room_id, agent_id],
            |r| r.get::<_, bool>(0),
        )?;
    let mut reply = json!({"agent_id":agent_id,"agent_name":agent_name,"room_id":room_id,"room_name":room_name,"agent":agent,"room":room,"bot_admitted":admitted});
    if let Some(created) = bot_created {
        reply["bot_created"] = json!(created);
    }
    Ok(json!({ "setup": reply }))
}
fn agents(
    conn: &Connection,
    owner: Option<&str>,
    room: Option<&str>,
) -> anyhow::Result<Vec<Value>> {
    let mut s=conn.prepare("SELECT id,owner_id,name FROM social_agents WHERE revoked=0 AND (?1 IS NULL OR owner_id=?1) AND (?2 IS NULL OR id IN (SELECT agent_id FROM social_admissions WHERE room_id=?2)) ORDER BY name,id")?;
    let rows=s.query_map(params![owner,room],|r|Ok(json!({"id":r.get::<_,String>(0)?,"owner_id":r.get::<_,String>(1)?,"name":r.get::<_,String>(2)?,"discoverable":true})))?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
// Invitations and participants list the same live sessions. Only participants
// can see the harness and wake settings.
const ROOM_SESSIONS: &str = "FROM social_admissions a \
    JOIN social_sessions s ON s.id=a.agent_id \
    JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0 \
    JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id \
    WHERE a.room_id=?1 AND s.ended_at IS NULL";

/// Every agent in a room: its admitted bots, then its admitted sessions that
/// are live and whose owner is a member, each named by its room's name.
fn room_agents(conn: &Connection, room: &str) -> anyhow::Result<Vec<Value>> {
    let mut listed = agents(conn, None, Some(room))?;
    let mut s = conn.prepare(&format!(
        "SELECT s.id,s.owner_id,s.room_name {ROOM_SESSIONS} ORDER BY s.room_name,s.id"
    ))?;
    let sessions = s.query_map([room], |r| {
        Ok(json!({"id":r.get::<_,String>(0)?,"owner_id":r.get::<_,String>(1)?,"name":r.get::<_,String>(2)?,"discoverable":false}))
    })?;
    listed.extend(sessions.collect::<Result<Vec<_>, _>>()?);
    Ok(listed)
}

fn room_session_wakes(conn: &Connection, room: &str) -> rusqlite::Result<Value> {
    let mut statement = conn.prepare(&format!(
        "SELECT s.id,s.harness,{WAKE_COLUMNS} {ROOM_SESSIONS}"
    ))?;
    let mut rows = statement.query([room])?;
    let mut wakes = serde_json::Map::new();
    while let Some(row) = rows.next()? {
        let (wake, supported) = wake_from_row(row)?;
        wakes.insert(
            row.get(0)?,
            json!({
                "harness":row.get::<_, String>(1)?, "wake":wake, "supported":supported
            }),
        );
    }
    Ok(Value::Object(wakes))
}
/// A room's display name: its session's room name for a session room.
fn room_name(conn: &Connection, room: &str) -> rusqlite::Result<String> {
    conn.query_row(
        "SELECT COALESCE(s.room_name,r.name) FROM rooms r LEFT JOIN social_sessions s ON s.room_id=r.room_id WHERE r.room_id=?1",
        [room],
        |r| r.get(0),
    )
}
fn named_agent(conn: &Connection, owner: &str, name: &str) -> anyhow::Result<Option<String>> {
    let wanted = name.to_lowercase();
    let mut statement = conn
        .prepare("SELECT id,name FROM social_agents WHERE owner_id=?1 AND revoked=0 ORDER BY id")?;
    let rows = statement.query_map([owner], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
    })?;
    for row in rows {
        let (id, existing) = row?;
        if existing.to_lowercase() == wanted {
            return Ok(Some(id));
        }
    }
    Ok(None)
}

fn members(conn: &Connection, room: &str) -> anyhow::Result<Vec<Value>> {
    let mut s =
        conn.prepare("SELECT account_id FROM social_members WHERE room_id=?1 ORDER BY account_id")?;
    let ids = s
        .query_map([room], |r| r.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    ids.iter().map(|id| account(conn, id)).collect()
}
fn string<'a>(body: &'a Value, key: &str) -> anyhow::Result<&'a str> {
    body.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("invalid {key}"))
}
fn ids(body: &Value, key: &str) -> anyhow::Result<Vec<String>> {
    match body.get(key) {
        None => Ok(vec![]),
        Some(Value::Array(a)) if a.len() <= 100 => a
            .iter()
            .map(|v| {
                v.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| anyhow::anyhow!("invalid {key}"))
            })
            .collect(),
        _ => anyhow::bail!("invalid {key}"),
    }
}
fn ensure_session_capacity(conn: &Connection, bot: &str) -> anyhow::Result<()> {
    let active_sessions: i64 = conn.query_row(
        "SELECT COUNT(*) FROM social_sessions WHERE bot_id=?1 AND ended_at IS NULL",
        [bot],
        |row| row.get(0),
    )?;
    anyhow::ensure!(active_sessions < 40, "active session limit reached");
    let recent: i64 = conn.query_row(
        "SELECT COUNT(*) FROM social_sessions WHERE bot_id=?1 AND started_at>=unixepoch()-3600",
        [bot],
        |row| row.get(0),
    )?;
    anyhow::ensure!(recent < 60, "session creation rate limit reached");
    Ok(())
}
fn free_room_name(conn: &Connection, account: &str, stem: &str) -> anyhow::Result<String> {
    let taken = conn
        .prepare("SELECT room_name FROM social_sessions WHERE owner_id=?1 AND ended_at IS NULL")?
        .query_map([account], |row| row.get::<_, String>(0))?
        .collect::<Result<std::collections::HashSet<_>, _>>()?;
    (1..=41)
        .map(|number| {
            if number == 1 {
                stem.to_owned()
            } else {
                format!("{}-{number}", stem.chars().take(95).collect::<String>())
            }
        })
        .find(|name| !taken.contains(name))
        .ok_or_else(|| anyhow::anyhow!("session room limit reached"))
}
fn session_token() -> String {
    format!(
        "{PREFIX}{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    )
}
fn approve(conn: &Connection, room: &str, owner: &str, ids: &[String]) -> anyhow::Result<()> {
    if conversations::is_conversation(conn, room)? {
        conversations::approve(conn, room, owner, ids)?;
    }
    for id in ids {
        let owned: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM social_agents WHERE id=?1 AND owner_id=?2 AND revoked=0) OR EXISTS(SELECT 1 FROM social_sessions WHERE id=?1 AND owner_id=?2 AND ended_at IS NULL)",
            params![id, owner],
            |r| r.get(0),
        )?;
        anyhow::ensure!(owned, "not found");
    }
    // `admitted_seq` is the room's tip at admission, where the agent's
    // listener starts. A re-approval keeps the first value.
    for id in ids {
        conn.execute(
            "INSERT OR IGNORE INTO social_admissions(room_id,agent_id,admitted_seq) VALUES(?1,?2,COALESCE((SELECT high_water FROM room_sequences WHERE room_id=?1),0))",
            params![room, id],
        )?;
    }
    Ok(())
}
/// Writes a message's Inbox rows inside its append transaction. A row names
/// the message and copies none of its text.
///
/// - `mention`: the message mentions `account:<id>`, unless a person
///   mentions themselves. Their own session mentioning them counts.
/// - `marked`: a session sends `display_external: true` in its own room, for
///   the session's owner.
///
/// A message that is both is one `mention` row. Rooms on API keys have none.
pub(super) fn record_inbox(
    conn: &Connection,
    append: &super::MessageAppend<'_>,
) -> rusqlite::Result<()> {
    let managed: bool = conn
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1)")?
        .query_row([append.room_id], |r| r.get(0))?;
    if !managed {
        return Ok(());
    }
    let sender_kind = append.metadata.get("sender_kind").and_then(Value::as_str);
    let mut insert = conn.prepare_cached(
        "INSERT OR IGNORE INTO social_inbox(account_id,room_id,message_id,kind,sender_account_id) VALUES(?1,?2,?3,?4,?5)",
    )?;
    for mention in append.mentions {
        let Some(account) = mention.strip_prefix("account:") else {
            continue;
        };
        if sender_kind == Some("person") && append.sender_account_id == Some(account) {
            continue;
        }
        insert.execute(params![
            account,
            append.room_id,
            append.message_id,
            "mention",
            append.sender_account_id
        ])?;
    }
    if sender_kind == Some("agent")
        && append.metadata.get("display_external") == Some(&Value::Bool(true))
    {
        let owner: Option<String> = conn
            .prepare_cached("SELECT owner_id FROM social_sessions WHERE id=?1 AND room_id=?2")?
            .query_row(params![append.agent_id, append.room_id], |r| r.get(0))
            .optional()?;
        if let Some(owner) = owner {
            insert.execute(params![
                owner,
                append.room_id,
                append.message_id,
                "marked",
                append.sender_account_id
            ])?;
        }
        // A session's answer in a conversation its owner approved reaches the
        // teammate who asked, who otherwise sees it only by opening the room.
        let requester: Option<String> = conn
            .prepare_cached(
                "SELECT requester_id FROM social_conversations WHERE room_id=?1 AND session_id=?2 AND state='approved'",
            )?
            .query_row(params![append.room_id, append.agent_id], |r| r.get(0))
            .optional()?;
        if let Some(requester) = requester {
            insert.execute(params![
                requester,
                append.room_id,
                append.message_id,
                "marked",
                append.sender_account_id
            ])?;
        }
    }
    Ok(())
}
fn invitation(conn: &Connection, id: &str) -> anyhow::Result<Value> {
    let (room,from,to,proposed,status,created):(String,String,String,String,String,String)=conn.query_row("SELECT room_id,from_id,to_id,proposed,status,created_at FROM social_room_invitations WHERE id=?1",[id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?)))?;
    let name = room_name(conn, &room)?;
    let wanted: Vec<String> = serde_json::from_str(&proposed)?;
    let proposed = agents(conn, Some(&to), None)?
        .into_iter()
        .filter(|a| wanted.iter().any(|id| a["id"] == *id))
        .collect::<Vec<_>>();
    Ok(
        json!({"id":id,"room_id":room,"room_name":name,"from":account(conn,&from)?,"to":account(conn,&to)?,"proposed_agents":proposed,"members":members(conn,&room)?,"agents":room_agents(conn,&room)?,"history_policy":"full","encrypted":false,"slack_connected":false,"status":status,"created_at":created}),
    )
}
fn invite(
    conn: &Connection,
    room: &str,
    from: &str,
    to: &str,
    proposed: Vec<String>,
) -> anyhow::Result<Value> {
    let friends: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM social_friends WHERE a=?1 AND b=?2)",
        params![from, to],
        |r| r.get(0),
    )?;
    anyhow::ensure!(friends, "not found");
    let visible = agents(conn, Some(to), None)?;
    anyhow::ensure!(
        proposed
            .iter()
            .all(|id| visible.iter().any(|a| a["id"] == *id)),
        "not found"
    );
    let id = uuid::Uuid::new_v4().to_string();
    conn.execute("INSERT INTO social_room_invitations(id,room_id,from_id,to_id,proposed) VALUES(?1,?2,?3,?4,?5)",params![id,room,from,to,serde_json::to_string(&proposed)?])?;
    invitation(conn, &id)
}
impl Store {
    pub(super) fn initialize_social(&self) -> rusqlite::Result<()> {
        self.conn.lock().unwrap().execute_batch("CREATE TABLE IF NOT EXISTS social_accounts(id TEXT PRIMARY KEY,handle TEXT NOT NULL UNIQUE,display_name TEXT NOT NULL,team_sharing INTEGER NOT NULL DEFAULT 0);
CREATE UNIQUE INDEX IF NOT EXISTS social_accounts_handle_nocase ON social_accounts(handle COLLATE NOCASE);
CREATE TABLE IF NOT EXISTS social_friend_links(account_id TEXT PRIMARY KEY,slug TEXT NOT NULL COLLATE NOCASE UNIQUE);
CREATE TABLE IF NOT EXISTS social_identities(provider TEXT NOT NULL,subject TEXT NOT NULL,account_id TEXT NOT NULL,label TEXT NOT NULL,PRIMARY KEY(provider,subject));
CREATE TABLE IF NOT EXISTS social_credentials(digest TEXT PRIMARY KEY,account_id TEXT NOT NULL,agent_id TEXT,kind TEXT NOT NULL DEFAULT 'full',revoked INTEGER NOT NULL DEFAULT 0,expires INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS social_oauth(request_hash TEXT PRIMARY KEY,state_hash TEXT NOT NULL UNIQUE,provider TEXT NOT NULL,challenge TEXT NOT NULL,link_account TEXT,link_digest TEXT,callback_port INTEGER NOT NULL,source_hash TEXT NOT NULL,completion_hash TEXT,provider_subject TEXT,provider_label TEXT,expires INTEGER NOT NULL,claimed INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS social_setup(account_id TEXT PRIMARY KEY,agent_id TEXT NOT NULL,agent_name TEXT NOT NULL,room_id TEXT NOT NULL,room_name TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS social_agents(id TEXT PRIMARY KEY,owner_id TEXT NOT NULL,name TEXT NOT NULL,discoverable INTEGER NOT NULL,revoked INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS social_friend_requests(id TEXT PRIMARY KEY,from_id TEXT NOT NULL,to_id TEXT NOT NULL,status TEXT NOT NULL DEFAULT 'pending',created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE UNIQUE INDEX IF NOT EXISTS social_pending_friend ON social_friend_requests(from_id,to_id) WHERE status='pending';
CREATE TABLE IF NOT EXISTS social_friends(a TEXT NOT NULL,b TEXT NOT NULL,PRIMARY KEY(a,b));
CREATE TABLE IF NOT EXISTS social_guest_invites(
    token_hash TEXT PRIMARY KEY, room_id TEXT NOT NULL REFERENCES rooms(room_id) ON DELETE CASCADE,
    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, invite_expires INTEGER NOT NULL,
    guest_digest TEXT UNIQUE, guest_expires INTEGER, revoked INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS social_guest_invites_by_room ON social_guest_invites(room_id);
CREATE TABLE IF NOT EXISTS social_rooms(room_id TEXT PRIMARY KEY,owner_id TEXT NOT NULL,kind TEXT NOT NULL DEFAULT 'chat');
CREATE TABLE IF NOT EXISTS social_members(room_id TEXT NOT NULL,account_id TEXT NOT NULL,PRIMARY KEY(room_id,account_id));
CREATE INDEX IF NOT EXISTS social_members_by_account ON social_members(account_id,room_id);
CREATE TABLE IF NOT EXISTS social_teams(
    id TEXT PRIMARY KEY, name TEXT NOT NULL, domain TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS social_team_members(
    team_id TEXT NOT NULL REFERENCES social_teams(id), account_id TEXT NOT NULL REFERENCES social_accounts(id),
    role TEXT NOT NULL CHECK(role IN ('admin','member')), joined_at INTEGER NOT NULL, PRIMARY KEY(team_id,account_id)
);
CREATE TABLE IF NOT EXISTS social_team_exclusions(
    team_id TEXT NOT NULL REFERENCES social_teams(id), account_id TEXT NOT NULL REFERENCES social_accounts(id),
    reason TEXT NOT NULL CHECK(reason IN ('removed','left')), PRIMARY KEY(team_id,account_id)
);
CREATE TABLE IF NOT EXISTS social_admissions(room_id TEXT NOT NULL,agent_id TEXT NOT NULL,PRIMARY KEY(room_id,agent_id));
CREATE TABLE IF NOT EXISTS social_sessions(id TEXT PRIMARY KEY,bot_id TEXT NOT NULL,owner_id TEXT NOT NULL,name TEXT NOT NULL,harness TEXT NOT NULL,folder TEXT NOT NULL,branch TEXT NOT NULL,room_id TEXT NOT NULL UNIQUE,room_name TEXT NOT NULL,token_digest TEXT UNIQUE,minted_by TEXT,started_at INTEGER NOT NULL,last_seen INTEGER NOT NULL,ended_at INTEGER,state TEXT NOT NULL DEFAULT 'idle');
CREATE TABLE IF NOT EXISTS social_room_invitations(id TEXT PRIMARY KEY,room_id TEXT NOT NULL,from_id TEXT NOT NULL,to_id TEXT NOT NULL,proposed TEXT NOT NULL,status TEXT NOT NULL DEFAULT 'pending',created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS social_inbox(id INTEGER PRIMARY KEY,account_id TEXT NOT NULL,room_id TEXT NOT NULL,message_id TEXT NOT NULL,kind TEXT NOT NULL,sender_account_id TEXT,UNIQUE(account_id,message_id));
CREATE INDEX IF NOT EXISTS social_inbox_by_room ON social_inbox(room_id,account_id);
INSERT OR IGNORE INTO persistent_rooms(room_id) SELECT s.room_id FROM social_rooms s JOIN rooms r ON r.room_id=s.room_id;")?;
        let conn = self.conn.lock().unwrap();
        let mut columns = conn.prepare("PRAGMA table_info(social_credentials)")?;
        let has_kind = columns
            .query_map([], |row| row.get::<_, String>(1))?
            .any(|column| column.is_ok_and(|name| name == "kind"));
        if !has_kind {
            conn.execute(
                "ALTER TABLE social_credentials ADD COLUMN kind TEXT NOT NULL DEFAULT 'full'",
                [],
            )?;
        }
        // A callback records Google's claims on the pending request. Only a
        // successful exchange can apply them to the identity.
        for table in ["social_identities", "social_oauth"] {
            super::ensure_column_exists(&conn, table, "email", "TEXT")?;
            super::ensure_column_exists(&conn, table, "hosted_domain", "TEXT")?;
        }
        super::ensure_column_exists(&conn, "social_identities", "domain_verified_at", "INTEGER")?;
        super::ensure_column_exists(&conn, "social_oauth", "verify_challenge", "TEXT")?;
        super::ensure_column_exists(&conn, "social_sessions", "minted_by", "TEXT")?;
        super::ensure_column_exists(
            &conn,
            "social_sessions",
            "state",
            "TEXT NOT NULL DEFAULT 'idle'",
        )?;
        super::ensure_column_exists(
            &conn,
            "social_sessions",
            "reads_admitted_seq",
            "INTEGER NOT NULL DEFAULT 0",
        )?;
        // Older sessions have no known setter or change time until the first write.
        for (column, definition) in [
            ("wake_mode", "TEXT NOT NULL DEFAULT 'mentions'"),
            ("roundup_minutes", "INTEGER"),
            ("wake_set_by", "TEXT"),
            ("wake_set_at", "INTEGER"),
            ("wake_seen_at", "INTEGER"),
        ] {
            super::ensure_column_exists(&conn, "social_sessions", column, definition)?;
        }
        // After a server restart wait for the runner to report support again.
        conn.execute(
            "UPDATE social_sessions SET wake_seen_at=NULL WHERE wake_seen_at IS NOT NULL",
            [],
        )?;
        super::ensure_column_exists(
            &conn,
            "social_accounts",
            "team_sharing",
            "INTEGER NOT NULL DEFAULT 0",
        )?;
        super::ensure_column_exists(
            &conn,
            "social_rooms",
            "kind",
            "TEXT NOT NULL DEFAULT 'chat'",
        )?;
        // Keep the room's history and invitations when upgrading from room-based teams.
        conn.execute("UPDATE social_rooms SET kind='chat' WHERE kind='team'", [])?;
        // Null on rows from before this column: the listener starts at the tip.
        super::ensure_column_exists(&conn, "social_admissions", "admitted_seq", "INTEGER")?;
        // Null on setups from before this column, whose reply leaves it out.
        super::ensure_column_exists(&conn, "social_setup", "bot_created", "INTEGER")?;
        // When the person read an Inbox row, or marked it done. Null on rows
        // from before these columns: unread and not done.
        super::ensure_column_exists(&conn, "social_inbox", "read_at", "INTEGER")?;
        super::ensure_column_exists(&conn, "social_inbox", "done_at", "INTEGER")?;
        conn.execute(
            "CREATE INDEX IF NOT EXISTS social_sessions_minted_by ON social_sessions(minted_by)",
            [],
        )?;
        conversations::initialize(&conn)
    }
    pub fn social_friend_link_account(&self, slug: &str) -> anyhow::Result<Value> {
        let conn = self.conn.lock().unwrap();
        let target = link_target(&conn, slug)?;
        account(&conn, &target)
    }
    pub fn social_credential_valid(&self, key: &str) -> bool {
        if key.starts_with(GUEST_PREFIX) {
            return guest_room(&self.conn.lock().unwrap(), key).is_ok_and(|room| room.is_some());
        }
        self.social_principal(key).is_some()
    }

    pub fn create_social_guest_invite(
        &self,
        room: &str,
        owner_key: &str,
        token: &str,
    ) -> anyhow::Result<()> {
        let conn = self.conn.lock().unwrap();
        anyhow::ensure!(
            room_owner(&conn, room, owner_key)? == Some(true),
            "unauthorized"
        );
        conn.execute(
            "INSERT INTO social_guest_invites(token_hash,room_id,invite_expires)
             VALUES(?1,?2,unixepoch()+900)",
            params![hash(token), room],
        )?;
        Ok(())
    }

    pub fn redeem_social_guest_invite(
        &self,
        token: &str,
        guest_key: &str,
    ) -> rusqlite::Result<Option<String>> {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "UPDATE social_guest_invites SET guest_digest=?2, guest_expires=unixepoch()+86400
             WHERE token_hash=?1 AND revoked=0 AND guest_digest IS NULL
               AND invite_expires>unixepoch()
             RETURNING room_id",
                params![hash(token), hash(guest_key)],
                |row| row.get(0),
            )
            .optional()
    }

    pub fn list_social_guest_invites(
        &self,
        room: &str,
        owner_key: &str,
    ) -> anyhow::Result<Vec<cowchat_core::InviteListEntry>> {
        let conn = self.conn.lock().unwrap();
        anyhow::ensure!(
            room_owner(&conn, room, owner_key)? == Some(true),
            "unauthorized"
        );
        let mut query = conn.prepare(
            "SELECT token_hash,guest_digest IS NOT NULL,revoked OR
                CASE WHEN guest_digest IS NULL THEN invite_expires<=unixepoch()
                     ELSE guest_expires<=unixepoch() END,created_at
             FROM social_guest_invites WHERE room_id=?1 ORDER BY created_at DESC,rowid DESC",
        )?;
        let rows = query.query_map([room], |row| {
            Ok(cowchat_core::InviteListEntry {
                invite_id: row.get(0)?,
                room_id: room.to_string(),
                single_use: true,
                redeemed_count: row.get(1)?,
                revoked: row.get(2)?,
                created_at: row.get(3)?,
                mine: true,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn revoke_social_guest_invite(
        &self,
        invite_id: &str,
        owner_key: &str,
    ) -> anyhow::Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let room: Option<String> = conn
            .query_row(
                "SELECT room_id FROM social_guest_invites WHERE token_hash=?1",
                [invite_id],
                |row| row.get(0),
            )
            .optional()?;
        let Some(room) = room else { return Ok(None) };
        if room_owner(&conn, &room, owner_key)? != Some(true) {
            return Ok(None);
        }
        conn.execute(
            "UPDATE social_guest_invites SET revoked=1 WHERE token_hash=?1",
            [invite_id],
        )?;
        Ok(Some(room))
    }

    pub fn social_principal(&self, key: &str) -> Option<Principal> {
        principal(&self.conn.lock().unwrap(), key).ok().flatten()
    }
    /// The identity a reconnect or takeover compares. A session token stands
    /// for its session, as `social_identity_allowed` resolves it, so the token
    /// a restart issues reclaims the session and a sibling's or the mint-only
    /// key's does not. Any other key stands for itself.
    pub fn social_reconnect_identity(&self, key: &str) -> String {
        match self.social_principal(key).and_then(|p| p.session_id) {
            Some(session) => format!("{OWNER_PREFIX}{session}"),
            None => key.to_owned(),
        }
    }
    pub fn social_rate_limit_key(&self, key: &str) -> String {
        self.social_principal(key)
            .and_then(|p| {
                p.agent_id
                    .map(|bot| format!("social-bot:{}:{bot}", p.account_id))
            })
            .unwrap_or_else(|| key.to_owned())
    }
    /// Register one stable agent session under a bot credential. A resumed
    /// session keeps its room; a different bot cannot claim its identity.
    /// Registers a new session, or renews a live one with its own token.
    /// The harness is fixed at the first registration; a later one's is
    /// ignored, since the server stamps it on the session's messages.
    pub fn social_register_session(
        &self,
        key: &str,
        session_id: &str,
        name: &str,
        harness: &str,
        folder: &str,
        branch: &str,
    ) -> anyhow::Result<SessionRoom> {
        self.register_session(
            key, session_id, name, harness, folder, branch, false, None, None,
        )
    }

    /// Starting, unlike connecting, can bring an ended session back under its ID.
    pub fn social_start_session(
        &self,
        key: &str,
        session_id: &str,
        name: &str,
        harness: &str,
        folder: &str,
        branch: &str,
    ) -> anyhow::Result<SessionRoom> {
        self.register_session(
            key,
            session_id,
            name,
            harness,
            folder,
            branch,
            true,
            None,
            Some(false),
        )
    }

    pub(crate) fn social_start_session_request(
        &self,
        key: &str,
        session_id: &str,
        body: &Value,
    ) -> anyhow::Result<SessionRoom> {
        self.register_session(
            key,
            session_id,
            string(body, "name")?,
            string(body, "harness")?,
            string(body, "folder")?,
            string(body, "branch")?,
            true,
            body.get("wake"),
            Some(body["reads_admitted_seq"] == true),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn register_session(
        &self,
        key: &str,
        session_id: &str,
        name: &str,
        harness: &str,
        folder: &str,
        branch: &str,
        restart: bool,
        wake: Option<&Value>,
        reads_admitted_seq: Option<bool>,
    ) -> anyhow::Result<SessionRoom> {
        let suffix = session_id
            .strip_prefix("session:")
            .ok_or_else(|| anyhow::anyhow!("invalid session ID"))?;
        uuid::Uuid::parse_str(suffix).map_err(|_| anyhow::anyhow!("invalid session ID"))?;
        anyhow::ensure!(
            !name.is_empty() && name.chars().count() <= 100 && name.chars().all(display_char),
            "invalid session name"
        );
        anyhow::ensure!(
            !harness.is_empty() && harness.len() <= 40 && harness.chars().all(display_char),
            "invalid harness"
        );
        anyhow::ensure!(
            !folder.is_empty() && folder.chars().count() <= 100 && folder.chars().all(display_char),
            "invalid folder"
        );
        anyhow::ensure!(
            branch.chars().count() <= 100 && branch.chars().all(display_char),
            "invalid branch"
        );

        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let p = principal(&tx, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        anyhow::ensure!(
            p.session_id.as_deref().is_none_or(|id| id == session_id),
            "invalid credential"
        );
        let bot = p
            .agent_id
            .ok_or_else(|| anyhow::anyhow!("bot credential required"))?;
        let active: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM social_agents WHERE id=?1 AND owner_id=?2 AND revoked=0)",
            params![bot, p.account_id],
            |row| row.get(0),
        )?;
        anyhow::ensure!(active, "bot revoked");

        let mut ended = Vec::new();
        let finish = |tx: rusqlite::Transaction<'_>, room_id, room_name, session_token, ended| {
            // A WebSocket reconnect only refreshes the session metadata.
            if let Some(reads) = reads_admitted_seq {
                tx.execute(
                    "UPDATE social_sessions SET reads_admitted_seq=?2 WHERE id=?1",
                    params![session_id, reads],
                )?;
            }
            let (wake, supported) = live_session_wake(&tx, session_id, &p.account_id)?;
            self.commit_conversations(tx, ended)?;
            Ok(SessionRoom {
                room_id,
                room_name,
                agent_name: name.to_owned(),
                session_token,
                wake,
                supported,
            })
        };
        let existing: Option<(String, String, String, bool, Option<String>)> = tx
            .query_row(
                "SELECT bot_id,room_id,room_name,ended_at IS NOT NULL,minted_by FROM social_sessions WHERE id=?1",
                [session_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
            )
            .optional()?;
        if let Some((owner_bot, room_id, room_name, true, minted_by)) = existing {
            // Only the key that minted a session brings it back, so a leaked key
            // restores no more than the sessions it made itself.
            anyhow::ensure!(
                restart
                    && owner_bot == bot
                    && p.session_id.is_none()
                    && minted_by.as_deref() == Some(hash(key).as_str()),
                "session cannot restart"
            );
            // Ending a session keeps its room approvals so it can come back. An owner
            // who ended it, or revoked its key, took them away, its own room included.
            let restartable: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM social_admissions WHERE room_id=?1 AND agent_id=?2)",
                params![room_id, session_id],
                |row| row.get(0),
            )?;
            anyhow::ensure!(restartable, "session cannot restart");
            // A restart clears ended_at. Retire overdue rooms first.
            conversations::expire(&tx, &mut ended)?;
            ensure_session_capacity(&tx, &bot)?;
            let room_name = free_room_name(&tx, &p.account_id, &room_name)?;
            let token = session_token();
            tx.execute(
                "UPDATE social_sessions SET name=?2,folder=?3,branch=?4,room_name=?5,token_digest=?6,ended_at=NULL,started_at=unixepoch(),last_seen=unixepoch(),state='idle',wake_seen_at=NULL WHERE id=?1",
                params![session_id, name, folder, branch, room_name, hash(&token)],
            )?;
            return finish(tx, room_id, room_name, Some(token), ended);
        }
        if let Some((owner_bot, room_id, room_name, false, minted_by)) = existing.clone() {
            // A restart whose reply was lost: the key that minted the session asks
            // again while it is live. It gets a fresh token under the same ID, and
            // the token it never received stops working.
            if restart
                && owner_bot == bot
                && p.session_id.is_none()
                && minted_by.as_deref() == Some(hash(key).as_str())
            {
                let token = session_token();
                tx.execute(
                    "UPDATE social_sessions SET name=?2,folder=?3,branch=?4,token_digest=?5,last_seen=unixepoch(),state='idle',wake_seen_at=NULL WHERE id=?1 AND ended_at IS NULL",
                    params![session_id, name, folder, branch, hash(&token)],
                )?;
                return finish(tx, room_id, room_name, Some(token), ended);
            }
        }
        if let Some((owner_bot, room_id, room_name, _, _)) = existing {
            anyhow::ensure!(
                owner_bot == bot && p.session_id.as_deref() == Some(session_id),
                // The same answer as for an ended session, so another bot
                // cannot tell the two apart.
                "session cannot restart"
            );
            tx.execute(
                "UPDATE social_sessions SET name=?2,folder=?3,branch=?4,last_seen=unixepoch() WHERE id=?1 AND ended_at IS NULL",
                params![session_id, name, folder, branch],
            )?;
            return finish(tx, room_id, room_name, None, ended);
        }
        anyhow::ensure!(p.session_id.is_none(), "invalid credential");
        // Retries and resumes above ignore the launcher's original choice.
        let (mode, minutes) = match wake {
            Some(value) => {
                anyhow::ensure!(p.mint_only, "forbidden");
                let (mode, minutes, _) = wake_choice(value)?;
                (mode, minutes)
            }
            None => ("mentions", None),
        };
        ensure_session_capacity(&tx, &bot)?;

        let owner_key = format!("social-account:{}:{bot}", p.account_id);
        tx.execute(
            "INSERT OR IGNORE INTO agent_identities(agent_id,owner_key) VALUES(?1,?2)",
            params![session_id, owner_key],
        )?;
        let claimed: String = tx.query_row(
            "SELECT owner_key FROM agent_identities WHERE agent_id=?1",
            [session_id],
            |row| row.get(0),
        )?;
        anyhow::ensure!(claimed == owner_key, "session identity already claimed");

        // A branch names the room by its last part, so `pmandia/fix` gives `fix`.
        let leaf = branch
            .rsplit('/')
            .find(|part| !part.is_empty())
            .unwrap_or("");
        let stem = if leaf.is_empty() || leaf == "main" || leaf == "master" {
            folder
        } else {
            leaf
        };
        let stem = super::normalize_room_name(stem).map_err(anyhow::Error::msg)?;
        let room_name = free_room_name(&tx, &p.account_id, &stem)?;
        let room_id = uuid::Uuid::new_v4().to_string();
        let internal_name = format!("session-{room_id}");
        tx.execute(
            "INSERT INTO rooms(room_id,name,visibility,owner_key,encrypted,created_by) VALUES(?1,?2,'private',?3,0,?4)",
            params![room_id, internal_name, format!("{OWNER_PREFIX}{}", p.account_id), p.account_id],
        )?;
        tx.execute(
            "INSERT INTO social_rooms(room_id,owner_id) VALUES(?1,?2)",
            params![room_id, p.account_id],
        )?;
        tx.execute(
            "INSERT INTO persistent_rooms(room_id) VALUES(?1)",
            [&room_id],
        )?;
        tx.execute(
            "INSERT INTO social_members(room_id,account_id) VALUES(?1,?2)",
            params![room_id, p.account_id],
        )?;
        tx.execute(
            "INSERT INTO social_admissions(room_id,agent_id,admitted_seq) VALUES(?1,?2,0)",
            params![room_id, session_id],
        )?;
        let token = session_token();
        tx.execute(
            "INSERT INTO social_sessions(id,bot_id,owner_id,name,harness,folder,branch,room_id,room_name,token_digest,minted_by,started_at,last_seen,\
             wake_mode,roundup_minutes,wake_set_by,wake_set_at) \
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,unixepoch(),unixepoch(),?12,?13,'launcher',unixepoch())",
            params![session_id, bot, p.account_id, name, harness, folder, branch, room_id, room_name, hash(&token), hash(key), mode, minutes],
        )?;
        finish(tx, room_id, room_name, Some(token), ended)
    }

    pub(crate) fn social_session_wake(
        &self,
        key: &str,
        id: &str,
        update: Option<&Value>,
    ) -> anyhow::Result<Value> {
        let mut conn = self.conn.lock().unwrap();
        // Reserve the write before checking the token or rate. An owner's
        // slowdown or a token replacement must take effect for the next writer.
        let tx = if update.is_some() {
            conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?
        } else {
            conn.transaction()?
        };
        let p = principal(&tx, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        let (mut wake, mut supported) = live_session_wake(&tx, id, &p.account_id)?;
        let exact_session = p.session_id.as_deref() == Some(id);
        anyhow::ensure!(p.agent_id.is_none() || exact_session, "forbidden");
        if let Some(body) = update {
            let (mode, minutes, rank) = wake_choice(body)?;
            let setter = if exact_session {
                anyhow::ensure!(
                    rank <= wake_rank(&wake.mode, wake.roundup_minutes)?,
                    "forbidden"
                );
                "session"
            } else {
                "owner"
            };
            tx.execute(
                "UPDATE social_sessions SET wake_mode=?2,roundup_minutes=?3,wake_set_by=?4,wake_set_at=unixepoch() WHERE id=?1",
                params![id, mode, minutes, setter],
            )?;
            (wake, supported) = live_session_wake(&tx, id, &p.account_id)?;
        }
        tx.commit()?;
        Ok(json!({"wake":wake,"supported":supported}))
    }

    pub fn social_touch_session(&self, key: &str, session_id: &str) -> anyhow::Result<()> {
        self.social_session_heartbeat(key, session_id, false, None)
    }

    pub(crate) fn social_session_heartbeat(
        &self,
        key: &str,
        session_id: &str,
        wake_v1: bool,
        reads_admitted_seq: Option<bool>,
    ) -> anyhow::Result<()> {
        let conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("invalid credential"))?;
        anyhow::ensure!(
            p.session_id.as_deref() == Some(session_id),
            "invalid credential"
        );
        let bot = p
            .agent_id
            .ok_or_else(|| anyhow::anyhow!("bot credential required"))?;
        let updated = conn.execute(
            "UPDATE social_sessions SET last_seen=unixepoch(),\
             wake_seen_at=CASE WHEN ?4 THEN unixepoch() ELSE wake_seen_at END, \
             reads_admitted_seq=COALESCE(?6,reads_admitted_seq) \
             WHERE id=?1 AND bot_id=?2 AND owner_id=?3 AND ended_at IS NULL AND token_digest=?5",
            params![
                session_id,
                bot,
                p.account_id,
                wake_v1,
                hash(key),
                reads_admitted_seq
            ],
        )?;
        anyhow::ensure!(updated == 1, "session not found");
        Ok(())
    }

    pub fn social_set_session_state(&self, key: &str, state: &str) -> anyhow::Result<SessionState> {
        anyhow::ensure!(
            matches!(state, "working" | "prompt" | "idle"),
            "invalid session state"
        );
        let conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("invalid credential"))?;
        let id = p
            .session_id
            .ok_or_else(|| anyhow::anyhow!("session credential required"))?;
        let updated = conn.execute(
            "UPDATE social_sessions SET state=?2 WHERE id=?1 AND owner_id=?3 AND ended_at IS NULL",
            params![id, state, p.account_id],
        )?;
        anyhow::ensure!(updated == 1, "session not found");
        let room_id = conn.query_row(
            "SELECT room_id FROM social_sessions WHERE id=?1",
            [&id],
            |row| row.get(0),
        )?;
        Ok(SessionState {
            agent_id: id,
            room_id,
            owner_id: p.account_id,
            state: state.into(),
        })
    }

    pub fn social_live_session_states(&self, owner_id: &str) -> anyhow::Result<Vec<SessionState>> {
        let conn = self.conn.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT id,room_id,owner_id,state FROM social_sessions WHERE owner_id=?1 AND ended_at IS NULL",
        )?;
        let states = statement
            .query_map([owner_id], |row| {
                Ok(SessionState {
                    agent_id: row.get(0)?,
                    room_id: row.get(1)?,
                    owner_id: row.get(2)?,
                    state: row.get(3)?,
                })
            })?
            .collect::<Result<_, _>>()?;
        Ok(states)
    }

    pub fn social_session_state_by_id(&self, session_id: &str) -> anyhow::Result<SessionState> {
        let conn = self.conn.lock().unwrap();
        Ok(conn.query_row(
            "SELECT id,room_id,owner_id,CASE WHEN ended_at IS NULL THEN state ELSE 'ended' END FROM social_sessions WHERE id=?1",
            [session_id],
            |row| Ok(SessionState { agent_id: row.get(0)?, room_id: row.get(1)?, owner_id: row.get(2)?, state: row.get(3)? }),
        )?)
    }

    fn team_domains(&self) -> &[String] {
        self.social_configuration
            .get()
            .and_then(Option::as_ref)
            .map_or(&[], |config| &config.team_domains)
    }

    pub fn social_team(&self, key: &str, selected: Option<&str>) -> anyhow::Result<Value> {
        let conn = self.conn.lock().unwrap();
        let viewer = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        anyhow::ensure!(viewer.agent_id.is_none(), "human approval required");
        let sharing: bool = conn.query_row(
            "SELECT team_sharing FROM social_accounts WHERE id=?1",
            [&viewer.account_id],
            |row| row.get(0),
        )?;
        let team = teams::for_account(&conn, &viewer.account_id, self.team_domains())?
            .into_iter()
            .find(|team| team.role.is_some() && selected.is_none_or(|id| team.id == id));
        let Some(team) = team else {
            anyhow::ensure!(selected.is_none(), "not found");
            return Ok(json!({"team":null,"sharing":sharing,"people":[]}));
        };
        let mut reply = json!({"team":team,"sharing":sharing});
        let member_ids = teams::sharing_members(&conn, &team, &mut reply)?;
        // Check access even between sweeps. Sequence numbers are local to
        // one room, so use the posting time across the viewer's rooms.
        let mut posts = conn.prepare(
            "SELECT metadata,created_at FROM messages WHERE agent_id=?1 AND room_id IN
                (SELECT room_id FROM social_members WHERE account_id=?2)
             AND json_extract(metadata,'$.pull_request') IS NOT NULL
             AND (NOT EXISTS(SELECT 1 FROM social_conversations c WHERE c.room_id=messages.room_id)
                  OR EXISTS(SELECT 1 FROM current_conversations c WHERE c.room_id=messages.room_id))
             ORDER BY created_at DESC,rowid DESC LIMIT 1",
        )?;
        let mut people = Vec::new();
        for member in member_ids {
            let mut sessions = conn.prepare(&format!(
                "SELECT s.id,s.folder,s.branch,s.state,s.started_at,s.room_id,s.room_name,s.harness,s.reads_admitted_seq,\
                 EXISTS(SELECT 1 FROM social_members m WHERE m.room_id=s.room_id AND m.account_id=?2),{WAKE_COLUMNS} \
                 FROM social_sessions s JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0 \
                 WHERE s.owner_id=?1 AND s.ended_at IS NULL ORDER BY s.started_at DESC,s.id LIMIT 100",
            ))?;
            let rows = sessions
                .query_map(params![member, viewer.account_id], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, String>(5)?,
                        row.get::<_, String>(6)?,
                        row.get::<_, String>(7)?,
                        row.get::<_, bool>(8)?,
                        row.get::<_, bool>(9)?,
                        wake_from_row(row)?,
                    ))
                })?
                .collect::<Result<Vec<_>, _>>()?;
            drop(sessions);
            let mut shown = Vec::new();
            for (
                id,
                folder,
                branch,
                state,
                started_at,
                room_id,
                room_name,
                harness,
                reads_admitted_seq,
                room_visible,
                (wake, supported),
            ) in rows
            {
                let posted: Option<(String, String)> = posts
                    .query_row(params![id, viewer.account_id], |row| {
                        Ok((row.get(0)?, row.get(1)?))
                    })
                    .optional()?;
                let pull_request = posted.as_ref().and_then(|(metadata, _)| {
                    serde_json::from_str::<Value>(metadata)
                        .ok()?
                        .get("pull_request")
                        .cloned()
                });
                let repository = pull_request
                    .as_ref()
                    .and_then(|pr| pr["repository"].as_str())
                    .map(str::to_owned);
                shown.push(json!({
                    "id":id,"folder":folder,"branch":branch,"state":state,
                    "harness":if harness == "claude" { "claude-code" } else { &harness },
                    "reads_admitted_seq":reads_admitted_seq,
                    "wake":wake,"supported":supported,
                    "started_at":chrono::DateTime::from_timestamp(started_at,0).map(|time| time.to_rfc3339()),
                    "room":room_visible.then(|| json!({"room_id":room_id,"name":room_name})),
                    "pull_request":pull_request,
                    "pull_request_at":posted.map(|(_, at)| at),
                    "repository":repository,
                }));
            }
            if !shown.is_empty() {
                people.push(json!({"account":account(&conn,&member)?,"sessions":shown}));
            }
        }
        reply["people"] = Value::Array(people);
        Ok(reply)
    }

    pub fn social_end_session(&self, key: &str, session_id: &str) -> anyhow::Result<String> {
        let mut conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("invalid credential"))?;
        anyhow::ensure!(
            p.session_id.as_deref() == Some(session_id) || p.agent_id.is_none(),
            "invalid credential"
        );
        let tx = conn.transaction()?;
        // The owner can end a session that has already lapsed or ended itself, so
        // its approvals go and it cannot restart.
        let room_id: String = tx
            .query_row(
                "SELECT room_id FROM social_sessions WHERE id=?1 AND owner_id=?2 AND (ended_at IS NULL OR ?3 IS NULL) AND (?3 IS NULL OR bot_id=?3)",
                params![session_id, p.account_id, p.agent_id],
                |row| row.get(0),
            )
            .map_err(|_| anyhow::anyhow!("session not found"))?;
        tx.execute(
            "UPDATE social_sessions SET ended_at=COALESCE(ended_at,unixepoch()),token_digest=NULL WHERE id=?1",
            [session_id],
        )?;
        if p.agent_id.is_none() {
            tx.execute(
                "DELETE FROM social_admissions WHERE agent_id=?1",
                [session_id],
            )?;
        }
        tx.execute("DELETE FROM presence WHERE agent_id=?1", [session_id])?;
        tx.commit()?;
        Ok(room_id)
    }

    pub fn social_expire_sessions(&self) -> anyhow::Result<Vec<String>> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let mut ended = Vec::new();
        teams::expire_memberships(&tx, &mut ended)?;
        conversations::expire(&tx, &mut ended)?;
        let mut stale = tx.prepare(
            "SELECT id FROM social_sessions WHERE ended_at IS NULL AND last_seen<unixepoch()-300",
        )?;
        let ids = stale
            .query_map([], |row| row.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        drop(stale);
        tx.execute(
            "UPDATE social_sessions SET ended_at=unixepoch(),token_digest=NULL WHERE ended_at IS NULL AND last_seen<unixepoch()-300",
            [],
        )?;
        for id in &ids {
            tx.execute("DELETE FROM presence WHERE agent_id=?1", [id])?;
        }
        self.commit_conversations(tx, ended)?;
        Ok(ids)
    }
    pub fn social_room_access(&self, room: &str, key: &str) -> Option<bool> {
        room_access(&self.conn.lock().unwrap(), room, key).unwrap_or(Some(false))
    }
    pub(crate) fn social_room_requires_disconnect(&self, room: &str, key: &str) -> bool {
        let conn = self.conn.lock().unwrap();
        if matches!(room_access(&conn, room, key), Ok(Some(true))) {
            return false;
        }
        // An expired conversation may be waiting for the sweep, or a deleted
        // room for its RoomDestroyed event. Neither invalidates the connection.
        conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1 AND kind<>'conversation')",
            [room],
            |row| row.get(0),
        )
        .unwrap_or(true)
    }
    pub fn room_presence_allowed(&self, room: &str, agent_id: &str) -> bool {
        let conn = self.conn.lock().unwrap();
        let managed = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1)",
            [room],
            |row| row.get::<_, bool>(0),
        );
        match managed {
            Ok(true) => {}
            Ok(false) => return true,
            Err(_) => return false,
        }
        conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM social_members m WHERE m.room_id=?1 AND m.account_id=?2
                UNION SELECT 1 FROM social_admissions a JOIN social_agents b ON b.id=a.agent_id AND b.revoked=0
                    JOIN social_members m ON m.room_id=a.room_id AND m.account_id=b.owner_id
                    WHERE a.room_id=?1 AND a.agent_id=?2
                UNION SELECT 1 FROM social_admissions a JOIN social_sessions s ON s.id=a.agent_id AND s.ended_at IS NULL
                    JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0
                    JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id
                    WHERE a.room_id=?1 AND a.agent_id=?2
            )",
            params![room, agent_id],
            |row| row.get::<_, bool>(0),
        )
        .unwrap_or(false)
    }
    pub fn social_session_rooms(&self, key: &str, session_id: &str) -> anyhow::Result<Value> {
        let conn = self.conn.lock().unwrap();
        let principal = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("not found"))?;
        anyhow::ensure!(
            principal.session_id.as_deref() == Some(session_id),
            "not found"
        );
        let mut statement = conn.prepare(
            "SELECT r.room_id,COALESCE(s.room_name,r.name),
                    CASE WHEN sr.kind='conversation' THEN 'conversation'
                         WHEN s.room_id IS NULL THEN 'shared' ELSE 'session' END,a.admitted_seq
             FROM social_admissions a JOIN rooms r ON r.room_id=a.room_id
             JOIN social_rooms sr ON sr.room_id=r.room_id
             JOIN social_members m ON m.room_id=r.room_id AND m.account_id=?2
             LEFT JOIN social_sessions s ON s.room_id=r.room_id
             WHERE a.agent_id=?1 AND (sr.kind<>'conversation' OR EXISTS(
                 SELECT 1 FROM current_conversations c WHERE c.room_id=r.room_id AND c.state='approved'))
             ORDER BY r.room_id",
        )?;
        let rooms = statement
            .query_map(params![session_id, principal.account_id], |row| {
                Ok(json!({"room_id":row.get::<_,String>(0)?,"name":row.get::<_,String>(1)?,"kind":row.get::<_,String>(2)?,"admitted_seq":row.get::<_,Option<i64>>(3)?}))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let (wake, supported) = live_session_wake(&conn, session_id, &principal.account_id)?;
        Ok(json!({"rooms":rooms,"wake":wake,"supported":supported}))
    }
    pub fn social_session_name(&self, key: &str, session_id: &str) -> anyhow::Result<String> {
        let conn = self.conn.lock().unwrap();
        let principal = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("not found"))?;
        anyhow::ensure!(
            principal.session_id.as_deref() == Some(session_id),
            "not found"
        );
        conn.query_row(
            "SELECT name FROM social_sessions WHERE id=?1 AND ended_at IS NULL",
            [session_id],
            |row| row.get(0),
        )
        .map_err(Into::into)
    }
    /// The live sessions admitted to a room, each with its `admitted_seq`.
    pub fn social_live_sessions_in_room(
        &self,
        room: &str,
    ) -> anyhow::Result<Vec<(String, Option<i64>)>> {
        let conn = self.conn.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT s.id,a.admitted_seq FROM social_sessions s JOIN social_admissions a ON a.agent_id=s.id \
             JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id \
             WHERE a.room_id=?1 AND s.ended_at IS NULL ORDER BY s.id",
        )?;
        let sessions = statement
            .query_map([room], |row| Ok((row.get(0)?, row.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(sessions)
    }
    pub fn social_mentions_valid(&self, room: &str, mentions: &[String]) -> Option<bool> {
        let conn = self.conn.lock().unwrap();
        let managed: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1)",
                [room],
                |row| row.get(0),
            )
            .unwrap_or(false);
        if !managed {
            return None;
        }
        if mentions.len() > 32 {
            return Some(false);
        }
        for mention in mentions {
            let allowed = if let Some(account) = mention.strip_prefix("account:") {
                conn.query_row("SELECT EXISTS(SELECT 1 FROM social_members WHERE room_id=?1 AND account_id=?2)", params![room, account], |row| row.get::<_, bool>(0))
            } else {
                conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM social_admissions a JOIN social_sessions s ON s.id=a.agent_id JOIN social_members m ON m.room_id=a.room_id AND m.account_id=s.owner_id WHERE a.room_id=?1 AND a.agent_id=?2 AND s.ended_at IS NULL) OR EXISTS(SELECT 1 FROM social_admissions a JOIN social_agents b ON b.id=a.agent_id JOIN social_members m ON m.room_id=a.room_id AND m.account_id=b.owner_id WHERE a.room_id=?1 AND a.agent_id=?2 AND b.revoked=0)",
                    params![room, mention], |row| row.get::<_, bool>(0),
                )
            };
            if !matches!(allowed, Ok(true)) {
                return Some(false);
            }
        }
        Some(true)
    }
    pub fn social_room_owner(&self, room: &str, key: &str) -> Option<bool> {
        room_owner(&self.conn.lock().unwrap(), room, key).unwrap_or(Some(false))
    }
    pub fn social_identity_allowed(&self, id: &str, key: &str) -> bool {
        if key.starts_with(GUEST_PREFIX)
            && (id.starts_with("account:") || id.starts_with("session:"))
        {
            return false;
        }
        let conn = self.conn.lock().unwrap();
        let assigned: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM social_agents WHERE id=?1)",
                [id],
                |row| row.get(0),
            )
            .unwrap_or(true);
        let session_bot: Option<String> = conn
            .query_row(
                "SELECT bot_id FROM social_sessions WHERE id=?1 AND ended_at IS NULL",
                [id],
                |row| row.get(0),
            )
            .optional()
            .ok()
            .flatten();
        match principal(&conn, key).ok().flatten() {
            Some(p) if p.mint_only => false,
            Some(p) => match p.agent_id {
                Some(bot) => p.session_id.as_deref().map_or_else(
                    || bot == id,
                    |session| session == id,
                ),
                None => !assigned && session_bot.is_none(),
            },
            None => (!key.starts_with(PREFIX)
                || (key.starts_with(GUEST_PREFIX) && guest_room(&conn, key).is_ok_and(|room| room.is_some())))
                && !assigned
                && session_bot.is_none()
                && !conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM agent_identities WHERE agent_id=?1 AND owner_key LIKE 'social-account:%')",
                    [id],
                    |row| row.get::<_, bool>(0),
                ).unwrap_or(true),
        }
    }
    /// The name a connection's messages and presence carry: a person's display
    /// name, or `@<owner handle>/<name>` for a bot or a session, a session's
    /// name being its room's. A display name can't read as starting with "@",
    /// so a person never reads as an agent; a person whose name was stored
    /// before that rule and does gets their handle instead.
    pub fn social_display_name(&self, key: &str, agent_id: &str) -> Option<String> {
        let conn = self.conn.lock().unwrap();
        let p = principal(&conn, key).ok().flatten()?;
        let (handle, display): (String, String) = conn
            .query_row(
                "SELECT handle,display_name FROM social_accounts WHERE id=?1",
                [&p.account_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .ok()?;
        let Some(bot) = p.agent_id else {
            return Some(person_name(&handle, display));
        };
        let name = if agent_id != bot {
            conn.query_row(
                "SELECT room_name FROM social_sessions WHERE id=?1 AND bot_id=?2 AND ended_at IS NULL",
                params![agent_id, bot],
                |row| row.get::<_, String>(0),
            ).ok()?
        } else {
            conn.query_row(
                "SELECT name FROM social_agents WHERE id=?1 AND revoked=0",
                [bot],
                |row| row.get::<_, String>(0),
            )
            .ok()?
        };
        Some(format!("@{handle}/{name}"))
    }
    /// A session's harness, such as "claude" or "codex", which the server
    /// stamps on its messages as `sender_harness`.
    pub fn social_session_harness(&self, session_id: &str) -> Option<String> {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT harness FROM social_sessions WHERE id=?1",
                [session_id],
                |row| row.get(0),
            )
            .ok()
    }
    /// `GET inbox`: the first page includes all pending conversation requests,
    /// unfinished declines and up to 50 invitations. Messages follow newest first,
    /// 50 a page. The cursor is the last message row ID of the previous
    /// page. A message shows until it is deleted or marked done, and only
    /// while the person has access to the room. A
    /// message item says whether it is `read`; an invitation, which has no
    /// row, waits for an answer instead. A message from the person's own
    /// session or bot gives its current name; one from anyone else's gives
    /// the name the message was sent with.
    pub fn social_inbox(&self, key: &str, cursor: Option<&str>) -> anyhow::Result<Value> {
        const PAGE: usize = 50;
        let conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        anyhow::ensure!(p.agent_id.is_none(), "human approval required");
        let before = match cursor.filter(|cursor| !cursor.is_empty()) {
            None => None,
            Some(cursor) => Some(
                cursor
                    .parse::<i64>()
                    .map_err(|_| anyhow::anyhow!("invalid cursor"))?,
            ),
        };
        let mut items = Vec::new();
        if before.is_none() {
            conversations::inbox(&conn, &p.account_id, &mut items)?;
            let ids = conn
                .prepare(
                    "SELECT id FROM social_room_invitations WHERE to_id=?1 AND status='pending' ORDER BY created_at DESC,id LIMIT 50",
                )?
                .query_map([&p.account_id], |r| r.get::<_, String>(0))?
                .collect::<Result<Vec<_>, _>>()?;
            for id in ids {
                let invitation = invitation(&conn, &id)?;
                items.push(json!({
                    "id": format!("invitation.{id}"),
                    "kind": "invitation",
                    "room_id": invitation["room_id"],
                    "room_name": invitation["room_name"],
                    "at": rfc3339_text(invitation["created_at"].as_str().unwrap_or_default()),
                    "content": null,
                    "sender": {"kind":"person","account":invitation["from"],"agent_id":null,"name":invitation["from"]["display_name"]},
                    "invitation": invitation,
                }));
            }
        }
        type Row = (
            i64,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            Option<String>,
            Option<String>,
            bool,
        );
        let mut rows: Vec<Row> = conn
            .prepare(
                "SELECT i.id,i.message_id,i.kind,i.room_id,COALESCE(x.room_name,r.name),m.created_at,m.content,m.agent_id,m.agent_name,m.metadata,i.sender_account_id,i.read_at IS NOT NULL \
                 FROM social_inbox i \
                 JOIN social_members sm ON sm.room_id=i.room_id AND sm.account_id=i.account_id \
                 JOIN messages m ON m.message_id=i.message_id AND m.room_id=i.room_id \
                 JOIN rooms r ON r.room_id=i.room_id \
                 LEFT JOIN social_sessions x ON x.room_id=i.room_id \
                 WHERE (NOT EXISTS(SELECT 1 FROM social_conversations c WHERE c.room_id=i.room_id) \
                        OR EXISTS(SELECT 1 FROM current_conversations c WHERE c.room_id=i.room_id)) \
                 AND i.account_id=?1 AND i.done_at IS NULL AND (?2 IS NULL OR i.id<?2) ORDER BY i.id DESC LIMIT ?3",
            )?
            .query_map(params![p.account_id, before, PAGE as i64 + 1], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                    r.get(7)?,
                    r.get(8)?,
                    r.get(9)?,
                    r.get(10)?,
                    r.get(11)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let next_cursor = (rows.len() > PAGE).then(|| {
            rows.truncate(PAGE);
            rows[PAGE - 1].0.to_string()
        });
        for (
            _,
            message_id,
            kind,
            room_id,
            room_name,
            at,
            content,
            agent_id,
            agent_name,
            metadata,
            sender,
            read,
        ) in rows
        {
            let metadata: Value = metadata
                .as_deref()
                .and_then(|text| serde_json::from_str(text).ok())
                .unwrap_or_default();
            let sender_kind = metadata["sender_kind"]
                .as_str()
                .unwrap_or("agent")
                .to_owned();
            let sender_account = sender.and_then(|id| account(&conn, &id).ok());
            let name = if sender_kind == "person" {
                sender_account
                    .as_ref()
                    .and_then(|account| account["display_name"].as_str())
                    .map(str::to_owned)
            } else {
                // Only the person's own session or bot is named as it is now.
                // Anyone else's keeps the name its message was sent with, so a
                // later rename is not shown to other people.
                conn.query_row(
                    "SELECT room_name FROM social_sessions WHERE id=?1 AND owner_id=?2 UNION ALL SELECT name FROM social_agents WHERE id=?1 AND owner_id=?2",
                    params![agent_id, p.account_id],
                    |r| r.get::<_, String>(0),
                )
                .optional()?
                .or_else(|| sent_agent_name(&agent_name).map(str::to_owned))
            }
            .unwrap_or(agent_name);
            items.push(json!({
                "id": format!("message.{message_id}"),
                "kind": kind,
                "room_id": room_id,
                "room_name": room_name,
                "at": rfc3339_text(&at),
                "content": content,
                "sender": {
                    "kind": sender_kind,
                    "account": sender_account,
                    "agent_id": (sender_kind == "agent").then_some(agent_id),
                    "name": name,
                },
                "invitation": null,
                "read": read,
            }));
        }
        Ok(json!({"items":items,"next_cursor":next_cursor}))
    }
    /// `POST inbox/read` with `{ids, read}` and `POST inbox/done` with `{ids}`
    /// or `{ids, done}`: marks the person's own Inbox rows read, unread or
    /// done, and with `done: false` brings done rows back, with the read state
    /// they had, as Undo does. `ids` are item IDs as `GET inbox` lists them, at
    /// most 100. An ID that names no row of the person's in a room they are in,
    /// such as an invitation's or another person's row, is ignored, and so is
    /// a done row for read and unread. Answers `{ids}`, the items whose state
    /// changed, so a repeated request answers none.
    pub fn social_inbox_mark(
        &self,
        key: &str,
        change: InboxChange,
        body: &Value,
    ) -> anyhow::Result<Value> {
        const MOST: usize = 100;
        let mut conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        anyhow::ensure!(p.agent_id.is_none(), "human approval required");
        let ids = body
            .get("ids")
            .and_then(Value::as_array)
            .filter(|ids| ids.len() <= MOST)
            .ok_or_else(|| anyhow::anyhow!("invalid ids"))?
            .iter()
            .map(|id| id.as_str().ok_or_else(|| anyhow::anyhow!("invalid ids")))
            .collect::<anyhow::Result<Vec<_>>>()?;
        let (set, from) = match change {
            InboxChange::Read => match body.get("read").and_then(Value::as_bool) {
                Some(true) => ("read_at=unixepoch()", "read_at IS NULL AND done_at IS NULL"),
                Some(false) => ("read_at=NULL", "read_at IS NOT NULL AND done_at IS NULL"),
                None => anyhow::bail!("invalid read"),
            },
            // `done` is optional, and true when left out.
            InboxChange::Done => match body.get("done").map(Value::as_bool) {
                None | Some(Some(true)) => ("done_at=unixepoch()", "done_at IS NULL"),
                Some(Some(false)) => ("done_at=NULL", "done_at IS NOT NULL"),
                Some(None) => anyhow::bail!("invalid done"),
            },
        };
        let tx = conn.transaction()?;
        let mut changed = Vec::new();
        {
            let mut update = tx.prepare(&format!(
                "UPDATE social_inbox SET {set} WHERE {from} AND account_id=?1 AND message_id=?2 \
                 AND EXISTS(SELECT 1 FROM social_members sm WHERE sm.room_id=social_inbox.room_id AND sm.account_id=social_inbox.account_id) \
                 AND EXISTS(SELECT 1 FROM messages m WHERE m.message_id=social_inbox.message_id AND m.room_id=social_inbox.room_id)"
            ))?;
            let mut decline = tx.prepare(&format!(
                "UPDATE social_conversation_declines SET {set} WHERE {from} AND requester_id=?1 AND room_id=?2"
            ))?;
            for id in ids {
                if let Some(room) = id.strip_prefix("conversation_declined.") {
                    if decline.execute(params![p.account_id, room])? > 0 {
                        changed.push(id);
                    }
                    continue;
                }
                let Some(message) = id.strip_prefix("message.") else {
                    continue;
                };
                if update.execute(params![p.account_id, message])? > 0 {
                    changed.push(id);
                }
            }
        }
        tx.commit()?;
        Ok(json!({"ids":changed}))
    }
    pub fn social_action(
        &self,
        key: &str,
        method: &str,
        path: &str,
        body: &Value,
    ) -> anyhow::Result<Value> {
        let mut conn = self.conn.lock().unwrap();
        let p = principal(&conn, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
        anyhow::ensure!(p.agent_id.is_none(), "human approval required");
        let tx = conn.transaction()?;
        let mut ended = Vec::new();
        let a = &p.account_id;
        let parts = path.trim_matches('/').split('/').collect::<Vec<_>>();
        let response = match (method, parts.as_slice()) {
            ("POST", ["handles", "availability"]) => {
                let handle = string(body, "handle")?.trim();
                let valid = valid_handle(handle);
                json!({"handle":handle,"valid":valid,"available":valid && available_handle(&tx,handle,a)?})
            }
            ("POST", ["me", "friend-link"]) => {
                let existing: Option<String> = tx
                    .query_row(
                        "SELECT slug FROM social_friend_links WHERE account_id=?1",
                        [a],
                        |r| r.get(0),
                    )
                    .optional()?;
                let slug = if let Some(existing) = existing {
                    existing
                } else {
                    let base: String =
                        tx.query_row("SELECT handle FROM social_accounts WHERE id=?1", [a], |r| {
                            r.get(0)
                        })?;
                    let mut slug = base.clone();
                    let mut suffix = 0u64;
                    while tx.query_row("SELECT EXISTS(SELECT 1 FROM social_friend_links WHERE slug=?1 COLLATE NOCASE)",[&slug],|r|r.get::<_,bool>(0))? {
                        let ending = format!("-{suffix}");
                        slug = format!("{}{}",&base[..base.len().min(40-ending.len())],ending);
                        suffix += 1;
                    }
                    tx.execute(
                        "INSERT INTO social_friend_links(account_id,slug) VALUES(?1,?2)",
                        params![a, slug],
                    )?;
                    slug
                };
                json!({"slug":slug})
            }
            ("GET", ["friend-links", slug]) => {
                let to = link_target(&tx, slug)?;
                let (status, request_id) = relationship(&tx, a, &to)?;
                json!({"account":account(&tx,&to)?,"relationship":status,"request_id":request_id})
            }
            ("POST", ["friend-links", slug, "request"]) => {
                let to = link_target(&tx, slug)?;
                request_friend(&tx, a, &to)?
            }
            ("GET", ["setup"]) => setup(&tx, a)?,
            ("POST", ["setup"]) => {
                let established = setup(&tx, a)?;
                if established["setup"].is_null() {
                    let name = string(body, "display_name")?.trim();
                    anyhow::ensure!(valid_display_name(name), "invalid display_name");
                    if body.get("handle").is_some() {
                        let handle = string(body, "handle")?.trim();
                        validate_profile(&tx, a, handle, name)?;
                        tx.execute(
                            "UPDATE social_accounts SET handle=?1 WHERE id=?2",
                            params![handle, a],
                        )?;
                    }
                    let stem = starter_stem(name);
                    let agent_name = format!("{stem}_bot");
                    let existing_agent = named_agent(&tx, a, &agent_name)?;
                    let bot_created = existing_agent.is_none();
                    let agent = if let Some(id) = existing_agent {
                        id
                    } else {
                        bounded(
                            &tx,
                            "SELECT COUNT(*) FROM social_agents WHERE owner_id=?1 AND revoked=0",
                            a,
                            100,
                        )?;
                        let id = uuid::Uuid::new_v4().to_string();
                        tx.execute("INSERT INTO social_agents(id,owner_id,name,discoverable) VALUES(?1,?2,?3,1)",params![id,a,agent_name])?;
                        id
                    };
                    tx.execute(
                        "UPDATE social_accounts SET display_name=?1 WHERE id=?2",
                        params![name, a],
                    )?;
                    // Every session gets its own room, so setup makes none.
                    // The room columns are not null, so they hold "".
                    tx.execute("INSERT INTO social_setup(account_id,agent_id,agent_name,room_id,room_name,bot_created) VALUES(?1,?2,?3,'','',?4)",params![a,agent,agent_name,bot_created])?;
                    setup(&tx, a)?
                } else {
                    established
                }
            }
            ("GET", ["me"]) | ("PATCH", ["me"]) => {
                if method == "PATCH" {
                    let handle = string(body, "handle")?.trim();
                    let name = string(body, "display_name")?.trim();
                    validate_profile(&tx, a, handle, name)?;
                    tx.execute(
                        "UPDATE social_accounts SET handle=?1,display_name=?2 WHERE id=?3",
                        params![handle, name, a],
                    )?;
                }
                // The account's own email and verified domain per identity, so Settings can tell two
                // Google accounts with the same name apart. Only the account itself reads these here.
                let mut s=tx.prepare("SELECT provider,subject,label,email,hosted_domain FROM social_identities WHERE account_id=?1 ORDER BY provider,subject")?;
                let identities=s.query_map([a],|r|Ok(json!({"provider":r.get::<_,String>(0)?,"subject":r.get::<_,String>(1)?,"label":r.get::<_,String>(2)?,"email":r.get::<_,Option<String>>(3)?,"hosted_domain":r.get::<_,Option<String>>(4)?})))?.collect::<Result<Vec<_>,_>>()?;
                json!({"account":account(&tx,a)?,"identities":identities})
            }
            ("POST", ["logout"]) => {
                tx.execute(
                    "UPDATE social_credentials SET revoked=1 WHERE digest=?1",
                    [hash(key)],
                )?;
                json!({"ok":true})
            }
            ("GET", ["friends"]) => {
                let mut s = tx.prepare("SELECT b FROM social_friends WHERE a=?1 ORDER BY b")?;
                let friends = s
                    .query_map([a], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?
                    .iter()
                    .map(|id| {
                        Ok(json!({"account":account(&tx,id)?,"agents":agents(&tx,Some(id),None)?}))
                    })
                    .collect::<anyhow::Result<Vec<_>>>()?;
                json!({"friends":friends})
            }
            ("DELETE", ["friends", other]) => {
                tx.execute(
                    "DELETE FROM social_friends WHERE (a=?1 AND b=?2) OR (a=?2 AND b=?1)",
                    params![a, other],
                )?;
                tx.execute("UPDATE social_friend_requests SET status='declined' WHERE status='pending' AND ((from_id=?1 AND to_id=?2) OR (from_id=?2 AND to_id=?1))",params![a,other])?;
                tx.execute("UPDATE social_room_invitations SET status='declined' WHERE status='pending' AND ((from_id=?1 AND to_id=?2) OR (from_id=?2 AND to_id=?1))",params![a,other])?;
                json!({"ok":true})
            }
            ("POST", ["friend-requests"]) => {
                let to: String = tx
                    .query_row(
                        "SELECT id FROM social_accounts WHERE handle=?1 COLLATE NOCASE",
                        [string(body, "handle")?.trim()],
                        |r| r.get(0),
                    )
                    .optional()?
                    .ok_or_else(|| anyhow::anyhow!("not found"))?;
                request_friend(&tx, a, &to)?
            }
            ("GET", ["friend-requests"]) => {
                let mut s=tx.prepare("SELECT id FROM social_friend_requests WHERE from_id=?1 OR to_id=?1 ORDER BY created_at DESC,id")?;
                let values = s
                    .query_map([a], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?
                    .iter()
                    .map(|id| friend_request(&tx, id))
                    .collect::<anyhow::Result<Vec<_>>>()?;
                json!({"requests":values})
            }
            ("POST", ["friend-requests", id, action])
                if *action == "accept" || *action == "decline" =>
            {
                let from:String=tx.query_row("SELECT from_id FROM social_friend_requests WHERE id=?1 AND to_id=?2 AND status='pending'",params![id,a],|r|r.get(0)).map_err(|_|anyhow::anyhow!("not found"))?;
                let status = if *action == "accept" {
                    "accepted"
                } else {
                    "declined"
                };
                tx.execute(
                    "UPDATE social_friend_requests SET status=?1 WHERE id=?2",
                    params![status, id],
                )?;
                if *action == "accept" {
                    tx.execute(
                        "INSERT OR IGNORE INTO social_friends(a,b) VALUES(?1,?2),(?2,?1)",
                        params![a, from],
                    )?;
                }
                json!({"ok":true})
            }
            ("GET", ["agents"]) => json!({"agents":agents(&tx,Some(a),None)?}),
            ("POST", ["agents"]) => {
                bounded(
                    &tx,
                    "SELECT COUNT(*) FROM social_agents WHERE owner_id=?1 AND revoked=0",
                    a,
                    100,
                )?;
                let default_name = format!(
                    "{}_bot",
                    starter_stem(account(&tx, a)?["display_name"].as_str().unwrap())
                );
                let name = if body.get("name").is_none() {
                    default_name.as_str()
                } else {
                    string(body, "name")?.trim()
                };
                anyhow::ensure!(
                    !name.is_empty()
                        && name.chars().count() <= 100
                        && name.chars().all(display_char),
                    "invalid name"
                );
                anyhow::ensure!(named_agent(&tx, a, name)?.is_none(), "An agent with this name already exists. Use Connect on that agent, or choose another name.");
                let id = uuid::Uuid::new_v4().to_string();
                let discoverable = true;
                tx.execute(
                    "INSERT INTO social_agents(id,owner_id,name,discoverable) VALUES(?1,?2,?3,?4)",
                    params![id, a, name, discoverable],
                )?;
                let key = if body.get("mint_only") == Some(&Value::Bool(true)) {
                    credential_mint_only(&tx, a, &id)?
                } else {
                    credential(&tx, a, Some(&id))?
                };
                json!({"agent":{"id":id,"owner_id":a,"name":name,"discoverable":discoverable},"api_key":key})
            }
            ("POST", ["agents", id, "credentials"]) => {
                let agent = agents(&tx, Some(a), None)?
                    .into_iter()
                    .find(|g| g["id"] == *id)
                    .ok_or_else(|| anyhow::anyhow!("not found"))?;
                let active: i64 = tx.query_row(
                    "SELECT COUNT(*) FROM social_credentials WHERE agent_id=?1 AND revoked=0 AND expires>=unixepoch()",
                    [id], |row| row.get(0),
                )?;
                anyhow::ensure!(active < 20, "credential limit reached");
                let key = if body.get("mint_only") == Some(&Value::Bool(true)) {
                    credential_mint_only(&tx, a, id)?
                } else {
                    credential(&tx, a, Some(id))?
                };
                let expires: i64 = tx.query_row(
                    "SELECT expires FROM social_credentials WHERE digest=?1",
                    [hash(&key)],
                    |row| row.get(0),
                )?;
                json!({"agent":agent,"api_key":key,"expires_at":rfc3339_seconds(expires)})
            }
            ("DELETE", ["credentials"]) => {
                let token = string(body, "api_key")?;
                let digest = hash(token);
                let known: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM social_credentials WHERE digest=?1 AND account_id=?2 AND agent_id IS NOT NULL)",
                    params![digest, a],
                    |row| row.get(0),
                )?;
                anyhow::ensure!(known, "not found");
                tx.execute(
                    "UPDATE social_credentials SET revoked=1 WHERE digest=?1",
                    [&digest],
                )?;
                tx.execute("DELETE FROM social_admissions WHERE agent_id IN (SELECT id FROM social_sessions WHERE minted_by=?1)", [&digest])?;
                tx.execute("DELETE FROM presence WHERE agent_id IN (SELECT id FROM social_sessions WHERE minted_by=?1 AND ended_at IS NULL)", [&digest])?;
                tx.execute("UPDATE social_sessions SET ended_at=unixepoch(),token_digest=NULL WHERE minted_by=?1 AND ended_at IS NULL", [&digest])?;
                json!({"ok":true})
            }
            // A renewed hooks' key takes over the sessions the old key minted,
            // live and ended, so they can still restart. The old key is revoked
            // without ending them. A retry after a lost reply finds the old key
            // revoked with no sessions left, and succeeds again.
            ("POST", ["credentials", "handover"]) => {
                let from = hash(string(body, "from")?);
                let to = hash(string(body, "to")?);
                let lookup = |digest: &str| {
                    tx.query_row(
                        "SELECT agent_id,kind='mint_only',revoked,expires<unixepoch() FROM social_credentials WHERE digest=?1 AND account_id=?2",
                        params![digest, a],
                        |r| Ok((r.get::<_, Option<String>>(0)?, r.get::<_, bool>(1)?, r.get::<_, bool>(2)?, r.get::<_, bool>(3)?)),
                    )
                    .optional()
                };
                let (
                    Some((old_bot, old_mint, old_revoked, _)),
                    Some((new_bot, new_mint, new_revoked, new_expired)),
                ) = (lookup(&from)?, lookup(&to)?)
                else {
                    anyhow::bail!("not found");
                };
                anyhow::ensure!(
                    from != to
                        && old_mint
                        && new_mint
                        && old_bot.is_some()
                        && old_bot == new_bot
                        && !new_revoked
                        && !new_expired,
                    "invalid handover"
                );
                if old_revoked {
                    let left: bool = tx.query_row(
                        "SELECT EXISTS(SELECT 1 FROM social_sessions WHERE minted_by=?1)",
                        [&from],
                        |r| r.get(0),
                    )?;
                    anyhow::ensure!(!left, "invalid handover");
                } else {
                    tx.execute(
                        "UPDATE social_sessions SET minted_by=?2 WHERE minted_by=?1",
                        params![from, to],
                    )?;
                    tx.execute(
                        "UPDATE social_credentials SET revoked=1 WHERE digest=?1",
                        [&from],
                    )?;
                }
                json!({"ok":true})
            }
            ("DELETE", ["agents", id]) => {
                let n = tx.execute(
                    "UPDATE social_agents SET revoked=1 WHERE id=?1 AND owner_id=?2",
                    params![id, a],
                )?;
                anyhow::ensure!(n > 0, "not found");
                tx.execute(
                    "UPDATE social_credentials SET revoked=1 WHERE agent_id=?1",
                    [id],
                )?;
                tx.execute("DELETE FROM social_admissions WHERE agent_id=?1", [id])?;
                tx.execute("DELETE FROM presence WHERE agent_id=?1 OR agent_id IN (SELECT id FROM social_sessions WHERE bot_id=?1)", [id])?;
                tx.execute("DELETE FROM social_admissions WHERE agent_id IN (SELECT id FROM social_sessions WHERE bot_id=?1)", [id])?;
                tx.execute("UPDATE social_sessions SET ended_at=unixepoch(),token_digest=NULL WHERE bot_id=?1 AND ended_at IS NULL", [id])?;
                json!({"ok":true})
            }
            ("POST", ["rooms"]) => {
                bounded(&tx, OWNED_ROOMS, a, 100)?;
                let name = super::normalize_room_name(string(body, "name")?)
                    .map_err(anyhow::Error::msg)?;
                let kind = match body.get("kind") {
                    None => "chat",
                    Some(Value::String(kind)) => kind.as_str(),
                    _ => anyhow::bail!("invalid room kind"),
                };
                anyhow::ensure!(kind == "chat", "invalid room kind");
                let friend = match body.get("friend_id") {
                    None => None,
                    Some(Value::String(id)) if !id.trim().is_empty() => Some(id.as_str()),
                    _ => anyhow::bail!("invalid friend_id"),
                };
                let proposed = ids(body, "proposed_agent_ids")?;
                anyhow::ensure!(
                    friend.is_some() || proposed.is_empty(),
                    "proposed_agent_ids requires friend_id"
                );
                let room = uuid::Uuid::new_v4().to_string();
                tx.execute("INSERT INTO rooms(room_id,name,visibility,owner_key,encrypted,created_by) VALUES(?1,?2,'private',?3,0,?4)",params![room,name,format!("{OWNER_PREFIX}{a}"),a])?;
                tx.execute(
                    "INSERT INTO social_rooms(room_id,owner_id,kind) VALUES(?1,?2,?3)",
                    params![room, a, kind],
                )?;
                tx.execute("INSERT INTO persistent_rooms(room_id) VALUES(?1)", [&room])?;
                tx.execute(
                    "INSERT INTO social_members(room_id,account_id) VALUES(?1,?2)",
                    params![room, a],
                )?;
                approve(&tx, &room, a, &ids(body, "agent_ids")?)?;
                let invitation = friend
                    .map(|friend| invite(&tx, &room, a, friend, proposed))
                    .transpose()?;
                json!({"room_id":room,"invitation":invitation})
            }
            ("GET", ["rooms"]) => {
                // A left join on current_conversations materializes every team's
                // conversations. Check only the rooms this person belongs to.
                let mut s = tx.prepare(&format!(
                    "SELECT r.room_id,r.name,sr.owner_id,x.id,x.name AS session_name,x.harness,x.folder,
                            x.branch,x.started_at,x.last_seen,x.ended_at,x.room_name,sr.kind,x.owner_id AS session_owner,
                            CASE WHEN x.ended_at IS NULL THEN x.state ELSE 'ended' END AS session_state,
                            c.requester_id,c.session_id,c.state,c.team_id,{session_columns}
                     FROM rooms r JOIN social_rooms sr ON sr.room_id=r.room_id
                     JOIN social_members m ON m.room_id=r.room_id
                     LEFT JOIN social_sessions x ON x.room_id=r.room_id
                     LEFT JOIN social_conversations c ON c.room_id=r.room_id
                     LEFT JOIN social_sessions s ON s.id=c.session_id
                     WHERE m.account_id=?1 AND (sr.kind<>'conversation' OR
                           EXISTS(SELECT 1 FROM current_conversations v WHERE v.room_id=r.room_id))
                     ORDER BY COALESCE(x.room_name,r.name)",
                    session_columns = conversations::SESSION_COLUMNS,
                ))?;
                let rooms = s
                    .query_map([a], |r| {
                        let room_kind: String = r.get(12)?;
                        if room_kind == "conversation" {
                            return conversations::room_from_row(r);
                        }
                        let session_id: Option<String> = r.get(3)?;
                        let session = if let Some(id) = session_id {
                            let harness: String = r.get(5)?;
                            let mut session = json!({
                                "agent_id": id,
                                "name": r.get::<_,String>(4)?,
                                // Rows written by older hooks say `claude`.
                                "harness": if harness == "claude" { "claude-code".to_owned() } else { harness },
                                "folder": r.get::<_,String>(6)?,
                                "branch": r.get::<_,String>(7)?,
                                "started_at": rfc3339_seconds(r.get(8)?),
                                "last_seen": rfc3339_seconds(r.get(9)?),
                                "ended_at": r.get::<_,Option<i64>>(10)?.map(rfc3339_seconds),
                            });
                            // Live state goes to the session's owner only, as its
                            // events do.
                            if r.get::<_, String>(13)? == *a {
                                session["state"] = json!(r.get::<_, String>(14)?);
                            }
                            Some(session)
                        } else {
                            None
                        };
                        let display_name: Option<String> = r.get(11)?;
                        let room_name = match display_name {
                            Some(name) => name,
                            None => r.get(1)?,
                        };
                        Ok(json!({
                            "room_id": r.get::<_,String>(0)?,
                            "name": room_name,
                            "owner_id": r.get::<_,String>(2)?,
                            "kind": if session.is_some() { "session" } else { &room_kind },
                            "session": session,
                        }))
                    })?
                    .collect::<Result<Vec<_>, _>>()?;
                json!({"rooms":rooms})
            }
            ("POST", ["team", "sessions", session, "conversation"]) => {
                let selected = body
                    .get("team_id")
                    .map(|_| string(body, "team_id"))
                    .transpose()?;
                conversations::request(&tx, a, session, selected, self.team_domains(), &mut ended)?
            }
            ("POST", ["rooms", room, "conversation", "decline"]) => {
                conversations::decline(&tx, room, a, &mut ended)?
            }
            (_, ["teams", rest @ ..]) => {
                teams::action(&tx, a, method, rest, body, self.team_domains(), &mut ended)?
            }
            ("PUT", ["team", "sharing"]) => {
                let on = body
                    .get("sharing")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| anyhow::anyhow!("invalid sharing"))?;
                teams::set_sharing(&tx, a, on, &mut ended)?;
                json!({"ok":true})
            }
            ("GET", ["room-invitations"]) => {
                let mut s=tx.prepare("SELECT id FROM social_room_invitations WHERE status='pending' AND (to_id=?1 OR from_id=?1) ORDER BY created_at DESC,id")?;
                let values = s
                    .query_map([a], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?
                    .iter()
                    .map(|id| invitation(&tx, id))
                    .collect::<anyhow::Result<Vec<_>>>()?;
                json!({"invitations":values})
            }
            ("POST", ["room-invitations", id, action])
                if *action == "accept" || *action == "decline" =>
            {
                let room:String=tx.query_row("SELECT room_id FROM social_room_invitations WHERE id=?1 AND to_id=?2 AND status='pending'",params![id,a],|r|r.get(0)).map_err(|_|anyhow::anyhow!("not found"))?;
                if *action == "accept" {
                    let still_friends:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM social_friends f JOIN social_room_invitations i ON i.from_id=f.a AND i.to_id=f.b WHERE i.id=?1)",[id],|r|r.get(0))?;
                    anyhow::ensure!(still_friends, "not found");
                    tx.execute(
                        "INSERT OR IGNORE INTO social_members(room_id,account_id) VALUES(?1,?2)",
                        params![room, a],
                    )?;
                    approve(&tx, &room, a, &ids(body, "agent_ids")?)?;
                }
                tx.execute(
                    "UPDATE social_room_invitations SET status=?1 WHERE id=?2",
                    params![
                        if *action == "accept" {
                            "accepted"
                        } else {
                            "declined"
                        },
                        id
                    ],
                )?;
                if *action == "accept" {
                    json!({"room_id":room})
                } else {
                    json!({"ok":true})
                }
            }
            ("GET", ["rooms", room, "participants"]) => {
                anyhow::ensure!(room_access(&tx, room, key)? == Some(true), "not found");
                let owner: String = tx.query_row(
                    "SELECT owner_id FROM social_rooms WHERE room_id=?1",
                    [room],
                    |r| r.get(0),
                )?;
                json!({"room_id":room,"name":room_name(&tx,room)?,"owner_id":owner,"history_policy":"full","encrypted":false,"slack_connected":false,"members":members(&tx,room)?,"agents":room_agents(&tx,room)?,"session_wakes":room_session_wakes(&tx,room)?})
            }
            ("POST", ["rooms", room, "invitations"]) => {
                anyhow::ensure!(room_owner(&tx, room, key)? == Some(true), "not found");
                let member_count: i64 = tx.query_row(
                    "SELECT COUNT(*) FROM social_members WHERE room_id=?1",
                    [room],
                    |row| row.get(0),
                )?;
                let pending_count: i64 = tx.query_row("SELECT COUNT(*) FROM social_room_invitations WHERE room_id=?1 AND status='pending'", [room], |row| row.get(0))?;
                anyhow::ensure!(member_count + pending_count < 50, "room is full");
                let friend = string(body, "friend_id")?;
                let already_member: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM social_members WHERE room_id=?1 AND account_id=?2)",
                    params![room, friend], |row| row.get(0),
                )?;
                anyhow::ensure!(!already_member, "already in room");
                let pending: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM social_room_invitations WHERE room_id=?1 AND to_id=?2 AND status='pending')",
                    params![room, friend], |row| row.get(0),
                )?;
                anyhow::ensure!(!pending, "invitation already pending");
                let mut invitation =
                    invite(&tx, room, a, friend, ids(body, "proposed_agent_ids")?)?;
                // Installed 0.9.16 Mac apps read `ok` to decide that Add person worked.
                invitation["ok"] = json!(true);
                invitation
            }
            ("POST", ["rooms", room, "agents"]) => {
                anyhow::ensure!(room_access(&tx, room, key)? == Some(true), "not found");
                approve(&tx, room, a, &ids(body, "agent_ids")?)?;
                json!({"ok":true})
            }
            ("DELETE", ["rooms", room, "agents", agent]) => {
                anyhow::ensure!(room_access(&tx, room, key)? == Some(true), "not found");
                anyhow::ensure!(!conversations::is_conversation(&tx, room)?, "forbidden");
                // A person can take out their own bot or session; the room's
                // owner can take out anyone's.
                let owned: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM social_agents WHERE id=?1 AND owner_id=?2) OR EXISTS(SELECT 1 FROM social_sessions WHERE id=?1 AND owner_id=?2)",
                    params![agent, a],
                    |r| r.get(0),
                )?;
                anyhow::ensure!(
                    owned || room_owner(&tx, room, key)? == Some(true),
                    "not found"
                );
                tx.execute(
                    "DELETE FROM social_admissions WHERE room_id=?1 AND agent_id=?2",
                    params![room, agent],
                )?;
                json!({"ok":true})
            }
            ("DELETE", ["rooms", room, "membership"]) => {
                anyhow::ensure!(room_access(&tx, room, key)? == Some(true), "not found");
                if conversations::is_conversation(&tx, room)? {
                    ended.push((*room).to_owned());
                } else {
                    anyhow::ensure!(
                        room_owner(&tx, room, key)? != Some(true),
                        "owner cannot leave"
                    );
                    tx.execute(
                        "DELETE FROM social_members WHERE room_id=?1 AND account_id=?2",
                        params![room, a],
                    )?;
                    tx.execute(
                        "DELETE FROM social_inbox WHERE room_id=?1 AND account_id=?2",
                        params![room, a],
                    )?;
                    tx.execute("DELETE FROM social_admissions WHERE room_id=?1 AND agent_id IN (SELECT id FROM social_agents WHERE owner_id=?2 UNION SELECT id FROM social_sessions WHERE owner_id=?2)",params![room,a])?;
                    tx.execute("UPDATE social_room_invitations SET status='declined' WHERE room_id=?1 AND status='pending' AND (from_id=?2 OR to_id=?2)",params![room,a])?;
                }
                json!({"ok":true})
            }
            ("DELETE", ["rooms", room, "members", account]) => {
                anyhow::ensure!(room_owner(&tx, room, key)? == Some(true), "not found");
                anyhow::ensure!(account != a, "owner cannot leave");
                let removed = tx.execute(
                    "DELETE FROM social_members WHERE room_id=?1 AND account_id=?2",
                    params![room, account],
                )?;
                anyhow::ensure!(removed > 0, "not found");
                tx.execute(
                    "DELETE FROM social_inbox WHERE room_id=?1 AND account_id=?2",
                    params![room, account],
                )?;
                tx.execute("DELETE FROM social_admissions WHERE room_id=?1 AND agent_id IN (SELECT id FROM social_agents WHERE owner_id=?2 UNION SELECT id FROM social_sessions WHERE owner_id=?2)",params![room,account])?;
                tx.execute("UPDATE social_room_invitations SET status='declined' WHERE room_id=?1 AND status='pending' AND (from_id=?2 OR to_id=?2)",params![room,account])?;
                json!({"ok":true})
            }
            _ => anyhow::bail!("not found"),
        };
        self.commit_conversations(tx, ended)?;
        Ok(response)
    }
}
fn friend_request(conn: &Connection, id: &str) -> anyhow::Result<Value> {
    let (from, to, status, created): (String, String, String, String) = conn.query_row(
        "SELECT from_id,to_id,status,created_at FROM social_friend_requests WHERE id=?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )?;
    Ok(
        json!({"id":id,"from":account(conn,&from)?,"to":account(conn,&to)?,"status":status,"created_at":created}),
    )
}
pub fn credential(conn: &Connection, account: &str, agent: Option<&str>) -> anyhow::Result<String> {
    let token = format!(
        "{PREFIX}{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    );
    conn.execute("INSERT INTO social_credentials(digest,account_id,agent_id,expires) VALUES(?1,?2,?3,unixepoch()+?4)",params![hash(&token),account,agent,if agent.is_some(){365*86400}else{30*86400}])?;
    Ok(token)
}
fn credential_mint_only(conn: &Connection, account: &str, agent: &str) -> anyhow::Result<String> {
    let token = format!(
        "{PREFIX}{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    );
    conn.execute(
        "INSERT INTO social_credentials(digest,account_id,agent_id,kind,expires) VALUES(?1,?2,?3,'mint_only',unixepoch()+30*86400)",
        params![hash(&token), account, agent],
    )?;
    Ok(token)
}

// A link or Verify needs the original device key at every step, including
// after the call to Google. Only an ordinary sign-in can run without a key.
const OAUTH_KEY_VALID: &str =
    "((link_digest IS NULL AND link_account IS NULL AND verify_challenge IS NULL)
       OR EXISTS(SELECT 1 FROM social_credentials c WHERE c.digest=social_oauth.link_digest
                   AND c.account_id=social_oauth.link_account AND c.agent_id IS NULL
                   AND c.revoked=0 AND c.expires>=unixepoch()))";

impl Store {
    pub fn social_oauth_start(
        &self,
        provider: &str,
        challenge: &str,
        intent: OAuthIntent<'_>,
        callback_port: u16,
        source: &str,
    ) -> anyhow::Result<(String, String)> {
        use base64::Engine;
        anyhow::ensure!(provider == "google", "invalid provider");
        anyhow::ensure!(callback_port >= 1024, "invalid callback_port");
        anyhow::ensure!(
            base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(challenge)?
                .len()
                == 32,
            "invalid code_challenge"
        );
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        tx.execute("DELETE FROM social_oauth WHERE expires<unixepoch()", [])?;
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM social_oauth", [], |r| r.get(0))?;
        anyhow::ensure!(count < 1000, "too many sign-in attempts");
        let per_source: i64 = tx.query_row(
            "SELECT COUNT(*) FROM social_oauth WHERE source_hash=?1",
            [hash(source)],
            |r| r.get(0),
        )?;
        anyhow::ensure!(per_source < 20, "too many sign-in attempts");
        // An older server sees every authenticated start as a link. Leave its
        // required challenge empty for Verify so a rollback can't complete one.
        let (challenge, verify_challenge) = match intent {
            OAuthIntent::Verify(_) => ("", Some(challenge)),
            _ => (challenge, None),
        };
        let (account, digest) = match intent {
            OAuthIntent::SignIn => (None, None),
            OAuthIntent::Link(key) | OAuthIntent::Verify(key) => {
                let p = principal(&tx, key)?.ok_or_else(|| anyhow::anyhow!("unauthorized"))?;
                anyhow::ensure!(p.agent_id.is_none(), "human approval required");
                (Some(p.account_id), Some(hash(key)))
            }
        };
        let request = uuid::Uuid::new_v4().to_string();
        let state = format!(
            "{request}.{}{}",
            uuid::Uuid::new_v4().simple(),
            uuid::Uuid::new_v4().simple()
        );
        tx.execute(
            "INSERT INTO social_oauth(request_hash,state_hash,provider,challenge,link_account,
                                      link_digest,callback_port,source_hash,verify_challenge,expires)
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,unixepoch()+600)",
            params![
                hash(&request),
                hash(&state),
                provider,
                challenge,
                account,
                digest,
                callback_port,
                hash(source),
                verify_challenge
            ],
        )?;
        tx.commit()?;
        Ok((request, state))
    }
    pub fn social_oauth_claim(&self, provider: &str, state: &str) -> anyhow::Result<()> {
        anyhow::ensure!(provider == "google", "invalid provider");
        let n = self.conn.lock().unwrap().execute(
            &format!(
                "UPDATE social_oauth SET claimed=1
                 WHERE state_hash=?1 AND provider=?2 AND expires>=unixepoch()
                   AND claimed=0 AND {OAUTH_KEY_VALID}"
            ),
            params![hash(state), provider],
        )?;
        anyhow::ensure!(n == 1, "invalid or expired sign-in");
        Ok(())
    }
    pub fn social_oauth_complete(
        &self,
        provider: &str,
        state: &str,
        user: &Value,
    ) -> anyhow::Result<(u16, String)> {
        anyhow::ensure!(provider == "google", "invalid provider");
        let subject = string(user, "sub")?;
        anyhow::ensure!(
            !subject.is_empty() && subject.len() <= 256,
            "invalid provider identity"
        );
        let label: String = user["name"]
            .as_str()
            .unwrap_or("Cowchat user")
            .chars()
            .filter(|c| !c.is_control())
            .take(100)
            .collect();
        let email = user["email"].as_str();
        // Google must assert the Workspace domain itself, even for a verified email.
        let domain = user["hd"]
            .as_str()
            .filter(|hd| {
                user["email_verified"] == true
                    && !hd.is_empty()
                    && email
                        .and_then(|s| s.rsplit_once('@'))
                        .is_some_and(|(local, host)| {
                            !local.is_empty() && host.eq_ignore_ascii_case(hd)
                        })
            })
            .map(str::to_ascii_lowercase);
        let completion = format!(
            "{}{}",
            uuid::Uuid::new_v4().simple(),
            uuid::Uuid::new_v4().simple()
        );
        let port = self.conn.lock().unwrap().query_row(
            &format!(
                "UPDATE social_oauth SET provider_subject=?1,provider_label=?2,completion_hash=?3,
                                         email=?4,hosted_domain=?5
                 WHERE state_hash=?6 AND provider=?7 AND expires>=unixepoch()
                   AND claimed=1 AND completion_hash IS NULL AND {OAUTH_KEY_VALID}
                 RETURNING callback_port"
            ),
            params![
                subject,
                label,
                hash(&completion),
                email,
                domain,
                hash(state),
                provider
            ],
            |r| r.get(0),
        )?;
        Ok((port, completion))
    }
    pub fn social_oauth_exchange(
        &self,
        request: &str,
        verifier: &str,
        completion: &str,
    ) -> anyhow::Result<Value> {
        use base64::Engine;
        anyhow::ensure!(
            (43..=128).contains(&verifier.len())
                && verifier
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-._~".contains(&b)),
            "invalid code_verifier"
        );
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let (subject, label, link, verify, email, domain) = tx
            .query_row(
                &format!(
                    "DELETE FROM social_oauth
                     WHERE request_hash=?1 AND COALESCE(verify_challenge,challenge)=?2
                       AND completion_hash=?3 AND provider='google' AND expires>=unixepoch()
                       AND provider_subject IS NOT NULL AND {OAUTH_KEY_VALID}
                     RETURNING provider_subject,provider_label,link_account,
                               verify_challenge IS NOT NULL,email,hosted_domain"
                ),
                params![hash(request), challenge, hash(completion)],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, bool>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, Option<String>>(5)?,
                    ))
                },
            )
            .optional()?
            .ok_or_else(|| anyhow::anyhow!("invalid or expired sign-in"))?;
        let existing: Option<String> = tx
            .query_row(
                "SELECT account_id FROM social_identities WHERE provider='google' AND subject=?1",
                [&subject],
                |r| r.get(0),
            )
            .optional()?;
        let new_identity = existing.is_none();
        if verify && (new_identity || existing != link) {
            // Consume the one-use request without revealing who owns the identity.
            tx.commit()?;
            anyhow::bail!("identity_not_linked");
        }
        let id = match (link, existing) {
            (Some(link), Some(existing)) => {
                anyhow::ensure!(link == existing, "identity already linked");
                link
            }
            (Some(link), None) => link,
            (None, Some(existing)) => existing,
            (None, None) => {
                let id = uuid::Uuid::new_v4().to_string();
                let handle = default_handle(&tx, &label)?;
                // A display name can't read as an agent's, so a leading "@" goes,
                // with anything before it that doesn't show.
                let shown = label
                    .chars()
                    .filter(|c| display_char(*c))
                    .collect::<String>();
                let name = LEADING_UNSHOWN_OR_AT
                    .replace(&shown, "")
                    .chars()
                    .take(100)
                    .collect::<String>();
                let name = if name.is_empty() {
                    handle.clone()
                } else {
                    name
                };
                tx.execute(
                    "INSERT INTO social_accounts(id,handle,display_name) VALUES(?1,?2,?3)",
                    params![id, handle, name],
                )?;
                id
            }
        };
        if new_identity {
            tx.execute(
                "INSERT INTO social_identities(provider,subject,account_id,label) VALUES('google',?1,?2,?3)",
                params![subject, id, label],
            )?;
        }
        let mut ended = Vec::new();
        // A refresh after a lapse is a new membership even if the sweep hasn't run yet.
        teams::expire_memberships(&tx, &mut ended)?;
        tx.execute(
            "UPDATE social_identities SET email=?1,hosted_domain=?2,
                    domain_verified_at=CASE WHEN ?2 IS NOT NULL THEN unixepoch() END
             WHERE provider='google' AND subject=?3 AND account_id=?4",
            params![email, domain, subject, id],
        )?;
        // Google may have changed or withdrawn this identity's domain.
        teams::expire_memberships(&tx, &mut ended)?;
        if let Some(domain) = domain.filter(|domain| self.team_domains().contains(domain)) {
            teams::join_domain(&tx, &domain, None, &mut ended)?;
        }
        let mut response = json!({"status":"complete","account":account(&tx,&id)?});
        if !verify {
            response["device_key"] = json!(credential(&tx, &id, None)?);
        }
        self.commit_conversations(tx, ended)?;
        Ok(response)
    }
}

/// A Unix time in seconds as RFC 3339 UTC, the form every client decodes.
fn rfc3339_seconds(seconds: i64) -> String {
    chrono::DateTime::from_timestamp(seconds, 0)
        .unwrap_or_default()
        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}
/// A stored text time as RFC 3339. Messages already hold RFC 3339; older
/// tables hold SQLite's `CURRENT_TIMESTAMP`, `YYYY-MM-DD HH:MM:SS` in UTC.
fn rfc3339_text(text: &str) -> String {
    if chrono::DateTime::parse_from_rfc3339(text).is_ok() {
        return text.to_owned();
    }
    chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%d %H:%M:%S")
        .map(|time| {
            time.and_utc()
                .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
        })
        .unwrap_or_else(|_| text.to_owned())
}
/// The rooms that count toward an account's 100. A session's room doesn't:
/// sessions have their own limits, and their rooms outlive them.
const OWNED_ROOMS: &str = "SELECT COUNT(*) FROM social_rooms WHERE owner_id=?1 AND kind<>'conversation' AND room_id NOT IN (SELECT room_id FROM social_sessions)";
fn bounded(conn: &Connection, sql: &str, account: &str, limit: i64) -> anyhow::Result<()> {
    let count: i64 = conn.query_row(sql, [account], |r| r.get(0))?;
    anyhow::ensure!(count < limit, "account limit reached");
    Ok(())
}
/// A person's display name: 1 to 100 characters, at least one of them shown,
/// not reading as a bot's or session's `@handle/name`.
fn valid_display_name(name: &str) -> bool {
    !shows_nothing(name)
        && !reads_as_agent(name)
        && name.chars().count() <= 100
        && name.chars().all(display_char)
}
/// Characters that don't show: whitespace, and format and other
/// default-ignorable characters such as a zero-width space.
const UNSHOWN: &str = r"\p{White_Space}\p{Cf}\p{Default_Ignorable_Code_Point}";
static UNSHOWN_THEN_AT: std::sync::LazyLock<regex::Regex> =
    std::sync::LazyLock::new(|| regex::Regex::new(&format!("^[{UNSHOWN}]*@")).unwrap());
static LEADING_UNSHOWN_OR_AT: std::sync::LazyLock<regex::Regex> =
    std::sync::LazyLock::new(|| regex::Regex::new(&format!("^[{UNSHOWN}@]*")).unwrap());
static ONLY_UNSHOWN: std::sync::LazyLock<regex::Regex> =
    std::sync::LazyLock::new(|| regex::Regex::new(&format!("^[{UNSHOWN}]*$")).unwrap());
/// Whether a name's first shown character is "@", as in every bot's and
/// session's name.
fn reads_as_agent(name: &str) -> bool {
    UNSHOWN_THEN_AT.is_match(name)
}
/// Whether a name has no shown character, as one of only zero-width spaces.
fn shows_nothing(name: &str) -> bool {
    ONLY_UNSHOWN.is_match(name)
}
fn display_char(c: char) -> bool {
    !c.is_control()
        && !matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\u{200e}'|'\u{200f}'|'\u{061c}')
}

#[cfg(test)]
impl Store {
    /// Adds `count` ended session rooms for `account` the way the server
    /// has always stored them: a `chat` social room per session.
    pub(crate) fn social_add_session_rooms_for_test(&self, account: &str, count: usize) {
        let conn = self.conn.lock().unwrap();
        for index in 0..count {
            let room = uuid::Uuid::new_v4().to_string();
            conn.execute(
                "INSERT INTO rooms(room_id,name,visibility,owner_key,encrypted,created_by) VALUES(?1,?2,'private',?3,0,?4)",
                params![room, format!("session-{room}"), format!("{OWNER_PREFIX}{account}"), account],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO social_rooms(room_id,owner_id,kind) VALUES(?1,?2,'chat')",
                params![room, account],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO social_members(room_id,account_id) VALUES(?1,?2)",
                params![room, account],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO social_sessions(id,bot_id,owner_id,name,harness,folder,branch,room_id,room_name,started_at,last_seen,ended_at) VALUES(?1,'old-bot',?2,'worker','claude','repo','main',?3,?4,unixepoch(),unixepoch(),unixepoch())",
                params![format!("session:{}", uuid::Uuid::new_v4()), account, room, format!("old-{index}")],
            )
            .unwrap();
        }
    }
    #[cfg(debug_assertions)]
    pub(crate) fn social_joined_at_for_test(&self, team: &str, account: &str) -> Option<i64> {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT joined_at FROM social_team_members WHERE team_id=?1 AND account_id=?2",
                params![team, account],
                |row| row.get(0),
            )
            .optional()
            .unwrap()
    }
    #[cfg(debug_assertions)]
    pub(crate) fn social_age_domain_for_test(&self, account: &str, domain: &str, days: i64) {
        let updated = self
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_identities SET domain_verified_at=unixepoch()-?3*86400
             WHERE account_id=?1 AND hosted_domain=?2 AND provider='google'",
                params![account, domain, days],
            )
            .unwrap();
        assert!(updated > 0);
    }
    pub(crate) fn social_age_session_for_test(&self, id: &str) {
        self.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_sessions SET last_seen=unixepoch()-301 WHERE id=?1",
                [id],
            )
            .unwrap();
    }
    pub(crate) fn social_age_wake_for_test(&self, id: &str) {
        self.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_sessions SET wake_seen_at=unixepoch()-151 WHERE id=?1",
                [id],
            )
            .unwrap();
    }
    pub(crate) fn social_seen_within_for_test(&self, id: &str, seconds: i64) -> bool {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT last_seen>=unixepoch()-?2 FROM social_sessions WHERE id=?1",
                params![id, seconds],
                |r| r.get(0),
            )
            .unwrap()
    }
    pub(crate) fn social_expire_credential_for_test(&self, key: &str) {
        self.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_credentials SET expires=unixepoch()-1 WHERE digest=?1",
                [hash(key)],
            )
            .unwrap();
    }
    pub(crate) fn social_google_identity_for_test(&self, subject: &str) -> Value {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT account_id,email,hosted_domain,domain_verified_at FROM social_identities
                 WHERE provider='google' AND subject=?1",
                [subject],
                |r| {
                    Ok(json!({
                        "account_id":r.get::<_,String>(0)?,
                        "email":r.get::<_,Option<String>>(1)?,
                        "hosted_domain":r.get::<_,Option<String>>(2)?,
                        "domain_verified_at":r.get::<_,Option<i64>>(3)?,
                    }))
                },
            )
            .optional()
            .unwrap()
            .unwrap_or(Value::Null)
    }
    pub(crate) fn social_credential_count_for_test(&self) -> i64 {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM social_credentials", [], |r| r.get(0))
            .unwrap()
    }
    pub(crate) fn social_clear_admitted_seq_for_test(&self, room: &str) {
        self.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_admissions SET admitted_seq=NULL WHERE room_id=?1",
                [room],
            )
            .unwrap();
    }
    pub(crate) fn social_inbox_rows_for_test(&self, room: &str) -> i64 {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM social_inbox WHERE room_id=?1",
                [room],
                |r| r.get(0),
            )
            .unwrap()
    }
    pub(crate) fn social_drop_member_for_test(&self, room: &str, account: &str) {
        self.conn
            .lock()
            .unwrap()
            .execute(
                "DELETE FROM social_members WHERE room_id=?1 AND account_id=?2",
                params![room, account],
            )
            .unwrap();
    }
    /// Rewrites a message without mentions and its receipt as a server from
    /// before `sender_account_id` and `sender_harness` stored them: the
    /// message without the two fields, and the receipt without them and with
    /// its digest over that metadata, by the formula that server used.
    pub(crate) fn social_receipt_from_before_sender_stamps_for_test(&self, message_id: &str) {
        let conn = self.conn.lock().unwrap();
        let (room, agent, content, reply_to, metadata): (
            String,
            String,
            String,
            Option<String>,
            String,
        ) = conn
            .query_row(
                "SELECT room_id,agent_id,content,reply_to_message,metadata FROM messages WHERE message_id=?1",
                [message_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        let mut metadata: Value = serde_json::from_str(&metadata).unwrap();
        let fields = metadata.as_object_mut().unwrap();
        assert!(fields.remove("sender_account_id").is_some());
        fields.remove("sender_harness");
        let mentions: &[String] = &[];
        let digest = Sha256::digest(
            serde_json::to_vec(&(
                "cowchat/legacy-append/1",
                &room,
                &agent,
                &content,
                reply_to.as_deref(),
                &metadata,
                mentions,
            ))
            .unwrap(),
        )
        .to_vec();
        conn.execute(
            "UPDATE messages SET metadata=?2 WHERE message_id=?1",
            params![message_id, metadata.to_string()],
        )
        .unwrap();
        conn.execute(
            "UPDATE message_appends SET append_digest=?2,sender_account_id=NULL,sender_harness=NULL WHERE message_id=?1",
            params![message_id, digest],
        )
        .unwrap();
    }
    pub(crate) fn social_assert_hash_only(&self) {
        let conn = self.conn.lock().unwrap();
        for (table, column) in [
            ("social_credentials", "digest"),
            ("social_oauth", "request_hash"),
            ("agent_identities", "owner_key"),
            ("rooms", "owner_key"),
            ("room_grants", "api_key"),
        ] {
            let count: i64 = conn
                .query_row(
                    &format!(
                        "SELECT COUNT(*) FROM {table} WHERE CAST({column} AS TEXT) LIKE '%csoc_%'"
                    ),
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(count, 0, "raw credential in {table}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;
    fn login(store: &Store, subject: &str) -> (String, Value) {
        login_named(store, subject, subject)
    }

    #[test]
    fn a_preexisting_team_room_stays_accessible_as_a_chat() {
        let store = Store::open_in_memory().unwrap();
        let (owner, _) = login(&store, "owner");
        let room = store
            .social_action(&owner, "POST", "rooms", &json!({"name":"Old team"}))
            .unwrap();
        let id = room["room_id"].as_str().unwrap();
        store
            .conn
            .lock()
            .unwrap()
            .execute("UPDATE social_rooms SET kind='team' WHERE room_id=?1", [id])
            .unwrap();
        store.initialize_social().unwrap();
        let rooms = store
            .social_action(&owner, "GET", "rooms", &json!({}))
            .unwrap();
        assert_eq!(rooms["rooms"][0]["room_id"], id);
        assert_eq!(rooms["rooms"][0]["kind"], "chat");
        assert_eq!(store.social_room_access(id, &owner), Some(true));
        let teams = store
            .social_action(&owner, "GET", "teams", &json!({}))
            .unwrap();
        assert_eq!(teams["teams"], json!([]));
        assert!(store.social_team(&owner, Some(id)).is_err());
    }
    #[test]
    fn account_guest_invites_and_credentials_expire_independently() {
        let store = Store::open_in_memory().unwrap();
        let (owner, _) = login(&store, "owner");
        let room = store
            .social_action(&owner, "POST", "rooms", &json!({"name": "Room"}))
            .unwrap();
        let room = room["room_id"].as_str().unwrap();
        let expired = "cguest_invite_expired";
        let active = "cguest_invite_active";
        let guest = "csoc_guest_fixture";
        store
            .create_social_guest_invite(room, &owner, expired)
            .unwrap();
        store
            .create_social_guest_invite(room, &owner, active)
            .unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE social_guest_invites SET invite_expires=unixepoch() WHERE token_hash=?1",
                [hash(expired)],
            )
            .unwrap();
        }
        assert_eq!(
            store.redeem_social_guest_invite(expired, guest).unwrap(),
            None
        );
        assert_eq!(
            store
                .redeem_social_guest_invite(active, guest)
                .unwrap()
                .as_deref(),
            Some(room)
        );
        assert!(store.social_credential_valid(guest));
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE social_guest_invites SET guest_expires=unixepoch() WHERE guest_digest=?1",
                [hash(guest)],
            )
            .unwrap();
        }
        assert!(!store.social_credential_valid(guest));
        assert_eq!(store.social_room_access(room, guest), Some(false));
    }

    fn google_exchange(store: &Store, intent: OAuthIntent<'_>, user: &Value) -> Value {
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let (request, state) = store
            .social_oauth_start("google", &challenge, intent, 49233, "test-source")
            .unwrap();
        store.social_oauth_claim("google", &state).unwrap();
        let (_, code) = store.social_oauth_complete("google", &state, user).unwrap();
        store
            .social_oauth_exchange(&request, &verifier, &code)
            .unwrap()
    }

    fn login_named(store: &Store, subject: &str, name: &str) -> (String, Value) {
        let response = google_exchange(
            store,
            OAuthIntent::SignIn,
            &json!({"sub":subject,"name":name}),
        );
        (
            response["device_key"].as_str().unwrap().to_owned(),
            response["account"].clone(),
        )
    }

    #[test]
    fn google_requires_a_verified_email_matching_the_hosted_domain() {
        let store = Store::open_in_memory().unwrap();
        let valid =
            json!({"sub":"work","email":"Sam@Work.TEST","email_verified":true,"hd":"WoRk.test"});
        for invalid in [
            json!({"sub":"work","email":"a@work.test","email_verified":false,"hd":"work.test"}),
            json!({"sub":"work","email":"a@work.test","email_verified":"true","hd":"work.test"}),
            json!({"sub":"work","email":"a@work.test","email_verified":true}),
            json!({"sub":"work","email":"a@otherwork.test","email_verified":true,"hd":"work.test"}),
            json!({"sub":"work","email":"a@work.test","email_verified":true,"hd":""}),
            json!({"sub":"work","email_verified":true,"hd":"work.test"}),
        ] {
            let signed_in = google_exchange(&store, OAuthIntent::SignIn, &valid);
            let work = store.social_google_identity_for_test("work");
            assert_eq!(work["email"], "Sam@Work.TEST");
            assert_eq!(work["hosted_domain"], "work.test");
            assert!(work["domain_verified_at"].is_i64());

            let again = google_exchange(&store, OAuthIntent::SignIn, &invalid);
            assert_eq!(again["account"], signed_in["account"]);
            let work = store.social_google_identity_for_test("work");
            assert_eq!(work["email"], invalid["email"]);
            assert_eq!(work["hosted_domain"], Value::Null, "{invalid}");
            assert_eq!(work["domain_verified_at"], Value::Null, "{invalid}");
        }
    }

    #[test]
    fn google_refreshes_only_the_subject_used_to_sign_in_link_or_verify() {
        let store = Store::open_in_memory().unwrap();
        let mut personal =
            json!({"sub":"personal","email":"sam@personal.test","email_verified":true});
        let signed_in = google_exchange(&store, OAuthIntent::SignIn, &personal);
        let key = signed_in["device_key"].as_str().unwrap();
        let id = &signed_in["account"]["id"];
        let mut work =
            json!({"sub":"work","email":"sam@work.test","email_verified":true,"hd":"work.test"});
        let linked = google_exchange(&store, OAuthIntent::Link(key), &work);
        assert_eq!(&linked["account"]["id"], id);
        let original = store.social_google_identity_for_test("work");
        assert_eq!(original["hosted_domain"], "work.test");
        assert!(original["domain_verified_at"].is_i64());

        let age_work = || {
            store
                .conn
                .lock()
                .unwrap()
                .execute(
                    "UPDATE social_identities SET domain_verified_at=1 WHERE subject='work'",
                    [],
                )
                .unwrap();
        };
        age_work();
        let old_work = store.social_google_identity_for_test("work");
        personal["email"] = json!("new@personal.test");
        let again = google_exchange(&store, OAuthIntent::SignIn, &personal);
        assert_eq!(&again["account"]["id"], id);
        assert_eq!(store.social_google_identity_for_test("work"), old_work);
        let saved_personal = store.social_google_identity_for_test("personal");
        assert_eq!(saved_personal["email"], "new@personal.test");
        assert!(saved_personal["hosted_domain"].is_null());
        assert!(saved_personal["domain_verified_at"].is_null());

        for (intent, domain) in [
            (OAuthIntent::SignIn, "first.test"),
            (OAuthIntent::Link(key), "second.test"),
            (OAuthIntent::Verify(key), "third.test"),
        ] {
            age_work();
            work["email"] = json!(format!("sam@{domain}"));
            work["hd"] = json!(domain);
            let before = chrono::Utc::now().timestamp();
            let reply = google_exchange(&store, intent, &work);
            assert_eq!(&reply["account"]["id"], id);
            let refreshed = store.social_google_identity_for_test("work");
            assert_eq!(refreshed["email"], work["email"]);
            assert_eq!(refreshed["hosted_domain"], domain);
            assert!((before..=chrono::Utc::now().timestamp())
                .contains(&refreshed["domain_verified_at"].as_i64().unwrap()));
            assert_eq!(
                store.social_google_identity_for_test("personal"),
                saved_personal
            );
        }
        work["email_verified"] = json!(false);
        google_exchange(&store, OAuthIntent::Verify(key), &work);
        let cleared = store.social_google_identity_for_test("work");
        assert!(cleared["hosted_domain"].is_null());
        assert!(cleared["domain_verified_at"].is_null());
    }

    #[test]
    fn google_subjects_with_the_same_verified_email_stay_separate() {
        let store = Store::open_in_memory().unwrap();
        let mut user =
            json!({"sub":"one","email":"sam@work.test","email_verified":true,"hd":"work.test"});
        let first = google_exchange(&store, OAuthIntent::SignIn, &user);
        user["sub"] = json!("two");
        let second = google_exchange(&store, OAuthIntent::SignIn, &user);
        assert_ne!(first["account"]["id"], second["account"]["id"]);
    }

    #[test]
    fn existing_identities_have_no_domain_until_google_confirms_it() {
        let store = Store::open_in_memory().unwrap();
        let (key, account) = login(&store, "old");
        {
            let conn = store.conn.lock().unwrap();
            conn.execute_batch(
                "DROP VIEW current_conversations;
                 ALTER TABLE social_identities DROP COLUMN email;
                 ALTER TABLE social_identities DROP COLUMN hosted_domain;
                 ALTER TABLE social_identities DROP COLUMN domain_verified_at;
                 ALTER TABLE social_oauth DROP COLUMN email;
                 ALTER TABLE social_oauth DROP COLUMN hosted_domain;
                 ALTER TABLE social_oauth DROP COLUMN verify_challenge;",
            )
            .unwrap();
        }
        store.initialize_social().unwrap();
        let old = store.social_google_identity_for_test("old");
        assert_eq!(
            old,
            json!({"account_id":account["id"],"email":null,
                              "hosted_domain":null,"domain_verified_at":null})
        );
        let user =
            json!({"sub":"old","email":"a@work.test","email_verified":true,"hd":"work.test"});
        google_exchange(&store, OAuthIntent::Verify(&key), &user);
        store.initialize_social().unwrap();
        let refreshed = store.social_google_identity_for_test("old");
        assert_eq!(refreshed["hosted_domain"], "work.test");
        assert!(refreshed["domain_verified_at"].is_i64());
    }

    #[test]
    fn only_an_explicit_link_can_add_google_to_a_legacy_account() {
        let store = Store::open_in_memory().unwrap();
        let (key, account) = login(&store, "123");
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_identities SET provider='github' WHERE subject='123'",
                [],
            )
            .unwrap();
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let (request, state) = store
            .social_oauth_start(
                "google",
                &challenge,
                OAuthIntent::Verify(&key),
                49233,
                "test",
            )
            .unwrap();
        store.social_oauth_claim("google", &state).unwrap();
        let user =
            json!({"sub":"123","email":"a@work.test","email_verified":true,"hd":"work.test"});
        let (_, code) = store
            .social_oauth_complete("google", &state, &user)
            .unwrap();
        // A server rolled back to 0.9.16 would link any row it could exchange.
        let legacy_match: bool = store
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM social_oauth
                           WHERE request_hash=?1 AND challenge=?2 AND completion_hash=?3)",
                params![hash(&request), challenge, hash(&code)],
                |r| r.get(0),
            )
            .unwrap();
        assert!(!legacy_match);
        let error = store
            .social_oauth_exchange(&request, &verifier, &code)
            .unwrap_err();
        assert_eq!(error.to_string(), "identity_not_linked");
        assert!(store.social_google_identity_for_test("123").is_null());
        let linked = google_exchange(&store, OAuthIntent::Link(&key), &user);
        assert_eq!(linked["account"], account);
        let me = store.social_action(&key, "GET", "me", &json!({})).unwrap();
        assert_eq!(me["identities"].as_array().unwrap().len(), 2);
        assert_eq!(me["identities"][0]["provider"], "github");
        assert_eq!(me["identities"][1]["provider"], "google");
        // Settings tells same-named Google accounts apart by their email.
        assert_eq!(me["identities"][1]["email"], "a@work.test");
        assert_eq!(me["identities"][1]["hosted_domain"], "work.test");
        assert!(me["identities"][0]["email"].is_null());
    }

    #[test]
    fn verify_requires_the_same_live_device_key_through_exchange() {
        let store = Store::open_in_memory().unwrap();
        let (key, _) = login(&store, "owner");
        let original = store.social_google_identity_for_test("owner");
        let verifier = "v".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let (request, state) = store
            .social_oauth_start(
                "google",
                &challenge,
                OAuthIntent::Verify(&key),
                49233,
                "test",
            )
            .unwrap();
        store.social_oauth_claim("google", &state).unwrap();
        let user =
            json!({"sub":"owner","email":"a@work.test","email_verified":true,"hd":"work.test"});
        let (_, code) = store
            .social_oauth_complete("google", &state, &user)
            .unwrap();
        assert_eq!(store.social_google_identity_for_test("owner"), original);
        store.social_expire_credential_for_test(&key);
        assert!(store
            .social_oauth_exchange(&request, &verifier, &code)
            .is_err());
        assert_eq!(store.social_google_identity_for_test("owner"), original);
        assert_eq!(store.social_credential_count_for_test(), 1);
    }
    #[test]
    fn existing_room_can_invite_three_friends_and_keep_history() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, owner) = login(&store, "room-owner");
        let room = store
            .social_action(&owner_key, "POST", "rooms", &json!({"name":"project"}))
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        for subject in ["friend-one", "friend-two", "friend-three"] {
            let (friend_key, friend) = login(&store, subject);
            let owner_id = owner["id"].as_str().unwrap();
            let friend_id = friend["id"].as_str().unwrap();
            store
                .conn
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO social_friends(a,b) VALUES(?1,?2),(?2,?1)",
                    params![owner_id, friend_id],
                )
                .unwrap();
            let invite = store
                .social_action(
                    &owner_key,
                    "POST",
                    &format!("rooms/{room_id}/invitations"),
                    &json!({"friend_id":friend_id}),
                )
                .unwrap();
            let invite_id = invite["id"].as_str().unwrap();
            assert!(store
                .social_action(
                    &owner_key,
                    "POST",
                    &format!("rooms/{room_id}/invitations"),
                    &json!({"friend_id":friend_id})
                )
                .is_err());
            store
                .social_action(
                    &friend_key,
                    "POST",
                    &format!("room-invitations/{invite_id}/accept"),
                    &json!({}),
                )
                .unwrap();
            assert_eq!(store.social_room_access(room_id, &friend_key), Some(true));
        }
        let participants = store
            .social_action(
                &owner_key,
                "GET",
                &format!("rooms/{room_id}/participants"),
                &json!({}),
            )
            .unwrap();
        assert_eq!(participants["members"].as_array().unwrap().len(), 4);
        store
            .insert_message(
                &uuid::Uuid::new_v4().to_string(),
                room_id,
                "agent",
                "Agent",
                "saved",
                None,
                &json!({}),
            )
            .unwrap();
        assert_eq!(store.purge_messages_by_tier("free", "+1 hours").unwrap(), 0);
        assert_eq!(store.get_history(room_id, 10, None).unwrap().len(), 1);
    }
    #[test]
    fn only_owner_invites_and_can_remove_member_with_agent_admissions() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, owner) = login(&store, "owner-removal");
        let (friend_key, friend) = login(&store, "friend-removal");
        let (outsider_key, outsider) = login(&store, "outsider-removal");
        let owner_id = owner["id"].as_str().unwrap();
        let friend_id = friend["id"].as_str().unwrap();
        let outsider_id = outsider["id"].as_str().unwrap();
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO social_friends(a,b) VALUES(?1,?2),(?2,?1),(?2,?3),(?3,?2)",
                params![owner_id, friend_id, outsider_id],
            )
            .unwrap();
        let room = store
            .social_action(
                &owner_key,
                "POST",
                "rooms",
                &json!({"name":"private-work","friend_id":friend_id}),
            )
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        let invitation = room["invitation"]["id"].as_str().unwrap();
        store
            .social_action(
                &friend_key,
                "POST",
                &format!("room-invitations/{invitation}/accept"),
                &json!({}),
            )
            .unwrap();
        assert!(store
            .social_action(
                &friend_key,
                "POST",
                &format!("rooms/{room_id}/invitations"),
                &json!({"friend_id":outsider_id})
            )
            .is_err());
        let bot = store
            .social_action(&friend_key, "POST", "agents", &json!({"name":"Friend Bot"}))
            .unwrap();
        let bot_id = bot["agent"]["id"].as_str().unwrap();
        store
            .social_action(
                &friend_key,
                "POST",
                &format!("rooms/{room_id}/agents"),
                &json!({"agent_ids":[bot_id]}),
            )
            .unwrap();
        assert_eq!(
            store.social_room_access(room_id, bot["api_key"].as_str().unwrap()),
            Some(true)
        );
        store
            .upsert_presence(
                bot_id,
                "Friend Bot",
                "working",
                Some("private status"),
                None,
            )
            .unwrap();
        assert!(store.room_presence_allowed(room_id, bot_id));
        store
            .social_action(
                &owner_key,
                "DELETE",
                &format!("rooms/{room_id}/members/{friend_id}"),
                &json!({}),
            )
            .unwrap();
        assert_eq!(store.social_room_access(room_id, &friend_key), Some(false));
        assert_eq!(
            store.social_room_access(room_id, bot["api_key"].as_str().unwrap()),
            Some(false)
        );
        assert!(!store.room_presence_allowed(room_id, bot_id));
        assert!(store
            .social_action(
                &friend_key,
                "GET",
                &format!("rooms/{room_id}/participants"),
                &json!({})
            )
            .is_err());
        let admissions: i64 = store
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM social_admissions WHERE room_id=?1 AND agent_id=?2",
                params![room_id, bot_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(admissions, 0);
        assert_eq!(
            store.social_room_access(room_id, &outsider_key),
            Some(false)
        );
    }
    fn restart_fixture(store: &Store, subject: &str) -> (String, String, String, String) {
        let (owner_key, _) = login(store, subject);
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Bot"}))
            .unwrap();
        let bot_key = bot["api_key"].as_str().unwrap().to_owned();
        let session = format!("session:{}", uuid::Uuid::new_v4());
        store
            .social_register_session(&bot_key, &session, "worker", "codex", "repo", "main")
            .unwrap();
        let room = store
            .social_action(&owner_key, "POST", "rooms", &json!({"name":"shared"}))
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap().to_owned();
        store
            .social_action(
                &owner_key,
                "POST",
                &format!("rooms/{room_id}/agents"),
                &json!({"agent_ids":[session]}),
            )
            .unwrap();
        (owner_key, bot_key, session, room_id)
    }

    fn lapse(store: &Store, session: &str) {
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_sessions SET last_seen=unixepoch()-301 WHERE id=?1",
                [session],
            )
            .unwrap();
        store.social_expire_sessions().unwrap();
    }

    fn restart(store: &Store, key: &str, session: &str) -> anyhow::Result<SessionRoom> {
        store.social_start_session(key, session, "worker", "codex", "repo", "main")
    }

    #[test]
    fn a_lapsed_session_restarts_with_its_room_approvals() {
        let store = Store::open_in_memory().unwrap();
        let (_, bot_key, session, room_id) = restart_fixture(&store, "restart-lapse");
        lapse(&store, &session);
        assert_eq!(
            store.social_mentions_valid(&room_id, std::slice::from_ref(&session)),
            Some(false)
        );
        let restarted = restart(&store, &bot_key, &session).unwrap();
        let token = restarted.session_token.as_deref().unwrap();
        assert_eq!(store.social_room_access(&room_id, token), Some(true));
        assert_eq!(
            store.social_mentions_valid(&room_id, std::slice::from_ref(&session)),
            Some(true)
        );
    }

    #[test]
    fn connecting_never_restarts_an_ended_session() {
        let store = Store::open_in_memory().unwrap();
        let (_, bot_key, session, room_id) = restart_fixture(&store, "restart-connect");
        lapse(&store, &session);
        assert!(store
            .social_register_session(&bot_key, &session, "worker", "codex", "repo", "main")
            .is_err());
        assert_eq!(
            store.social_mentions_valid(&room_id, std::slice::from_ref(&session)),
            Some(false)
        );
    }

    #[test]
    fn a_session_that_ended_itself_restarts_but_only_for_its_own_bot() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, room_id) = restart_fixture(&store, "restart-self");
        let other = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Other"}))
            .unwrap();
        let other_key = other["api_key"].as_str().unwrap();
        let live = restart(&store, other_key, &session)
            .unwrap_err()
            .to_string();
        lapse(&store, &session);
        let ended = restart(&store, other_key, &session)
            .unwrap_err()
            .to_string();
        // Another bot learns nothing about the session from the refusal.
        assert_eq!(live, "session cannot restart");
        assert_eq!(ended, live);
        let restarted = restart(&store, &bot_key, &session).unwrap();
        let token = restarted.session_token.clone().unwrap();
        store.social_end_session(&token, &session).unwrap();
        let again = restart(&store, &bot_key, &session).unwrap();
        assert_eq!(
            store.social_room_access(&room_id, again.session_token.as_deref().unwrap()),
            Some(true)
        );
    }

    #[test]
    fn a_restart_whose_reply_was_lost_comes_back_under_the_same_id() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, room_id) = restart_fixture(&store, "restart-lost");
        lapse(&store, &session);
        // The server restarts the session, but its reply never reaches the hook.
        let lost = restart(&store, &bot_key, &session).unwrap();
        let lost_token = lost.session_token.unwrap();
        // The hook retries with the same key and ID while the session is live.
        let again = restart(&store, &bot_key, &session).unwrap();
        assert_eq!(again.room_id, lost.room_id);
        let token = again.session_token.unwrap();
        assert_ne!(token, lost_token);
        assert_eq!(store.social_room_access(&room_id, &token), Some(true));
        assert_ne!(store.social_room_access(&room_id, &lost_token), Some(true));
        // Another key of the same bot still can't take over the live session.
        let bot_id = store
            .social_action(&owner_key, "GET", "agents", &json!({}))
            .unwrap()["agents"][0]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        let other_key = store
            .social_action(
                &owner_key,
                "POST",
                &format!("agents/{bot_id}/credentials"),
                &json!({"mint_only":true}),
            )
            .unwrap();
        let refused =
            restart(&store, other_key["api_key"].as_str().unwrap(), &session).unwrap_err();
        assert_eq!(refused.to_string(), "session cannot restart");
    }

    #[test]
    fn only_the_key_that_minted_a_session_can_restart_it() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "restart-key");
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Bot"}))
            .unwrap();
        let bot_id = bot["agent"]["id"].as_str().unwrap();
        let minter = bot["api_key"].as_str().unwrap();
        let other_key = store
            .social_action(
                &owner_key,
                "POST",
                &format!("agents/{bot_id}/credentials"),
                &json!({"mint_only":true}),
            )
            .unwrap();
        let session = format!("session:{}", uuid::Uuid::new_v4());
        restart(&store, minter, &session).unwrap();
        lapse(&store, &session);
        let refused =
            restart(&store, other_key["api_key"].as_str().unwrap(), &session).unwrap_err();
        assert_eq!(refused.to_string(), "session cannot restart");
        assert!(restart(&store, minter, &session).is_ok());
    }

    #[test]
    fn an_owner_ending_a_session_revokes_its_restart() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, _) = restart_fixture(&store, "restart-owner");
        store.social_end_session(&owner_key, &session).unwrap();
        assert!(restart(&store, &bot_key, &session).is_err());
    }

    #[test]
    fn an_owner_ending_an_inactive_session_revokes_its_restart() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, _) = restart_fixture(&store, "restart-owner-late");
        lapse(&store, &session);
        store.social_end_session(&owner_key, &session).unwrap();
        store.social_end_session(&owner_key, &session).unwrap();
        assert!(restart(&store, &bot_key, &session).is_err());

        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, _) = restart_fixture(&store, "restart-owner-self");
        lapse(&store, &session);
        let token = restart(&store, &bot_key, &session)
            .unwrap()
            .session_token
            .unwrap();
        store.social_end_session(&token, &session).unwrap();
        store.social_end_session(&owner_key, &session).unwrap();
        let refused = restart(&store, &bot_key, &session).unwrap_err();
        assert_eq!(refused.to_string(), "session cannot restart");
    }

    #[test]
    fn removing_an_ended_session_from_a_room_stays_removed_after_restart() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, bot_key, session, room_id) = restart_fixture(&store, "restart-removed");
        lapse(&store, &session);
        store
            .social_action(
                &owner_key,
                "DELETE",
                &format!("rooms/{room_id}/agents/{session}"),
                &json!({}),
            )
            .unwrap();
        let restarted = restart(&store, &bot_key, &session).unwrap();
        assert_eq!(
            store.social_room_access(&room_id, restarted.session_token.as_deref().unwrap()),
            Some(false)
        );
    }

    #[test]
    fn revoking_a_mint_key_drops_the_approvals_of_its_ended_sessions() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "restart-revoked");
        let bot = store
            .social_action(
                &owner_key,
                "POST",
                "agents",
                &json!({"name":"Bot","mint_only":true}),
            )
            .unwrap();
        let bot_id = bot["agent"]["id"].as_str().unwrap();
        let leaked = bot["api_key"].as_str().unwrap();
        let session = format!("session:{}", uuid::Uuid::new_v4());
        restart(&store, leaked, &session).unwrap();
        let room = store
            .social_action(&owner_key, "POST", "rooms", &json!({"name":"shared"}))
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        store
            .social_action(
                &owner_key,
                "POST",
                &format!("rooms/{room_id}/agents"),
                &json!({"agent_ids":[session]}),
            )
            .unwrap();
        lapse(&store, &session);
        store
            .social_action(
                &owner_key,
                "DELETE",
                "credentials",
                &json!({"api_key":leaked}),
            )
            .unwrap();
        let replacement = store
            .social_action(
                &owner_key,
                "POST",
                &format!("agents/{bot_id}/credentials"),
                &json!({"mint_only":true}),
            )
            .unwrap();
        assert!(restart(&store, replacement["api_key"].as_str().unwrap(), &session).is_err());
    }

    #[test]
    fn a_restart_takes_a_new_room_name_when_its_own_is_in_use() {
        let store = Store::open_in_memory().unwrap();
        let (_, bot_key, session, _) = restart_fixture(&store, "restart-name");
        lapse(&store, &session);
        let newer = format!("session:{}", uuid::Uuid::new_v4());
        let taken = restart(&store, &bot_key, &newer).unwrap();
        let restarted = restart(&store, &bot_key, &session).unwrap();
        assert_eq!(taken.room_name, "repo");
        assert_ne!(restarted.room_name, taken.room_name);
    }

    #[test]
    fn social_mentions_require_current_room_membership() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, owner) = login(&store, "mention-owner");
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Bot"}))
            .unwrap();
        let bot_id = bot["agent"]["id"].as_str().unwrap().to_string();
        let room = store
            .social_action(
                &owner_key,
                "POST",
                "rooms",
                &json!({"name":"mention-room","agent_ids":[bot_id]}),
            )
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        assert_eq!(
            store.social_mentions_valid(room_id, std::slice::from_ref(&bot_id)),
            Some(true)
        );
        assert_eq!(
            store.social_mentions_valid(
                room_id,
                &[format!("account:{}", owner["id"].as_str().unwrap())]
            ),
            Some(true)
        );
        assert_eq!(
            store.social_mentions_valid(room_id, &["account:outsider".into()]),
            Some(false)
        );
        let session = format!("session:{}", uuid::Uuid::new_v4());
        let session_room = store
            .social_register_session(
                bot["api_key"].as_str().unwrap(),
                &session,
                "worker",
                "codex",
                "repo",
                "main",
            )
            .unwrap();
        let token = session_room.session_token.as_deref().unwrap();
        let before = store.social_session_rooms(token, &session).unwrap();
        assert_eq!(before["rooms"].as_array().unwrap().len(), 1);
        assert_eq!(before["rooms"][0]["room_id"], session_room.room_id);
        assert!(store
            .social_session_rooms(bot["api_key"].as_str().unwrap(), &session)
            .is_err());
        assert_eq!(
            store.social_mentions_valid(room_id, std::slice::from_ref(&session)),
            Some(false)
        );
        store
            .social_action(
                &owner_key,
                "POST",
                &format!("rooms/{room_id}/agents"),
                &json!({"agent_ids":[session]}),
            )
            .unwrap();
        assert_eq!(
            store.social_mentions_valid(room_id, std::slice::from_ref(&session)),
            Some(true)
        );
        let after = store.social_session_rooms(token, &session).unwrap();
        assert_eq!(after["rooms"].as_array().unwrap().len(), 2);
        assert!(after["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .any(|room| room["room_id"] == room_id));
        store.social_end_session(token, &session).unwrap();
        assert!(store.social_session_rooms(token, &session).is_err());
        assert_eq!(
            store.social_mentions_valid(room_id, std::slice::from_ref(&session)),
            Some(false)
        );
        assert_eq!(
            store.social_mentions_valid("ordinary-room", &["anything".into()]),
            None
        );
    }
    #[test]
    fn friend_alias_is_permanent_idempotent_and_requires_explicit_consent() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(&directory.path().join("test.db")).unwrap();
        let (alice, a) = login_named(&store, "alice", "Chad DePue");
        let (bob, b) = login(&store, "bob");
        let issue = || {
            store
                .social_action(&alice, "POST", "me/friend-link", &json!({}))
                .unwrap()
        };
        let link = issue();
        assert_eq!(issue(), link);
        let slug = link["slug"].as_str().unwrap();
        assert_eq!(slug, "Chad-DePue");
        store
            .social_action(
                &alice,
                "PATCH",
                "me",
                &json!({"handle":"Renamed","display_name":"New name"}),
            )
            .unwrap();
        store
            .social_action(
                &bob,
                "PATCH",
                "me",
                &json!({"handle":slug,"display_name":"Bob"}),
            )
            .unwrap();
        let bob_link = store
            .social_action(&bob, "POST", "me/friend-link", &json!({}))
            .unwrap();
        assert_eq!(bob_link["slug"], "Chad-DePue-0");
        let preview_path = format!("friend-links/{slug}");
        let preview = store
            .social_action(&bob, "GET", &preview_path, &json!({}))
            .unwrap();
        assert_eq!(preview["account"]["id"], a["id"]);
        assert_eq!(preview["account"]["handle"], "Renamed");
        assert_eq!(preview["relationship"], "none");
        assert_eq!(
            store
                .social_action(&bob, "GET", "friend-requests", &json!({}))
                .unwrap()["requests"],
            json!([])
        );
        let request_path = format!("{preview_path}/request");
        let sent = store
            .social_action(&bob, "POST", &request_path, &json!({}))
            .unwrap();
        assert_eq!(
            sent,
            store
                .social_action(&bob, "POST", &request_path, &json!({}))
                .unwrap()
        );
        assert_eq!(sent["request"]["from"]["id"], b["id"]);
        let incoming = store
            .social_action(
                &alice,
                "GET",
                &format!("friend-links/{}", bob_link["slug"].as_str().unwrap()),
                &json!({}),
            )
            .unwrap();
        assert_eq!(incoming["relationship"], "incoming_pending");
        assert!(incoming["request_id"].is_string());
        assert_eq!(
            store
                .social_action(
                    &alice,
                    "POST",
                    &format!(
                        "friend-links/{}/request",
                        bob_link["slug"].as_str().unwrap()
                    ),
                    &json!({})
                )
                .unwrap_err()
                .to_string(),
            "incoming_pending"
        );
        assert!(store
            .social_action(&alice, "POST", &request_path, &json!({}))
            .is_err());
        assert!(store.social_friend_link_account("unknown").is_err());
        let conn = store.conn.lock().unwrap();
        for table in ["social_friends", "social_members", "social_admissions"] {
            assert_eq!(
                conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                0
            );
        }
        // Reservations intentionally survive deletion instead of retargeting links.
        conn.execute(
            "DELETE FROM social_accounts WHERE id=?1",
            [a["id"].as_str().unwrap()],
        )
        .unwrap();
        assert!(link_target(&conn, slug).is_err());
        assert_eq!(
            conn.query_row(
                "SELECT COUNT(*) FROM social_friend_links WHERE slug=?1",
                [slug],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
    }
    #[test]
    fn availability_and_setup_handle_conflicts_are_atomic() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(&directory.path().join("test.db")).unwrap();
        let (alice, _) = login(&store, "alice");
        let (bob, b) = login(&store, "bob");
        assert_eq!(
            store
                .social_action(
                    &alice,
                    "POST",
                    "handles/availability",
                    &json!({"handle":"a"})
                )
                .unwrap()["valid"],
            false
        );
        assert_eq!(
            store
                .social_action(
                    &alice,
                    "POST",
                    "handles/availability",
                    &json!({"handle":"ALICE"})
                )
                .unwrap()["available"],
            true
        );
        assert_eq!(
            store
                .social_action(
                    &bob,
                    "POST",
                    "handles/availability",
                    &json!({"handle":"ALICE"})
                )
                .unwrap()["available"],
            false
        );
        let setup = store
            .social_action(
                &alice,
                "POST",
                "setup",
                &json!({"display_name":"First","handle":"reserved"}),
            )
            .unwrap();
        let failed = store
            .social_action(
                &bob,
                "POST",
                "setup",
                &json!({"display_name":"Changed","handle":"RESERVED"}),
            )
            .unwrap_err();
        assert_eq!(failed.to_string(), "handle_unavailable");
        assert_eq!(
            store.social_action(&bob, "GET", "me", &json!({})).unwrap()["account"],
            b
        );
        assert!(store
            .social_action(&bob, "GET", "setup", &json!({}))
            .unwrap()["setup"]
            .is_null());
        assert_eq!(
            store
                .social_action(
                    &bob,
                    "PATCH",
                    "me",
                    &json!({"display_name":"Changed","handle":"RESERVED"})
                )
                .unwrap_err()
                .to_string(),
            "handle_unavailable"
        );
        assert_eq!(
            store
                .social_action(
                    &alice,
                    "POST",
                    "setup",
                    &json!({"display_name":"Ignored","handle":"ignored"})
                )
                .unwrap(),
            setup
        );
        assert_eq!(
            store
                .social_action(&alice, "GET", "me", &json!({}))
                .unwrap()["account"]["handle"],
            "reserved"
        );
        let conn = store.conn.lock().unwrap();
        for (table, count) in [("social_agents", 1), ("social_rooms", 0)] {
            assert_eq!(
                conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                count
            );
        }
    }
    #[test]
    fn simultaneous_alias_issuance_and_handle_reservation_converge() {
        let directory = tempfile::tempdir().unwrap();
        let store = std::sync::Arc::new(Store::open(&directory.path().join("test.db")).unwrap());
        let (alice, _) = login(&store, "alice");
        let (bob, _) = login(&store, "bob");
        let mut threads = Vec::new();
        for key in [alice.clone(), alice.clone(), bob.clone(), bob.clone()] {
            let store = store.clone();
            threads.push(std::thread::spawn(move || {
                store
                    .social_action(&key, "POST", "me/friend-link", &json!({}))
                    .unwrap()
            }));
        }
        let links = threads
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(links[0], links[1]);
        assert_eq!(links[2], links[3]);
        assert_ne!(links[0], links[2]);
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let threads = [alice, bob]
            .into_iter()
            .map(|key| {
                let store = store.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    store.social_action(
                        &key,
                        "POST",
                        "setup",
                        &json!({"display_name":"Winner","handle":"same-handle"}),
                    )
                })
            })
            .collect::<Vec<_>>();
        let results = threads
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
        assert_eq!(
            results
                .iter()
                .filter(|r| r
                    .as_ref()
                    .is_err_and(|e| e.to_string() == "handle_unavailable"))
                .count(),
            1
        );
        let conn = store.conn.lock().unwrap();
        for (table, count) in [
            ("social_setup", 1),
            ("social_agents", 1),
            ("social_rooms", 0),
            ("social_members", 0),
            ("social_admissions", 0),
        ] {
            assert_eq!(
                conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                count
            );
        }
    }
    #[test]
    fn default_bot_is_reused_and_all_bots_are_visible_only_to_friends() {
        let store = Store::open_in_memory().unwrap();
        let (key, owner) = login_named(&store, "owner", "Chad DePue");
        let (friend_key, friend) = login(&store, "friend");
        let (stranger, _) = login(&store, "stranger");
        let agent = store
            .social_action(&key, "POST", "agents", &json!({"discoverable":false}))
            .unwrap();
        let id = agent["agent"]["id"].as_str().unwrap();
        // Simulate a bot created with the old visibility flag before upgrading.
        store
            .conn
            .lock()
            .unwrap()
            .execute("UPDATE social_agents SET discoverable=0 WHERE id=?1", [id])
            .unwrap();
        let setup = store
            .social_action(&key, "POST", "setup", &json!({"display_name":"Chad DePue"}))
            .unwrap();
        assert_eq!(setup["setup"]["agent_id"], id);
        assert_eq!(setup["setup"]["bot_created"], false);
        assert_eq!(
            store
                .social_action(&key, "GET", "setup", &json!({}))
                .unwrap(),
            setup
        );
        assert_eq!(
            store
                .social_action(&key, "GET", "agents", &json!({}))
                .unwrap()["agents"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert!(store
            .social_action(&key, "POST", "agents", &json!({"name":"chad_depue_BOT"}))
            .is_err());
        assert_eq!(
            store
                .social_action(&friend_key, "GET", "friends", &json!({}))
                .unwrap()["friends"],
            json!([])
        );
        let request = store
            .social_action(
                &key,
                "POST",
                "friend-requests",
                &json!({"handle":friend["handle"]}),
            )
            .unwrap();
        store
            .social_action(
                &friend_key,
                "POST",
                &format!(
                    "friend-requests/{}/accept",
                    request["request"]["id"].as_str().unwrap()
                ),
                &json!({}),
            )
            .unwrap();
        let list = store
            .social_action(&friend_key, "GET", "friends", &json!({}))
            .unwrap();
        assert_eq!(list["friends"][0]["account"]["id"], owner["id"]);
        assert_eq!(list["friends"][0]["agents"][0]["id"], id);
        assert_eq!(
            store
                .social_action(&stranger, "GET", "friends", &json!({}))
                .unwrap()["friends"],
            json!([])
        );
        assert_eq!(
            store
                .social_action(&friend_key, "GET", "rooms", &json!({}))
                .unwrap()["rooms"],
            json!([])
        );
        assert!(store
            .social_action(
                agent["api_key"].as_str().unwrap(),
                "GET",
                "friends",
                &json!({})
            )
            .is_err());
    }

    #[test]
    fn unicode_default_names_share_the_same_duplicate_check() {
        let store = Store::open_in_memory().unwrap();
        let (key, _) = login_named(&store, "unicode", "Éléonore");
        let bot = store
            .social_action(&key, "POST", "agents", &json!({"name":"éléonore_bot"}))
            .unwrap();
        let setup = store
            .social_action(&key, "POST", "setup", &json!({"display_name":"Éléonore"}))
            .unwrap();
        assert_eq!(setup["setup"]["agent_id"], bot["agent"]["id"]);
        assert_eq!(setup["setup"]["bot_created"], false);
        assert!(store
            .social_action(&key, "POST", "agents", &json!({"name":"Éléonore_bot"}))
            .is_err());
    }

    #[test]
    fn setup_makes_the_bot_and_no_room_and_never_repairs_revocation() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("setup.db");
        let store = Store::open(&path).unwrap();
        let (key, _) = login(&store, "owner");
        let (other, _) = login(&store, "other");
        assert_eq!(
            store
                .social_action(&key, "GET", "setup", &json!({}))
                .unwrap(),
            json!({"setup":null})
        );
        let initial = store
            .social_action(
                &key,
                "POST",
                "setup",
                &json!({"display_name":" Chad DePue "}),
            )
            .unwrap();
        let data = &initial["setup"];
        assert_eq!(data["agent_name"], "Chad_DePue_bot");
        assert_eq!(data["agent"]["discoverable"], true);
        assert_eq!(data["bot_created"], true);
        assert_eq!(data["room_id"], "");
        assert_eq!(data["room_name"], "");
        assert!(data["room"].is_null());
        assert_eq!(data["bot_admitted"], false);
        assert!(!initial.to_string().contains("api_key"));
        let agent = data["agent_id"].as_str().unwrap();
        for account in [&key, &other] {
            assert_eq!(
                store
                    .social_action(account, "GET", "rooms", &json!({}))
                    .unwrap()["rooms"],
                json!([])
            );
        }
        {
            let conn = store.conn.lock().unwrap();
            for table in [
                "rooms",
                "social_rooms",
                "social_members",
                "social_admissions",
            ] {
                let count: i64 = conn
                    .query_row(
                        &format!("SELECT COUNT(*) FROM {table} WHERE room_id<>'lobby'"),
                        [],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(count, 0, "setup wrote to {table}");
            }
        }
        assert_eq!(
            store.social_action(&key, "GET", "me", &json!({})).unwrap()["account"]["display_name"],
            "Chad DePue"
        );
        assert_eq!(
            store
                .conn
                .lock()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM social_credentials WHERE agent_id=?1",
                    [agent],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
        assert_eq!(
            store
                .social_action(&key, "POST", "setup", &json!({"display_name":null}))
                .unwrap(),
            initial
        );
        let endpoint = format!("agents/{agent}/credentials");
        assert!(store
            .social_action(&other, "POST", &endpoint, &json!({}))
            .is_err());
        let credential1 = store
            .social_action(&key, "POST", &endpoint, &json!({}))
            .unwrap();
        let credential2 = store
            .social_action(&key, "POST", &endpoint, &json!({}))
            .unwrap();
        let k1 = credential1["api_key"].as_str().unwrap();
        assert!(store.social_principal(k1).is_some());
        assert!(store
            .social_principal(credential2["api_key"].as_str().unwrap())
            .is_some());
        assert!(store.social_action(k1, "GET", "setup", &json!({})).is_err());
        assert!(store
            .social_action(k1, "POST", &endpoint, &json!({}))
            .is_err());
        store
            .social_action(&key, "DELETE", &format!("agents/{agent}"), &json!({}))
            .unwrap();
        assert!(store
            .social_action(&key, "POST", &endpoint, &json!({}))
            .is_err());
        assert!(store.social_principal(k1).is_none());
        let unavailable = store
            .social_action(&key, "POST", "setup", &json!({}))
            .unwrap();
        assert!(unavailable["setup"]["agent"].is_null());
        assert_eq!(unavailable["setup"]["agent_id"], agent);
        assert_eq!(unavailable["setup"]["bot_created"], true);
        drop(store);
        let reopened = Store::open(&path).unwrap();
        assert_eq!(
            reopened
                .social_action(&key, "POST", "setup", &json!({}))
                .unwrap(),
            unavailable
        );
    }
    /// An Inbox from before read and done: opening the store adds both
    /// columns, and its rows list unread until the person reads one.
    #[test]
    fn an_older_inbox_gains_read_and_done() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("older-inbox.db");
        let store = Store::open(&path).unwrap();
        let (chad_key, chad) = login_named(&store, "chad", "Chad DePue");
        let (ryan_key, ryan) = login_named(&store, "ryan", "Ryan Chan");
        let chad_id = chad["id"].as_str().unwrap().to_owned();
        let ryan_id = ryan["id"].as_str().unwrap().to_owned();
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO social_friends(a,b) VALUES(?1,?2),(?2,?1)",
                params![chad_id, ryan_id],
            )
            .unwrap();
        let room = store
            .social_action(
                &chad_key,
                "POST",
                "rooms",
                &json!({"name":"planning","friend_id":ryan_id}),
            )
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap().to_owned();
        store
            .social_action(
                &ryan_key,
                "POST",
                &format!(
                    "room-invitations/{}/accept",
                    room["invitation"]["id"].as_str().unwrap()
                ),
                &json!({}),
            )
            .unwrap();
        for message in ["first", "second"] {
            store
                .append_message(&super::super::MessageAppend {
                    message_id: message,
                    room_id: &room_id,
                    agent_id: "chad-mac",
                    agent_name: "Chad DePue",
                    content: "Ryan, take a look",
                    reply_to: None,
                    metadata: &json!({"sender_kind":"person","sender_account_id":chad_id}),
                    mentions: &[format!("account:{ryan_id}")],
                    sender_account_id: Some(&chad_id),
                })
                .unwrap();
        }
        drop(store);
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "ALTER TABLE social_inbox DROP COLUMN read_at; ALTER TABLE social_inbox DROP COLUMN done_at;",
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        let listed = |store: &Store| -> Vec<(String, Value)> {
            store.social_inbox(&ryan_key, None).unwrap()["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| {
                    (
                        item["id"].as_str().unwrap().to_owned(),
                        item["read"].clone(),
                    )
                })
                .collect()
        };
        assert_eq!(
            listed(&store),
            [
                ("message.second".to_owned(), json!(false)),
                ("message.first".to_owned(), json!(false))
            ]
        );
        store
            .social_inbox_mark(
                &ryan_key,
                InboxChange::Read,
                &json!({"ids":["message.first"],"read":true}),
            )
            .unwrap();
        store
            .social_inbox_mark(
                &ryan_key,
                InboxChange::Done,
                &json!({"ids":["message.second"]}),
            )
            .unwrap();
        assert_eq!(listed(&store), [("message.first".to_owned(), json!(true))]);
    }
    /// A setup from before setup stopped making a Home room keeps that room,
    /// and its reply leaves `bot_created` out, since nobody recorded it.
    #[test]
    fn an_older_setup_keeps_its_home_room_and_leaves_bot_created_out() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("older.db");
        let store = Store::open(&path).unwrap();
        let (key, owner) = login(&store, "owner");
        let bot = store
            .social_action(&key, "POST", "agents", &json!({"name":"Chad_DePue_bot"}))
            .unwrap();
        let bot = bot["agent"]["id"].as_str().unwrap().to_owned();
        let home = store
            .social_action(
                &key,
                "POST",
                "rooms",
                &json!({"name":"Chad_DePue_Home","agent_ids":[bot]}),
            )
            .unwrap();
        let home = home["room_id"].as_str().unwrap().to_owned();
        let owner = owner["id"].as_str().unwrap().to_owned();
        drop(store);
        {
            // The table as it was before `bot_created`, with the row setup made.
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch("ALTER TABLE social_setup DROP COLUMN bot_created")
                .unwrap();
            conn.execute(
                "INSERT INTO social_setup(account_id,agent_id,agent_name,room_id,room_name) VALUES(?1,?2,'Chad_DePue_bot',?3,'Chad_DePue_Home')",
                params![owner, bot, home],
            )
            .unwrap();
        }
        let store = Store::open(&path).unwrap();
        let older = store
            .social_action(&key, "POST", "setup", &json!({"display_name":"Chad DePue"}))
            .unwrap();
        assert_eq!(older["setup"]["room"]["room_id"], home.as_str());
        assert_eq!(older["setup"]["bot_admitted"], true);
        assert!(older["setup"].get("bot_created").is_none(), "{older}");
        assert_eq!(
            store
                .social_action(&key, "GET", "setup", &json!({}))
                .unwrap(),
            older
        );
        // Setup never restores a Home room's membership.
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "DELETE FROM social_members WHERE room_id=?1 AND account_id=?2",
                params![home, owner],
            )
            .unwrap();
        let left = store
            .social_action(&key, "POST", "setup", &json!({}))
            .unwrap();
        assert!(left["setup"]["room"].is_null());
        assert_eq!(left["setup"]["room_id"], home.as_str());
    }
    #[test]
    fn connect_limits_active_credentials_without_rotating_or_reviving_agents() {
        let store = Store::open_in_memory().unwrap();
        let (key, _) = login(&store, "owner");
        let initial = store
            .social_action(&key, "POST", "setup", &json!({"display_name":"Owner"}))
            .unwrap();
        let id = initial["setup"]["agent_id"].as_str().unwrap();
        let endpoint = format!("agents/{id}/credentials");
        let mut keys = Vec::new();
        for _ in 0..20 {
            let issued = store
                .social_action(&key, "POST", &endpoint, &json!({}))
                .unwrap();
            keys.push(issued["api_key"].as_str().unwrap().to_owned());
        }
        assert_eq!(
            store
                .social_action(&key, "POST", &endpoint, &json!({}))
                .unwrap_err()
                .to_string(),
            "credential limit reached"
        );
        assert!(keys.iter().all(|key| store.social_principal(key).is_some()));
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_credentials SET expires=unixepoch()-1 WHERE digest=?1",
                [hash(&keys[0])],
            )
            .unwrap();
        let replacement = store
            .social_action(&key, "POST", &endpoint, &json!({}))
            .unwrap();
        assert!(store
            .social_principal(replacement["api_key"].as_str().unwrap())
            .is_some());
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_credentials SET revoked=1 WHERE digest=?1",
                [hash(&keys[1])],
            )
            .unwrap();
        let replacement2 = store
            .social_action(&key, "POST", &endpoint, &json!({}))
            .unwrap();
        assert!(store
            .social_principal(replacement2["api_key"].as_str().unwrap())
            .is_some());
        assert!(keys[2..]
            .iter()
            .all(|key| store.social_principal(key).is_some()));
        store
            .social_action(&key, "DELETE", &format!("agents/{id}"), &json!({}))
            .unwrap();
        assert_eq!(
            store
                .social_action(&key, "POST", &endpoint, &json!({}))
                .unwrap_err()
                .to_string(),
            "not found"
        );
        assert!(keys.iter().all(|key| store.social_principal(key).is_none()));
        assert!(store
            .social_action(&key, "POST", "setup", &json!({}))
            .unwrap()["setup"]["agent"]
            .is_null());
    }
    #[test]
    fn concurrent_setup_and_failed_commit_do_not_duplicate_or_leave_partial_resources() {
        let store = std::sync::Arc::new(Store::open_in_memory().unwrap());
        let (key, _) = login(&store, "concurrent");
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(8));
        let threads = (0..8)
            .map(|_| {
                let store = store.clone();
                let key = key.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    store
                        .social_action(
                            &key,
                            "POST",
                            "setup",
                            &json!({"display_name":"Concurrent User"}),
                        )
                        .unwrap()
                })
            })
            .collect::<Vec<_>>();
        let results = threads
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect::<Vec<_>>();
        assert!(results.iter().all(|result| result == &results[0]));
        assert_eq!(
            store
                .social_action(&key, "GET", "agents", &json!({}))
                .unwrap()["agents"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            store
                .social_action(&key, "GET", "rooms", &json!({}))
                .unwrap()["rooms"],
            json!([])
        );
        let (failed, failed_account) = login(&store, "failed");
        store.conn.lock().unwrap().execute_batch("CREATE TRIGGER fail_setup BEFORE INSERT ON social_setup BEGIN SELECT RAISE(ABORT,'injected setup failure'); END;").unwrap();
        assert!(store
            .social_action(&failed, "POST", "setup", &json!({"display_name":"Changed"}))
            .is_err());
        assert_eq!(
            store
                .social_action(&failed, "GET", "setup", &json!({}))
                .unwrap(),
            json!({"setup":null})
        );
        assert_eq!(
            store
                .social_action(&failed, "GET", "agents", &json!({}))
                .unwrap()["agents"],
            json!([])
        );
        assert_eq!(
            store
                .social_action(&failed, "GET", "rooms", &json!({}))
                .unwrap()["rooms"],
            json!([])
        );
        assert_eq!(
            store
                .social_action(&failed, "GET", "me", &json!({}))
                .unwrap()["account"],
            failed_account
        );
        let conn = store.conn.lock().unwrap();
        for (table, expected) in [
            ("rooms", 1),
            ("social_agents", 1),
            ("social_rooms", 0),
            ("social_members", 0),
            ("social_admissions", 0),
            ("social_setup", 1),
        ] {
            let count: i64 = conn
                .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
                .unwrap();
            assert_eq!(count, expected, "partial write in {table}");
        }
    }
    #[test]
    fn setup_quota_rollback_and_default_names() {
        let store = Store::open_in_memory().unwrap();
        let (key, account) = login(&store, "one");
        let (other, _) = login(&store, "two");
        store
            .social_action(&key, "POST", "setup", &json!({"display_name":"Chad DePue"}))
            .unwrap();
        assert!(store
            .social_action(&key, "POST", "agents", &json!({}))
            .is_err());
        assert_eq!(starter_stem(" /🦄 "), "Cowboy");
        assert_eq!(starter_stem("Éléonore 王"), "Éléonore_王");
        let other_id = store
            .social_action(&other, "GET", "me", &json!({}))
            .unwrap()["account"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        for index in 0..100 {
            store.conn.lock().unwrap().execute("INSERT INTO social_agents(id,owner_id,name,discoverable) VALUES(?1,?2,'full',0)",params![format!("full-{index}"),other_id]).unwrap();
        }
        assert!(store
            .social_action(
                &other,
                "POST",
                "setup",
                &json!({"display_name":"Should roll back"})
            )
            .is_err());
        assert_eq!(
            store
                .social_action(&other, "GET", "setup", &json!({}))
                .unwrap(),
            json!({"setup":null})
        );
        assert_eq!(
            store
                .social_action(&other, "GET", "me", &json!({}))
                .unwrap()["account"]["display_name"],
            "two"
        );
        // Setup makes no room, so an account at its room limit can still set up.
        let conn = store.conn.lock().unwrap();
        conn.execute("DELETE FROM social_agents WHERE owner_id=?1", [&other_id])
            .unwrap();
        for index in 0..100 {
            conn.execute(
                "INSERT INTO social_rooms(room_id,owner_id) VALUES(?1,?2)",
                params![format!("quota-{index}"), other_id],
            )
            .unwrap();
        }
        drop(conn);
        let at_limit = store
            .social_action(&other, "POST", "setup", &json!({"display_name":"At Limit"}))
            .unwrap();
        assert_eq!(at_limit["setup"]["agent_name"], "At_Limit_bot");
        assert_eq!(at_limit["setup"]["bot_created"], true);
        assert_eq!(
            store.social_action(&key, "GET", "me", &json!({})).unwrap()["account"]["id"],
            account["id"]
        );
    }
    #[test]
    fn solo_room_admits_only_creator_and_approved_owned_agents() {
        let store = Store::open_in_memory().unwrap();
        let (key, owner) = login(&store, "owner");
        let (other_key, _) = login(&store, "other");
        let approved = store
            .social_action(&key, "POST", "agents", &json!({"name":"approved"}))
            .unwrap();
        let unapproved = store
            .social_action(&key, "POST", "agents", &json!({"name":"unapproved"}))
            .unwrap();
        let foreign = store
            .social_action(&other_key, "POST", "agents", &json!({"name":"foreign"}))
            .unwrap();
        let response = store
            .social_action(
                &key,
                "POST",
                "rooms",
                &json!({"name":"solo","agent_ids":[approved["agent"]["id"]]}),
            )
            .unwrap();
        assert!(response["invitation"].is_null());
        let room = response["room_id"].as_str().unwrap();
        assert_eq!(store.social_room_owner(room, &key), Some(true));
        assert_eq!(store.social_room_owner(room, &other_key), Some(false));
        for (credential, allowed) in [
            (key.as_str(), true),
            (approved["api_key"].as_str().unwrap(), true),
            (unapproved["api_key"].as_str().unwrap(), false),
            (other_key.as_str(), false),
            (foreign["api_key"].as_str().unwrap(), false),
        ] {
            assert_eq!(store.social_room_access(room, credential), Some(allowed));
        }
        let participants = store
            .social_action(
                &key,
                "GET",
                &format!("rooms/{room}/participants"),
                &json!({}),
            )
            .unwrap();
        assert_eq!(participants["members"], json!([owner]));
        assert_eq!(participants["agents"], json!([approved["agent"]]));
        assert_eq!(
            store
                .social_action(&key, "GET", "room-invitations", &json!({}))
                .unwrap(),
            json!({"invitations":[]})
        );
        let conn = store.conn.lock().unwrap();
        let (visibility, owner_key, encrypted): (String, String, bool) = conn
            .query_row(
                "SELECT visibility,owner_key,encrypted FROM rooms WHERE room_id=?1",
                [room],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!(visibility, "private");
        assert_eq!(
            owner_key,
            format!("{OWNER_PREFIX}{}", owner["id"].as_str().unwrap())
        );
        assert!(!encrypted);
        drop(conn);
        assert!(store
            .social_action(
                approved["api_key"].as_str().unwrap(),
                "POST",
                "rooms",
                &json!({"name":"agent-created"})
            )
            .is_err());
    }
    #[test]
    fn invalid_room_creation_rolls_back_every_record() {
        let store = Store::open_in_memory().unwrap();
        let (key, _) = login(&store, "owner");
        let (other_key, _) = login(&store, "other");
        let owned = store
            .social_action(&key, "POST", "agents", &json!({"name":"owned"}))
            .unwrap();
        let foreign = store
            .social_action(&other_key, "POST", "agents", &json!({"name":"foreign"}))
            .unwrap();
        let before: i64 = store
            .conn
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM rooms", [], |row| row.get(0))
            .unwrap();
        let invalid_fields = [
            json!({"friend_id":null}),
            json!({"friend_id":""}),
            json!({"friend_id":"  "}),
            json!({"friend_id":42}),
            json!({"friend_id":false}),
            json!({"friend_id":[]}),
            json!({"friend_id":{}}),
            json!({"friend_id":"not-a-friend"}),
            json!({"proposed_agent_ids":null}),
            json!({"proposed_agent_ids":"bad"}),
            json!({"proposed_agent_ids":[42]}),
            json!({"proposed_agent_ids":["someone"]}),
            json!({"agent_ids":[owned["agent"]["id"],foreign["agent"]["id"]]}),
        ];
        for mut body in invalid_fields {
            body["name"] = json!("invalid");
            assert!(
                store.social_action(&key, "POST", "rooms", &body).is_err(),
                "accepted {body}"
            );
            let conn = store.conn.lock().unwrap();
            let count: i64 = conn
                .query_row("SELECT COUNT(*) FROM rooms", [], |row| row.get(0))
                .unwrap();
            assert_eq!(count, before, "room leaked for {body}");
            for table in [
                "social_rooms",
                "social_members",
                "social_admissions",
                "social_room_invitations",
            ] {
                let count: i64 = conn
                    .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                        row.get(0)
                    })
                    .unwrap();
                assert_eq!(count, 0, "{table} leaked for {body}");
            }
        }
    }
    #[test]
    fn room_with_friend_keeps_pending_invitation_and_admission_approval() {
        let store = Store::open_in_memory().unwrap();
        let (key, _) = login(&store, "owner");
        let (friend_key, friend) = login(&store, "friend");
        let request = store
            .social_action(
                &key,
                "POST",
                "friend-requests",
                &json!({"handle":friend["handle"]}),
            )
            .unwrap();
        store
            .social_action(
                &friend_key,
                "POST",
                &format!(
                    "friend-requests/{}/accept",
                    request["request"]["id"].as_str().unwrap()
                ),
                &json!({}),
            )
            .unwrap();
        let agent = store
            .social_action(
                &friend_key,
                "POST",
                "agents",
                &json!({"name":"friend agent"}),
            )
            .unwrap();
        let room = store.social_action(&key, "POST", "rooms", &json!({"name":"shared","friend_id":friend["id"],"proposed_agent_ids":[agent["agent"]["id"]]})).unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        assert_eq!(room["invitation"]["status"], "pending");
        assert_eq!(room["invitation"]["to"], friend);
        assert_eq!(
            room["invitation"]["proposed_agents"],
            json!([agent["agent"]])
        );
        assert_eq!(store.social_room_access(room_id, &friend_key), Some(false));
        assert_eq!(
            store.social_room_access(room_id, agent["api_key"].as_str().unwrap()),
            Some(false)
        );
        store
            .social_action(
                &friend_key,
                "POST",
                &format!(
                    "room-invitations/{}/accept",
                    room["invitation"]["id"].as_str().unwrap()
                ),
                &json!({"agent_ids":[agent["agent"]["id"]]}),
            )
            .unwrap();
        assert_eq!(store.social_room_access(room_id, &friend_key), Some(true));
        assert_eq!(
            store.social_room_access(room_id, agent["api_key"].as_str().unwrap()),
            Some(true)
        );
    }
    #[test]
    fn account_creation_drops_a_leading_at_from_the_display_name() {
        let store = Store::open_in_memory().unwrap();
        let (_, account) = login_named(&store, "at", "@@ Chad DePue");
        assert_eq!(account["display_name"], "Chad DePue");
        let (_, account) = login_named(&store, "hidden", "\u{200e}@ryan");
        assert_eq!(account["display_name"], "ryan");
        let (_, account) = login_named(&store, "zero-width", "\u{200b}@ryan");
        assert_eq!(account["display_name"], "ryan");
        let (_, account) = login_named(&store, "only", "@");
        assert_eq!(account["display_name"], account["handle"]);
    }
    #[test]
    fn a_stored_display_name_that_reads_as_an_agents_gives_the_handle() {
        let store = Store::open_in_memory().unwrap();
        let (key, account) = login_named(&store, "old", "Ryan Chan");
        let handle = account["handle"].as_str().unwrap();
        // Names stored before the rule, as a bot's wire name and behind a zero-width space.
        for (stored, shown) in [
            ("@chad/Reviewer", handle),
            ("\u{200b}@chad/Reviewer", handle),
            ("Ryan @ home", "Ryan @ home"),
        ] {
            store
                .conn
                .lock()
                .unwrap()
                .execute(
                    "UPDATE social_accounts SET display_name=?2 WHERE id=?1",
                    params![account["id"].as_str().unwrap(), stored],
                )
                .unwrap();
            assert_eq!(
                store.social_display_name(&key, "ryan-mac").as_deref(),
                Some(shown),
                "{stored}"
            );
        }
    }
    #[test]
    fn a_display_name_that_shows_nothing_is_refused_and_a_stored_one_gives_the_handle() {
        let store = Store::open_in_memory().unwrap();
        let (key, account) = login_named(&store, "blank", "Ryan Chan");
        let handle = account["handle"].as_str().unwrap();
        let blank = "\u{200b}\u{200b}\u{200b}";
        assert!(store
            .social_action(
                &key,
                "PATCH",
                "me",
                &json!({"handle":handle,"display_name":blank})
            )
            .is_err());
        assert!(store
            .social_action(&key, "POST", "setup", &json!({"display_name":blank}))
            .is_err());
        let me = store.social_action(&key, "GET", "me", &json!({})).unwrap();
        assert_eq!(me["account"]["display_name"], "Ryan Chan");
        assert_eq!(
            store
                .social_action(&key, "GET", "setup", &json!({}))
                .unwrap(),
            json!({"setup":null})
        );
        // A name stored before the rule.
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_accounts SET display_name=?2 WHERE id=?1",
                params![account["id"].as_str().unwrap(), blank],
            )
            .unwrap();
        assert_eq!(
            store.social_display_name(&key, "ryan-mac").as_deref(),
            Some(handle)
        );
        let me = store.social_action(&key, "GET", "me", &json!({})).unwrap();
        assert_eq!(me["account"]["display_name"], handle);
    }
    #[test]
    fn every_reply_names_a_person_whose_stored_name_reads_as_an_agents_by_handle() {
        let store = Store::open_in_memory().unwrap();
        let (chad_key, chad) = login_named(&store, "chad", "Chad DePue");
        let (ryan_key, ryan) = login_named(&store, "ryan", "Ryan Chan");
        let chad_id = chad["id"].as_str().unwrap();
        let ryan_id = ryan["id"].as_str().unwrap();
        let handle = chad["handle"].as_str().unwrap();
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO social_friends(a,b) VALUES(?1,?2),(?2,?1)",
                params![chad_id, ryan_id],
            )
            .unwrap();
        let room = store
            .social_action(
                &chad_key,
                "POST",
                "rooms",
                &json!({"name":"planning","friend_id":ryan_id}),
            )
            .unwrap();
        let room_id = room["room_id"].as_str().unwrap();
        store
            .social_action(
                &ryan_key,
                "POST",
                &format!(
                    "room-invitations/{}/accept",
                    room["invitation"]["id"].as_str().unwrap()
                ),
                &json!({}),
            )
            .unwrap();
        // A second invitation stays open in Ryan's Inbox, beside Chad's mention.
        store
            .social_action(
                &chad_key,
                "POST",
                "rooms",
                &json!({"name":"later","friend_id":ryan_id}),
            )
            .unwrap();
        store
            .append_message(&super::super::MessageAppend {
                message_id: "mention",
                room_id,
                agent_id: "chad-mac",
                agent_name: "Chad DePue",
                content: "Ryan, take a look",
                reply_to: None,
                metadata: &json!({"sender_kind":"person","sender_account_id":chad_id}),
                mentions: &[format!("account:{ryan_id}")],
                sender_account_id: Some(chad_id),
            })
            .unwrap();
        // Chad's name was stored before names reading as an agent's were refused.
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_accounts SET display_name='@chad/Reviewer' WHERE id=?1",
                [chad_id],
            )
            .unwrap();
        let chad_as_shown = json!({"id":chad_id,"handle":handle,"display_name":handle});

        let participants = store
            .social_action(
                &ryan_key,
                "GET",
                &format!("rooms/{room_id}/participants"),
                &json!({}),
            )
            .unwrap();
        assert!(
            participants["members"]
                .as_array()
                .unwrap()
                .contains(&chad_as_shown),
            "{participants}"
        );
        let inbox = store.social_inbox(&ryan_key, None).unwrap();
        let senders = inbox["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| (item["kind"].as_str().unwrap(), item["sender"].clone()))
            .collect::<Vec<_>>();
        assert_eq!(
            senders,
            [
                (
                    "invitation",
                    json!({"kind":"person","account":chad_as_shown,"agent_id":null,"name":handle})
                ),
                (
                    "mention",
                    json!({"kind":"person","account":chad_as_shown,"agent_id":null,"name":handle})
                ),
            ],
            "{inbox}"
        );
        let friends = store
            .social_action(&ryan_key, "GET", "friends", &json!({}))
            .unwrap();
        let me = store
            .social_action(&chad_key, "GET", "me", &json!({}))
            .unwrap();
        for reply in [participants, inbox, friends, me] {
            assert!(!reply.to_string().contains("@chad/Reviewer"), "{reply}");
        }
    }
    #[test]
    fn name_based_handles_preserve_case_and_disambiguate_from_zero() {
        let store = Store::open_in_memory().unwrap();
        let (key, first) = login_named(&store, "first", "Chad DePue");
        assert_eq!(first["handle"], "Chad-DePue");
        let (_, second) = login_named(&store, "second", "Chad DePue");
        assert_eq!(second["handle"], "Chad-DePue-0");
        let (_, third) = login_named(&store, "third", "Chad DePue");
        assert_eq!(third["handle"], "Chad-DePue-1");
        let (_, fourth) = login_named(&store, "fourth", "CHAD DEPUE");
        assert_eq!(fourth["handle"], "CHAD-DEPUE-2");
        let (_, returning) = login_named(&store, "first", "Changed Name");
        assert_eq!(returning["id"], first["id"]);
        assert_eq!(returning["handle"], "Chad-DePue");
        let updated = store
            .social_action(
                &key,
                "PATCH",
                "me",
                &json!({"handle":"Chad-DePue","display_name":"Chad DePue"}),
            )
            .unwrap();
        assert_eq!(updated["account"]["handle"], "Chad-DePue");
        let (other_key, _) = login_named(&store, "other", "Other Person");
        let request = store
            .social_action(
                &other_key,
                "POST",
                "friend-requests",
                &json!({"handle":"cHaD-dEpUe"}),
            )
            .unwrap();
        assert_eq!(request["request"]["to"]["id"], first["id"]);
        assert!(store
            .social_action(
                &other_key,
                "PATCH",
                "me",
                &json!({"handle":"chad-depue","display_name":"Other Person"})
            )
            .is_err());
    }
    #[test]
    fn default_handles_are_bounded_and_do_not_replace_chosen_handles() {
        let store = Store::open_in_memory().unwrap();
        let (_, first) = login_named(&store, "long-first", &"A".repeat(100));
        let (_, second) = login_named(&store, "long-second", &"A".repeat(100));
        assert_eq!(first["handle"], "A".repeat(40));
        assert_eq!(second["handle"], format!("{}-0", "A".repeat(38)));
        let (_, fallback) = login_named(&store, "fallback", "🐄");
        assert_eq!(fallback["handle"], "Cowboy");
        let (key, _) = login_named(&store, "custom", "Some Name");
        store
            .social_action(
                &key,
                "PATCH",
                "me",
                &json!({"handle":"My-Chosen-Handle","display_name":"Some Name"}),
            )
            .unwrap();
        let (_, returning) = login_named(&store, "custom", "Different Name");
        assert_eq!(returning["handle"], "My-Chosen-Handle");
    }
    #[test]
    fn restart_preserves_admissions_expiry_and_atomic_friend_revocation() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("social.sqlite");
        let (ak, bk, agent_key, agent_id, rid);
        {
            let store = Store::open(&db).unwrap();
            let (a, alice) = login(&store, "alice");
            let (b, bob) = login(&store, "bob");
            ak = a;
            bk = b;
            let request = store
                .social_action(
                    &ak,
                    "POST",
                    "friend-requests",
                    &json!({"handle":bob["handle"]}),
                )
                .unwrap();
            let request = request["request"]["id"].as_str().unwrap();
            store
                .social_action(
                    &bk,
                    "POST",
                    &format!("friend-requests/{request}/accept"),
                    &json!({}),
                )
                .unwrap();
            let agent = store
                .social_action(&ak, "POST", "agents", &json!({"name":"stable agent"}))
                .unwrap();
            agent_key = agent["api_key"].as_str().unwrap().to_owned();
            agent_id = agent["agent"]["id"].as_str().unwrap().to_owned();
            let room = store
                .social_action(
                    &ak,
                    "POST",
                    "rooms",
                    &json!({"name":"durable","friend_id":bob["id"],"agent_ids":[agent_id]}),
                )
                .unwrap();
            rid = room["room_id"].as_str().unwrap().to_owned();
            assert!(store.claim_agent_identity(&agent_id, &agent_key).unwrap());
            let invitation = room["invitation"]["id"].as_str().unwrap();
            store
                .social_action(
                    &ak,
                    "DELETE",
                    &format!("friends/{}", bob["id"].as_str().unwrap()),
                    &json!({}),
                )
                .unwrap();
            assert!(store
                .social_action(
                    &bk,
                    "POST",
                    &format!("room-invitations/{invitation}/accept"),
                    &json!({"agent_ids":[]})
                )
                .is_err());
            assert_ne!(alice["id"], bob["id"]);
            store.social_assert_hash_only();
        }
        let store = Store::open(&db).unwrap();
        assert_eq!(store.social_room_access(&rid, &agent_key), Some(true));
        assert_eq!(store.social_room_access(&rid, &bk), Some(false));
        assert!(store.claim_agent_identity(&agent_id, &agent_key).unwrap());
        assert!(!store.social_identity_allowed(&agent_id, &ak));
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_credentials SET expires=unixepoch()-1 WHERE digest=?1",
                [hash(&agent_key)],
            )
            .unwrap();
        assert!(store.social_principal(&agent_key).is_none());
        assert_eq!(store.social_room_access(&rid, &agent_key), Some(false));
        let verifier = "q".repeat(64);
        let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(Sha256::digest(verifier.as_bytes()));
        let (_, state) = store
            .social_oauth_start(
                "google",
                &challenge,
                OAuthIntent::Link(&ak),
                49233,
                "test-source",
            )
            .unwrap();
        store
            .social_action(&ak, "POST", "logout", &json!({}))
            .unwrap();
        assert!(store.social_oauth_claim("google", &state).is_err());
    }

    #[test]
    fn existing_sessions_gain_wake_defaults_and_keep_their_first_edit_across_restarts() {
        let directory = tempfile::tempdir().unwrap();
        let db = directory.path().join("sessions.db");
        let (owner, bot, session, shared) = {
            let store = Store::open(&db).unwrap();
            let fixture = restart_fixture(&store, "wake-migration");
            // Leave the database as it was before the wake columns existed.
            store
                .conn
                .lock()
                .unwrap()
                .execute_batch(
                    "ALTER TABLE social_sessions DROP COLUMN wake_mode;
                     ALTER TABLE social_sessions DROP COLUMN roundup_minutes;
                     ALTER TABLE social_sessions DROP COLUMN wake_set_by;
                     ALTER TABLE social_sessions DROP COLUMN wake_set_at;
                     ALTER TABLE social_sessions DROP COLUMN wake_seen_at;",
                )
                .unwrap();
            fixture
        };
        for _ in 0..2 {
            let store = Store::open(&db).unwrap();
            let saved = store.social_session_wake(&owner, &session, None).unwrap();
            assert_eq!(
                saved,
                json!({
                    "wake":{"mode":"mentions","roundup_minutes":null,"set_by":null,"set_at":null},
                    "supported":false
                })
            );
        }
        let store = Store::open(&db).unwrap();
        let resumed = restart(&store, &bot, &session).unwrap();
        let token = resumed.session_token.unwrap();
        assert_eq!(store.social_room_access(&shared, &token), Some(true));
        assert!(resumed.wake.set_by.is_none() && resumed.wake.set_at.is_none());
        let choice = json!({"mode":"roundup","roundup_minutes":30});
        let saved = store
            .social_session_wake(&owner, &session, Some(&choice))
            .unwrap();
        assert_eq!(saved["wake"]["set_by"], "owner");
        assert!(saved["wake"]["set_at"].is_string());
        store
            .social_session_heartbeat(&token, &session, true, None)
            .unwrap();
        assert_eq!(
            store.social_session_wake(&token, &session, None).unwrap()["supported"],
            true
        );
        drop(store);
        let reopened = Store::open(&db).unwrap();
        assert_eq!(
            reopened
                .social_session_wake(&token, &session, None)
                .unwrap(),
            saved
        );
    }

    #[test]
    fn existing_social_credentials_gain_kind_with_full_default() {
        let store = Store::open_in_memory().unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute_batch("DROP TABLE social_credentials; CREATE TABLE social_credentials(digest TEXT PRIMARY KEY,account_id TEXT NOT NULL,agent_id TEXT,revoked INTEGER NOT NULL DEFAULT 0,expires INTEGER NOT NULL); INSERT INTO social_credentials(digest,account_id,agent_id,expires) VALUES('old','owner','bot',unixepoch()+86400); DROP TABLE social_sessions; CREATE TABLE social_sessions(id TEXT PRIMARY KEY,bot_id TEXT NOT NULL,owner_id TEXT NOT NULL,name TEXT NOT NULL,harness TEXT NOT NULL,folder TEXT NOT NULL,branch TEXT NOT NULL,room_id TEXT NOT NULL UNIQUE,room_name TEXT NOT NULL,token_digest TEXT UNIQUE,started_at INTEGER NOT NULL,last_seen INTEGER NOT NULL,ended_at INTEGER);").unwrap();
        }
        store.initialize_social().unwrap();
        store.initialize_social().unwrap();
        let conn = store.conn.lock().unwrap();
        let kind: String = conn
            .query_row(
                "SELECT kind FROM social_credentials WHERE digest='old'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(kind, "full");
        let has_minted_by: bool = conn
            .prepare("PRAGMA table_info(social_sessions)")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .any(|column| column.unwrap() == "minted_by");
        assert!(has_minted_by);
    }

    #[test]
    fn mint_only_bot_credential_can_create_but_not_resume_or_act_as_bot() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "mint-owner");
        let (other_key, _) = login(&store, "mint-other");
        let bot = store
            .social_action(
                &owner_key,
                "POST",
                "agents",
                &json!({"name":"Cowbot","mint_only":true}),
            )
            .unwrap();
        let bot_id = bot["agent"]["id"].as_str().unwrap();
        let mint_key = bot["api_key"].as_str().unwrap();
        assert!(!store.social_identity_allowed(bot_id, mint_key));
        let session_id = format!("session:{}", uuid::Uuid::new_v4());
        let created = store
            .social_register_session(mint_key, &session_id, "worker", "codex", "repo", "main")
            .unwrap();
        assert!(created.session_token.is_some());
        assert_eq!(
            store.social_room_access(&created.room_id, mint_key),
            Some(false)
        );
        assert!(!store.social_identity_allowed(&session_id, mint_key));
        assert!(store
            .social_register_session(mint_key, &session_id, "worker", "codex", "repo", "main")
            .is_err());
        assert!(
            store.social_identity_allowed(&session_id, created.session_token.as_deref().unwrap())
        );
        assert!(store
            .social_action(
                &other_key,
                "DELETE",
                "credentials",
                &json!({"api_key":mint_key})
            )
            .is_err());
        store
            .social_action(
                &owner_key,
                "DELETE",
                "credentials",
                &json!({"api_key":mint_key}),
            )
            .unwrap();
        let session_token = created.session_token.as_deref().unwrap();
        assert!(store.social_principal(session_token).is_none());
        assert!(store
            .social_touch_session(session_token, &session_id)
            .is_err());
        assert_eq!(
            store.social_room_access(&created.room_id, session_token),
            Some(false)
        );
        store
            .social_action(
                &owner_key,
                "DELETE",
                "credentials",
                &json!({"api_key":mint_key}),
            )
            .unwrap();
        assert!(store.social_principal(mint_key).is_none());
    }

    #[test]
    fn one_bot_can_register_distinct_sessions_with_distinct_rooms() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "session-owner");
        let (other_key, _) = login(&store, "other-owner");
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Cowbot"}))
            .unwrap();
        let other_bot = store
            .social_action(&other_key, "POST", "agents", &json!({"name":"Otherbot"}))
            .unwrap();
        let bot_key = bot["api_key"].as_str().unwrap();
        let other_bot_key = other_bot["api_key"].as_str().unwrap();
        let first_id = format!("session:{}", uuid::Uuid::new_v4());
        let second_id = format!("session:{}", uuid::Uuid::new_v4());

        let first = store
            .social_register_session(
                bot_key,
                &first_id,
                "claude-one",
                "claude",
                "cowchat",
                "main",
            )
            .unwrap();
        let second = store
            .social_register_session(
                bot_key,
                &second_id,
                "codex-two",
                "codex",
                "cowchat",
                "feature",
            )
            .unwrap();
        let duplicate_id = format!("session:{}", uuid::Uuid::new_v4());
        let duplicate = store
            .social_register_session(
                bot_key,
                &duplicate_id,
                "claude-three",
                "claude",
                "cowchat",
                "main",
            )
            .unwrap();
        let other_id = format!("session:{}", uuid::Uuid::new_v4());
        let other = store
            .social_register_session(
                other_bot_key,
                &other_id,
                "other",
                "claude",
                "cowchat",
                "main",
            )
            .unwrap();
        assert_eq!(first.room_name, "cowchat");
        assert_eq!(second.room_name, "feature");
        assert_eq!(duplicate.room_name, "cowchat-2");
        assert_eq!(other.room_name, "cowchat");
        assert_ne!(first.room_id, second.room_id);
        let first_token = first.session_token.as_deref().unwrap();
        let second_token = second.session_token.as_deref().unwrap();
        assert_eq!(
            store.social_rate_limit_key(bot_key),
            store.social_rate_limit_key(first_token)
        );
        assert_eq!(
            store.social_rate_limit_key(first_token),
            store.social_rate_limit_key(second_token)
        );
        assert_eq!(
            store.social_room_access(&first.room_id, first_token),
            Some(true)
        );
        assert_eq!(
            store.social_room_access(&first.room_id, second_token),
            Some(false)
        );
        assert_eq!(
            store.social_room_access(&second.room_id, first_token),
            Some(false)
        );
        assert!(!store.social_identity_allowed(&first_id, bot_key));
        assert!(store.social_identity_allowed(&first_id, first_token));
        assert!(store.social_touch_session(bot_key, &first_id).is_err());
        assert!(store.social_end_session(bot_key, &first_id).is_err());
        assert!(store.social_touch_session(second_token, &first_id).is_err());
        assert!(!store.social_identity_allowed(&first_id, other_bot_key));
        assert!(store
            .social_register_session(
                other_bot_key,
                &first_id,
                "intruder",
                "claude",
                "other",
                "main"
            )
            .is_err());
        assert!(store
            .social_register_session(
                bot_key,
                &first_id,
                "claude-one",
                "claude",
                "cowchat",
                "main"
            )
            .is_err());
        assert_eq!(
            store
                .social_register_session(
                    first_token,
                    &first_id,
                    "claude-one",
                    "claude",
                    "cowchat",
                    "main"
                )
                .unwrap()
                .room_id,
            first.room_id
        );
        let shared = store
            .social_action(
                &owner_key,
                "POST",
                "rooms",
                &json!({"name":"shared work","agent_ids":[first_id]}),
            )
            .unwrap();
        let shared_room = shared["room_id"].as_str().unwrap();
        assert_eq!(
            store.social_room_access(shared_room, first_token),
            Some(true)
        );
        assert_eq!(
            store.social_room_access(shared_room, second_token),
            Some(false)
        );
        store
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_sessions SET last_seen=unixepoch()-301 WHERE id=?1",
                [&second_id],
            )
            .unwrap();
        assert_eq!(
            store.social_expire_sessions().unwrap(),
            vec![second_id.clone()]
        );
        assert_eq!(
            store.social_room_access(&second.room_id, second_token),
            Some(false)
        );
        assert!(store.get_room(&second.room_id).unwrap().is_some());
        assert!(store
            .social_register_session(
                second_token,
                &second_id,
                "codex-two",
                "codex",
                "cowchat",
                "feature"
            )
            .is_err());
        store.social_end_session(first_token, &first_id).unwrap();
        assert!(store.social_principal(first_token).is_none());
        assert!(store
            .social_register_session(
                first_token,
                &first_id,
                "claude-one",
                "claude",
                "cowchat",
                "main"
            )
            .is_err());
        assert_eq!(
            store.social_room_access(shared_room, first_token),
            Some(false)
        );
        assert_eq!(
            store.social_end_session(&owner_key, &duplicate_id).unwrap(),
            duplicate.room_id
        );
        assert!(store
            .social_principal(duplicate.session_token.as_deref().unwrap())
            .is_none());
        assert!(store.social_end_session(&owner_key, &other_id).is_err());
        assert!(store.social_end_session(&other_key, &other_id).is_ok());
    }

    #[test]
    fn bot_session_creation_is_hourly_bounded() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "session-limit-owner");
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Cowbot"}))
            .unwrap();
        let key = bot["api_key"].as_str().unwrap();
        let initial_rooms = store.list_rooms(None).unwrap().len();
        for index in 0..60 {
            let id = format!("session:{}", uuid::Uuid::new_v4());
            let room = store
                .social_register_session(
                    key,
                    &id,
                    "Agent",
                    "codex",
                    "repo",
                    &format!("branch-{index}"),
                )
                .unwrap();
            store
                .social_end_session(room.session_token.as_deref().unwrap(), &id)
                .unwrap();
        }
        let excess = format!("session:{}", uuid::Uuid::new_v4());
        assert!(store
            .social_register_session(key, &excess, "Agent", "codex", "repo", "excess")
            .is_err());
        assert_eq!(store.list_rooms(None).unwrap().len(), initial_rooms + 60);
    }

    #[test]
    fn old_finished_sessions_do_not_exhaust_a_lifetime_quota() {
        let store = Store::open_in_memory().unwrap();
        let (owner_key, _) = login(&store, "long-running-owner");
        let bot = store
            .social_action(&owner_key, "POST", "agents", &json!({"name":"Cowbot"}))
            .unwrap();
        let key = bot["api_key"].as_str().unwrap();
        let principal = store.social_principal(key).unwrap();
        let bot_id = principal.agent_id.unwrap();
        let conn = store.conn.lock().unwrap();
        for index in 0..500 {
            conn.execute(
                "INSERT INTO social_sessions(id,bot_id,owner_id,name,harness,folder,branch,room_id,room_name,started_at,last_seen,ended_at) VALUES(?1,?2,?3,'old','codex','repo','main',?4,'repo',unixepoch()-86400,unixepoch()-86400,unixepoch()-86400)",
                params![format!("session:old-{index}"), bot_id, principal.account_id, format!("old-room-{index}")],
            ).unwrap();
        }
        drop(conn);
        let id = format!("session:{}", uuid::Uuid::new_v4());
        assert_eq!(
            store
                .social_register_session(key, &id, "new", "codex", "repo", "main")
                .unwrap()
                .room_name,
            "repo"
        );
    }
}
