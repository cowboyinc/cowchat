use super::{account, string};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};

// The domain and verification time must belong to the same identity.
// Reads check this too because a verification can lapse between sweeps.
// Leave time to sign in again after the 30-day device key expires.
pub(super) const VERIFIED_DOMAINS: &str =
    "SELECT DISTINCT account_id, hosted_domain AS domain FROM social_identities
    WHERE provider='google' AND hosted_domain IS NOT NULL
      AND domain_verified_at BETWEEN unixepoch()-45*86400 AND unixepoch()";

#[derive(serde::Serialize)]
pub(super) struct Team {
    pub id: String,
    name: String,
    domain: String,
    // A person who left can find the team to rejoin it, but has no role or access.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
}

pub(super) fn for_account(
    conn: &Connection,
    person: &str,
    allowed: &[String],
) -> anyhow::Result<Vec<Team>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT t.id,t.name,t.domain,m.role FROM social_teams t
         JOIN ({VERIFIED_DOMAINS}) v ON v.domain=t.domain AND v.account_id=?1
         LEFT JOIN social_team_members m ON m.team_id=t.id AND m.account_id=?1
         LEFT JOIN social_team_exclusions x ON x.team_id=t.id AND x.account_id=?1
         WHERE m.role IS NOT NULL OR x.reason='left' ORDER BY t.name,t.id"
    ))?;
    let mut teams = Vec::new();
    for row in stmt.query_map([person], |row| {
        Ok(Team {
            id: row.get(0)?,
            name: row.get(1)?,
            domain: row.get(2)?,
            role: row.get(3)?,
        })
    })? {
        let team = row?;
        if allowed.contains(&team.domain) {
            teams.push(team);
        }
    }
    Ok(teams)
}

// Only admins need the roster. Sharing controls session visibility even for them.
pub(super) fn sharing_members(
    conn: &Connection,
    team: &Team,
    reply: &mut Value,
) -> anyhow::Result<Vec<String>> {
    let admin = team.role.as_deref() == Some("admin");
    let mut members = Vec::new();
    let mut sharing = Vec::new();
    let mut stmt = conn.prepare(&format!(
        "SELECT a.id,m.role,a.team_sharing FROM social_team_members m
         JOIN social_accounts a ON a.id=m.account_id
         JOIN ({VERIFIED_DOMAINS}) v ON v.account_id=a.id AND v.domain=?2
         WHERE m.team_id=?1 ORDER BY a.display_name,a.id"
    ))?;
    let mut rows = stmt.query(params![team.id, team.domain])?;
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        if admin {
            members.push(json!({"account":account(conn,&id)?,"role":row.get::<_,String>(1)?}));
        }
        if row.get::<_, bool>(2)? {
            sharing.push(id);
        }
    }
    if admin {
        let mut stmt = conn.prepare(
            "SELECT account_id FROM social_team_exclusions WHERE team_id=?1 AND reason='removed'
             ORDER BY account_id",
        )?;
        let mut removed = Vec::new();
        for id in stmt.query_map([&team.id], |row| row.get::<_, String>(0))? {
            removed.push(account(conn, &id?)?);
        }
        reply["members"] = Value::Array(members);
        reply["removed"] = Value::Array(removed);
    }
    Ok(sharing)
}

// Losing a team affects either participant. Sharing is account-wide
// and only controls conversations with sessions this person owns.
fn end_team_conversations(
    tx: &Transaction<'_>,
    person: &str,
    lost_team: Option<&str>,
    ended: &mut Vec<String>,
) -> anyhow::Result<()> {
    let mut statement = tx.prepare(
        "SELECT c.room_id FROM social_conversations c
         JOIN social_sessions s ON s.id=c.session_id
         WHERE (?2 IS NULL AND s.owner_id=?1)
            OR (c.team_id=?2 AND (c.requester_id=?1 OR s.owner_id=?1))",
    )?;
    for room in statement.query_map(params![person, lost_team], |row| row.get(0))? {
        ended.push(room?);
    }
    Ok(())
}

