//! Stage an entire asset before touching any published path. Only UUID-derived
//! filenames in our own directory are managed by this receiver.
use crate::{
    auth::Session,
    lock,
    manifest::{extension, Plan},
    node::Inner,
    Result, SyncError,
};
use sauce_db::{AssetSource, CollabReplica, SauceAsset, Stem};
use std::{
    collections::HashSet,
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};
use uuid::Uuid;

pub struct Part {
    pub dest: PathBuf,
    pub size: u64,
    pub hash: String,
    stage: PathBuf,
    created: bool,
    backup: Option<PathBuf>,
    installed: bool,
}

impl Part {
    fn new(dir: &Path, base: &str, ext: &str, size: u64, hash: &str) -> Self {
        Self {
            dest: dir.join(format!("{base}.{ext}")),
            stage: dir.join(format!("{base}.part")),
            size,
            hash: hash.into(),
            created: false,
            backup: None,
            installed: false,
        }
    }
    pub fn create(&mut self) -> Result<tokio::fs::File> {
        // Exclusive creation rejects stale parts and prevents following symlinks.
        let file = fs::File::create_new(&self.stage)?;
        self.created = true;
        Ok(tokio::fs::File::from_std(file))
    }
    fn install(&mut self) -> Result<()> {
        self.install_with(|src, dst| fs::hard_link(src, dst))
    }

    fn install_with(
        &mut self,
        link: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
    ) -> Result<()> {
        match fs::symlink_metadata(&self.dest) {
            Ok(meta) if meta.is_file() => {
                let backup = self.dest.with_extension(format!("{}.bak", Uuid::new_v4()));
                // Providers can report unsupported links as EPERM, EINVAL or a
                // provider-specific error. The same-directory rename is the probe.
                if let Err(e) = link(&self.dest, &backup) {
                    if e.kind() == ErrorKind::AlreadyExists || backup.try_exists()? {
                        return Err(e.into());
                    }
                    fs::rename(&self.dest, &backup)?;
                    // Even a failed stage rename must now put the old name back.
                    self.installed = true;
                }
                self.backup = Some(backup);
            }
            Ok(_) => return Err(SyncError::Invalid("destination is not a regular file")),
            Err(e) if e.kind() == ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
        if let Err(err) = fs::rename(&self.stage, &self.dest) {
            if self.installed {
                self.rollback();
            }
            return Err(err.into());
        }
        self.created = false;
        self.installed = true;
        Ok(())
    }
    fn rollback(&mut self) {
        if let Some(path) = self.backup.as_ref() {
            if let Err(e) = fs::rename(path, &self.dest) {
                tracing::error!(error=%e, backup=?path, "sync rollback failed");
                return; // Leave the backup available for recovery.
            }
            self.backup = None;
        } else {
            remove(&self.dest);
        }
        self.installed = false;
    }
    fn commit(&mut self) {
        self.installed = false;
        if let Some(path) = self.backup.take() {
            remove(&path);
        }
    }
}

fn remove(path: &Path) {
    if let Err(e) = fs::remove_file(path) {
        if e.kind() != ErrorKind::NotFound {
            tracing::warn!(error=%e,"sync cleanup failed");
        }
    }
}

impl Drop for Part {
    fn drop(&mut self) {
        if self.created {
            remove(&self.stage);
        }
        if self.installed {
            self.rollback();
        } else if let Some(path) = self.backup.take() {
            remove(&path);
        }
    }
}

fn path_str(path: &Path) -> Result<String> {
    path.to_str()
        .map(str::to_owned)
        .ok_or(SyncError::Invalid("non-UTF8 sync directory"))
}

fn managed(dir: &Path, id: &str, path: &Path) -> bool {
    path.parent() == Some(dir)
        && path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|s| s.starts_with(&format!("{id}.")))
}

