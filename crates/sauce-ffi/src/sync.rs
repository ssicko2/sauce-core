use crate::{FfiError, SauceCore};
use sauce_sync::{PairedPeer, Role, SyncConfig, SyncEvent, SyncNode, SyncSummary};
use std::{
    future::Future,
    sync::{Arc, Mutex, MutexGuard},
};
use tokio::{
    runtime::{Builder, Runtime},
    sync::broadcast::{error::TryRecvError, Receiver},
};

bridge_enum!(FfiSyncRole, Role, Sender, Receiver, Bidirectional);

#[derive(uniffi::Record)]
pub struct FfiLocalSyncIdentity {
    pub node_id: String,
    pub pairing_ticket: String,
    pub is_sync_running: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiSyncStatus {
    pub is_running: bool,
    pub sync_enabled: bool,
    pub endpoint_id: Option<String>,
    pub paired_peer_count: u64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiPairedPeer {
    pub peer_endpoint_id: String,
    pub device_name: String,
    pub role: FfiSyncRole,
    pub auto_sync: bool,
    pub last_seen_at: i64,
}
impl From<PairedPeer> for FfiPairedPeer {
    fn from(v: PairedPeer) -> Self {
        Self {
            peer_endpoint_id: v.peer_endpoint_id,
            device_name: v.device_name,
            role: v.role.into(),
            auto_sync: v.auto_sync,
            last_seen_at: v.last_seen_at,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiSyncSummary {
    pub peers_synced: u64,
    pub peers_failed: u64,
    pub assets_synced: u64,
    pub files_transferred: u64,
    pub bytes_transferred: u64,
}
impl From<SyncSummary> for FfiSyncSummary {
    fn from(v: SyncSummary) -> Self {
        Self {
            peers_synced: v.peers_synced as u64,
            peers_failed: v.peers_failed as u64,
            assets_synced: v.assets_synced as u64,
            files_transferred: v.files_transferred as u64,
            bytes_transferred: v.bytes_transferred,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FfiSyncEvent {
    PeerConnected {
        peer_endpoint_id: String,
    },
    ManifestCompared {
        to_download: u64,
    },
    TransferProgress {
        sauce_id: String,
        bytes_done: u64,
        bytes_total: u64,
    },
    AssetSynced {
        sauce_id: String,
        version: i64,
        local_path: String,
    },
    PeerDisconnected {
        peer_endpoint_id: String,
    },
    Error {
        message: String,
    },
}

impl From<SyncEvent> for FfiSyncEvent {
    fn from(e: SyncEvent) -> Self {
        match e {
            SyncEvent::PeerConnected { peer_endpoint_id } => {
                Self::PeerConnected { peer_endpoint_id }
            }
            SyncEvent::ManifestCompared { to_download } => Self::ManifestCompared {
                to_download: to_download as u64,
            },
            SyncEvent::TransferProgress {
                sauce_id,
                bytes_done,
                bytes_total,
            } => Self::TransferProgress {
                sauce_id,
                bytes_done,
                bytes_total,
            },
            SyncEvent::AssetSynced {
                sauce_id,
                version,
                local_path,
            } => Self::AssetSynced {
                sauce_id,
                version,
                local_path,
            },
            SyncEvent::PeerDisconnected { peer_endpoint_id } => {
                Self::PeerDisconnected { peer_endpoint_id }
            }
            SyncEvent::Error { message } => Self::Error { message },
        }
    }
}

#[derive(Default)]
struct State {
    node: Option<Arc<SyncNode>>,
    events: Option<Receiver<SyncEvent>>,
}

pub(crate) struct Service {
    config: SyncConfig,
    runtime: Option<Runtime>,
    state: Mutex<State>,
}

impl Service {
    pub fn new(config: SyncConfig) -> Result<Self, FfiError> {
        let runtime = Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("sauce-sync")
            .enable_all()
            .build()?;
        Ok(Self {
            config,
            runtime: Some(runtime),
            state: Mutex::default(),
        })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
    pub(crate) fn node(&self) -> Result<Arc<SyncNode>, FfiError> {
        self.state().node.clone().ok_or(FfiError::SyncStopped)
    }

    pub(crate) fn shared_dir(&self) -> Option<std::path::PathBuf> {
        sauce_db::library_root(&self.config.sync_dir)
            .join("Shared")
            .canonicalize()
            .ok()
    }

    // Only the calling host worker waits. The owned runtime remains free to
    // service incoming connections while the UI polls events or stops sync.
    pub(crate) fn call<T: Send + 'static>(
        &self,
        op: impl Future<Output = sauce_sync::Result<T>> + Send + 'static,
    ) -> Result<T, FfiError> {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        self.runtime
            .as_ref()
            .ok_or(FfiError::SyncStopped)?
            .spawn(async move {
                let _ = tx.send(op.await);
            });
        Ok(rx.recv().map_err(|_| FfiError::SyncStopped)??)
    }

    pub fn changed(&self, id: Option<String>) {
        if self.config.role == Role::Receiver {
            return;
        }
        let (Some(rt), Ok(node)) = (&self.runtime, self.node()) else {
            return;
        };
        if !node.sync_enabled() {
            return;
        }
        rt.spawn(async move {
            // SyncNode reports per-peer failures through its event stream.
            let _ = if let Some(id) = id {
                node.notify_asset_updated(id).await
            } else {
                node.notify_library_changed().await
            };
        });
    }

    fn stop(&self) -> Result<(), FfiError> {
        let mut state = self.state();
        if let Some(node) = state.node.take() {
            self.call(async move {
                node.shutdown().await;
                Ok(())
            })?;
        }
        Ok(())
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        let _ = self.stop();
        if let Some(rt) = self.runtime.take() {
            rt.shutdown_background();
        }
    }
}

#[uniffi::export]
impl SauceCore {
    /// Account-private. A stopped or disabled node has no live invitation.
    pub fn get_local_sync_identity(&self) -> Result<FfiLocalSyncIdentity, FfiError> {
        let state = self.sync.state();
        let node = state.node.as_deref();
        let node_id = match node {
            Some(n) => n.endpoint_id(),
            None => self.sync.config.local_endpoint_id(&mut *self.database()?)?,
        };
        let pairing_ticket = match node {
            Some(n) if n.sync_enabled() => n.account_pairing_ticket()?,
            _ => String::new(),
        };
        Ok(FfiLocalSyncIdentity {
            node_id,
            pairing_ticket,
            is_sync_running: node.is_some(),
        })
    }

    pub fn start_sync(&self) -> Result<String, FfiError> {
        let mut state = self.sync.state();
        if let Some(node) = &state.node {
            return Ok(node.endpoint_id());
        }
        let mut config = self.sync.config.clone();
        config.sync_enabled =
            self.database()?.app_value("sync_enabled")?.as_deref() != Some("false");
        let node = self.sync.call(SyncNode::start(config, self.db.clone()))?;
        let id = node.endpoint_id();
        state.events = Some(node.subscribe_events());
        state.node = Some(Arc::new(node));
        Ok(id)
    }

    pub fn stop_sync(&self) -> Result<(), FfiError> {
        self.sync.stop()
    }

    pub fn sync_status(&self) -> FfiSyncStatus {
        let state = self.sync.state();
        let db = self.database().ok();
        let node = state.node.as_deref();
        FfiSyncStatus {
            is_running: node.is_some(),
            endpoint_id: node.map(SyncNode::endpoint_id),
            sync_enabled: node.map_or_else(
                || {
                    db.as_ref().is_some_and(|db| {
                        db.app_value("sync_enabled")
                            .is_ok_and(|v| v.as_deref() != Some("false"))
                    })
                },
                SyncNode::sync_enabled,
            ),
            paired_peer_count: db
                .and_then(|db| db.paired_peers().ok())
                .map_or(0, |peers| peers.len() as u64),
        }
    }

    pub fn set_sync_enabled(&self, enabled: bool) -> Result<(), FfiError> {
        let state = self.sync.state();
        if let Some(node) = state.node.clone() {
            self.sync
                .call(async move { node.set_sync_enabled(enabled).await })?;
        } else {
            self.database()?
                .put_app_values(&[("sync_enabled", if enabled { "true" } else { "false" })])?;
        }
        Ok(())
    }

    pub fn create_pairing_ticket(&self) -> Result<String, FfiError> {
        Ok(self.sync.node()?.create_pairing_ticket()?)
    }

    pub fn pair_with_ticket(&self, ticket: String) -> Result<FfiPairedPeer, FfiError> {
        let node = self.sync.node()?;
        Ok(self
            .sync
            .call(async move { node.pair_with_ticket(&ticket).await })?
            .into())
    }

    pub fn list_paired_peers(&self) -> Result<Vec<FfiPairedPeer>, FfiError> {
        self.database()?
            .paired_peers()?
            .into_iter()
            .map(|p| {
                Ok(FfiPairedPeer {
                    peer_endpoint_id: p.peer_endpoint_id,
                    device_name: p.device_name,
                    role: Role::parse(&p.role)?.into(),
                    auto_sync: p.auto_sync,
                    last_seen_at: p.last_seen_at,
                })
            })
            .collect()
    }

    pub fn remove_paired_peer(&self, peer_endpoint_id: String) -> Result<(), FfiError> {
        let state = self.sync.state();
        if let Some(node) = &state.node {
            node.remove_paired_peer(&peer_endpoint_id)?;
        } else {
            self.database()?.remove_peer(&peer_endpoint_id)?;
        }
        Ok(())
    }

    pub fn sync_now(&self) -> Result<FfiSyncSummary, FfiError> {
        let node = self.sync.node()?;
        Ok(self.sync.call(async move { node.sync_now().await })?.into())
    }

    pub fn notify_library_changed(&self) -> Result<(), FfiError> {
        let node = self.sync.node()?;
        self.sync
            .call(async move { node.notify_library_changed().await })?;
        Ok(())
    }

    pub fn poll_sync_events(&self) -> Vec<FfiSyncEvent> {
        let mut state = self.sync.state();
        let mut result = Vec::new();
        if let Some(events) = &mut state.events {
            // Bound one poll even during continuous progress notifications.
            for _ in 0..events.len().min(sauce_sync::EVENT_CAPACITY + 1) {
                match events.try_recv() {
                    Ok(event) => result.push(event.into()),
                    Err(TryRecvError::Lagged(n)) => result.push(FfiSyncEvent::Error {
                        message: format!("Missed {n} sync events. Refresh library state."),
                    }),
                    Err(_) => break,
                }
            }
        }
        result
    }
}
