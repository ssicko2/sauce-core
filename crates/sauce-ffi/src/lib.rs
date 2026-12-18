//! Mobile control calls run on host worker threads. Only the two audio_rt
//! symbols are intended for an audio callback.
use sauce_db::SauceDb;
use sauce_sync::{Network, SyncConfig};
use std::sync::{Arc, Mutex, MutexGuard};
use zeroize::Zeroizing;

uniffi::setup_scaffolding!();

macro_rules! bridge_enum {
    ($name:ident, $native:ty, $($v:ident),+) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
        pub enum $name { $($v),+ }
        impl From<$native> for $name {
            fn from(value: $native) -> Self {
                match value { $(<$native>::$v => Self::$v),+ }
            }
        }
        impl From<$name> for $native {
            fn from(value: $name) -> Self {
                match value { $($name::$v => Self::$v),+ }
            }
        }
    };
}

pub mod audio_rt;
mod collab;
mod edit;
mod library;
mod playback;
mod sync;

pub use audio_rt::{sauce_rt_is_playing, sauce_rt_render_interleaved};
pub use collab::*;
pub use edit::*;
pub use library::*;
pub use playback::*;
pub use sync::*;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    #[error("{message}")]
    InvalidInput { message: String },
    #[error("Audio: {message}")]
    Audio { message: String },
    #[error("Library: {message}")]
    Database { message: String },
    #[error("File: {message}")]
    Io { message: String },
    #[error("Tags: {message}")]
    Tags { message: String },
    #[error("Lyrics: {message}")]
    Lyrics { message: String },
    #[error("Sync: {message}")]
    Sync { message: String },
    #[error("Sync is stopped")]
    SyncStopped,
    #[error("Asset not found: {sauce_id}")]
    AssetMissing { sauce_id: String },
}
fn invalid(message: &str) -> FfiError {
    FfiError::InvalidInput {
        message: message.to_owned(),
    }
}

macro_rules! map_error {
    ($from:ty, $variant:ident) => {
        impl From<$from> for FfiError {
            fn from(error: $from) -> Self {
                Self::$variant {
                    message: error.to_string(),
                }
            }
        }
    };
}
map_error!(sauce_dsp::AudioError, Audio);
map_error!(sauce_db::DbError, Database);
map_error!(std::io::Error, Io);
map_error!(sauce_tags::TagError, Tags);
map_error!(sauce_tags::fetch::FetchError, Lyrics);
map_error!(sauce_sync::SyncError, Sync);

#[derive(uniffi::Record)]
pub struct FfiCoreConfig {
    pub db_path: String,
    pub sync_dir: String,
    pub device_name: String,
    pub sync_role: FfiSyncRole,
    pub identity_encryption_key: Vec<u8>,
}

#[derive(uniffi::Object)]
pub struct SauceCore {
    audio: audio_rt::Registration,
    sync: sync::Service,
    db: sauce_sync::SharedDb,
}

#[uniffi::export]
impl SauceCore {
    #[uniffi::constructor]
    pub fn new(config: FfiCoreConfig) -> Result<Arc<Self>, FfiError> {
        Self::with_network(config, Network::Internet)
    }

    pub fn render_handle(&self) -> u64 {
        self.audio.id
    }
}

impl SauceCore {
    /// Rust-only transport selection for deterministic offline integration tests.
    pub fn with_network(config: FfiCoreConfig, network: Network) -> Result<Arc<Self>, FfiError> {
        let bytes = Zeroizing::new(config.identity_encryption_key);
        if bytes.len() != 32 {
            return Err(invalid("identity_encryption_key must be 32 bytes"));
        }
        let mut key = Zeroizing::new([0; 32]);
        key.copy_from_slice(&bytes);
        let mut settings =
            SyncConfig::new(config.device_name, config.sync_role.into(), config.sync_dir);
        settings.network = network;
        settings.storage_key = Some(key);
        let path = std::path::Path::new(&config.db_path);
        let mut db = SauceDb::open(path)?;
        if let Some(support) = path.parent() {
            db.relocate_asset_paths(&settings.sync_dir, support)?;
        }
        let db = Arc::new(Mutex::new(db));
        Ok(Arc::new(Self {
            audio: audio_rt::Registration::new(),
            sync: sync::Service::new(settings)?,
            db,
        }))
    }

    fn database(&self) -> Result<MutexGuard<'_, SauceDb>, FfiError> {
        self.db.lock().map_err(|_| FfiError::Database {
            message: "Database unavailable".into(),
        })
    }
}
