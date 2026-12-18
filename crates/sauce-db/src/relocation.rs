use crate::{Result, SauceDb};
use std::{
    collections::HashMap,
    fs,
    path::{Component, Path, PathBuf},
};

struct Roots<'a> {
    documents: &'a Path,
    support: &'a Path,
    sync: &'a Path,
}

impl Roots<'_> {
    fn locate(&self, old: &Path) -> Option<PathBuf> {
        // Walk components so both native paths and slash-separated iOS paths work.
        for marker in old.ancestors().skip(1) {
            let root = if marker.ends_with("Documents") {
                self.documents
            } else if marker.ends_with("Library/Application Support") {
                self.support
            } else {
                continue;
            };
            let suffix = old.strip_prefix(marker).ok()?;
            if suffix
                .components()
                .all(|c| matches!(c, Component::Normal(_)))
            {
                let path = root.join(suffix);
                if path.is_file() {
                    return Some(path);
                }
            }
        }
        let path = self.sync.join(old.file_name()?);
        path.is_file().then_some(path)
    }
}

// Build at most once, only when ordinary rebasing fails. Match exactly
// <id>.<extension> so stems and staged files cannot replace the master.
fn masters(dir: &Path) -> HashMap<String, Option<PathBuf>> {
    let mut files = HashMap::new();
    let Ok(entries) = fs::read_dir(dir) else {
        return files;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
            continue;
        };
        if stem.contains('.')
            || !matches!(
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
            || !path.is_file()
        {
            continue;
        }
        // Leave ambiguous matches alone.
        files
            .entry(stem.to_owned())
            .and_modify(|p| *p = None)
            .or_insert(Some(path));
    }
    files
}

fn resolved(path: PathBuf) -> Option<String> {
    // Match the canonical paths used by local indexing and sync installation.
    path.canonicalize().ok()?.to_str().map(str::to_owned)
}

pub fn library_root(sync: &Path) -> &Path {
    if sync.ends_with("Synced") {
        sync.parent().unwrap_or(sync)
    } else {
        sync
    }
}

fn shared_file(documents: &Path, drop_id: &str, old: &Path) -> Option<PathBuf> {
    let id = uuid::Uuid::parse_str(drop_id).ok()?;
    let path = documents
        .join("Shared")
        .join(id.to_string())
        .join(old.file_name()?);
    path.is_file().then_some(path)
}