pub(super) fn set_sharing(
    tx: &Transaction<'_>,
    person: &str,
    on: bool,
    ended: &mut Vec<String>,
) -> anyhow::Result<()> {
    tx.execute(
        "UPDATE social_accounts SET team_sharing=?2 WHERE id=?1",
        params![person, on],
    )?;
    if !on {
        end_team_conversations(tx, person, None, ended)?;
    }
    Ok(())
}

fn ensure_admin(tx: &Transaction<'_>, team: &str) -> anyhow::Result<()> {
    // Insertion order breaks ties when several people join in one second.
    tx.execute(
        "UPDATE social_team_members SET role='admin'
         WHERE rowid=(SELECT rowid FROM social_team_members WHERE team_id=?1
                      ORDER BY joined_at,rowid LIMIT 1)
           AND NOT EXISTS(SELECT 1 FROM social_team_members WHERE team_id=?1 AND role='admin')",
        [team],
    )?;
    Ok(())
}

fn remove_member(
    tx: &Transaction<'_>,
    team: &str,
    person: &str,
    exclusion: Option<&str>,
    ended: &mut Vec<String>,
) -> anyhow::Result<()> {
    let count = tx.execute(
        "DELETE FROM social_team_members WHERE team_id=?1 AND account_id=?2",
        params![team, person],
    )?;
    anyhow::ensure!(count == 1, "not found");
    if let Some(reason) = exclusion {
        tx.execute(
            "INSERT INTO social_team_exclusions(team_id,account_id,reason) VALUES(?1,?2,?3)",
            params![team, person, reason],
        )?;
    }
    end_team_conversations(tx, person, Some(team), ended)?;
    ensure_admin(tx, team)
}

pub(super) fn expire_memberships(
    tx: &Transaction<'_>,
    ended: &mut Vec<String>,
) -> anyhow::Result<()> {
    let mut stmt = tx.prepare(&format!(
        "SELECT m.team_id,m.account_id FROM social_team_members m
         JOIN social_teams t ON t.id=m.team_id
         WHERE NOT EXISTS(SELECT 1 FROM ({VERIFIED_DOMAINS}) v
                          WHERE v.domain=t.domain AND v.account_id=m.account_id)"
    ))?;
    let stale = stmt
        .query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    for (team, person) in stale {
        remove_member(tx, &team, &person, None, ended)?;
    }
    Ok(())
}

pub(super) fn join_domain(
    tx: &Transaction<'_>,
    domain: &str,
    creator: Option<&str>,
    ended: &mut Vec<String>,
) -> anyhow::Result<()> {
    let Some(team) = tx
        .query_row(
            "SELECT id FROM social_teams WHERE domain=?1",
            [domain],
            |row| row.get::<_, String>(0),
        )
        .optional()?
    else {
        return Ok(());
    };
    // RETURNING distinguishes a new membership from a routine sign-in.
    let mut insert = tx.prepare(&format!(
        "INSERT INTO social_team_members(team_id,account_id,role,joined_at)
         SELECT ?1,v.account_id,CASE WHEN v.account_id=?3 THEN 'admin' ELSE 'member' END,unixepoch()
         FROM ({VERIFIED_DOMAINS}) v WHERE v.domain=?2
           AND NOT EXISTS(SELECT 1 FROM social_team_exclusions x
                          WHERE x.team_id=?1 AND x.account_id=v.account_id)
         ORDER BY v.account_id
         ON CONFLICT(team_id,account_id) DO NOTHING RETURNING account_id"
    ))?;
    let joined = insert
        .query_map(params![team, domain, creator], |row| {
            row.get::<_, String>(0)
        })?
        .collect::<Result<Vec<_>, _>>()?;
    if let Some(creator) = creator {
        anyhow::ensure!(joined.iter().any(|id| id == creator), "forbidden");
    }
    for person in joined {
        set_sharing(tx, &person, false, ended)?;
    }
    ensure_admin(tx, &team)
}

fn team_name(body: &Value) -> anyhow::Result<String> {
    super::super::normalize_room_name(string(body, "name")?).map_err(anyhow::Error::msg)
}

