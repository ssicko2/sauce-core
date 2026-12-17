use super::{now_ms, Result, SauceAsset, SauceDb};
use rusqlite::{OptionalExtension, Row, TransactionBehavior};
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Playlist {
    pub playlist_id: String,
    pub name: String,
    pub version: i64,
    pub updated_at: i64,
}

impl Playlist {
    fn read(row: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            playlist_id: row.get("playlist_id")?,
            name: row.get("name")?,
            version: row.get("version")?,
            updated_at: row.get("updated_at")?,
        })
    }
}

impl SauceDb {
    pub fn asset_by_path(&self, path: &str) -> Result<Option<SauceAsset>> {
        Ok(self
            .conn
            .query_row(
                "SELECT * FROM assets WHERE file_path=?1 ORDER BY updated_at DESC LIMIT 1",
                [path],
                SauceAsset::from_row,
            )
            .optional()?)
    }

    pub fn path_used_elsewhere(&self, path: &str, except: &str) -> Result<bool> {
        Ok(self.conn.query_row(
            "SELECT EXISTS(
            SELECT 1 FROM assets WHERE sauce_id<>?2 AND (file_path=?1 OR lrc_path=?1)
            UNION ALL SELECT 1 FROM stems WHERE sauce_id<>?2 AND file_path=?1
        )",
            (path, except),
            |r| r.get(0),
        )?)
    }

    pub fn create_playlist(&self, name: &str) -> Result<Playlist> {
        Ok(self.conn.query_row(
            "INSERT INTO playlists (playlist_id,name,updated_at) VALUES (?1,?2,?3) RETURNING *",
            (Uuid::new_v4().to_string(), name, now_ms()),
            Playlist::read,
        )?)
    }

    pub fn list_playlists(&self) -> Result<Vec<Playlist>> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM playlists ORDER BY updated_at DESC,playlist_id")?;
        let rows = stmt.query_map([], Playlist::read)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn list_playlist_assets(&self, id: &str) -> Result<Vec<SauceAsset>> {
        let mut stmt = self.conn.prepare(
            "SELECT a.* FROM playlist_items p JOIN assets a USING(sauce_id)
            WHERE p.playlist_id=?1 ORDER BY p.position",
        )?;
        let rows = stmt.query_map([id], SauceAsset::from_row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn delete_playlist(&self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .execute("DELETE FROM playlists WHERE playlist_id=?1", [id])?
            != 0)
    }

    /// Append once in insertion order. Removing a song leaves a harmless gap.
    pub fn set_playlist_member(&mut self, id: &str, asset: &str, present: bool) -> Result<()> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let sql = if present {
            "INSERT INTO playlist_items(playlist_id,position,sauce_id)
             SELECT ?1, COALESCE((SELECT MAX(position)+1 FROM playlist_items WHERE playlist_id=?1),0), ?2
             WHERE NOT EXISTS(SELECT 1 FROM playlist_items WHERE playlist_id=?1 AND sauce_id=?2)"
        } else {
            "DELETE FROM playlist_items WHERE playlist_id=?1 AND sauce_id=?2"
        };
        if tx.execute(sql, (id, asset))? > 0 {
            tx.execute(
                "UPDATE playlists SET version=version+1,updated_at=?2 WHERE playlist_id=?1",
                (id, now_ms()),
            )?;
        }
        tx.commit()?;
        Ok(())
    }
}
