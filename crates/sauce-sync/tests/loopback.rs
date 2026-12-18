use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use sauce_db::{hash_file_blake3, AssetKind, AssetSource, LyricsMode, SauceAsset, SauceDb, Stem};
use sauce_sync::*;
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
use tempfile::{tempdir, TempDir};
use tokio::time::timeout;

struct Device {
    node: SyncNode,
    db: SharedDb,
    dir: PathBuf,
    root: TempDir,
}

impl Device {
    async fn new(role: Role, stems: bool) -> Self {
        let root = tempdir().unwrap();
        let dir = root.path().join("music");
        let db = Arc::new(Mutex::new(
            SauceDb::open(root.path().join("library.db")).unwrap(),
        ));
        let mut config = local(role, &dir);
        config.include_stems = stems;
        let node = SyncNode::start(config, db.clone()).await.unwrap();
        Self {
            node,
            db,
            dir,
            root,
        }
    }
    fn save(&self, name: &str, bytes: &[u8], lrc: bool) -> SauceAsset {
        let path = self.dir.join(name);
        fs::write(&path, bytes).unwrap();
        let mut a = SauceAsset::new(path.to_str().unwrap(), hash_file_blake3(&path).unwrap());
        a.kind = AssetKind::Beat;
        a.title = name.into();
        a.artist = "Producer".into();
        a.bpm = Some(124.5);
        a.musical_key = Some("Am".into());
        if lrc {
            let side = path.with_extension("lrc");
            fs::write(&side, "[00:01.00]Test\n").unwrap();
            a.lrc_path = Some(side.to_str().unwrap().into());
            a.lyrics_mode = LyricsMode::Synced;
        }
        self.db.lock().unwrap().upsert_asset(&a).unwrap()
    }
    fn get(&self, id: &str) -> SauceAsset {
        self.db.lock().unwrap().get_asset(id).unwrap().unwrap()
    }
    fn count(&self) -> usize {
        fs::read_dir(&self.dir).unwrap().count()
    }
    async fn pair(&self, sender: &Device) {
        let ticket = sender.node.create_pairing_ticket().unwrap();
        let peer = self.node.accept_pairing_ticket(&ticket).await.unwrap();
        assert_eq!(peer.peer_endpoint_id, sender.node.endpoint_id());
    }
}

fn local(role: Role, path: &Path) -> SyncConfig {
    let mut config = SyncConfig::new(format!("{role:?}"), role, path);
    config.network = Network::Loopback;
    config.refresh_interval = None;
    config
}

async fn devices() -> (Device, Device) {
    let sender = Device::new(Role::Sender, false).await;
    let receiver = Device::new(Role::Receiver, false).await;
    receiver.pair(&sender).await;
    (sender, receiver)
}

#[tokio::test]
async fn personal_repair_refreshes_live_routes_after_restart_without_redownloading() {
    let (sender, phone) = devices().await;
    let track = sender.save("same.wav", b"account song", false);
    assert_eq!(phone.node.sync_now().await.unwrap().assets_synced, 1);
    let before = phone.get(&track.sauce_id);
    let id = sender.node.endpoint_id();
    sender.node.shutdown().await;
    // Simulate stale backend hints independently of ephemeral port reuse.
    {
        let db = phone.db.lock().unwrap();
        db.touch_peer(&id, "{}").unwrap();
    }
    let reopened = SyncNode::start(local(Role::Sender, &sender.dir), sender.db.clone())
        .await
        .unwrap();
    assert_eq!(reopened.endpoint_id(), id);
    let ticket = reopened.account_pairing_ticket().unwrap();
    let payload: serde_json::Value = serde_json::from_slice(
        &B64.decode(ticket.strip_prefix("sauce-pair://").unwrap())
            .unwrap(),
    )
    .unwrap();
    for _ in 0..3 {
        phone.node.pair_with_ticket(&ticket).await.unwrap();
        let peers = phone.db.lock().unwrap().paired_peers().unwrap();
        assert_eq!(peers.len(), 1);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&peers[0].last_addr_json).unwrap(),
            payload["endpoint_addr"]
        );
        assert_eq!(phone.node.sync_now().await.unwrap().bytes_transferred, 0);
    }
    assert_eq!(reopened.endpoint_id(), id);
    assert_eq!(phone.get(&track.sauce_id), before);
    phone.node.shutdown().await;
    reopened.shutdown().await;
}

