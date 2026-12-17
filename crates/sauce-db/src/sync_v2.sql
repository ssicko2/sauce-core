-- Unenrolled v1 rows retain their cursors but cannot authenticate.
ALTER TABLE sync_peers RENAME COLUMN peer_id TO peer_endpoint_id;
ALTER TABLE sync_peers RENAME COLUMN name TO device_name;
ALTER TABLE sync_peers ADD COLUMN role TEXT CHECK(role IN ('Sender','Receiver','Bidirectional'));
ALTER TABLE sync_peers ADD COLUMN pair_secret TEXT;
ALTER TABLE sync_peers ADD COLUMN last_addr_json TEXT;
ALTER TABLE sync_peers ADD COLUMN last_seen_at INTEGER;
ALTER TABLE sync_peers ADD COLUMN auto_sync INTEGER NOT NULL DEFAULT 0 CHECK(auto_sync IN (0,1));
PRAGMA user_version = 2;
