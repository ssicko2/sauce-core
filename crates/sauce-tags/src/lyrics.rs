use crate::{tags, Result, TagError::Invalid};
use id3::{
    frame::{Lyrics, SynchronisedLyrics, SynchronisedLyricsType, TimestampFormat},
    TagLike,
};
use lofty::{
    file::{AudioFile, TaggedFile, TaggedFileExt},
    tag::{ItemKey, TagType},
};
use regex::{Captures, Regex};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Write},
    path::Path,
    sync::LazyLock,
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LyricsMode {
    Synced,
    Plain,
    #[default]
    None,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LyricsLine {
    pub time_secs: Option<f64>,
    pub text: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct LyricsData {
    pub mode: LyricsMode,
    pub lines: Vec<LyricsLine>,
    pub raw_text: String,
}

static STAMP: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"[\[<]([0-9]{1,9}):([0-5][0-9])(?:[.:]([0-9]{1,3}))?[\]>]").unwrap()
});
static META: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^\[(?:ar|al|ti|au|by|length|offset|re|ve|la|id):[^\]]*\]$").unwrap()
});

fn millis(cap: &Captures<'_>) -> i64 {
    let fraction = cap.get(3).map_or(0, |f| {
        f.as_str().parse::<i64>().unwrap() * 10i64.pow(3 - f.len() as u32)
    });
    cap[1].parse::<i64>().unwrap() * 60000 + cap[2].parse::<i64>().unwrap() * 1000 + fraction
}

fn valid(cap: &Captures<'_>) -> bool {
    cap[0].starts_with('[') == cap[0].ends_with(']')
}

fn stamp(ms: i64, word: bool, precise: bool) -> String {
    let (a, b) = if word { ('<', '>') } else { ('[', ']') };
    let fraction = if precise || ms % 10 != 0 {
        format!("{:03}", ms % 1000)
    } else {
        format!("{:02}", ms % 1000 / 10)
    };
    format!("{a}{:02}:{:02}.{fraction}{b}", ms / 60000, ms / 1000 % 60)
}

pub fn shift_lrc_timestamps(raw_lrc: &str, offset_secs: f64) -> String {
    if !offset_secs.is_finite() || offset_secs == 0. {
        return raw_lrc.to_owned();
    }
    let delta = (offset_secs * 1000.).round() as i64;
    STAMP
        .replace_all(raw_lrc, |cap: &Captures<'_>| {
            if !valid(cap) {
                return cap[0].to_owned();
            }
            stamp(
                millis(cap).saturating_add(delta).max(0),
                cap[0].starts_with('<'),
                cap.get(3).is_some_and(|f| f.len() == 3),
            )
        })
        .into_owned()
}

fn clean(text: &str) -> String {
    text.trim_start_matches('\u{feff}')
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .trim()
        .to_owned()
}

pub fn parse_lyrics(text: &str) -> LyricsData {
    let raw_text = clean(text);
    let mut plain = Vec::new();
    let mut timed = Vec::new();
    for line in raw_text
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !META.is_match(s))
    {
        let words = STAMP.replace_all(line, "");
        for cap in STAMP
            .captures_iter(line)
            .filter(|c| valid(c) && c[0].starts_with('['))
        {
            timed.push(LyricsLine {
                time_secs: Some(millis(&cap) as f64 / 1000.),
                text: words.trim().to_owned(),
            });
        }
        plain.push(LyricsLine {
            time_secs: None,
            text: line.into(),
        });
    }
    let (mode, lines) = if !timed.is_empty() {
        timed.sort_by(|a, b| a.time_secs.partial_cmp(&b.time_secs).unwrap());
        (LyricsMode::Synced, timed)
    } else if !plain.is_empty() {
        (LyricsMode::Plain, plain)
    } else {
        (LyricsMode::None, Vec::new())
    };
    LyricsData {
        mode,
        lines,
        raw_text,
    }
}

fn sidecar(path: &Path, ext: &str) -> Result<Option<LyricsData>> {
    let bytes = match fs::read(path.with_extension(ext)) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let text = if bytes.starts_with(&[255, 254]) || bytes.starts_with(&[254, 255]) {
        let decode = if bytes[0] == 255 {
            u16::from_le_bytes
        } else {
            u16::from_be_bytes
        };
        String::from_utf16_lossy(
            &bytes[2..]
                .as_chunks::<2>()
                .0
                .iter()
                .copied()
                .map(decode)
                .collect::<Vec<_>>(),
        )
    } else {
        String::from_utf8_lossy(&bytes).into_owned()
    };
    let data = parse_lyrics(&text);
    Ok((data.mode != LyricsMode::None).then_some(data))
}

pub fn load_lyrics(audio_path: impl AsRef<Path>) -> Result<LyricsData> {
    let path = audio_path.as_ref();
    if let Some(side) = sidecar(path, "lrc")? {
        return Ok(side);
    }
    let file = lofty::read_from_path(path)?;
    embedded_or_text(path, &file)
}

