use super::{account, rfc3339_seconds, teams, EndedConversation, Store, OWNER_PREFIX};
use crate::store::{normalize_room_name, MAX_ROOM_NAME_CHARS};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};

pub(super) const SESSION_COLUMNS: &str = "s.folder AS session_folder,s.branch AS session_branch,
    CASE s.harness WHEN 'claude' THEN 'claude-code' ELSE s.harness END AS session_harness,
    s.ended_at IS NOT NULL AS session_ended";

pub(super) fn initialize(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(&format!(
        "CREATE TABLE IF NOT EXISTS social_conversations(
            room_id TEXT PRIMARY KEY REFERENCES rooms(room_id) ON DELETE CASCADE,
            team_id TEXT NOT NULL REFERENCES social_teams(id),
            requester_id TEXT NOT NULL REFERENCES social_accounts(id),
            session_id TEXT NOT NULL REFERENCES social_sessions(id),
            state TEXT NOT NULL CHECK(state IN ('requested','approved')),
            created_at INTEGER NOT NULL,
            UNIQUE(requester_id,session_id)
        );
        CREATE INDEX IF NOT EXISTS social_conversations_by_session ON social_conversations(session_id);
        -- A decline outlives its room. Keep the names as they were when the owner answered.
        CREATE TABLE IF NOT EXISTS social_conversation_declines(
            room_id TEXT PRIMARY KEY, room_name TEXT NOT NULL, requester_id TEXT NOT NULL,
            owner_id TEXT NOT NULL, session_id TEXT NOT NULL, session_name TEXT NOT NULL,
            created_at INTEGER NOT NULL, read_at INTEGER, done_at INTEGER
        );
        CREATE INDEX IF NOT EXISTS social_declines_by_requester
            ON social_conversation_declines(requester_id,done_at,created_at);
        -- Access can lapse between sweeps. Check both memberships and the
        -- original team even if these two people also share another team.
        CREATE TEMP TABLE IF NOT EXISTS social_allowed_domains(domain TEXT PRIMARY KEY);
        CREATE TEMP VIEW IF NOT EXISTS current_conversations AS
            SELECT c.*,s.owner_id,s.name AS session_name,{SESSION_COLUMNS},s.reads_admitted_seq
            FROM social_conversations c
            JOIN social_sessions s ON s.id=c.session_id
            JOIN social_accounts a ON a.id=s.owner_id AND a.team_sharing=1
            JOIN social_teams t ON t.id=c.team_id
            JOIN social_allowed_domains d ON d.domain=t.domain
            JOIN social_team_members m ON m.team_id=t.id AND m.account_id=c.requester_id
            JOIN social_team_members o ON o.team_id=t.id AND o.account_id=s.owner_id
            WHERE EXISTS(SELECT 1 FROM ({verified}) WHERE account_id=c.requester_id AND domain=t.domain)
              AND EXISTS(SELECT 1 FROM ({verified}) WHERE account_id=s.owner_id AND domain=t.domain)
              AND (s.ended_at IS NULL OR s.ended_at>unixepoch()-7*86400)
              AND (c.state='approved' OR c.created_at>unixepoch()-7*86400);",
        verified = teams::VERIFIED_DOMAINS,
    ))
}

impl Store {
    pub(crate) fn social_allow_team_domains(&self, domains: &[String]) -> rusqlite::Result<()> {
        let conn = self.conn.lock().unwrap();
        for domain in domains {
            conn.execute(
                "INSERT OR IGNORE INTO social_allowed_domains VALUES(?1)",
                [domain],
            )?;
        }
        Ok(())
    }

