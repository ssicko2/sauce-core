use crate::{
    auth::{Invitation, Session},
    identity::{Identity, Key, Vault},
    lock, network, transfer, DirectPairingProvider, DiscoveryProvider, LocalPresence, PairedPeer,
    PeerTarget, Result, Role, SharedDb, SyncError, SyncEvent, SyncSummary, ALPN,
};
use iroh::{
    endpoint::{presets, QuicTransportConfig},
    Endpoint, EndpointAddr, EndpointId,
};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::{
    sync::{broadcast, Mutex as AsyncMutex, Semaphore},
    task::JoinSet,
    time::timeout,
};
use tokio_util::{sync::CancellationToken, task::TaskTracker};

pub(crate) const CONNECT: Duration = Duration::from_secs(20);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Network {
    /// iroh DNS address lookup, direct paths, hole punching and relay fallback.
    #[default]
    Internet,
    /// IPv4 loopback only, without relays or public endpoint discovery.
    Loopback,
}

#[derive(Clone)]
pub struct SyncConfig {
    pub device_name: String,
    pub role: Role,
    pub sync_dir: PathBuf,
    pub include_stems: bool,
    /// Initial setting only. Subsequent launches honor the stored toggle.
    pub sync_enabled: bool,
    pub network: Network,
    pub max_asset_bytes: u64,
    pub refresh_interval: Option<Duration>,
    /// Prefer a stable device key supplied by the host keystore.
    pub storage_key: Option<Key>,
    pub discovery: Option<Arc<dyn DiscoveryProvider>>,
}

impl SyncConfig {
    /// Resolve the persisted device ID without binding a socket or enabling sync.
    pub fn local_endpoint_id(&self, db: &mut sauce_db::SauceDb) -> Result<String> {
        let enabled = db
            .app_value("sync_enabled")?
            .map_or(self.sync_enabled, |v| v == "true");
        Ok(
            Identity::load(db, &self.device_name, enabled, self.storage_key.clone())?
                .secret
                .public()
                .to_string(),
        )
    }

    pub fn new(name: impl Into<String>, role: Role, sync_dir: impl Into<PathBuf>) -> Self {
        Self {
            device_name: name.into(),
            role,
            sync_dir: sync_dir.into(),
            include_stems: false,
            sync_enabled: true,
            network: Network::Internet,
            max_asset_bytes: 32 * 1024 * 1024 * 1024,
            refresh_interval: Some(Duration::from_secs(30)),
            storage_key: None,
            discovery: None,
        }
    }
}

pub(crate) struct Inner {
    pub endpoint: Endpoint,
    pub name: String,
    pub role: Role,
    pub dir: PathBuf,
    pub include_stems: bool,
    pub max_asset_bytes: u64,
    pub db: SharedDb,
    pub vault: Vault,
    pub invitations: Mutex<HashMap<String, Invitation>>,
    pub download: AsyncMutex<()>,
    id: String,
    network: Network,
    enabled: AtomicBool,
    provider: Arc<dyn DiscoveryProvider>,
    sessions: Mutex<HashMap<EndpointId, Vec<Session>>>,
    events: broadcast::Sender<SyncEvent>,
    stop: CancellationToken,
    tasks: TaskTracker,
}

pub struct SyncNode {
    pub(crate) inner: Arc<Inner>,
}

