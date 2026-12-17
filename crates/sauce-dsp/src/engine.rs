use crate::{
    decode::Track, stems::Levels, AudioError::Invalid, DspParams, Frame, Result, StemMixParams,
    StudioDspChain, TimePitchParams, TimePitchProcessor,
};
use serde::{Deserialize, Serialize};
use std::path::Path;

/// Seconds in the original file. Endpoints are exclusive. Zero end means the enclosing end.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct RegionParams {
    pub trim_start_secs: f64,
    pub trim_end_secs: f64,
    pub loop_enabled: bool,
    pub loop_start_secs: f64,
    pub loop_end_secs: f64,
}

impl RegionParams {
    pub fn full(duration: f64) -> Self {
        Self {
            trim_end_secs: duration,
            loop_end_secs: duration,
            ..Default::default()
        }
    }

    fn bounds(&self, track: &Track) -> Result<(usize, usize)> {
        let sample = |t: f64| -> Result<usize> {
            if !t.is_finite() {
                return Err(Invalid("Non-finite region boundary"));
            }
            Ok((t * track.rate as f64).round() as usize)
        };
        let end = |t, limit| {
            if t == 0. {
                Ok(limit)
            } else {
                sample(t).map(|s| s.min(limit))
            }
        };
        let mut a = sample(self.trim_start_secs)?;
        let mut b = end(self.trim_end_secs, track.len)?;
        if self.loop_enabled {
            a = a.max(sample(self.loop_start_secs)?);
            b = end(self.loop_end_secs, b)?;
        }
        if b <= a {
            return Err(Invalid("Empty playback region"));
        }
        Ok((a, b))
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RenderStatus {
    pub frames_rendered: usize,
    pub position_secs: f64,
    pub is_playing: bool,
    pub ended: bool,
}

// A continuous view of the region allows WSOLA and interpolation to read
// across any number of wraps, independently of the audible playback cursor.
struct Segment {
    track: Track,
    stems: Option<[Track; 4]>,
    levels: Levels,
    start: usize,
    end: usize,
    index: usize,
    looping: bool,
    wrapped: bool,
    fade: usize,
}
impl Segment {
    fn samples(&self, i: usize) -> [Frame; 5] {
        let mut frames = [[0.; 2]; 5];
        frames[4] = self.track.at(i);
        if let Some(stems) = &self.stems {
            for (dest, stem) in frames.iter_mut().zip(stems) {
                if i < stem.len {
                    *dest = stem.at(i);
                }
            }
        }
        frames
    }
}
impl Iterator for Segment {
    type Item = Frame;
    fn next(&mut self) -> Option<Frame> {
        if self.index == self.end {
            if !self.looping {
                return None;
            }
            self.index = self.start;
            self.wrapped = true;
        }
        let offset = self.index - self.start;
        let mut frames = self.samples(self.index);
        if self.wrapped && offset < self.fade {
            // Reflect the outgoing tail over the splice without shortening the beat.
            let weight =
                0.5 - 0.5 * (std::f32::consts::PI * offset as f32 / self.fade as f32).cos();
            for (frame, tail) in frames.iter_mut().zip(self.samples(self.end - 1 - offset)) {
                for (x, y) in frame.iter_mut().zip(tail) {
                    *x = y + weight * (*x - y);
                }
            }
        }
        self.index += 1;
        let [v, d, b, o, dry] = frames;
        Some(if self.stems.is_some() {
            self.levels.sum(dry, [v, d, b, o])
        } else {
            dry
        })
    }
}

/// Prepare the files without holding a live player's control lock.
pub struct PreparedStems([Track; 4]);

impl PreparedStems {
    pub fn open<P: AsRef<Path>>(paths: [P; 4], rate: u32) -> Result<Self> {
        if !(8000..=384000).contains(&rate) {
            return Err(Invalid("Invalid stem sample rate"));
        }
        let [vocals, drums, bass, other] = paths;
        let load = |p: P| Track::stem(p.as_ref(), rate);
        let stems = [load(vocals)?, load(drums)?, load(bass)?, load(other)?];
        if stems.iter().any(|s| s.len != stems[0].len) {
            return Err(Invalid("Stems must share a duration"));
        }
        Ok(Self(stems))
    }
}

/// Owns decoded stereo PCM. Opening and stem attachment do file I/O. Pulls
/// use only resident samples and a bounded processing history.
pub struct AudioRenderEngine {
    processor: TimePitchProcessor<Segment>,
    dsp: StudioDspChain,
    params: TimePitchParams,
    origin: usize,
    playing: bool,
    volume: f32,
    output_rate: u32,
}

impl AudioRenderEngine {
    pub fn open(path: impl AsRef<Path>, output_rate: u32) -> Result<Self> {
        Self::from_track(Track::open(path.as_ref())?, output_rate)
    }
    pub(crate) fn from_track(track: Track, output_rate: u32) -> Result<Self> {
        if !(8000..=384000).contains(&output_rate) {
            return Err(Invalid("Unsupported output sample rate"));
        }
        let rate = track.rate;
        let segment = Segment {
            end: track.len,
            track,
            index: 0,
            start: 0,
            looping: false,
            wrapped: false,
            fade: 0,
            stems: None,
            levels: Levels::new(rate, StemMixParams::default(), false),
        };
        let params = TimePitchParams::default();
        Ok(Self {
            processor: TimePitchProcessor::new(segment, rate, output_rate, params),
            dsp: StudioDspChain::new(output_rate, DspParams::default()),
            params,
            origin: 0,
            playing: false,
            volume: 1.,
            output_rate,
        })
    }

    pub fn source_rate(&self) -> u32 {
        self.processor.input().track.rate
    }
    pub fn output_rate(&self) -> u32 {
        self.output_rate
    }
    /// Reserve all delay lines off the audio thread, before starting playback.
    pub fn prepare_mobile_rates(&mut self) {
        self.dsp.prepare_rates(384000);
    }

    /// Change the device rate in place, keeping the source clock and WSOLA
    /// history. Returns false for an invalid or unprepared rate.
    pub fn set_output_rate(&mut self, rate: u32) -> bool {
        if rate == self.output_rate {
            return true;
        }
        if !(8000..=384000).contains(&rate) || !self.dsp.change_rate(rate) {
            return false;
        }
        self.processor.change_rate(rate);
        self.output_rate = rate;
        true
    }

    pub fn time_pitch_params(&self) -> TimePitchParams {
        self.params
    }

    /// Post-fader peaks at the source mixer, before time stretching.
    pub fn stem_peaks(&self) -> [f32; 4] {
        self.processor.input().levels.peaks
    }
    pub fn duration_secs(&self) -> f64 {
        self.processor.input().track.len as f64 / self.source_rate() as f64
    }

    fn cursor(&self) -> f64 {
        let input = self.processor.input();
        let pos = self.origin as f64 + self.processor.position_frames();
        if input.looping && pos >= input.end as f64 {
            input.start as f64 + (pos - input.end as f64) % (input.end - input.start) as f64
        } else {
            pos.min(input.end as f64)
        }
    }
    pub fn position_secs(&self) -> f64 {
        self.cursor() / self.source_rate() as f64
    }
    pub fn is_playing(&self) -> bool {
        self.playing
    }
    fn ended(&self) -> bool {
        let input = self.processor.input();
        !input.looping && self.cursor() >= input.end as f64
    }
    pub fn play(&mut self) {
        if self.ended() {
            self.reposition(self.processor.input().start as f64);
        }
        self.playing = true;
    }
    pub fn pause(&mut self) {
        self.playing = false;
    }

    fn reposition(&mut self, pos: f64) {
        let input = self.processor.input_mut();
        let mut pos = pos.clamp(input.start as f64, input.end as f64);
        if input.looping && pos >= input.end as f64 {
            pos = input.start as f64;
        }
        self.origin = pos as usize;
        input.index = self.origin;
        input.wrapped = false;
        self.processor.reset(self.params, pos.fract());
        self.dsp.reset_buffers();
    }
    /// Seek to the nearest source sample without changing paused state.
    pub fn seek(&mut self, position_secs: f64) -> Result<()> {
        if !position_secs.is_finite() {
            return Err(Invalid("Non-finite seek"));
        }
        self.reposition((position_secs * self.source_rate() as f64).round());
        Ok(())
    }
    pub fn set_volume(&mut self, volume: f32) {
        self.volume = if volume.is_finite() {
            volume.clamp(0., 1.)
        } else {
            0.
        };
    }
    pub fn set_dsp_params(&mut self, params: DspParams) {
        self.dsp.set_params(params);
        if !self.playing {
            self.dsp.reset_buffers();
        }
    }
    pub fn comp_gr_db(&self) -> f32 {
        self.dsp.comp_gr_db()
    }
    pub fn set_time_pitch_params(&mut self, params: TimePitchParams) {
        self.params = params.resolved(Some(self.params));
        if self.playing {
            self.processor.set_params(self.params);
        } else {
            self.reposition(self.cursor());
        }
    }
    pub fn set_region_params(&mut self, params: RegionParams) -> Result<()> {
        let cursor = self.cursor();
        let input = self.processor.input_mut();
        let (start, end) = params.bounds(&input.track)?;
        input.start = start;
        input.end = end;
        input.looping = params.loop_enabled;
        input.fade = (input.track.rate as usize / 200).min((end - start) / 2);
        self.reposition(if cursor >= end as f64 {
            start as f64
        } else {
            cursor
        });
        Ok(())
    }

    /// Align stems to the source clock off-thread, in vocals, drums, bass, other order.
    pub fn attach_stems<P: AsRef<Path>>(&mut self, paths: [P; 4]) -> Result<()> {
        self.attach_prepared(PreparedStems::open(paths, self.source_rate())?)
    }

    pub fn attach_prepared(&mut self, PreparedStems(stems): PreparedStems) -> Result<()> {
        if stems[0].rate != self.source_rate() {
            return Err(Invalid("Stems prepared for a different source clock"));
        }
        let levels = Levels::new(
            self.source_rate(),
            StemMixParams {
                active: true,
                ..Default::default()
            },
            self.playing,
        );
        let input = self.processor.input_mut();
        input.stems = Some(stems);
        input.levels = levels;
        // Keep already-rendered lookahead and crossfade from dry on the next pull.
        if !self.playing {
            self.reposition(self.cursor());
        }
        Ok(())
    }
    pub fn set_stem_mix(&mut self, mix: StemMixParams) -> Result<()> {
        let input = self.processor.input_mut();
        if mix.active && input.stems.is_none() {
            return Err(Invalid("No stems attached"));
        }
        input.levels.set(mix, self.playing);
        if !self.playing {
            self.reposition(self.cursor());
        }
        Ok(())
    }
    pub fn detach_stems(&mut self) {
        self.processor.input_mut().stems = None;
        self.reposition(self.cursor());
    }

    /// Fill stereo LRLR samples. Silence pads paused, incomplete and post-EOF frames.
    pub fn render_frames(&mut self, out_interleaved: &mut [f32]) -> RenderStatus {
        self.processor.input_mut().levels.peaks.fill(0.);
        out_interleaved.fill(0.);
        let mut frames_rendered = 0;
        if self.playing {
            for frame in out_interleaved.as_chunks_mut::<2>().0 {
                let Some(samples) = self.processor.next() else {
                    break;
                };
                *frame = self.dsp.process(samples).map(|v| v * self.volume);
                frames_rendered += 1;
            }
        }
        let ended = self.ended();
        if ended {
            self.playing = false;
        }
        RenderStatus {
            frames_rendered,
            is_playing: self.playing,
            ended,
            position_secs: self.position_secs(),
        }
    }
}
