use crate::{
    lyrics::{self, LyricsMode},
    Result,
    TagError::Invalid,
};
use id3::TagLike;
use image::{
    codecs::jpeg::JpegEncoder, imageops::FilterType, DynamicImage, ImageDecoder, ImageReader,
};
use lofty::{
    config::{ParseOptions, WriteOptions},
    file::{AudioFile, FileType, TaggedFile, TaggedFileExt},
    picture::{MimeType, Picture, PictureType},
    prelude::{Accessor, ItemKey, TagExt},
    tag::{Tag, TagType},
};
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    io::{self, Cursor, Seek},
    path::Path,
};
use tempfile::NamedTempFile;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TrackMetadata {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: String,
    pub year: Option<u32>,
    pub genre: String,
    pub bpm: Option<u32>,
    pub musical_key: String,
    pub duration_secs: f64,
    pub codec: String,
    pub has_cover: bool,
    pub lyrics_mode: LyricsMode,
}

/// Absent fields are untouched. Empty text and numeric zero clear a field.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct MetadataPatch {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<u32>,
    pub genre: Option<String>,
    pub bpm: Option<u32>,
    pub musical_key: Option<String>,
}

fn cover(file: &TaggedFile) -> Option<&Picture> {
    let pictures = || {
        file.primary_tag()
            .into_iter()
            .chain(file.tags())
            .flat_map(Tag::pictures)
    };
    pictures()
        .find(|p| p.pic_type() == PictureType::CoverFront)
        .or_else(|| pictures().next())
}

pub fn read_cover_art(path: impl AsRef<Path>) -> Option<Vec<u8>> {
    try_read_cover_art(path).ok().flatten()
}

/// Distinguish a missing picture from an unreadable audio file.
pub fn try_read_cover_art(path: impl AsRef<Path>) -> Result<Option<Vec<u8>>> {
    let file = lofty::read_from_path(path)?;
    Ok(cover(&file).map(|p| p.data().to_vec()))
}

pub fn read_track_metadata(path: impl AsRef<Path>) -> Result<TrackMetadata> {
    let path = path.as_ref();
    let file = lofty::read_from_path(path)?;
    let tags = || file.primary_tag().into_iter().chain(file.tags());
    let text = |key| {
        tags()
            .find_map(|tag| tag.get_string(key))
            .map(str::to_owned)
    };
    let codec = match file.file_type() {
        FileType::Mp4 => {
            let mp4 = lofty::mp4::Mp4File::read_from(
                &mut File::open(path)?,
                ParseOptions::new().read_tags(false),
            )?;
            mp4.properties()
                .codec()
                .map_or_else(|| "M4A".into(), |codec| format!("{codec:?}"))
        }
        FileType::Mpeg => "MP3".into(),
        FileType::Vorbis => "VORBIS".into(),
        kind => format!("{kind:?}").to_uppercase(),
    };
    Ok(TrackMetadata {
        title: text(ItemKey::TrackTitle).unwrap_or_else(|| {
            path.file_stem()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned()
        }),
        artist: text(ItemKey::TrackArtist).unwrap_or_else(|| "Unknown artist".into()),
        album: text(ItemKey::AlbumTitle).unwrap_or_default(),
        album_artist: text(ItemKey::AlbumArtist).unwrap_or_default(),
        year: tags().find_map(Tag::date).map(|d| u32::from(d.year)),
        genre: tags()
            .find_map(|t| t.genre().map(|g| g.into_owned()))
            .unwrap_or_default(),
        bpm: text(ItemKey::IntegerBpm)
            .or_else(|| text(ItemKey::Bpm))
            .and_then(|b| b.parse().ok()),
        musical_key: text(ItemKey::InitialKey).unwrap_or_default(),
        duration_secs: file.properties().duration().as_secs_f64(),
        codec,
        has_cover: cover(&file).is_some(),
        lyrics_mode: lyrics::read_with_tags(path, &file)?.mode,
    })
}

