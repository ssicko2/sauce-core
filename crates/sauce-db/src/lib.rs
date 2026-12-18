//! SQLite-backed asset library. Times are Unix milliseconds unless otherwise specified.
use rusqlite::{named_params, Connection, OptionalExtension, Row, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    io,
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;
mod collab;
mod library;
mod relocation;
mod sync;
pub use collab::{CollabDrop, CollabReplica};
pub use library::Playlist;
pub use relocation::library_root;
pub use sync::{Stem, StoredPeer};

#[derive(Debug, thiserror::Error)]
pub enum DbError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error("Unsupported schema version {0}")]
    Schema(i64),
    #[error("Invalid asset UUID")]
    InvalidId,
    #[error("Invalid BPM or duration")]
    InvalidNumber,
    #[error("Asset changed during transfer")]
    Conflict,
    #[error("Unknown, inactive or incompatible collab drop or track")]
    InvalidDrop,
}

pub type Result<T> = std::result::Result<T, DbError>;

macro_rules! text_enum {
    ($name:ident { $($variant:ident => $text:literal),+ }) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
        #[serde(rename_all = "lowercase")]
        pub enum $name { $($variant),+ }

        impl rusqlite::ToSql for $name {
            fn to_sql(&self) -> rusqlite::Result<rusqlite::types::ToSqlOutput<'_>> {
                Ok(match self { $(Self::$variant => $text),+ }.into())
            }
        }
        impl rusqlite::types::FromSql for $name {
            fn column_result(value: rusqlite::types::ValueRef<'_>) -> rusqlite::types::FromSqlResult<Self> {
                match value.as_str()? {
                    $($text => Ok(Self::$variant),)+
                    _ => Err(rusqlite::types::FromSqlError::InvalidType),
                }
            }
        }
    };
}

text_enum!(AssetKind { Song=>"song", Beat=>"beat", Loop=>"loop", Wip=>"wip" });
text_enum!(AssetSource { Local=>"local", Synced=>"synced", Feed=>"feed" });
text_enum!(LyricsMode { None=>"none", Plain=>"plain", Synced=>"synced" });
text_enum!(DropDirection { Outgoing=>"outgoing", Incoming=>"incoming" });

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SauceAsset {
    pub sauce_id: String,
    pub version: i64,
    pub blake3_hash: String,
    pub kind: AssetKind,
    pub source: AssetSource,
    pub file_path: String,
    pub lrc_path: Option<String>,
    #[serde(default)]
    pub lrc_blake3: Option<String>,
    #[serde(default)]
    pub has_cover: bool,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub bpm: Option<f64>,
    pub musical_key: Option<String>,
    pub duration_secs: f64,
    pub codec: String,
    pub lyrics_mode: LyricsMode,
    pub loop_start_ms: Option<i64>,
    pub loop_end_ms: Option<i64>,
    pub file_mtime: i64,
    pub updated_at: i64,
}