impl SyncNode {
    pub async fn start(config: SyncConfig, db: SharedDb) -> Result<Self> {
        if config.refresh_interval == Some(Duration::ZERO) {
            return Err(SyncError::Invalid("zero refresh interval"));
        }
        tokio::fs::create_dir_all(&config.sync_dir).await?;
        let dir = tokio::fs::canonicalize(&config.sync_dir).await?;
        let identity = Identity::load(
            &mut *lock(&db)?,
            &config.device_name,
            config.sync_enabled,
            config.storage_key,
        )?;
        let builder = match config.network {
            Network::Internet => Endpoint::builder(presets::N0),
            Network::Loopback => Endpoint::builder(presets::Minimal)
                .clear_ip_transports()
                .bind_addr("127.0.0.1:0")
                .map_err(network)?,
        };
        let transport = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(10))
            .build();
        let endpoint = builder
            .secret_key(identity.secret)
            .alpns(vec![ALPN.to_vec(), crate::COLLAB_ALPN.to_vec()])
            .transport_config(transport)
            .bind()
            .await
            .map_err(network)?;
        let provider = config
            .discovery
            .unwrap_or_else(|| Arc::new(DirectPairingProvider::new(db.clone())));
        let inner = Arc::new(Inner {
            endpoint,
            name: identity.name,
            role: config.role,
            dir,
            include_stems: config.include_stems,
            max_asset_bytes: config.max_asset_bytes,
            db,
            vault: identity.vault,
            invitations: Mutex::default(),
            download: AsyncMutex::new(()),
            id: identity.id,
            network: config.network,
            enabled: AtomicBool::new(identity.enabled),
            provider,
            sessions: Mutex::default(),
            events: broadcast::channel(crate::EVENT_CAPACITY).0,
            stop: CancellationToken::new(),
            tasks: TaskTracker::new(),
        });
        inner.spawn(inner.clone().listen());
        if config.network == Network::Internet && identity.enabled {
            // An offline relay must not prevent use on a LAN.
            let _ = timeout(Duration::from_secs(4), inner.endpoint.online()).await;
        }
        let node = Self { inner };
        node.inner.report(true).await;
        if let Some(period) = config.refresh_interval {
            node.inner.spawn(node.inner.clone().refresh(period));
        }
        Ok(node)
    }

    pub fn endpoint_id(&self) -> String {
        self.inner.endpoint.id().to_string()
    }
    pub fn device_id(&self) -> String {
        self.inner.id.clone()
    }
    pub fn sync_enabled(&self) -> bool {
        self.inner.enabled.load(Ordering::Acquire)
    }
    pub fn create_pairing_ticket(&self) -> Result<String> {
        self.inner.ticket(false)
    }
    /// Account-only capability. Keep private to the owner's devices.
    pub fn account_pairing_ticket(&self) -> Result<String> {
        self.inner.ticket(true)
    }
    pub async fn pair_with_ticket(&self, ticket: &str) -> Result<PairedPeer> {
        let result = timeout(CONNECT, self.inner.redeem(ticket))
            .await
            .map_err(|_| SyncError::Timeout)?;
        match result {
            Ok((session, peer)) => {
                self.inner.attach(session, true)?;
                Ok(peer)
            }
            Err(e) => {
                self.inner.error(&e);
                Err(e)
            }
        }
    }
    pub async fn accept_pairing_ticket(&self, ticket: &str) -> Result<PairedPeer> {
        self.pair_with_ticket(ticket).await
    }

    pub fn remove_paired_peer(&self, peer_endpoint_id: &str) -> Result<()> {
        let id: EndpointId = peer_endpoint_id
            .parse()
            .map_err(|_| SyncError::Invalid("endpoint ID"))?;
        lock(&self.inner.db)?.remove_peer(&id.to_string())?;
        lock(&self.inner.invitations)?.retain(|_, inv| !inv.account);
        if let Some(sessions) = lock(&self.inner.sessions)?.remove(&id) {
            for session in sessions {
                session.conn.close(0u32.into(), b"unpaired");
            }
            self.inner.emit(SyncEvent::PeerDisconnected {
                peer_endpoint_id: id.to_string(),
            });
        }
        Ok(())
    }
    pub async fn set_sync_enabled(&self, enabled: bool) -> Result<()> {
        if self.inner.stop.is_cancelled() {
            return Err(SyncError::Closed);
        }
        {
            let mut db = lock(&self.inner.db)?;
            db.put_app_values(&[("sync_enabled", if enabled { "true" } else { "false" })])?;
            self.inner.enabled.store(enabled, Ordering::Release);
        }
        if !enabled {
            lock(&self.inner.invitations)?.clear();
            for (id, sessions) in lock(&self.inner.sessions)?.drain() {
                for session in sessions {
                    session.conn.close(0u32.into(), b"sync disabled");
                }
                self.inner.emit(SyncEvent::PeerDisconnected {
                    peer_endpoint_id: id.to_string(),
                });
            }
        }
        self.inner.report(true).await;
        Ok(())
    }

    pub async fn sync_now(&self) -> Result<SyncSummary> {
        self.inner.run(false, None).await
    }
    pub async fn notify_library_changed(&self) -> Result<SyncSummary> {
        self.inner.run(true, None).await
    }
    pub async fn notify_asset_updated(&self, sauce_id: impl Into<String>) -> Result<SyncSummary> {
        self.inner.run(true, Some(sauce_id.into())).await
    }
    pub fn subscribe_events(&self) -> broadcast::Receiver<SyncEvent> {
        self.inner.events.subscribe()
    }

    pub async fn shutdown(&self) {
        self.inner.stop.cancel();
        self.inner.tasks.close();
        self.inner.endpoint.close().await;
        self.inner.tasks.wait().await;
        self.inner.report(false).await;
    }
}

