//! Two-terminal sync harness. See crates/sauce-sync/README.md.
use sauce_db::{hash_file_blake3, AssetSource, LyricsMode, SauceAsset, SauceDb, Stem};
use sauce_sync::{Network, Role, SharedDb, SyncConfig, SyncEvent, SyncNode};
use std::{
    collections::HashMap,
    env,
    error::Error,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::broadcast::error::RecvError;

type Result<T> = std::result::Result<T, Box<dyn Error + Send + Sync>>;
const USAGE:&str="sync_smoke sender|receiver --db PATH --dir PATH [--ticket sauce-pair://...] [--watch] [--include-stems] [--loopback]";

#[derive(PartialEq)]
struct Stamp(Vec<(PathBuf, u64, SystemTime)>);
type Cache = HashMap<PathBuf, Stamp>;

fn scan(db: &SharedDb, dir: &Path, cache: &mut Cache) -> Result<usize> {
    let rows = db.lock().unwrap().list_assets()?;
    let existing: HashMap<_, _> = rows
        .into_iter()
        .map(|a| (PathBuf::from(&a.file_path), a))
        .collect();
    let mut changes = 0;
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if !entry.file_type()?.is_file() {
            continue;
        }
        let ext = path
            .extension()
            .unwrap_or_default()
            .to_string_lossy()
            .to_ascii_lowercase();
        if !matches!(
            ext.as_str(),
            "wav" | "mp3" | "aac" | "m4a" | "flac" | "aif" | "aiff" | "ogg" | "opus"
        ) {
            continue;
        }
        let lrc = path.with_extension("lrc");
        let stem_dir = path.with_extension("stems");
        let mut stamp = Stamp(Vec::new());
        let mut stems = Vec::new();
        for name in ["vocals", "drums", "bass", "other"] {
            let file = stem_dir.join(format!("{name}.wav"));
            if file.is_file() {
                stems.push((name, file));
            }
        }
        let sidecar = lrc.is_file().then_some(lrc);
        for file in std::iter::once(&path)
            .chain(sidecar.iter())
            .chain(stems.iter().map(|(_, p)| p))
        {
            let meta = fs::metadata(file)?;
            stamp.0.push((file.clone(), meta.len(), meta.modified()?));
        }
        if cache.get(&path) == Some(&stamp) {
            continue;
        }
        let hash = hash_file_blake3(&path)?;
        let mut asset = existing
            .get(&path)
            .cloned()
            .unwrap_or_else(|| SauceAsset::new(path.to_string_lossy(), &hash));
        let lrc_hash = sidecar
            .as_ref()
            .map(hash_file_blake3)
            .transpose()?
            .unwrap_or_default();
        let key = format!("smoke/lrc/{}", asset.sauce_id);
        let mut records = Vec::new();
        for (name, file) in stems {
            records.push(Stem {
                name: name.into(),
                file_path: file.to_string_lossy().into_owned(),
                blake3_hash: hash_file_blake3(file)?,
            });
        }
        records.sort_by(|a, b| a.name.cmp(&b.name));
        let mut db = db.lock().unwrap();
        if !existing.contains_key(&path)
            || asset.blake3_hash != hash
            || db.app_value(&key)?.as_deref().unwrap_or("") != lrc_hash
            || db.list_stems(&asset.sauce_id)? != records
        {
            asset.blake3_hash = hash;
            asset.source = AssetSource::Local;
            if asset.title.is_empty() {
                asset.title = path
                    .file_stem()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned();
            }
            asset.codec = ext.to_ascii_uppercase();
            asset.lrc_path = sidecar.map(|p| p.to_string_lossy().into_owned());
            asset.lyrics_mode = if asset.lrc_path.is_some() {
                LyricsMode::Synced
            } else {
                LyricsMode::None
            };
            asset.file_mtime = stamp.0[0]
                .2
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as i64;
            let saved = db.save_asset_with_stems(&asset, &records)?;
            db.put_app_values(&[(&key, &lrc_hash)])?;
            println!("Indexed {} v{}", saved.title, saved.version);
            changes += 1;
        }
        cache.insert(path, stamp);
    }
    Ok(changes)
}

async fn index(db: SharedDb, dir: PathBuf, mut cache: Cache) -> Result<(Cache, usize)> {
    tokio::task::spawn_blocking(move || {
        let changes = scan(&db, &dir, &mut cache)?;
        Ok((cache, changes))
    })
    .await?
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    let flag = |name: &str| args.iter().any(|a| a == name);
    let value = |name: &str| {
        args.windows(2)
            .find(|a| a[0] == name)
            .map(|p| p[1].as_str())
    };
    let role = match args.first().map(String::as_str) {
        Some("sender") => Role::Sender,
        Some("receiver") => Role::Receiver,
        _ => return Err(USAGE.into()),
    };
    let dir = PathBuf::from(value("--dir").ok_or(USAGE)?);
    let db = Arc::new(Mutex::new(SauceDb::open(value("--db").ok_or(USAGE)?)?));
    if role == Role::Sender && !dir.is_dir() {
        return Err("Select an existing music directory".into());
    }
    let mut config = SyncConfig::new(
        value("--name").unwrap_or(if role == Role::Sender {
            "PC"
        } else {
            "Receiver"
        }),
        role,
        &dir,
    );
    config.include_stems = flag("--include-stems");
    if flag("--loopback") {
        config.network = Network::Loopback;
    }
    let node = SyncNode::start(config, db.clone()).await?;
    let mut events = node.subscribe_events();
    let log = tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(SyncEvent::TransferProgress {
                    sauce_id,
                    bytes_done,
                    bytes_total,
                }) => {
                    if bytes_done == bytes_total || bytes_done % (1024 * 1024) == 0 {
                        println!("{sauce_id} {bytes_done}/{bytes_total} bytes");
                    }
                }
                Ok(e) => println!("{e:?}"),
                Err(RecvError::Lagged(_)) => continue,
                Err(RecvError::Closed) => break,
            }
        }
    });
    let outcome: Result<()> = async {
        if role == Role::Sender {
            let dir = dir.canonicalize()?;
            let (mut cache, initial) = index(db.clone(), dir.clone(), Cache::new()).await?;
            println!("Single-use ticket, valid for 10 minutes");
            println!("{}", node.create_pairing_ticket()?);
            if initial != 0 {
                if let Err(e) = node.notify_library_changed().await {
                    eprintln!("{e}");
                }
            }
            loop {
                tokio::select! {
                    _=tokio::signal::ctrl_c()=>break,
                    _=tokio::time::sleep(Duration::from_secs(2))=>{}
                }
                let (next, changes) = index(db.clone(), dir.clone(), cache).await?;
                cache = next;
                if changes > 0 {
                    match node.notify_library_changed().await {
                        Ok(summary) => println!("{summary:?}"),
                        Err(e) => eprintln!("{e}"),
                    }
                }
            }
        } else {
            if let Some(ticket) = value("--ticket") {
                node.pair_with_ticket(ticket).await?;
            } else if db.lock().unwrap().paired_peers()?.is_empty() {
                return Err("Pair first using --ticket".into());
            }
            let summary = node.sync_now().await?;
            println!("{summary:?}");
            if flag("--watch") {
                tokio::signal::ctrl_c().await?;
            }
        }
        Ok(())
    }
    .await;
    node.shutdown().await;
    log.abort();
    outcome
}
