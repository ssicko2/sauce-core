use crate::{lock, node::Inner, Result, SyncError};
use sauce_db::{hash_file_blake3, AssetKind, LyricsMode, SauceAsset, Stem};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StemManifestItem {
    pub name: String,
    pub filename: String,
    pub size_bytes: u64,
    pub blake3_hash: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SyncManifestItem {
    pub sauce_id: String,
    pub version: i64,
    pub blake3_hash: String,
    pub kind: AssetKind,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub bpm: Option<f64>,
    pub musical_key: Option<String>,
    pub audio_filename: String,
    pub audio_size_bytes: u64,
    pub lrc_blake3: Option<String>,
    pub lrc_size_bytes: Option<u64>,
    pub stems: Vec<StemManifestItem>,
    pub duration_secs: f64,
    pub codec: String,
    pub lyrics_mode: LyricsMode,
    #[serde(default)]
    pub has_cover: bool,
    pub loop_start_ms: Option<i64>,
    pub loop_end_ms: Option<i64>,
}

/// Local paths never go on the wire. Requests can select only an offered (id, version).
pub(crate) struct Offer {
    pub item: SyncManifestItem,
    pub paths: Vec<PathBuf>,
}

pub(crate) struct Plan {
    pub item: SyncManifestItem,
    pub local_id: String,
    pub existing: Option<SauceAsset>,
    pub old_stems: Vec<Stem>,
}

pub(crate) fn extension(filename: &str) -> Result<String> {
    let ext = Path::new(filename)
        .extension()
        .and_then(|v| v.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    if filename.contains(['/', '\\', ':', '\0'])
        || !matches!(
            ext.as_str(),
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
    {
        return Err(SyncError::Invalid("audio filename"));
    }
    Ok(ext)
}

fn file_info(path: &Path) -> Result<(String, u64)> {
    let meta = fs::metadata(path)?;
    if !meta.is_file() {
        return Err(SyncError::Invalid("source is not a file"));
    }
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or(SyncError::Invalid("filename"))?;
    Ok((name.into(), meta.len()))
}

impl SyncManifestItem {
    pub(crate) fn total(&self, include_stems: bool) -> Result<u64> {
        let mut size = self
            .audio_size_bytes
            .checked_add(self.lrc_size_bytes.unwrap_or_default());
        if include_stems {
            for s in &self.stems {
                size = size.and_then(|n| n.checked_add(s.size_bytes));
            }
        }
        size.ok_or(SyncError::Invalid("asset size overflow"))
    }

    fn validate(&self) -> Result<()> {
        let hash = |h: &str| blake3::Hash::from_hex(h).is_ok_and(|v| v.to_string() == h);
        if !Uuid::parse_str(&self.sauce_id).is_ok_and(|id| id.to_string() == self.sauce_id)
            || self.version < 1
            || !hash(&self.blake3_hash)
            || self.stems.len() > 4
            || self.lrc_blake3.is_some() != self.lrc_size_bytes.is_some()
            || self.lrc_blake3.as_ref().is_some_and(|s| !hash(s))
            || self.duration_secs < 0.
            || self.bpm.is_some_and(|v| v <= 0.)
        {
            return Err(SyncError::Invalid("manifest item"));
        }
        extension(&self.audio_filename)?;
        let mut names = HashSet::new();
        for stem in &self.stems {
            if !matches!(stem.name.as_str(), "vocals" | "drums" | "bass" | "other")
                || !names.insert(&stem.name)
                || !hash(&stem.blake3_hash)
            {
                return Err(SyncError::Invalid("stem"));
            }
            extension(&stem.filename)?;
        }
        self.total(true)?;
        Ok(())
    }
}

fn offer(a: SauceAsset, stems: Vec<Stem>) -> Result<Offer> {
    let audio = PathBuf::from(&a.file_path);
    let (audio_filename, audio_size_bytes) = file_info(&audio)?;
    let mut paths = vec![audio];
    let (lrc_blake3, lrc_size_bytes) = if let Some(path) = a.lrc_path {
        let (_, size) = file_info(Path::new(&path))?;
        let hash = hash_file_blake3(&path)?;
        paths.push(path.into());
        (Some(hash), Some(size))
    } else {
        (None, None)
    };
    let mut parts = Vec::new();
    for stem in stems {
        let (filename, size_bytes) = file_info(Path::new(&stem.file_path))?;
        paths.push(stem.file_path.into());
        parts.push(StemManifestItem {
            name: stem.name,
            filename,
            size_bytes,
            blake3_hash: stem.blake3_hash,
        });
    }
    let item = SyncManifestItem {
        sauce_id: a.sauce_id,
        version: a.version,
        blake3_hash: a.blake3_hash,
        kind: a.kind,
        title: a.title,
        artist: a.artist,
        album: a.album,
        bpm: a.bpm,
        musical_key: a.musical_key,
        audio_filename,
        audio_size_bytes,
        lrc_blake3,
        lrc_size_bytes,
        stems: parts,
        duration_secs: a.duration_secs,
        codec: a.codec,
        lyrics_mode: a.lyrics_mode,
        has_cover: a.has_cover,
        loop_start_ms: a.loop_start_ms,
        loop_end_ms: a.loop_end_ms,
    };
    item.validate()?;
    Ok(Offer { item, paths })
}

pub(crate) enum Selection {
    Personal(Option<String>),
    Drop(String),
}

pub(crate) async fn build(node: &Inner, selection: Selection) -> Result<Vec<Offer>> {
    let db = node.db.clone();
    tokio::task::spawn_blocking(move || {
        let rows = {
            let db = lock(&db)?;
            let assets = match selection {
                Selection::Personal(only) => db.personal_assets(only.as_deref())?,
                Selection::Drop(id) => db.list_drop_tracks(&id)?,
            };
            assets
                .into_iter()
                .map(|a| {
                    let stems = db.list_stems(&a.sauce_id)?;
                    Ok((a, stems))
                })
                .collect::<Result<Vec<_>>>()?
        };
        rows.into_iter()
            .map(|(asset, stems)| offer(asset, stems))
            .collect()
    })
    .await
    .map_err(|e| SyncError::Worker(e.to_string()))?
}

fn needed(
    item: &SyncManifestItem,
    local: &SauceAsset,
    stems: &[Stem],
    include_stems: bool,
) -> bool {
    if item.version != local.version {
        return item.version > local.version;
    }
    if item.blake3_hash != local.blake3_hash
        || !fs::metadata(&local.file_path)
            .is_ok_and(|m| m.is_file() && m.len() == item.audio_size_bytes)
    {
        return true;
    }
    match (&item.lrc_blake3, &local.lrc_path) {
        (None, None) => (),
        (Some(hash), Some(path)) if hash_file_blake3(path).is_ok_and(|s| s == *hash) => (),
        _ => return true,
    }
    include_stems
        && (stems.len() != item.stems.len()
            || item.stems.iter().any(|remote| {
                !stems.iter().any(|s| {
                    s.name == remote.name
                        && s.blake3_hash == remote.blake3_hash
                        && Path::new(&s.file_path).is_file()
                })
            }))
}

pub(crate) async fn compare(
    node: &Inner,
    items: Vec<SyncManifestItem>,
    drop_id: Option<String>,
) -> Result<Vec<Plan>> {
    let include_stems = drop_id.is_some() || node.include_stems;
    let limit = node.max_asset_bytes;
    let db = node.db.clone();
    tokio::task::spawn_blocking(move || {
        let members: HashMap<_, _> = match &drop_id {
            Some(id) => lock(&db)?
                .drop_members(id)?
                .into_iter()
                .map(|(remote, a)| (remote, a.sauce_id))
                .collect(),
            None => HashMap::new(),
        };
        let mut ids = HashSet::new();
        let mut plans = Vec::new();
        for item in items {
            item.validate()?;
            if !ids.insert(item.sauce_id.clone()) || item.total(include_stems)? > limit {
                return Err(SyncError::Invalid("duplicate or oversized asset"));
            }
            // Never trust a producer-supplied UUID as a local library key.
            let local_id = if drop_id.is_some() {
                members
                    .get(&item.sauce_id)
                    .cloned()
                    .unwrap_or_else(|| Uuid::new_v4().to_string())
            } else {
                item.sauce_id.clone()
            };
            let (existing, old_stems) = {
                let db = lock(&db)?;
                let existing = db.get_asset(&local_id)?;
                if existing.is_some() && db.source_drop_id(&local_id)? != drop_id {
                    return Err(SyncError::Unauthorized);
                }
                (existing, db.list_stems(&local_id)?)
            };
            if existing.as_ref().is_none_or(|a| {
                needed(&item, a, &old_stems, include_stems)
                    || (drop_id.is_some()
                        && (a.version != item.version
                            || hash_file_blake3(&a.file_path).ok().as_ref()
                                != Some(&item.blake3_hash)
                            || old_stems.iter().any(|s| {
                                hash_file_blake3(&s.file_path).ok().as_ref() != Some(&s.blake3_hash)
                            })))
            }) {
                plans.push(Plan {
                    item,
                    local_id,
                    existing,
                    old_stems,
                });
            }
        }
        Ok(plans)
    })
    .await
    .map_err(|e| SyncError::Worker(e.to_string()))?
}
