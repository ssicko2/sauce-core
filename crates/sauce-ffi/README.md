# sauce-ffi

`SauceCore` is the single UniFFI object for transport controls, the mix, library, tags, lyrics and sync. It owns a SQLite connection, a render registration and one two-worker Tokio runtime. All UniFFI methods are synchronous. Use a host worker for decoding, scanning, edits, export, online searches and sync operations. Cache the render handle on the control thread.

## Generate and verify bindings

From the workspace root on Windows, run `./crates/sauce-ffi/tests/verify-bindings.ps1`. It builds the library, runs both generators and checks representative methods in both outputs. To generate manually on Windows, run

```powershell
cargo build -p sauce-ffi --lib
cargo run -p sauce-ffi --bin uniffi-bindgen -- generate --library target/debug/sauce_ffi.dll --language swift --out-dir target/bindings/swift --no-format
cargo run -p sauce-ffi --bin uniffi-bindgen -- generate --library target/debug/sauce_ffi.dll --language kotlin --out-dir target/bindings/kotlin --no-format
```

On macOS use `target/debug/libsauce_ffi.dylib`. On Linux use `target/debug/libsauce_ffi.so`. The library carries its UniFFI metadata. Regenerate bindings with the same revision of the Rust library. Formatting is optional.

- **iOS** — Build `libsauce_ffi.a` for each Apple device and simulator target. Put the generated `sauce_ffiFFI.h`, [sauce_audio_rt.h](include/sauce_audio_rt.h) and [module.modulemap](include/module.modulemap) in the XCFramework headers directory. This combined module map exposes both headers under `sauce_ffiFFI`. Add `sauce_ffi.swift` to the Swift target. The generated `sauce_ffiFFI.modulemap` alone exposes only UniFFI.
- **Android** — Package `libsauce_ffi.so` for each ABI. Include `target/bindings/kotlin/uniffi/sauce_ffi/sauce_ffi.kt` and JNA in the Android build. Link the Oboe C++ adapter to the same shared library and pass the handle once through JNI. Linking two separate copies creates two registries.

## Playback

1. Construct `SauceCore` with `FfiCoreConfig`. Call `loadTrack` with a readable audio path and optional paths for vocals, drums, bass and other. All four stems must have the same length and match the original sample rate. Loading prepares resident PCM and delay storage. A failed load keeps the previous player. New tracks start paused with a fresh region and the previous volume, DSP and time/pitch settings.
2. Get `renderHandle()` once and retain the core until the device callback has stopped. Call `play()` from the control side. Use `getPlaybackSnapshot()` to read current settings and meters. EQ gains run from low to high across five bands. Stem peaks follow the four path names above and measure the post-fader signal before time stretching.
3. In the native callback, call `sauce_rt_render_interleaved(handle, out, frames, rate)` with room for two floats per frame. Use stereo float output in Oboe. For planar AVAudioSourceNode buffers, prepare interleaved scratch storage outside the callback, then deinterleave the result into the two output planes. Chunk any pull that exceeds the prepared capacity. Avoid Swift array creation and JNI, JNA or UniFFI calls in the render callback.
4. The return value counts music frames. Short output is padded with silence. Invalid handles, pause, unload, lock contention and invalid sample rates yield silence and zero frames. `sauce_rt_is_playing` also returns zero on contention. Device rates from 8 to 384 kHz are supported. Changing rate keeps the source cursor, retunes effects, clears effect tails and blends into the new signal over two milliseconds.
5. For a WAV bounce, pass the desired snapshot parameters and source paths in `FfiExportRequest`. Export renders the trim once at the source rate and ignores playback volume and loop repeats.

## Files and synchronization

Use writable private locations for the database and sync directory. Keep a stable 32-byte random wrapping key in the platform's protected storage. Supply the unwrapped bytes as Swift `Data` or Kotlin `ByteArray`. Keep the key and pairing tickets out of logs. Losing the key prevents reuse of the stored identity.

Imports and recursive scans index canonical filesystem paths in place. Maintain security-scoped access on iOS. Android providers must expose paths readable by Rust. A raw SAF `content://` URI needs a host adapter. Scans skip symlinks, collect per-file errors, and detect changes to audio and LRC bytes. `deleteAsset` with file deletion enabled removes the original audio, recorded lyrics sidecar and stems unless another asset references the same path. Playlist insertion is ordered and idempotent.

Metadata patches preserve absent fields. Empty text and numeric zero clear tags. Timed lyrics can also create a sibling `.lrc`. A pre-existing sidecar takes precedence on read and is preserved when sidecar writing is disabled or the new text is plain. The optional online lyrics search queries LRCLIB and uses Genius as a fallback.

Call `startSync()` on each device. Redeem the sender's single-use ticket with `pairWithTicket`, then call `syncNow()` on the receiver. Keep sync running for background refresh and incoming pushes. Imports and edits enqueue sender notifications automatically. Poll `pollSyncEvents()` from a UI worker. The bounded queue holds 512 events and reports lag as an error so the UI can refresh library state. `stopSync()` closes the endpoint and preserves the identity and pairings. See [sauce-sync](../sauce-sync/README.md) for rollback behavior, network and trust details.

## Tests

`cargo test -p sauce-ffi` exercises the C hooks with thread-local heap-operation counting, playback and export, tag round trips, playlist operations and two real loopback QUIC endpoints. To check the native header against the DLL from a Visual Studio developer shell, run

```powershell
cl /nologo /W4 /WX /std:c11 /Icrates/sauce-ffi/include crates/sauce-ffi/tests/audio_rt.c /Fotarget/audio_rt.obj /Fetarget/debug/test_sauce_c.exe /link target/debug/sauce_ffi.dll.lib
./target/debug/test_sauce_c.exe
```
