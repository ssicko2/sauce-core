use sauce_db::hash_file_blake3;
use sauce_ffi::*;
use sauce_sync::Network;
use std::{
    alloc::{GlobalAlloc, Layout, System},
    cell::Cell,
    fs,
    io::Cursor,
    path::Path,
    sync::Arc,
    thread,
    time::{Duration, Instant},
};
use tempfile::{tempdir, TempDir};

// Count only on the pull thread. Tokio, the test harness and concurrent tests
// may allocate independently.
thread_local! {
    static ALLOCATIONS: Cell<Option<usize>> = const { Cell::new(None) };
}
struct CountingAllocator;
fn record() {
    let _ = ALLOCATIONS.try_with(|n| {
        if let Some(count) = n.get() {
            n.set(Some(count + 1));
        }
    });
}
unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record();
        unsafe { System.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record();
        unsafe { System.alloc_zeroed(layout) }
    }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        record();
        unsafe { System.realloc(ptr, layout, size) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        record();
        unsafe { System.dealloc(ptr, layout) }
    }
}
#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

fn pull(handle: u64, out: &mut [f32], rate: u32) -> u32 {
    ALLOCATIONS.set(Some(0));
    let rendered =
        unsafe { sauce_rt_render_interleaved(handle, out.as_mut_ptr(), out.len() / 2, rate) };
    let _ = sauce_rt_is_playing(handle);
    assert_eq!(
        ALLOCATIONS.replace(None),
        Some(0),
        "heap access during render at {rate} Hz"
    );
    rendered
}

fn config(temp: &TempDir, role: FfiSyncRole) -> FfiCoreConfig {
    FfiCoreConfig {
        db_path: temp.path().join("library.db").to_str().unwrap().into(),
        sync_dir: temp.path().join("received").to_str().unwrap().into(),
        device_name: format!("Test {role:?}"),
        sync_role: role,
        identity_encryption_key: vec![role as u8 + 1; 32],
    }
}
fn core(temp: &TempDir) -> Arc<SauceCore> {
    SauceCore::new(config(temp, FfiSyncRole::Bidirectional)).unwrap()
}
fn local_device(temp: &TempDir) -> Arc<SauceCore> {
    SauceCore::with_network(config(temp, FfiSyncRole::Bidirectional), Network::Loopback).unwrap()
}

#[test]
fn account_identity_reuses_ticket_and_refreshes_pair_without_duplicates() {
    let (a, b, c) = (tempdir().unwrap(), tempdir().unwrap(), tempdir().unwrap());
    let pc = local_device(&a);
    let phone =
        SauceCore::with_network(config(&b, FfiSyncRole::Receiver), Network::Loopback).unwrap();
    let tablet = local_device(&c);
    let offline = phone.get_local_sync_identity().unwrap();
    assert!(!offline.is_sync_running && offline.pairing_ticket.is_empty());
    assert_eq!(phone.start_sync().unwrap(), offline.node_id);
    pc.start_sync().unwrap();
    tablet.start_sync().unwrap();
    let live = phone.get_local_sync_identity().unwrap();
    assert!(live.is_sync_running && live.pairing_ticket.starts_with("sauce-pair://"));
    let song = pc
        .import_local_file(wave(&a.path().join("account.wav")), FfiAssetKind::Song)
        .unwrap();
    for peer in [&pc, &tablet] {
        for _ in 0..2 {
            let p = peer.pair_with_ticket(live.pairing_ticket.clone()).unwrap();
            assert_eq!(p.peer_endpoint_id, live.node_id);
        }
        assert_eq!(peer.list_paired_peers().unwrap().len(), 1);
    }
    assert_eq!(phone.list_paired_peers().unwrap().len(), 2);
    phone.sync_now().unwrap();
    assert!(phone.get_asset(song.sauce_id).unwrap().is_some());
    pc.pair_with_ticket(live.pairing_ticket.clone()).unwrap();
    assert_eq!(phone.sync_now().unwrap().files_transferred, 0);
    phone.remove_paired_peer(pc.start_sync().unwrap()).unwrap();
    assert!(pc.pair_with_ticket(live.pairing_ticket).is_err());
    assert_eq!(phone.list_paired_peers().unwrap().len(), 1);
    phone.set_sync_enabled(false).unwrap();
    assert!(phone
        .get_local_sync_identity()
        .unwrap()
        .pairing_ticket
        .is_empty());
}

fn accept_drop(host: &SauceCore, d: &FfiCollabDrop) -> FfiCollabDrop {
    host.accept_collab_drop(
        d.drop_id.clone(),
        d.title.clone(),
        d.owner_handle.clone(),
        d.scoped_ticket.clone(),
    )
    .unwrap()
}

