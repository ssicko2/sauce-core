use crate::{now_ms, AssetSource, DbError, DropDirection, Result, SauceAsset, SauceDb, Stem};
use rusqlite::{params, Connection, OptionalExtension, Row, TransactionBehavior};
use std::collections::HashSet;

// Deliberately no Debug. Both the secret and the ticket grant access.
pub struct CollabDrop {
    pub drop_id: String,
    pub direction: DropDirection,
    pub title: String,
    pub extra_key: String,
    pub owner_handle: String,
    pub sender_node_id: String,
    pub share_secret: String,
    pub scoped_ticket: String,
    pub version: u32,
    pub is_active: bool,
    pub track_count: u32,
    pub updated_at: i64,
}

const SELECT_DROP: &str = "SELECT d.*, (SELECT count(*) FROM collab_drop_tracks t
    WHERE t.drop_id=d.drop_id) AS track_count FROM collab_drops d";

fn read_drop(row: &Row<'_>) -> rusqlite::Result<CollabDrop> {
    Ok(CollabDrop {
        drop_id: row.get("drop_id")?,
        direction: row.get("direction")?,
        title: row.get("title")?,
        extra_key: row.get("extra_key")?,
        owner_handle: row.get("owner_handle")?,
        sender_node_id: row.get("sender_node_id")?,
        share_secret: row.get("share_secret")?,
        scoped_ticket: row.get("scoped_ticket")?,
        version: row.get("version")?,
        is_active: row.get("is_active")?,
        track_count: row.get("track_count")?,
        updated_at: row.get("updated_at")?,
    })
}

pub struct CollabReplica<'a> {
    pub remote_id: &'a str,
    pub asset: &'a SauceAsset,
    pub stems: &'a [Stem],
    pub expected: Option<&'a SauceAsset>,
}

fn require(changed: usize) -> Result<()> {
    if changed == 1 {
        Ok(())
    } else {
        Err(DbError::InvalidDrop)
    }
}

fn select_tracks(conn: &Connection, id: &str, tracks: &[String]) -> Result<()> {
    let mut insert = conn.prepare(
        "INSERT INTO collab_drop_tracks(drop_id,track_id,added_at)
        SELECT ?1,sauce_id,?3 FROM assets WHERE sauce_id=?2 AND source_drop_id IS NULL",
    )?;
    for track in tracks.iter().collect::<HashSet<_>>() {
        require(insert.execute((id, track, now_ms()))?)?;
    }
    Ok(())
}

