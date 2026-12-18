use crate::{invalid, FfiError, SauceCore};
use sauce_db::{
    hash_file_blake3, AssetKind, AssetSource, LyricsMode, Playlist, SauceAsset, SauceDb,
};
use std::{fs, path::Path, time::UNIX_EPOCH};

bridge_enum!(FfiAssetKind, AssetKind, Song, Beat, Loop, Wip);
bridge_enum!(FfiAssetSource, AssetSource, Local, Synced, Feed);
bridge_enum!(FfiLyricsMode, LyricsMode, None, Plain, Synced);

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiSauceAsset {
    pub sauce_id: String,
    pub version: i64,
    pub blake3_hash: String,
    pub kind: FfiAssetKind,
    pub source: FfiAssetSource,
    pub file_path: String,
    pub lrc_path: Option<String>,
    pub lrc_blake3: Option<String>,
    pub has_cover: bool,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub bpm: Option<f64>,
    pub musical_key: Option<String>,
    pub duration_secs: f64,
    pub codec: String,
    pub lyrics_mode: FfiLyricsMode,
    pub loop_start_ms: Option<i64>,
    pub loop_end_ms: Option<i64>,
    pub file_mtime: i64,
    pub updated_at: i64,
}
impl From<SauceAsset> for FfiSauceAsset {
    fn from(v: SauceAsset) -> Self {
        Self {
            sauce_id: v.sauce_id,
            version: v.version,
            blake3_hash: v.blake3_hash,
            kind: v.kind.into(),
            source: v.source.into(),
            file_path: v.file_path,
            lrc_path: v.lrc_path,
            lrc_blake3: v.lrc_blake3,
            has_cover: v.has_cover,
            title: v.title,
            artist: v.artist,
            album: v.album,
            bpm: v.bpm,
            musical_key: v.musical_key,
            duration_secs: v.duration_secs,
            codec: v.codec,
            lyrics_mode: v.lyrics_mode.into(),
            loop_start_ms: v.loop_start_ms,
            loop_end_ms: v.loop_end_ms,
            file_mtime: v.file_mtime,
            updated_at: v.updated_at,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiPlaylist {
    pub playlist_id: String,
    pub name: String,
    pub version: i64,
    pub updated_at: i64,
}
impl From<Playlist> for FfiPlaylist {
    fn from(v: Playlist) -> Self {
        Self {
            playlist_id: v.playlist_id,
            name: v.name,
            version: v.version,
            updated_at: v.updated_at,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Default)]
pub struct FfiScanSummary {
    pub imported: u64,
    pub updated: u64,
    pub unchanged: u64,
    pub errors: Vec<String>,
}

fn path_string(path: &Path) -> Result<String, FfiError> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| invalid("Path must be UTF-8"))
}

fn supported(path: &Path) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "wav"
                    | "wave"
                    | "mp3"
                    | "mp4"
                    | "m4a"
                    | "aac"
                    | "flac"
                    | "aif"
                    | "aiff"
                    | "ogg"
                    | "opus"
                    | "alac"
                    | "caf"
                    | "mka"
                    | "aifc"
                    | "oga"
            )
        })
}

fn refresh(asset: &mut SauceAsset) -> Result<(), FfiError> {
    let path = Path::new(&asset.file_path);
    let meta = sauce_tags::read_track_metadata(path)?;
    asset.blake3_hash = hash_file_blake3(path)?;
    // Synced files use <uuid>.<ext>. With no title tag the reader falls back
    // to that stem, but the manifest can already carry a human-readable title.
    if asset.source != AssetSource::Synced || meta.title != asset.sauce_id || asset.title.is_empty()
    {
        asset.title = meta.title;
    }
    asset.artist = meta.artist;
    asset.album = meta.album;
    asset.bpm = meta.bpm.filter(|n| *n > 0).map(f64::from);
    asset.musical_key = (!meta.musical_key.is_empty()).then_some(meta.musical_key);
    asset.duration_secs = meta.duration_secs;
    asset.codec = meta.codec;
    asset.has_cover = meta.has_cover;
    asset.lyrics_mode = FfiLyricsMode::from(meta.lyrics_mode).into();
    let side = path.with_extension("lrc");
    if side.try_exists()? {
        asset.lrc_path = Some(path_string(&side)?);
        asset.lrc_blake3 = Some(hash_file_blake3(side)?);
    } else {
        asset.lrc_path = None;
        asset.lrc_blake3 = None;
    }
    asset.file_mtime = fs::metadata(path)?
        .modified()?
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64;
    Ok(())
}

