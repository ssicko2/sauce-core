use crate::{auth::Hello, network, Result, SyncError, SyncManifestItem};
use iroh::endpoint::{RecvStream, SendStream};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use tokio::time::timeout;

pub const CHUNK: usize = 64 * 1024;
const MAX_FRAME: usize = 16 * 1024 * 1024;
const IDLE: Duration = Duration::from_secs(60);

#[derive(Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Frame {
    Hello(Hello),
    Rejected {
        disabled: bool,
    },
    List,
    Manifest {
        items: Vec<SyncManifestItem>,
    },
    DropAuth {
        drop_id: String,
        share_secret: String,
    },
    DropManifest {
        version: u32,
        items: Vec<SyncManifestItem>,
    },
    Pull {
        sauce_id: String,
        version: i64,
        include_stems: bool,
    },
    Done,
    Complete,
}

pub async fn send(stream: &mut SendStream, frame: &Frame) -> Result<()> {
    let bytes = serde_json::to_vec(frame)?;
    if bytes.len() > MAX_FRAME {
        return Err(SyncError::Invalid("control frame too large"));
    }
    write(stream, &(bytes.len() as u32).to_be_bytes()).await?;
    write(stream, &bytes).await
}

pub async fn recv(stream: &mut RecvStream) -> Result<Frame> {
    read_frame(stream, MAX_FRAME).await
}
pub async fn hello(stream: &mut RecvStream) -> Result<Hello> {
    match read_frame(stream, 16384).await? {
        Frame::Hello(h) => Ok(h),
        Frame::Rejected { disabled: true } => Err(SyncError::Disabled),
        _ => Err(SyncError::Unauthorized),
    }
}
pub(crate) async fn read_frame(stream: &mut RecvStream, limit: usize) -> Result<Frame> {
    let mut prefix = [0; 4];
    read(stream, &mut prefix).await?;
    let len = u32::from_be_bytes(prefix) as usize;
    if len == 0 || len > limit {
        return Err(SyncError::Invalid("control frame length"));
    }
    let mut bytes = vec![0; len];
    read(stream, &mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}
pub async fn write(stream: &mut SendStream, bytes: &[u8]) -> Result<()> {
    timeout(IDLE, stream.write_all(bytes))
        .await
        .map_err(|_| SyncError::Timeout)?
        .map_err(network)
}
pub async fn read(stream: &mut RecvStream, bytes: &mut [u8]) -> Result<()> {
    timeout(IDLE, stream.read_exact(bytes))
        .await
        .map_err(|_| SyncError::Timeout)?
        .map_err(network)
}
