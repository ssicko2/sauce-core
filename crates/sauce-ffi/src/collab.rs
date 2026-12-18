use crate::{FfiError, FfiSauceAsset, SauceCore};
use sauce_db::{CollabDrop, DropDirection};

/// Build 7 exposes its playable track record as FfiSauceAsset.
pub type FfiTrack = FfiSauceAsset;

#[derive(uniffi::Record)]
pub struct FfiCollabDrop {
    pub drop_id: String,
    pub direction: String,
    pub title: String,
    pub extra_key: String,
    pub owner_handle: String,
    pub sender_node_id: String,
    pub scoped_ticket: String,
    pub version: u32,
    pub is_active: bool,
    pub track_count: u32,
    pub updated_at: i64,
}

impl From<CollabDrop> for FfiCollabDrop {
    fn from(d: CollabDrop) -> Self {
        Self {
            drop_id: d.drop_id,
            direction: match d.direction {
                DropDirection::Outgoing => "outgoing",
                DropDirection::Incoming => "incoming",
            }
            .into(),
            title: d.title,
            extra_key: d.extra_key,
            owner_handle: d.owner_handle,
            sender_node_id: d.sender_node_id,
            scoped_ticket: d.scoped_ticket,
            version: d.version,
            is_active: d.is_active,
            track_count: d.track_count,
            updated_at: d.updated_at,
        }
    }
}

#[derive(uniffi::Record)]
pub struct FfiCollabTrackManifestEntry {
    pub track_id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub format: String,
    pub duration_secs: f64,
    pub size_bytes: u64,
    pub content_hash: String,
}

#[derive(Debug, uniffi::Record)]
pub struct FfiCollabSyncResult {
    pub drop_id: String,
    pub tracks_synced: u32,
    pub tracks_removed: u32,
    pub bytes_transferred: u64,
    pub version: u32,
}

#[uniffi::export]
impl SauceCore {
    pub fn create_collab_drop(
        &self,
        drop_id: String,
        title: String,
        owner_handle: String,
        extra_key: String,
        track_ids: Vec<String>,
    ) -> Result<FfiCollabDrop, FfiError> {
        Ok(self
            .sync
            .node()?
            .create_collab_drop(drop_id, title, owner_handle, extra_key, &track_ids)?
            .into())
    }

    pub fn update_collab_drop_tracks(
        &self,
        drop_id: String,
        track_ids: Vec<String>,
    ) -> Result<FfiCollabDrop, FfiError> {
        let mut db = self.database()?;
        db.update_collab_drop_tracks(&drop_id, &track_ids)?;
        Ok(db
            .collab_drop(&drop_id)?
            .ok_or(sauce_db::DbError::InvalidDrop)?
            .into())
    }

    pub fn get_collab_drop_manifest(
        &self,
        drop_id: String,
    ) -> Result<Vec<FfiCollabTrackManifestEntry>, FfiError> {
        let members = self.database()?.drop_members(&drop_id)?;
        members
            .into_iter()
            .map(|(track_id, a)| {
                let path = std::path::Path::new(&a.file_path);
                Ok(FfiCollabTrackManifestEntry {
                    track_id,
                    title: a.title,
                    artist: a.artist,
                    album: a.album,
                    format: path
                        .extension()
                        .and_then(|v| v.to_str())
                        .unwrap_or(&a.codec)
                        .to_ascii_lowercase(),
                    duration_secs: a.duration_secs,
                    size_bytes: path.metadata()?.len(),
                    content_hash: a.blake3_hash,
                })
            })
            .collect()
    }

    pub fn authorize_collab_peer(
        &self,
        drop_id: String,
        peer_node_id: String,
        peer_handle: Option<String>,
    ) -> Result<(), FfiError> {
        Ok(sauce_sync::set_collab_peer(
            &*self.database()?,
            &drop_id,
            &peer_node_id,
            peer_handle.as_deref(),
            true,
        )?)
    }

    pub fn revoke_collab_peer(
        &self,
        drop_id: String,
        peer_node_id: String,
    ) -> Result<(), FfiError> {
        Ok(sauce_sync::set_collab_peer(
            &*self.database()?,
            &drop_id,
            &peer_node_id,
            None,
            false,
        )?)
    }

    pub fn deactivate_collab_drop(&self, drop_id: String) -> Result<(), FfiError> {
        Ok(self.database()?.deactivate_collab_drop(&drop_id)?)
    }

    pub fn accept_collab_drop(
        &self,
        drop_id: String,
        title: String,
        owner_handle: String,
        scoped_ticket: String,
    ) -> Result<FfiCollabDrop, FfiError> {
        Ok(self
            .sync
            .node()?
            .accept_collab_drop(&drop_id, title, owner_handle, &scoped_ticket)?
            .into())
    }

    pub fn sync_collab_drop(&self, drop_id: String) -> Result<FfiCollabSyncResult, FfiError> {
        let node = self.sync.node()?;
        let r = self
            .sync
            .call(async move { node.sync_collab_drop(&drop_id).await })?;
        Ok(FfiCollabSyncResult {
            drop_id: r.drop_id,
            tracks_synced: r.tracks_synced,
            tracks_removed: r.tracks_removed,
            bytes_transferred: r.bytes_transferred,
            version: r.version,
        })
    }

    pub fn list_collab_drops(&self) -> Result<Vec<FfiCollabDrop>, FfiError> {
        Ok(self
            .database()?
            .list_collab_drops()?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn list_drop_tracks(&self, drop_id: String) -> Result<Vec<FfiTrack>, FfiError> {
        Ok(self
            .database()?
            .list_drop_tracks(&drop_id)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn refresh_collab_drop_ticket(&self, drop_id: String) -> Result<FfiCollabDrop, FfiError> {
        Ok(self
            .sync
            .node()?
            .refresh_collab_drop_ticket(&drop_id)?
            .into())
    }
}
