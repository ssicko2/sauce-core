//! Authenticated direct library replication over iroh QUIC.
mod auth;
mod collab;
pub mod discovery;
mod identity;
mod install;
mod manifest;
pub mod node;
mod transfer;
mod wire;

use sauce_db::SauceDb;
use serde::{Deserialize, Serialize};
use std::sync::{Arc, Mutex, MutexGuard};

pub use collab::{set_collab_peer, CollabSyncResult, COLLAB_ALPN};
pub use discovery::{DirectPairingProvider, DiscoveryProvider, LocalPresence, PeerTarget};
pub use iroh::EndpointAddr;
pub use manifest::{StemManifestItem, SyncManifestItem};
pub use node::{Network, SyncConfig, SyncNode};

pub const ALPN: &[u8] = b"/sauce/sync/1";
pub const EVENT_CAPACITY: usize = 512;
pub type SharedDb = Arc<Mutex<SauceDb>>;
pub type Result<T> = std::result::Result<T, SyncError>;

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error(transparent)]
    Database(#[from] sauce_db::DbError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("QUIC transport: {0}")]
    Transport(String),
    #[error("Timed out waiting for peer")]
    Timeout,
    #[error("Invalid or expired pairing ticket")]
    Ticket,
    #[error("Peer authentication failed")]
    Unauthorized,
    #[error("Could not protect or unlock sync credentials")]
    Credentials,
    #[error("Sync is disabled")]
    Disabled,
    #[error("Node shut down")]
    Closed,
    #[error("Invalid sync request: {0}")]
    Invalid(&'static str),
    #[error("BLAKE3 mismatch for {0}")]
    Integrity(String),
    #[error("Worker stopped: {0}")]
    Worker(String),
}

fn network(e: impl std::fmt::Display) -> SyncError {
    SyncError::Transport(e.to_string())
}
fn lock<T>(mutex: &Mutex<T>) -> Result<MutexGuard<'_, T>> {
    mutex
        .lock()
        .map_err(|_| SyncError::Worker("poisoned lock".into()))
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Role {
    Sender,
    Receiver,
    Bidirectional,
}
impl Role {
    fn sends(self) -> bool {
        self != Self::Receiver
    }
    fn receives(self) -> bool {
        self != Self::Sender
    }
    fn name(self) -> &'static str {
        match self {
            Self::Sender => "Sender",
            Self::Receiver => "Receiver",
            Self::Bidirectional => "Bidirectional",
        }
    }
    pub fn parse(value: &str) -> Result<Self> {
        match value {
            "Sender" => Ok(Self::Sender),
            "Receiver" => Ok(Self::Receiver),
            "Bidirectional" => Ok(Self::Bidirectional),
            _ => Err(SyncError::Unauthorized),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PairedPeer {
    pub peer_endpoint_id: String,
    pub device_name: String,
    pub role: Role,
    pub auto_sync: bool,
    pub last_seen_at: i64,
}

#[derive(Debug, Default, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct SyncSummary {
    pub peers_synced: usize,
    pub peers_failed: usize,
    pub assets_synced: usize,
    pub files_transferred: usize,
    pub bytes_transferred: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum SyncEvent {
    PeerConnected {
        peer_endpoint_id: String,
    },
    ManifestCompared {
        to_download: usize,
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