pub(crate) fn stage(path: &Path) -> Result<NamedTempFile> {
    let parent = path.parent().ok_or(Invalid("Missing destination"))?;
    Ok(tempfile::Builder::new()
        .prefix(".sauce-")
        .suffix(".part")
        .tempfile_in(parent)?)
}

pub(crate) fn publish(temp: NamedTempFile, path: &Path) -> Result<()> {
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|e| e.error)?;
    Ok(())
}

pub(crate) fn edit_copy(path: &Path, edit: impl FnOnce(&mut File) -> Result<()>) -> Result<()> {
    let path = path.canonicalize()?;
    let mut source = File::open(&path)?;
    let permissions = source.metadata()?.permissions();
    if permissions.readonly() {
        return Err(Invalid("Read-only audio file"));
    }
    let mut temp = stage(&path)?;
    io::copy(&mut source, &mut temp)?;
    drop(source);
    temp.rewind()?;
    edit(temp.as_file_mut())?;
    temp.as_file().set_permissions(permissions)?;
    publish(temp, &path)
}

pub(crate) fn edit_id3(path: &Path, edit: impl FnOnce(&mut id3::Tag) -> Result<()>) -> Result<()> {
    let mut tag = id3::no_tag_ok(id3::Tag::read_from_path(path))?.unwrap_or_default();
    edit(&mut tag)?;
    edit_copy(path, |out| {
        tag.write_to_file(out, id3::Version::Id3v23)?;
        Ok(())
    })
}

pub(crate) fn edit_tag(
    path: &Path,
    mut file: TaggedFile,
    edit: impl FnOnce(&mut Tag) -> Result<()>,
) -> Result<()> {
    let mut tag = file
        .remove(file.primary_tag_type())
        .unwrap_or_else(|| Tag::new(file.primary_tag_type()));
    edit(&mut tag)?;
    edit_copy(path, |out| {
        tag.save_to(out, WriteOptions::new())?;
        Ok(())
    })
}

pub fn write_track_metadata(path: impl AsRef<Path>, patch: MetadataPatch) -> Result<()> {
    let path = path.as_ref();
    let file = lofty::read_from_path(path)?;
    if patch
        .year
        .is_some_and(|v| v != 0 && !(1000..=9999).contains(&v))
    {
        return Err(Invalid("Expected a four digit year"));
    }
    if file.primary_tag_type() == TagType::Id3v2 {
        return edit_id3(path, |tag| {
            if patch.year.is_some() {
                tag.remove("TDRC");
            }
            for (id, value) in [
                ("TIT2", patch.title),
                ("TPE1", patch.artist),
                ("TALB", patch.album),
                ("TPE2", patch.album_artist),
                ("TCON", patch.genre),
                ("TKEY", patch.musical_key),
                ("TYER", patch.year.map(number_text)),
                ("TBPM", patch.bpm.map(number_text)),
            ] {
                if let Some(value) = value {
                    tag.remove(id);
                    if !value.trim().is_empty() {
                        tag.set_text(id, value.trim());
                    }
                }
            }
            Ok(())
        });
    }
    edit_tag(path, file, |tag| {
        for (key, value) in [
            (ItemKey::TrackTitle, patch.title),
            (ItemKey::TrackArtist, patch.artist),
            (ItemKey::AlbumTitle, patch.album),
            (ItemKey::AlbumArtist, patch.album_artist),
            (ItemKey::Genre, patch.genre),
            (ItemKey::InitialKey, patch.musical_key),
        ] {
            if let Some(value) = value {
                tag.remove_key(key);
                if !value.trim().is_empty() && !tag.insert_text(key, value.trim().to_owned()) {
                    return Err(Invalid("Field unsupported by this tag format"));
                }
            }
        }
        if let Some(year) = patch.year {
            if year == 0 {
                tag.remove_date();
            } else {
                let mut date = tag.date().unwrap_or_default();
                date.year = year as u16;
                tag.set_date(date);
            }
        }
        if let Some(bpm) = patch.bpm {
            tag.remove_key(ItemKey::Bpm);
            tag.remove_key(ItemKey::IntegerBpm);
            let key = if tag.tag_type() == TagType::VorbisComments {
                ItemKey::Bpm
            } else {
                ItemKey::IntegerBpm
            };
            if bpm > 0 && !tag.insert_text(key, bpm.to_string()) {
                return Err(Invalid("Unsupported BPM field"));
            }
        }
        Ok(())
    })
}

