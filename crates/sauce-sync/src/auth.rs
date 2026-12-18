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
    #[serde(default)]
    account: bool,
    endpoint_addr: EndpointAddr,
    device_name: String,
    role: Role,
    pair_secret: String,
}

pub(crate) struct Invitation {
    pub account: bool,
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
    pub fn same_credential(&self, other: &Self) -> bool {
        self.credential == other.credential
    }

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

// An account invitation can enroll multiple endpoints during its short TTL.
// Each pair persists a distinct credential, never the reusable invitation.
fn pair_key(key: &Key, issuer: EndpointId, recipient: EndpointId, account: bool) -> Key {
    if !account {
        return key.clone();
    }
    let mut hasher = blake3::Hasher::new_keyed(key);
    hasher
        .update(b"sauce/account-pair/v1")
        .update(issuer.as_bytes())
        .update(recipient.as_bytes());
    Zeroizing::new(*hasher.finalize().as_bytes())
}

impl Inner {
    pub fn ticket(&self, account: bool) -> Result<String> {
        self.check()?;
        if !account && !self.role.sends() {
            return Err(SyncError::Invalid("only senders can issue tickets"));
        }
        let mut pending = lock(&self.invitations)?;
        pending.retain(|_, inv| inv.created.elapsed() < TTL);
        let existing = pending.values().find(|inv| account && inv.account);
        let key = if let Some(inv) = existing {
            inv.key.clone()
        } else {
            if pending.len() >= 64 {
                return Err(SyncError::Invalid("too many pending invitations"));
            }
            let key = random_key()?;
            pending.insert(
                blake3::hash(&key[..]).to_string(),
                Invitation {
                    account,
                    key: key.clone(),
                    created: Instant::now(),
                },
            );
            key
        };
        let ticket = Ticket {
            account,
            endpoint_addr: self.addr(),
            device_name: self.name.clone(),
            role: self.role,
            pair_secret: B64.encode(&key[..]),
        };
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
        if db
            .paired_peer(&peer.peer_endpoint_id)?
            .is_some_and(|p| !p.auto_sync)
        {
            return Err(SyncError::Unauthorized);
        }
        db.save_peer(&peer)?;
        Ok(peer)
    }

    fn authorize(&self, conn: &Connection, h: &Hello) -> Result<(StoredPeer, Key)> {
        self.check()?;
        let id = conn.remote_id();
        if let Some(ticket) = &h.invitation {
            let mut pending = lock(&self.invitations)?;
            let invitation = pending
                .get(ticket)
                .filter(|inv| inv.created.elapsed() < TTL)
                .ok_or(SyncError::Ticket)?;
            if !invitation.account && (!self.role.sends() || !h.role.receives()) {
                return Err(SyncError::Unauthorized);
            }
            let key = pair_key(&invitation.key, self.endpoint.id(), id, invitation.account);
            verify(conn, h, &key)?;
            if !invitation.account {
                pending.remove(ticket);
            }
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
        if raw.len() > 16384 {
            return Err(SyncError::Ticket);
        }
        let encoded = raw.trim().strip_prefix(PREFIX).ok_or(SyncError::Ticket)?;
        let bytes = B64.decode(encoded).map_err(|_| SyncError::Ticket)?;
        let ticket: Ticket = serde_json::from_slice(&bytes).map_err(|_| SyncError::Ticket)?;
        if (!ticket.account && (!ticket.role.sends() || !self.role.receives()))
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
        let id = ticket.endpoint_addr.id;
        let key = pair_key(&key, id, self.endpoint.id(), ticket.account);
        let existing = lock(&self.db)?.paired_peer(&id.to_string())?;
        if let Some(peer) = existing {
            let stored = self.peer_key(&peer, id)?;
            if peer.role == ticket.role.name()
                && blake3::hash(&stored[..]) == blake3::hash(&key[..])
            {
                // A spent invitation can refresh hints only by proving the
                // existing credential on a fresh endpoint-authenticated session.
                let session = self.dial(ticket.endpoint_addr, &peer).await?;
                let refreshed = lock(&self.db)?
                    .paired_peer(&id.to_string())?
                    .ok_or(SyncError::Unauthorized)?;
                return Ok((
                    session,
                    PairedPeer {
                        peer_endpoint_id: refreshed.peer_endpoint_id,
                        device_name: refreshed.device_name,
                        role: ticket.role,
                        auto_sync: refreshed.auto_sync,
                        last_seen_at: refreshed.last_seen_at,
                    },
                ));
            }
        }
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