pub struct Install {
    pub parts: Vec<Part>,
    plan: Plan,
    asset: SauceAsset,
    stems: Vec<Stem>,
}
impl Install {
    pub fn new(dir: &Path, plan: Plan, include_stems: bool) -> Result<Self> {
        let item = &plan.item;
        let id = &plan.local_id;
        let mut parts = vec![Part::new(
            dir,
            id,
            &extension(&item.audio_filename)?,
            item.audio_size_bytes,
            &item.blake3_hash,
        )];
        let lrc_path = if let (Some(hash), Some(size)) = (&item.lrc_blake3, item.lrc_size_bytes) {
            let mut part = Part::new(dir, id, "lrc", size, hash);
            part.stage = dir.join(format!("{id}.lrc.part"));
            let path = path_str(&part.dest)?;
            parts.push(part);
            Some(path)
        } else {
            None
        };
        let mut stems = Vec::new();
        if include_stems {
            for stem in &item.stems {
                let part = Part::new(
                    dir,
                    &format!("{id}.{}", stem.name),
                    &extension(&stem.filename)?,
                    stem.size_bytes,
                    &stem.blake3_hash,
                );
                stems.push(Stem {
                    name: stem.name.clone(),
                    file_path: path_str(&part.dest)?,
                    blake3_hash: stem.blake3_hash.clone(),
                });
                parts.push(part);
            }
        }
        let asset = SauceAsset {
            sauce_id: id.clone(),
            version: item.version,
            blake3_hash: item.blake3_hash.clone(),
            kind: item.kind,
            source: AssetSource::Synced,
            file_path: path_str(&parts[0].dest)?,
            lrc_path,
            title: item.title.clone(),
            artist: item.artist.clone(),
            album: item.album.clone(),
            bpm: item.bpm,
            musical_key: item.musical_key.clone(),
            duration_secs: item.duration_secs,
            codec: item.codec.clone(),
            lyrics_mode: item.lyrics_mode,
            has_cover: item.has_cover,
            lrc_blake3: item.lrc_blake3.clone(),
            loop_start_ms: item.loop_start_ms,
            loop_end_ms: item.loop_end_ms,
            file_mtime: 0,
            updated_at: 0,
        };
        Ok(Self {
            parts,
            asset,
            stems,
            plan,
        })
    }

    fn swap(&mut self) -> Result<()> {
        // No awaits during publication. Install the audio last, then commit SQLite.
        for part in self.parts.iter_mut().rev() {
            part.install()?;
        }
        self.asset.file_mtime = fs::metadata(&self.asset.file_path)?
            .modified()?
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64;
        Ok(())
    }

    fn commit(&mut self, dir: &Path) {
        let id = &self.asset.sauce_id;
        for part in &mut self.parts {
            part.commit();
        }
        if let Some(old) = self
            .plan
            .existing
            .as_ref()
            .filter(|a| a.source == AssetSource::Synced)
        {
            let obsolete = std::iter::once(&old.file_path)
                .chain(old.lrc_path.iter())
                .chain(self.plan.old_stems.iter().map(|s| &s.file_path));
            for path in obsolete {
                let path = Path::new(path);
                if managed(dir, id, path) && !self.parts.iter().any(|p| p.dest == path) {
                    remove(path);
                }
            }
        }
    }

    pub fn publish(mut self, node: &Inner, session: &Session) -> Result<String> {
        session.check(node)?;
        let mut db = lock(&node.db)?;
        node.check()?;
        if db.get_asset(&self.asset.sauce_id)? != self.plan.existing {
            return Err(sauce_db::DbError::Conflict.into());
        }
        self.swap()?;
        db.import_synced_asset(&self.asset, &self.stems, self.plan.existing.as_ref())?;
        self.commit(&node.dir);
        Ok(self.asset.file_path)
    }

    /// Keep every backup alive until the entire drop has committed. A failed
    /// swap or SQLite transaction rolls back through Part::drop.
    pub fn publish_drop(
        node: &Inner,
        dir: &Path,
        drop_id: &str,
        version: u32,
        keep: &HashSet<String>,
        mut batch: Vec<Self>,
    ) -> Result<u32> {
        let mut db = lock(&node.db)?;
        node.check()?;
        for install in &mut batch {
            install.swap()?;
        }
        let changes: Vec<_> = batch
            .iter()
            .map(|i| CollabReplica {
                remote_id: &i.plan.item.sauce_id,
                asset: &i.asset,
                stems: &i.stems,
                expected: i.plan.existing.as_ref(),
            })
            .collect();
        let removed = db.apply_collab_manifest(drop_id, version, keep, &changes)?;
        for install in &mut batch {
            install.commit(dir);
            node.emit(crate::SyncEvent::AssetSynced {
                sauce_id: install.asset.sauce_id.clone(),
                version: install.asset.version,
                local_path: install.asset.file_path.clone(),
            });
        }
        for (id, paths) in &removed {
            for path in paths {
                if managed(dir, id, Path::new(path))
                    && matches!(db.path_used_elsewhere(path, id), Ok(false))
                {
                    remove(Path::new(path));
                }
            }
        }
        Ok(removed.len() as u32)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rename_fallback_commits_or_restores_the_original() {
        let dir = tempfile::tempdir().unwrap();
        let audio = dir.path().join("song.wav");
        fs::write(&audio, b"old").unwrap();
        for (stage, commit) in [(false, false), (true, false), (true, true)] {
            let mut part = Part::new(dir.path(), "song", "wav", 3, "");
            if stage {
                fs::write(&part.stage, b"new").unwrap();
                part.created = true;
            }
            let result = part.install_with(|_, _| Err(ErrorKind::Unsupported.into()));
            assert_eq!(result.is_ok(), stage);
            assert_eq!(
                fs::read(&audio).unwrap(),
                if stage { b"new" } else { b"old" }
            );
            if commit {
                part.commit();
            }
            drop(part);
            assert_eq!(
                fs::read(&audio).unwrap(),
                if commit { b"new" } else { b"old" }
            );
            assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        }
    }
}