impl SauceDb {
    /// Repair moved sandbox files before indexing or playback. Path changes
    /// are local bookkeeping and must never create a new sync revision.
    pub fn relocate_asset_paths(&mut self, sync: &Path, support: &Path) -> Result<()> {
        let documents = library_root(sync);
        let roots = Roots {
            documents,
            support,
            sync,
        };
        let mut index = None;
        let mut repairs = Vec::new();
        let tx = self.conn.transaction()?;
        {
            let mut query =
                tx.prepare("SELECT sauce_id, file_path, lrc_path, source_drop_id FROM assets")?;
            let mut rows = query.query([])?;
            while let Some(row) = rows.next()? {
                let id: String = row.get(0)?;
                let mut audio: String = row.get(1)?;
                let mut lyrics: Option<String> = row.get(2)?;
                let drop_id: Option<String> = row.get(3)?;
                let mut changed = false;
                let old = Path::new(&audio);
                // iOS may deny the stat of a previous container altogether.
                if !old.exists() {
                    let found = match &drop_id {
                        Some(drop) => shared_file(documents, drop, old),
                        None => roots.locate(old).or_else(|| {
                            index.get_or_insert_with(|| masters(sync)).get(&id)?.clone()
                        }),
                    };
                    if let Some(path) = found.and_then(resolved) {
                        audio = path;
                        changed = true;
                    }
                }
                if let Some(old) = lyrics.as_deref().map(Path::new) {
                    if !old.exists() {
                        let found = match &drop_id {
                            Some(drop) => shared_file(documents, drop, old),
                            None => roots.locate(old).or_else(|| {
                                let side = Path::new(&audio).with_extension("lrc");
                                side.is_file().then_some(side)
                            }),
                        };
                        if let Some(path) = found.and_then(resolved) {
                            lyrics = Some(path);
                            changed = true;
                        }
                    }
                }
                if changed {
                    repairs.push((audio, lyrics, id));
                }
            }
        }
        if !repairs.is_empty() {
            let mut update =
                tx.prepare("UPDATE assets SET file_path=?1, lrc_path=?2 WHERE sauce_id=?3")?;
            for repair in repairs {
                update.execute(repair)?;
            }
        }
        {
            let mut query = tx.prepare(
                "SELECT s.sauce_id,s.name,s.file_path,a.source_drop_id
                FROM stems s JOIN assets a USING(sauce_id) WHERE source_drop_id IS NOT NULL",
            )?;
            let mut rows = query.query([])?;
            let mut moved = Vec::new();
            while let Some(row) = rows.next()? {
                let old = PathBuf::from(row.get::<_, String>(2)?);
                if !old.exists() {
                    if let Some(path) =
                        shared_file(documents, &row.get::<_, String>(3)?, &old).and_then(resolved)
                    {
                        moved.push((path, row.get::<_, String>(0)?, row.get::<_, String>(1)?));
                    }
                }
            }
            for repair in moved {
                tx.execute(
                    "UPDATE stems SET file_path=?1 WHERE sauce_id=?2 AND name=?3",
                    repair,
                )?;
            }
        }
        Ok(tx.commit()?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::SauceAsset;

    #[test]
    fn repairs_independent_paths_and_ignores_decoys() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let docs = temp.path().canonicalize()?.join("Documents");
        let support = temp
            .path()
            .canonicalize()?
            .join("Library/Application Support");
        fs::create_dir_all(&docs)?;
        fs::create_dir_all(&support)?;
        let mut db = SauceDb::in_memory()?;
        let mut moved = SauceAsset::new("/old/legacy.wav", "");
        moved.lrc_path = Some("/old/legacy.lrc".into());
        let id = &moved.sauce_id;
        for ext in ["lrc", "bak", "part", "vocals.wav", "flac"] {
            fs::write(docs.join(format!("{id}.{ext}")), [])?;
        }
        db.upsert_asset(&moved)?;
        let mut local = SauceAsset::new("/old/Library/Application Support/local.wav", "");
        local.lrc_path = Some("/old/Documents/other.lrc".into());
        fs::write(support.join("local.wav"), [])?;
        fs::write(docs.join("other.lrc"), [])?;
        db.upsert_asset(&local)?;
        let mut side = SauceAsset::new(docs.join("valid.wav").to_str().unwrap(), "");
        side.lrc_path = Some("/old/renamed.lrc".into());
        fs::write(&side.file_path, [])?;
        fs::write(docs.join("valid.lrc"), [])?;
        db.upsert_asset(&side)?;
        let lost = SauceAsset::new("/old/not-found.wav", "");
        let lost = db.upsert_asset(&lost)?;
        fs::write(docs.join(format!("{}.bak", lost.sauce_id)), [])?;
        // Also cover a configuration where sync_dir is Documents itself.
        for _ in 0..2 {
            db.relocate_asset_paths(&docs, &support)?;
            for (asset, audio, lrc) in [
                (
                    &moved,
                    docs.join(format!("{id}.flac")),
                    docs.join(format!("{id}.lrc")),
                ),
                (&local, support.join("local.wav"), docs.join("other.lrc")),
                (&side, docs.join("valid.wav"), docs.join("valid.lrc")),
            ] {
                let row = db.get_asset(&asset.sauce_id)?.unwrap();
                assert_eq!(Path::new(&row.file_path), audio);
                assert_eq!(row.lrc_path.as_deref(), lrc.to_str());
                assert_eq!(row.version, 1);
            }
            assert_eq!(db.get_asset(&lost.sauce_id)?.unwrap(), lost);
        }
        Ok(())
    }
}