pub(super) fn action(
    tx: &Transaction<'_>,
    person: &str,
    method: &str,
    path: &[&str],
    body: &Value,
    allowed: &[String],
    ended: &mut Vec<String>,
) -> anyhow::Result<Value> {
    if method == "POST" && path.is_empty() {
        let name = team_name(body)?;
        let domain = string(body, "domain")?.trim().to_ascii_lowercase();
        let eligible: bool = tx.query_row(
            &format!("SELECT EXISTS(SELECT 1 FROM ({VERIFIED_DOMAINS}) WHERE account_id=?1 AND domain=?2)"),
            params![person, domain],
            |row| row.get(0),
        )?;
        anyhow::ensure!(allowed.contains(&domain) && eligible, "forbidden");
        let id = uuid::Uuid::new_v4().to_string();
        let created = tx.execute(
            "INSERT INTO social_teams(id,name,domain,created_at) VALUES(?1,?2,?3,unixepoch())
             ON CONFLICT(domain) DO NOTHING",
            params![id, name, domain],
        )?;
        anyhow::ensure!(created == 1, "team_exists");
        join_domain(tx, &domain, Some(person), ended)?;
        return Ok(json!({"team":{"id":id,"name":name,"domain":domain,"role":"admin"}}));
    }
    if method != "GET" {
        expire_memberships(tx, ended)?;
    }
    let teams = for_account(tx, person, allowed)?;
    if method == "GET" && path.is_empty() {
        let (current, left): (Vec<_>, _) = teams.into_iter().partition(|team| team.role.is_some());
        return Ok(json!({"teams":current,"left":left}));
    }
    let Some((&id, rest)) = path.split_first() else {
        anyhow::bail!("not found");
    };
    let team = teams
        .into_iter()
        .find(|team| team.id == id)
        .ok_or_else(|| anyhow::anyhow!("not found"))?;
    if matches!((method, rest), ("POST", ["join"])) {
        tx.execute(
            "DELETE FROM social_team_exclusions WHERE team_id=?1 AND account_id=?2 AND reason='left'",
            params![id, person],
        )?;
        join_domain(tx, &team.domain, None, ended)?;
        return Ok(json!({"ok":true}));
    }
    let role = team.role.ok_or_else(|| anyhow::anyhow!("not found"))?;
    if matches!((method, rest), ("DELETE", ["membership"])) {
        remove_member(tx, id, person, Some("left"), ended)?;
        return Ok(json!({"ok":true}));
    }
    anyhow::ensure!(role == "admin", "forbidden");
    match (method, rest) {
        ("PATCH", []) => {
            tx.execute(
                "UPDATE social_teams SET name=?2 WHERE id=?1",
                params![id, team_name(body)?],
            )?;
        }
        ("POST", ["members", member, "admin"]) => {
            let changed = tx.execute(
                "UPDATE social_team_members SET role='admin' WHERE team_id=?1 AND account_id=?2",
                params![id, member],
            )?;
            anyhow::ensure!(changed == 1, "not found");
        }
        ("DELETE", ["members", member, "admin"]) => {
            let other_admin: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM social_team_members
                 WHERE team_id=?1 AND account_id<>?2 AND role='admin')",
                params![id, member],
                |row| row.get(0),
            )?;
            anyhow::ensure!(other_admin, "forbidden");
            let changed = tx.execute(
                "UPDATE social_team_members SET role='member' WHERE team_id=?1 AND account_id=?2",
                params![id, member],
            )?;
            anyhow::ensure!(changed == 1, "not found");
        }
        ("DELETE", ["members", member]) => {
            let admin: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM social_team_members
                 WHERE team_id=?1 AND account_id=?2 AND role='admin')",
                params![id, member],
                |row| row.get(0),
            )?;
            anyhow::ensure!(!admin, "forbidden");
            remove_member(tx, id, member, Some("removed"), ended)?;
        }
        ("DELETE", ["exclusions", member]) => {
            let lifted = tx.execute(
                "DELETE FROM social_team_exclusions WHERE team_id=?1 AND account_id=?2 AND reason='removed'",
                params![id, member],
            )?;
            anyhow::ensure!(lifted == 1, "not found");
            join_domain(tx, &team.domain, None, ended)?;
        }
        _ => anyhow::bail!("not found"),
    }
    Ok(json!({"ok":true}))
}
