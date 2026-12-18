//! A capability for a read-only selection. Never attach these connections to
//! the personal session pool, or interpret a collab frame as a library push.
use crate::{
    identity::{random_key, valid_name},
    install::Install,
    lock,
    manifest::{self, Selection},
    network,
    node::{Inner, CONNECT},
    transfer,
    wire::{self, Frame},
    Result, SyncError, SyncEvent, SyncNode, SyncSummary,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use iroh::{endpoint::Connection, EndpointAddr, EndpointId};
use sauce_db::{library_root, CollabDrop, DropDirection, SauceDb};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
};
use subtle::ConstantTimeEq;
use tokio::time::timeout;
use uuid::Uuid;

pub const COLLAB_ALPN: &[u8] = b"/sauce/collab/1";
const PREFIX: &str = "sauce-collab://";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Ticket {
    drop_id: String,
    sender_node_id: String,
    sender_addrs: EndpointAddr,
    share_secret: String,
    title: String,
    owner_handle: String,
}

fn validate_id(id: &str) -> Result<()> {
    if !Uuid::parse_str(id).is_ok_and(|v| v.to_string() == id) {
        return Err(SyncError::Invalid("expected a canonical drop UUID"));
    }
    Ok(())
}

fn matches_secret(stored: &str, supplied: &str) -> bool {
    match (
        blake3::Hash::from_hex(stored),
        blake3::Hash::from_hex(supplied),
    ) {
        (Ok(a), Ok(b)) => a.as_bytes().ct_eq(b.as_bytes()).into(),
        _ => false,
    }
}

impl Ticket {
    fn decode(raw: &str, id: &str) -> Result<Self> {
        validate_id(id)?;
        if raw.len() > 16384 {
            return Err(SyncError::Ticket);
        }
        let bytes = B64
            .decode(raw.trim().strip_prefix(PREFIX).ok_or(SyncError::Ticket)?)
            .map_err(|_| SyncError::Ticket)?;
        let t: Self = serde_json::from_slice(&bytes).map_err(|_| SyncError::Ticket)?;
        if t.drop_id != id
            || t.sender_node_id != t.sender_addrs.id.to_string()
            || blake3::Hash::from_hex(&t.share_secret).is_err()
            || !valid_name(&t.title)
            || !valid_name(&t.owner_handle)
        {
            return Err(SyncError::Ticket);
        }
        Ok(t)
    }

    fn encode(&self) -> Result<String> {
        Ok(format!("{PREFIX}{}", B64.encode(serde_json::to_vec(self)?)))
    }

    fn into_drop(self, direction: DropDirection, extra_key: String) -> Result<CollabDrop> {
        Ok(CollabDrop {
            scoped_ticket: self.encode()?,
            drop_id: self.drop_id,
            direction,
            title: self.title,
            extra_key,
            owner_handle: self.owner_handle,
            sender_node_id: self.sender_node_id,
            share_secret: self.share_secret,
            version: 1,
            is_active: true,
            track_count: 0,
            updated_at: 0,
        })
    }
}

pub struct CollabSyncResult {
    pub drop_id: String,
    pub tracks_synced: u32,
    pub tracks_removed: u32,
    pub bytes_transferred: u64,
    pub version: u32,
}

fn get(db: &SauceDb, id: &str) -> Result<CollabDrop> {
    db.collab_drop(id)?
        .ok_or(SyncError::Invalid("unknown drop"))
}

pub fn set_collab_peer(
    db: &SauceDb,
    id: &str,
    peer: &str,
    handle: Option<&str>,
    authorized: bool,
) -> Result<()> {
    let peer = peer
        .parse::<EndpointId>()
        .map_err(|_| SyncError::Invalid("endpoint ID"))?;
    db.set_collab_peer(id, &peer.to_string(), handle, authorized)?;
    Ok(())
}

impl SyncNode {
    pub fn create_collab_drop(
        &self,
        mut id: String,
        title: String,
        owner_handle: String,
        extra_key: String,
        tracks: &[String],
    ) -> Result<CollabDrop> {
        self.inner.check()?;
        if id.is_empty() {
            id = Uuid::new_v4().to_string();
        }
        validate_id(&id)?;
        if !valid_name(&title) || !valid_name(&owner_handle) {
            return Err(SyncError::Invalid("drop title or owner"));
        }
        // The human-readable Extra Key is a lookup hint, never a credential.
        let ticket = Ticket {
            drop_id: id.clone(),
            sender_node_id: self.endpoint_id(),
            sender_addrs: self.inner.addr(),
            share_secret: blake3::Hash::from_bytes(*random_key()?).to_string(),
            title,
            owner_handle,
        };
        let mut db = lock(&self.inner.db)?;
        db.insert_collab_drop(
            &ticket.into_drop(DropDirection::Outgoing, extra_key)?,
            tracks,
        )?;
        get(&db, &id)
    }

