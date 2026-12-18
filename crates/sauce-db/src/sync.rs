use super::{now_ms, AssetSource, DbError, Result, SauceAsset, SauceDb};
use rusqlite::{params, OptionalExtension, Row, TransactionBehavior};

/// Only sealed ciphertext belongs in pair_secret. Unenrolled rows are never returned.
pub struct StoredPeer {
    pub peer_endpoint_id: String,
    pub device_name: String,
    pub role: String,
    pub pair_secret: String,
    pub last_addr_json: String,
    pub last_seen_at: i64,
    pub auto_sync: bool,
}

impl StoredPeer {
    fn read(row: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            peer_endpoint_id: row.get("peer_endpoint_id")?,
            device_name: row.get("device_name")?,
            role: row.get("role")?,
            pair_secret: row.get("pair_secret")?,
            last_addr_json: row.get("last_addr_json")?,
            last_seen_at: row.get("last_seen_at")?,
            auto_sync: row.get("auto_sync")?,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stem {
    pub name: String,
    pub file_path: String,
    pub blake3_hash: String,
}

impl SauceDb {
    pub fn path(&self) -> Option<&str> {
        self.conn.path().filter(|s| !s.is_empty())
    }

    pub fn app_value(&self, key: &str) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row("SELECT value FROM app_kv WHERE key=?1", [key], |r| r.get(0))
            .optional()?)
    }

    pub fn put_app_values(&mut self, values: &[(&str, &str)]) -> Result<()> {
        let tx = self.conn.transaction()?;
        for (k, v) in values {
            tx.execute(
                "INSERT INTO app_kv(key,value) VALUES (?1,?2)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (k, v),
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn save_peer(&self, peer: &StoredPeer) -> Result<()> {
        self.conn.execute(
            "INSERT INTO sync_peers
            (peer_endpoint_id,device_name,role,pair_secret,last_addr_json,last_seen_at,auto_sync)
            VALUES (?1,?2,?3,?4,?5,?6,?7)
            ON CONFLICT(peer_endpoint_id) DO UPDATE SET
            device_name=?2,role=?3,pair_secret=?4,last_addr_json=?5,last_seen_at=?6,
            auto_sync=CASE WHEN sync_peers.pair_secret IS NULL THEN ?7 ELSE sync_peers.auto_sync END",
            params![
                peer.peer_endpoint_id,
                peer.device_name,
                peer.role,
                peer.pair_secret,
                peer.last_addr_json,
                peer.last_seen_at,
                peer.auto_sync
            ],
        )?;
        Ok(())
    }

    pub fn paired_peer(&self, id: &str) -> Result<Option<StoredPeer>> {
        Ok(self
            .conn
            .query_row(
                "SELECT * FROM sync_peers WHERE peer_endpoint_id=?1
            AND pair_secret IS NOT NULL",
                [id],
                StoredPeer::read,
            )
            .optional()?)
    }

    pub fn paired_peers(&self) -> Result<Vec<StoredPeer>> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM sync_peers WHERE pair_secret IS NOT NULL ORDER BY peer_endpoint_id",
        )?;
        let rows = stmt.query_map([], StoredPeer::read)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn set_peer_auto_sync(&self, id: &str, enabled: bool) -> Result<bool> {
        Ok(self.conn.execute("UPDATE sync_peers SET auto_sync=?2 WHERE peer_endpoint_id=?1 AND pair_secret IS NOT NULL",(id,enabled))?==1)
    }

    pub fn remove_peer(&self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .execute("DELETE FROM sync_peers WHERE peer_endpoint_id=?1", [id])?
            == 1)
    }

    pub fn touch_peer(&self, id: &str, addr: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE sync_peers SET last_seen_at=?2,last_addr_json=?3 WHERE peer_endpoint_id=?1",
            (id, now_ms(), addr),
        )?;
        Ok(())
    }

    pub fn list_stems(&self, id: &str) -> Result<Vec<Stem>> {
        let mut stmt = self.conn.prepare(
            "SELECT name,file_path,blake3_hash FROM stems WHERE sauce_id=?1 ORDER BY name",
        )?;
        let rows = stmt.query_map([id], |r| {
            Ok(Stem {
                name: r.get(0)?,
                file_path: r.get(1)?,
                blake3_hash: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn write_stems(conn: &rusqlite::Connection, id: &str, stems: &[Stem]) -> Result<()> {
        conn.execute("DELETE FROM stems WHERE sauce_id=?1", [id])?;
        for stem in stems {
            conn.execute(
                "INSERT INTO stems(sauce_id,name,file_path,blake3_hash) VALUES(?1,?2,?3,?4)",
                params![id, stem.name, stem.file_path, stem.blake3_hash],
            )?;
        }
        Ok(())
    }

    /// Save a local revision and its full stem set with a single version increment.
    pub fn save_asset_with_stems(&mut self, a: &SauceAsset, stems: &[Stem]) -> Result<SauceAsset> {
        let tx = self.conn.transaction()?;
        let saved = Self::write_asset(&tx, a, false)?;
        Self::write_stems(&tx, &a.sauce_id, stems)?;
        tx.commit()?;
        Ok(saved)
    }

    /// Preserve the source revision, including equal-version hash repairs. Fail
    /// if a local edit arrived after the receiver made its download decision.
    pub fn import_synced_asset(
        &mut self,
        a: &SauceAsset,
        stems: &[Stem],
        expected: Option<&SauceAsset>,
    ) -> Result<()> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = tx
            .query_row(
                "SELECT * FROM assets WHERE sauce_id=?1",
                [&a.sauce_id],
                SauceAsset::from_row,
            )
            .optional()?;
        if tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM assets WHERE sauce_id=?1 AND source_drop_id IS NOT NULL)",
            [&a.sauce_id],
            |r| r.get::<_, bool>(0),
        )? || a.source != AssetSource::Synced
            || a.version < 1
            || current.as_ref() != expected
            || expected.is_some_and(|old| old.version > a.version)
        {
            return Err(DbError::Conflict);
        }
        Self::write_asset(&tx, a, true)?;
        Self::write_stems(&tx, &a.sauce_id, stems)?;
        tx.commit()?;
        Ok(())
    }
}