impl SauceDb {
    pub fn source_drop_id(&self, id: &str) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row(
                "SELECT source_drop_id FROM assets WHERE sauce_id=?1",
                [id],
                |r| r.get(0),
            )
            .optional()?
            .flatten())
    }

    pub fn personal_assets(&self, only: Option<&str>) -> Result<Vec<SauceAsset>> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM assets WHERE source_drop_id IS NULL
            AND (?1 IS NULL OR sauce_id=?1) ORDER BY sauce_id",
        )?;
        let rows = stmt.query_map([only], SauceAsset::from_row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn collab_drop(&self, id: &str) -> Result<Option<CollabDrop>> {
        Ok(self
            .conn
            .query_row(
                &format!("{SELECT_DROP} WHERE d.drop_id=?1"),
                [id],
                read_drop,
            )
            .optional()?)
    }

    pub fn list_collab_drops(&self) -> Result<Vec<CollabDrop>> {
        let mut stmt = self
            .conn
            .prepare(&format!("{SELECT_DROP} ORDER BY updated_at DESC, drop_id"))?;
        let rows = stmt.query_map([], read_drop)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The first field is the producer's track ID. The asset always uses the
    /// local library ID for playback, playlists and edits.
    pub fn drop_members(&self, id: &str) -> Result<Vec<(String, SauceAsset)>> {
        let mut stmt = self.conn.prepare(
            "SELECT COALESCE(a.source_track_id,a.sauce_id),a.*
            FROM collab_drop_tracks t JOIN assets a ON a.sauce_id=t.track_id
            WHERE t.drop_id=?1 ORDER BY t.added_at,t.track_id",
        )?;
        let rows = stmt.query_map([id], |r| Ok((r.get(0)?, SauceAsset::from_row(r)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn list_drop_tracks(&self, id: &str) -> Result<Vec<SauceAsset>> {
        Ok(self.drop_members(id)?.into_iter().map(|(_, a)| a).collect())
    }

    pub fn insert_collab_drop(&mut self, d: &CollabDrop, tracks: &[String]) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute(
            "INSERT INTO collab_drops(drop_id,direction,title,extra_key,owner_handle,
            sender_node_id,share_secret,scoped_ticket,created_at,updated_at)
            VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?9)",
            params![
                d.drop_id,
                d.direction,
                d.title,
                d.extra_key,
                d.owner_handle,
                d.sender_node_id,
                d.share_secret,
                d.scoped_ticket,
                now_ms()
            ],
        )?;
        match d.direction {
            DropDirection::Outgoing => select_tracks(&tx, &d.drop_id, tracks)?,
            DropDirection::Incoming if !tracks.is_empty() => return Err(DbError::InvalidDrop),
            _ => {}
        }
        Ok(tx.commit()?)
    }

    pub fn update_collab_drop_tracks(&mut self, id: &str, tracks: &[String]) -> Result<()> {
        let tx = self.conn.transaction()?;
        require(tx.execute(
            "UPDATE collab_drops SET version=version+1,updated_at=?2
            WHERE drop_id=?1 AND direction='outgoing' AND is_active=1",
            (id, now_ms()),
        )?)?;
        tx.execute("DELETE FROM collab_drop_tracks WHERE drop_id=?1", [id])?;
        select_tracks(&tx, id, tracks)?;
        Ok(tx.commit()?)
    }

    pub fn update_collab_ticket(&self, id: &str, ticket: &str) -> Result<()> {
        require(self.conn.execute(
            "UPDATE collab_drops SET scoped_ticket=?2,updated_at=?3
            WHERE drop_id=?1 AND is_active=1",
            (id, ticket, now_ms()),
        )?)
    }

    pub fn deactivate_collab_drop(&self, id: &str) -> Result<()> {
        require(self.conn.execute(
            "UPDATE collab_drops SET is_active=0,updated_at=?2
            WHERE drop_id=?1 AND direction='outgoing'",
            (id, now_ms()),
        )?)
    }

    /// Only an explicit owner action may overwrite a revocation.
    pub fn set_collab_peer(
        &self,
        id: &str,
        peer: &str,
        handle: Option<&str>,
        authorized: bool,
    ) -> Result<()> {
        let status = if authorized { "authorized" } else { "revoked" };
        require(self.conn.execute("INSERT INTO collab_drop_peers(drop_id,peer_node_id,peer_handle,status,updated_at)
            SELECT drop_id,?2,?3,?4,?5 FROM collab_drops WHERE drop_id=?1 AND direction='outgoing' AND is_active=1
            ON CONFLICT(drop_id,peer_node_id) DO UPDATE SET status=?4, updated_at=?5, peer_handle=COALESCE(?3,peer_handle)",
            (id,peer,handle,status,now_ms()))?)
    }

    pub fn record_collab_peer(&self, id: &str, peer: &str) -> Result<()> {
        self.conn.execute("INSERT INTO collab_drop_peers(drop_id,peer_node_id,status,updated_at)
            SELECT drop_id,?2,'authorized',?3 FROM collab_drops WHERE drop_id=?1 AND direction='outgoing' AND is_active=1
            ON CONFLICT(drop_id,peer_node_id) DO NOTHING",(id,peer,now_ms()))?;
        Ok(())
    }

    pub fn collab_access(
        &self,
        id: &str,
        version: u32,
        peer: &str,
        track: Option<&str>,
    ) -> Result<bool> {
        Ok(self.conn.prepare_cached("SELECT EXISTS(
            SELECT 1 FROM collab_drops d JOIN collab_drop_peers p USING(drop_id)
            WHERE d.drop_id=?1 AND d.direction='outgoing' AND d.is_active=1
            AND d.version=?2 AND p.peer_node_id=?3 AND p.status='authorized'
            AND (?4 IS NULL OR EXISTS(SELECT 1 FROM collab_drop_tracks WHERE drop_id=?1 AND track_id=?4)))")?
            .query_row((id,version,peer,track), |r| r.get(0))?)
    }

    /// Publish only after all hashes and the sender's final acknowledgement.
    /// No incoming row is ever visible to a personal sync, even transiently.
    pub fn apply_collab_manifest(
        &mut self,
        id: &str,
        version: u32,
        keep: &HashSet<String>,
        changes: &[CollabReplica<'_>],
    ) -> Result<Vec<(String, Vec<String>)>> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require(tx.execute(
            "UPDATE collab_drops SET version=?2,updated_at=?3
            WHERE drop_id=?1 AND direction='incoming' AND is_active=1 AND version<=?2",
            (id, version, now_ms()),
        )?)?;
        for change in changes {
            let a = change.asset;
            let current = tx
                .query_row(
                    "SELECT * FROM assets WHERE sauce_id=?1",
                    [&a.sauce_id],
                    |r| {
                        Ok((
                            SauceAsset::from_row(r)?,
                            r.get::<_, Option<String>>("source_drop_id")?,
                            r.get::<_, Option<String>>("source_track_id")?,
                        ))
                    },
                )
                .optional()?;
            if !keep.contains(change.remote_id)
                || a.source != AssetSource::Synced
                || current.as_ref().map(|c| &c.0) != change.expected
                || current.is_some_and(|(_, d, t)| {
                    d.as_deref() != Some(id) || t.as_deref() != Some(change.remote_id)
                })
            {
                return Err(DbError::Conflict);
            }
            Self::write_asset(&tx, a, true)?;
            Self::write_stems(&tx, &a.sauce_id, change.stems)?;
            tx.execute(
                "UPDATE assets SET source_drop_id=?2,source_track_id=?3 WHERE sauce_id=?1",
                (&a.sauce_id, id, change.remote_id),
            )?;
            tx.execute(
                "INSERT INTO collab_drop_tracks(drop_id,track_id,added_at) VALUES(?1,?2,?3)
                ON CONFLICT DO NOTHING",
                (id, &a.sauce_id, now_ms()),
            )?;
        }
        let mut removed = Vec::new();
        {
            let mut stmt = tx.prepare("SELECT * FROM assets WHERE source_drop_id=?1")?;
            let mut rows = stmt.query([id])?;
            while let Some(row) = rows.next()? {
                if keep.contains(&row.get::<_, String>("source_track_id")?) {
                    continue;
                }
                let a = SauceAsset::from_row(row)?;
                let mut paths = vec![a.file_path];
                paths.extend(a.lrc_path);
                let mut stems = tx.prepare("SELECT file_path FROM stems WHERE sauce_id=?1")?;
                paths.extend(
                    stems
                        .query_map([&a.sauce_id], |r| r.get::<_, String>(0))?
                        .collect::<rusqlite::Result<Vec<_>>>()?,
                );
                removed.push((a.sauce_id, paths));
            }
        }
        for (local_id, _) in &removed {
            tx.execute(
                "DELETE FROM assets WHERE sauce_id=?1 AND source_drop_id=?2",
                (local_id, id),
            )?;
        }
        let count: i64 = tx.query_row(
            "SELECT count(*) FROM collab_drop_tracks WHERE drop_id=?1",
            [id],
            |r| r.get(0),
        )?;
        if count as usize != keep.len() {
            return Err(DbError::Conflict);
        }
        tx.commit()?;
        Ok(removed)
    }
}