    pub fn refresh_collab_drop_ticket(&self, id: &str) -> Result<CollabDrop> {
        self.inner.check()?;
        let db = lock(&self.inner.db)?;
        let d = get(&db, id)?;
        if d.direction != DropDirection::Outgoing
            || !d.is_active
            || d.sender_node_id != self.endpoint_id()
        {
            return Err(SyncError::Unauthorized);
        }
        let ticket = Ticket {
            drop_id: d.drop_id,
            sender_node_id: d.sender_node_id,
            sender_addrs: self.inner.addr(),
            share_secret: d.share_secret,
            title: d.title,
            owner_handle: d.owner_handle,
        };
        db.update_collab_ticket(id, &ticket.encode()?)?;
        get(&db, id)
    }

    pub fn accept_collab_drop(
        &self,
        id: &str,
        title: String,
        owner_handle: String,
        raw: &str,
    ) -> Result<CollabDrop> {
        let ticket = Ticket::decode(raw, id)?;
        if ticket.sender_addrs.id == self.inner.endpoint.id() {
            return Err(SyncError::Ticket);
        }
        let mut db = lock(&self.inner.db)?;
        if let Some(old) = db.collab_drop(id)? {
            // New hints cannot redirect a previously accepted drop to another
            // node, substitute its capability, or turn an outgoing drop around.
            if old.direction != DropDirection::Incoming
                || old.sender_node_id != ticket.sender_node_id
                || !matches_secret(&old.share_secret, &ticket.share_secret)
            {
                return Err(SyncError::Unauthorized);
            }
            db.update_collab_ticket(id, &ticket.encode()?)?;
        } else {
            let mut drop = ticket.into_drop(DropDirection::Incoming, String::new())?;
            if !title.is_empty() {
                drop.title = title;
            }
            if !owner_handle.is_empty() {
                drop.owner_handle = owner_handle;
            }
            db.insert_collab_drop(&drop, &[])?;
        }
        get(&db, id)
    }

    pub async fn sync_collab_drop(&self, id: &str) -> Result<CollabSyncResult> {
        let node = &self.inner;
        let _guard = node.download.lock().await;
        node.check()?;
        let d = get(&*lock(&node.db)?, id)?;
        if d.direction != DropDirection::Incoming || !d.is_active {
            return Err(SyncError::Unauthorized);
        }
        let t = Ticket::decode(&d.scoped_ticket, id)?;
        if t.sender_node_id != d.sender_node_id || !matches_secret(&d.share_secret, &t.share_secret)
        {
            return Err(SyncError::Unauthorized);
        }
        // iroh authenticates the endpoint ID in sender_addrs, including over a relay.
        let conn = timeout(CONNECT, node.endpoint.connect(t.sender_addrs, COLLAB_ALPN))
            .await
            .map_err(|_| SyncError::Timeout)?
            .map_err(network)?;
        let (mut tx, mut rx) = conn.open_bi().await.map_err(network)?;
        wire::send(
            &mut tx,
            &Frame::DropAuth {
                drop_id: t.drop_id,
                share_secret: t.share_secret,
            },
        )
        .await?;
        let (version, items) = match wire::recv(&mut rx).await? {
            Frame::DropManifest { version, items } if version >= d.version => (version, items),
            Frame::Rejected { disabled: true } => return Err(SyncError::Disabled),
            _ => return Err(SyncError::Unauthorized),
        };
        node.check()?;
        let keep: HashSet<_> = items.iter().map(|i| i.sauce_id.clone()).collect();
        let plans = manifest::compare(node, items, Some(id.into())).await?;
        let dir = shared_directory(&node.dir, id)?;
        node.emit(SyncEvent::ManifestCompared {
            to_download: plans.len(),
        });
        let mut summary = SyncSummary::default();
        let mut batch = Vec::new();
        for plan in plans {
            node.check()?;
            batch.push(
                transfer::download(node, &mut tx, &mut rx, &dir, plan, true, &mut summary).await?,
            );
        }
        transfer::finish(&mut tx, &mut rx).await?;
        tx.finish().map_err(network)?;
        let removed = Install::publish_drop(node, &dir, id, version, &keep, batch)?;
        Ok(CollabSyncResult {
            drop_id: id.into(),
            tracks_synced: summary.assets_synced as u32,
            tracks_removed: removed,
            bytes_transferred: summary.bytes_transferred,
            version,
        })
    }
}

fn shared_directory(sync: &Path, id: &str) -> Result<PathBuf> {
    validate_id(id)?;
    let mut path = library_root(sync).to_path_buf();
    for component in ["Shared", id] {
        path.push(component);
        match fs::create_dir(&path) {
            Ok(()) => (),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
            Err(e) => return Err(e.into()),
        }
        if !fs::symlink_metadata(&path)?.is_dir() || path.canonicalize()? != path {
            return Err(SyncError::Invalid("unsafe shared directory"));
        }
    }
    Ok(path)
}

