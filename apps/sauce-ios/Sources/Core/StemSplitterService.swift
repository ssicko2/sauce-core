import CryptoKit
import Foundation
import os

enum StemSplitState: Equatable, Sendable {
    case idle
    case downloadingModel(progress: Double, downloadedMB: Double, totalMB: Double)
    case decoding
    case separating(chunk: Int, totalChunks: Int, provider: String, progress: Double)
    case saving
    case error(message: String)
}

struct StemCacheSummary: Sendable {
    var modelDownloaded = false
    var modelBytes: Int64 = 0
    var cachedTrackCount = 0
    var cachedStemsBytes: Int64 = 0
}

struct StemFailure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

typealias StemProgress = @Sendable (StemSplitState) -> Void
typealias StemPreflight = @MainActor @Sendable () async -> Bool

// One writer, owned by the detached split job. A process killed during a native
// call cannot run a defer, so commit each milestone before taking the next step.
final class StemSplitLog {
    private static let file = StemSplitterService.cacheRoot.appendingPathComponent("last-split.log")
    private let handle: FileHandle
    private let timestamp = ISO8601DateFormatter()
    private let started = ProcessInfo.processInfo.systemUptime
    private var chunkSeconds: TimeInterval = 0
    private var completedChunks = 0

    static var availableMB: Int { Int(os_proc_available_memory() / (1024 * 1024)) }

