use crate::{
    decode::Track, AudioError::Invalid, AudioRenderEngine, DspParams, RegionParams, Result,
    StemMixParams, TimePitchParams,
};
use std::{io::BufWriter, path::Path};

/// Bounce one pass at the source rate, ignoring the playback loop and device volume.
pub fn export_mix(
    input: impl AsRef<Path>,
    output: impl AsRef<Path>,
    dsp: DspParams,
    time_pitch: TimePitchParams,
    region: RegionParams,
) -> Result<()> {
    export_mix_with_stems(input, output, dsp, time_pitch, region, None)
}

pub fn export_mix_with_stems(
    input: impl AsRef<Path>,
    output: impl AsRef<Path>,
    dsp: DspParams,
    time_pitch: TimePitchParams,
    mut region: RegionParams,
    stems: Option<([&Path; 4], StemMixParams)>,
) -> Result<()> {
    let (input, output) = (input.as_ref(), output.as_ref());
    if !output
        .extension()
        .is_some_and(|s| s.eq_ignore_ascii_case("wav"))
    {
        return Err(Invalid("Output must be a .wav file"));
    }
    if output.exists() {
        let destination = output.canonicalize()?;
        for source in std::iter::once(input).chain(stems.into_iter().flat_map(|(paths, _)| paths)) {
            if source.canonicalize()? == destination {
                return Err(Invalid("Cannot overwrite a source file"));
            }
        }
    }
    region.loop_enabled = false;
    let track = Track::open(input)?;
    let rate = track.rate;
    let mut engine = AudioRenderEngine::from_track(track, rate)?;
    engine.set_region_params(region)?;
    engine.set_time_pitch_params(time_pitch);
    engine.set_dsp_params(dsp);
    if let Some((paths, mix)) = stems {
        engine.attach_stems(paths)?;
        engine.set_stem_mix(mix)?;
    }
    engine.play();
    let mut file = tempfile::Builder::new()
        .prefix(".saucemix-")
        .suffix(".part")
        .tempfile_in(output.parent().ok_or(Invalid("Missing destination"))?)?;
    let spec = hound::WavSpec {
        channels: 2,
        sample_rate: rate,
        bits_per_sample: 24,
        sample_format: hound::SampleFormat::Int,
    };
    let mut writer = hound::WavWriter::new(BufWriter::new(file.as_file_mut()), spec)?;
    let fade = (rate as usize / 200).max(1);
    let mut tail = std::collections::VecDeque::with_capacity(fade + 1);
    let mut count = 0u64;
    let mut buf = [0.; 2048];
    let mut write = |samples: [f32; 2], gain: f32| -> Result<()> {
        for s in samples {
            writer.write_sample(((s * gain).clamp(-1., 1.) * 8388607.).round() as i32)?;
        }
        Ok(())
    };
    while engine.is_playing() {
        let rendered = engine.render_frames(&mut buf);
        for &[l, r] in &buf.as_chunks::<2>().0[..rendered.frames_rendered] {
            let gain = (count as f32 / fade as f32).min(1.);
            tail.push_back([l * gain, r * gain]);
            if tail.len() > fade {
                write(tail.pop_front().unwrap(), 1.)?;
            }
            count += 1;
            if count * 6 + 68 > u32::MAX as u64 {
                return Err(Invalid("Mix exceeds RIFF size limit"));
            }
        }
    }
    if count == 0 {
        return Err(Invalid("Empty mix"));
    }
    while let Some(frame) = tail.pop_front() {
        write(frame, tail.len() as f32 / fade as f32)?;
    }
    writer.finalize()?;
    file.as_file().sync_all()?;
    file.persist(output).map_err(|e| e.error)?;
    Ok(())
}
