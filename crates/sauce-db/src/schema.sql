CREATE TABLE assets (
    sauce_id TEXT PRIMARY KEY NOT NULL,
    version INTEGER NOT NULL CHECK (version >= 1),
    blake3_hash TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('song','beat','loop','wip')),
    source TEXT NOT NULL CHECK (source IN ('local','synced','feed')),
    file_path TEXT NOT NULL,
    lrc_path TEXT,
    title TEXT NOT NULL,
    artist TEXT NOT NULL,
    album TEXT NOT NULL,
    bpm REAL CHECK (bpm > 0),
    musical_key TEXT,
    duration_secs REAL NOT NULL CHECK (duration_secs >= 0),
    codec TEXT NOT NULL,
    lyrics_mode TEXT NOT NULL CHECK (lyrics_mode IN ('none','plain','synced')),
    loop_start_ms INTEGER CHECK (loop_start_ms >= 0),
    loop_end_ms INTEGER CHECK (loop_end_ms > 0),
    file_mtime INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    CHECK (loop_start_ms IS NULL AND loop_end_ms IS NULL OR
           loop_start_ms IS NOT NULL AND loop_end_ms IS NOT NULL AND loop_start_ms < loop_end_ms)
) STRICT;

CREATE INDEX assets_recent ON assets(updated_at DESC, sauce_id);
CREATE INDEX assets_hash ON assets(blake3_hash);

CREATE TABLE stems (
    sauce_id TEXT NOT NULL REFERENCES assets ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (name IN ('vocals','drums','bass','other')),
    file_path TEXT NOT NULL,
    blake3_hash TEXT NOT NULL,
    PRIMARY KEY (sauce_id, name)
) STRICT;

CREATE TABLE playlists (
    playlist_id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
    updated_at INTEGER NOT NULL
) STRICT;

CREATE TABLE playlist_items (
    playlist_id TEXT NOT NULL REFERENCES playlists ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    sauce_id TEXT NOT NULL REFERENCES assets ON DELETE CASCADE,
    PRIMARY KEY (playlist_id, position)
) STRICT;

CREATE INDEX playlist_assets ON playlist_items(sauce_id);

CREATE TABLE sync_peers (
    peer_id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    last_sync_at INTEGER,
    sync_cursor TEXT
) STRICT;

CREATE TABLE app_kv (
    key TEXT PRIMARY KEY NOT NULL,
    value TEXT NOT NULL
) STRICT;

PRAGMA user_version = 1;