pub(crate) fn read_with_tags(path: &Path, file: &TaggedFile) -> Result<LyricsData> {
    if let Some(side) = sidecar(path, "lrc")? {
        return Ok(side);
    }
    embedded_or_text(path, file)
}

fn embedded_or_text(path: &Path, file: &TaggedFile) -> Result<LyricsData> {
    let mut plain = None;
    if let Ok(tag) = id3::Tag::read_from_path(path) {
        for frame in tag.synchronised_lyrics() {
            if frame.content.is_empty() {
                continue;
            }
            let unit = match frame.timestamp_format {
                TimestampFormat::Ms => 0.001,
                TimestampFormat::Mpeg => match file.properties().sample_rate() {
                    Some(r) if r > 0 => (if r >= 32000 { 1152. } else { 576. }) / r as f64,
                    _ => continue,
                },
            };
            let mut lines: Vec<_> = frame
                .content
                .iter()
                .map(|(t, text)| LyricsLine {
                    time_secs: Some(f64::from(*t) * unit),
                    text: text.clone(),
                })
                .collect();
            lines.sort_by(|a, b| a.time_secs.partial_cmp(&b.time_secs).unwrap());
            let raw_text = lines
                .iter()
                .map(|l| {
                    format!(
                        "{}{}",
                        stamp((l.time_secs.unwrap() * 1000.).round() as i64, false, true),
                        l.text
                    )
                })
                .collect::<Vec<_>>()
                .join("\n");
            return Ok(LyricsData {
                mode: LyricsMode::Synced,
                lines,
                raw_text,
            });
        }
        for item in tag.lyrics() {
            let data = parse_lyrics(&item.text);
            if data.mode == LyricsMode::Synced {
                return Ok(data);
            }
            if data.mode == LyricsMode::Plain {
                plain = Some(data);
            }
        }
    }
    for text in file
        .tags()
        .iter()
        .flat_map(|t| t.get_strings(ItemKey::Lyrics))
    {
        let data = parse_lyrics(text);
        if data.mode == LyricsMode::Synced {
            return Ok(data);
        }
        if data.mode == LyricsMode::Plain {
            plain = Some(data);
        }
    }
    if let Some(data) = plain {
        return Ok(data);
    }
    Ok(sidecar(path, "txt")?.unwrap_or_default())
}

fn save_id3(path: &Path, data: &LyricsData) -> Result<()> {
    tags::edit_id3(path, |tag| {
        tag.remove("SYLT");
        tag.remove("USLT");
        let plain = if data.mode == LyricsMode::Synced {
            let mut content = Vec::new();
            for line in &data.lines {
                let ms = (line.time_secs.unwrap() * 1000.).round();
                if ms > u32::MAX as f64 {
                    return Err(Invalid("Timestamp exceeds ID3 range"));
                }
                content.push((ms as u32, line.text.clone()));
            }
            tag.add_frame(SynchronisedLyrics {
                lang: "eng".into(),
                timestamp_format: TimestampFormat::Ms,
                content_type: SynchronisedLyricsType::Lyrics,
                description: String::new(),
                content,
            });
            data.raw_text
                .lines()
                .filter(|l| !META.is_match(l.trim()))
                .map(|line| STAMP.replace_all(line, "").trim().to_owned())
                .collect::<Vec<_>>()
                .join("\n")
        } else {
            data.raw_text.clone()
        };
        if !plain.trim().is_empty() {
            tag.add_frame(Lyrics {
                lang: "eng".into(),
                description: String::new(),
                text: plain.trim().to_owned(),
            });
        }
        Ok(())
    })
}

/// The audio and optional sidecar are each atomically replaced in their own directory.
/// Saving plain lyrics or disabling sidecar writes leaves existing sidecars alone.
pub fn save_lyrics(
    audio_path: impl AsRef<Path>,
    raw_text: &str,
    write_sidecar_lrc: bool,
) -> Result<()> {
    let path = audio_path.as_ref();
    let data = parse_lyrics(raw_text);
    if data.mode == LyricsMode::None || data.raw_text.contains('\0') {
        return Err(Invalid("Empty or invalid lyrics"));
    }
    let side_path = path.with_extension("lrc");
    let side = if write_sidecar_lrc && data.mode == LyricsMode::Synced {
        let mut temp = tags::stage(&side_path)?;
        temp.write_all(data.raw_text.as_bytes())?;
        temp.as_file().sync_all()?;
        Some(temp)
    } else {
        None
    };
    let file = lofty::read_from_path(path)?;
    if file.primary_tag_type() == TagType::Id3v2 {
        save_id3(path, &data)?;
    } else {
        tags::edit_tag(path, file, |tag| {
            if !tag.insert_text(ItemKey::Lyrics, data.raw_text) {
                return Err(Invalid("Unsupported lyrics field"));
            }
            Ok(())
        })?;
    }
    if let Some(temp) = side {
        tags::publish(temp, &side_path)?;
    }
    Ok(())
}
