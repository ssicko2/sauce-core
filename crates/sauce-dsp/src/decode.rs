use crate::{AudioError::Invalid, Frame, Result};
use std::{fs::File, io::ErrorKind, path::Path};
use symphonia::core::{
    audio::SampleBuffer, codecs::CODEC_TYPE_NULL, errors::Error, formats::FormatOptions,
    io::MediaSourceStream, probe::Hint,
};

/// Always count real decoded frames, even for containers with estimated durations.
pub(crate) fn scan(path: &Path, mut on_frame: impl FnMut(&[f32])) -> Result<(u32, usize)> {
    scan_with_rate(path, |_, frame| {
        on_frame(frame);
        Ok(())
    })
}

pub(crate) fn scan_with_rate(
    path: &Path,
    mut on_frame: impl FnMut(u32, &[f32]) -> Result<()>,
) -> Result<(u32, usize)> {
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|v| v.to_str()) {
        hint.with_extension(ext);
    }
    let stream = MediaSourceStream::new(Box::new(File::open(path)?), Default::default());
    let opts = FormatOptions {
        enable_gapless: true,
        ..Default::default()
    };
    let mut format = symphonia::default::get_probe()
        .format(&hint, stream, &opts, &Default::default())?
        .format;
    let track = format
        .default_track()
        .filter(|t| t.codec_params.codec != CODEC_TYPE_NULL)
        .or_else(|| {
            format
                .tracks()
                .iter()
                .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
        })
        .ok_or(Invalid("Missing audio track"))?;
    let id = track.id;
    let mut decoder =
        symphonia::default::get_codecs().make(&track.codec_params, &Default::default())?;
    let mut rate = 0;
    let mut count = 0;
    let mut buffer: Option<SampleBuffer<f32>> = None;
    loop {
        let packet = match format.next_packet() {
            Ok(p) if p.track_id() == id => p,
            Ok(_) => continue,
            Err(Error::IoError(e)) if e.kind() == ErrorKind::UnexpectedEof => break,
            Err(e) => return Err(e.into()),
        };
        let pcm = decoder.decode(&packet)?;
        let spec = *pcm.spec();
        let channels = spec.channels.count();
        if channels == 0 || !(1..=384000).contains(&spec.rate) || (rate != 0 && rate != spec.rate) {
            return Err(Invalid(
                "Invalid or changing audio sample rate or channel count",
            ));
        }
        rate = spec.rate;
        if buffer
            .as_ref()
            .is_none_or(|b| b.capacity() < pcm.capacity() * channels)
        {
            buffer = Some(SampleBuffer::new(pcm.capacity() as u64, spec));
        }
        let samples = buffer.as_mut().unwrap();
        samples.copy_interleaved_ref(pcm);
        for frame in samples.samples_mut().chunks_exact_mut(channels) {
            for s in &mut *frame {
                if !s.is_finite() {
                    *s = 0.;
                }
            }
            on_frame(rate, frame)?;
            count += 1;
        }
    }
    if count == 0 {
        return Err(Invalid("No decoded audio frames"));
    }
    Ok((rate, count))
}

// Store fixed-size blocks so decoding a long file never reallocates the entire track.
const BLOCK: usize = 16384;

enum Samples {
    I16(Box<[[i16; 2]]>),
    F32(Box<[Frame]>),
}

impl Samples {
    fn pack(block: &[Frame]) -> Self {
        // Most stem WAVs are 16-bit. Compact only when bit-exact round trip is possible.
        let quantize = |s: f32| (s * 32768.) as i16;
        if block
            .iter()
            .flatten()
            .all(|&s| (f32::from(quantize(s)) / 32768.).to_bits() == s.to_bits())
        {
            Self::I16(block.iter().map(|frame| frame.map(quantize)).collect())
        } else {
            Self::F32(block.into())
        }
    }
}

pub(crate) struct Track {
    blocks: Vec<Samples>,
    pub len: usize,
    pub rate: u32,
}

impl Track {
    pub fn open(path: &Path) -> Result<Self> {
        Self::decode(path, None)
    }

    pub fn stem(path: &Path, rate: u32) -> Result<Self> {
        Self::decode(path, Some(rate))
    }

    fn decode(path: &Path, target: Option<u32>) -> Result<Self> {
        let mut blocks = Vec::new();
        let mut block = Vec::with_capacity(BLOCK);
        let mut push = |frame: Frame| {
            block.push(frame);
            if block.len() == BLOCK {
                blocks.push(Samples::pack(&block));
                block.clear();
            }
        };
        let (rate, len) = if let Some(rate) = target {
            let len = crate::stem_source::convert(path, rate, |frame, resampled| {
                // Preserve compact storage when converting PCM16 stems off the audio thread.
                push(if resampled {
                    frame.map(|v| f32::from((v * 32768.).round() as i16) / 32768.)
                } else {
                    frame
                });
                Ok(())
            })?;
            (rate, len)
        } else {
            scan(path, |f| push([f[0], *f.get(1).unwrap_or(&f[0])]))?
        };
        if !block.is_empty() {
            blocks.push(Samples::pack(&block));
        }
        Ok(Self { blocks, len, rate })
    }

    pub fn at(&self, index: usize) -> Frame {
        match &self.blocks[index / BLOCK] {
            Samples::I16(samples) => samples[index % BLOCK].map(|s| f32::from(s) / 32768.),
            Samples::F32(samples) => samples[index % BLOCK],
        }
    }
}
