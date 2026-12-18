use crate::{
    auth::Session,
    install::Install,
    manifest::{self, Offer, Plan, Selection},
    network,
    node::Inner,
    wire::{self, Frame, CHUNK},
    Result, SyncError, SyncEvent, SyncManifestItem, SyncSummary,
};
use iroh::endpoint::{RecvStream, SendStream};
use std::collections::HashMap;
use tokio::{
    fs::File,
    io::{AsyncReadExt, AsyncWriteExt},
};

pub async fn exchange(
    node: &Inner,
    session: &Session,
    push: bool,
    only: Option<String>,
) -> Result<SyncSummary> {
    session.check(node)?;
    let (mut tx, mut rx) = session.conn.open_bi().await.map_err(network)?;
    let summary = if push {
        serve(node, session, &mut tx, &mut rx, only).await?
    } else {
        wire::send(&mut tx, &Frame::List).await?;
        let Frame::Manifest { items } = wire::recv(&mut rx).await? else {
            return Err(SyncError::Invalid("expected manifest"));
        };
        receive(node, session, &mut tx, &mut rx, items).await?
    };
    tx.finish().map_err(network)?;
    Ok(summary)
}

pub async fn incoming(
    node: &Inner,
    session: &Session,
    mut tx: SendStream,
    mut rx: RecvStream,
) -> Result<()> {
    session.check(node)?;
    match wire::recv(&mut rx).await? {
        Frame::List => {
            serve(node, session, &mut tx, &mut rx, None).await?;
        }
        Frame::Manifest { items } => {
            receive(node, session, &mut tx, &mut rx, items).await?;
        }
        _ => return Err(SyncError::Invalid("expected list request or manifest")),
    }
    tx.finish().map_err(network)?;
    Ok(())
}

async fn serve(
    node: &Inner,
    session: &Session,
    tx: &mut SendStream,
    rx: &mut RecvStream,
    only: Option<String>,
) -> Result<SyncSummary> {
    if !node.role.sends() || !session.role.receives() {
        return Err(SyncError::Unauthorized);
    }
    let offers = manifest::build(node, Selection::Personal(only)).await?;
    serve_offers(node, tx, rx, offers, None, |_| session.check(node)).await
}

/// Both protocols only serve the frozen offers. A request never turns into
/// an arbitrary library lookup, even when the caller knows a private ID.
pub(crate) async fn serve_offers(
    node: &Inner,
    tx: &mut SendStream,
    rx: &mut RecvStream,
    offers: Vec<Offer>,
    drop_version: Option<u32>,
    check: impl Fn(Option<&str>) -> Result<()>,
) -> Result<SyncSummary> {
    check(None)?;
    let items = offers.iter().map(|o| o.item.clone()).collect();
    let frame = match drop_version {
        Some(version) => Frame::DropManifest { version, items },
        None => Frame::Manifest { items },
    };
    wire::send(tx, &frame).await?;
    let mut offers: HashMap<_, _> = offers
        .into_iter()
        .map(|o| (o.item.sauce_id.clone(), o))
        .collect();
    let mut summary = SyncSummary {
        peers_synced: 1,
        ..Default::default()
    };
    loop {
        match wire::read_frame(rx, 16384).await? {
            Frame::Done => {
                check(None)?;
                wire::send(tx, &Frame::Complete).await?;
                return Ok(summary);
            }
            Frame::Pull {
                sauce_id,
                version,
                include_stems,
            } => {
                check(Some(&sauce_id))?;
                let offer = offers
                    .remove(&sauce_id)
                    .filter(|o| o.item.version == version)
                    .ok_or(SyncError::Invalid("unoffered asset or revision"))?;
                stream_files(node, tx, &offer, include_stems, &mut summary, || {
                    if drop_version.is_some() {
                        check(Some(&sauce_id))
                    } else {
                        node.check()
                    }
                })
                .await?;
            }
            _ => return Err(SyncError::Invalid("expected pull or done")),
        }
    }
}

