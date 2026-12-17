//! Host-driven stereo audio processing. Load and attach files off the render thread.
mod decode;
pub mod dsp;
pub mod engine;
pub mod export;
mod stem_source;
pub mod stems;
pub mod time_pitch;
pub mod waveform;

pub use dsp::{DspParams, Frame, StudioDspChain};
pub use engine::{AudioRenderEngine, RegionParams, RenderStatus};
pub use export::{export_mix, export_mix_with_stems};
pub use stem_source::{prepare_stem_source_wav, STEM_RATE};
pub use stems::{StemMixParams, Strip};
pub use time_pitch::{TimePitchParams, TimePitchProcessor};
pub use waveform::{extract_waveform, get_track_waveform, WaveformData};

#[derive(Debug, thiserror::Error)]
pub enum AudioError {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Decode(#[from] symphonia::core::errors::Error),
    #[error(transparent)]
    Wav(#[from] hound::Error),
    #[error("{0}")]
    Invalid(&'static str),
}
pub type Result<T> = std::result::Result<T, AudioError>;