fn number_text(value: u32) -> String {
    if value == 0 {
        String::new()
    } else {
        value.to_string()
    }
}

fn square_jpeg(bytes: &[u8]) -> Result<Vec<u8>> {
    let mut decoder = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()?
        .into_decoder()?;
    let orientation = decoder.orientation()?;
    let mut img = DynamicImage::from_decoder(decoder)?;
    img.apply_orientation(orientation);
    if img.color().has_alpha() {
        let mut pixels = img.to_rgba8();
        for p in pixels.pixels_mut() {
            let a = u16::from(p[3]);
            for c in &mut p.0[..3] {
                *c = (255 - ((255 - u16::from(*c)) * a + 127) / 255) as u8;
            }
        }
        img = DynamicImage::ImageRgba8(pixels);
    }
    let img = img.into_rgb8();
    let (width, height) = img.dimensions();
    if width == 0 || height == 0 {
        return Err(Invalid("Empty image"));
    }
    let visible = |y| {
        img.rows().nth(y as usize).unwrap().any(|p| {
            let [r, g, b] = p.0.map(u32::from);
            299 * r + 587 * g + 114 * b > 16000
        })
    };
    let mut top = (0..height).find(|&y| visible(y)).unwrap_or(0);
    let mut bottom = (0..height).rfind(|&y| visible(y)).map_or(height, |y| y + 1);
    // Ignore near-black photos and edge noise thinner than 3% of the height.
    if bottom - top < height.div_ceil(2) {
        top = 0;
        bottom = height;
    }
    if top * 100 < height * 3 {
        top = 0;
    }
    if (height - bottom) * 100 < height * 3 {
        bottom = height;
    }
    let side = width.min(bottom - top);
    let mut square = image::imageops::crop_imm(
        &img,
        (width - side) / 2,
        top + (bottom - top - side) / 2,
        side,
        side,
    )
    .to_image();
    if side > 1000 {
        square = image::imageops::resize(&square, 1000, 1000, FilterType::Lanczos3);
    }
    let mut jpeg = Vec::new();
    JpegEncoder::new_with_quality(&mut jpeg, 90).encode_image(&square)?;
    Ok(jpeg)
}

pub fn write_cover_art(path: impl AsRef<Path>, image_bytes: &[u8]) -> Result<()> {
    let jpeg = square_jpeg(image_bytes)?;
    let path = path.as_ref();
    let file = lofty::read_from_path(path)?;
    if file.primary_tag_type() == TagType::Id3v2 {
        return edit_id3(path, |tag| {
            tag.remove_picture_by_type(id3::frame::PictureType::CoverFront);
            tag.add_frame(id3::frame::Picture {
                mime_type: "image/jpeg".into(),
                picture_type: id3::frame::PictureType::CoverFront,
                description: "Cover".into(),
                data: jpeg,
            });
            Ok(())
        });
    }
    edit_tag(path, file, |tag| {
        tag.remove_picture_type(PictureType::CoverFront);
        if tag.tag_type() == TagType::Mp4Ilst {
            while !tag.pictures().is_empty() {
                tag.remove_picture(0);
            }
        }
        tag.push_picture(
            Picture::unchecked(jpeg)
                .pic_type(PictureType::CoverFront)
                .mime_type(MimeType::Jpeg)
                .build(),
        );
        Ok(())
    })
}
