//! The listener's rows in `cascade.db`: its identity, whether it is on and on which port, and
//! the paired clients. Each call goes to the durable store's thread (`db::Store`).

use chrono::{Duration, Utc};
use rusqlite::{params, OptionalExtension};
use serde::Serialize;
use uuid::Uuid;

use super::identity::{self, Identity};
use crate::Database;
use crate::domain::now;

/// How stale `last_seen_at` may be before a request writes it again.
const SEEN_EVERY: Duration = Duration::seconds(60);

pub(crate) struct Host {
    pub identity: Identity,
    pub enabled: bool,
    pub port: u16,
}

pub(crate) async fn host(db: &Database) -> rusqlite::Result<Option<Host>> {
    db.durable
        .call(|conn| {
            conn.query_row("SELECT enabled, port, cert_der, key_der FROM remote_host WHERE id=1", [], |row| {
                Ok(Host {
                    enabled: row.get::<_, i64>(0)? != 0,
                    port: row.get::<_, i64>(1)?.try_into().unwrap_or(0),
                    identity: Identity { cert: row.get(2)?, key: row.get(3)? },
                })
            })
            .optional()
        })
        .await
}

/// Stores `identity` unless one is stored already, and answers whichever is.
pub(crate) async fn keep_identity(db: &Database, identity: Identity) -> rusqlite::Result<Host> {
    db.durable
        .call(move |conn| {
            conn.execute(
                "INSERT OR IGNORE INTO remote_host (id, cert_der, key_der) VALUES (1, ?1, ?2)",
                params![identity.cert, identity.key],
            )?;
            Ok(())
        })
        .await?;
    host(db).await?.ok_or(rusqlite::Error::QueryReturnedNoRows)
}

