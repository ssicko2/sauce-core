use crate::{FfiAssetKind, FfiError, FfiLyricsMode, FfiSauceAsset, SauceCore};
use sauce_tags::{
    fetch::{LyricsCandidate, Provider},
    LyricsData, LyricsLine, LyricsMode, MetadataPatch, TrackMetadata,
};

bridge_enum!(FfiLyricsProvider, Provider, Lrclib, Genius);

impl From<LyricsMode> for FfiLyricsMode {
    fn from(mode: LyricsMode) -> Self {
        match mode {
            LyricsMode::None => Self::None,
            LyricsMode::Plain => Self::Plain,
            LyricsMode::Synced => Self::Synced,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiTrackMetadata {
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
    pub lyrics_mode: FfiLyricsMode,
}
impl From<TrackMetadata> for FfiTrackMetadata {
    fn from(v: TrackMetadata) -> Self {
        Self {
            title: v.title,
            artist: v.artist,
            album: v.album,
            album_artist: v.album_artist,
            year: v.year,
            genre: v.genre,
            bpm: v.bpm,
            musical_key: v.musical_key,
            duration_secs: v.duration_secs,
            codec: v.codec,
            has_cover: v.has_cover,
            lyrics_mode: v.lyrics_mode.into(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record, Default)]
pub struct FfiMetadataPatch {
    /// Library classification, committed with the same revision as the tags.
    pub kind: Option<FfiAssetKind>,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<u32>,
    pub genre: Option<String>,
    pub bpm: Option<u32>,
    pub musical_key: Option<String>,
}
impl From<FfiMetadataPatch> for MetadataPatch {
    fn from(v: FfiMetadataPatch) -> Self {
        Self {
            title: v.title,
            artist: v.artist,
            album: v.album,
            album_artist: v.album_artist,
            year: v.year,
            genre: v.genre,
            bpm: v.bpm,
            musical_key: v.musical_key,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiLyricsLine {
    pub time_secs: Option<f64>,
    pub text: String,
}
impl From<LyricsLine> for FfiLyricsLine {
    fn from(v: LyricsLine) -> Self {
        Self {
            time_secs: v.time_secs,
            text: v.text,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiLyricsData {
    pub mode: FfiLyricsMode,
    pub lines: Vec<FfiLyricsLine>,
    pub raw_text: String,
}
impl From<LyricsData> for FfiLyricsData {
    fn from(v: LyricsData) -> Self {
        Self {
            mode: v.mode.into(),
            lines: v.lines.into_iter().map(Into::into).collect(),
            raw_text: v.raw_text,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfiLyricsCandidate {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_secs: Option<f64>,
    pub duration_diff: Option<f64>,
    pub source: FfiLyricsProvider,
    pub url: Option<String>,
    pub lyrics: FfiLyricsData,
    pub swapped: bool,
}
impl From<LyricsCandidate> for FfiLyricsCandidate {
    fn from(v: LyricsCandidate) -> Self {
        Self {
            title: v.title,
            artist: v.artist,
            album: v.album,
            duration_secs: v.duration_secs,
            duration_diff: v.duration_diff,
            source: v.source.into(),
            url: v.url,
            lyrics: v.lyrics.into(),
            swapped: v.swapped,
        }
    }
}

#[uniffi::export]
impl SauceCore {
    pub fn read_track_metadata(&self, audio_path: String) -> Result<FfiTrackMetadata, FfiError> {
        Ok(sauce_tags::read_track_metadata(audio_path)?.into())
    }

    pub fn update_asset_metadata(
        &self,
        sauce_id: String,
        patch: FfiMetadataPatch,
    ) -> Result<FfiSauceAsset, FfiError> {
        self.edit_asset(&sauce_id, patch.kind, |path| {
            sauce_tags::write_track_metadata(path, patch.into())
        })
    }

    pub fn read_cover_art(&self, audio_path: String) -> Result<Option<Vec<u8>>, FfiError> {
        Ok(sauce_tags::try_read_cover_art(audio_path)?)
    }

    pub fn update_asset_cover_art(
        &self,
        sauce_id: String,
        image_bytes: Vec<u8>,
    ) -> Result<FfiSauceAsset, FfiError> {
        self.edit_asset(&sauce_id, None, |path| {
            sauce_tags::write_cover_art(path, &image_bytes)
        })
    }

    pub fn load_lyrics(&self, audio_path: String) -> Result<FfiLyricsData, FfiError> {
        Ok(sauce_tags::load_lyrics(audio_path)?.into())
    }

    pub fn save_asset_lyrics(
        &self,
        sauce_id: String,
        raw_text: String,
        write_sidecar_lrc: bool,
    ) -> Result<FfiSauceAsset, FfiError> {
        self.edit_asset(&sauce_id, None, |path| {
            sauce_tags::save_lyrics(path, &raw_text, write_sidecar_lrc)
        })
    }

    pub fn shift_lrc_timestamps(&self, raw_lrc: String, offset_secs: f64) -> String {
        sauce_tags::shift_lrc_timestamps(&raw_lrc, offset_secs)
    }

    pub fn fetch_lyrics_candidates(
        &self,
        title: String,
        artist: Option<String>,
        duration_secs: Option<f64>,
    ) -> Result<Vec<FfiLyricsCandidate>, FfiError> {
        Ok(sauce_tags::fetch::search_lyrics_candidates(
            &title,
            artist.as_deref().unwrap_or_default(),
            duration_secs,
        )?
        .into_iter()
        .map(Into::into)
        .collect())
    }
}