#[tokio::test]
async fn collab_denies_invalid_secret_and_cannot_retarget_an_accepted_drop() {
    let sender = Device::new(Role::Sender, false).await;
    let receiver = Device::new(Role::Receiver, false).await;
    let track = sender.save("mix.wav", b"mix", true);
    let d = sender
        .node
        .create_collab_drop(
            String::new(),
            "Mix".into(),
            "producer".into(),
            "EXTRA".into(),
            &[track.sauce_id],
        )
        .unwrap();
    let bytes = B64
        .decode(d.scoped_ticket.strip_prefix("sauce-collab://").unwrap())
        .unwrap();
    let mut ticket: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(ticket["share_secret"].as_str().unwrap().len(), 64);
    assert!(ticket.get("extra_key").is_none());
    ticket["share_secret"] = "00".repeat(32).into();
    let bad = format!("sauce-collab://{}", B64.encode(ticket.to_string()));
    receiver
        .node
        .accept_collab_drop(&d.drop_id, String::new(), String::new(), &bad)
        .unwrap();
    assert!(matches!(
        receiver.node.sync_collab_drop(&d.drop_id).await,
        Err(SyncError::Unauthorized)
    ));
    assert_eq!(receiver.count(), 0);
    assert!(receiver
        .db
        .lock()
        .unwrap()
        .list_assets()
        .unwrap()
        .is_empty());
    assert!(!sender
        .db
        .lock()
        .unwrap()
        .collab_access(&d.drop_id, 1, &receiver.node.endpoint_id(), None)
        .unwrap());
    let other = Device::new(Role::Receiver, false).await;
    other
        .node
        .accept_collab_drop(&d.drop_id, String::new(), String::new(), &d.scoped_ticket)
        .unwrap();
    assert!(other
        .node
        .accept_collab_drop(&d.drop_id, String::new(), String::new(), &bad)
        .is_err());
    assert!(other
        .node
        .accept_collab_drop(
            &d.drop_id,
            String::new(),
            String::new(),
            &sender.node.create_pairing_ticket().unwrap()
        )
        .is_err());
    sender.node.set_sync_enabled(false).await.unwrap();
    assert!(matches!(
        other.node.sync_collab_drop(&d.drop_id).await,
        Err(SyncError::Disabled)
    ));
    for device in [&sender, &receiver, &other] {
        device.node.shutdown().await;
    }
}

