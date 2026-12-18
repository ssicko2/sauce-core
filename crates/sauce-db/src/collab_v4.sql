CREATE TABLE collab_drops (
    drop_id TEXT PRIMARY KEY NOT NULL,
    direction TEXT NOT NULL CHECK(direction IN ('outgoing','incoming')),
    title TEXT NOT NULL,
    extra_key TEXT NOT NULL,
    owner_handle TEXT NOT NULL,
    sender_node_id TEXT NOT NULL,
    share_secret TEXT NOT NULL CHECK(length(share_secret)=64),
    scoped_ticket TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1 CHECK(version BETWEEN 1 AND 4294967295),
    is_active INTEGER NOT NULL DEFAULT 1 CHECK(is_active IN (0,1)),
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

-- Remote IDs are meaningful only within one drop. A local library ID is
-- allocated independently, even if the same recording arrives in two drops.
ALTER TABLE assets ADD COLUMN source_drop_id TEXT REFERENCES collab_drops;
ALTER TABLE assets ADD COLUMN source_track_id TEXT;
CREATE UNIQUE INDEX assets_drop_origin ON assets(source_drop_id, source_track_id)
    WHERE source_drop_id IS NOT NULL;

CREATE TABLE collab_drop_tracks (
    drop_id TEXT NOT NULL REFERENCES collab_drops ON DELETE CASCADE,
    track_id TEXT NOT NULL REFERENCES assets ON DELETE CASCADE,
    added_at INTEGER NOT NULL,
    PRIMARY KEY (drop_id, track_id)
) STRICT;
CREATE INDEX collab_membership ON collab_drop_tracks(track_id);

CREATE TABLE collab_drop_peers (
    drop_id TEXT NOT NULL REFERENCES collab_drops ON DELETE CASCADE,
    peer_node_id TEXT NOT NULL,
    peer_handle TEXT,
    status TEXT NOT NULL CHECK(status IN ('authorized','revoked')),
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (drop_id, peer_node_id)
) STRICT;

-- Invalidate snapshots even when the producer edits or deletes a track
-- through the ordinary library APIs instead of the drop editor.
CREATE TRIGGER collab_revision AFTER UPDATE OF version, blake3_hash ON assets
BEGIN
    UPDATE collab_drops SET version=version+1, updated_at=NEW.updated_at
    WHERE direction='outgoing' AND is_active=1 AND drop_id IN
        (SELECT drop_id FROM collab_drop_tracks WHERE track_id=NEW.sauce_id);
END;
CREATE TRIGGER collab_deletion BEFORE DELETE ON assets
BEGIN
    UPDATE collab_drops SET version=version+1, updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
    WHERE direction='outgoing' AND is_active=1 AND drop_id IN
        (SELECT drop_id FROM collab_drop_tracks WHERE track_id=OLD.sauce_id);
END;

PRAGMA user_version = 4;
