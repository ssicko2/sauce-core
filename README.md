# SAUCE-CORE

Rust 2021 libraries for desktop and mobile hosts. The host owns the audio device, file selection and UI. [`sauce-ffi`](crates/sauce-ffi/README.md) provides the Swift and Kotlin API and a C render hook for native audio callbacks.

The [sauce. iPhone app](apps/sauce-ios/README.md) includes the SwiftUI player, Files integration and PC pairing. Its build guide covers the unsigned GitHub Actions artifact and installation on an iOS 17+ device.

## Playback and export

`sauce-dsp` decodes with Symphonia (`all`). Open tracks and attach stems on a worker. Give the render thread exclusive access to the prepared engine. Apply control changes between pulls.

```rust
use sauce_dsp::{AudioRenderEngine, Result, TimePitchParams};

fn example(path: &std::path::Path) -> Result<f64> {
    let mut engine = AudioRenderEngine::open(path, 48_000)?;
    engine.set_time_pitch_params(TimePitchParams { tempo: 0.5, ..Default::default() });
    engine.seek(12.0)?;
    engine.play();

    // One callback requesting 512 stereo frames.
    let mut output = [0.0; 1024];
    let status = engine.render_frames(&mut output);
    Ok(status.position_secs)
}
```

- Output is interleaved stereo `f32`. Mono duplicates to both channels. For multichannel audio the engine takes the first two channels. Paused and trailing output is zero-filled. `frames_rendered` counts complete music frames.
- `position_secs` is the source position after the last rendered frame. It excludes decoder lookahead and device queue latency. Pause preserves fractional position and processing history. Seeking rounds to a source sample and resets processor history. Playing again after EOF restarts the selected region.
- Trim and loop times use absolute seconds in the original track. Ends are exclusive. Zero ends default to the enclosing boundary. An enabled loop plays its intersection with the trim and blends at the splice without shortening the period. Live tempo changes glide over 40 ms.
- `attach_stems` takes four paths in vocals, drums, bass, other order. The four files must have equal frame counts and use the main track's sample rate. The main track defines the timeline. Missing samples beyond the stem end are silent. Use `set_stem_mix` to change strips or select the original mix.
- Decoded audio stays resident to keep file I/O out of pulls. At 48 kHz one minute of stereo PCM uses about 11 MiB for losslessly representable 16-bit samples or 22 MiB for full floats per track, including each attached stem. Budget for five tracks when mixing stems. Waveform extraction scans incrementally.
- `extract_waveform(path, None)` returns 240 normalized peaks. `get_track_waveform` also returns decoded duration. `export_mix` and `export_mix_with_stems` bounce one trim pass to 24-bit stereo WAV at the source rate with 5 ms fades. They use a same-directory temporary file, sync it and atomically replace the destination.

## Metadata and lyrics

`sauce-tags` uses Lofty, ID3v2.3 for MP3 and WAV, and native MP4 or Vorbis tags for M4A, FLAC and Ogg Vorbis. `MetadataPatch` leaves absent fields alone. Empty strings or zero clear selected fields. Cover writes use an oriented, center-cropped RGB JPEG up to 1000 pixels square.

`load_lyrics` prefers a nonempty LRC sidecar, then SYLT, timestamped embedded text, plain embedded text and finally a TXT sidecar. `save_lyrics` stores plain USLT plus timed SYLT on ID3 files and preserves LRC timestamps in native lyrics fields elsewhere. When enabled, synced saves also update the LRC sidecar. Plain saves and disabled sidecar writes leave any existing sidecar in place, so it still takes precedence. Audio and sidecars are replaced atomically per file. A failure during the second rename can leave the audio updated alone.

Run `fetch::search_lyrics_candidates` or `fetch::fetch_lyrics` on a blocking worker. Requests use rustls. The version picker prefers synced LRCLIB results, then close duration matches. Missing results trigger verified Genius song page lookup and a retry with reversed credits. The tests inject offline responses.

## Library

`sauce-db` uses bundled SQLite with foreign keys and schema version 3. Opening a version 1 or 2 library applies the remaining migrations in one transaction. Version 3 indexes file paths and stores cover presence and sidecar hashes. Existing rows get those details on reindex. Open a file with `SauceDb::open` or use `SauceDb::in_memory`. Pass the result of `hash_file_blake3` to `SauceAsset::new`. Hash again after embedded edits, because the digest covers all file bytes. `upsert_asset` returns the saved row and increments the persisted version on every update. `bump_asset_version` refreshes the digest of an existing file after an external edit. `get_sync_manifest` returns live asset IDs, versions and hashes in ID order. Database deletion removes the record and its stem and playlist references. The mobile bridge also offers explicit file deletion.

## Device sync

[`sauce-sync`](crates/sauce-sync/README.md) pairs devices using a single-use ticket, exchanges library manifests over authenticated iroh QUIC connections and streams verified files straight to the receiving library. See the [two-terminal walkthrough](crates/sauce-sync/README.md#two-terminal-smoke-test) for a local Windows test.

## Verification

```sh
cargo test --workspace
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo tree --workspace --locked --target aarch64-apple-ios -e normal,no-proc-macro
cargo tree --workspace --locked --target aarch64-linux-android -e normal,no-proc-macro
```

These checks resolve the mobile runtime dependencies. Add host tools with `-e normal,build`. On Windows, UniFFI procedural macros use the host version of `tempfile` and the Android JNI build script uses the host version of `walkdir`. Their Windows dependencies run on the build machine. Device builds also require the target Rust standard library, the Apple SDK or Android NDK, and a target C compiler for bundled SQLite and the TLS provider.

The shared fixtures under `tests/fixtures` contain synthetic audio. The ALAC tone comes from the SaucePlayer test suite. MP3, FLAC, Ogg Vorbis and AIFF use a 440 Hz tone. The AAC container holds 20 silent AAC-LC packets. Tests generate WAV inputs with Hound and edit only temporary copies.
