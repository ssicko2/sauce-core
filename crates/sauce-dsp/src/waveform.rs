use crate::{decode, Result};
use std::path::Path;

#[derive(Clone, Debug, PartialEq, serde::Serialize)]
pub struct WaveformData {
    pub peaks: Vec<f32>,
    pub duration_secs: f64,
}

pub fn extract_waveform(path: impl AsRef<Path>, bins: Option<usize>) -> Result<Vec<f32>> {
    Ok(get_track_waveform(path, bins)?.peaks)
}

/// Bound memory on long tracks by folding adjacent peak blocks as the scan progresses.
pub fn get_track_waveform(path: impl AsRef<Path>, bins: Option<usize>) -> Result<WaveformData> {
    let bins = bins.unwrap_or(240).clamp(1, 8192);
    let mut blocks = Vec::<f32>::with_capacity(bins * 64);
    let mut width = 1;
    let mut index = 0;
    let (rate, count) = decode::scan(path.as_ref(), |channels| {
        if index == width * bins * 64 {
            for i in 0..blocks.len() / 2 {
                blocks[i] = blocks[2 * i].max(blocks[2 * i + 1]);
            }
            blocks.truncate(blocks.len() / 2);
            width *= 2;
        }
        let block = index / width;
        if block == blocks.len() {
            blocks.push(0.);
        }
        for &s in channels {
            blocks[block] = blocks[block].max(s.abs());
        }
        index += 1;
    })?;
    let mut peaks = vec![0f32; bins];
    let max = blocks.iter().copied().fold(0., f32::max);
    if max > 0. {
        for (i, p) in blocks.into_iter().enumerate() {
            let bin = i * width * bins / count;
            peaks[bin] = peaks[bin].max(p / max);
        }
    }
    Ok(WaveformData {
        peaks,
        duration_secs: count as f64 / rate as f64,
    })
}
