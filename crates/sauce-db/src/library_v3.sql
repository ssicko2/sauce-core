ALTER TABLE assets ADD COLUMN has_cover INTEGER NOT NULL DEFAULT 0 CHECK(has_cover IN (0,1));
ALTER TABLE assets ADD COLUMN lrc_blake3 TEXT;
CREATE INDEX assets_by_path ON assets(file_path);
PRAGMA user_version = 3;
