import AVFoundation
import Foundation
#if canImport(onnxruntime_objc)
import onnxruntime_objc
#else
import OnnxRuntimeBindings
#endif

enum StemSplitQuality: String, Sendable {
    case fast, studio

    var overlap: Int { self == .fast ? 34_398 : 85_995 }
    var hop: Int { StemSeparation.segment - overlap }

    func chunkCount(frames: Int) -> Int {
        1 + (max(0, frames - StemSeparation.segment) + hop - 1) / hop
    }
}

enum StemSeparation {
    static let segment = 343_980
    // Keep graph order when writing files. MixFiles maps these names to the mixer's vocals-first order.
    static let names = ["drums", "bass", "other", "vocals"]

    static func run(source: URL, info: FfiStemSourceInfo, model: URL, folder: URL,
                    quality: StemSplitQuality, log: StemSplitLog, preflight: StemPreflight,
                    progress: StemProgress) async throws {
        guard info.channels == 2, info.sampleRate == 44_100, info.totalFrames > 0,
              info.totalFrames <= UInt64((UInt32.max - 36) / 4) else {
            throw StemFailure("Invalid stereo source for HTDemucs.")
        }
        let frames = Int(info.totalFrames)
        let chunks = quality.chunkCount(frames: frames)
        var writers = [StemWaveWriter]()
        defer { for writer in writers { writer.close() } }
        var index = 0
        while index < chunks {
            try Task.checkCancellation()
            progress(.separating(chunk: index + 1, totalChunks: chunks, provider: "CPU",
                                 progress: Double(index) / Double(chunks)))
            let paused = await preflight()
            try log.record("caches_cleared playbackPaused=\(paused)")
            try Task.checkCancellation()
            let available = StemSplitLog.availableMB
            let profile = CPUProfile(availableMB: available)
            try log.record("ort_init_start provider=CPU threads=\(profile.threads) " +
                           "prepack=\(profile.prepack ? 1 : 0) opt=\(profile.optimization) " +
                           "overlap=\(quality.overlap) hop=\(quality.hop) shrink=first", availableMB: available)
            do {
                // Only the writers and crossfade tails survive a session recycle.
                try autoreleasepool {
                    let runner = try autoreleasepool {
                        try DemucsSession(model: model, profile: profile)
                    }
                    try log.record("ort_init_done")
                    try Task.checkCancellation()
                    if writers.isEmpty {
                        writers = try names.map {
                            try StemWaveWriter(folder: folder, name: $0, frames: frames, quality: quality)
                        }
                    }
                    try process(source: source, frames: frames, chunks: chunks, index: &index,
                                runner: runner, quality: quality, writers: writers, log: log, progress: progress)
                }
            } catch {
                try? log.record("ort_released")
                throw error
            }
            try log.record("ort_released")
        }
        progress(.saving)
        for writer in writers {
            try Task.checkCancellation()
            try writer.finish()
        }
    }