#[test]
fn young_prod_shares_only_selected_mix_and_controls_each_collaborator() {
    let (a, b, c) = (tempdir().unwrap(), tempdir().unwrap(), tempdir().unwrap());
    let (producer, rapper, guest) = (local_device(&a), local_device(&b), local_device(&c));
    let producer_id = producer.start_sync().unwrap();
    let rapper_id = rapper.start_sync().unwrap();
    let guest_id = guest.start_sync().unwrap();
    let add = |name: &str| {
        producer
            .import_local_file(wave(&a.path().join(name)), FfiAssetKind::Beat)
            .unwrap()
    };
    let private = add("private_beat.wav");
    let first = add("posse_mix_v1.wav");
    let secret = add("secret_demo.wav");
    let mut image = Cursor::new(Vec::new());
    image::RgbImage::from_pixel(32, 32, image::Rgb([124, 34, 170]))
        .write_to(&mut image, image::ImageFormat::Png)
        .unwrap();
    producer
        .update_asset_cover_art(first.sauce_id.clone(), image.into_inner())
        .unwrap();
    let first = producer
        .save_asset_lyrics(first.sauce_id, "[00:00.10]Posse".into(), true)
        .unwrap();
    let outgoing = producer
        .create_collab_drop(
            String::new(),
            "Posse".into(),
            "youngprod".into(),
            "SAUCE-7K9P-M4XQ".into(),
            vec![first.sauce_id.clone()],
        )
        .unwrap();
    let id = outgoing.drop_id.clone();
    assert_eq!((outgoing.track_count, outgoing.version), (1, 1));
    assert_eq!(outgoing.sender_node_id, producer_id);
    assert!(outgoing.scoped_ticket.starts_with("sauce-collab://"));
    assert!(rapper
        .pair_with_ticket(outgoing.scoped_ticket.clone())
        .is_err());
    assert!(rapper
        .accept_collab_drop(
            "../private".into(),
            String::new(),
            String::new(),
            outgoing.scoped_ticket.clone()
        )
        .is_err());
    let incoming = accept_drop(&rapper, &outgoing);
    assert_eq!(incoming.direction, "incoming");
    assert!(incoming.extra_key.is_empty());
    let manifest = producer.get_collab_drop_manifest(id.clone()).unwrap();
    assert_eq!(manifest.len(), 1);
    assert_eq!(manifest[0].track_id, first.sauce_id);
    assert_eq!(manifest[0].content_hash, first.blake3_hash);
    let result = rapper.sync_collab_drop(id.clone()).unwrap();
    assert_eq!(
        (result.tracks_synced, result.tracks_removed, result.version),
        (1, 0, 1)
    );
    assert_eq!(
        result.bytes_transferred,
        manifest[0].size_bytes
            + fs::metadata(first.lrc_path.as_ref().unwrap())
                .unwrap()
                .len()
    );
    let tracks = rapper.list_drop_tracks(id.clone()).unwrap();
    assert_eq!(tracks.len(), 1);
    let received = &tracks[0];
    assert_eq!(received.title, first.title);
    let dir = b
        .path()
        .join("received/Shared")
        .join(&id)
        .canonicalize()
        .unwrap();
    assert_eq!(Path::new(&received.file_path).parent(), Some(dir.as_path()));
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 2);
    assert_eq!(received.blake3_hash, first.blake3_hash);
    verify_hash(received);
    assert!(rapper
        .read_cover_art(received.file_path.clone())
        .unwrap()
        .is_some());
    assert_eq!(
        rapper
            .load_lyrics(received.file_path.clone())
            .unwrap()
            .lines[0]
            .text,
        "Posse"
    );
    rapper.load_track(received.file_path.clone(), None).unwrap();
    assert_eq!(rapper.list_assets(None, None).unwrap(), tracks);
    assert_eq!(
        rapper.get_collab_drop_manifest(id.clone()).unwrap()[0].track_id,
        first.sauce_id
    );
    for hidden in [private, secret] {
        assert!(rapper.get_asset(hidden.sauce_id).unwrap().is_none());
        assert!(rapper
            .list_assets(None, Some(hidden.title))
            .unwrap()
            .is_empty());
    }
    assert!(producer.list_paired_peers().unwrap().is_empty());
    assert!(rapper.list_paired_peers().unwrap().is_empty());
    assert!(rapper
        .update_collab_drop_tracks(id.clone(), vec![])
        .is_err());
    assert!(rapper
        .save_asset_lyrics(received.sauce_id.clone(), "Overwrite".into(), true)
        .is_err());
    assert_eq!(
        rapper
            .sync_collab_drop(id.clone())
            .unwrap()
            .bytes_transferred,
        0
    );
    let second = add("posse_mix_v2.wav");
    assert!(producer
        .update_collab_drop_tracks(id.clone(), vec!["absent".into()])
        .is_err());
    let updated = producer
        .update_collab_drop_tracks(
            id.clone(),
            vec![first.sauce_id.clone(), second.sauce_id.clone()],
        )
        .unwrap();
    assert_eq!((updated.version, updated.track_count), (2, 2));
    let result = rapper.sync_collab_drop(id.clone()).unwrap();
    assert_eq!((result.version, result.tracks_synced), (2, 1));
    assert_eq!(rapper.list_drop_tracks(id.clone()).unwrap().len(), 2);
    producer
        .authorize_collab_peer(id.clone(), guest_id, Some("guest".into()))
        .unwrap();
    accept_drop(
        &guest,
        &producer.refresh_collab_drop_ticket(id.clone()).unwrap(),
    );
    assert_eq!(guest.sync_collab_drop(id.clone()).unwrap().tracks_synced, 2);
    producer
        .revoke_collab_peer(id.clone(), rapper_id.clone())
        .unwrap();
    let denied = rapper.sync_collab_drop(id.clone()).unwrap_err();
    assert!(matches!(denied,FfiError::Sync{message} if message.contains("authentication")));
    assert!(rapper.sync_collab_drop(id.clone()).is_err());
    producer
        .update_collab_drop_tracks(id.clone(), vec![second.sauce_id.clone()])
        .unwrap();
    let removed = guest.sync_collab_drop(id.clone()).unwrap();
    assert_eq!((removed.tracks_removed, removed.tracks_synced), (1, 0));
    assert_eq!(guest.list_assets(None, None).unwrap().len(), 1);
    producer
        .authorize_collab_peer(id.clone(), rapper_id, None)
        .unwrap();
    assert_eq!(
        rapper.sync_collab_drop(id.clone()).unwrap().tracks_removed,
        1
    );
    assert!(!Path::new(&received.file_path).exists());
    assert!(!Path::new(received.lrc_path.as_ref().unwrap()).exists());
    let changed = producer
        .save_asset_lyrics(second.sauce_id, "[00:00.20]New".into(), true)
        .unwrap();
    let result = rapper.sync_collab_drop(id.clone()).unwrap();
    assert_eq!((result.version, result.tracks_synced), (4, 1));
    assert_eq!(
        rapper.list_drop_tracks(id.clone()).unwrap()[0].blake3_hash,
        changed.blake3_hash
    );
    producer.deactivate_collab_drop(id.clone()).unwrap();
    assert!(!producer.list_collab_drops().unwrap()[0].is_active);
    assert!(guest.sync_collab_drop(id.clone()).is_err());
    assert!(rapper.sync_collab_drop(id.clone()).is_err());
    assert!(producer.refresh_collab_drop_ticket(id).is_err());
    assert_eq!(producer.list_assets(None, None).unwrap().len(), 4);
}

