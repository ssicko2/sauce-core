use sauce_dsp::*;
use std::path::{Path, PathBuf};

fn wav(dir: &Path, name: &str, sample: impl Fn(i32) -> i16) -> PathBuf {
    let path = dir.join(name);
    let mut wav = hound::WavWriter::create(
        &path,
        hound::WavSpec {
            channels: 1,
            sample_rate: 44100,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        },
    )
    .unwrap();
    for i in 0..44100 {
        wav.write_sample(sample(i)).unwrap();
    }
    wav.finalize().unwrap();
    path
}

#[test]
fn source_clock_and_pcm_survive_pause_after_seek_and_mid_grain() {
    let dir = tempfile::tempdir().unwrap();
    let path = wav(dir.path(), "tone.wav", |i| {
        ((i as f32 * 0.1).sin() * 16000.) as i16
    });
    for tempo in [0.5, 1., 2.] {
        let open = || {
            let mut e = AudioRenderEngine::open(&path, 48000).unwrap();
            e.set_time_pitch_params(TimePitchParams {
                tempo,
                ..Default::default()
            });
            e.play();
            e.seek(0.25).unwrap();
            e
        };
        let mut engine = open();
        let mut expected = vec![0.; 19200];
        open().render_frames(&mut expected);
        let mut out = vec![0.; 19200];
        for (i, chunk) in out.chunks_mut(1024).enumerate() {
            let before = engine.position_secs();
            engine.pause();
            let mut idle = [1.; 127];
            assert_eq!(engine.render_frames(&mut idle).frames_rendered, 0);
            assert_eq!(idle, [0.; 127]);
            engine.play();
            assert_eq!(engine.position_secs(), before);
            let status = engine.render_frames(chunk);
            let frames = i * 512 + chunk.len() / 2;
            assert!(
                (status.position_secs - (0.25 + frames as f64 * tempo as f64 / 48000.)).abs()
                    < 1e-12
            );
        }
        assert_eq!(out, expected);
        assert!(out.iter().all(|v| v.is_finite()) && out.iter().any(|v| v.abs() > 0.2));
    }
}

#[test]
fn region_wraps_without_a_gap_or_length_change() {
    let dir = tempfile::tempdir().unwrap();
    let path = wav(dir.path(), "step.wav", |i| {
        if i < 13230 {
            10000
        } else {
            -10000
        }
    });
    let mut engine = AudioRenderEngine::open(path, 44100).unwrap();
    let region = RegionParams {
        trim_start_secs: 0.1,
        trim_end_secs: 0.5,
        loop_enabled: true,
        loop_start_secs: 0.2,
        loop_end_secs: 0.4,
    };
    engine.set_region_params(region).unwrap();
    engine.play();
    let mut out = vec![0.; 8820 * 2];
    for _ in 0..5 {
        let s = engine.render_frames(&mut out);
        assert_eq!((s.position_secs, s.frames_rendered), (0.2, 8820));
        assert!(out[500] > 0. && out[16000] < 0.);
        engine.render_frames(&mut out);
        assert_eq!(out[0], out[17639]);
    }
    engine
        .set_region_params(RegionParams {
            loop_enabled: false,
            ..region
        })
        .unwrap();
    engine.seek(-1.).unwrap();
    assert_eq!(engine.position_secs(), 0.1);
    let mut out = vec![1.; 40001];
    let status = engine.render_frames(&mut out);
    assert_eq!((status.position_secs, status.frames_rendered), (0.5, 17640));
    assert!(status.ended && !status.is_playing && out[35280..].iter().all(|&x| x == 0.));
    assert!(engine
        .set_region_params(RegionParams {
            trim_start_secs: 0.6,
            ..region
        })
        .is_err());
    assert!(engine.seek(f64::NAN).is_err());
}

#[test]
fn exact_loop_phase_after_rate_conversion_and_stretch() {
    let dir = tempfile::tempdir().unwrap();
    let path = wav(dir.path(), "constant.wav", |_| 12000);
    for tempo in [0.5, 1., 2.] {
        let mut e = AudioRenderEngine::open(&path, 48000).unwrap();
        e.set_time_pitch_params(TimePitchParams {
            tempo,
            ..Default::default()
        });
        e.set_region_params(RegionParams {
            loop_enabled: true,
            loop_start_secs: 0.1,
            loop_end_secs: 0.2,
            ..Default::default()
        })
        .unwrap();
        e.play();
        let mut out = vec![0.; 19200];
        for _ in 0..5 {
            assert_eq!(e.render_frames(&mut out).position_secs, 0.1);
            assert!(out.iter().all(|v| *v > 0.3));
        }
    }
}

