use serde::{Deserialize, Serialize};
use std::f64::consts::TAU;

pub type Frame = [f32; 2];
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct DspParams {
    pub enabled: bool,
    pub eq_gains_db: [f32; 5],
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
impl Default for DspParams {
    fn default() -> Self {
        Self {
            enabled: true,
            eq_gains_db: [0.; 5],
            comp_amount: 0.,
            comp_threshold_db: None,
            comp_ratio: None,
            comp_attack_ms: None,
            comp_release_ms: None,
            delay_mix: 0.,
            delay_time_ms: 280.,
            delay_feedback: 0.35,
            delay_ping_pong: true,
            reverb_mix: 0.,
            reverb_room_size: 0.62,
            reverb_damping: 0.45,
            gain_db: 0.,
        }
    }
}

impl DspParams {
    pub fn clamped(mut self) -> Self {
        // A non-finite host control must never poison the feedback buffers.
        let defaults = Self::default();
        for (value, default) in [
            (&mut self.comp_amount, defaults.comp_amount),
            (&mut self.delay_mix, defaults.delay_mix),
            (&mut self.delay_time_ms, defaults.delay_time_ms),
            (&mut self.delay_feedback, defaults.delay_feedback),
            (&mut self.reverb_mix, defaults.reverb_mix),
            (&mut self.reverb_room_size, defaults.reverb_room_size),
            (&mut self.reverb_damping, defaults.reverb_damping),
            (&mut self.gain_db, defaults.gain_db),
        ] {
            if value.is_nan() {
                *value = default;
            }
        }
        for v in &mut self.eq_gains_db {
            if v.is_nan() {
                *v = 0.;
            }
        }
        for field in [
            &mut self.comp_threshold_db,
            &mut self.comp_ratio,
            &mut self.comp_attack_ms,
            &mut self.comp_release_ms,
        ] {
            if field.is_some_and(f32::is_nan) {
                *field = None;
            }
        }
        self.eq_gains_db = self.eq_gains_db.map(|v| v.clamp(-12., 12.));
        self.comp_amount = self.comp_amount.clamp(0., 1.);
        self.comp_threshold_db = self.comp_threshold_db.map(|v| v.clamp(-60., 0.));
        self.comp_ratio = self.comp_ratio.map(|v| v.clamp(1., 20.));
        self.comp_attack_ms = self.comp_attack_ms.map(|v| v.clamp(0.1, 100.));
        self.comp_release_ms = self.comp_release_ms.map(|v| v.clamp(10., 1000.));
        self.delay_mix = self.delay_mix.clamp(0., 1.);
        self.delay_time_ms = self.delay_time_ms.clamp(60., 800.);
        self.delay_feedback = self.delay_feedback.clamp(0., 0.75);
        self.reverb_mix = self.reverb_mix.clamp(0., 1.);
        self.reverb_room_size = self.reverb_room_size.clamp(0.2, 0.95);
        self.reverb_damping = self.reverb_damping.clamp(0.1, 0.9);
        self.gain_db = self.gain_db.clamp(-24., 12.);
        self
    }
}

fn linear(db: f32) -> f32 {
    10_f32.powf(db / 20.)
}
fn mix(a: f32, b: f32, t: f32) -> f32 {
    a + t * (b - a)
}
fn time_constant(rate: f32, ms: f32) -> f32 {
    -(-1000. / (rate * ms)).exp_m1()
}
fn quiet(v: f32) -> f32 {
    if v.abs() < 1e-20 {
        0.
    } else {
        v
    }
}

// RBJ coefficients normalized by a0. Shelf slope S=1, bell Q=1.
fn biquad(band: usize, db: f32, rate: u32) -> [f64; 5] {
    let freq: f64 = [60., 250., 1000., 4000., 12000.][band];
    let (sin, cos) = (TAU * (freq / rate as f64).min(0.48)).sin_cos();
    let a = 10_f64.powf(db as f64 / 40.);
    let p = a + 1.;
    let m = a - 1.;
    let k = (2. * a).sqrt() * sin;
    let [b0, b1, b2, a0, a1, a2] = match band {
        0 => [
            a * (p - m * cos + k),
            2. * a * (m - p * cos),
            a * (p - m * cos - k),
            p + m * cos + k,
            -2. * (m + p * cos),
            p + m * cos - k,
        ],
        4 => [
            a * (p + m * cos + k),
            -2. * a * (m + p * cos),
            a * (p + m * cos - k),
            p - m * cos + k,
            2. * (m - p * cos),
            p - m * cos - k,
        ],
        _ => [
            1. + sin * a / 2.,
            -2. * cos,
            1. - sin * a / 2.,
            1. + sin / (2. * a),
            -2. * cos,
            1. - sin / (2. * a),
        ],
    };
    [b0, b1, b2, a1, a2].map(|v| v / a0)
}

#[derive(Default)]
struct Biquad {
    coeff: [f64; 5],
    target: [f64; 5],
    history: [[f64; 4]; 2],
}
impl Biquad {
    fn process(&mut self, frame: &mut [f64; 2], smooth: f64) {
        if self.coeff != self.target {
            for (c, to) in self.coeff.iter_mut().zip(self.target) {
                let delta = to - *c;
                *c = if delta.abs() < 1e-13 {
                    to
                } else {
                    *c + smooth * delta
                };
            }
        }
        let [b0, b1, b2, a1, a2] = self.coeff;
        // Direct form I preserves the input history even when the EQ is flat.
        for (x, state) in frame.iter_mut().zip(&mut self.history) {
            let [x1, x2, y1, y2] = *state;
            let y = b0 * *x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
            let y = if y.abs() < 1e-25 { 0. } else { y };
            *state = [*x, x1, y, y1];
            *x = y;
        }
    }
}

// Continuous controls in their processing units. Never interpolate in dB across silence.
#[derive(Clone, Copy)]
struct Controls {
    active: f32,
    gain: f32,
    threshold: f32,
    slope: f32,
    attack: f32,
    release: f32,
    makeup: f32,
    delay: f32,
    samples: f64,
    feedback: f32,
    ping: f32,
    reverb: f32,
    room: f32,
    damping: f32,
}
impl Controls {
    fn new(p: DspParams, rate: f32) -> Self {
        let threshold = p.comp_threshold_db.unwrap_or(-28. * p.comp_amount);
        let slope = 1. - 1. / p.comp_ratio.unwrap_or(1. + 5. * p.comp_amount);
        Self {
            active: p.enabled as u8 as f32,
            gain: linear(p.gain_db),
            threshold,
            slope,
            attack: time_constant(rate, p.comp_attack_ms.unwrap_or(10.)),
            // Returning to 1:1 must also return to unity, even after a
            // deliberately long release. Fade the old reduction like the mix.
            release: time_constant(
                rate,
                if slope == 0. {
                    20.
                } else {
                    p.comp_release_ms.unwrap_or(150.)
                },
            ),
            makeup: linear((-0.3 * threshold * slope).min(9.)),
            delay: p.delay_mix,
            samples: rate as f64 * p.delay_time_ms as f64 / 1000.,
            feedback: p.delay_feedback,
            ping: p.delay_ping_pong as u8 as f32,
            reverb: p.reverb_mix,
            room: 0.65 + 0.345 * p.reverb_room_size,
            damping: p.reverb_damping,
        }
    }
    fn glide(&mut self, to: &Self, speed: f32) {
        // Snap when the increment falls below f32 resolution.
        macro_rules! ramp {
            ($($field:ident),*) => {$(
                let next = mix(self.$field, to.$field, speed);
                self.$field = if next == self.$field || (next-to.$field).abs()<1e-7 {to.$field} else {next};
            )*}
        }
        self.samples += (to.samples - self.samples) * speed as f64;
        ramp!(
            active, gain, threshold, slope, attack, release, makeup, delay, feedback, ping, reverb,
            room, damping
        );
    }
}

#[derive(Default)]
struct Compressor {
    gr_db: f32,
}
impl Compressor {
    fn process(&mut self, frame: Frame, c: &Controls) -> Frame {
        if c.slope == 0. && self.gr_db == 0. && c.makeup == 1. {
            return frame;
        }
        // Peak-linked gain computer, 6 dB quadratic knee, attack/release on the GR envelope.
        let peak = frame[0].abs().max(frame[1].abs()).max(1e-10);
        let over = 20. * peak.log10() - c.threshold;
        let knee = if over >= 3. {
            over
        } else {
            (over + 3.).max(0.).powi(2) / 12.
        };
        let target = -knee * c.slope;
        let speed = if target < self.gr_db {
            c.attack
        } else {
            c.release
        };
        self.gr_db = mix(self.gr_db, target, speed);
        if self.gr_db > -0.00001 && target == 0. {
            self.gr_db = 0.;
        }
        let gain = linear(self.gr_db) * c.makeup;
        frame.map(|x| x * gain)
    }
}

struct Delay {
    line: Vec<Frame>,
    valid: usize,
    pos: usize,
    lp: Frame,
    cutoff: f32,
    offset: f64,
}
impl Delay {
    fn new(rate: u32) -> Self {
        Self {
            line: vec![[0.; 2]; rate as usize],
            valid: 0,
            pos: 0,
            lp: [0.; 2],
            cutoff: 1. - (-std::f32::consts::TAU * 4500. / rate as f32).exp(),
            offset: rate as f64 * 0.013,
        }
    }
    fn tap(&self, ch: usize, samples: f64) -> f32 {
        let n = self.line.len();
        let pos = (self.pos + n - samples as usize) % n;
        let age = samples as usize;
        if self.valid < age {
            return 0.;
        }
        let older = if self.valid > age {
            self.line[(pos + n - 1) % n][ch]
        } else {
            0.
        };
        mix(self.line[pos][ch], older, samples.fract() as f32)
    }
    fn process(&mut self, frame: Frame, c: &Controls) -> Frame {
        let taps = [
            self.tap(0, c.samples),
            self.tap(1, c.samples + self.offset * c.ping as f64),
        ];
        for (lp, tap) in self.lp.iter_mut().zip(taps) {
            *lp = quiet(mix(*lp, tap, self.cutoff));
        }
        let mut out = frame;
        for i in 0..2 {
            let echo = mix(self.lp[i], self.lp[1 - i], c.ping);
            self.line[self.pos][i] = quiet(frame[i] + c.feedback * echo);
            out[i] = mix(frame[i], taps[i], c.delay);
        }
        self.pos = (self.pos + 1) % self.line.len();
        self.valid = (self.valid + 1).min(self.line.len());
        out
    }
}

struct Line {
    buf: Vec<f32>,
    tuning: usize,
    len: usize,
    filled: bool,
    pos: usize,
    lp: f32,
}
impl Line {
    fn new(tuning: usize, spread: usize, rate: u32) -> Self {
        let tuning = tuning + spread;
        let len = Self::size(tuning, rate);
        Self {
            buf: vec![0.; len],
            tuning,
            len,
            filled: false,
            pos: 0,
            lp: 0.,
        }
    }
    fn size(tuning: usize, rate: u32) -> usize {
        ((tuning as f64 * rate as f64 / 44100.).round() as usize).max(1)
    }
    fn tap(&self) -> f32 {
        if self.filled {
            self.buf[self.pos]
        } else {
            0.
        }
    }
    fn push(&mut self, sample: f32) {
        self.buf[self.pos] = quiet(sample);
        self.pos += 1;
        if self.pos == self.len {
            self.pos = 0;
            self.filled = true;
        }
    }
    fn clear(&mut self) {
        self.filled = false;
        self.pos = 0;
        self.lp = 0.;
    }
}

struct Room {
    combs: [Line; 8],
    diffusers: [Line; 4],
}
impl Room {
    fn new(rate: u32, spread: usize) -> Self {
        let line = |n| Line::new(n, spread, rate);
        Self {
            combs: [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617].map(line),
            diffusers: [556, 441, 341, 225].map(line),
        }
    }
    fn process(&mut self, input: f32, c: &Controls) -> f32 {
        let mut sum = 0.;
        for line in &mut self.combs {
            let tap = line.tap();
            line.lp = quiet(mix(tap, line.lp, c.damping));
            line.push(input + c.room * line.lp);
            sum += tap;
        }
        for line in &mut self.diffusers {
            // Unity-magnitude Schroeder all-pass sections.
            let tap = line.tap();
            let out = tap - 0.5 * sum;
            line.push(sum + 0.5 * out);
            sum = out;
        }
        sum
    }
}

fn limit(v: f32) -> f32 {
    if v.abs() <= 0.98 {
        v
    } else {
        v.signum() * (0.98 + 0.02 * ((v.abs() - 0.98) * 50.).tanh())
    }
}

pub struct StudioDspChain {
    rate: u32,
    params: DspParams,
    smooth: f32,
    current: Controls,
    target: Controls,
    eq: [Biquad; 5],
    comp: Compressor,
    delay: Delay,
    rooms: [Room; 2],
}
impl StudioDspChain {
    pub fn new(rate: u32, params: DspParams) -> Self {
        let rate = rate.max(1);
        let params = params.clamped();
        let target = Controls::new(params, rate as f32);
        let mut chain = Self {
            rate,
            params,
            smooth: time_constant(rate as f32, 20.),
            current: target,
            target,
            eq: Default::default(),
            comp: Default::default(),
            delay: Delay::new(rate),
            rooms: [Room::new(rate, 0), Room::new(rate, 23)],
        };
        chain.set_params(params);
        chain.reset_buffers();
        chain
    }
    pub fn set_params(&mut self, params: DspParams) {
        let params = params.clamped();
        self.params = params;
        self.target = Controls::new(params, self.rate as f32);
        for (i, band) in self.eq.iter_mut().enumerate() {
            band.target = biquad(i, params.eq_gains_db[i], self.rate);
        }
    }
    // Called during track preparation only. A route change then touches a
    // constant number of controls, independent of the delay buffer lengths.
    pub(crate) fn prepare_rates(&mut self, max_rate: u32) {
        self.delay.line.resize(max_rate as usize, [0.; 2]);
        for room in &mut self.rooms {
            for line in room.combs.iter_mut().chain(&mut room.diffusers) {
                line.buf.resize(Line::size(line.tuning, max_rate), 0.);
            }
        }
        self.reset_buffers();
    }
    pub(crate) fn change_rate(&mut self, rate: u32) -> bool {
        if rate as usize > self.delay.line.len() {
            return false;
        }
        self.rate = rate;
        self.smooth = time_constant(rate as f32, 20.);
        self.delay.cutoff = 1. - (-std::f32::consts::TAU * 4500. / rate as f32).exp();
        self.delay.offset = rate as f64 * 0.013;
        for room in &mut self.rooms {
            for line in room.combs.iter_mut().chain(&mut room.diffusers) {
                line.len = Line::size(line.tuning, rate);
            }
        }
        self.set_params(self.params);
        self.reset_buffers();
        true
    }
    pub fn reset_buffers(&mut self) {
        for band in &mut self.eq {
            band.history = [[0.; 4]; 2];
            band.coeff = band.target;
        }
        self.comp.gr_db = 0.;
        self.delay.pos = 0;
        self.delay.valid = 0;
        self.delay.lp = [0.; 2];
        for room in &mut self.rooms {
            for line in room.combs.iter_mut().chain(&mut room.diffusers) {
                line.clear();
            }
        }
        self.current = self.target;
    }
    pub fn comp_gr_db(&self) -> f32 {
        (self.comp.gr_db * self.current.active).clamp(-24., 0.)
    }
    pub fn process(&mut self, input: Frame) -> Frame {
        let input = input.map(|v| {
            if v.is_finite() {
                v.clamp(-16., 16.)
            } else {
                0.
            }
        });
        self.current.glide(&self.target, self.smooth);
        let c = &self.current;
        let mut filtered = input.map(f64::from);
        for band in &mut self.eq {
            band.process(&mut filtered, self.smooth as f64);
        }
        let compressed = self.comp.process(filtered.map(|v| v as f32), c);
        let dry = self.delay.process(compressed, c);
        let send = (dry[0] + dry[1]) * 0.065;
        let mut out = [0.; 2];
        for i in 0..2 {
            let wet = self.rooms[i].process(send, c);
            let processed = mix(dry[i], wet, c.reverb) * c.gain;
            out[i] = limit(mix(input[i], processed, c.active));
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::TAU;
    fn sine(hz: f32, i: u32, rate: u32) -> f32 {
        0.15 * (TAU * hz * i as f32 / rate as f32).sin()
    }

    #[test]
    fn non_finite_host_values_do_not_poison_feedback() {
        let mut dsp = StudioDspChain::new(
            48000,
            DspParams {
                gain_db: f32::NAN,
                eq_gains_db: [f32::NAN; 5],
                comp_ratio: Some(f32::NAN),
                delay_time_ms: f32::NAN,
                ..Default::default()
            },
        );
        assert_eq!(dsp.process([f32::NAN, f32::INFINITY]), [0.; 2]);
        assert_eq!(dsp.process([0.25, -0.25]), [0.25, -0.25]);
    }

    #[test]
    fn flat_is_unity_and_finite_across_sample_rates() {
        for rate in [44100, 48000, 96000, 192000] {
            let mut chain = StudioDspChain::new(rate, DspParams::default());
            for i in 0..rate / 5 {
                let x = sine(440., i, rate);
                let [l, r] = chain.process([x, -x]);
                assert!(l.is_finite() && r.is_finite());
                assert!((l - x).abs() < 1e-6 && (r + x).abs() < 1e-6);
            }
        }
    }

    #[test]
    fn low_shelf_boost_is_selective() {
        let rms_gain = |hz| {
            let mut dsp = StudioDspChain::new(48000, DspParams::default());
            dsp.set_params(DspParams {
                eq_gains_db: [12., 0., 0., 0., 0.],
                ..Default::default()
            });
            let (mut before, mut after) = (0., 0.);
            for i in 0..24000 {
                let x = sine(hz, i, 48000);
                let y = dsp.process([x; 2])[0];
                if i >= 12000 {
                    before += x * x;
                    after += y * y;
                }
            }
            (after / before).sqrt()
        };
        // At the shelf midpoint a +12 dB setting gives +6 dB.
        assert!((rms_gain(60.) - 2.).abs() < 0.03);
        assert!((rms_gain(4000.) - 1.).abs() < 0.01);
    }
    #[test]
    fn compressor_links_peaks_and_reports_reduction() {
        let mut dsp = StudioDspChain::new(
            48000,
            DspParams {
                comp_amount: 0.8,
                ..Default::default()
            },
        );
        for _ in 0..12000 {
            dsp.process([1., 0.1]);
        }
        let [l, r] = dsp.process([1., 0.1]);
        assert!(l > 0. && l < 0.6 && (l * 0.1 - r).abs() < 1e-6);
        assert!(dsp.comp_gr_db() < -10.);
    }
    #[test]
    fn resetting_after_long_compression_smoothly_restores_unity() {
        let mut dsp = StudioDspChain::new(
            48000,
            DspParams {
                comp_amount: 1.,
                comp_release_ms: Some(1000.),
                ..Default::default()
            },
        );
        let mut previous = 0.;
        for _ in 0..12000 {
            previous = dsp.process([0.75; 2])[0];
        }
        assert!(dsp.comp_gr_db() < -18.);
        dsp.set_params(DspParams::default());
        for _ in 0..12000 {
            let y = dsp.process([0.75; 2])[0];
            assert!((y - previous).abs() < 0.002);
            previous = y;
        }
        assert!(dsp.comp_gr_db().abs() < 0.01 && (previous - 0.75).abs() < 0.001);
    }
    #[test]
    fn delay_and_room_each_make_stereo_tails_and_reset_to_silence() {
        for params in [
            DspParams {
                delay_mix: 1.,
                ..Default::default()
            },
            DspParams {
                reverb_mix: 1.,
                ..Default::default()
            },
        ] {
            let mut dsp = StudioDspChain::new(44100, params);
            dsp.process([0.5; 2]);
            let (mut left, mut right, mut spread) = (0., 0., 0.);
            for _ in 0..22050 {
                let [l, r] = dsp.process([0.; 2]);
                left += l.abs();
                right += r.abs();
                spread += (l - r).abs();
            }
            assert!(left > 0.001 && right > 0.001 && spread > 0.001);
            dsp.reset_buffers();
            for _ in 0..44100 {
                assert_eq!(dsp.process([0.; 2]), [0.; 2]);
            }
        }
    }
    #[test]
    fn stacked_boosts_are_limited_and_finite() {
        let mut dsp = StudioDspChain::new(
            96000,
            DspParams {
                eq_gains_db: [12.; 5],
                gain_db: 12.,
                delay_mix: 0.35,
                delay_feedback: 0.75,
                reverb_mix: 0.25,
                reverb_room_size: 0.95,
                ..Default::default()
            },
        );
        let mut peak = 0_f32;
        for i in 0..96000 {
            let x = sine(60., i, 96000) * 8.;
            for v in dsp.process([x, x]) {
                assert!(v.is_finite() && v.abs() <= 1.);
                peak = peak.max(v.abs());
            }
        }
        assert!(peak > 0.98);
    }
    #[test]
    fn bypass_ramps_and_retains_settings() {
        let mut p = DspParams {
            gain_db: -12.,
            ..Default::default()
        };
        let mut dsp = StudioDspChain::new(48000, p);
        let mut last = dsp.process([0.5; 2])[0];
        for enabled in [false, true] {
            p.enabled = enabled;
            dsp.set_params(p);
            for _ in 0..15000 {
                let v = dsp.process([0.5; 2])[0];
                assert!((last - v).abs() < 0.001);
                last = v;
            }
            assert!((last - if enabled { 0.5 * linear(-12.) } else { 0.5 }).abs() < 1e-5);
        }
    }
    #[test]
    fn partial_wire_params_default_and_clamp() {
        let params: DspParams = serde_json::from_str(
            r#"{"gain_db":100,"delay_feedback":1,"comp_ratio":0,"eq_gains_db":[-100,0,0,0,100]}"#,
        )
        .unwrap();
        assert_eq!(
            params.clamped(),
            DspParams {
                gain_db: 12.,
                delay_feedback: 0.75,
                comp_ratio: Some(1.),
                eq_gains_db: [-12., 0., 0., 0., 12.],
                ..Default::default()
            }
        );
    }
}