fn wave(path: &Path) -> String {
    let mut wav = hound::WavWriter::create(
        path,
        hound::WavSpec {
            channels: 2,
            sample_rate: 44100,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        },
    )
    .unwrap();
    for i in 0..44100 {
        let v = ((i as f32 * std::f32::consts::TAU * 220. / 44100.).sin() * 12000.) as i16;
        wav.write_sample(v).unwrap();
        wav.write_sample(v / 2).unwrap();
    }
    wav.finalize().unwrap();
    path.to_str().unwrap().into()
}
fn verify_hash(asset: &FfiSauceAsset) {
    assert_eq!(
        asset.blake3_hash,
        hash_file_blake3(&asset.file_path).unwrap()
    );
    assert_eq!(
        asset.lrc_blake3,
        asset
            .lrc_path
            .as_ref()
            .map(|p| hash_file_blake3(p).unwrap())
    );
}

#[test]
fn playback_routes_seek_silence_and_bounce() {
    let temp = tempdir().unwrap();
    let core = core(&temp);
    let handle = core.render_handle();
    let mut pcm = [1.; 960];
    assert_eq!(pull(handle, &mut pcm, 44100), 0);
    assert_eq!(pcm, [0.; 960]);
    let path = wave(&temp.path().join("audio.wav"));
    let asset = core
        .import_local_file(path.clone(), FfiAssetKind::Beat)
        .unwrap();
    verify_hash(&asset);
    let snapshot = core.load_track(asset.file_path.clone(), None).unwrap();
    assert!(!snapshot.is_playing);
    assert!((snapshot.duration_secs - 1.).abs() < 1e-6);
    core.play();
    assert_eq!(sauce_rt_is_playing(handle), 1);
    assert_eq!(pull(handle, &mut pcm[..882], 44100), 441);
    assert!(pcm.iter().all(|v| v.is_finite()));
    assert!(pcm
        .as_chunks::<2>()
        .0
        .iter()
        .any(|[l, r]| l.abs() > 0.3 && r.abs() > 0.15 && l != r));
    let previous = pcm[880];
    assert_eq!(pull(handle, &mut pcm, 48000), 480);
    assert!((pcm[0] - previous).abs() < 0.00001);
    let state = core.get_playback_snapshot();
    assert!((state.position_secs - 0.020).abs() < 1e-8);
    assert!(state.master_peak_l > state.master_peak_r && state.master_peak_r > 0.);
    core.pause();
    assert_eq!(pull(handle, &mut pcm, 48000), 0);
    assert_eq!(pcm, [0.; 960]);
    assert_eq!(sauce_rt_is_playing(handle), 0);
    assert!(core.seek(f64::NAN).is_err());
    core.seek(0.5).unwrap();
    core.set_volume(0.75);
    core.set_dsp_params(FfiDspParams {
        gain_db: 2.,
        comp_amount: 0.75,
        reverb_mix: 0.2,
        delay_mix: 0.3,
        ..Default::default()
    });
    core.set_time_pitch_params(FfiTimePitchParams {
        pitch_semitones: 2.,
        tempo: 0.5,
        vinyl_link: false,
    });
    core.play();
    for _ in 0..36 {
        assert_eq!(pull(handle, &mut pcm, 48000), 480);
        assert!(pcm.iter().all(|v| v.is_finite()));
    }
    let snapshot = core.get_playback_snapshot();
    assert!((snapshot.position_secs - 0.68).abs() < 1e-6);
    assert_eq!(snapshot.volume, 0.75);
    assert_eq!(snapshot.dsp.gain_db, 2.);
    assert_eq!(snapshot.time_pitch.tempo, 0.5);
    assert!(snapshot.comp_gr_db.is_finite());
    core.reset_dsp();
    assert_eq!(core.get_playback_snapshot().dsp, FfiDspParams::default());
    let peaks = core.extract_waveform(path.clone(), 150).unwrap();
    assert_eq!(peaks.len(), 150);
    assert!(peaks.iter().any(|&v| v > 0.9));
    let output = temp.path().join("bounce.wav").to_str().unwrap().to_string();
    let result = core
        .export_mix(FfiExportRequest {
            audio_path: path,
            output_path: output.clone(),
            dsp: snapshot.dsp,
            region: FfiRegionParams {
                trim_start_secs: 0.2,
                trim_end_secs: 0.4,
                ..Default::default()
            },
            time_pitch: snapshot.time_pitch,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(result, output);
    let mut bounce = hound::WavReader::open(result).unwrap();
    assert_eq!(bounce.duration(), 17640);
    assert!(bounce.samples::<i32>().any(|s| s.unwrap() != 0));
    drop(core);
    assert_eq!(sauce_rt_is_playing(handle), 0);
    pcm.fill(1.);
    assert_eq!(pull(handle, &mut pcm, 48000), 0);
    assert_eq!(pcm, [0.; 960]);
}

#[test]
fn stem_source_wav_converts_mono_and_attaches_to_native_rate() {
    let temp = tempdir().unwrap();
    let core = core(&temp);
    let src = temp.path().join("mono.wav");
    let mut wav = hound::WavWriter::create(
        &src,
        hound::WavSpec {
            sample_rate: 48000,
            channels: 1,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        },
    )
    .unwrap();
    for i in 0..48001 {
        wav.write_sample(
            ((i as f64 * 440. * std::f64::consts::TAU / 48000.).sin() * 16384.) as i16,
        )
        .unwrap();
    }
    wav.finalize().unwrap();
    let src = src.to_string_lossy().into_owned();
    let out = temp
        .path()
        .join("converted.wav")
        .to_string_lossy()
        .into_owned();
    let info = core
        .prepare_stem_source_wav(src.clone(), out.clone())
        .unwrap();
    assert_eq!(
        (info.sample_rate, info.channels, info.total_frames),
        (44100, 2, 44101)
    );
    assert_eq!(info.duration_secs, 44101. / 44100.);
    let mut reader = hound::WavReader::open(&out).unwrap();
    let samples: Vec<_> = reader.samples::<f32>().map(Result::unwrap).collect();
    assert_eq!(samples.len(), 88202);
    for (i, pair) in samples.as_chunks::<2>().0.iter().enumerate() {
        assert_eq!(pair[0], pair[1]);
        let expected = 0.5 * (i as f64 * 440. * std::f64::consts::TAU / 44100.).sin();
        assert!((pair[0] as f64 - expected).abs() < 0.005);
    }
    let paths = FfiStemPaths {
        vocals: out.clone(),
        drums: out.clone(),
        bass: out.clone(),
        other: out.clone(),
    };
    core.load_track(src.clone(), None).unwrap();
    core.play();
    let mut buf = [0.; 4096];
    pull(core.render_handle(), &mut buf, 48000);
    let before = core.get_playback_snapshot();
    let state = core.load_track(src.clone(), Some(paths)).unwrap();
    assert!(state.is_playing && state.position_secs > 0.);
    assert_eq!(state.position_secs, before.position_secs);
    assert!(state.stem_mix.active);
    assert_eq!(state.duration_secs, 48001. / 48000.);
    pull(core.render_handle(), &mut buf, 48000);
    assert!(buf.iter().any(|s| s.abs() > 0.01));
    assert!(core.prepare_stem_source_wav(src.clone(), src).is_err());
}

#[test]
fn stem_source_wav_streams_supported_codecs_and_preserves_output_on_failure() {
    let temp = tempdir().unwrap();
    let core = core(&temp);
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures");
    let out = temp
        .path()
        .join("converted.wav")
        .to_string_lossy()
        .into_owned();
    for name in [
        "tone.ogg",
        "tone.flac",
        "tone.mp3",
        "tone.aiff",
        "tone-alac.m4a",
        "silence-aac.m4a",
    ] {
        let src = root.join(name).to_string_lossy().into_owned();
        let original = core.load_track(src.clone(), None).unwrap();
        let info = core.prepare_stem_source_wav(src, out.clone()).unwrap();
        let mut reader = hound::WavReader::open(&out).unwrap();
        assert_eq!(
            reader.spec(),
            hound::WavSpec {
                sample_rate: 44100,
                channels: 2,
                bits_per_sample: 32,
                sample_format: hound::SampleFormat::Float
            }
        );
        assert_eq!(u64::from(reader.duration()), info.total_frames);
        assert_eq!(info.duration_secs, info.total_frames as f64 / 44100.);
        assert!((info.duration_secs - original.duration_secs).abs() < 1. / 44100.);
        let samples: Vec<_> = reader.samples::<f32>().map(Result::unwrap).collect();
        assert!(samples.iter().all(|s| s.is_finite() && s.abs() <= 1.));
        if name.starts_with("tone") {
            assert!(samples.iter().any(|s| s.abs() > 0.001), "{name}");
        }
    }
    let before = fs::read(&out).unwrap();
    assert!(core
        .prepare_stem_source_wav("missing.wav".into(), out.clone())
        .is_err());
    assert_eq!(fs::read(out).unwrap(), before);
    assert!(!fs::read_dir(temp.path()).unwrap().any(|p| p
        .unwrap()
        .file_name()
        .to_string_lossy()
        .ends_with(".part")));
}

#[test]
fn stem_metering_loop_and_rate_changes_are_allocation_free() {
    let temp = tempdir().unwrap();
    let core = core(&temp);
    let path = wave(&temp.path().join("stems.wav"));
    let paths = FfiStemPaths {
        vocals: path.clone(),
        drums: path.clone(),
        bass: path.clone(),
        other: path.clone(),
    };
    core.load_track(path, Some(paths)).unwrap();
    let mut mix = FfiStemMixParams {
        active: true,
        ..Default::default()
    };
    mix.drums.solo = true;
    mix.drums.gain = 0.5;
    core.set_stem_mix_params(mix).unwrap();
    core.set_region_params(FfiRegionParams {
        loop_enabled: true,
        loop_start_secs: 0.1,
        loop_end_secs: 0.15,
        ..Default::default()
    })
    .unwrap();
    core.play();
    let mut pcm = [0.; 1024];
    let handle = core.render_handle();
    assert_eq!(pull(handle, &mut pcm, 44100), 512);
    let state = core.get_playback_snapshot();
    assert!(state.stem_peaks[1] > 0.17 && state.stem_peaks[1] < 0.19);
    for i in [0, 2, 3] {
        assert_eq!(state.stem_peaks[i], 0.);
    }
    core.set_time_pitch_params(FfiTimePitchParams {
        tempo: 2.,
        pitch_semitones: -12.,
        vinyl_link: false,
    });
    for rate in [8000, 96000, 48000, 384000, 44100, 8000, 48000] {
        assert_eq!(pull(handle, &mut pcm, rate), 512);
        assert!(pcm.iter().all(|v| v.is_finite()));
        assert!((0.1..0.15).contains(&core.get_playback_snapshot().position_secs));
    }
    assert_eq!(pull(handle, &mut pcm, 0), 0);
    assert_eq!(pcm, [0.; 1024]);
    assert_eq!(
        unsafe { sauce_rt_render_interleaved(handle, std::ptr::null_mut(), 512, 44100) },
        0
    );
}

#[test]
fn kind_is_saved_with_metadata_and_survives_default_scans() {
    let temp = tempdir().unwrap();
    let host = core(&temp);
    let path = wave(&temp.path().join("loop.wav"));
    let song = host
        .import_local_file(path.clone(), FfiAssetKind::Song)
        .unwrap();
    let saved = host
        .update_asset_metadata(
            song.sauce_id.clone(),
            FfiMetadataPatch {
                kind: Some(FfiAssetKind::Loop),
                title: Some("Chorus".into()),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(saved.version, song.version + 1);
    assert_eq!(saved.kind, FfiAssetKind::Loop);
    assert_eq!(saved.title, "Chorus");
    let scan = host
        .scan_directory(temp.path().to_str().unwrap().into(), FfiAssetKind::Song)
        .unwrap();
    assert_eq!((scan.unchanged, scan.updated), (1, 0));
    assert_eq!(
        host.import_local_file(path, FfiAssetKind::Song).unwrap(),
        saved
    );
}

#[test]
fn bidirectional_edit_keeps_synced_title_and_publishes_kind() {
    let pc = tempdir().unwrap();
    let mobile = tempdir().unwrap();
    let paired = |dir| {
        SauceCore::with_network(config(dir, FfiSyncRole::Bidirectional), Network::Loopback).unwrap()
    };
    let desktop = paired(&pc);
    let phone = paired(&mobile);
    let original = desktop
        .import_local_file(wave(&pc.path().join("Demo.wav")), FfiAssetKind::Song)
        .unwrap();
    assert_eq!(original.title, "Demo");
    desktop.start_sync().unwrap();
    phone.start_sync().unwrap();
    phone
        .pair_with_ticket(desktop.create_pairing_ticket().unwrap())
        .unwrap();
    phone.sync_now().unwrap();
    let edited = phone
        .update_asset_metadata(
            original.sauce_id.clone(),
            FfiMetadataPatch {
                kind: Some(FfiAssetKind::Beat),
                artist: Some("Studio".into()),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(edited.title, original.title);
    phone.notify_library_changed().unwrap();
    let copy = desktop.get_asset(original.sauce_id).unwrap().unwrap();
    assert_eq!(copy.version, original.version + 1);
    assert_eq!(copy.kind, FfiAssetKind::Beat);
    assert_eq!(copy.artist, "Studio");
    assert_eq!(copy.title, "Demo");
    verify_hash(&copy);
    phone.stop_sync().unwrap();
    desktop.stop_sync().unwrap();
}

#[test]
fn edits_persist_cover_synced_lyrics_hash_and_versions() {
    let temp = tempdir().unwrap();
    let host = core(&temp);
    let path = wave(&temp.path().join("studio.wav"));
    let original = host
        .import_local_file(path.clone(), FfiAssetKind::Song)
        .unwrap();
    let id = original.sauce_id.clone();
    assert_eq!(original.version, 1);
    assert!(host.read_cover_art(path.clone()).unwrap().is_none());
    let tagged = host
        .update_asset_metadata(
            id.clone(),
            FfiMetadataPatch {
                title: Some("Snapshot".into()),
                artist: Some("Band".into()),
                album: Some("Tape".into()),
                bpm: Some(125),
                musical_key: Some("Am".into()),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!((tagged.version, &*tagged.title), (2, "Snapshot"));
    assert_ne!(tagged.blake3_hash, original.blake3_hash);
    verify_hash(&tagged);
    let image = image::RgbImage::from_pixel(100, 54, image::Rgb([124, 34, 170]));
    let mut png = Cursor::new(Vec::new());
    image.write_to(&mut png, image::ImageFormat::Png).unwrap();
    let art = host
        .update_asset_cover_art(id.clone(), png.into_inner())
        .unwrap();
    assert_eq!(art.version, 3);
    assert!(art.has_cover);
    assert_ne!(art.blake3_hash, tagged.blake3_hash);
    verify_hash(&art);
    let timed = "[00:00.10]First\n[00:00.50]Second";
    let shifted = host.shift_lrc_timestamps(timed.into(), 0.1);
    assert_eq!(shifted, "[00:00.20]First\n[00:00.60]Second");
    let lyrics = host
        .save_asset_lyrics(id.clone(), shifted.clone(), true)
        .unwrap();
    assert_eq!(lyrics.version, 4);
    assert_ne!(lyrics.blake3_hash, art.blake3_hash);
    verify_hash(&lyrics);
    assert_eq!(
        fs::read_to_string(lyrics.lrc_path.as_ref().unwrap()).unwrap(),
        shifted
    );
    assert_eq!(lyrics.lyrics_mode, FfiLyricsMode::Synced);
    drop(host);
    let host = core(&temp);
    assert_eq!(host.get_asset(id).unwrap().unwrap(), lyrics);
    let meta = host.read_track_metadata(path.clone()).unwrap();
    assert_eq!(meta.title, "Snapshot");
    assert_eq!(meta.artist, "Band");
    assert_eq!(meta.bpm, Some(125));
    assert_eq!(meta.musical_key, "Am");
    let cover = host.read_cover_art(path.clone()).unwrap().unwrap();
    let img = image::load_from_memory(&cover).unwrap();
    assert_eq!(img.width(), img.height());
    assert_eq!(
        host.load_lyrics(path.clone()).unwrap().lines[1].time_secs,
        Some(0.6)
    );
    fs::remove_file(lyrics.lrc_path.unwrap()).unwrap();
    assert_eq!(host.load_lyrics(path).unwrap().lines[0].text, "First");
}

#[test]
fn scans_are_idempotent_and_playlists_keep_order() {
    let temp = tempdir().unwrap();
    let core = core(&temp);
    let music = temp.path().join("music");
    let nested = music.join("more");
    fs::create_dir_all(&nested).unwrap();
    let first = wave(&music.join("intro.wav"));
    let second = wave(&nested.join("outro.WAV"));
    fs::write(nested.join("skip.txt"), "skip").unwrap();
    let scan = || {
        core.scan_directory(music.to_str().unwrap().into(), FfiAssetKind::Beat)
            .unwrap()
    };
    let summary = scan();
    assert!(summary.errors.is_empty(), "{:?}", summary.errors);
    assert_eq!(summary.imported, 2);
    assert_eq!(scan().unchanged, 2);
    fs::write(music.join("intro.lrc"), "[00:00.01]Hi").unwrap();
    assert_eq!(scan().updated, 1);
    fs::write(music.join("intro.lrc"), "[00:00.02]New").unwrap();
    assert_eq!(scan().updated, 1);
    assert!(core
        .list_assets(Some(FfiAssetKind::Song), None)
        .unwrap()
        .is_empty());
    let a = core
        .list_assets(Some(FfiAssetKind::Beat), Some("INTRO".into()))
        .unwrap()
        .pop()
        .unwrap();
    assert_eq!(a.version, 3);
    assert_eq!(
        Path::new(&a.file_path),
        Path::new(&first).canonicalize().unwrap()
    );
    let b = core
        .import_local_file(second.clone(), FfiAssetKind::Beat)
        .unwrap();
    assert_eq!(b.version, 1);
    let list = core.create_playlist("My list".into()).unwrap();
    let id = list.playlist_id;
    for song in [&b, &a, &b] {
        core.add_asset_to_playlist(id.clone(), song.sauce_id.clone())
            .unwrap();
    }
    assert_eq!(
        core.list_playlist_assets(id.clone()).unwrap(),
        [b.clone(), a.clone()]
    );
    assert_eq!(core.list_playlists().unwrap()[0].version, 3);
    core.remove_asset_from_playlist(id.clone(), b.sauce_id.clone())
        .unwrap();
    assert_eq!(
        core.list_playlist_assets(id.clone()).unwrap(),
        std::slice::from_ref(&a)
    );
    core.delete_asset(a.sauce_id, true).unwrap();
    assert!(!Path::new(&first).exists() && !music.join("intro.lrc").exists());
    assert!(core.list_playlist_assets(id.clone()).unwrap().is_empty());
    core.delete_asset(b.sauce_id, false).unwrap();
    assert!(Path::new(&second).exists());
    core.delete_playlist(id).unwrap();
    assert!(core.list_playlists().unwrap().is_empty());
}

#[test]
fn validates_key_and_restores_identity_enabled_state() {
    let temp = tempdir().unwrap();
    let settings = || config(&temp, FfiSyncRole::Sender);
    for n in [0, 31, 33] {
        let mut bad = settings();
        bad.identity_encryption_key = vec![0; n];
        assert!(matches!(
            SauceCore::new(bad),
            Err(FfiError::InvalidInput { .. })
        ));
    }
    let host = SauceCore::with_network(settings(), Network::Loopback).unwrap();
    assert!(matches!(host.sync_now(), Err(FfiError::SyncStopped)));
    host.set_sync_enabled(false).unwrap();
    assert!(!host.sync_status().sync_enabled);
    let id = host.start_sync().unwrap();
    assert_eq!(host.start_sync().unwrap(), id);
    assert!(host.create_pairing_ticket().is_err());
    host.set_sync_enabled(true).unwrap();
    host.stop_sync().unwrap();
    assert!(!host.sync_status().is_running);
    drop(host);
    let mut bad = settings();
    bad.identity_encryption_key[0] ^= 1;
    let wrong = SauceCore::with_network(bad, Network::Loopback).unwrap();
    assert!(wrong.start_sync().is_err());
    let host = SauceCore::with_network(settings(), Network::Loopback).unwrap();
    assert_eq!(host.start_sync().unwrap(), id);
    assert!(host.sync_status().sync_enabled);
    assert!(!temp.path().join("library.db.sauce-key").exists());
}

#[test]
fn shared_tracks_relocate_with_stems_and_lyrics_and_skip_personal_scans() {
    let temp = tempdir().unwrap();
    let old = temp.path().join("old-uuid");
    let new = temp.path().join("new-uuid");
    let settings = |root: &Path| FfiCoreConfig {
        db_path: root
            .join("Library/Application Support/library.db")
            .to_str()
            .unwrap()
            .into(),
        sync_dir: root.join("Documents/Synced").to_str().unwrap().into(),
        ..config(&temp, FfiSyncRole::Receiver)
    };
    fs::create_dir_all(old.join("Library/Application Support")).unwrap();
    let sender = local_device(&temp);
    let song = sender
        .import_local_file(wave(&temp.path().join("move.wav")), FfiAssetKind::Beat)
        .unwrap();
    let song = sender
        .save_asset_lyrics(song.sauce_id, "[00:00.20]Moved".into(), true)
        .unwrap();
    {
        let mut db =
            sauce_db::SauceDb::open(config(&temp, FfiSyncRole::Bidirectional).db_path).unwrap();
        let original = db.get_asset(&song.sauce_id).unwrap().unwrap();
        let path = wave(&temp.path().join("stem.wav"));
        let stem = sauce_db::Stem {
            name: "vocals".into(),
            blake3_hash: hash_file_blake3(&path).unwrap(),
            file_path: path,
        };
        db.save_asset_with_stems(&original, &[stem]).unwrap();
    }
    let owner_id = sender.start_sync().unwrap();
    let d = sender
        .create_collab_drop(
            "449393e0-e276-467d-8be4-b29c9f370ff6".into(),
            "Rebase".into(),
            "producer".into(),
            "key".into(),
            vec![song.sauce_id],
        )
        .unwrap();
    let (device_id, local_id) = {
        let phone = SauceCore::with_network(settings(&old), Network::Loopback).unwrap();
        let device_id = phone.start_sync().unwrap();
        accept_drop(&phone, &d);
        phone.sync_collab_drop(d.drop_id.clone()).unwrap();
        let local = phone
            .list_drop_tracks(d.drop_id.clone())
            .unwrap()
            .pop()
            .unwrap();
        phone.stop_sync().unwrap();
        (device_id, local.sauce_id)
    };
    fs::rename(old, &new).unwrap();
    let phone = SauceCore::with_network(settings(&new), Network::Loopback).unwrap();
    let dir = new
        .join("Documents/Shared")
        .join(&d.drop_id)
        .canonicalize()
        .unwrap();
    let local = phone.get_asset(local_id.clone()).unwrap().unwrap();
    assert_eq!(Path::new(&local.file_path).parent(), Some(dir.as_path()));
    assert_eq!(
        Path::new(local.lrc_path.as_ref().unwrap()).parent(),
        Some(dir.as_path())
    );
    phone.load_track(local.file_path.clone(), None).unwrap();
    assert_eq!(
        phone.load_lyrics(local.file_path).unwrap().lines[0].text,
        "Moved"
    );
    let db = sauce_db::SauceDb::open(settings(&new).db_path).unwrap();
    let stem = db.list_stems(&local_id).unwrap().pop().unwrap();
    assert_eq!(Path::new(&stem.file_path).parent(), Some(dir.as_path()));
    assert!(Path::new(&stem.file_path).is_file());
    assert!(phone
        .import_local_file(stem.file_path, FfiAssetKind::Song)
        .is_err());
    let scan = phone
        .scan_directory(
            new.join("Documents").to_str().unwrap().into(),
            FfiAssetKind::Song,
        )
        .unwrap();
    assert_eq!(scan, FfiScanSummary::default());
    assert_eq!(phone.list_assets(None, None).unwrap().len(), 1);
    assert!(db.get_sync_manifest().unwrap().is_empty());
    let unmanaged = new.join("Documents/Shared");
    wave(&unmanaged.join("personal.wav"));
    let scan = phone
        .scan_directory(unmanaged.to_str().unwrap().into(), FfiAssetKind::Song)
        .unwrap();
    assert_eq!(scan.imported, 1);
    assert!(scan.errors.is_empty());
    assert_eq!(db.get_sync_manifest().unwrap().len(), 1);
    assert_eq!(device_id, phone.start_sync().unwrap());
    sender.stop_sync().unwrap();
    assert_eq!(owner_id, sender.start_sync().unwrap());
    let refreshed = sender
        .refresh_collab_drop_ticket(d.drop_id.clone())
        .unwrap();
    assert_eq!(accept_drop(&phone, &refreshed).track_count, 1);
    assert_eq!(
        phone.sync_collab_drop(d.drop_id).unwrap().bytes_transferred,
        0
    );
}

#[test]
fn startup_repairs_moved_ios_container_before_playback() {
    let temp = tempdir().unwrap();
    let old = temp.path().join("old_container");
    let new = temp.path().join("new_container");
    let settings = |root: &Path| FfiCoreConfig {
        db_path: root
            .join("Library/Application Support/library.db")
            .to_str()
            .unwrap()
            .into(),
        sync_dir: root.join("Documents/Synced").to_str().unwrap().into(),
        ..config(&temp, FfiSyncRole::Receiver)
    };
    fs::create_dir_all(old.join("Library/Application Support")).unwrap();
    let before = {
        let sender =
            SauceCore::with_network(config(&temp, FfiSyncRole::Sender), Network::Loopback).unwrap();
        let phone = SauceCore::with_network(settings(&old), Network::Loopback).unwrap();
        let track = sender
            .import_local_file(wave(&temp.path().join("demo.wav")), FfiAssetKind::Beat)
            .unwrap();
        let id = track.sauce_id;
        let image = image::RgbImage::from_pixel(32, 32, image::Rgb([12, 45, 98]));
        let mut png = Cursor::new(Vec::new());
        image.write_to(&mut png, image::ImageFormat::Png).unwrap();
        sender
            .update_asset_cover_art(id.clone(), png.into_inner())
            .unwrap();
        sender
            .save_asset_lyrics(id.clone(), "[00:00.20]Moved".into(), true)
            .unwrap();
        sender.start_sync().unwrap();
        phone.start_sync().unwrap();
        phone
            .pair_with_ticket(sender.create_pairing_ticket().unwrap())
            .unwrap();
        phone.sync_now().unwrap();
        phone.stop_sync().unwrap();
        sender.stop_sync().unwrap();
        phone.get_asset(id).unwrap().unwrap()
    };
    assert_eq!(before.source, FfiAssetSource::Synced);
    fs::rename(&old, &new).unwrap();
    assert!(!Path::new(&before.file_path).exists());
    assert!(!Path::new(before.lrc_path.as_ref().unwrap()).exists());
    let phone = SauceCore::new(settings(&new)).unwrap();
    let track = phone.get_asset(before.sauce_id.clone()).unwrap().unwrap();
    let root = new.join("Documents/Synced").canonicalize().unwrap();
    let audio = root.join(format!("{}.wav", before.sauce_id));
    assert_eq!(Path::new(&track.file_path), audio);
    assert_eq!(
        track.lrc_path.as_deref(),
        audio.with_extension("lrc").to_str()
    );
    assert_eq!(track.version, before.version);
    assert_eq!(track.blake3_hash, before.blake3_hash);
    assert_eq!(track.updated_at, before.updated_at);
    let path = track.file_path;
    phone.load_track(path.clone(), None).unwrap();
    assert!(phone.read_track_metadata(path.clone()).unwrap().has_cover);
    let art = phone.read_cover_art(path.clone()).unwrap().unwrap();
    image::load_from_memory(&art).unwrap();
    assert_eq!(phone.load_lyrics(path).unwrap().lines[0].text, "Moved");
    drop(phone);
    let db = sauce_db::SauceDb::open(settings(&new).db_path).unwrap();
    let row = db.get_asset(&before.sauce_id).unwrap().unwrap();
    assert_eq!(Path::new(&row.file_path), audio);
    assert_eq!(row.lrc_path, track.lrc_path);
}

#[test]
fn two_cores_pair_pull_audio_and_lyrics_emit_events_and_push_edits() {
    let pc = tempdir().unwrap();
    let mobile = tempdir().unwrap();
    let sender =
        SauceCore::with_network(config(&pc, FfiSyncRole::Sender), Network::Loopback).unwrap();
    let receiver =
        SauceCore::with_network(config(&mobile, FfiSyncRole::Receiver), Network::Loopback).unwrap();
    let path = wave(&pc.path().join("song.wav"));
    let id = sender
        .import_local_file(path, FfiAssetKind::Song)
        .unwrap()
        .sauce_id;
    let timed = "[00:00.20]Line one";
    let original = sender
        .save_asset_lyrics(id.clone(), timed.into(), true)
        .unwrap();
    let sender_id = sender.start_sync().unwrap();
    let receiver_id = receiver.start_sync().unwrap();
    let peer = receiver
        .pair_with_ticket(sender.create_pairing_ticket().unwrap())
        .unwrap();
    assert_eq!(peer.peer_endpoint_id, sender_id);
    assert_eq!(peer.role, FfiSyncRole::Sender);
    assert_eq!(
        sender.list_paired_peers().unwrap()[0].peer_endpoint_id,
        receiver_id
    );
    assert_eq!(receiver.sync_status().paired_peer_count, 1);
    let summary = receiver.sync_now().unwrap();
    assert_eq!((summary.assets_synced, summary.files_transferred), (1, 2));
    let local = receiver.get_asset(id.clone()).unwrap().unwrap();
    assert_eq!(local.source, FfiAssetSource::Synced);
    assert_eq!(local.blake3_hash, original.blake3_hash);
    assert_eq!(local.version, original.version);
    assert_eq!(
        fs::read_to_string(local.lrc_path.as_ref().unwrap()).unwrap(),
        timed
    );
    verify_hash(&local);
    let events = receiver.poll_sync_events();
    assert!(events.iter().any(|e| matches!(e,FfiSyncEvent::PeerConnected{peer_endpoint_id} if peer_endpoint_id==&sender_id)));
    assert!(events
        .iter()
        .any(|e| matches!(e, FfiSyncEvent::ManifestCompared { to_download: 1 })));
    assert!(events.iter().any(|e| matches!(e,FfiSyncEvent::TransferProgress{bytes_done,bytes_total,..} if bytes_done==bytes_total)));
    assert!(events
        .iter()
        .any(|e| matches!(e,FfiSyncEvent::AssetSynced{sauce_id,version:2,..} if sauce_id==&id)));
    assert!(receiver.poll_sync_events().is_empty());
    assert_eq!(receiver.sync_now().unwrap().files_transferred, 0);
    let changed = sender
        .update_asset_metadata(
            id.clone(),
            FfiMetadataPatch {
                title: Some("New title".into()),
                ..Default::default()
            },
        )
        .unwrap();
    let start = Instant::now();
    loop {
        let current = receiver.get_asset(id.clone()).unwrap().unwrap();
        if current.version == changed.version {
            assert_eq!(current.title, "New title");
            assert_eq!(current.file_path, local.file_path);
            verify_hash(&current);
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(8),
            "missing live edit: {:?}",
            receiver.poll_sync_events()
        );
        thread::sleep(Duration::from_millis(20));
    }
    sender.notify_library_changed().unwrap();
    receiver.remove_paired_peer(sender_id).unwrap();
    assert!(receiver.list_paired_peers().unwrap().is_empty());
    assert!(receiver
        .poll_sync_events()
        .iter()
        .any(|e| matches!(e, FfiSyncEvent::PeerDisconnected { .. })));
    receiver.set_sync_enabled(false).unwrap();
    assert!(receiver.sync_now().is_err());
    receiver.stop_sync().unwrap();
    sender.stop_sync().unwrap();
}
