//! Address discovery is separate from authentication. A presence backend can
//! supply new address hints but cannot enroll peers or read pairing secrets.
use crate::{lock, EndpointAddr, Result, Role, SharedDb, SyncError};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PeerTarget {
    pub endpoint_addr: EndpointAddr,
    pub device_name: String,
    pub role: Role,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LocalPresence {
    pub device_id: String,
    pub device_name: String,
    pub role: Role,
    pub endpoint_addr: EndpointAddr,
    pub sync_enabled: bool,
    pub online: bool,
}

/// Implement this trait for Supabase presence and set SyncConfig::discovery.
/// Presence advertises reachability only. Local trust and roles still apply.
#[async_trait]
pub trait DiscoveryProvider: Send + Sync {
    async fn list_target_peers(&self) -> Result<Vec<PeerTarget>>;
    async fn report_presence(&self, state: LocalPresence) -> Result<()>;
}

pub struct DirectPairingProvider {
    db: SharedDb,
}

impl DirectPairingProvider {
    pub fn new(db: SharedDb) -> Self {
        Self { db }
    }
}

#[async_trait]
impl DiscoveryProvider for DirectPairingProvider {
    async fn list_target_peers(&self) -> Result<Vec<PeerTarget>> {
        lock(&self.db)?
            .paired_peers()?
            .into_iter()
            .filter(|p| p.auto_sync)
            .map(|p| {
                let endpoint_addr: EndpointAddr = serde_json::from_str(&p.last_addr_json)?;
                if endpoint_addr.id.to_string() != p.peer_endpoint_id {
                    return Err(SyncError::Unauthorized);
                }
                Ok(PeerTarget {
                    endpoint_addr,
                    device_name: p.device_name,
                    role: Role::parse(&p.role)?,
                })
            })
            .collect()
    }
    async fn report_presence(&self, _: LocalPresence) -> Result<()> {
        Ok(())
    }
}
