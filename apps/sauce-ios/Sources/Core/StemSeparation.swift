import AVFoundation
import Foundation
#if canImport(onnxruntime_objc)
import onnxruntime_objc
#else
import OnnxRuntimeBindings
#endif

enum StemSeparation {
    static let segment = 343_980
    static let overlap = 85_995
    static let hop = segment - overlap
    // Keep graph order when writing files. MixFiles maps these names to the mixer's vocals-first order.
    static let names = ["drums", "bass", "other", "vocals"]

    static func run(source: URL, info: FfiStemSourceInfo, model: URL, folder: URL,
                    progress: StemProgress) throws {
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard info.channels == 2, info.sampleRate == 44_100, info.totalFrames > 0,
              info.totalFrames <= UInt64((UInt32.max - 36) / 4),
              format.channelCount == 2, format.sampleRate == 44_100,
              file.length == Int64(info.totalFrames),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(segment)),
              let input = NSMutableData(length: segment * 2 * MemoryLayout<Float>.size) else {
            throw StemFailure("Invalid stereo source for HTDemucs.")
        }
        let frames = Int(info.totalFrames)
        let chunks = 1 + (max(0, frames - segment) + hop - 1) / hop
        let env = try ORTEnv(loggingLevel: .warning)
        var provider = "CoreML"
        var runner: DemucsSession?
        func report(_ index: Int, completed: Int) {
            progress(.separating(chunk: index + 1, totalChunks: chunks, provider: provider,
                                 progress: Double(completed) / Double(chunks)))
        }
        func useCPU(_ index: Int) throws {
            runner = nil
            try Task.checkCancellation()
            provider = "CPU"
            report(index, completed: index)
            runner = try DemucsSession(env: env, model: model, coreML: false)
        }
        report(0, completed: 0)
        do {
            runner = try autoreleasepool { try DemucsSession(env: env, model: model, coreML: true) }
        } catch {
            try useCPU(0)
        }
        let writers = try names.map { try StemWaveWriter(folder: folder, name: $0, frames: frames) }
        defer { for writer in writers { writer.close() } }
        for index in 0..<chunks {
            try Task.checkCancellation()
            try autoreleasepool {
                report(index, completed: index)
                let offset = index * hop
                let length = min(segment, frames - offset)
                let last = index + 1 == chunks
                file.framePosition = AVAudioFramePosition(offset)
                pcm.frameLength = 0
                try file.read(into: pcm, frameCount: AVAudioFrameCount(length))
                guard pcm.frameLength == AVAudioFrameCount(length), let channels = pcm.floatChannelData else {
                    throw StemFailure("Could not read the full HTDemucs input window.")
                }
                // This export takes raw, clamped planar PCM. No external mean/std transform.
                let stride = segment * MemoryLayout<Float>.size
                for ch in 0..<2 {
                    let plane = input.mutableBytes.advanced(by: ch * stride)
                    let used = length * MemoryLayout<Float>.size
                    plane.copyMemory(from: channels[ch], byteCount: used)
                    if used < stride { memset(plane.advanced(by: used), 0, stride - used) }
                }
                let tensor = try ORTValue(tensorData: input, elementType: .float,
                                          shape: [1, 2, NSNumber(value: segment)])
                let output: ORTValue
                do {
                    guard let session = runner else { throw StemFailure("HTDemucs is unavailable.") }
                    output = try autoreleasepool { try session.infer(tensor) }
                } catch {
                    guard provider == "CoreML" else { throw error }
                    try useCPU(index)
                    guard let cpu = runner else { throw StemFailure("CPU fallback is unavailable.") }
                    output = try cpu.infer(tensor)
                }
                try Task.checkCancellation()
                // ORT owns the backing memory until the output value is released.
                try withExtendedLifetime(output) {
                    let data = try output.tensorData() as Data
                    guard data.count == 8 * stride else { throw StemFailure("Unexpected HTDemucs byte count.") }
                    try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                        let planes = bytes.bindMemory(to: Float.self)
                        for (stem, writer) in writers.enumerated() {
                            try writer.append(planes, start: stem * 2 * segment, count: last ? length : hop,
                                              first: index == 0, last: last)
                        }
                    }
                }
                report(index, completed: index + 1)
            }
        }
        progress(.saving)
        for writer in writers {
            try Task.checkCancellation()
            try writer.finish()
        }
        withExtendedLifetime(env) {}
    }
}

private struct DemucsSession {
    private let session: ORTSession
    private let input: String
    private let output: String

    init(env: ORTEnv, model: URL, coreML: Bool) throws {
        let options = try ORTSessionOptions()
        try options.setGraphOptimizationLevel(.all)
        if coreML {
            let epOptions = ORTCoreMLExecutionProviderOptions()
            epOptions.createMLProgram = true
            epOptions.onlyAllowStaticInputShapes = true
            try options.appendCoreMLExecutionProvider(with: epOptions)
        } else {
            let threads = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1))
            try options.setIntraOpNumThreads(Int32(threads))
        }
        let engine = try ORTSession(env: env, modelPath: model.path, sessionOptions: options)
        session = engine
        input = try engine.inputNames().first ?? "mix"
        output = try engine.outputNames().first ?? "stems"
    }

    func infer(_ tensor: ORTValue) throws -> ORTValue {
        let values = try session.run(withInputs: [input: tensor], outputNames: Set([output]), runOptions: nil)
        guard let value = values[output] else { throw StemFailure("Missing HTDemucs output.") }
        let info = try value.tensorTypeAndShapeInfo()
        guard info.elementType == .float, info.shape.map(\.intValue) == [1, 4, 2, StemSeparation.segment] else {
            throw StemFailure("Unexpected HTDemucs tensor shape or sample type.")
        }
        return value
    }
}

// A frame belongs to at most two windows. Only the previous window's 25% tail
// survives each hop. A single contributing window cancels its own weight exactly.
private final class StemWaveWriter {
    private let part: URL
    private let handle: FileHandle
    private let frames: Int
    private var written = 0
    private var tail = [Float](repeating: 0, count: StemSeparation.overlap * 2)
    private var buffer = [Int16](repeating: 0, count: 8192 * 2)

    init(folder: URL, name: String, frames: Int) throws {
        self.frames = frames
        part = folder.appendingPathComponent(name + ".wav.part")
        try Data(count: 44).write(to: part, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: part)
        try handle.seek(toOffset: 44)
    }

    func append(_ planes: UnsafeBufferPointer<Float>, start: Int, count: Int, first: Bool, last: Bool) throws {
        let n = StemSeparation.segment
        let overlap = StemSeparation.overlap
        for base in stride(from: 0, to: count, by: 8192) {
            try Task.checkCancellation()
            let size = min(8192, count - base)
            for i in 0..<size {
                let frame = base + i
                for channel in 0..<2 {
                    var value = planes[start + channel * n + frame]
                    if !first && frame < overlap {
                        // w(i) = min(i+1, N-i, overlap) / overlap for each contributing window.
                        let a = Float(overlap - frame) / Float(overlap)
                        let b = Float(frame + 1) / Float(overlap)
                        value = (tail[frame * 2 + channel] * a + value * b) / (a + b)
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
                let index = start + StemSeparation.hop + i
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
