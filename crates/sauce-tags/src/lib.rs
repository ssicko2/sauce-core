//! Local library metadata, synchronized lyrics, and keyless lyric providers.
pub mod fetch;
pub mod lyrics;
pub mod tags;

pub use lyrics::{
    load_lyrics, parse_lyrics, save_lyrics, shift_lrc_timestamps, LyricsData, LyricsLine,
    LyricsMode,
};
pub use tags::{
    read_cover_art, read_track_metadata, try_read_cover_art, write_cover_art, write_track_metadata,
    MetadataPatch, TrackMetadata,
};

#[derive(Debug, thiserror::Error)]
pub enum TagError {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Metadata(#[from] lofty::error::FileParseError),
    #[error(transparent)]
    Write(#[from] lofty::error::FileEncodingError),
    #[error(transparent)]
    Id3(#[from] id3::Error),
    #[error(transparent)]
    Image(#[from] image::ImageError),
    #[error("{0}")]
    Invalid(&'static str),
}
pub type Result<T> = std::result::Result<T, TagError>;