fn authenticate(node: &Inner, peer: &str, id: &str, secret: &str) -> Result<u32> {
    node.check()?;
    let db = lock(&node.db)?;
    let d = db
        .collab_drop(id)?
        .filter(|d| {
            d.direction == DropDirection::Outgoing
                && d.is_active
                && d.sender_node_id == node.endpoint.id().to_string()
                && matches_secret(&d.share_secret, secret)
        })
        .ok_or(SyncError::Unauthorized)?;
    db.record_collab_peer(id, peer)?;
    if !db.collab_access(id, d.version, peer, None)? {
        return Err(SyncError::Unauthorized);
    }
    Ok(d.version)
}

pub(crate) async fn serve(node: &Inner, conn: Connection) -> Result<()> {
    let peer = conn.remote_id().to_string();
    let (mut tx, mut rx) = timeout(CONNECT, conn.accept_bi())
        .await
        .map_err(|_| SyncError::Timeout)?
        .map_err(network)?;
    let Frame::DropAuth {
        drop_id,
        share_secret,
    } = wire::read_frame(&mut rx, 1024).await?
    else {
        return Err(SyncError::Unauthorized);
    };
    let version = match authenticate(node, &peer, &drop_id, &share_secret) {
        Ok(v) => v,
        Err(e) => {
            wire::send(
                &mut tx,
                &Frame::Rejected {
                    disabled: matches!(e, SyncError::Disabled),
                },
            )
            .await?;
            tx.finish().map_err(network)?;
            let _ = timeout(CONNECT, tx.stopped()).await;
            return Err(e);
        }
    };
    let offers = manifest::build(node, Selection::Drop(drop_id.clone())).await?;
    transfer::serve_offers(node, &mut tx, &mut rx, offers, Some(version), |track| {
        node.check()?;
        if !lock(&node.db)?.collab_access(&drop_id, version, &peer, track)? {
            return Err(SyncError::Unauthorized);
        }
        Ok(())
    })
    .await?;
    tx.finish().map_err(network)?;
    let _ = timeout(CONNECT, tx.stopped()).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Network, Role, SyncConfig};
    use sauce_db::{hash_file_blake3, SauceAsset};
    use std::sync::{Arc, Mutex};

    #[tokio::test]
    async fn scoped_stream_rejects_unoffered_pull_push_and_revocation_after_manifest() {
        let dir = tempfile::tempdir().unwrap();
        let db = Arc::new(Mutex::new(SauceDb::in_memory().unwrap()));
        let save = |name: &str| {
            let path = dir.path().join(name);
            fs::write(&path, name).unwrap();
            let asset = SauceAsset::new(path.to_str().unwrap(), hash_file_blake3(&path).unwrap());
            db.lock().unwrap().upsert_asset(&asset).unwrap()
        };
        let private = save("secret.wav");
        let shared = save("mix.wav");
        let mut config = SyncConfig::new("Owner", Role::Bidirectional, dir.path());
        config.network = Network::Loopback;
        let sender = SyncNode::start(config.clone(), db.clone()).await.unwrap();
        let peer = SyncNode::start(config, Arc::new(Mutex::new(SauceDb::in_memory().unwrap())))
            .await
            .unwrap();
        let d = sender
            .create_collab_drop(
                String::new(),
                "Mix".into(),
                "producer".into(),
                "key".into(),
                std::slice::from_ref(&shared.sauce_id),
            )
            .unwrap();
        let pull = |a: &SauceAsset| Frame::Pull {
            sauce_id: a.sauce_id.clone(),
            version: a.version,
            include_stems: true,
        };
        for request in [
            pull(&private),
            Frame::List,
            Frame::Manifest { items: vec![] },
            pull(&shared),
        ] {
            let conn = peer
                .inner
                .endpoint
                .connect(sender.inner.addr(), COLLAB_ALPN)
                .await
                .unwrap();
            let (mut tx, mut rx) = conn.open_bi().await.unwrap();
            wire::send(
                &mut tx,
                &Frame::DropAuth {
                    drop_id: d.drop_id.clone(),
                    share_secret: d.share_secret.clone(),
                },
            )
            .await
            .unwrap();
            let Frame::DropManifest { items, .. } = wire::recv(&mut rx).await.unwrap() else {
                panic!("missing manifest")
            };
            assert_eq!(items.len(), 1);
            assert_eq!(items[0].sauce_id, shared.sauce_id);
            if matches!(&request,Frame::Pull{sauce_id,..} if sauce_id==&shared.sauce_id) {
                db.lock()
                    .unwrap()
                    .set_collab_peer(&d.drop_id, &peer.endpoint_id(), None, false)
                    .unwrap();
            }
            wire::send(&mut tx, &request).await.unwrap();
            let mut first = [0u8; 1];
            assert!(timeout(CONNECT, wire::read(&mut rx, &mut first))
                .await
                .unwrap()
                .is_err());
        }
        assert_eq!(db.lock().unwrap().list_assets().unwrap().len(), 2);
        assert!(db.lock().unwrap().paired_peers().unwrap().is_empty());
        sender.shutdown().await;
        peer.shutdown().await;
    }
}