impl Drop for SyncNode {
    fn drop(&mut self) {
        self.inner.stop.cancel();
    }
}

impl Inner {
    pub fn addr(&self) -> EndpointAddr {
        if self.network == Network::Loopback {
            return self.endpoint.bound_sockets().into_iter().fold(
                EndpointAddr::new(self.endpoint.id()),
                EndpointAddr::with_ip_addr,
            );
        }
        self.endpoint.addr()
    }
    pub fn check(&self) -> Result<()> {
        if self.stop.is_cancelled() {
            return Err(SyncError::Closed);
        }
        if !self.enabled.load(Ordering::Acquire) {
            return Err(SyncError::Disabled);
        }
        Ok(())
    }
    pub fn emit(&self, event: SyncEvent) {
        let _ = self.events.send(event);
    }
    pub fn progress(&self, id: &str, done: u64, total: u64) {
        self.emit(SyncEvent::TransferProgress {
            sauce_id: id.into(),
            bytes_done: done,
            bytes_total: total,
        });
    }
    fn error(&self, e: &SyncError) {
        tracing::debug!(error=%e,"sync operation failed");
        self.emit(SyncEvent::Error {
            message: e.to_string(),
        });
    }
    async fn report(&self, online: bool) {
        let state = LocalPresence {
            device_id: self.id.clone(),
            device_name: self.name.clone(),
            role: self.role,
            endpoint_addr: self.addr(),
            sync_enabled: self.enabled.load(Ordering::Acquire),
            online: online && self.enabled.load(Ordering::Acquire),
        };
        if let Err(e) = timeout(CONNECT, self.provider.report_presence(state))
            .await
            .unwrap_or(Err(SyncError::Timeout))
        {
            self.error(&e);
        }
    }

    fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        let stop = self.stop.clone();
        self.tasks.spawn(async move {
            tokio::select! {biased; _=stop.cancelled()=>(), _=task=>()}
        });
    }

    async fn listen(self: Arc<Self>) {
        let slots = Arc::new(Semaphore::new(32));
        while let Some(incoming) = self.endpoint.accept().await {
            let Ok(permit) = slots.clone().try_acquire_owned() else {
                incoming.refuse();
                continue;
            };
            let node = self.clone();
            self.spawn(async move {
                let _permit = permit;
                let result = async {
                    let conn = timeout(CONNECT, incoming)
                        .await
                        .map_err(|_| SyncError::Timeout)?
                        .map_err(network)?;
                    match conn.alpn() {
                        crate::COLLAB_ALPN => crate::collab::serve(&node, conn).await,
                        ALPN => {
                            let session = timeout(CONNECT, node.accept_session(conn))
                                .await
                                .map_err(|_| SyncError::Timeout)??;
                            node.attach(session, false)
                        }
                        _ => Err(SyncError::Unauthorized),
                    }
                }
                .await;
                if let Err(e) = result {
                    node.error(&e);
                }
            });
        }
    }

    fn attach(self: &Arc<Self>, session: Session, pairing_dial: bool) -> Result<()> {
        session.check(self)?;
        let id = session.conn.remote_id();
        {
            let mut sessions = lock(&self.sessions)?;
            self.check()?;
            // Both peers can dial at once. Track every live session so disabling
            // sync closes both directions without losing an in-flight stream.
            let list = sessions.entry(id).or_default();
            // Refreshing a ticket has already authenticated the new hints.
            // Keep an existing connection (and active transfers) if possible.
            // Only the dialer retires a redundant refresh connection.
            if pairing_dial
                && list
                    .iter()
                    .any(|s| s.same_credential(&session) && s.conn.close_reason().is_none())
            {
                session.conn.close(0u32.into(), b"addresses refreshed");
                return Ok(());
            }
            for old in list.iter().filter(|s| !s.same_credential(&session)) {
                old.conn.close(0u32.into(), b"credential replaced");
            }
            if list.is_empty() {
                self.emit(SyncEvent::PeerConnected {
                    peer_endpoint_id: id.to_string(),
                });
            }
            list.push(session.clone());
        }
        self.tasks.spawn(self.clone().serve_session(session));
        Ok(())
    }

    async fn serve_session(self: Arc<Self>, session: Session) {
        let id = session.conn.remote_id();
        let slots = Arc::new(Semaphore::new(8));
        loop {
            let streams = tokio::select! {
                _ = self.stop.cancelled() => break,
                streams = session.conn.accept_bi() => streams
            };
            let Ok((tx, rx)) = streams else {
                break;
            };
            let Ok(permit) = slots.clone().try_acquire_owned() else {
                continue;
            };
            let session = session.clone();
            let node = self.clone();
            self.spawn(async move {
                let _permit = permit;
                if let Err(e) = transfer::incoming(&node, &session, tx, rx).await {
                    node.error(&e);
                }
            });
        }
        if let Ok(mut sessions) = lock(&self.sessions) {
            if let Some(list) = sessions.get_mut(&id) {
                list.retain(|s| s.conn.stable_id() != session.conn.stable_id());
                if list.is_empty() {
                    sessions.remove(&id);
                    self.emit(SyncEvent::PeerDisconnected {
                        peer_endpoint_id: id.to_string(),
                    });
                }
            }
        }
    }

    async fn connect(self: &Arc<Self>, target: PeerTarget) -> Result<Session> {
        self.check()?;
        let id = target.endpoint_addr.id;
        let peer = lock(&self.db)?
            .paired_peer(&id.to_string())?
            .ok_or(SyncError::Unauthorized)?;
        if !peer.auto_sync || peer.role != target.role.name() {
            return Err(SyncError::Unauthorized);
        }
        let current = lock(&self.sessions)?
            .get(&id)
            .and_then(|list| list.iter().rev().find(|s| s.conn.close_reason().is_none()))
            .cloned();
        if let Some(s) = current {
            if s.check(self).is_ok() {
                return Ok(s);
            }
        }
        let session = timeout(CONNECT, self.dial(target.endpoint_addr, &peer))
            .await
            .map_err(|_| SyncError::Timeout)??;
        self.attach(session.clone(), false)?;
        Ok(session)
    }

    async fn run(self: &Arc<Self>, push: bool, only: Option<String>) -> Result<SyncSummary> {
        self.check()?;
        if (push && !self.role.sends()) || (!push && !self.role.receives()) {
            return Err(SyncError::Invalid("operation not allowed by local role"));
        }
        let peers = timeout(CONNECT, self.provider.list_target_peers())
            .await
            .map_err(|_| SyncError::Timeout)??;
        let mut seen = HashSet::new();
        let mut jobs = JoinSet::new();
        for peer in peers {
            if !seen.insert(peer.endpoint_addr.id)
                || (push && !peer.role.receives())
                || (!push && !peer.role.sends())
            {
                continue;
            }
            let node = self.clone();
            let only = only.clone();
            jobs.spawn(async move {
                let session = node.connect(peer).await?;
                transfer::exchange(&node, &session, push, only).await
            });
        }
        let mut total = SyncSummary::default();
        let mut last_error = None;
        while let Some(result) = jobs.join_next().await {
            match result.map_err(|e| SyncError::Worker(e.to_string()))? {
                Ok(summary) => {
                    total.peers_synced += summary.peers_synced;
                    total.assets_synced += summary.assets_synced;
                    total.files_transferred += summary.files_transferred;
                    total.bytes_transferred += summary.bytes_transferred;
                }
                Err(e) => {
                    self.error(&e);
                    total.peers_failed += 1;
                    last_error = Some(e);
                }
            }
        }
        if total.peers_synced == 0 {
            if let Some(e) = last_error {
                return Err(e);
            }
        }
        Ok(total)
    }

    async fn refresh(self: Arc<Self>, period: Duration) {
        loop {
            tokio::time::sleep(period).await;
            self.report(true).await;
            if self.check().is_ok() && self.role.receives() {
                if let Err(e) = self.run(false, None).await {
                    tracing::debug!(error=%e,"background refresh");
                }
            }
        }
    }
}
