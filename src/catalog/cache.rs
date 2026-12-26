use super::index::{Index, MAX_BYTES};
use crate::db::Profile;
use anyhow::Result;
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use std::{path::Path, time::Duration};

const FILE: &str = "catalog-v1.sqlite3";

/// Only inspect snapshot metadata before SHOW GRANTS. Never read the
/// object list until this exact connection has proved broad visibility.
pub(super) fn has_candidate(root: &Path, p: &Profile, identity: &str) -> Result<bool> {
    if !root.join(FILE).exists() {
        return Ok(false);
    }
    Ok(connect(root, false)?.query_row(
        "SELECT EXISTS(SELECT 1 FROM snapshots
         WHERE profile=?1 AND db=?2 AND identity=?3 AND saved >= unixepoch()-604800)",
        params![p.id, p.database, identity],
        |row| row.get(0),
    )?)
}

fn connect(root: &Path, write: bool) -> Result<Connection> {
    let flags = if write {
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE
    } else {
        OpenFlags::SQLITE_OPEN_READ_ONLY
    };
    // macOS /var and /tmp are links. Resolve the already verified private
    // parent, but keep NOFOLLOW for the database file itself.
    let conn = Connection::open_with_flags(
        root.canonicalize()?.join(FILE),
        flags | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    conn.busy_timeout(Duration::from_millis(if write { 500 } else { 20 }))?;
    conn.execute_batch("PRAGMA trusted_schema=OFF;")?;
    Ok(conn)
}

/// The caller has authenticated and checked database-wide access on this
/// connection. Only a complete snapshot can replace another complete snapshot.
pub(super) fn read(root: &Path, p: &Profile, identity: &str) -> Result<Option<(Index, bool)>> {
    let conn = connect(root, false)?;
    let row = conn
        .query_row(
            "SELECT objects, n, saved >= unixepoch()-86400 FROM snapshots
         WHERE profile=?1 AND db=?2 AND identity=?3 AND saved >= unixepoch()-604800
           AND length(objects) <= ?4",
            params![p.id, p.database, identity, MAX_BYTES as i64],
            |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, u32>(1)? as usize,
                    r.get::<_, bool>(2)?,
                ))
            },
        )
        .optional()?;
    row.map(|(blob, count, fresh)| Ok((Index::decode(&blob, count)?, fresh)))
        .transpose()
}

pub(super) fn write(
    root: &Path,
    p: &Profile,
    identity: &str,
    index: &Index,
    current: impl FnOnce() -> bool,
) -> Result<()> {
    let bytes = index.encode();
    let mut conn = connect(root, true)?;
    let tx = conn.transaction()?;
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS snapshots (
           profile TEXT NOT NULL, db TEXT NOT NULL, identity TEXT NOT NULL,
           saved INTEGER NOT NULL, n INTEGER NOT NULL, objects BLOB NOT NULL,
           PRIMARY KEY(profile, db)
         ) WITHOUT ROWID;",
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO snapshots VALUES(?1, ?2, ?3, unixepoch(), ?4, ?5)",
        params![p.id, p.database, identity, index.len() as i64, bytes],
    )?;
    // Bound both the number and combined size of old directory snapshots.
    tx.execute(
        "DELETE FROM snapshots WHERE saved < unixepoch()-604800 OR (profile,db) IN (
           SELECT profile,db FROM (
             SELECT profile,db, row_number() OVER w AS pos, sum(length(objects)) OVER w AS bytes
             FROM snapshots WINDOW w AS (
               ORDER BY saved DESC, (profile=?1 AND db=?2) DESC, profile, db ROWS UNBOUNDED PRECEDING
             )
           ) WHERE pos > 64 OR bytes > 268435456
         )",
        params![p.id, p.database],
    )?;
    if current() {
        tx.commit()?;
    }
    Ok(())
}

pub(super) fn forget(root: &Path, id: &str) -> Result<()> {
    if root.join(FILE).exists() {
        connect(root, true)?.execute("DELETE FROM snapshots WHERE profile=?1", [id])?;
    }
    Ok(())
}