impl SauceAsset {
    pub fn new(file_path: impl Into<String>, blake3_hash: impl Into<String>) -> Self {
        Self {
            sauce_id: Uuid::new_v4().to_string(),
            version: 1,
            blake3_hash: blake3_hash.into(),
            kind: AssetKind::Song,
            source: AssetSource::Local,
            file_path: file_path.into(),
            lrc_path: None,
            lrc_blake3: None,
            has_cover: false,
            title: String::new(),
            artist: String::new(),
            album: String::new(),
            bpm: None,
            musical_key: None,
            duration_secs: 0.,
            codec: String::new(),
            lyrics_mode: LyricsMode::None,
            loop_start_ms: None,
            loop_end_ms: None,
            file_mtime: 0,
            updated_at: now_ms(),
        }
    }
    fn from_row(row: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            sauce_id: row.get("sauce_id")?,
            version: row.get("version")?,
            blake3_hash: row.get("blake3_hash")?,
            kind: row.get("kind")?,
            source: row.get("source")?,
            file_path: row.get("file_path")?,
            lrc_path: row.get("lrc_path")?,
            lrc_blake3: row.get("lrc_blake3")?,
            has_cover: row.get("has_cover")?,
            title: row.get("title")?,
            artist: row.get("artist")?,
            album: row.get("album")?,
            bpm: row.get("bpm")?,
            musical_key: row.get("musical_key")?,
            duration_secs: row.get("duration_secs")?,
            codec: row.get("codec")?,
            lyrics_mode: row.get("lyrics_mode")?,
            loop_start_ms: row.get("loop_start_ms")?,
            loop_end_ms: row.get("loop_end_ms")?,
            file_mtime: row.get("file_mtime")?,
            updated_at: row.get("updated_at")?,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestEntry {
    pub sauce_id: String,
    pub version: i64,
    pub blake3_hash: String,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

/// Streaming hash of the exact on-disk bytes, including embedded tags.
pub fn hash_file_blake3(path: impl AsRef<Path>) -> io::Result<String> {
    let mut hasher = blake3::Hasher::new();
    hasher.update_reader(File::open(path)?)?;
    Ok(hasher.finalize().to_hex().to_string())
}

pub struct SauceDb {
    conn: Connection,
}

impl SauceDb {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::init(Connection::open(path)?)
    }
    pub fn in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(mut conn: Connection) -> Result<Self> {
        conn.busy_timeout(Duration::from_secs(5))?;
        conn.pragma_update(None, "foreign_keys", true)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version: i64 = tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            0 => tx.execute_batch(include_str!("schema.sql"))?,
            1..=4 => (),
            other => return Err(DbError::Schema(other)),
        }
        if version < 2 {
            tx.execute_batch(include_str!("sync_v2.sql"))?;
        }
        if version < 3 {
            tx.execute_batch(include_str!("library_v3.sql"))?;
        }
        if version < 4 {
            tx.execute_batch(include_str!("collab_v4.sql"))?;
        }
        tx.commit()?;
        Ok(Self { conn })
    }

    /// The stored version wins over stale input. Each save advances it at least once.
    pub fn upsert_asset(&self, a: &SauceAsset) -> Result<SauceAsset> {
        Self::write_asset(&self.conn, a, false)
    }

    fn write_asset(conn: &Connection, a: &SauceAsset, replica: bool) -> Result<SauceAsset> {
        if Uuid::parse_str(&a.sauce_id).is_err() {
            return Err(DbError::InvalidId);
        }
        if !a.duration_secs.is_finite() || a.bpm.is_some_and(|b| !b.is_finite()) {
            return Err(DbError::InvalidNumber);
        }
        Ok(conn.query_row(
            "INSERT INTO assets (
              sauce_id,version,blake3_hash,kind,source,file_path,lrc_path,title,artist,album,bpm,
              musical_key,duration_secs,codec,lyrics_mode,loop_start_ms,loop_end_ms,file_mtime,updated_at,
              has_cover,lrc_blake3
            ) VALUES (
              :id,MAX(1,:version),:hash,:kind,:source,:path,:lrc,:title,:artist,:album,:bpm,
              :key,:duration,:codec,:lyrics,:start,:end,:mtime,:now,:cover,:lrc_hash
            ) ON CONFLICT(sauce_id) DO UPDATE SET
              version=CASE WHEN :replica THEN excluded.version ELSE MAX(assets.version+1,excluded.version) END,
              blake3_hash=:hash,kind=:kind,
              source=:source,file_path=:path,lrc_path=:lrc,title=:title,artist=:artist,album=:album,
              bpm=:bpm,musical_key=:key,duration_secs=:duration,codec=:codec,lyrics_mode=:lyrics,
              loop_start_ms=:start,loop_end_ms=:end,file_mtime=:mtime,updated_at=:now,
              has_cover=:cover,lrc_blake3=:lrc_hash
            RETURNING *",
            named_params! {
                ":replica": replica,
                ":id": a.sauce_id,
                ":version": a.version,
                ":hash": a.blake3_hash,
                ":kind": a.kind,
                ":source": a.source,
                ":path": a.file_path,
                ":lrc": a.lrc_path,
                ":cover": a.has_cover,
                ":lrc_hash": a.lrc_blake3,
                ":title": a.title,
                ":artist": a.artist,
                ":album": a.album,
                ":bpm": a.bpm,
                ":key": a.musical_key,
                ":duration": a.duration_secs,
                ":codec": a.codec,
                ":lyrics": a.lyrics_mode,
                ":start": a.loop_start_ms,
                ":end": a.loop_end_ms,
                ":mtime": a.file_mtime,
                ":now": now_ms(),
            },
            SauceAsset::from_row,
        )?)
    }

    /// Refresh the digest after an external editor saves in place. Offline
    /// records keep their last known digest. This performs blocking file I/O.
    pub fn bump_asset_version(&self, sauce_id: &str) -> Result<i64> {
        let current = self
            .get_asset(sauce_id)?
            .ok_or(rusqlite::Error::QueryReturnedNoRows)?;
        let path = Path::new(&current.file_path);
        let digest = if path.try_exists()? {
            hash_file_blake3(path)?
        } else {
            current.blake3_hash
        };
        self.conn
            .query_row(
                "UPDATE assets SET version=version+1, updated_at=?2, blake3_hash=?3
             WHERE sauce_id=?1 AND version=?4 RETURNING version",
                (sauce_id, now_ms(), digest, current.version),
                |r| r.get(0),
            )
            .optional()?
            .ok_or(DbError::Conflict)
    }
    pub fn get_asset(&self, sauce_id: &str) -> Result<Option<SauceAsset>> {
        Ok(self
            .conn
            .query_row(
                "SELECT * FROM assets WHERE sauce_id=?1",
                [sauce_id],
                SauceAsset::from_row,
            )
            .optional()?)
    }
    pub fn list_assets(&self) -> Result<Vec<SauceAsset>> {
        self.search_assets("")
    }
    /// Literal substring search of title, artist and kind. SQL wildcards stay literal.
    pub fn search_assets(&self, query: &str) -> Result<Vec<SauceAsset>> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM assets WHERE ?1='' OR instr(lower(title),lower(?1)) > 0
             OR instr(lower(artist),lower(?1)) > 0 OR instr(kind,lower(?1)) > 0
             ORDER BY updated_at DESC,sauce_id",
        )?;
        let rows = stmt.query_map([query.trim()], SauceAsset::from_row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }
    pub fn get_sync_manifest(&self) -> Result<Vec<ManifestEntry>> {
        let mut stmt = self
            .conn
            .prepare("SELECT sauce_id,version,blake3_hash FROM assets WHERE source_drop_id IS NULL ORDER BY sauce_id")?;
        let rows = stmt.query_map([], |r| {
            Ok(ManifestEntry {
                sauce_id: r.get(0)?,
                version: r.get(1)?,
                blake3_hash: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }
    pub fn delete_asset(&self, sauce_id: &str) -> Result<bool> {
        Ok(self
            .conn
            .execute("DELETE FROM assets WHERE sauce_id=?1", [sauce_id])?
            != 0)
    }
}

#[cfg(test)]
mod tests;
