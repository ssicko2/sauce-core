import Foundation

struct MixBounce: Identifiable {
    let asset: FfiSauceAsset
    var id: String { asset.sauceId }
    var url: URL { URL(fileURLWithPath: asset.filePath) }
}

enum MixFiles {
    private static let channels = ["vocals", "drums", "bass", "other"]
    private static let formats = ["wav", "flac", "m4a", "aiff", "mp3", "aif", "ogg", "opus"]

    static func cacheFolder(for track: FfiSauceAsset) -> URL? {
        guard track.blake3Hash.count == 64, track.blake3Hash.allSatisfy(\.isHexDigit) else { return nil }
        return StemSplitterService.cacheRoot.appendingPathComponent(track.blake3Hash)
    }

    static func stems(for track: FfiSauceAsset) -> FfiStemPaths? {
        let fm = FileManager.default
        func lookup(_ folder: URL, prefix: String) -> FfiStemPaths? {
            // The sync directory can contain thousands of tracks. Only probe
            // names belonging to this master. Sync writes lowercase extensions.
            guard fm.fileExists(atPath: folder.path) else { return nil }
            func path(_ name: String) -> String? {
                for ext in formats {
                    let file = folder.appendingPathComponent("\(prefix)\(name).\(ext)")
                    if fm.isReadableFile(atPath: file.path) { return file.path }
                }
                return nil
            }
            guard let vocals = path("vocals"), let drums = path("drums"),
                  let bass = path("bass"), let other = path("other") else { return nil }
            return FfiStemPaths(vocals: vocals, drums: drums, bass: bass, other: other)
        }
        if let cache = cacheFolder(for: track), let cached = lookup(cache, prefix: "") { return cached }
        guard track.source == .synced else { return nil }
        return lookup(URL(fileURLWithPath: track.filePath).deletingLastPathComponent(),
                      prefix: track.sauceId.lowercased() + ".")
    }

    // Files providers can materialize audio lazily. Coordinate the copy and
    // expose the cache only after all four files have arrived.
    static func importStems(from folder: URL, for track: FfiSauceAsset) throws -> FfiStemPaths {
        guard let cache = cacheFolder(for: track) else {
            throw FfiError.InvalidInput(message: "This track needs a library hash before importing stems.")
        }
        let fm = FileManager.default
        let parent = cache.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let granted = folder.startAccessingSecurityScopedResource()
        defer { if granted { folder.stopAccessingSecurityScopedResource() } }
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        for channel in channels {
            guard let file = files.first(where: {
                $0.deletingPathExtension().lastPathComponent.lowercased() == channel &&
                formats.contains($0.pathExtension.lowercased())
            }) else {
                throw FfiError.InvalidInput(message: "Missing \(channel). Choose a folder with vocals, drums, bass and other.")
            }
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw FfiError.InvalidInput(message: "Choose an audio file for \(channel).")
            }
            let target = staging.appendingPathComponent(file.lastPathComponent.lowercased())
            var problem: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &problem) { source in
                do { try fm.copyItem(at: source, to: target) } catch { copyError = error }
            }
            if let problem { throw problem }
            if let copyError { throw copyError }
        }
        try fm.moveItem(at: staging, to: cache)
        guard let paths = stems(for: track) else { throw CocoaError(.fileReadUnknown) }
        return paths
    }

    // Called only for a newly created cache after the engine rejected the files.
    // Never remove the selected source folder or files belonging to Sync.
    static func discardFailedImport(_ paths: FfiStemPaths, for track: FfiSauceAsset) {
        guard let cache = cacheFolder(for: track) else { return }
        for path in [paths.vocals, paths.drums, paths.bass, paths.other] {
            let file = URL(fileURLWithPath: path)
            if file.deletingLastPathComponent().path == cache.path {
                try? FileManager.default.removeItem(at: file)
            }
        }
        if (try? FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty) == true {
            try? FileManager.default.removeItem(at: cache)
        }
    }

    // The Rust writer streams 24-bit stereo PCM to a temporary sibling.
    // Read only the header and file length in this bounce's private directory.
    static func progress(in folder: URL, seconds: Double) -> Double? {
        guard seconds > 0,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
              let part = files.first(where: { $0.pathExtension == "part" }),
              let handle = try? FileHandle(forReadingFrom: part) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 68), header.count >= 44,
              let bytes = try? handle.seekToEnd() else { return nil }
        let rate = header[24..<28].reversed().reduce(0.0) { $0 * 256 + Double($1) }
        guard rate > 0 else { return nil }
        return min(0.99, max(0, Double(bytes) - Double(header.count)) / (seconds * rate * 6))
    }

    static func render(_ request: FfiExportRequest, track: FfiSauceAsset, core: SauceCore) throws -> FfiSauceAsset {
        let fm = FileManager.default
        let staging = URL(fileURLWithPath: request.outputPath).deletingLastPathComponent()
        let exports = staging.deletingLastPathComponent().appendingPathComponent("Exports", isDirectory: true)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        let output = try FilesBookmarkManager.withScopedAccess(for: request.audioPath) {
            try core.exportMix(request: request)
        }
        let title = safeTitle(track)
        var number = 1
        while true {
            let suffix = number == 1 ? "" : " \(number)"
            let url = exports.appendingPathComponent("\(title) (SauceMix)\(suffix).wav")
            do {
                try fm.moveItem(at: URL(fileURLWithPath: output), to: url)
                return try core.importLocalFile(audioPath: url.path, kind: track.kind)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }

    private static func safeTitle(_ track: FfiSauceAsset) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = track.displayTitle.components(separatedBy: illegal).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var title = String(cleaned.prefix(120))
        while title.utf8.count > 180 { title.removeLast() }
        return title.isEmpty ? "Track" : title
    }

    static func saveStems(_ paths: FfiStemPaths, track: FfiSauceAsset, core: SauceCore) throws -> [URL] {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let exports = documents.appendingPathComponent("Exports", isDirectory: true)
        let staging = documents.appendingPathComponent(".stems-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let title = safeTitle(track)
        let names = channels.map { "\(title) - \($0.capitalized).wav" }
        for (name, path) in zip(names, [paths.vocals, paths.drums, paths.bass, paths.other]) {
            let source = URL(fileURLWithPath: path)
            let target = staging.appendingPathComponent(name)
            if source.pathExtension.lowercased() == "wav" {
                try fm.copyItem(at: source, to: target)
            } else {
                // Manual and synced stems may be compressed. Never rename compressed bytes as WAV.
                _ = try core.prepareStemSourceWav(sourcePath: path, outputWavPath: target.path)
            }
        }
        var number = 1
        while true {
            let suffix = number == 1 ? "" : " \(number)"
            let folder = exports.appendingPathComponent("\(title) Stems\(suffix)", isDirectory: true)
            do {
                try fm.moveItem(at: staging, to: folder)
                return names.map { folder.appendingPathComponent($0) }
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }
}
