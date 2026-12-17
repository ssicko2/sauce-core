import AVFoundation
import AudioToolbox
import MediaPlayer
import UIKit
import sauce_audio_rt

enum TransportCommand {
    case play, pause, toggle, next, previous
    case seek(Double)
}

// A source node owns one scratch allocation via its block. AVAudioEngine
// serializes pulls for that node. No Swift array mutations or actor hops here.
private final class RenderBuffer: @unchecked Sendable {
    let capacity = 4096
    let samples: UnsafeMutablePointer<Float>

    init() {
        samples = .allocate(capacity: capacity * 2)
        samples.initialize(repeating: 0, count: capacity * 2)
    }

    deinit {
        samples.deinitialize(count: capacity * 2)
        samples.deallocate()
    }
}

// Construct the block outside MainActor isolation, including in Swift 6 builds.
private func makeRenderBlock(handle: UInt64, rate: UInt32) -> AVAudioSourceNodeRenderBlock {
    let scratch = RenderBuffer()
    return { silence, _, frameCount, output in
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        let frames = Int(frameCount)
        guard buffers.count == 2,
              buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
              Int(buffers[0].mDataByteSize) >= frames * MemoryLayout<Float>.stride,
              Int(buffers[1].mDataByteSize) >= frames * MemoryLayout<Float>.stride,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
            silence.pointee = true
            return kAudio_ParamError
        }
        let pcm = scratch.samples
        var offset = 0
        var hasAudio = false
        while offset < frames {
            let count = min(frames - offset, scratch.capacity)
            let rendered = sauce_rt_render_interleaved(handle, pcm, count, rate)
            if rendered > 0 { hasAudio = true }
            var i = 0
            while i < count {
                left[offset + i] = pcm[2 * i]
                right[offset + i] = pcm[2 * i + 1]
                i += 1
            }
            offset += count
        }
        silence.pointee = ObjCBool(!hasAudio)
        return noErr
    }
}

@MainActor
final class AudioHostEngine {
    private let session = AVAudioSession.sharedInstance()
    private let engine = AVAudioEngine()
    private let core: SauceCore
    private var source: AVAudioSourceNode?
    private(set) var sourceRate: Double = 0
    private var interrupted = false
    private var resumeAfterInterruption = false
    private var observers: [NSObjectProtocol] = []
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artwork: MPMediaItemArtwork?
    var onCommand: ((TransportCommand) -> Void)?
    var onError: ((Error) -> Void)?

    init(core: SauceCore) {
        self.core = core
        observeAudioSession()
        configureCommands()
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        for (command, token) in targets { command.removeTarget(token) }
        engine.stop()
    }

    func play() throws {
        guard !interrupted else { return }
        try ensureOutput()
        core.play()
    }

    func pause() {
        resumeAfterInterruption = false
        core.pause()
        if engine.isRunning { engine.pause() }
    }

    private func ensureOutput() throws {
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        let rate = session.sampleRate
        guard (8000...384000).contains(rate),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudio_ParamError))
        }
        if source == nil || sourceRate != rate {
            engine.stop()
            if let source { engine.detach(source) }
            let render = makeRenderBlock(handle: core.renderHandle(), rate: UInt32(rate.rounded()))
            let node = AVAudioSourceNode(format: stereo, renderBlock: render)
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: stereo)
            source = node
            sourceRate = rate
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func restoreOutputIfNeeded() {
        guard !interrupted, core.getPlaybackSnapshot().isPlaying,
              !engine.isRunning || sourceRate != session.sampleRate else { return }
        do { try ensureOutput() }
        catch {
            onCommand?(.pause)
            onError?(error)
        }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                             object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .began {
                    self.interrupted = true
                    let playing = self.core.getPlaybackSnapshot().isPlaying
                    self.onCommand?(.pause)
                    self.resumeAfterInterruption = playing
                } else if type == .ended {
                    self.interrupted = false
                    let resume = self.resumeAfterInterruption
                    self.resumeAfterInterruption = false
                    if resume && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        self.onCommand?(.play)
                    }
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                             object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                if AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable {
                    self?.onCommand?(.pause)
                } else {
                    self?.restoreOutputIfNeeded()
                }
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                             object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.restoreOutputIfNeeded() }
        })
    }

    private func bind(_ command: MPRemoteCommand, to action: TransportCommand) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onCommand?(action) }
            return .success
        }
        targets.append((command, token))
    }

    private func configureCommands() {
        let center = MPRemoteCommandCenter.shared()
        bind(center.playCommand, to: .play)
        bind(center.pauseCommand, to: .pause)
        bind(center.togglePlayPauseCommand, to: .toggle)
        bind(center.nextTrackCommand, to: .next)
        bind(center.previousTrackCommand, to: .previous)
        let scrub = center.changePlaybackPositionCommand
        scrub.isEnabled = true
        let token = scrub.addTarget { [weak self] event in
            guard let seek = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = seek.positionTime
            Task { @MainActor [weak self] in self?.onCommand?(.seek(position)) }
            return .success
        }
        targets.append((scrub, token))
    }

    func setArtwork(_ image: UIImage?) {
        artwork = image.map { cover in
            MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
        }
    }

    func clearNowPlaying() {
        artwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func updateNowPlaying(_ asset: FfiSauceAsset, snapshot: FfiPlaybackSnapshot) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: asset.displayTitle,
            MPMediaItemPropertyArtist: asset.displayArtist,
            MPMediaItemPropertyAlbumTitle: asset.album,
            MPMediaItemPropertyPlaybackDuration: snapshot.durationSecs,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.positionSecs,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.isPlaying ? Double(snapshot.timePitch.tempo) : 0.0
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
