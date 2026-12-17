use crate::{decode::scan_with_rate, AudioError::Invalid, Frame, Result};
use std::{f64::consts::PI, io::BufWriter, path::Path};

pub const STEM_RATE: u32 = 44_100;
const TAPS: usize = 48;
const PHASES: usize = 512;

// Symmetric low-pass FIR. The integer output clock never accumulates fractional
// drift. Only the tap history and half a filter of look-ahead are retained.
struct Converter {
    table: Vec<[f32; TAPS]>,
    history: [Frame; TAPS],
    received: u64,
    produced: u64,
    input: u64,
    output: u64,
}

impl Converter {
    fn new(input: u32, output: u32, first: Frame) -> Self {
        let cutoff = (output as f64 / input as f64).min(1.) * 0.96;
        let table = (0..=PHASES)
            .map(|phase| {
                let taps: [f64; TAPS] = std::array::from_fn(|i| {
                    let x = i as f64 - (TAPS / 2 - 1) as f64 - phase as f64 / PHASES as f64;
                    let sinc = if x == 0. {
                        cutoff
                    } else {
                        (PI * cutoff * x).sin() / (PI * x)
                    };
                    sinc * (0.5 + 0.5 * (2. * PI * x / TAPS as f64).cos())
                });
                let norm = taps.iter().sum::<f64>();
                taps.map(|v| (v / norm) as f32)
            })
            .collect();
        Self {
            table,
            history: [first; TAPS],
            received: 0,
            produced: 0,
            input: input.into(),
            output: output.into(),
        }
    }

    fn push(
        &mut self,
        frame: Frame,
        limit: u64,
        emit: &mut impl FnMut(Frame, bool) -> Result<()>,
    ) -> Result<()> {
        self.history[self.received as usize % TAPS] = frame;
        self.received += 1;
        while self.produced < limit {
            let time = self.produced * self.input;
            if time / self.output + (TAPS / 2) as u64 >= self.received {
                break;
            }
            let phase = ((time % self.output) * PHASES as u64 + self.output / 2) / self.output;
            let mut out = [0.; 2];
            let start = self.received as usize % TAPS;
            for (i, &weight) in self.table[phase as usize].iter().enumerate() {
                let [l, r] = self.history[(start + i) % TAPS];
                out[0] += l * weight;
                out[1] += r * weight;
            }
            emit(out, true)?;
            self.produced += 1;
        }
        Ok(())
    }
}

pub(crate) fn convert(
    path: &Path,
    rate: u32,
    mut emit: impl FnMut(Frame, bool) -> Result<()>,
) -> Result<usize> {
    let mut converter = None;
    let mut last = [0.; 2];
    let (_, count) = scan_with_rate(path, |source, samples| {
        let frame = match samples {
            [mono] => [*mono; 2],
            [l, r] => [*l, *r],
            surround => {
                let mut stereo = [surround[0], surround[1]];
                // Fold the shared center into both sides, then alternate rear channels.
                stereo[0] += surround[2] * 0.707_106_77;
                stereo[1] += surround[2] * 0.707_106_77;
                for (i, v) in surround[3..].iter().enumerate() {
                    stereo[i % 2] += v * 0.5;
                }
                stereo.map(|s| s / (1.707_106_8 + (surround.len() - 3).div_ceil(2) as f32 * 0.5))
            }
        };
        if source == rate {
            return emit(frame, false);
        }
        last = frame;
        converter
            .get_or_insert_with(|| Converter::new(source, rate, frame))
            .push(frame, u64::MAX, &mut emit)
    })?;
    let Some(mut c) = converter else {
        return Ok(count);
    };
    let length = (c.received * c.output + c.input / 2) / c.input;
    if length == 0 {
        return Err(Invalid("Empty resampled audio"));
    }
    while c.produced < length {
        c.push(last, length, &mut emit)?;
    }
    Ok(length as usize)
}

/// Stream model-ready stereo PCM to a sibling temporary file and return its exact frame count.
pub fn prepare_stem_source_wav(source: &Path, output: &Path) -> Result<u64> {
    if output.exists() && source.canonicalize()? == output.canonicalize()? {
        return Err(Invalid("Cannot overwrite the stem source"));
    }
    let mut file = tempfile::Builder::new()
        .prefix(".stem-")
        .suffix(".part")
        .tempfile_in(output.parent().ok_or(Invalid("Missing destination"))?)?;
    let spec = hound::WavSpec {
        channels: 2,
        sample_rate: STEM_RATE,
        bits_per_sample: 32,
        sample_format: hound::SampleFormat::Float,
    };
    let mut writer = hound::WavWriter::new(BufWriter::new(file.as_file_mut()), spec)?;
    let mut written = 0u64;
    convert(source, STEM_RATE, |frame, _| {
        if written >= (u32::MAX as u64 - 68) / 8 {
            return Err(Invalid("Track exceeds the WAV size limit"));
        }
        for sample in frame {
            writer.write_sample(if sample.is_finite() {
                sample.clamp(-1., 1.)
            } else {
                0.
            })?;
        }
        written += 1;
        Ok(())
    })?;
    writer.finalize()?;
    file.as_file().sync_all()?;
    file.persist(output).map_err(|e| e.error)?;
    Ok(written)
}