async fn stream_files(
    node: &Inner,
    tx: &mut SendStream,
    offer: &Offer,
    include_stems: bool,
    summary: &mut SyncSummary,
    check: impl Fn() -> Result<()>,
) -> Result<()> {
    let item = &offer.item;
    let sizes = std::iter::once(item.audio_size_bytes)
        .chain(item.lrc_size_bytes)
        .chain(
            item.stems
                .iter()
                .filter(|_| include_stems)
                .map(|s| s.size_bytes),
        );
    let total = item.total(include_stems)?;
    let mut done = 0;
    let mut buffer = vec![0; CHUNK];
    for (path, size) in offer.paths.iter().zip(sizes) {
        let mut file = File::open(path).await?;
        let meta = file.metadata().await?;
        if !meta.is_file() || meta.len() != size {
            return Err(SyncError::Invalid("source changed during sync"));
        }
        let mut remaining = size;
        while remaining != 0 {
            node.check()?;
            let n = remaining.min(CHUNK as u64) as usize;
            file.read_exact(&mut buffer[..n]).await?;
            check()?;
            wire::write(tx, &buffer[..n]).await?;
            remaining -= n as u64;
            done += n as u64;
            node.progress(&item.sauce_id, done, total);
        }
        summary.files_transferred += 1;
    }
    summary.assets_synced += 1;
    summary.bytes_transferred += done;
    Ok(())
}

async fn receive(
    node: &Inner,
    session: &Session,
    tx: &mut SendStream,
    rx: &mut RecvStream,
    items: Vec<SyncManifestItem>,
) -> Result<SyncSummary> {
    if !node.role.receives() || !session.role.sends() {
        return Err(SyncError::Unauthorized);
    }
    // Serialize competing offers before diffing. An overlapping manual sync thus
    // sees the revision already committed by a live push, and vice versa.
    let _guard = node.download.lock().await;
    session.check(node)?;
    let plans = manifest::compare(node, items, None).await?;
    node.emit(SyncEvent::ManifestCompared {
        to_download: plans.len(),
    });
    let mut summary = SyncSummary {
        peers_synced: 1,
        ..Default::default()
    };
    for plan in plans {
        session.check(node)?;
        let sauce_id = plan.item.sauce_id.clone();
        let version = plan.item.version;
        let install = download(
            node,
            tx,
            rx,
            &node.dir,
            plan,
            node.include_stems,
            &mut summary,
        )
        .await?;
        let local_path = install.publish(node, session)?;
        node.emit(SyncEvent::AssetSynced {
            sauce_id,
            version,
            local_path,
        });
    }
    finish(tx, rx).await?;
    Ok(summary)
}

pub(crate) async fn download(
    node: &Inner,
    tx: &mut SendStream,
    rx: &mut RecvStream,
    dir: &std::path::Path,
    plan: Plan,
    include_stems: bool,
    summary: &mut SyncSummary,
) -> Result<Install> {
    let mut buffer = vec![0; CHUNK];
    let sauce_id = plan.local_id.clone();
    let version = plan.item.version;
    let remote_id = plan.item.sauce_id.clone();
    let total = plan.item.total(include_stems)?;
    let mut install = Install::new(dir, plan, include_stems)?;
    wire::send(
        tx,
        &Frame::Pull {
            sauce_id: remote_id,
            version,
            include_stems,
        },
    )
    .await?;
    let mut done = 0;
    for part in &mut install.parts {
        let mut file = part.create()?;
        let mut remaining = part.size;
        let mut hasher = blake3::Hasher::new();
        while remaining != 0 {
            node.check()?;
            let n = remaining.min(CHUNK as u64) as usize;
            wire::read(rx, &mut buffer[..n]).await?;
            hasher.update(&buffer[..n]);
            file.write_all(&buffer[..n]).await?;
            remaining -= n as u64;
            done += n as u64;
            node.progress(&sauce_id, done, total);
        }
        file.flush().await?;
        if hasher.finalize().to_string() != part.hash {
            return Err(SyncError::Integrity(sauce_id));
        }
        file.sync_all().await?;
        summary.files_transferred += 1;
    }
    summary.assets_synced += 1;
    summary.bytes_transferred += done;
    Ok(install)
}

pub(crate) async fn finish(tx: &mut SendStream, rx: &mut RecvStream) -> Result<()> {
    wire::send(tx, &Frame::Done).await?;
    if !matches!(wire::recv(rx).await?, Frame::Complete) {
        return Err(SyncError::Invalid("missing completion acknowledgement"));
    }
    Ok(())
}