#[tokio::test]
async fn drop_ids_never_alias_personal_assets_or_rebroadcast_into_personal_sync() {
    let sender = Device::new(Role::Sender, false).await;
    let rapper = Device::new(Role::Bidirectional, false).await;
    let tablet = Device::new(Role::Receiver, false).await;
    let song = sender.save("mix.wav", b"collab", true);
    let mut same = SauceAsset::new(
        rapper.dir.join("original.wav").to_str().unwrap(),
        blake3::hash(b"private").to_string(),
    );
    fs::write(&same.file_path, b"private").unwrap();
    same.sauce_id = song.sauce_id.clone();
    rapper.db.lock().unwrap().upsert_asset(&same).unwrap();
    let path = sender.dir.join("vocals.wav");
    fs::write(&path, b"vocals").unwrap();
    let stem = Stem {
        name: "vocals".into(),
        file_path: path.to_str().unwrap().into(),
        blake3_hash: hash_file_blake3(&path).unwrap(),
    };
    sender
        .db
        .lock()
        .unwrap()
        .save_asset_with_stems(&song, &[stem])
        .unwrap();
    for _ in 0..2 {
        let d = sender
            .node
            .create_collab_drop(
                String::new(),
                "Shared".into(),
                "producer".into(),
                "code".into(),
                std::slice::from_ref(&song.sauce_id),
            )
            .unwrap();
        rapper
            .node
            .accept_collab_drop(&d.drop_id, String::new(), String::new(), &d.scoped_ticket)
            .unwrap();
        assert_eq!(
            rapper
                .node
                .sync_collab_drop(&d.drop_id)
                .await
                .unwrap()
                .tracks_synced,
            1
        );
        let shared = rapper
            .db
            .lock()
            .unwrap()
            .list_drop_tracks(&d.drop_id)
            .unwrap()
            .pop()
            .unwrap();
        assert_ne!(shared.sauce_id, song.sauce_id);
        assert_eq!(fs::read(shared.file_path).unwrap(), b"collab");
        let stems = rapper
            .db
            .lock()
            .unwrap()
            .list_stems(&shared.sauce_id)
            .unwrap();
        assert_eq!(fs::read(&stems[0].file_path).unwrap(), b"vocals");
        assert_eq!(
            rapper
                .db
                .lock()
                .unwrap()
                .source_drop_id(&shared.sauce_id)
                .unwrap(),
            Some(d.drop_id)
        );
        assert!(rapper
            .node
            .create_collab_drop(
                String::new(),
                "Forward".into(),
                "rapper".into(),
                "key".into(),
                std::slice::from_ref(&shared.sauce_id)
            )
            .is_err());
        tablet.pair(&rapper).await;
        assert_eq!(
            rapper
                .node
                .notify_asset_updated(shared.sauce_id)
                .await
                .unwrap()
                .assets_synced,
            0
        );
    }
    assert_eq!(rapper.db.lock().unwrap().list_assets().unwrap().len(), 3);
    assert_eq!(
        rapper.db.lock().unwrap().get_sync_manifest().unwrap().len(),
        1
    );
    assert_eq!(tablet.node.sync_now().await.unwrap().assets_synced, 1);
    assert_eq!(tablet.count(), 1);
    assert_eq!(
        fs::read(tablet.get(&same.sauce_id).file_path).unwrap(),
        b"private"
    );
    for device in [&sender, &rapper, &tablet] {
        device.node.shutdown().await;
    }
}

#[tokio::test]
async fn failed_hash_rolls_back_whole_drop_and_keeps_previous_revision() {
    let sender = Device::new(Role::Sender, false).await;
    let phone = Device::new(Role::Receiver, false).await;
    let mut song = sender.save("mix.wav", b"original", false);
    let d = sender
        .node
        .create_collab_drop(
            String::new(),
            "Mix".into(),
            "producer".into(),
            "code".into(),
            std::slice::from_ref(&song.sauce_id),
        )
        .unwrap();
    phone
        .node
        .accept_collab_drop(&d.drop_id, String::new(), String::new(), &d.scoped_ticket)
        .unwrap();
    phone.node.sync_collab_drop(&d.drop_id).await.unwrap();
    let before = phone
        .db
        .lock()
        .unwrap()
        .list_drop_tracks(&d.drop_id)
        .unwrap();
    let other = sender.save("new.wav", b"secondary", false);
    fs::write(&song.file_path, b"revision").unwrap();
    song.blake3_hash = hash_file_blake3(&song.file_path).unwrap();
    {
        let mut db = sender.db.lock().unwrap();
        db.upsert_asset(&song).unwrap();
        db.update_collab_drop_tracks(&d.drop_id, &[song.sauce_id, other.sauce_id])
            .unwrap();
    }
    fs::write(other.file_path, b"corrupted").unwrap();
    assert!(matches!(
        phone.node.sync_collab_drop(&d.drop_id).await,
        Err(SyncError::Integrity(_))
    ));
    let db = phone.db.lock().unwrap();
    assert_eq!(db.collab_drop(&d.drop_id).unwrap().unwrap().version, 1);
    assert_eq!(db.list_drop_tracks(&d.drop_id).unwrap(), before);
    assert_eq!(fs::read(&before[0].file_path).unwrap(), b"original");
    assert_eq!(
        fs::read_dir(phone.dir.join("Shared").join(d.drop_id))
            .unwrap()
            .count(),
        1
    );
}

