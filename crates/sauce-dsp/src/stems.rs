use crate::dsp::Frame;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Strip {
    pub gain: f32,
    pub mute: bool,
    pub solo: bool,
}
impl Default for Strip {
    fn default() -> Self {
        Self {
            gain: 1.,
            mute: false,
            solo: false,
        }
    }
}

#[derive(Default, Clone, Copy, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct StemMixParams {
    pub active: bool,
    pub vocals: Strip,
    pub drums: Strip,
    pub bass: Strip,
    pub other: Strip,
}
impl StemMixParams {
    pub fn clamped(mut self) -> Self {
        for strip in [
            &mut self.vocals,
            &mut self.drums,
            &mut self.bass,
            &mut self.other,
        ] {
            strip.gain = if strip.gain.is_finite() {
                strip.gain.clamp(0., 1.5)
            } else {
                0.
            };
        }
        self
    }
    fn levels(self) -> [f32; 5] {
        let p = self.clamped();
        let strips = [p.vocals, p.drums, p.bass, p.other];
        let solo = strips.iter().any(|s| s.solo);
        let mut out = [0.; 5];
        if !self.active {
            out[4] = 1.;
            return out;
        }
        for (index, s) in strips.iter().enumerate() {
            if !s.mute && (!solo || s.solo) {
                out[index] = s.gain;
            }
        }
        out
    }
}

pub(crate) struct Levels {
    pub peaks: [f32; 4],
    now: [f32; 5],
    target: [f32; 5],
    speed: f32,
}
impl Levels {
    pub fn new(rate: u32, p: StemMixParams, live: bool) -> Self {
        let target = p.levels();
        Self {
            peaks: [0.; 4],
            now: if live {
                StemMixParams::default().levels()
            } else {
                target
            },
            target,
            speed: -(-1. / (rate as f32 * 0.020)).exp_m1(),
        }
    }
    pub fn set(&mut self, p: StemMixParams, playing: bool) {
        self.target = p.levels();
        if !playing {
            self.now = self.target;
        }
    }
    pub fn sum(&mut self, original: Frame, stems: [Frame; 4]) -> Frame {
        for (v, t) in self.now.iter_mut().zip(self.target) {
            let next = *v + (t - *v) * self.speed;
            *v = if next == *v || (next - t).abs() < 1e-6 {
                t
            } else {
                next
            };
        }
        let mut frame = original.map(|x| x * self.now[4]);
        for (i, [l, r]) in stems.into_iter().enumerate() {
            let gain = self.now[i];
            self.peaks[i] = self.peaks[i].max(l.abs().max(r.abs()) * gain);
            frame[0] += l * gain;
            frame[1] += r * gain;
        }
        frame
    }
}