    private static func process(source: URL, frames: Int, chunks: Int, index: inout Int,
                                runner: DemucsSession, quality: StemSplitQuality, writers: [StemWaveWriter],
                                log: StemSplitLog, progress: StemProgress) throws {
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let planeBytes = segment * MemoryLayout<Float>.stride
        guard format.channelCount == 2, format.sampleRate == 44_100, file.length == Int64(frames),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(segment)),
              let input = NSMutableData(length: 2 * planeBytes) else {
            throw StemFailure("Invalid stereo source for HTDemucs.")
        }
        // Copy just one stereo pair at a time into aligned, Float-typed storage.
        var pair = [Float](repeating: 0, count: 2 * segment)
        let firstIndex = index
        let hop = quality.hop
        while index < chunks {
            try Task.checkCancellation()
            let step = "\(index + 1)/\(chunks)"
            try log.record("chunk_start \(step)")
            progress(.separating(chunk: index + 1, totalChunks: chunks, provider: "CPU",
                                 progress: Double(index) / Double(chunks)))
            let startedAt = ProcessInfo.processInfo.systemUptime
            try autoreleasepool {
                let offset = index * hop
                let length = min(segment, frames - offset)
                let last = index + 1 == chunks
                file.framePosition = AVAudioFramePosition(offset)
                pcm.frameLength = 0
                try file.read(into: pcm, frameCount: AVAudioFrameCount(length))
                guard pcm.frameLength == AVAudioFrameCount(length), let channels = pcm.floatChannelData else {
                    throw StemFailure("Could not read the full HTDemucs input window.")
                }
                for ch in 0..<2 {
                    let plane = input.mutableBytes.advanced(by: ch * planeBytes)
                    let used = length * MemoryLayout<Float>.stride
                    plane.copyMemory(from: channels[ch], byteCount: used)
                    if used < planeBytes { memset(plane.advanced(by: used), 0, planeBytes - used) }
                }
                try Task.checkCancellation()
                let output = try withExtendedLifetime(input) {
                    let tensor = try ORTValue(tensorData: input, elementType: .float,
                                              shape: [1, 2, NSNumber(value: segment)])
                    return try runner.infer(tensor, firstRun: index == firstIndex, log: log)
                }
                try Task.checkCancellation()
                try withExtendedLifetime(output) {
                    let data = try output.tensorData()
                    guard data.length == 8 * planeBytes else { throw StemFailure("Unexpected HTDemucs byte count.") }
                    for (stem, writer) in writers.enumerated() {
                        pair.withUnsafeMutableBytes { destination in
                            let start = data.bytes.advanced(by: stem * 2 * planeBytes)
                            destination.copyMemory(from: UnsafeRawBufferPointer(start: start, count: 2 * planeBytes))
                        }
                        try pair.withUnsafeBufferPointer { planes in
                            try writer.append(planes, count: last ? length : hop, first: index == 0, last: last)
                        }
                    }
                }
            }
            let available = StemSplitLog.availableMB
            try log.chunkDone(step, startedAt: startedAt, availableMB: available)
            index += 1
            progress(.separating(chunk: index, totalChunks: chunks, provider: "CPU",
                                 progress: Double(index) / Double(chunks)))
            // ORT 1.24.2 can reserve a second large allocation on the next run.
            // Under pressure keep only the writers and crossfade tails alive.
            // With ample headroom reuse the session to avoid repeated model loads.
            let reserve = index == firstIndex + 1 ? 1280 : 700
            if index < chunks, available < reserve {
                try log.record("ort_recycle beforeChunk=\(index + 1) reserveMB=\(reserve)")
                return
            }
        }
    }
}

private struct CPUProfile {
    let threads: Int32
    let prepack: Bool
    let extended: Bool
    var optimization: String { extended ? "extended" : "basic" }

    init(availableMB: Int) {
        let processors = ProcessInfo.processInfo.activeProcessorCount
        if availableMB >= 2000 {
            threads = Int32(min(5, max(2, processors - 1)))
        } else if availableMB >= 1100 {
            threads = Int32(min(3, max(2, processors - 2)))
        } else {
            threads = availableMB < 900 ? 1 : 2
        }
        prepack = availableMB >= 1100
        extended = availableMB >= 1100
    }
}

private struct DemucsSession {
    private let session: ORTSession
    private let env: ORTEnv
    private let input: String
    private let output: String

    init(model: URL, profile: CPUProfile) throws {
        let env = try ORTEnv(loggingLevel: .warning)
        self.env = env
        let options = try ORTSessionOptions()
        try options.setGraphOptimizationLevel(profile.extended ? .extended : .basic)
        try options.setIntraOpNumThreads(profile.threads)
        try options.addConfigEntry(withKey: "session.disable_prepacking", value: profile.prepack ? "0" : "1")
        try options.addConfigEntry(withKey: "session.use_env_allocators", value: "0")
        // Even at .basic, folding this graph's constants creates a multi-GB
        // initialization spike. Disable it for every CPU profile.
        try options.addConfigEntry(withKey: "optimization.disable_specified_optimizers", value: "ConstantFolding")
        let engine = try ORTSession(env: env, modelPath: model.path, sessionOptions: options)
        session = engine
        input = try engine.inputNames().first ?? "mix"
        output = try engine.outputNames().first ?? "stems"
    }