#[tokio::test]
async fn one_time_ticket_wrong_secret_and_unpaired_session() {
    let sender = Device::new(Role::Sender, false).await;
    let receiver = Device::new(Role::Receiver, false).await;
    let ticket = sender.node.create_pairing_ticket().unwrap();
    let bytes = B64
        .decode(ticket.strip_prefix("sauce-pair://").unwrap())
        .unwrap();
    let mut payload: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(payload["role"], "Sender");
    assert_eq!(payload["device_name"], "Sender");
    let secret = payload["pair_secret"].as_str().unwrap().to_string();
    assert_eq!(B64.decode(&secret).unwrap().len(), 32);
    payload["pair_secret"] = B64.encode([1; 32]).into();
    let bogus = format!("sauce-pair://{}", B64.encode(payload.to_string()));
    assert!(matches!(
        receiver.node.pair_with_ticket(&bogus).await,
        Err(SyncError::Unauthorized)
    ));
    assert!(sender.db.lock().unwrap().paired_peers().unwrap().is_empty());
    assert!(receiver
        .db
        .lock()
        .unwrap()
        .paired_peers()
        .unwrap()
        .is_empty());
    receiver.node.pair_with_ticket(&ticket).await.unwrap();
    receiver.node.pair_with_ticket(&ticket).await.unwrap();
    assert_eq!(receiver.db.lock().unwrap().paired_peers().unwrap().len(), 1);
    let peer = sender
        .db
        .lock()
        .unwrap()
        .paired_peer(&receiver.node.endpoint_id())
        .unwrap()
        .unwrap();
    assert_ne!(peer.pair_secret, secret);
    let stranger = Device::new(Role::Receiver, false).await;
    assert!(stranger.node.pair_with_ticket(&ticket).await.is_err());
    // Drop the authenticated connection and try a fresh handshake after revocation.
    sender
        .db
        .lock()
        .unwrap()
        .remove_peer(&receiver.node.endpoint_id())
        .unwrap();
    receiver.node.set_sync_enabled(false).await.unwrap();
    receiver.node.set_sync_enabled(true).await.unwrap();
    assert!(matches!(
        receiver.node.sync_now().await,
        Err(SyncError::Unauthorized)
    ));
    receiver.node.shutdown().await;
    stranger.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn two_tracks_sidecar_hashes_and_idempotent_resync() {
    let (sender, receiver) = devices().await;
    let a = sender.save("one.wav", &vec![19; 65536 * 3 + 13], true);
    let b = sender.save("two.m4a", &[7; 187], false);
    let mut events = receiver.node.subscribe_events();
    let summary = receiver.node.sync_now().await.unwrap();
    assert_eq!((summary.assets_synced, summary.files_transferred), (2, 3));
    assert_eq!(receiver.count(), 3);
    for input in [&a, &b] {
        let saved = receiver.get(&input.sauce_id);
        assert_eq!(saved.version, 1);
        assert_eq!(saved.source, AssetSource::Synced);
        assert_eq!(saved.title, input.title);
        assert_eq!(saved.bpm, input.bpm);
        assert_eq!(
            hash_file_blake3(saved.file_path).unwrap(),
            input.blake3_hash
        );
        if let Some(ref path) = input.lrc_path {
            assert_eq!(
                hash_file_blake3(saved.lrc_path.unwrap()).unwrap(),
                hash_file_blake3(path).unwrap()
            );
        }
    }
    let mut progress = false;
    let mut compared = false;
    while let Ok(event) = events.try_recv() {
        match event {
            SyncEvent::TransferProgress {
                bytes_done: 65536, ..
            } => progress = true,
            SyncEvent::ManifestCompared { to_download: 2 } => compared = true,
            _ => (),
        }
    }
    assert!(progress && compared);
    let second = receiver.node.sync_now().await.unwrap();
    assert_eq!((second.files_transferred, second.bytes_transferred), (0, 0));
    receiver.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn live_version_swap_to_two_receivers_no_duplicate() {
    let (sender, receiver) = devices().await;
    let other = Device::new(Role::Receiver, false).await;
    other.pair(&sender).await;
    let mut asset = sender.save("bounce.wav", b"old audio", true);
    assert_eq!(
        sender
            .node
            .notify_library_changed()
            .await
            .unwrap()
            .assets_synced,
        2
    );
    let path = receiver.get(&asset.sauce_id).file_path;
    let mut events = receiver.node.subscribe_events();
    fs::write(&asset.file_path, b"new audio from save").unwrap();
    asset.blake3_hash = hash_file_blake3(&asset.file_path).unwrap();
    asset.lrc_path = None;
    asset.lyrics_mode = LyricsMode::None;
    assert_eq!(
        sender
            .db
            .lock()
            .unwrap()
            .upsert_asset(&asset)
            .unwrap()
            .version,
        2
    );
    let summary = timeout(
        Duration::from_secs(5),
        sender.node.notify_asset_updated(&asset.sauce_id),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(summary.peers_synced, 2);
    assert_eq!(summary.files_transferred, 2);
    for peer in [&receiver, &other] {
        let local = peer.get(&asset.sauce_id);
        assert_eq!(local.version, 2);
        assert_eq!(fs::read(local.file_path).unwrap(), b"new audio from save");
        assert_eq!(peer.count(), 1);
    }
    assert_eq!(receiver.get(&asset.sauce_id).file_path, path);
    assert_eq!(receiver.node.sync_now().await.unwrap().assets_synced, 0);
    assert!(std::iter::from_fn(|| events.try_recv().ok())
        .any(|e| matches!(e, SyncEvent::AssetSynced { version: 2, .. })));
    other.node.shutdown().await;
    receiver.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn disabled_nodes_block_both_directions_and_persist() {
    let (sender, receiver) = devices().await;
    sender.save("abc.flac", b"song", false);
    sender.node.set_sync_enabled(false).await.unwrap();
    assert!(receiver.node.sync_now().await.is_err());
    assert!(matches!(
        sender.node.notify_library_changed().await,
        Err(SyncError::Disabled)
    ));
    assert_eq!(receiver.count(), 0);
    receiver.node.set_sync_enabled(false).await.unwrap();
    sender.node.set_sync_enabled(true).await.unwrap();
    assert!(matches!(
        receiver.node.sync_now().await,
        Err(SyncError::Disabled)
    ));
    assert!(sender.node.notify_library_changed().await.is_err());
    let id = receiver.node.endpoint_id();
    let device = receiver.node.device_id();
    receiver.node.shutdown().await;
    let db = Arc::new(Mutex::new(
        SauceDb::open(receiver.root.path().join("library.db")).unwrap(),
    ));
    let restarted = SyncNode::start(local(Role::Receiver, &receiver.dir), db)
        .await
        .unwrap();
    assert_eq!(id, restarted.endpoint_id());
    assert_eq!(device, restarted.device_id());
    assert!(!restarted.sync_enabled());
    restarted.set_sync_enabled(true).await.unwrap();
    assert_eq!(restarted.sync_now().await.unwrap().assets_synced, 1);
    restarted.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn optional_stems_and_bad_last_hash_preserve_previous_revision() {
    let (sender, dry) = devices().await;
    let wet = Device::new(Role::Receiver, true).await;
    wet.pair(&sender).await;
    let mut asset = sender.save("beat.wav", b"v1", true);
    wet.node.sync_now().await.unwrap();
    let stem = sender.dir.join("bass.wav");
    fs::write(&stem, b"bass").unwrap();
    let mut part = Stem {
        name: "bass".into(),
        file_path: stem.to_str().unwrap().into(),
        blake3_hash: blake3::hash(b"incorrect").to_string(),
    };
    fs::write(&asset.file_path, b"v2").unwrap();
    asset.blake3_hash = hash_file_blake3(&asset.file_path).unwrap();
    sender
        .db
        .lock()
        .unwrap()
        .save_asset_with_stems(&asset, std::slice::from_ref(&part))
        .unwrap();
    assert_eq!(dry.node.sync_now().await.unwrap().files_transferred, 2);
    assert!(matches!(
        wet.node.sync_now().await,
        Err(SyncError::Integrity(_))
    ));
    assert_eq!(wet.count(), 2);
    let old = wet.get(&asset.sauce_id);
    assert_eq!(old.version, 1);
    assert_eq!(fs::read(&old.file_path).unwrap(), b"v1");
    part.blake3_hash = hash_file_blake3(&stem).unwrap();
    sender
        .db
        .lock()
        .unwrap()
        .save_asset_with_stems(&asset, &[part])
        .unwrap();
    assert_eq!(wet.node.sync_now().await.unwrap().files_transferred, 3);
    let stems = wet.db.lock().unwrap().list_stems(&asset.sauce_id).unwrap();
    assert_eq!(fs::read(&stems[0].file_path).unwrap(), b"bass");
    assert_eq!(wet.node.sync_now().await.unwrap().files_transferred, 0);
    wet.node.shutdown().await;
    dry.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn ctrl_s_bump_and_sidecar_only_change() {
    let (sender, receiver) = devices().await;
    let asset = sender.save("beat.wav", b"v1", true);
    receiver.node.sync_now().await.unwrap();
    let path = receiver.get(&asset.sauce_id).file_path;
    fs::write(&asset.file_path, b"v2").unwrap();
    sender
        .db
        .lock()
        .unwrap()
        .bump_asset_version(&asset.sauce_id)
        .unwrap();
    assert_eq!(receiver.node.sync_now().await.unwrap().assets_synced, 1);
    let updated = receiver.get(&asset.sauce_id);
    assert_eq!(updated.file_path, path);
    assert_eq!(updated.version, 2);
    assert_eq!(updated.blake3_hash, hash_file_blake3(&path).unwrap());
    assert_eq!(fs::read(&path).unwrap(), b"v2");
    fs::write(asset.lrc_path.unwrap(), b"[00:01.23]New").unwrap();
    sender
        .node
        .notify_asset_updated(&asset.sauce_id)
        .await
        .unwrap();
    assert_eq!(
        fs::read(updated.lrc_path.unwrap()).unwrap(),
        b"[00:01.23]New"
    );
    assert_eq!(receiver.get(&asset.sauce_id).version, 2);
    assert_eq!(receiver.node.sync_now().await.unwrap().files_transferred, 0);
    assert_eq!(receiver.count(), 2);
    receiver.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn failed_audio_publication_rolls_back_sidecar() {
    let (sender, receiver) = devices().await;
    let asset = sender.save("file.wav", b"music", true);
    let occupied = receiver.dir.join(format!("{}.wav", asset.sauce_id));
    fs::create_dir(&occupied).unwrap();
    let side = occupied.with_extension("lrc");
    fs::write(&side, b"previous").unwrap();
    assert!(receiver.node.sync_now().await.is_err());
    assert!(occupied.is_dir());
    assert_eq!(fs::read(side).unwrap(), b"previous");
    assert_eq!(receiver.count(), 2);
    assert!(receiver
        .db
        .lock()
        .unwrap()
        .list_assets()
        .unwrap()
        .is_empty());
    receiver.node.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn presence_filter_and_bidirectional_transfers() {
    let first = Device::new(Role::Bidirectional, false).await;
    let second = Device::new(Role::Bidirectional, false).await;
    second.pair(&first).await;
    let provider = DirectPairingProvider::new(first.db.clone());
    assert_eq!(provider.list_target_peers().await.unwrap().len(), 1);
    first
        .db
        .lock()
        .unwrap()
        .set_peer_auto_sync(&second.node.endpoint_id(), false)
        .unwrap();
    assert!(provider.list_target_peers().await.unwrap().is_empty());
    first.save("first.wav", b"one", false);
    assert_eq!(
        first
            .node
            .notify_library_changed()
            .await
            .unwrap()
            .peers_synced,
        0
    );
    assert_eq!(second.count(), 0);
    first
        .db
        .lock()
        .unwrap()
        .set_peer_auto_sync(&second.node.endpoint_id(), true)
        .unwrap();
    second.save("second.flac", b"two", false);
    assert_eq!(first.node.sync_now().await.unwrap().assets_synced, 1);
    assert_eq!(
        first
            .node
            .notify_library_changed()
            .await
            .unwrap()
            .assets_synced,
        1
    );
    assert_eq!(first.count(), 2);
    assert_eq!(second.count(), 2);
    first.node.shutdown().await;
    second.node.shutdown().await;
}

#[tokio::test]
async fn background_refresh_pulls_without_a_manual_request() {
    let sender = Device::new(Role::Sender, false).await;
    let tmp = tempdir().unwrap();
    let db = Arc::new(Mutex::new(SauceDb::in_memory().unwrap()));
    let mut config = local(Role::Receiver, tmp.path());
    config.refresh_interval = Some(Duration::from_millis(100));
    let phone = SyncNode::start(config, db).await.unwrap();
    let mut events = phone.subscribe_events();
    phone
        .pair_with_ticket(&sender.node.create_pairing_ticket().unwrap())
        .await
        .unwrap();
    let asset = sender.save("new.m4a", b"hello", false);
    timeout(Duration::from_secs(5), async {
        loop {
            if let SyncEvent::AssetSynced { sauce_id, .. } = events.recv().await.unwrap() {
                assert_eq!(sauce_id, asset.sauce_id);
                break;
            }
        }
    })
    .await
    .unwrap();
    phone.shutdown().await;
    sender.node.shutdown().await;
}

#[tokio::test]
async fn encrypted_identity_requires_the_original_host_key() {
    let root = tempdir().unwrap();
    let db = Arc::new(Mutex::new(SauceDb::in_memory().unwrap()));
    let mut c = local(Role::Sender, root.path());
    c.storage_key = Some([17; 32].into());
    let first = SyncNode::start(c.clone(), db.clone()).await.unwrap();
    let id = first.endpoint_id();
    first.shutdown().await;
    c.storage_key = Some([42; 32].into());
    assert!(matches!(
        SyncNode::start(c.clone(), db.clone()).await,
        Err(SyncError::Credentials)
    ));
    c.storage_key = Some([17; 32].into());
    let reopened = SyncNode::start(c, db).await.unwrap();
    assert_eq!(reopened.endpoint_id(), id);
    reopened.shutdown().await;
}

#[tokio::test]
async fn same_revision_hash_repair_never_downgrades_or_bumps() {
    let (sender, receiver) = devices().await;
    let mut remote = sender.save("same.mp3", b"original", false);
    let mut stale = remote.clone();
    stale.blake3_hash = blake3::hash(b"other").to_string();
    stale.file_path = receiver.dir.join("old.mp3").to_str().unwrap().into();
    receiver.db.lock().unwrap().upsert_asset(&stale).unwrap();
    assert_eq!(receiver.node.sync_now().await.unwrap().assets_synced, 1);
    assert_eq!(receiver.get(&remote.sauce_id).version, 1);
    assert_eq!(receiver.node.sync_now().await.unwrap().assets_synced, 0);
    remote.version = 12;
    receiver.db.lock().unwrap().upsert_asset(&remote).unwrap();
    assert_eq!(receiver.node.sync_now().await.unwrap().assets_synced, 0);
    assert_eq!(receiver.get(&remote.sauce_id).version, 12);
    receiver.node.shutdown().await;
    sender.node.shutdown().await;
}
