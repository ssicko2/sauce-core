//! Source-clocked stereo WSOLA followed by rate conversion.
use crate::dsp::Frame;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

#[derive(Clone, Copy, Debug, PartialEq, Deserialize, Serialize)]
#[serde(default)]
pub struct TimePitchParams {
    pub pitch_semitones: f32,
    pub tempo: f32,
    pub vinyl_link: bool,
}
impl Default for TimePitchParams {
    fn default() -> Self {
        Self {
            pitch_semitones: 0.,
            tempo: 1.,
            vinyl_link: false,
        }
    }
}
impl TimePitchParams {
    pub fn resolved(mut self, previous: Option<Self>) -> Self {
        if !self.tempo.is_finite() {
            self.tempo = 1.;
        }
        if !self.pitch_semitones.is_finite() {
            self.pitch_semitones = 0.;
        }
        self.tempo = self.tempo.clamp(0.5, 2.);
        self.pitch_semitones = self.pitch_semitones.clamp(-12., 12.);
        if self.vinyl_link {
            if previous.is_some_and(|p| {
                p.vinyl_link && p.tempo == self.tempo && p.pitch_semitones != self.pitch_semitones
            }) {
                self.tempo = (self.pitch_semitones / 12.).exp2();
            } else {
                self.pitch_semitones = 12. * self.tempo.log2();
            }
        }
        self
    }
    fn rates(self) -> [f64; 2] {
        if self.pitch_semitones.abs() < 0.01 && (self.tempo - 1.).abs() < 0.005 {
            return [1., 1.];
        }
        let tempo = self.tempo as f64;
        [
            tempo,
            if self.vinyl_link {
                tempo
            } else {
                (self.pitch_semitones as f64 / 12.).exp2()
            },
        ]
    }
}

// Bounded, absolute source indices, including decoder lookahead. Neither the
// decoder read head nor the correlation offsets are the transport clock.
struct History<I> {
    input: I,
    frames: VecDeque<Frame>,
    base: usize,
    eof: bool,
}
impl<I: Iterator<Item = Frame>> History<I> {
    fn fill(&mut self, through: usize) {
        while !self.eof && self.base + self.frames.len() <= through {
            match self.input.next() {
                Some(f) => {
                    // Bound history even if an unusual ratio exceeds normal lookahead.
                    if self.frames.len() == self.frames.capacity() {
                        self.frames.pop_front();
                        self.base += 1;
                    }
                    self.frames.push_back(f);
                }
                None => self.eof = true,
            }
        }
    }
    fn end(&self) -> usize {
        self.base + self.frames.len()
    }
    fn at(&self, index: usize) -> Frame {
        self.frames[index.saturating_sub(self.base).min(self.frames.len() - 1)]
    }
    fn hermite(&self, x: f64) -> Frame {
        let i = x as usize;
        let t = (x - i as f64) as f32;
        let b = self.at(i);
        if t == 0. {
            return b;
        }
        let a = self.at(i.saturating_sub(1));
        let c = self.at(i + 1);
        let d = self.at(i + 2);
        std::array::from_fn(|ch| {
            let m0 = (c[ch] - a[ch]) * 0.5;
            let m1 = (d[ch] - b[ch]) * 0.5;
            let delta = c[ch] - b[ch];
            b[ch] + t * (m0 + t * (3. * delta - 2. * m0 - m1 + t * (m0 + m1 - 2. * delta)))
        })
    }

    fn similarity(&self, a: usize, b: usize, n: usize, step: usize) -> f32 {
        let (mut aa, mut bb, mut ab) = (0., 0., 0.);
        for k in (0..n).step_by(step) {
            let [l, r] = self.at(a + k);
            let x = l + r;
            let [l, r] = self.at(b + k);
            let y = l + r;
            aa += x * x;
            bb += y * y;
            ab += x * y;
        }
        ab / ((aa * bb).sqrt() + 1e-12)
    }

