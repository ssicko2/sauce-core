use super::*;

#[test]
fn round_trip_and_manifest_follow_edits() -> Result<()> {
    let db = SauceDb::in_memory()?;
    let mut a = SauceAsset {
        title: "Overture".into(),
        artist: "Orchestra".into(),
        album: "Album".into(),
        duration_secs: 101.75,
        bpm: Some(93.5),
        codec: "ALAC".into(),
        musical_key: Some("Am".into()),
        loop_start_ms: Some(250),
        loop_end_ms: Some(1240),
        file_mtime: 123,
        lrc_path: Some("a.lrc".into()),
        lyrics_mode: LyricsMode::Synced,
        source: AssetSource::Synced,
        ..SauceAsset::new("a.m4a", "first")
    };
    let saved = db.upsert_asset(&a)?;
    a.updated_at = saved.updated_at;
    assert_eq!(db.get_asset(&a.sauce_id)?, Some(a.clone()));
    a.title = "Encore".into();
    a.blake3_hash = "second".into();
    assert_eq!(db.upsert_asset(&a)?.version, 2);
    assert_eq!(db.bump_asset_version(&a.sauce_id)?, 3);
    assert_eq!(db.upsert_asset(&a)?.version, 4);
    assert_eq!(
        db.get_sync_manifest()?,
        vec![ManifestEntry {
            sauce_id: a.sauce_id.clone(),
            version: 4,
            blake3_hash: "second".into()
        }]
    );
    assert!(db.delete_asset(&a.sauce_id)?);
    assert!(!db.delete_asset(&a.sauce_id)?);
    assert!(db.get_asset(&a.sauce_id)?.is_none() && db.get_sync_manifest()?.is_empty());
    assert!(db.bump_asset_version(&a.sauce_id).is_err());
    Ok(())
}

#[test]
fn search_title_artist_kind_and_literal_wildcards() -> Result<()> {
    let db = SauceDb::in_memory()?;
    for (title, artist, kind) in [
        ("100%", "Ada", AssetKind::Beat),
        ("Sky", "Guy", AssetKind::Wip),
        ("Dot", "Ada", AssetKind::Loop),
    ] {
        db.upsert_asset(&SauceAsset {
            title: title.into(),
            artist: artist.into(),
            kind,
            ..SauceAsset::new(title, "abc")
        })?;
    }
    assert_eq!(db.list_assets()?.len(), 3);
    assert_eq!(db.search_assets("SKY")?[0].artist, "Guy");
    assert_eq!(db.search_assets("ada")?.len(), 2);
    assert_eq!(db.search_assets("beat")?[0].title, "100%");
    assert_eq!(db.search_assets("%")?.len(), 1);
    assert!(db.search_assets("' OR 1=1 --")?.is_empty());
    Ok(())
}

#[test]
fn invalid_edit_rolls_back_and_delete_cascades() -> Result<()> {
    let db = SauceDb::in_memory()?;
    let mut a = db.upsert_asset(&SauceAsset::new("file", "hash"))?;
    a.loop_start_ms = Some(1000);
    a.loop_end_ms = Some(500);
    assert!(db.upsert_asset(&a).is_err());
    assert_eq!(db.get_asset(&a.sauce_id)?.unwrap().version, 1);
    db.conn
        .execute("INSERT INTO playlists VALUES ('p','Mix',1,0)", [])?;
    db.conn.execute(
        "INSERT INTO playlist_items VALUES ('p',0,?1)",
        [&a.sauce_id],
    )?;
    db.conn.execute(
        "INSERT INTO stems VALUES (?1,'bass','a','hash')",
        [&a.sauce_id],
    )?;
    db.delete_asset(&a.sauce_id)?;
    for table in ["playlist_items", "stems"] {
        let n: i64 = db
            .conn
            .query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))?;
        assert_eq!(n, 0);
    }
    Ok(())
}

#[test]
fn reopens_and_rejects_future_schemas() -> Result<()> {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("library.db");
    let a = SauceDb::open(&path)?.upsert_asset(&SauceAsset::new("a", "b"))?;
    let db = SauceDb::open(&path)?;
    assert_eq!(db.list_assets()?, vec![a]);
    db.conn.pragma_update(None, "user_version", 5)?;
    assert!(matches!(SauceDb::open(path), Err(DbError::Schema(5))));
    Ok(())
}

#[test]
fn v1_migration_preserves_library_without_trusting_old_peers() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("v1.db");
    let old = Connection::open(&path)?;
    old.execute_batch(include_str!("schema.sql"))?;
    old.execute(
        "INSERT INTO sync_peers VALUES ('legacy','Phone',17,'cursor')",
        [],
    )?;
    old.execute("INSERT INTO app_kv VALUES ('theme','dark')", [])?;
    let asset = SauceAsset::new("one.m4a", "digest");
    // Keep this fixture in the original v1 column layout.
    old.execute(
        "INSERT INTO assets VALUES (?1,1,'digest','song','local','one.m4a',NULL,
         '','','',NULL,NULL,0,'','none',NULL,NULL,0,?2)",
        (&asset.sauce_id, asset.updated_at),
    )?;
    drop(old);
    let db = SauceDb::open(path)?;
    assert_eq!(db.get_asset(&asset.sauce_id)?.unwrap(), asset);
    assert_eq!(db.app_value("theme")?.as_deref(), Some("dark"));
    assert!(db.paired_peers()?.is_empty());
    let cursor: String = db.conn.query_row(
        "SELECT sync_cursor FROM sync_peers WHERE peer_endpoint_id='legacy'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(cursor, "cursor");
    Ok(())
}

