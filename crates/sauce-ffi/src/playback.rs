use crate::{invalid, FfiError, SauceCore};
use sauce_dsp::{
    AudioRenderEngine, DspParams, RegionParams, StemMixParams, Strip, TimePitchParams,
};
use std::path::Path;

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiDspParams {
    pub enabled: bool,
    pub eq_gains_db: Vec<f32>,
    pub comp_amount: f32,
    pub comp_threshold_db: Option<f32>,
    pub comp_ratio: Option<f32>,
    pub comp_attack_ms: Option<f32>,
    pub comp_release_ms: Option<f32>,
    pub delay_mix: f32,
    pub delay_time_ms: f32,
    pub delay_feedback: f32,
    pub delay_ping_pong: bool,
    pub reverb_mix: f32,
    pub reverb_room_size: f32,
    pub reverb_damping: f32,
    pub gain_db: f32,
}
impl From<DspParams> for FfiDspParams {
    fn from(v: DspParams) -> Self {
        Self {
            enabled: v.enabled,
            eq_gains_db: v.eq_gains_db.to_vec(),
            comp_amount: v.comp_amount,
            comp_threshold_db: v.comp_threshold_db,
            comp_ratio: v.comp_ratio,
            comp_attack_ms: v.comp_attack_ms,
            comp_release_ms: v.comp_release_ms,
            delay_mix: v.delay_mix,
            delay_time_ms: v.delay_time_ms,
            delay_feedback: v.delay_feedback,
            delay_ping_pong: v.delay_ping_pong,
            reverb_mix: v.reverb_mix,
            reverb_room_size: v.reverb_room_size,
            reverb_damping: v.reverb_damping,
            gain_db: v.gain_db,
        }
    }
}
impl From<FfiDspParams> for DspParams {
    fn from(v: FfiDspParams) -> Self {
        Self {
            enabled: v.enabled,
            eq_gains_db: std::array::from_fn(|i| v.eq_gains_db.get(i).copied().unwrap_or(0.)),
            comp_amount: v.comp_amount,
            comp_threshold_db: v.comp_threshold_db,
            comp_ratio: v.comp_ratio,
            comp_attack_ms: v.comp_attack_ms,
            comp_release_ms: v.comp_release_ms,
            delay_mix: v.delay_mix,
            delay_time_ms: v.delay_time_ms,
            delay_feedback: v.delay_feedback,
            delay_ping_pong: v.delay_ping_pong,
            reverb_mix: v.reverb_mix,
            reverb_room_size: v.reverb_room_size,
            reverb_damping: v.reverb_damping,
            gain_db: v.gain_db,
        }
    }
}
impl Default for FfiDspParams {
    fn default() -> Self {
        DspParams::default().into()
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Copy)]
pub struct FfiTimePitchParams {
    pub pitch_semitones: f32,
    pub tempo: f32,
    pub vinyl_link: bool,
}
impl From<TimePitchParams> for FfiTimePitchParams {
    fn from(v: TimePitchParams) -> Self {
        Self {
            pitch_semitones: v.pitch_semitones,
            tempo: v.tempo,
            vinyl_link: v.vinyl_link,
        }
    }
}
impl From<FfiTimePitchParams> for TimePitchParams {
    fn from(v: FfiTimePitchParams) -> Self {
        Self {
            pitch_semitones: v.pitch_semitones,
            tempo: v.tempo,
            vinyl_link: v.vinyl_link,
        }
    }
}
impl Default for FfiTimePitchParams {
    fn default() -> Self {
        TimePitchParams::default().into()
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Copy)]
pub struct FfiRegionParams {
    pub trim_start_secs: f64,
    pub trim_end_secs: f64,
    pub loop_enabled: bool,
    pub loop_start_secs: f64,
    pub loop_end_secs: f64,
}
impl From<RegionParams> for FfiRegionParams {
    fn from(v: RegionParams) -> Self {
        Self {
            trim_start_secs: v.trim_start_secs,
            trim_end_secs: v.trim_end_secs,
            loop_enabled: v.loop_enabled,
            loop_start_secs: v.loop_start_secs,
            loop_end_secs: v.loop_end_secs,
        }
    }
}
impl From<FfiRegionParams> for RegionParams {
    fn from(v: FfiRegionParams) -> Self {
        Self {
            trim_start_secs: v.trim_start_secs,
            trim_end_secs: v.trim_end_secs,
            loop_enabled: v.loop_enabled,
            loop_start_secs: v.loop_start_secs,
            loop_end_secs: v.loop_end_secs,
        }
    }
}
impl Default for FfiRegionParams {
    fn default() -> Self {
        RegionParams::default().into()
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Copy)]
pub struct FfiStemStrip {
    pub gain: f32,
    pub mute: bool,
    pub solo: bool,
}
impl From<Strip> for FfiStemStrip {
    fn from(v: Strip) -> Self {
        Self {
            gain: v.gain,
            mute: v.mute,
            solo: v.solo,
        }
    }
}
impl From<FfiStemStrip> for Strip {
    fn from(v: FfiStemStrip) -> Self {
        Self {
            gain: v.gain,
            mute: v.mute,
            solo: v.solo,
        }
    }
}
impl Default for FfiStemStrip {
    fn default() -> Self {
        Strip::default().into()
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Copy)]
pub struct FfiStemMixParams {
    pub active: bool,
    pub vocals: FfiStemStrip,
    pub drums: FfiStemStrip,
    pub bass: FfiStemStrip,
    pub other: FfiStemStrip,
}
impl From<StemMixParams> for FfiStemMixParams {
    fn from(v: StemMixParams) -> Self {
        Self {
            active: v.active,
            vocals: v.vocals.into(),
            drums: v.drums.into(),
            bass: v.bass.into(),
            other: v.other.into(),
        }
    }
}
impl From<FfiStemMixParams> for StemMixParams {
    fn from(v: FfiStemMixParams) -> Self {
        Self {
            active: v.active,
            vocals: v.vocals.into(),
            drums: v.drums.into(),
            bass: v.bass.into(),
            other: v.other.into(),
        }
    }
}
impl Default for FfiStemMixParams {
    fn default() -> Self {
        StemMixParams::default().into()
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiStemPaths {
    pub vocals: String,
    pub drums: String,
    pub bass: String,
    pub other: String,
}

impl FfiStemPaths {
    fn paths(&self) -> [&Path; 4] {
        [&self.vocals, &self.drums, &self.bass, &self.other].map(Path::new)
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Default)]
pub struct FfiExportRequest {
    pub audio_path: String,
    pub output_path: String,
    pub stem_paths: Option<FfiStemPaths>,
    pub dsp: FfiDspParams,
    pub time_pitch: FfiTimePitchParams,
    pub region: FfiRegionParams,
    pub stem_mix: FfiStemMixParams,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiPlaybackSnapshot {
    pub is_playing: bool,
    pub position_secs: f64,
    pub duration_secs: f64,
    pub volume: f32,
    pub master_peak_l: f32,
    pub master_peak_r: f32,
    pub comp_gr_db: f32,
    pub stem_peaks: Vec<f32>,
    pub dsp: FfiDspParams,
    pub time_pitch: FfiTimePitchParams,
    pub region: FfiRegionParams,
    pub stem_mix: FfiStemMixParams,
}

pub(crate) struct Player {
    source_path: String,
    engine: Option<AudioRenderEngine>,
    volume: f32,
    dsp: DspParams,
    time_pitch: TimePitchParams,
    region: RegionParams,
    stem_mix: StemMixParams,
    peaks: [f32; 2],
    last: [f32; 2],
    fade_from: [f32; 2],
    fade_remaining: u32,
}

impl Default for Player {
    fn default() -> Self {
        Self {
            source_path: String::new(),
            engine: None,
            volume: 1.,
            dsp: DspParams::default(),
            time_pitch: TimePitchParams::default(),
            region: RegionParams::default(),
            stem_mix: StemMixParams::default(),
            peaks: [0.; 2],
            last: [0.; 2],
            fade_from: [0.; 2],
            fade_remaining: 0,
        }
    }
}

impl Player {
    fn loaded(&mut self) -> Result<&mut AudioRenderEngine, FfiError> {
        self.engine
            .as_mut()
            .ok_or_else(|| invalid("Load a track first"))
    }
    pub fn is_playing(&self) -> bool {
        self.engine
            .as_ref()
            .is_some_and(AudioRenderEngine::is_playing)
    }

    pub fn render(&mut self, out: &mut [f32], rate: u32) -> u32 {
        let Some(engine) = self.engine.as_mut() else {
            return 0;
        };
        if !engine.is_playing() {
            return 0;
        }
        let changed = engine.output_rate() != rate;
        if !engine.set_output_rate(rate) {
            return 0;
        }
        // Bridge discontinuities when switching devices. Start from the last
        // physical sample and fade into the new filter state over two ms.
        let fade_length = rate / 500;
        if changed && engine.position_secs() > 0. {
            self.fade_remaining = fade_length;
            self.fade_from = self.last;
        }
        let count = engine.render_frames(out).frames_rendered;
        self.peaks = [0.; 2];
        for frame in &mut out.as_chunks_mut::<2>().0[..count] {
            if self.fade_remaining != 0 {
                let w = self.fade_remaining as f32 / fade_length as f32;
                for (s, old) in frame.iter_mut().zip(self.fade_from) {
                    *s += (old - *s) * w;
                }
                self.fade_remaining -= 1;
            }
            self.last = *frame;
            for (p, s) in self.peaks.iter_mut().zip(*frame) {
                *p = p.max(s.abs());
            }
        }
        count as u32
    }

    fn snapshot(&self) -> FfiPlaybackSnapshot {
        let engine = self.engine.as_ref();
        let playing = self.is_playing();
        FfiPlaybackSnapshot {
            is_playing: playing,
            position_secs: engine.map_or(0., AudioRenderEngine::position_secs),
            duration_secs: engine.map_or(0., AudioRenderEngine::duration_secs),
            volume: self.volume,
            master_peak_l: if playing { self.peaks[0] } else { 0. },
            master_peak_r: if playing { self.peaks[1] } else { 0. },
            comp_gr_db: engine
                .filter(|_| playing)
                .map_or(0., AudioRenderEngine::comp_gr_db),
            stem_peaks: engine
                .filter(|_| playing)
                .map_or([0.; 4], AudioRenderEngine::stem_peaks)
                .to_vec(),
            dsp: self.dsp.into(),
            time_pitch: self.time_pitch.into(),
            region: self.region.into(),
            stem_mix: self.stem_mix.into(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiStemSourceInfo {
    pub sample_rate: u32,
    pub channels: u16,
    pub total_frames: u64,
    pub duration_secs: f64,
}

#[uniffi::export]
impl SauceCore {
    pub fn prepare_stem_source_wav(
        &self,
        source_path: String,
        output_wav_path: String,
    ) -> Result<FfiStemSourceInfo, FfiError> {
        let total_frames = sauce_dsp::prepare_stem_source_wav(
            Path::new(&source_path),
            Path::new(&output_wav_path),
        )?;
        Ok(FfiStemSourceInfo {
            sample_rate: sauce_dsp::STEM_RATE,
            channels: 2,
            total_frames,
            duration_secs: total_frames as f64 / f64::from(sauce_dsp::STEM_RATE),
        })
    }

    pub fn load_track(
        &self,
        audio_path: String,
        stem_paths: Option<FfiStemPaths>,
    ) -> Result<FfiPlaybackSnapshot, FfiError> {
        // Adding stems to the playing master must not pause, decode the master
        // again or rewind to the position where the user started the split.
        if let Some(paths) = &stem_paths {
            let live_rate = {
                let player = self.audio.control();
                player
                    .engine
                    .as_ref()
                    .filter(|engine| {
                        player.source_path == audio_path
                            && engine.is_playing()
                            && !player.stem_mix.active
                    })
                    .map(AudioRenderEngine::source_rate)
            };
            if let Some(rate) = live_rate {
                let prepared = sauce_dsp::engine::PreparedStems::open(paths.paths(), rate)?;
                let mut player = self.audio.control();
                if player.source_path != audio_path {
                    return Err(invalid("Track changed while loading stems"));
                }
                player.loaded()?.attach_prepared(prepared)?;
                player.stem_mix = StemMixParams {
                    active: true,
                    ..Default::default()
                };
                return Ok(player.snapshot());
            }
        }
        let mut engine = AudioRenderEngine::open(&audio_path, 48000)?;
        if let Some(paths) = &stem_paths {
            engine.attach_stems(paths.paths())?;
        }
        engine.prepare_mobile_rates();
        let mut p = self.audio.control();
        engine.set_volume(p.volume);
        engine.set_dsp_params(p.dsp);
        engine.set_time_pitch_params(p.time_pitch);
        let next = Player {
            source_path: audio_path,
            volume: p.volume,
            dsp: p.dsp,
            time_pitch: p.time_pitch,
            stem_mix: StemMixParams {
                active: stem_paths.is_some(),
                ..Default::default()
            },
            engine: Some(engine),
            ..Default::default()
        };
        let old = std::mem::replace(&mut *p, next);
        let result = p.snapshot();
        drop(p);
        drop(old);
        Ok(result)
    }

    pub fn play(&self) {
        if let Some(engine) = &mut self.audio.control().engine {
            engine.play();
        }
    }
    pub fn pause(&self) {
        if let Some(engine) = &mut self.audio.control().engine {
            engine.pause();
        }
    }
    pub fn seek(&self, position_secs: f64) -> Result<(), FfiError> {
        let mut p = self.audio.control();
        p.loaded()?.seek(position_secs)?;
        p.fade_remaining = 0;
        p.peaks.fill(0.);
        Ok(())
    }
    pub fn set_volume(&self, volume: f32) {
        let mut p = self.audio.control();
        p.volume = if volume.is_finite() {
            volume.clamp(0., 1.)
        } else {
            0.
        };
        if let Some(engine) = &mut p.engine {
            engine.set_volume(volume);
        }
    }
    pub fn set_dsp_params(&self, params: FfiDspParams) {
        let mut p = self.audio.control();
        let dsp = DspParams::from(params).clamped();
        p.dsp = dsp;
        if let Some(engine) = &mut p.engine {
            engine.set_dsp_params(dsp);
        }
    }
    pub fn reset_dsp(&self) {
        self.set_dsp_params(FfiDspParams::default());
    }
    pub fn set_time_pitch_params(&self, params: FfiTimePitchParams) {
        let mut p = self.audio.control();
        let params = TimePitchParams::from(params);
        p.time_pitch = if let Some(engine) = &mut p.engine {
            engine.set_time_pitch_params(params);
            engine.time_pitch_params()
        } else {
            params.resolved(Some(p.time_pitch))
        };
    }
    pub fn set_region_params(&self, params: FfiRegionParams) -> Result<(), FfiError> {
        let mut p = self.audio.control();
        p.loaded()?.set_region_params(params.into())?;
        p.region = params.into();
        Ok(())
    }
    pub fn set_stem_mix_params(&self, params: FfiStemMixParams) -> Result<(), FfiError> {
        let mut p = self.audio.control();
        let mix = StemMixParams::from(params).clamped();
        p.loaded()?.set_stem_mix(mix)?;
        p.stem_mix = mix;
        Ok(())
    }
    pub fn get_playback_snapshot(&self) -> FfiPlaybackSnapshot {
        self.audio.control().snapshot()
    }
    pub fn extract_waveform(&self, audio_path: String, bins: u32) -> Result<Vec<f32>, FfiError> {
        Ok(sauce_dsp::extract_waveform(
            audio_path,
            (bins > 0).then_some(bins as usize),
        )?)
    }
    pub fn export_mix(&self, request: FfiExportRequest) -> Result<String, FfiError> {
        let stems = request
            .stem_paths
            .as_ref()
            .map(|paths| (paths.paths(), request.stem_mix.into()));
        if stems.is_none() && request.stem_mix.active {
            return Err(invalid("Active mix needs four stem paths"));
        }
        sauce_dsp::export_mix_with_stems(
            request.audio_path,
            &request.output_path,
            request.dsp.into(),
            request.time_pitch.into(),
            request.region.into(),
            stems,
        )?;
        Ok(request.output_path)
    }
}