#[test]
fn stem_solo_mute_gain_volume_and_dsp() {
    let dir = tempfile::tempdir().unwrap();
    let dry = wav(dir.path(), "dry.wav", |_| -10000);
    let paths = [1, 2, 3, 4].map(|n| wav(dir.path(), &format!("{n}.wav"), |_| n * 2000));
    let mut e = AudioRenderEngine::open(&dry, 44100).unwrap();
    e.attach_stems(paths).unwrap();
    let mix = StemMixParams {
        active: true,
        bass: Strip {
            gain: 0.5,
            solo: true,
            mute: false,
        },
        vocals: Strip {
            gain: 1.,
            solo: true,
            mute: true,
        },
        ..Default::default()
    };
    e.set_stem_mix(mix).unwrap();
    e.set_dsp_params(DspParams {
        gain_db: -6.,
        ..Default::default()
    });
    e.set_volume(0.5);
    e.play();
    let mut out = [0.; 10];
    e.render_frames(&mut out);
    assert!((out[0] - 3000. / 32768. * 0.5 * 10f32.powf(-0.3)).abs() < 1e-6);
    e.detach_stems();
    e.render_frames(&mut out);
    assert!(out[0] < 0.);
}

#[test]
fn offline_stem_mix_keeps_source_alignment() {
    let dir = tempfile::tempdir().unwrap();
    let dry = wav(dir.path(), "dry.wav", |_| -100);
    let stems = [1, 2, 3, 4].map(|n| {
        wav(dir.path(), &format!("stem-{n}.wav"), |i| {
            (i / 10 + n * 1000) as i16
        })
    });
    let out = dir.path().join("solo.wav");
    let mix = StemMixParams {
        active: true,
        drums: Strip {
            solo: true,
            ..Default::default()
        },
        ..Default::default()
    };
    let region = RegionParams {
        trim_start_secs: 0.5,
        ..Default::default()
    };
    export_mix_with_stems(
        &dry,
        &out,
        DspParams::default(),
        TimePitchParams::default(),
        region,
        Some((stems.each_ref().map(PathBuf::as_path), mix)),
    )
    .unwrap();
    let mut reader = hound::WavReader::open(out).unwrap();
    assert_eq!(reader.duration(), 22050);
    let sample = reader.samples::<i32>().nth(2000).unwrap().unwrap();
    assert!((sample as f32 / 8388607. - 4305. / 32768.).abs() < 1e-6);
}

#[test]
fn normalized_peaks_and_real_decoders() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures");
    for name in [
        "tone-alac.m4a",
        "tone.mp3",
        "tone.flac",
        "tone.ogg",
        "tone.aiff",
        "silence-aac.m4a",
    ] {
        let path = root.join(name);
        let peaks = extract_waveform(&path, None).unwrap_or_else(|e| panic!("{name} {e}"));
        assert_eq!(peaks.len(), 240);
        assert!(peaks.iter().all(|p| (0.0..=1.).contains(p)));
        let mut e = AudioRenderEngine::open(path, 48000).unwrap();
        e.play();
        let mut out = [0.; 8192];
        e.render_frames(&mut out);
        assert!(out.iter().all(|v| v.is_finite()));
        if name.starts_with("silence") {
            assert_eq!(peaks, vec![0.; 240]);
            assert_eq!(e.duration_secs(), 20480. / 44100.);
        } else {
            assert!(
                peaks.contains(&1.) && out.iter().any(|s| s.abs() > 0.01),
                "{name}"
            );
        }
    }
}

#[test]
fn trimmed_bounce_ignores_loop_and_fades_both_edges() {
    let dir = tempfile::tempdir().unwrap();
    let path = wav(dir.path(), "mix.wav", |i| {
        if (11025..33075).contains(&i) {
            16000
        } else {
            -16000
        }
    });
    let output = dir.path().join("bounce.wav");
    let region = RegionParams {
        trim_start_secs: 0.25,
        trim_end_secs: 0.75,
        loop_enabled: true,
        loop_start_secs: 0.4,
        loop_end_secs: 0.5,
    };
    let bounce = |out: &Path| {
        export_mix(
            &path,
            out,
            DspParams {
                gain_db: -6.,
                ..Default::default()
            },
            TimePitchParams {
                tempo: 2.,
                ..Default::default()
            },
            region,
        )
    };
    assert!(bounce(&path).is_err());
    std::fs::write(&output, "old").unwrap();
    bounce(&output).unwrap();
    let mut wav = hound::WavReader::open(&output).unwrap();
    assert_eq!(
        (
            wav.duration(),
            wav.spec().channels,
            wav.spec().bits_per_sample
        ),
        (11025, 2, 24)
    );
    let samples = wav
        .samples::<i32>()
        .collect::<std::result::Result<Vec<_>, _>>()
        .unwrap();
    assert_eq!((samples[0], samples.last()), (0, Some(&0)));
    assert!(samples.iter().all(|x| *x >= 0));
    assert!((samples[1000] as f32 / 8388607. - 0.245).abs() < 0.005);
    assert!((samples[220] as f32 / samples[1000] as f32 - 0.5).abs() < 0.001);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 2);
    assert_eq!(extract_waveform(&path, Some(12)).unwrap(), vec![1.; 12]);
}
