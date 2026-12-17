use crate::{
    identity::{random_key, valid_name, Key},
    lock, network,
    node::Inner,
    wire::{self, Frame},
    PairedPeer, Result, Role, SyncError, ALPN,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use iroh::{endpoint::Connection, EndpointAddr, EndpointId};
use sauce_db::StoredPeer;
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

const PREFIX: &str = "sauce-pair://";
const TTL: Duration = Duration::from_secs(600);

#[derive(Serialize, Deserialize)]
struct Ticket {
    endpoint_addr: EndpointAddr,
    device_name: String,
    role: Role,
    pair_secret: String,
}

pub(crate) struct Invitation {
    key: Key,
    created: Instant,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Hello {
    protocol_version: u8,
    device_name: String,
    role: Role,
    sync_enabled: bool,
    endpoint_addr: EndpointAddr,
    // A ticket fingerprint selects a pending invitation. Only enrollment supplies it.
    invitation: Option<String>,
    pair_secret_hmac_or_token: String,
}

#[derive(Clone)]
pub(crate) struct Session {
    pub conn: Connection,
    pub role: Role,
    credential: blake3::Hash,
}

impl Session {
    fn new(conn: Connection, peer: &StoredPeer) -> Result<Self> {
        Ok(Self {
            conn,
            role: Role::parse(&peer.role)?,
            credential: blake3::hash(peer.pair_secret.as_bytes()),
        })
    }
    pub fn check(&self, node: &Inner) -> Result<()> {
        node.check()?;
        let peer = lock(&node.db)?
            .paired_peer(&self.conn.remote_id().to_string())?
            .ok_or(SyncError::Unauthorized)?;
        if !peer.auto_sync
            || peer.role != self.role.name()
            || self.credential != blake3::hash(peer.pair_secret.as_bytes())
        {
            return Err(SyncError::Unauthorized);
        }
        Ok(())
    }
}

fn label(id: EndpointId, role: Role) -> String {
    format!("peer/{id}/{}", role.name())
}

impl Inner {
    pub fn ticket(&self) -> Result<String> {
        self.check()?;
        if !self.role.sends() {
            return Err(SyncError::Invalid("only senders can issue tickets"));
        }
        let key = random_key()?;
        let ticket = Ticket {
            endpoint_addr: self.addr(),
            device_name: self.name.clone(),
            role: self.role,
            pair_secret: B64.encode(&key[..]),
        };
        let mut pending = lock(&self.invitations)?;
        pending.retain(|_, inv| inv.created.elapsed() < TTL);
        if pending.len() >= 64 {
            return Err(SyncError::Invalid("too many pending invitations"));
        }
        pending.insert(
            blake3::hash(&key[..]).to_string(),
            Invitation {
                key,
                created: Instant::now(),
            },
        );
        Ok(format!(
            "{PREFIX}{}",
            B64.encode(serde_json::to_vec(&ticket)?)
        ))
    }

    fn hello(&self, conn: &Connection, invitation: Option<String>, key: &Key) -> Result<Hello> {
        self.check()?;
        let mut hello = Hello {
            protocol_version: 1,
            device_name: self.name.clone(),
            role: self.role,
            sync_enabled: true,
            endpoint_addr: self.addr(),
            invitation,
            pair_secret_hmac_or_token: String::new(),
        };
        hello.pair_secret_hmac_or_token = proof(conn, &hello, key)?.to_string();
        Ok(hello)
    }

    fn peer_key(&self, peer: &StoredPeer, id: EndpointId) -> Result<Key> {
        if !peer.auto_sync || peer.peer_endpoint_id != id.to_string() {
            return Err(SyncError::Unauthorized);
        }
        self.vault
            .open(&label(id, Role::parse(&peer.role)?), &peer.pair_secret)
    }

    fn enroll(&self, h: &Hello, key: &Key) -> Result<StoredPeer> {
        let id = h.endpoint_addr.id;
        let peer = StoredPeer {
            peer_endpoint_id: id.to_string(),
            device_name: h.device_name.clone(),
            role: h.role.name().into(),
            pair_secret: self.vault.seal(&label(id, h.role), key)?,
            last_addr_json: serde_json::to_string(&h.endpoint_addr)?,
            last_seen_at: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as i64,
            auto_sync: true,
        };
        let db = lock(&self.db)?;
        self.check()?;
        db.save_peer(&peer)?;
        Ok(peer)
    }

    fn authorize(&self, conn: &Connection, h: &Hello) -> Result<(StoredPeer, Key)> {
        self.check()?;
        let id = conn.remote_id();
        if let Some(ticket) = &h.invitation {
            if !self.role.sends() || !h.role.receives() {
                return Err(SyncError::Unauthorized);
            }
            let mut pending = lock(&self.invitations)?;
            let invitation = pending
                .get(ticket)
                .filter(|inv| inv.created.elapsed() < TTL)
                .ok_or(SyncError::Ticket)?;
            verify(conn, h, &invitation.key)?;
            let key = pending.remove(ticket).unwrap().key;
            drop(pending);
            return Ok((self.enroll(h, &key)?, key));
        }
        let peer = lock(&self.db)?
            .paired_peer(&id.to_string())?
            .ok_or(SyncError::Unauthorized)?;
        let key = self.peer_key(&peer, id)?;
        verify(conn, h, &key)?;
        if h.role.name() != peer.role {
            return Err(SyncError::Unauthorized);
        }
        lock(&self.db)?.touch_peer(
            &peer.peer_endpoint_id,
            &serde_json::to_string(&h.endpoint_addr)?,
        )?;
        Ok((peer, key))
    }

    pub async fn accept_session(&self, conn: Connection) -> Result<Session> {
        let (mut tx, mut rx) = conn.accept_bi().await.map_err(network)?;
        let hello = wire::hello(&mut rx).await?;
        let (peer, key) = match self.authorize(&conn, &hello) {
            Ok(valid) => valid,
            Err(error) => {
                let _ = wire::send(
                    &mut tx,
                    &Frame::Rejected {
                        disabled: matches!(error, SyncError::Disabled),
                    },
                )
                .await;
                let _ = tx.finish();
                let _ = tx.stopped().await;
                return Err(error);
            }
        };
        let response = self.hello(&conn, hello.invitation, &key)?;
        wire::send(&mut tx, &Frame::Hello(response)).await?;
        tx.finish().map_err(network)?;
        Session::new(conn, &peer)
    }

    async fn handshake(
        &self,
        addr: EndpointAddr,
        key: &Key,
        role: Role,
        invitation: Option<String>,
    ) -> Result<(Connection, Hello)> {
        self.check()?;
        let conn = self.endpoint.connect(addr, ALPN).await.map_err(network)?;
        let (mut tx, mut rx) = conn.open_bi().await.map_err(network)?;
        let h = self.hello(&conn, invitation.clone(), key)?;
        wire::send(&mut tx, &Frame::Hello(h)).await?;
        tx.finish().map_err(network)?;
        let response = wire::hello(&mut rx).await?;
        verify(&conn, &response, key)?;
        if response.role != role || response.invitation != invitation {
            return Err(SyncError::Unauthorized);
        }
        self.check()?;
        Ok((conn, response))
    }

    pub async fn dial(&self, addr: EndpointAddr, peer: &StoredPeer) -> Result<Session> {
        let key = self.peer_key(peer, addr.id)?;
        let (conn, h) = self
            .handshake(addr, &key, Role::parse(&peer.role)?, None)
            .await?;
        lock(&self.db)?.touch_peer(
            &peer.peer_endpoint_id,
            &serde_json::to_string(&h.endpoint_addr)?,
        )?;
        Session::new(conn, peer)
    }

    pub async fn redeem(&self, raw: &str) -> Result<(Session, PairedPeer)> {
        self.check()?;
        if !self.role.receives() || raw.len() > 16384 {
            return Err(SyncError::Ticket);
        }
        let encoded = raw.trim().strip_prefix(PREFIX).ok_or(SyncError::Ticket)?;
        let bytes = B64.decode(encoded).map_err(|_| SyncError::Ticket)?;
        let ticket: Ticket = serde_json::from_slice(&bytes).map_err(|_| SyncError::Ticket)?;
        if !ticket.role.sends()
            || ticket.endpoint_addr.id == self.endpoint.id()
            || !valid_name(&ticket.device_name)
        {
            return Err(SyncError::Ticket);
        }
        let decoded = Zeroizing::new(
            B64.decode(ticket.pair_secret)
                .map_err(|_| SyncError::Ticket)?,
        );
        if decoded.len() != 32 {
            return Err(SyncError::Ticket);
        }
        let mut key = Key::default();
        key.copy_from_slice(&decoded);
        let token = blake3::hash(&key[..]).to_string();
        let (conn, h) = self
            .handshake(ticket.endpoint_addr, &key, ticket.role, Some(token))
            .await?;
        let peer = self.enroll(&h, &key)?;
        let session = Session::new(conn, &peer)?;
        Ok((
            session,
            PairedPeer {
                peer_endpoint_id: peer.peer_endpoint_id,
                device_name: peer.device_name,
                role: h.role,
                auto_sync: true,
                last_seen_at: peer.last_seen_at,
            },
        ))
    }
}

// Bind each keyed BLAKE3 proof to this TLS session and the speaking endpoint.
// A proof captured from an earlier connection or reflected by the other side fails.
fn proof(conn: &Connection, h: &Hello, key: &Key) -> Result<blake3::Hash> {
    let mut binding = [0u8; 32];
    conn.export_keying_material(&mut binding, b"EXPORTER-sauce-sync-v1", ALPN)
        .map_err(|_| SyncError::Unauthorized)?;
    let fields = serde_json::to_vec(&(
        h.protocol_version,
        &h.device_name,
        h.role,
        h.sync_enabled,
        &h.endpoint_addr,
        &h.invitation,
    ))?;
    let mut hasher = blake3::Hasher::new_keyed(key);
    hasher.update(&binding).update(&fields);
    Ok(hasher.finalize())
}

fn verify(conn: &Connection, h: &Hello, key: &Key) -> Result<()> {
    if !h.sync_enabled {
        return Err(SyncError::Disabled);
    }
    let actual = blake3::Hash::from_hex(&h.pair_secret_hmac_or_token)
        .map_err(|_| SyncError::Unauthorized)?;
    if h.protocol_version != 1
        || !valid_name(&h.device_name)
        || h.endpoint_addr.id != conn.remote_id()
        || proof(conn, h, key)? != actual
    {
        return Err(SyncError::Unauthorized);
    }
    Ok(())
}
