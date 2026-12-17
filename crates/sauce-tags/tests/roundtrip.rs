use sauce_tags::*;
use std::{
    fs,
    io::Cursor,
    path::{Path, PathBuf},
};

fn fixture(dir: &Path, name: &str) -> PathBuf {
    let path = dir.join(name);
    if name.ends_with(".wav") {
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
        for i in 0..11025 {
            wav.write_sample(i as i16).unwrap();
        }
        wav.finalize().unwrap();
    } else {
        fs::copy(
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../tests/fixtures")
                .join(name),
            &path,
        )
        .unwrap();
    }
    path
}

fn art(width: u32, height: u32, bar: u32) -> Vec<u8> {
    let img = image::RgbImage::from_fn(width, height, |x, y| {
        if y < bar || y >= height - bar {
            image::Rgb([0u8; 3])
        } else if x < width / 8 {
            image::Rgb([0, 255, 0])
        } else {
            image::Rgb([255, 0, 0])
        }
    });
    let mut buffer = Cursor::new(Vec::new());
    img.write_to(&mut buffer, image::ImageFormat::Png).unwrap();
    buffer.into_inner()
}

fn render(path: &Path) -> Vec<f32> {
    let mut engine = sauce_dsp::AudioRenderEngine::open(path, 44100).unwrap();
    engine.play();
    let mut output = vec![0.; 88200];
    let status = engine.render_frames(&mut output);
    assert!(status.ended && status.frames_rendered > 0);
    output.truncate(status.frames_rendered * 2);
    output
}

fn round_trip(name: &str, codec: &str) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = fixture(dir.path(), name);
    let pcm = render(&path);
    let patch = MetadataPatch {
        title: Some("  Espresso  ".into()),
        artist: Some("Caffè".into()),
        album: Some("One".into()),
        album_artist: Some("Various".into()),
        year: Some(2024),
        genre: Some("Jazz".into()),
        bpm: Some(123),
        musical_key: Some("F#m".into()),
    };
    write_track_metadata(&path, patch)?;
    save_lyrics(&path, "[00:00.10]Caffè\n[00:00.22]行", false)?;
    write_cover_art(&path, &art(180, 120, 20))?;
    write_track_metadata(
        &path,
        MetadataPatch {
            title: Some("New".into()),
            ..Default::default()
        },
    )?;
    let meta = read_track_metadata(&path)?;
    assert_eq!(meta.title, "New", "{meta:?}");
    assert_eq!(meta.artist, "Caffè");
    assert_eq!(meta.album, "One");
    assert_eq!(meta.album_artist, "Various");
    assert_eq!(meta.year, Some(2024), "{meta:?}");
    assert_eq!(meta.genre, "Jazz");
    assert_eq!(meta.bpm, Some(123), "{meta:?}");
    assert_eq!(meta.musical_key, "F#m");
    assert_eq!(meta.codec, codec);
    assert!(meta.duration_secs > 0. && meta.has_cover, "{meta:?}");
    assert_eq!(meta.lyrics_mode, LyricsMode::Synced, "{meta:?}");
    let lyrics = load_lyrics(&path)?;
    assert_eq!(lyrics.lines[1].text, "行");
    assert_eq!(lyrics.lines[0].time_secs, Some(0.1));
    let bytes = read_cover_art(&path).unwrap();
    assert_eq!(image::guess_format(&bytes)?, image::ImageFormat::Jpeg);
    let img = image::load_from_memory(&bytes)?.to_rgb8();
    assert_eq!(img.dimensions(), (80, 80));
    assert!(img.pixels().all(|p| p[0] > 245));
    save_lyrics(&path, "Just plain", true)?;
    assert_eq!(load_lyrics(&path)?.raw_text, "Just plain");
    assert!(!path.with_extension("lrc").exists());
    let after = render(&path);
    assert_eq!(after.len(), pcm.len());
    assert!(after == pcm, "Audio changed after tagging {name}");
    if name.ends_with("mp3") {
        assert_eq!(&fs::read(&path)?[..4], b"ID3\x03");
    }
    assert_eq!(fs::read_dir(dir.path())?.count(), 1);
    Ok(())
}

#[test]
fn mp3_v23() -> Result<()> {
    round_trip("tone.mp3", "MP3")
}
#[test]
fn wav_id3() -> Result<()> {
    round_trip("tone.wav", "WAV")
}
#[test]
fn alac_m4a() -> Result<()> {
    round_trip("tone-alac.m4a", "ALAC")
}
#[test]
fn aac_m4a() -> Result<()> {
    round_trip("silence-aac.m4a", "AAC")
}
#[test]
fn flac() -> Result<()> {
    round_trip("tone.flac", "FLAC")
}
#[test]
fn ogg() -> Result<()> {
    round_trip("tone.ogg", "VORBIS")
}

