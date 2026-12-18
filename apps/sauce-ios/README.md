# sauce. for iPhone

Version 0.1.0 (build 8) targets an arm64 iPhone running iOS 17 or later. The [iOS unsigned IPA workflow](../../.github/workflows/ios-ipa.yml) builds the app on macOS without an Apple account or signing secrets in GitHub. Your sideloading tool signs it locally before installation.

## Accounts and Collab Drops

The supplied Build 8 schema needs the [incoming preview migration](../../docs/supabase-build8-incoming.sql) for handle invites. Review and apply it as the table owner in the Supabase SQL editor after installing the tables and five RPCs. The original recipient policy tests the membership ID instead of the drop ID. The migration limits recipient reads to preview metadata and keeps access to the scoped ticket behind the acceptance RPC. No database credentials belong in the app.

1. Sign in from **Sync** or **Settings**. Confirm your email first if prompted. The project URL and publishable key are configured in the app. Sign out to override them under **Developer Backend Config**. Local playback and Mix Mode work without an account.
2. Open **Sync** on two devices signed in to the same account, enable sync and tap **Sync My Devices**. Personal pairing grants access to the personal library. Keep personal pairing tickets private. The CLI paste flow is under **Manual / PC CLI Pairing**.
3. Use **New Drop (Extra Key)** to select tracks. Share the key privately or invite a handle. Keep the sender open. Supabase stores account data, device and drop tickets, membership and track metadata. Audio, embedded artwork, lyrics and attached stems travel over iroh.
4. On another account, review the invitation or redeem the key. Check that no files arrive before **Accept & Sync**. Play the downloaded tracks in **Library → Shared**. On the producer, use **Update Mix** and refresh the recipient to check version changes.
5. Revocation blocks the registered recipient node. The supplied membership table keeps a single device ID per account and drop. Deactivate the drop to block all nodes if a ticket leaks. Existing downloaded copies remain playable. Signing out stops sync and removes automatic account pairings while preserving offline files.

## Mix Mode Studio

1. Play a track and tap **Mix Mode**. Tap the record to pause or resume. To keep the record visible in Listening Mode, open the settings gear in Library or Sync and enable **Always Show Vinyl**. The finish and custom color persist between launches.
2. Drag the top waveform grips to trim the track. Use **Set A** and **Set B** at the playhead, then enable **A–B Loop**. The lower grips adjust the loop. **Reset Region** restores the whole track.
3. Drag an EQ point or rotary control vertically. Double-tap to reset it. The compressor amount controls threshold and ratio together. Tap the ellipsis for individual adjustments. **Bypass** switches off the FX chain. **Reset** also restores tempo, pitch, trim, loop and stem levels.
4. **Vinyl Link** couples pitch and speed. With it off, adjust them independently. Switching tracks preserves session effects and speed settings and starts with fresh region and stem controls.
5. Tap **Split Stems** to separate the current track. To use existing files instead, tap **Load Folder** and select a folder with aligned, equal-duration `vocals.wav`, `drums.wav`, `bass.wav` and `other.wav`. Use the **Original / Stems** control to compare, then try **Acapella**, **Instrumental** or individual mute and solo buttons.
6. **Export Mix** writes a 24-bit WAV in `Documents/Exports/`, adds it to the library and offers playback and sharing. The bounce captures one pass of the trimmed audio with the selected source, effects and pitch/tempo. The playback loop and device volume are excluded. **Play Export** auditions the rendered audio at normal speed with neutral effects. Your session settings return on the next regular track. Export twice to check that both files remain available.

## On-device separation

