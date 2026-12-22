import AVFoundation
import UIKit

struct FeedMedia {
    let audio: Data
    let fileExtension: String
    let duration: Double
    let cover: Data?
    var contentType: String { fileExtension == "mp3" ? "audio/mpeg" : "audio/mp4" }
}

enum FeedAudioExporter {
    private static let limit = 25 * 1024 * 1024

    // A nil duration is an explicit Full selection. A failed trim must never
    // silently publish the master, even if it is small enough for Storage.
    static func prepare(_ track: FfiSauceAsset, start: Double, duration: Double?,
                        core: SauceCore, covers: CoverCache) async throws -> FeedMedia {
        guard start.isFinite, start >= 0, duration.map({ [15.0, 30, 45].contains($0) }) ?? (start == 0) else {
            throw AccountError.message("Choose a valid snippet window.")
        }
        let source = URL(fileURLWithPath: track.filePath)
        let image = await covers.image(for: track, pixels: 1080, core: core)
        let jpeg = image?.jpegData(compressionQuality: 0.82)
        return try await FilesBookmarkManager.withScopedExport(for: track.filePath) {
            let ext = source.pathExtension.lowercased()
            let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if duration == nil, ["mp3", "m4a"].contains(ext), size > 0, size <= 20 * 1024 * 1024,
               let seconds = try? await AVURLAsset(url: source).load(.duration).seconds,
               seconds.isFinite, seconds > 0 {
                return FeedMedia(audio: try boundedRead(source), fileExtension: ext, duration: seconds, cover: jpeg)
            }

            let files = FileManager.default
            let work = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: work, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: work) }

            let output: URL
            let seconds: Double
            do {
                let native = work.appendingPathComponent("clip.m4a")
                seconds = try await encode(source, to: native, start: start, duration: duration)
                output = native
            } catch let problem as AccountError {
                throw problem
            } catch {
                try Task.checkCancellation()
                // Stream unsupported source formats to a private 44.1 kHz WAV
                // with the existing decoder. Only the AAC output is uploaded.
                let wav = work.appendingPathComponent("source.wav")
                let fallback = work.appendingPathComponent("converted.m4a")
                do {
                    _ = try core.prepareStemSourceWav(sourcePath: track.filePath, outputWavPath: wav.path)
                    try Task.checkCancellation()
                    seconds = try await encode(wav, to: fallback, start: start, duration: duration)
                    output = fallback
                } catch let problem as AccountError {
                    throw problem
                } catch {
                    try Task.checkCancellation()
                    throw AccountError.message("Couldn’t convert this track. Check free space or export a WAV in Mix Mode and try again.")
                }
            }
            return FeedMedia(audio: try boundedRead(output), fileExtension: "m4a", duration: seconds, cover: jpeg)
        }
    }

    private static func encode(_ source: URL, to output: URL, start: Double, duration: Double?) async throws -> Double {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0,
              let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { throw CocoaError(.fileReadCorruptFile) }
        let length = min(duration ?? seconds, seconds - start)
        guard length > 0 else { throw AccountError.message("Move the start point inside the track.") }
        exporter.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 44_100),
                                         duration: CMTime(seconds: length, preferredTimescale: 44_100))
        exporter.metadata = []
        try await exporter.export(to: output, as: .m4a)
        return length
    }

    private static func boundedRead(_ url: URL) throws -> Data {
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0, bytes <= limit else {
            throw AccountError.message("The audio must fit the 25 MB Feed limit. Pick a shorter snippet.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: bytes), data.count == bytes else {
            throw AccountError.message("Couldn’t read the complete audio file. Try downloading it in Files first.")
        }
        return data
    }
}