    // One mono lag for both channels. A small distance penalty breaks ties on
    // periodic signals. Refine the best coarse lag at single-sample precision.
    fn aligned(&self, nominal: usize, tail: usize, hop: usize) -> usize {
        let radius = hop / 3;
        let last = if self.eof {
            self.end().saturating_sub(hop).max(self.base)
        } else {
            self.end() - 1
        };
        let center = nominal.clamp(self.base, last);
        let low = center.saturating_sub(radius).max(self.base);
        let high = (center + radius).min(last);
        let stride = (hop / 180).max(1);
        let score = |i: usize, step| {
            self.similarity(tail, i, hop, step) - 0.02 * (i.abs_diff(center) as f32 / radius as f32)
        };
        let mut best = center;
        let mut peak = score(center, stride * 2);
        for i in (low..=high).step_by(stride) {
            let v = score(i, stride * 2);
            if v > peak {
                peak = v;
                best = i;
            }
        }
        let coarse = best;
        peak = score(best, stride);
        for i in coarse.saturating_sub(stride).max(low)..=(coarse + stride).min(high) {
            let v = score(i, stride);
            if v > peak {
                peak = v;
                best = i;
            }
        }
        best
    }
}

pub struct TimePitchProcessor<I> {
    source: History<I>,
    position: f64,
    elapsed: f64,
    rate_in: f64,
    rate_out: f64,
    conversion: f64,
    rates: [f64; 2],
    target: [f64; 2],
    ramp: usize,
    ramp_len: usize,
    hop: usize,
    hann: Vec<f32>,
    // Two 36 ms grains overlap for half their length. Phase is measured
    // in intermediate (stretched) samples, before the pitch resampler.
    phase: f64,
    grain: usize,
    tail: usize,
    depth: f32,
}
impl<I: Iterator<Item = Frame>> TimePitchProcessor<I> {
    pub fn new(input: I, source_rate: u32, output_rate: u32, p: TimePitchParams) -> Self {
        let source_rate = source_rate.max(1);
        let output_rate = output_rate.max(1);
        let hop = (source_rate as usize * 18 / 1000).max(8);
        let hann = (0..=hop)
            .map(|i| 0.5 - 0.5 * (std::f32::consts::PI * i as f32 / hop as f32).cos())
            .collect();
        let rates = p.resolved(None).rates();
        Self {
            source: History {
                input,
                frames: VecDeque::with_capacity(hop * 12),
                base: 0,
                eof: false,
            },
            position: 0.,
            elapsed: 0.,
            rate_in: source_rate as f64,
            rate_out: output_rate as f64,
            conversion: source_rate as f64 / output_rate as f64,
            rates,
            target: rates,
            ramp: 0,
            ramp_len: (output_rate as usize / 25).max(1),
            hop,
            hann,
            phase: 0.,
            grain: 0,
            tail: 0,
            depth: if rates[0] != rates[1] { 1. } else { 0. },
        }
    }
    pub fn set_params(&mut self, p: TimePitchParams) {
        let rates = p.resolved(None).rates();
        if self.target != rates {
            self.target = rates;
            self.ramp = self.ramp_len;
        }
    }
    pub fn input_mut(&mut self) -> &mut I {
        &mut self.source.input
    }
    pub(crate) fn change_rate(&mut self, rate: u32) {
        if self.ramp != 0 {
            self.ramp = ((self.ramp as f64 * rate as f64 / self.rate_out).round() as usize).max(1);
        }
        self.ramp_len = (rate as usize / 25).max(1);
        self.rate_out = rate as f64;
        self.conversion = self.rate_in / self.rate_out;
        self.elapsed = self.position * self.rate_out;
    }
    /// Discard lookahead after the caller has repositioned the input.
    pub(crate) fn reset(&mut self, p: TimePitchParams, fraction: f64) {
        self.source.frames.clear();
        self.source.eof = false;
        self.source.base = 0;
        self.position = fraction;
        self.elapsed = fraction * self.rate_out;
        self.rates = p.resolved(None).rates();
        self.target = self.rates;
        self.ramp = 0;
        self.phase = fraction;
        self.grain = 0;
        self.tail = 0;
        self.depth = if self.rates[0] != self.rates[1] {
            1.
        } else {
            0.
        };
    }
    pub fn input(&self) -> &I {
        &self.source.input
    }
    pub fn position_frames(&self) -> f64 {
        if self.source.eof {
            self.position.min(self.source.end() as f64)
        } else {
            self.position
        }
    }
    fn stretch(&mut self, pitch: f64, tempo: f64) -> Frame {
        if self.phase >= self.hop as f64 {
            self.phase -= self.hop as f64;
            self.tail = self.grain + self.hop;
            // Expected analysis hop = synthesis hop * tempo / pitch.
            // Anchor to the exact clock each time, never accumulate lag error.
            let nominal = (self.position - self.phase * tempo / pitch).round() as usize;
            self.source
                .fill((nominal + self.hop / 3).max(self.tail) + self.hop + 3);
            self.grain = self.source.aligned(nominal, self.tail, self.hop);
        }
        let i = self.phase as usize;
        let t = self.phase.fract() as f32;
        let w = self.hann[i] + t * (self.hann[i + 1] - self.hann[i]);
        let a = self.source.hermite(self.tail as f64 + self.phase);
        let b = self.source.hermite(self.grain as f64 + self.phase);
        self.phase += pitch * self.conversion;
        std::array::from_fn(|ch| a[ch] + w * (b[ch] - a[ch]))
    }
}
impl<I: Iterator<Item = Frame>> Iterator for TimePitchProcessor<I> {
    type Item = Frame;
    fn next(&mut self) -> Option<Frame> {
        let index = self.position.floor() as usize;
        if index > self.source.base + self.hop * 7 {
            let count = self.hop.min(self.source.frames.len());
            self.source.frames.drain(..count);
            self.source.base += count;
        }
        self.source.fill(index);
        if index >= self.source.end() {
            return None;
        }
        if self.ramp > 0 {
            for i in 0..2 {
                self.rates[i] += (self.target[i] - self.rates[i]) / self.ramp as f64;
            }
            self.ramp -= 1;
        }
        let [tempo, pitch] = self.rates;
        let stretch = self.target[0] != self.target[1];
        let fade = 1. / self.ramp_len as f32;
        if stretch && self.depth == 0. {
            self.phase = 0.;
            self.grain = index;
            self.tail = index;
        }
        self.depth = if stretch {
            (self.depth + fade).min(1.)
        } else {
            (self.depth - fade).max(0.)
        };
        // At unity with no device rate conversion, return the original frame
        // without even reading the next sample. Vinyl uses only Hermite.
        let result = if self.depth == 0.
            && self.conversion == 1.
            && self.rates == [1., 1.]
            && self.position.fract() == 0.
        {
            self.source.at(index)
        } else {
            self.source.fill(index + 3);
            let direct = self.source.hermite(self.position);
            if self.depth == 0. {
                direct
            } else {
                self.source
                    .fill(self.grain.max(self.tail) + self.phase as usize + 3);
                let wet = self.stretch(pitch, tempo);
                if self.depth == 1. {
                    wet
                } else {
                    std::array::from_fn(|ch| direct[ch] + self.depth * (wet[ch] - direct[ch]))
                }
            }
        };
        // Keep the rate ratio out of the running sum. Integer and half-speed
        // steps stay exact even at 44.1 -> 48 kHz over many loop iterations.
        self.elapsed += tempo * self.rate_in;
        self.position = self.elapsed / self.rate_out;
        Some(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const RATE: u32 = 48000;
    fn tone() -> impl Iterator<Item = Frame> {
        (0..RATE).map(|i| {
            let x = (std::f32::consts::TAU * 440. * i as f32 / RATE as f32).sin() * 0.5;
            [x, x * 0.25]
        })
    }
    fn check(p: TimePitchParams, hz: f32) {
        let mut processor = TimePitchProcessor::new(tone(), RATE, RATE, p);
        let mut n = 0;
        let mut crossings = 0;
        let mut last = 0.;
        while let Some([l, r]) = processor.next() {
            n += 1;
            assert!(l.is_finite() && l.abs() <= 0.51 && (r - l * 0.25).abs() < 0.00001);
            if last <= 0. && l > 0. {
                crossings += 1;
            }
            last = l;
            assert!(
                (processor.position_frames() - (n as f64 * p.tempo as f64).min(RATE as f64)).abs()
                    < 0.001
            );
        }
        assert!((n as f32 - RATE as f32 / p.tempo).abs() <= 1.);
        let measured = crossings as f32 * RATE as f32 / n as f32;
        assert!((measured - hz).abs() < 10., "{p:?} measured {measured} Hz");
    }
    #[test]
    fn route_change_preserves_fractional_phase_and_finishes_a_short_ramp() {
        let mut processor = TimePitchProcessor::new(
            (0..100_000).map(|i| [i as f32; 2]),
            44100,
            RATE,
            TimePitchParams::default(),
        );
        processor.next();
        processor.next();
        let phase = processor.position_frames();
        processor.change_rate(44100);
        assert!((processor.next().unwrap()[0] as f64 - phase).abs() < 1e-5);
        processor.set_params(TimePitchParams {
            tempo: 0.5,
            vinyl_link: true,
            ..Default::default()
        });
        for _ in 1..processor.ramp_len {
            processor.next();
        }
        processor.change_rate(8000);
        processor.next();
        assert_eq!(processor.rates, [0.5, 0.5]);
    }

    #[test]
    fn neutral_is_bit_exact_no_lookahead() {
        let n = std::cell::Cell::new(0);
        let input = tone().inspect(|_| n.set(n.get() + 1));
        let mut processor = TimePitchProcessor::new(input, RATE, RATE, TimePitchParams::default());
        for (i, s) in tone().enumerate() {
            let out = processor.next().unwrap();
            assert!(out.iter().all(|v| v.is_finite()));
            assert_eq!(out.map(f32::to_bits), s.map(f32::to_bits));
            assert_eq!(n.get(), i + 1);
        }
        assert!(processor.next().is_none());
    }
    #[test]
    fn independent_half_and_double_preserve_pitch_and_stereo() {
        for tempo in [0.5, 2.] {
            check(
                TimePitchParams {
                    tempo,
                    ..Default::default()
                },
                440.,
            );
        }
    }
    #[test]
    fn independent_pitch_preserves_duration() {
        for pitch_semitones in [-12., 12.] {
            check(
                TimePitchParams {
                    pitch_semitones,
                    ..Default::default()
                },
                440. * (pitch_semitones / 12.).exp2(),
            );
        }
    }
    #[test]
    fn vinyl_clocks_and_links_both_directions() {
        for tempo in [0.5, 2.] {
            let p = TimePitchParams {
                tempo,
                vinyl_link: true,
                ..Default::default()
            }
            .resolved(None);
            assert_eq!(p.pitch_semitones, 12. * tempo.log2());
            assert_eq!(
                TimePitchParams {
                    pitch_semitones: 0.,
                    ..p
                }
                .resolved(Some(p))
                .tempo,
                1.
            );
            check(p, 440. * tempo);
        }
    }
    #[test]
    fn vinyl_ramp_finishes_in_forty_ms() {
        let mut tp = TimePitchProcessor::new(tone(), RATE, RATE, TimePitchParams::default());
        tp.set_params(TimePitchParams {
            tempo: 2.,
            vinyl_link: true,
            ..Default::default()
        });
        for _ in 0..1920 {
            tp.next();
        }
        assert!((tp.position_frames() - 2880.5).abs() < 0.01);
        tp.next();
        assert!((tp.position_frames() - 2882.5).abs() < 0.01);
    }

    #[test]
    fn source_clock_does_not_drift_across_device_rate_conversion() {
        for tempo in [0.5, 1.25, 2.] {
            let ratio = 44100. / 48000. * tempo as f64;
            let mut processor = TimePitchProcessor::new(
                tone(),
                44100,
                48000,
                TimePitchParams {
                    tempo,
                    pitch_semitones: -5.,
                    vinyl_link: false,
                },
            );
            for i in 1..=24000 {
                let frame = processor.next().unwrap();
                assert!(frame[0].is_finite());
                assert!((processor.position_frames() - i as f64 * ratio).abs() < 0.00001);
            }
        }
    }
}