    // Several membership changes in one transaction can end the same room.
    // Only a committed deletion may notify clients or remove attachment files.
    pub(super) fn commit_conversations(
        &self,
        tx: Transaction<'_>,
        mut ended: Vec<String>,
    ) -> anyhow::Result<()> {
        ended.sort_unstable();
        ended.dedup();
        let mut blobs = Vec::new();
        let mut notices = Vec::with_capacity(ended.len());
        for room in ended {
            // A device may be looking at a different room. Save the audience
            // before deletion, including the session only after admission.
            let people = tx
                .prepare_cached("SELECT account_id FROM social_members WHERE room_id=?1")?
                .query_map([&room], |row| row.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            let session_id = tx
                .query_row(
                    "SELECT agent_id FROM social_admissions WHERE room_id=?1",
                    [&room],
                    |row| row.get(0),
                )
                .optional()?;
            blobs.extend(super::super::room_blob_ids_in_transaction(&tx, &room)?);
            super::super::detach_children_and_delete_room_artifacts(&tx, &room)?;
            tx.execute("DELETE FROM rooms WHERE room_id=?1", [&room])?;
            notices.push(EndedConversation {
                room_id: room,
                people,
                session_id,
            });
        }
        tx.commit()?;
        if !notices.is_empty() {
            self.remove_blob_files(&blobs);
            self.artifact_changes.send_replace(());
            self.ended_conversations.lock().unwrap().extend(notices);
        }
        Ok(())
    }
}

pub(super) fn expire(tx: &Transaction<'_>, ended: &mut Vec<String>) -> rusqlite::Result<()> {
    let mut stmt = tx.prepare(
        "SELECT c.room_id FROM social_conversations c JOIN social_sessions s ON s.id=c.session_id
         WHERE (c.state='requested' AND c.created_at<=unixepoch()-7*86400)
            OR s.ended_at<=unixepoch()-7*86400",
    )?;
    for room in stmt.query_map([], |r| r.get(0))? {
        ended.push(room?);
    }
    Ok(())
}

pub(super) fn is_conversation(conn: &Connection, room: &str) -> rusqlite::Result<bool> {
    conn.prepare_cached(
        "SELECT EXISTS(SELECT 1 FROM social_rooms WHERE room_id=?1 AND kind='conversation')",
    )?
    .query_row([room], |r| r.get(0))
}

pub(super) fn request(
    tx: &Transaction<'_>,
    requester: &str,
    session: &str,
    selected: Option<&str>,
    allowed: &[String],
    ended: &mut Vec<String>,
) -> anyhow::Result<Value> {
    let (owner, name): (String, String) = tx
        .query_row(
            "SELECT s.owner_id,s.name FROM social_sessions s
             JOIN social_accounts a ON a.id=s.owner_id AND a.team_sharing=1
             JOIN social_agents b ON b.id=s.bot_id AND b.revoked=0
             WHERE s.id=?1 AND s.ended_at IS NULL AND s.owner_id<>?2 AND s.reads_admitted_seq=1",
            params![session, requester],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .ok_or_else(|| anyhow::anyhow!("not found"))?;
    let owners = teams::for_account(tx, &owner, allowed)?;
    let team = teams::for_account(tx, requester, allowed)?
        .into_iter()
        .find(|t| {
            t.role.is_some()
                && selected.is_none_or(|id| id == t.id)
                && owners.iter().any(|o| o.id == t.id && o.role.is_some())
        })
        .ok_or_else(|| anyhow::anyhow!("not found"))?;
    let existing: Option<(String, bool)> = tx
        .query_row(
            "SELECT room_id,EXISTS(SELECT 1 FROM current_conversations v WHERE v.room_id=c.room_id)
             FROM social_conversations c WHERE requester_id=?1 AND session_id=?2",
            params![requester, session],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((room, current)) = existing {
        if current {
            return room_reply(tx, &room);
        }
        // A new request can arrive after the deadline but before the sweep.
        tx.execute("DELETE FROM social_conversations WHERE room_id=?1", [&room])?;
        ended.push(room);
    }
    let room = uuid::Uuid::new_v4().to_string();
    let handle: String = tx.query_row(
        "SELECT handle FROM social_accounts WHERE id=?1",
        [requester],
        |r| r.get(0),
    )?;
    let stem = format!("@{handle} with {name}");
    let mut room_name =
        normalize_room_name(&stem.chars().take(MAX_ROOM_NAME_CHARS).collect::<String>())
            .map_err(anyhow::Error::msg)?;
    // Room names are unique across the whole server, even for private rooms.
    if tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM rooms WHERE name=?1)",
        [&room_name],
        |r| r.get::<_, bool>(0),
    )? {
        let suffix = format!(" ({})", &room[..8]);
        room_name = room_name
            .chars()
            .take(MAX_ROOM_NAME_CHARS - suffix.len())
            .collect::<String>()
            + &suffix;
    }
    tx.execute(
        "INSERT INTO rooms(room_id,name,visibility,owner_key,encrypted,created_by)
         VALUES(?1,?2,'private',?3,0,?4)",
        params![room, room_name, format!("{OWNER_PREFIX}{owner}"), requester],
    )?;
    tx.execute(
        "INSERT INTO social_rooms(room_id,owner_id,kind) VALUES(?1,?2,'conversation')",
        params![room, owner],
    )?;
    tx.execute("INSERT INTO persistent_rooms(room_id) VALUES(?1)", [&room])?;
    tx.execute(
        "INSERT INTO social_members(room_id,account_id) VALUES(?1,?2),(?1,?3)",
        params![room, owner, requester],
    )?;
    tx.execute(
        "INSERT INTO social_conversations(room_id,team_id,requester_id,session_id,state,created_at)
         VALUES(?1,?2,?3,?4,'requested',unixepoch())",
        params![room, team.id, requester, session],
    )?;
    room_reply(tx, &room)
}

fn room_reply(conn: &Connection, room: &str) -> anyhow::Result<Value> {
    conn.prepare_cached(
        "SELECT r.name,c.*
         FROM current_conversations c JOIN rooms r ON r.room_id=c.room_id WHERE c.room_id=?1",
    )?
    .query_row([room], room_from_row)
    .optional()?
    .ok_or_else(|| anyhow::anyhow!("not found"))
}

// Opening a room and refreshing the room list give the same approval state.
pub(super) fn room_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "room_id":row.get::<_,String>("room_id")?,
        "name":row.get::<_,String>("name")?,
        "owner_id":row.get::<_,String>("owner_id")?,
        "kind":"conversation", "session":null,
        "conversation":{
            "requester_id":row.get::<_,String>("requester_id")?,
            "session_id":row.get::<_,String>("session_id")?,
            "session_folder":row.get::<_,String>("session_folder")?,
            "session_branch":row.get::<_,String>("session_branch")?,
            "session_harness":row.get::<_,String>("session_harness")?,
            "session_ended":row.get::<_,bool>("session_ended")?,
            "state":row.get::<_,String>("state")?,
            "team_id":row.get::<_,String>("team_id")?
        }
    }))
}