enum Change {
    New,
    Updated,
    Same,
}

fn require_asset(db: &SauceDb, id: &str) -> Result<SauceAsset, FfiError> {
    db.get_asset(id)?.ok_or_else(|| FfiError::AssetMissing {
        sauce_id: id.into(),
    })
}

impl SauceCore {
    // Reserve only directories belonging to an incoming drop. A Files user
    // may already keep unrelated recordings under Documents/Shared.
    fn managed_collab_path(&self, path: &Path) -> Result<bool, FfiError> {
        let Some(root) = self.sync.shared_dir() else {
            return Ok(false);
        };
        let Some(id) = path
            .strip_prefix(root)
            .ok()
            .and_then(|suffix| suffix.iter().next())
            .and_then(|component| component.to_str())
        else {
            return Ok(false);
        };
        Ok(self
            .database()?
            .collab_drop(id)?
            .is_some_and(|d| d.direction == sauce_db::DropDirection::Incoming))
    }

    fn index(&self, path: &Path, kind: FfiAssetKind) -> Result<(SauceAsset, Change), FfiError> {
        let path = path_string(&path.canonicalize()?)?;
        let existing = self.database()?.asset_by_path(&path)?;
        // The managed directory also contains standalone stem WAVs. They must
        // never become independent personal tracks during a Files refresh.
        if self.managed_collab_path(Path::new(&path))? {
            return existing
                .map(|a| (a, Change::Same))
                .ok_or_else(|| invalid("Managed collab file"));
        }
        let mut asset = existing
            .clone()
            .unwrap_or_else(|| SauceAsset::new(&path, ""));
        // A scanner's default classification only applies to new files.
        if existing.is_none() {
            asset.kind = kind.into();
        }
        refresh(&mut asset)?;
        let db = self.database()?;
        if db.asset_by_path(&path)? != existing {
            return Err(sauce_db::DbError::Conflict.into());
        }
        let change = match existing {
            Some(original) if original == asset => return Ok((asset, Change::Same)),
            Some(_) => Change::Updated,
            None => Change::New,
        };
        Ok((db.upsert_asset(&asset)?, change))
    }

    pub(crate) fn edit_asset(
        &self,
        id: &str,
        kind: Option<FfiAssetKind>,
        write: impl FnOnce(&Path) -> sauce_tags::Result<()>,
    ) -> Result<FfiSauceAsset, FfiError> {
        // Sync publication uses this same lock. Keep the tag write, digest
        // and version together so a remote install cannot race the edit.
        let saved = {
            let db = self.database()?;
            let mut asset = require_asset(&db, id)?;
            if db.source_drop_id(id)?.is_some() {
                return Err(invalid("Shared tracks are read-only"));
            }
            write(Path::new(&asset.file_path))?;
            refresh(&mut asset)?;
            if let Some(kind) = kind {
                asset.kind = kind.into();
            }
            db.upsert_asset(&asset)?
        };
        self.sync.changed(Some(id.to_owned()));
        Ok(saved.into())
    }
}

#[uniffi::export]
impl SauceCore {
    pub fn import_local_file(
        &self,
        audio_path: String,
        kind: FfiAssetKind,
    ) -> Result<FfiSauceAsset, FfiError> {
        let (asset, change) = self.index(Path::new(&audio_path), kind)?;
        if !matches!(change, Change::Same) {
            self.sync.changed(Some(asset.sauce_id.clone()));
        }
        Ok(asset.into())
    }

