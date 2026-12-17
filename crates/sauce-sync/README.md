# sauce-sync

The sender reads existing library files. Each receiver stores a local copy in its own music directory. No account, object storage, separate blob database or HTTP file server is required.

## Two-terminal smoke test

Run both PowerShell terminals from the workspace root. Use two different databases and a dedicated output directory. With `--loopback`, iroh binds only to localhost and uses no relay or public address lookup.

Start the sender using the included audio fixtures or substitute your own music directory.

```powershell
cargo run -p sauce-sync --example sync_smoke -- sender --db .\target\pc.db --dir .\tests\fixtures --loopback
```

In the second terminal, paste the complete ticket when prompted. Keep tickets private. The CLI passes the ticket as a process argument during enrollment.

```powershell
$ticket = Read-Host "Pairing ticket"
cargo run -p sauce-sync --example sync_smoke -- receiver --db .\target\phone.db --dir .\target\phone-music --ticket $ticket --loopback --watch --include-stems
```

The sender checks its top-level music folder every two seconds for additions and saves. For `beat.wav` it picks up `beat.lrc` and optional WAVs named `vocals`, `drums`, `bass` and `other` under `beat.stems`. The smoke index uses the filename as the title and retains the asset ID for in-place saves. Use a disposable music folder for edit tests. Stop the receiver with Ctrl+C, leave the sender running and repeat without a ticket to check that unchanged files transfer zero bytes.

```powershell
cargo run -p sauce-sync --example sync_smoke -- receiver --db .\target\phone.db --dir .\target\phone-music --loopback --include-stems
```

Omit `--loopback` on both devices for normal networking. The default iroh N0 preset uses endpoint address publication and lookup, direct connectivity when available and relay fallback for encrypted traffic. A relay can carry traffic and see connection metadata. The application never uploads media to a cloud storage service. Loopback uses ephemeral ports and has no address discovery, so restarting a loopback sender can require a new ticket.

## Host integration

Use a Tokio runtime. Start one node per device database. The node accepts an `Arc<std::sync::Mutex<SauceDb>>`. Release database guards before awaiting any node method.

```rust
use sauce_sync::{Role, SharedDb, SyncConfig, SyncNode, SyncError};

async fn start_phone(db: SharedDb, key: [u8; 32]) -> Result<SyncNode, SyncError> {
    let mut config = SyncConfig::new("Phone", Role::Receiver, "music");
    config.storage_key = Some(key.into());
    config.include_stems = true;
    SyncNode::start(config, db).await
}
```

1. Use `Role::Sender` for the PC. Call `create_pairing_ticket()` once per receiver and deliver the string privately by copy-paste or QR. Tickets expire after ten minutes, use once, disablement or issuer shutdown. The issuer must be running during redemption.
2. Subscribe with `subscribe_events()` before calling `pair_with_ticket(ticket).await` or its alias `accept_pairing_ticket`. Then call `sync_now().await`. Keep the node alive for incoming pushes. Receivers also refresh every 30 seconds by default. Change `refresh_interval` or set it to `None` to disable periodic pulls. Mobile hosts must arrange execution while the OS allows networking.
3. After the editor closes its output file, update the row with the new BLAKE3 digest and the same UUID using `upsert_asset` or `save_asset_with_stems`. The latter replaces the entire stem set. For audio-only external saves, `bump_asset_version` also hashes the file. Run blocking file work off the UI thread.
4. Await `notify_asset_updated(sauce_id)` for one changed asset or `notify_library_changed()` for a full manifest on a worker. Pushes fan out to all eligible receivers and await acknowledgements. `SyncSummary` distinguishes assets from individual audio, lyric and stem files. With mixed results, successful counts and `peers_failed` are returned together. If every contacted peer fails, the operation returns an error.
5. Use `set_sync_enabled(false).await` to persistently stop transfers and close active sessions. Use `SyncNode::remove_paired_peer` to revoke trust and close a peer's sessions, or `SauceDb::set_peer_auto_sync` to toggle automatic transfers. Call `shutdown().await` to stop background tasks and close the endpoint.

## Trust and storage

Use a stable, random 32-byte wrapping key protected by the host keystore for production. The SQLite rows hold the XChaCha20-Poly1305 encrypted Ed25519 secret and individual pairing secrets. The device ID, name, sync toggle, addresses and library metadata are ordinary SQLite values. With no host key, a file database gets a separate `.sauce-key` file beside it. Keep that folder private. Anyone who obtains both files can unlock the secrets. In-memory databases use a process-local wrapping key. Losing the wrapping key prevents reopening that identity.

Tickets are URL-safe Base64 JSON containing a random 32-byte secret. Treat them like passwords. Enrollment is the only exchange allowed for an unknown endpoint, and requires proof of a pending invitation. Subsequent sessions require the paired iroh endpoint ID, stored role and a keyed BLAKE3 proof covering the Hello fields and QUIC TLS exporter. The secret itself is never sent in Hello. The ALPN is `/sauce/sync/1`.

The default `DirectPairingProvider` reads enabled peers and their latest address hints from SQLite. A future Supabase adapter can implement `DiscoveryProvider` and be passed through `SyncConfig::discovery`. Its `report_presence` receives reachability data and its `list_target_peers` returns address hints. It cannot grant trust or override the stored peer role.

## Transfer semantics

- Each bidirectional stream carries four-byte big-endian length-prefixed JSON control frames. A receiver requests a specific offered ID and version. Binary data follows in audio, optional LRC and requested stem order, with exact byte counts from the manifest. File I/O uses 64 KiB buffers. Control frames are limited to 16 MiB and the default per-asset limit is 32 GiB.
- New and newer assets transfer automatically. Equal versions repair differing audio hashes, missing files, changed sidecars and requested stem sets. Older versions never overwrite newer local revisions. A bidirectional pairing follows the same rule with the current sender authoritative for an equal-version hash conflict. The protocol does not propagate deletions.
- A receiver stages `<uuid>.part` and separate sidecar and stem parts. Only validated UUIDs, allowed audio extensions and known stem names determine target paths. The receiver verifies all BLAKE3 digests before replacing any file. Published names remain stable across revisions, for example `<uuid>.wav`, `<uuid>.lrc` and `<uuid>.bass.wav`.
- Temporary sibling `.bak` hard links allow atomic replacement and rollback. On filesystems that reject hard links, the receiver first renames the old file to the backup and then renames the verified `.part` into place. That fallback briefly leaves the destination name absent. It restores the backup on installation or database failure and deletes it on success. Audio publishes last and a SQLite transaction imports the exact source version and stems. A process kill can interrupt publication between filesystem and SQLite operations. Stop the node and inspect leftover `.part` and `.bak` files before retrying.