#[test]
fn failed_edits_leave_original_untouched() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = fixture(dir.path(), "tone.wav");
    let before = fs::read(&path)?;
    assert!(write_cover_art(&path, b"bad").is_err());
    assert!(write_track_metadata(
        &path,
        MetadataPatch {
            year: Some(17),
            ..Default::default()
        }
    )
    .is_err());
    assert!(save_lyrics(&path, "[999999:00.00]Out of range", true).is_err());
    assert_eq!(fs::read(&path)?, before);
    assert_eq!(fs::read_dir(dir.path())?.count(), 1);
    Ok(())
}

#[test]
fn large_cover_is_downsized() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = fixture(dir.path(), "large.wav");
    write_cover_art(&path, &art(1250, 1010, 0))?;
    let img = image::load_from_memory(&read_cover_art(path).unwrap())?;
    assert_eq!((img.width(), img.height()), (1000, 1000));
    Ok(())
}

#[test]
fn lyrics_priority_and_sidecar_replacement() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = fixture(dir.path(), "song.wav");
    assert_eq!(load_lyrics(&path)?.mode, LyricsMode::None);
    fs::write(path.with_extension("txt"), "Plain sidecar")?;
    assert_eq!(load_lyrics(&path)?.raw_text, "Plain sidecar");
    save_lyrics(&path, "Plain embedded", false)?;
    assert_eq!(load_lyrics(&path)?.raw_text, "Plain embedded");
    save_lyrics(&path, "[00:00.12]Embedded", true)?;
    let lrc = path.with_extension("lrc");
    assert_eq!(fs::read_to_string(&lrc)?, "[00:00.12]Embedded");
    fs::write(&lrc, "[00:00.17]Override")?;
    assert_eq!(load_lyrics(&path)?.lines[0].text, "Override");
    save_lyrics(&path, "[00:00.11]Updated", true)?;
    assert_eq!(fs::read_to_string(&lrc)?, "[00:00.11]Updated");
    fs::remove_file(lrc)?;
    assert_eq!(load_lyrics(&path)?.lines[0].text, "Updated");
    let tag = id3::Tag::read_from_path(&path)?;
    assert_eq!(tag.lyrics().next().unwrap().text, "Updated");
    assert_eq!(tag.synchronised_lyrics().next().unwrap().content[0].0, 110);
    Ok(())
}

#[test]
fn embedded_timed_uslt_and_mpeg_sylt_precedence() -> Result<()> {
    use id3::{
        frame::{Lyrics, SynchronisedLyrics, SynchronisedLyricsType, TimestampFormat},
        TagLike,
    };
    let dir = tempfile::tempdir()?;
    let path = fixture(dir.path(), "tone.mp3");
    let mut tag = id3::Tag::new();
    for (lang, text) in [("eng", "Plain"), ("ita", "[00:00.01]Timed")] {
        tag.add_frame(Lyrics {
            lang: lang.into(),
            description: String::new(),
            text: text.into(),
        });
    }
    tag.write_to_path(&path, id3::Version::Id3v23)?;
    let timed = load_lyrics(&path)?;
    assert_eq!(timed.mode, LyricsMode::Synced);
    assert_eq!(timed.lines[0].text, "Timed");
    tag.add_frame(SynchronisedLyrics {
        lang: "eng".into(),
        timestamp_format: TimestampFormat::Mpeg,
        content_type: SynchronisedLyricsType::Lyrics,
        description: String::new(),
        content: vec![(2, "Later".into()), (1, "First".into())],
    });
    tag.write_to_path(&path, id3::Version::Id3v23)?;
    let data = load_lyrics(&path)?;
    assert_eq!(data.lines[0].text, "First");
    assert_eq!(data.lines[0].time_secs, Some(1152. / 44100.));
    Ok(())
}

#[test]
fn lrc_multi_stamp_word_tags_and_nudges() {
    let raw = "\u{feff}[ar:Artist]\r\n[01:00.125][00:00.02]<00:00.02>Hi\n[00:30:50]Yo";
    let data = parse_lyrics(raw);
    assert_eq!(data.lines.len(), 3);
    assert_eq!(data.lines[0].text, "Hi");
    assert_eq!(data.lines[1].time_secs, Some(30.5));
    assert_eq!(data.lines[2].time_secs, Some(60.125));
    assert_eq!(
        shift_lrc_timestamps(raw, -0.1),
        "\u{feff}[ar:Artist]\r\n[01:00.025][00:00.00]<00:00.00>Hi\n[00:30.40]Yo"
    );
    assert_eq!(shift_lrc_timestamps("[00:59.90]a", 0.1), "[01:00.00]a");
    assert_eq!(shift_lrc_timestamps("hey", 0.1), "hey");
    assert_eq!(parse_lyrics("[Verse 1]\nHey").mode, LyricsMode::Plain);
}