#[test]
fn v2_migration_keeps_paired_peers_and_playlist_membership() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("v2.db");
    let old = Connection::open(&path)?;
    old.execute_batch(include_str!("schema.sql"))?;
    old.execute_batch(include_str!("sync_v2.sql"))?;
    let id = Uuid::new_v4().to_string();
    old.execute(
        "INSERT INTO assets VALUES (?1,9,'digest','beat','local','one.wav','one.lrc',
         'Song','Artist','Album',120,NULL,15,'WAV','synced',NULL,NULL,0,15)",
        [&id],
    )?;
    old.execute_batch("INSERT INTO playlists VALUES ('set','Set',1,12);
        INSERT INTO sync_peers (peer_endpoint_id,device_name,role,pair_secret,last_addr_json,last_seen_at,auto_sync)
        VALUES ('phone','Phone','Receiver','sealed','{}',12,1);")?;
    old.execute("INSERT INTO playlist_items VALUES ('set',0,?1)", [&id])?;
    drop(old);
    let db = SauceDb::open(path)?;
    assert_eq!(db.paired_peers()?[0].pair_secret, "sealed");
    let mut asset = db.asset_by_path("one.wav")?.unwrap();
    assert_eq!(
        db.list_playlist_assets("set")?,
        std::slice::from_ref(&asset)
    );
    assert_eq!(asset.version, 9);
    assert!(!asset.has_cover);
    assert_eq!(asset.lrc_blake3, None);
    asset.has_cover = true;
    asset.lrc_blake3 = Some("lyrics".into());
    let saved = db.upsert_asset(&asset)?;
    assert_eq!(db.get_asset(&id)?, Some(saved));
    Ok(())
}

#[test]
fn v3_upgrade_preserves_playlist_and_peer_progress_on_enrollment_refresh() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("v3.db");
    let conn = Connection::open(&path)?;
    conn.execute_batch(include_str!("schema.sql"))?;
    conn.execute_batch(include_str!("sync_v2.sql"))?;
    conn.execute_batch(include_str!("library_v3.sql"))?;
    let mut old = SauceDb { conn };
    let asset = old.upsert_asset(&SauceAsset::new("one.wav", "hash"))?;
    let playlist = old.create_playlist("Beats")?;
    old.set_playlist_member(&playlist.playlist_id, &asset.sauce_id, true)?;
    old.conn.execute_batch("INSERT INTO sync_peers
        (peer_endpoint_id,device_name,role,pair_secret,last_addr_json,last_seen_at,auto_sync,last_sync_at,sync_cursor)
        VALUES ('phone','Phone','Receiver','sealed','{}',12,0,42,'progress')")?;
    drop(old);
    let db = SauceDb::open(&path)?;
    assert_eq!(db.list_playlist_assets(&playlist.playlist_id)?, [asset]);
    assert!(db.list_collab_drops()?.is_empty());
    let mut peer = db.paired_peer("phone")?.unwrap();
    peer.last_addr_json = "new relay".into();
    peer.auto_sync = true;
    db.save_peer(&peer)?;
    assert_eq!(db.paired_peers()?.len(), 1);
    let refreshed = db.paired_peer("phone")?.unwrap();
    assert!(!refreshed.auto_sync);
    assert_eq!(refreshed.last_addr_json, "new relay");
    let progress: (i64, String) =
        db.conn
            .query_row("SELECT last_sync_at,sync_cursor FROM sync_peers", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
    assert_eq!(progress, (42, "progress".into()));
    Ok(())
}

#[test]
fn replica_import_rejects_an_intervening_edit() -> Result<()> {
    let mut db = SauceDb::in_memory()?;
    let original = db.upsert_asset(&SauceAsset::new("demo.wav", "hash"))?;
    let mut incoming = original.clone();
    incoming.version = 4;
    incoming.source = AssetSource::Synced;
    db.bump_asset_version(&original.sauce_id)?;
    assert!(matches!(
        db.import_synced_asset(&incoming, &[], Some(&original)),
        Err(DbError::Conflict)
    ));
    assert_eq!(db.get_asset(&original.sauce_id)?.unwrap().version, 2);
    Ok(())
}

#[test]
fn streaming_hash_matches_blake3_vector() {
    let tmp = tempfile::tempdir().unwrap();
    let file = tmp.path().join("fixture");
    std::fs::write(&file, b"abc").unwrap();
    assert_eq!(
        hash_file_blake3(file).unwrap(),
        "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85"
    );
}