    func infer(_ tensor: ORTValue, firstRun: Bool, log: StemSplitLog) throws -> ORTValue {
        // Release unused first-run scratch blocks before ORT allocates its
        // steady-state memory pattern. Keep subsequent runs free of shrink work.
        let inputs = [input: tensor]
        let names = Set([output])
        let values: [String: ORTValue]
        if firstRun {
            let options = try ORTRunOptions()
            try options.addConfigEntry(withKey: "memory.enable_memory_arena_shrinkage", value: "cpu:0")
            do {
                values = try session.run(withInputs: inputs, outputNames: names, runOptions: options)
            } catch {
                // Builds without the CPU arena reject this option before inference.
                guard error.localizedDescription.localizedCaseInsensitiveContains("arena based allocator") else {
                    throw error
                }
                try log.record("shrink_unavailable arena=cpu")
                try Task.checkCancellation()
                values = try session.run(withInputs: inputs, outputNames: names, runOptions: nil)
            }
        } else {
            values = try session.run(withInputs: inputs, outputNames: names, runOptions: nil)
        }
        guard let value = values[output] else { throw StemFailure("Missing HTDemucs output.") }
        let info = try value.tensorTypeAndShapeInfo()
        guard info.elementType == .float, info.shape.map(\.intValue) == [1, 4, 2, StemSeparation.segment] else {
            throw StemFailure("Unexpected HTDemucs tensor shape or sample type.")
        }
        return value
    }
}

// A frame belongs to at most two windows. Only the previous window's overlap tail
// survives each hop. A single contributing window cancels its own weight exactly.
private final class StemWaveWriter {
    private let part: URL
    private let handle: FileHandle
    private let frames: Int
    private var written = 0
    private let quality: StemSplitQuality
    private var tail: [Float]
    private var buffer = [Int16](repeating: 0, count: 8192 * 2)

    init(folder: URL, name: String, frames: Int, quality: StemSplitQuality) throws {
        self.quality = quality
        tail = [Float](repeating: 0, count: quality.overlap * 2)
        self.frames = frames
        part = folder.appendingPathComponent(name + ".wav.part")
        try Data(count: 44).write(to: part, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: part)
        try handle.seek(toOffset: 44)
    }

    func append(_ planes: UnsafeBufferPointer<Float>, count: Int, first: Bool, last: Bool) throws {
        let n = StemSeparation.segment
        let overlap = quality.overlap
        for base in stride(from: 0, to: count, by: 8192) {
            try Task.checkCancellation()
            let size = min(8192, count - base)
            for i in 0..<size {
                let frame = base + i
                for channel in 0..<2 {
                    var value = planes[channel * n + frame]
                    if !first && frame < overlap {
                        // The triangular weights (overlap - i, i + 1) sum to
                        // overlap + 1. Identical sample pairs pass through exactly.
                        let previous = tail[frame * 2 + channel]
                        let fraction = Float(frame + 1) / Float(overlap + 1)
                        value = previous + (value - previous) * fraction
                    }
                    guard value.isFinite else { throw StemFailure("HTDemucs returned invalid samples.") }
                    buffer[2 * i + channel] = Int16((max(-1, min(1, value)) * 32767).rounded()).littleEndian
                }
            }
            try buffer.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { throw CocoaError(.fileWriteUnknown) }
                let block = Data(bytesNoCopy: base, count: size * 4, deallocator: .none)
                try handle.write(contentsOf: block)
            }
            written += size
        }
        if !last {
            for i in 0..<overlap {
                let index = quality.hop + i
                tail[2 * i] = planes[index]
                tail[2 * i + 1] = planes[index + n]
            }
        }
    }

    func finish() throws {
        guard written == frames else { throw StemFailure("The stem length did not match the track.") }
        let bytes = UInt32(written * 4)
        var header = Data()
        func field<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { header.append(contentsOf: $0) }
        }
        header.append(contentsOf: "RIFF".utf8)
        field(bytes + 36)
        header.append(contentsOf: "WAVEfmt ".utf8)
        field(UInt32(16))
        field(UInt16(1))
        field(UInt16(2))
        field(UInt32(44_100))
        field(UInt32(44_100 * 4))
        field(UInt16(4))
        field(UInt16(16))
        header.append(contentsOf: "data".utf8)
        field(bytes)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.synchronize()
        try handle.close()
        try FileManager.default.moveItem(at: part, to: part.deletingPathExtension())
    }

    func close() { try? handle.close() }
}
