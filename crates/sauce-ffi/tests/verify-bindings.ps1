# Run on Windows from any directory. The compiled DLL supplies all UniFFI metadata.
$ErrorActionPreference = 'Stop'
Push-Location (Join-Path $PSScriptRoot '../../..')
try {
    cargo build -p sauce-ffi --lib
    if ($LASTEXITCODE -ne 0) { throw 'sauce-ffi build failed' }
    foreach ($language in 'swift', 'kotlin') {
        cargo run -p sauce-ffi --bin uniffi-bindgen -- generate --library target/debug/sauce_ffi.dll --language $language --out-dir "target/bindings/$language" --no-format
        if ($LASTEXITCODE -ne 0) { throw "Failed to generate $language" }
    }
    foreach ($file in 'swift/sauce_ffi.swift', 'swift/sauce_ffiFFI.h', 'swift/sauce_ffiFFI.modulemap', 'kotlin/uniffi/sauce_ffi/sauce_ffi.kt') {
        $path = Join-Path 'target/bindings' $file
        if ((Get-Item -LiteralPath $path).Length -eq 0) { throw "Empty file $path" }
        Write-Output $path
        if ($file -match '\.(kt|swift)$') {
            $source = Get-Content -LiteralPath $path -Raw
            foreach ($method in 'renderHandle', 'loadTrack', 'exportMix', 'scanDirectory', 'listPlaylistAssets', 'saveAssetLyrics', 'pairWithTicket', 'pollSyncEvents') {
                if (!$source.Contains($method)) { throw "Missing $method in $path" }
            }
        }
    }
} finally {
    Pop-Location
}
