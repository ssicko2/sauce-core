use crate::{Result, SyncError};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use chacha20poly1305::{
    aead::{Aead, Payload},
    KeyInit, XChaCha20Poly1305, XNonce,
};
use iroh::SecretKey;
use sauce_db::SauceDb;
use std::{
    fs,
    io::{ErrorKind, Write},
    path::Path,
    sync::OnceLock,
};
use uuid::Uuid;
use zeroize::Zeroizing;

pub type Key = Zeroizing<[u8; 32]>;
pub fn random_key() -> Result<Key> {
    let mut key = Key::default();
    getrandom::fill(&mut key[..]).map_err(|_| SyncError::Credentials)?;
    Ok(key)
}

pub struct Vault(XChaCha20Poly1305);
impl Vault {
    pub fn seal(&self, label: &str, key: &Key) -> Result<String> {
        let mut nonce = [0u8; 24];
        getrandom::fill(&mut nonce).map_err(|_| SyncError::Credentials)?;
        let ciphertext = self
            .0
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &key[..],
                    aad: label.as_bytes(),
                },
            )
            .map_err(|_| SyncError::Credentials)?;
        Ok(B64.encode([nonce.as_slice(), ciphertext.as_slice()].concat()))
    }
    pub fn open(&self, label: &str, sealed: &str) -> Result<Key> {
        let bytes = B64.decode(sealed).map_err(|_| SyncError::Credentials)?;
        if bytes.len() != 24 + 32 + 16 {
            return Err(SyncError::Credentials);
        }
        let raw = Zeroizing::new(
            self.0
                .decrypt(
                    XNonce::from_slice(&bytes[..24]),
                    Payload {
                        msg: &bytes[24..],
                        aad: label.as_bytes(),
                    },
                )
                .map_err(|_| SyncError::Credentials)?,
        );
        let mut key = Key::default();
        key.copy_from_slice(&raw);
        Ok(key)
    }
}

// The smoke CLI has no OS keystore. Keep its wrapping key separate from
// the SQLite file. Mobile hosts can supply their own keystore-managed key.
fn local_key(db: &SauceDb, create: bool) -> Result<Key> {
    let Some(path) = db.path() else {
        static MEMORY_KEY: OnceLock<Key> = OnceLock::new();
        if MEMORY_KEY.get().is_none() {
            let _ = MEMORY_KEY.set(random_key()?);
        }
        return Ok(MEMORY_KEY.get().unwrap().clone());
    };
    let mut filename = Path::new(path).as_os_str().to_os_string();
    filename.push(".sauce-key");
    let file = Path::new(&filename);
    if create && !file.exists() {
        let mut tmp =
            tempfile::NamedTempFile::new_in(file.parent().ok_or(SyncError::Credentials)?)?;
        tmp.write_all(&random_key()?[..])?;
        tmp.as_file().sync_all()?;
        if let Err(e) = tmp.persist_noclobber(file) {
            if e.error.kind() != ErrorKind::AlreadyExists {
                return Err(e.error.into());
            }
        }
    }
    let metadata = fs::symlink_metadata(file)?;
    if !metadata.is_file() || metadata.len() != 32 {
        return Err(SyncError::Credentials);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o077 != 0 {
            return Err(SyncError::Credentials);
        }
    }
    let bytes = Zeroizing::new(fs::read(file)?);
    let mut key = Key::default();
    if bytes.len() != key.len() {
        return Err(SyncError::Credentials);
    }
    key.copy_from_slice(&bytes);
    Ok(key)
}

pub struct Identity {
    pub vault: Vault,
    pub secret: SecretKey,
    pub id: String,
    pub name: String,
    pub enabled: bool,
}

impl Identity {
    pub fn load(db: &mut SauceDb, name: &str, initial: bool, key: Option<Key>) -> Result<Self> {
        let existing = db.app_value("iroh_secret_key")?;
        let key = match key {
            Some(k) => k,
            None => local_key(db, existing.is_none())?,
        };
        let vault = Vault(XChaCha20Poly1305::new((&*key).into()));
        let (raw, id, name, enabled) = if let Some(enc) = existing {
            let id = db.app_value("device_id")?.ok_or(SyncError::Credentials)?;
            let raw = vault.open(&format!("identity/{id}"), &enc)?;
            let name = db.app_value("device_name")?.ok_or(SyncError::Credentials)?;
            let enabled = db.app_value("sync_enabled")?.as_deref() == Some("true");
            (raw, id, name, enabled)
        } else {
            if !valid_name(name) {
                return Err(SyncError::Invalid("device name"));
            }
            let raw = random_key()?;
            let id = Uuid::new_v4().to_string();
            let enc = vault.seal(&format!("identity/{id}"), &raw)?;
            db.put_app_values(&[
                ("iroh_secret_key", &enc),
                ("device_id", &id),
                ("device_name", name),
                ("sync_enabled", if initial { "true" } else { "false" }),
            ])?;
            (raw, id, name.to_owned(), initial)
        };
        Ok(Self {
            vault,
            secret: SecretKey::from_bytes(&raw),
            id,
            name,
            enabled,
        })
    }
}

pub fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.len() <= 128 && !name.chars().any(char::is_control)
}