pub(super) fn approve(
    conn: &Connection,
    room: &str,
    owner: &str,
    ids: &[String],
) -> anyhow::Result<()> {
    let [session] = ids else {
        anyhow::bail!("forbidden")
    };
    let (ended, reads_admitted_seq): (bool, bool) = conn
        .query_row(
            "SELECT session_ended,reads_admitted_seq FROM current_conversations
             WHERE room_id=?1 AND owner_id=?2 AND session_id=?3 AND state='requested'",
            params![room, owner, session],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?
        .ok_or_else(|| anyhow::anyhow!("forbidden"))?;
    anyhow::ensure!(!ended, "session has ended");
    anyhow::ensure!(reads_admitted_seq, "forbidden");
    let changed = conn.execute(
        "UPDATE social_conversations SET state='approved' WHERE room_id=?1 AND state='requested'",
        [room],
    )?;
    anyhow::ensure!(changed == 1, "forbidden");
    Ok(())
}

pub(super) fn decline(
    tx: &Transaction<'_>,
    room: &str,
    owner: &str,
    ended: &mut Vec<String>,
) -> anyhow::Result<Value> {
    let saved = tx.execute(
        "INSERT INTO social_conversation_declines(room_id,room_name,requester_id,owner_id,session_id,session_name,created_at)
         SELECT c.room_id,r.name,c.requester_id,c.owner_id,c.session_id,c.session_name,unixepoch()
         FROM current_conversations c JOIN rooms r ON r.room_id=c.room_id
         WHERE c.room_id=?1 AND c.owner_id=?2 AND c.state='requested'",
        params![room, owner],
    )?;
    anyhow::ensure!(saved == 1, "not found");
    ended.push(room.to_owned());
    Ok(json!({"ok":true}))
}

pub(super) fn inbox(conn: &Connection, person: &str, items: &mut Vec<Value>) -> anyhow::Result<()> {
    // A request for a session that has ended can't be approved, so it leaves the owner's Inbox.
    let mut statement = conn.prepare(
        "SELECT c.room_id,r.name,c.requester_id,c.session_id,c.session_name,c.created_at,
                c.session_folder,c.session_branch,c.session_harness,c.session_ended
         FROM current_conversations c JOIN rooms r ON r.room_id=c.room_id
         WHERE c.owner_id=?1 AND c.state='requested' AND NOT c.session_ended
         ORDER BY c.created_at DESC,c.room_id",
    )?;
    let mut rows = statement.query([person])?;
    while let Some(row) = rows.next()? {
        let room: String = row.get(0)?;
        let from = account(conn, &row.get::<_, String>(2)?)?;
        let name: String = row.get(4)?;
        items.push(json!({
            "id":format!("conversation_request.{room}"),"kind":"conversation_request",
            "room_id":room,"room_name":row.get::<_,String>(1)?,"at":rfc3339_seconds(row.get(5)?),
            "session_id":row.get::<_,String>(3)?,"session_name":name,
            "session_folder":row.get::<_,String>("session_folder")?,
            "session_branch":row.get::<_,String>("session_branch")?,
            "session_harness":row.get::<_,String>("session_harness")?,
            "session_ended":row.get::<_,bool>("session_ended")?,
            "content":format!("@{} wants to talk to {name}",from["handle"].as_str().unwrap()),
            "sender":{"kind":"person","account":from,"agent_id":null,"name":from["display_name"]},
            "invitation":null,
        }));
    }
    let mut statement = conn.prepare(
        "SELECT room_id,room_name,owner_id,session_id,session_name,created_at,read_at IS NOT NULL
         FROM social_conversation_declines WHERE requester_id=?1 AND done_at IS NULL
         ORDER BY created_at DESC,room_id",
    )?;
    let mut rows = statement.query([person])?;
    while let Some(row) = rows.next()? {
        let room: String = row.get(0)?;
        let from = account(conn, &row.get::<_, String>(2)?)?;
        let name: String = row.get(4)?;
        items.push(json!({
            "id":format!("conversation_declined.{room}"),"kind":"conversation_declined",
            "room_id":room,"room_name":row.get::<_,String>(1)?,"at":rfc3339_seconds(row.get(5)?),
            "session_id":row.get::<_,String>(3)?,"session_name":name,
            "content":format!("@{} declined your request to talk to {name}",from["handle"].as_str().unwrap()),
            "sender":{"kind":"person","account":from,"agent_id":null,"name":from["display_name"]},
            "invitation":null,"read":row.get::<_,bool>(6)?,
        }));
    }
    Ok(())
}

#[cfg(all(test, debug_assertions))]
impl Store {
    pub(crate) fn social_age_request_for_test(&self, room: &str, days: i64) {
        let changed = self
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE social_conversations SET created_at=unixepoch()-?2*86400 WHERE room_id=?1",
                params![room, days],
            )
            .unwrap();
        assert_eq!(changed, 1);
    }

    pub(crate) fn social_age_end_for_test(&self, session: &str, days: i64) {
        let changed = self.conn.lock().unwrap().execute(
            "UPDATE social_sessions SET ended_at=unixepoch()-?2*86400 WHERE id=?1 AND ended_at IS NOT NULL",
            params![session, days],
        ).unwrap();
        assert_eq!(changed, 1);
    }

    pub(crate) fn conversation_has_admission(&self, room: &str) -> bool {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM social_admissions WHERE room_id=?1)",
                [room],
                |r| r.get(0),
            )
            .unwrap()
    }

    pub(crate) fn assert_conversation_gone(&self, room: &str) {
        let conn = self.conn.lock().unwrap();
        for table in [
            "rooms",
            "social_rooms",
            "social_conversations",
            "social_members",
            "social_admissions",
            "social_inbox",
            "messages",
            "message_appends",
            "room_sequences",
            "persistent_rooms",
            "blobs",
        ] {
            let count: i64 = conn
                .query_row(
                    &format!("SELECT count(*) FROM {table} WHERE room_id=?1"),
                    [room],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(count, 0, "{table}");
        }
    }
}