    init() throws {
        try FileManager.default.createDirectory(at: StemSplitterService.cacheRoot, withIntermediateDirectories: true)
        try Data().write(to: Self.file, options: .atomic)
        handle = try FileHandle(forWritingTo: Self.file)
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    deinit { try? handle.close() }

    func chunkDone(_ step: String, startedAt: TimeInterval, availableMB: Int) throws {
        let duration = ProcessInfo.processInfo.systemUptime - startedAt
        completedChunks += 1
        chunkSeconds += duration
        try record("chunk_done \(step) secs=\(seconds(duration))", availableMB: availableMB)
    }

    func complete() throws {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let average = chunkSeconds / Double(max(1, completedChunks))
        try record("complete elapsedSecs=\(seconds(elapsed)) avgChunkSecs=\(seconds(average)) chunks=\(completedChunks)")
    }

    private func seconds(_ value: TimeInterval) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    func record(_ event: String, availableMB: Int = StemSplitLog.availableMB) throws {
        let detail = event.components(separatedBy: .newlines).joined(separator: " ")
        let line = "\(timestamp.string(from: Date())) \(detail) availMB=\(availableMB)\n"
        try handle.write(contentsOf: Data(line.utf8))
        try handle.synchronize()
    }

    static func read() -> String {
        (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }
}

enum StemSplitterService {
    static let modelBytes: Int64 = 165_612_636
    private static let digest = "d05c269d0178d2a72ad484b10b11dd370193fc923201c3b27a99f848745db70a"
    private static let filename = "htdemucs_fp16weights.onnx"
    private static let support = URL.applicationSupportDirectory
    static let cacheRoot = support.appendingPathComponent("Stems", isDirectory: true)
    private static let model = support.appendingPathComponent("Models").appendingPathComponent(filename)

    private static func byteCount(_ file: URL) -> Int64 {
        Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private static func caches() throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRoot.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        return try fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: Array(keys)).filter {
            let name = $0.lastPathComponent
            guard name.count == 64, name.allSatisfy(\.isHexDigit) else { return false }
            let attrs = try $0.resourceValues(forKeys: keys)
            return attrs.isDirectory == true && attrs.isSymbolicLink != true
        }
    }

    static func summary() throws -> StemCacheSummary {
        let bytes = byteCount(model)
        var result = StemCacheSummary(modelDownloaded: bytes == modelBytes, modelBytes: bytes)
        for folder in try caches() {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            result.cachedTrackCount += 1
            for file in files { result.cachedStemsBytes += byteCount(file) }
        }
        return result
    }

    static func clearCache() throws {
        for folder in try caches() { try FileManager.default.removeItem(at: folder) }
    }

    static func deleteModel() throws {
        if FileManager.default.fileExists(atPath: model.path) { try FileManager.default.removeItem(at: model) }
    }

    // Only the owning job writes these hidden siblings. Clean up after forced app termination.
    static func cleanInterruptedJobs() {
        let fm = FileManager.default
        for (root, prefix) in [(cacheRoot, ".split-"), (model.deletingLastPathComponent(), ".download-")] {
            let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for url in files ?? [] where url.lastPathComponent.hasPrefix(prefix) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func verified(_ url: URL) throws -> Bool {
        guard byteCount(url) == modelBytes else { return false }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let next = try autoreleasepool { try file.read(upToCount: 64 * 1024) }
            guard let next, !next.isEmpty else { break }
            hash.update(data: next)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == digest
    }

    private static func ensureModel(_ progress: @escaping StemProgress) async throws {
        if try verified(model) { return }
        guard let source = URL(string: "https://huggingface.co/StemSplitio/htdemucs-onnx/resolve/main/\(filename)") else {
            throw URLError(.badURL)
        }
        let fm = FileManager.default
        var root = model.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let part = root.appendingPathComponent(".download-\(UUID().uuidString).part")
        defer { try? fm.removeItem(at: part) }
        progress(.downloadingModel(progress: 0, downloadedMB: 0, totalMB: Double(modelBytes) / 1e6))
        try await ModelDownload(part: part, progress: progress).fetch(source)
        try Task.checkCancellation()
        guard try verified(part) else {
            throw StemFailure("HTDemucs failed SHA-256 verification. Check your connection and retry.")
        }
        try Task.checkCancellation()
        if fm.fileExists(atPath: model.path) {
            _ = try fm.replaceItemAt(model, withItemAt: part)
        } else {
            try fm.moveItem(at: part, to: model)
        }
    }

    static func split(_ track: FfiSauceAsset, core: SauceCore, quality: StemSplitQuality,
                      preflight: StemPreflight, progress: @escaping StemProgress) async throws -> FfiStemPaths {
        let log = try StemSplitLog()
        try log.record("start quality=\(quality.rawValue)")
        do {
            let paths = try await separate(track, core: core, quality: quality,
                                           log: log, preflight: preflight, progress: progress)
            try log.complete()
            return paths
        } catch {
            let reason = Task.isCancelled ? "cancelled" : error.localizedDescription
            try? log.record("error: \(reason)")
            throw error
        }
    }

    private static func separate(_ track: FfiSauceAsset, core: SauceCore, quality: StemSplitQuality,
                                 log: StemSplitLog, preflight: StemPreflight,
                                 progress: @escaping StemProgress) async throws -> FfiStemPaths {
        guard let cache = MixFiles.cacheFolder(for: track) else { throw StemFailure("Reindex this track before splitting.") }
        if let paths = MixFiles.stems(for: track) {
            try log.record("cache_hit")
            return paths
        }
        try Task.checkCancellation()
        try await ensureModel(progress)
        try log.record("model_ready bytes=\(byteCount(model))")
        try Task.checkCancellation()
        progress(.decoding)
        let fm = FileManager.default
        let staging = cacheRoot.appendingPathComponent(".split-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let wav = staging.appendingPathComponent("source.wav")
        let info: FfiStemSourceInfo
        do {
            defer { try? fm.removeItem(at: wav) }
            try log.record("decode_start")
            info = try autoreleasepool {
                try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                    try core.prepareStemSourceWav(sourcePath: track.filePath, outputWavPath: wav.path)
                }
            }
            try log.record("decode_done frames=\(info.totalFrames)")
            try Task.checkCancellation()
            try await StemSeparation.run(source: wav, info: info, model: model, folder: staging,
                                         quality: quality, log: log,
                                         preflight: preflight, progress: progress)
        }
        try Task.checkCancellation()
        progress(.saving)
        guard !fm.fileExists(atPath: wav.path),
              try core.getAsset(sauceId: track.sauceId)?.blake3Hash == track.blake3Hash else {
            throw StemFailure("The track changed during separation. Reload it and try again.")
        }
        let metadata: [String: Any] = [
            "trackHash": track.blake3Hash, "model": model.lastPathComponent, "sha256": digest,
            "sampleRate": info.sampleRate, "channels": info.channels, "totalFrames": info.totalFrames,
            "durationSecs": info.durationSecs, "stems": StemSeparation.names,
            "quality": quality.rawValue, "overlapFrames": quality.overlap
        ]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        try data.write(to: staging.appendingPathComponent("meta.json"), options: .atomic)
        try Task.checkCancellation()
        // The entire set becomes visible together. Never overwrite manual imports or sync files.
        try fm.moveItem(at: staging, to: cache)
        guard let paths = MixFiles.stems(for: track) else { throw CocoaError(.fileReadUnknown) }
        return paths
    }
}

// URLSession owns the temporary download only until didFinishDownloadingTo returns.
// Its delegate queue is serial. The lock protects cancellation racing task creation.
private final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let part: URL
    private let progress: StemProgress
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var completion: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    private var lastUpdate = 0.0

    init(part: URL, progress: @escaping StemProgress) {
        self.part = part
        self.progress = progress
    }

    func fetch(_ url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                completion = continuation
                let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
                let download = session.downloadTask(with: url)
                task = download
                download.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            self.lock.lock()
            self.task?.cancel()
            self.lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > StemSplitterService.modelBytes {
            downloadTask.cancel()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUpdate >= 0.1 || totalBytesWritten == StemSplitterService.modelBytes else { return }
        lastUpdate = now
        let total = Double(totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : StemSplitterService.modelBytes)
        let done = Double(totalBytesWritten)
        progress(.downloadingModel(progress: min(1, done / total), downloadedMB: done / 1e6, totalMB: total / 1e6))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        result = Result {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
                throw StemFailure("HTDemucs download failed. Check your connection and try again.")
            }
            try FileManager.default.moveItem(at: location, to: part)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        self.task = nil
        let continuation = completion
        completion = nil
        lock.unlock()
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(with: result ?? .failure(URLError(.badServerResponse))) }
    }
}