pub(crate) async fn set_enabled(db: &Database, enabled: bool, port: Option<u16>) -> rusqlite::Result<()> {
    db.durable
        .call(move |conn| {
            conn.execute(
                "UPDATE remote_host SET enabled=?1, port=COALESCE(?2, port) WHERE id=1",
                params![enabled as i64, port.map(i64::from)],
            )?;
            Ok(())
        })
        .await
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Client {
    pub id: String,
    pub label: String,
    pub created_at: String,
    pub last_seen_at: Option<String>,
    /// The invitation it, or the client it replaced, was let in by: what its place in iCloud is named for.
    /// Its own id for one never invited.
    pub place: String,
    /// It is told when an agent finishes or asks (`news`), as the device or this Mac's Settings last said.
    pub notified: bool,
}

/// A new paired client, and the token it is given; only the token's hash is stored.
pub(crate) async fn add_client(db: &Database, label: &str) -> anyhow::Result<(String, String)> {
    let id = Uuid::new_v4().to_string();
    let token = identity::token()?;
    let (row, digest, label) = (id.clone(), identity::digest(&token), label.to_owned());
    db.durable
        .call(move |conn| {
            conn.execute(
                "INSERT INTO remote_clients (id, label, token_sha256, created_at) VALUES (?1, ?2, ?3, ?4)",
                params![row, label, digest, now()],
            )?;
            Ok(())
        })
        .await?;
    Ok((id, token))
}

/// The client a token belongs to, if any. A request that finds one marks it seen, at most once a
/// minute.
pub(crate) async fn client_for(db: &Database, token: &str) -> rusqlite::Result<Option<String>> {
    let digest = identity::digest(token);
    db.durable
        .call(move |conn| {
            let found: Option<(String, Option<String>)> = conn
                .query_row("SELECT id, last_seen_at FROM remote_clients WHERE token_sha256=?1", [digest], |row| {
                    Ok((row.get(0)?, row.get(1)?))
                })
                .optional()?;
            let Some((id, seen)) = found else { return Ok(None) };
            let stale = (Utc::now() - SEEN_EVERY).to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
            if seen.is_none_or(|seen| seen < stale) {
                conn.execute("UPDATE remote_clients SET last_seen_at=?1 WHERE id=?2", params![now(), id])?;
            }
            Ok(Some(id))
        })
        .await
}

pub(crate) async fn clients(db: &Database) -> rusqlite::Result<Vec<Client>> {
    db.durable
        .call(|conn| {
            let mut statement =
                conn.prepare(
                    "SELECT id, label, created_at, last_seen_at, COALESCE(invitation, id),
                            EXISTS(SELECT 1 FROM remote_notified notified WHERE notified.client = id) FROM remote_clients
                     LEFT JOIN remote_guests ON client = id ORDER BY created_at",
                )?;
            let rows = statement.query_map([], |row| {
                Ok(Client {
                    id: row.get(0)?,
                    label: row.get(1)?,
                    created_at: row.get(2)?,
                    last_seen_at: row.get(3)?,
                    place: row.get(4)?,
                    notified: row.get(5)?,
                })
            })?;
            rows.collect()
        })
        .await
}

/// Who may make an offer (`tunnels`): a paired client or an invitation still standing.
pub(crate) struct Holder {
    pub id: String,
    pub digest: String,
    pub invited: bool,
}

pub(crate) async fn holders(db: &Database) -> rusqlite::Result<Vec<Holder>> {
    db.durable
        .call(|conn| {
            let mut statement = conn.prepare(
                "SELECT id, token_sha256, 0 FROM remote_clients
                 UNION ALL SELECT id, token_sha256, 1 FROM remote_invitations WHERE expires > ?1",
            )?;
            let rows = statement.query_map([Utc::now().timestamp()], |row| Ok(Holder { id: row.get(0)?, digest: row.get(1)?, invited: row.get(2)? }))?;
            rows.collect()
        })
        .await
}

pub(crate) async fn add_invitation(db: &Database, expires: i64) -> anyhow::Result<(String, String)> {
    let id = Uuid::new_v4().to_string();
    let token = identity::token()?;
    let (row, digest) = (id.clone(), identity::digest(&token));
    db.durable
        .call(move |conn| {
            conn.execute("DELETE FROM remote_invitations WHERE expires <= ?1", [Utc::now().timestamp()])?;
            conn.execute("INSERT INTO remote_invitations (id, token_sha256, expires) VALUES (?1, ?2, ?3)", params![row, digest, expires])
        })
        .await?;
    Ok((id, token))
}

/// The invitations still standing: id and when each ends.
pub(crate) async fn invitations(db: &Database) -> rusqlite::Result<Vec<(String, i64)>> {
    db.durable
        .call(|conn| {
            let mut statement = conn.prepare("SELECT id, expires FROM remote_invitations WHERE expires > ?1 ORDER BY expires")?;
            let rows = statement.query_map([Utc::now().timestamp()], |row| Ok((row.get(0)?, row.get(1)?)))?;
            rows.collect()
        })
        .await
}

pub(crate) async fn invitation_for(db: &Database, token: &str) -> rusqlite::Result<Option<String>> {
    let digest = identity::digest(token);
    db.durable
        .call(move |conn| {
            conn.query_row("SELECT id FROM remote_invitations WHERE token_sha256=?1 AND expires > ?2", params![digest, Utc::now().timestamp()], |row| row.get(0))
                .optional()
        })
        .await
}

pub(crate) async fn invited(db: &Database, id: &str) -> rusqlite::Result<bool> {
    let id = id.to_owned();
    db.durable.call(move |conn| conn.query_row("SELECT EXISTS(SELECT 1 FROM remote_invitations WHERE id=?1)", [id], |row| row.get(0))).await
}

pub(crate) async fn remove_invitation(db: &Database, id: &str) -> rusqlite::Result<bool> {
    let id = id.to_owned();
    db.durable.call(move |conn| Ok(conn.execute("DELETE FROM remote_invitations WHERE id=?1", [id])? > 0)).await
}

/// Makes an invitation the client of the same id and answers its token; None when the invitation
/// is gone, used or cancelled.
pub(crate) async fn accept_invitation(db: &Database, id: &str, label: &str) -> anyhow::Result<Option<String>> {
    let token = identity::token()?;
    let (id, label, digest) = (id.to_owned(), label.to_owned(), identity::digest(&token));
    let accepted = db
        .durable
        .call(move |conn| {
            let change = conn.unchecked_transaction()?;
            if change.execute("DELETE FROM remote_invitations WHERE id=?1", [&id])? == 0 {
                return Ok(false);
            }
            change.execute("INSERT INTO remote_clients (id, label, token_sha256, created_at) VALUES (?1, ?2, ?3, ?4)", params![id, label, digest, now()])?;
            // Met where it was invited, whichever client it replaces (`inherit`).
            change.execute("INSERT OR REPLACE INTO remote_guests (client, invitation) VALUES (?1, ?1)", [&id])?;
            change.commit()?;
            Ok(true)
        })
        .await?;
    Ok(accepted.then_some(token))
}

/// Whether `id` is a paired client's or an invitation's, which becomes one.
pub(crate) async fn known(db: &Database, id: &str) -> rusqlite::Result<bool> {
    Ok(client_exists(db, id).await? || invited(db, id).await?)
}

pub(crate) async fn client_exists(db: &Database, id: &str) -> rusqlite::Result<bool> {
    let id = id.to_owned();
    db.durable
        .call(move |conn| conn.query_row("SELECT EXISTS(SELECT 1 FROM remote_clients WHERE id=?1)", [id], |row| row.get(0)))
        .await
}

/// `new` replaces `old`, and is met in iCloud where `old` was, unless it was invited to a place of its own.
pub(crate) async fn inherit(db: &Database, new: &str, old: &str) -> rusqlite::Result<()> {
    let (new, old) = (new.to_owned(), old.to_owned());
    db.durable
        .call(move |conn| {
            conn.execute(
                "INSERT OR IGNORE INTO remote_guests (client, invitation)
                 VALUES (?1, COALESCE((SELECT invitation FROM remote_guests WHERE client=?2), ?2))",
                params![new, old],
            )?;
            Ok(())
        })
        .await
}

/// Forgets a client; answers whether there was one.
pub(crate) async fn remove_client(db: &Database, id: &str) -> rusqlite::Result<bool> {
    let id = id.to_owned();
    db.durable
        .call(move |conn| {
            conn.execute("DELETE FROM remote_guests WHERE client=?1", [&id])?;
            conn.execute("DELETE FROM remote_notified WHERE client=?1", [&id])?;
            Ok(conn.execute("DELETE FROM remote_clients WHERE id=?1", [&id])? > 0)
        })
        .await
}

/// The paired devices that want notifications (`news`), and the place in iCloud each is met at.
pub(crate) async fn notified(db: &Database) -> rusqlite::Result<Vec<(String, String)>> {
    db.durable
        .call(|conn| {
            let mut statement = conn.prepare(
                "SELECT notified.client, COALESCE(invitation, notified.client) FROM remote_notified notified
                 LEFT JOIN remote_guests guest ON guest.client = notified.client",
            )?;
            let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            rows.collect()
        })
        .await
}

pub(crate) async fn set_notified(db: &Database, client: &str, wanted: bool) -> rusqlite::Result<()> {
    let client = client.to_owned();
    db.durable
        .call(move |conn| {
            let change = if wanted { "INSERT OR IGNORE INTO remote_notified (client) VALUES (?1)" } else { "DELETE FROM remote_notified WHERE client=?1" };
            conn.execute(change, [client])?;
            Ok(())
        })
        .await
}

pub use super::handshake::Peer;

/// Keeps a peer, replacing one paired before under the same id.
pub(crate) async fn keep_peer(db: &Database, peer: &Peer, token: &str) -> rusqlite::Result<()> {
    let (peer, token) = (peer.clone(), token.to_owned());
    let addresses = serde_json::to_string(&peer.addresses).unwrap_or_else(|_| "[]".into());
    db.durable
        .call(move |conn| {
            conn.execute(
                "INSERT INTO remote_peers (id, name, addresses, token, created_at) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(id) DO UPDATE SET name=excluded.name, addresses=excluded.addresses, token=excluded.token",
                params![peer.id, peer.name, addresses, token, now()],
            )?;
            Ok(())
        })
        .await
}

pub(crate) async fn peers(db: &Database) -> rusqlite::Result<Vec<Peer>> {
    db.durable
        .call(|conn| {
            let mut statement = conn.prepare("SELECT id, name, addresses FROM remote_peers ORDER BY created_at")?;
            let rows = statement.query_map([], |row| {
                let addresses: String = row.get(2)?;
                Ok(Peer {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    addresses: serde_json::from_str(&addresses).unwrap_or_default(),
                })
            })?;
            rows.collect()
        })
        .await
}

pub(crate) async fn set_addresses(db: &Database, id: &str, addresses: &[String]) -> rusqlite::Result<()> {
    let (id, addresses) = (id.to_owned(), serde_json::to_string(addresses).unwrap_or_else(|_| "[]".into()));
    db.durable
        .call(move |conn| {
            conn.execute("UPDATE remote_peers SET addresses=?1 WHERE id=?2", params![addresses, id])?;
            Ok(())
        })
        .await
}

/// Every paired Mac's token, by its id.
pub(crate) async fn peer_tokens(db: &Database) -> rusqlite::Result<std::collections::HashMap<String, String>> {
    db.durable
        .call(|conn| {
            let mut statement = conn.prepare("SELECT id, token FROM remote_peers")?;
            let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            rows.collect()
        })
        .await
}

/// The token a request to a peer carries.
pub(crate) async fn peer_token(db: &Database, id: &str) -> rusqlite::Result<Option<String>> {
    let id = id.to_owned();
    db.durable
        .call(move |conn| conn.query_row("SELECT token FROM remote_peers WHERE id=?1", [id], |row| row.get(0)).optional())
        .await
}

pub(crate) async fn forget_peer(db: &Database, id: &str) -> rusqlite::Result<bool> {
    let id = id.to_owned();
    db.durable.call(move |conn| Ok(conn.execute("DELETE FROM remote_peers WHERE id=?1", [id])? > 0)).await
}