The first split downloads [HTDemucs FP16 weights](https://huggingface.co/StemSplitio/htdemucs-onnx) once (166 MB) and verifies SHA-256 before installation. Audio stays on the phone. Keep the app in the foreground during the split. The phone stays awake while the job runs. **Cancel** stops a download immediately or finishes the current decode or inference step before discarding temporary files.

In **Settings → AI Stem Splitter → Split Quality**, choose **Fast (10%)** for a 0.78-second crossfade or **Studio (25%)** for the desktop 1.95-second crossfade. Fast is the default. It processes a three-minute track in 26 windows versus 31 for Studio. Changing the setting affects new splits. Existing cached stems remain available.

The splitter always runs on CPU and ignores the former CoreML setting. At session start it clears artwork caches, checks available process memory and selects up to five threads at 2,000 MB or more, up to three at 1,100–1,999 MB and one or two below that. The first two profiles use extended graph optimization and weight prepacking. The tight-memory profile uses basic optimization with prepacking off. Constant folding stays disabled in every profile.

The splitter asks ONNX Runtime to release unused CPU memory after the first window of each session. Below 700 MB it temporarily pauses playback. When memory is tight, it can reload the session between chunks without losing completed audio.

After an unexpected exit, open **Settings → AI Stem Splitter → Last Split Diagnostics** and tap **Copy Log** before starting another split. Each run replaces the previous log. Each timestamped line includes the app’s available memory in MB. An unmatched start marker identifies the last operation in progress. The log alone cannot confirm why iOS terminated the app.

The log records the selected thread count, prepacking, optimization level and overlap in frames. The final line reports total wall time including setup and saving, and average time per window including audio reads, inference and PCM writes. For a reproducible Windows CPU comparison, see the [benchmark script](../../scripts/benchmark-stems.py). It times inference alone, checks the model digest and compares every output sample to the build 6 baseline. Pass `--compare` to test only the baseline and the five-thread build 7 profile.

Allow about 64 MB of free space per minute of audio during splitting, plus storage for the model. The finished four stereo WAVs occupy about 42 MB per minute. Splits and imported copies live in `Library/Application Support/Stems/<audio BLAKE3 hash>/`. Loading a matching track in Mix Mode attaches its stems automatically. For Listening Mode enable **Auto-load cached stems** or tap **Load Cached Stems** in the mixer.

**Save Stems** writes four named WAVs into a new `Documents/Exports/<title> Stems/` folder and opens the iOS share sheet. **Settings → AI Stem Splitter** shows model and cache sizes. **Clear Stem Cache** removes generated and imported cache copies. **Delete Model** removes just the model. Both actions preserve exports, synced files and original tracks.

## Upgrading from build 1

The iPhone now pairs as a bidirectional device. A PC that remembers the old receiver role will reject the new role. Pair once more with a fresh ticket. The Windows smoke sender below still sends in one direction. For edits to travel back to a computer, its sync node must also support receiving. Pair only with trusted devices since a bidirectional peer can receive the entire indexed library, including linked folders.

The metadata patch now includes an optional asset kind. Regenerate the bindings and native library together with the existing build script. Both CI workflows run it automatically.

## Library and player checks on an iPhone

1. In **Library**, try a title, artist or album search and the kind filters. Hold a row to edit it or add it to a playlist. Use **Play All** to queue the playlist. Swiping a playlist row removes only its membership. **Remove from Library** keeps the file, so a future scan or sync can restore it. **Delete File** also removes the original and its associated sidecar and stems, including in linked folders.
2. Play two tracks with different covers. Check the four edge colors, the artwork transition and Lock Screen controls. Open the gear in **Library** or **Sync** to change the theme or turn off the dynamic accent. Check that the choices survive a restart.
3. Swipe up on the cover or tap **LYRICS**. Tap a timed line to seek. On a track without lyrics, choose **Add or Fetch Lyrics**. Use **Mix Mode** for EQ, reverb, tempo, pitch and Vinyl Link.
4. Try **Edit** on a test copy first. Selecting a photo or image saves the cover immediately. Metadata and lyrics each have a separate Save button. Check the version badge, cover, title and lyrics while playback continues. A linked provider must allow writes in the same folder as the track.
5. **Fetch Lyrics** sends the search terms to the lyrics services. Recheck a shorter title, preview a match and choose **Use This Version**. Alternatively load a local LRC or text file. Nudge timing by 0.1 seconds and save. **Clear** empties only the draft. An existing LRC file takes playback priority over embedded lyrics. Leave sidecar writing on to refresh that file with timed text.

## Build and download

1. Create an empty GitHub repository with Actions enabled. Keep the workspace root, including `Cargo.lock`, `crates/`, `apps/`, `scripts/` and `.github/`, at the top level. For a fresh folder in PowerShell, replace the example repository URL below. Skip `git init` and `git remote add` if the checkout is already configured.

   ```powershell
   Set-Location 'C:\Users\lambo\Desktop\SAUCE-CORE'
   git init -b main
   git remote add origin https://github.com/YOUR-ACCOUNT/SAUCE-CORE.git
   git add .gitattributes .gitignore .github apps Cargo.toml Cargo.lock crates scripts tests README.md
   git update-index --chmod=+x scripts/build-ios-xcframework.sh
   git status --short
   git commit -m "Build the sauce. iPhone proof of life"
   git push -u origin main
   ```

   Review the staged list before committing. Keep private recordings, tickets, databases and keys out of Git. The script runs under Bash in CI and `.gitattributes` keeps its line endings LF.

2. Open **Actions → iOS unsigned IPA** on GitHub and select the run for your commit. For a rebuild, choose **Run workflow → main → Run workflow**. The first run builds both the host Rust tools and the iPhone library. Subsequent runs use the Rust cache.
3. On the successful run’s **Summary**, scroll to **Artifacts** and click **Sauce-iOS-unsigned**. Extract the downloaded ZIP once. Keep the inner **Sauce-iOS-unsigned.ipa** intact. The bundle inside is `Payload/SauceApp.app`. See [GitHub’s artifact download guide](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts).

## Sign and install

Use one of these routes. For on-device signing, save the extracted IPA to the iPhone’s Files app. Complete the selected tool's initial setup first. On iOS 17+, enable **Settings → Privacy & Security → Developer Mode** if prompted and confirm after restart. If iOS asks you to trust a developer, use **Settings → General → VPN & Device Management** and verify your own signing identity.

- **[SideStore](https://docs.sidestore.io/docs/installation/install)** — Complete pairing and sign in to SideStore. Connect to Wi-Fi, enable LocalDevVPN, open **SideStore → My Apps → +**, select the IPA in Files and wait for installation. Disconnect the VPN after installation to test local network access normally.
- **[AltStore Classic](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)** — Run AltServer on a trusted computer. Connect the phone over USB or use the same Wi-Fi with Wi-Fi sync configured. Open **AltStore Classic → My Apps → +**, select the IPA and sign in if prompted. Leave AltServer running until installation finishes.
- **[Sideloadly](https://sideloadly.io/)** — Leave the IPA on the computer. Connect and trust the iPhone over USB. Open Sideloadly, choose the phone, drag in the IPA, enter your Apple account, select Apple ID signing and click **Start**. Finish authentication, then wait for the install to complete.

Open **sauce.** on the phone. Refresh before the certificate expires. Free-account installs typically need refreshing within seven days. Use the same signer and app identity for upgrades so iOS can preserve the database and Keychain access. The build identifier is `com.sauceproject.sauce`. Signing tools may adjust it.

## Send the first song from Windows

1. Create a dedicated test folder and put a short MP3, M4A, WAV, FLAC, AIFF or Ogg Vorbis file directly inside. For timed lyrics, add a matching UTF-8 sidecar such as `Demo.wav` and `Demo.lrc`. The smoke sender watches the top level of the selected directory. This example creates the directory if needed.

   ```powershell
   Set-Location 'C:\Users\lambo\Desktop\SAUCE-CORE'
   New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\Music\SauceSend" | Out-Null
   cargo run -p sauce-sync --example sync_smoke -- sender --db .\target\iphone-sender.db --dir "$env:USERPROFILE\Music\SauceSend"
   ```

2. Keep the terminal running. Allow the sender through Windows Firewall on your trusted private network. For the first transfer, use the same Wi-Fi on both devices. Omit `--loopback` because it restricts the sender to its own PC. The sender database and its adjacent `.sauce-key` file preserve pairing. A `cargo clean` will delete them under `target/`, so choose a persistent path outside that directory for long-term use.
3. Copy the entire `sauce-pair://…` ticket privately to the iPhone clipboard. It is a single-use secret valid for ten minutes while the sender runs. Restart the sender with the same command if you need a new ticket.
4. Open **Sync → Paste from Clipboard → Pair & Sync**. Allow clipboard and local network access when requested. The app enables sync, starts the receiver, pairs and pulls the manifest. Watch **Sync Activity** and open **Library** when the transfer finishes. Subsequent launches start enabled paired receivers automatically.
5. Tap the track and open **Player**. Test playback, scrubbing, DSP, speed, pitch, lyrics and Lock Screen controls. Save changed audio under the same name on the PC. The sender checks every two seconds. Look for an increased version and a single library row on the phone. The current decoded track can keep playing until you choose **Play updated track**. **Sync Now** requests a fresh comparison. Swipe a paired device to remove it.

If no peers connect, confirm both devices are online, **Sync Enabled** is on and iOS allows local network access. Keep the app in the foreground for the first sync. Background audio is enabled, and iOS can suspend networking when the app is inactive.

## Local library

- **Import Files** copies external selections into `Documents/Imports`. Files already inside the app are indexed in place. **Link Folder** saves a security-scoped bookmark and scans the folder in place. If a provider revokes access, link it again. Make remote files available offline before playing them. [Apple documents folder access and bookmarks here](https://developer.apple.com/documentation/uikit/providing-access-to-directories).
- **Refresh** repeats the launch scan for **Files → On My iPhone → sauce.** and linked folders. The receiver manages `Documents/Synced` itself. The scanner skips that subtree to preserve incoming UUIDs, kinds, titles and versions. Synced filenames are stable UUIDs. The database lives in Application Support.
- The player reads a Rust snapshot about 29 times per second while playing. The scrubber interpolates between snapshots on the display timeline. Only the two-channel buffer conversion and the C render call run on the audio thread. The UI polls sync events every half second while running. The original source clock drives the scrubber and LRC highlight.

## Reproduce the build on a Mac

Use a current Xcode with the iPhoneOS SDK, a Swift 5.9+ compiler in Swift 5 language mode, Rust stable and XcodeGen. From the repository root, run

```bash
rustup target add aarch64-apple-ios
brew install xcodegen
bash scripts/build-ios-xcframework.sh
cd apps/sauce-ios
xcodegen generate
xcodebuild -project SauceApp.xcodeproj -scheme SauceApp -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```

The [build script](../../scripts/build-ios-xcframework.sh) regenerates bindings from the macOS dylib, builds the device static library, packages both header modules, type-checks the generated bridge and parses the app sources. The [XcodeGen spec](project.yml) links the static XCFramework without embedding it. Xcode resolves the [Spoken-Margins ONNX Runtime package](https://github.com/Spoken-Margins/onnxruntime-swift-package-manager) and type-checks the full app during the device build. The device-only slice has no simulator architecture. Keep generated files out of version control and regenerate before opening the project after any Rust API change.

If the first run fails, check the first failed step. A Swift module import error calls for checking `Generated/SauceCoreFFI.xcframework/ios-arm64/Headers/module.modulemap` for both `sauce_ffiFFI` and `sauce_audio_rt`. Link errors for `nw_*` or `res_9_*` point to the Network framework or libresolv. The Rust database already bundles SQLite. For an audio smoke test, check stereo playback, route changes between speaker and headphones, pause on disconnect, interruptions, remote scrubbing and resuming after locking the phone.