    pub fn scan_directory(
        &self,
        dir_path: String,
        kind: FfiAssetKind,
    ) -> Result<FfiScanSummary, FfiError> {
        let mut summary = FfiScanSummary::default();
        // Keep only one directory descriptor open even in very wide trees.
        let root = Path::new(&dir_path);
        let mut pending = vec![root.to_owned()];
        while let Some(folder) = pending.pop() {
            if self
                .managed_collab_path(&folder.canonicalize().unwrap_or_else(|_| folder.clone()))?
            {
                continue;
            }
            let dir = match fs::read_dir(&folder) {
                Ok(dir) => dir,
                Err(e) if folder == root => return Err(e.into()),
                Err(e) => {
                    summary.errors.push(format!("{}: {e}", folder.display()));
                    continue;
                }
            };
            for entry in dir {
                let entry = match entry {
                    Ok(entry) => entry,
                    Err(e) => {
                        summary.errors.push(e.to_string());
                        continue;
                    }
                };
                let path = entry.path();
                // Do not follow symlinks out of a linked directory or into cycles.
                match entry.file_type() {
                    Ok(t) if t.is_dir() => pending.push(path),
                    Ok(t) if t.is_file() && supported(&path) => match self.index(&path, kind) {
                        Ok((_, Change::New)) => summary.imported += 1,
                        Ok((_, Change::Updated)) => summary.updated += 1,
                        Ok((_, Change::Same)) => summary.unchanged += 1,
                        Err(e) => summary.errors.push(format!("{}: {e}", path.display())),
                    },
                    Ok(_) => (),
                    Err(e) => summary.errors.push(format!("{}: {e}", path.display())),
                }
            }
        }
        if summary.imported + summary.updated > 0 {
            self.sync.changed(None);
        }
        Ok(summary)
    }

    pub fn list_assets(
        &self,
        kind_filter: Option<FfiAssetKind>,
        search_query: Option<String>,
    ) -> Result<Vec<FfiSauceAsset>, FfiError> {
        Ok(self
            .database()?
            .search_assets(search_query.as_deref().unwrap_or_default())?
            .into_iter()
            .filter(|a| kind_filter.is_none_or(|k| a.kind == k.into()))
            .map(Into::into)
            .collect())
    }

    pub fn get_asset(&self, sauce_id: String) -> Result<Option<FfiSauceAsset>, FfiError> {
        Ok(self.database()?.get_asset(&sauce_id)?.map(Into::into))
    }

    pub fn delete_asset(&self, sauce_id: String, delete_local_files: bool) -> Result<(), FfiError> {
        let db = self.database()?;
        let asset = require_asset(&db, &sauce_id)?;
        if delete_local_files {
            let stems = db.list_stems(&sauce_id)?;
            for path in asset
                .lrc_path
                .iter()
                .chain(stems.iter().map(|s| &s.file_path))
                .chain([&asset.file_path])
            {
                if !db.path_used_elsewhere(path, &sauce_id)? {
                    if let Err(e) = fs::remove_file(path) {
                        if e.kind() != std::io::ErrorKind::NotFound {
                            return Err(e.into());
                        }
                    }
                }
            }
        }
        db.delete_asset(&sauce_id)?;
        Ok(())
    }

    pub fn create_playlist(&self, name: String) -> Result<FfiPlaylist, FfiError> {
        if name.trim().is_empty() {
            return Err(invalid("Playlist name is empty"));
        }
        Ok(self.database()?.create_playlist(name.trim())?.into())
    }
    pub fn list_playlists(&self) -> Result<Vec<FfiPlaylist>, FfiError> {
        Ok(self
            .database()?
            .list_playlists()?
            .into_iter()
            .map(Into::into)
            .collect())
    }
    pub fn add_asset_to_playlist(
        &self,
        playlist_id: String,
        sauce_id: String,
    ) -> Result<(), FfiError> {
        Ok(self
            .database()?
            .set_playlist_member(&playlist_id, &sauce_id, true)?)
    }
    pub fn remove_asset_from_playlist(
        &self,
        playlist_id: String,
        sauce_id: String,
    ) -> Result<(), FfiError> {
        Ok(self
            .database()?
            .set_playlist_member(&playlist_id, &sauce_id, false)?)
    }
    pub fn list_playlist_assets(
        &self,
        playlist_id: String,
    ) -> Result<Vec<FfiSauceAsset>, FfiError> {
        Ok(self
            .database()?
            .list_playlist_assets(&playlist_id)?
            .into_iter()
            .map(Into::into)
            .collect())
    }
    pub fn delete_playlist(&self, playlist_id: String) -> Result<(), FfiError> {
        self.database()?.delete_playlist(&playlist_id)?;
        Ok(())
    }
}
