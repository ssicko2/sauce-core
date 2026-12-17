import SwiftUI

struct WaveformTimelineView: View {
    let track: FfiSauceAsset
    let snapshot: FfiPlaybackSnapshot
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var peaks = [Float]()
    @State private var error: String?
    @State private var retry = 0
    @State private var grabTime: Double?

    private enum Edge: String { case start = "IN", end = "OUT", a = "A", b = "B" }
    private var duration: Double { max(0.001, snapshot.durationSecs) }
    private var gap: Double { min(0.05, duration / 4) }

    // Rust uses a zero end to mean the enclosing end.
    private var region: FfiRegionParams {
        var r = snapshot.region
        if r.trimEndSecs == 0 { r.trimEndSecs = duration }
        if r.loopEndSecs == 0 { r.loopEndSecs = r.trimEndSecs }
        r.loopStartSecs = max(r.trimStartSecs, r.loopStartSecs)
        r.loopEndSecs = min(r.loopEndSecs, r.trimEndSecs)
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StudioHeading(number: "01", title: "Waveform")
                Spacer()
                Text(timestamp(snapshot.positionSecs)).font(.subheadline.monospacedDigit().bold())
            }
            HStack {
                Badge(text: "TRIM IN  \(timestamp(region.trimStartSecs))")
                Spacer()
                Badge(text: "TRIM OUT  \(timestamp(region.trimEndSecs))")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(Ink.secondary)
                Button("Retry waveform") { retry += 1 }.buttonStyle(SmallPill())
            } else if peaks.isEmpty {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { tick in
                    let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    RoundedRectangle(cornerRadius: 12).fill(Ink.recessed)
                        .overlay {
                            GeometryReader { proxy in
                                LinearGradient(colors: [.clear, signature.accent.opacity(0.12), .clear],
                                               startPoint: .leading, endPoint: .trailing)
                                    .offset(x: proxy.size.width * CGFloat(phase * 2 - 1))
                            }
                        }.clipped().overlay { Text("DECODING").smallLabel() }
                }.frame(height: 146)
            } else {
                timeline
            }
            HStack(spacing: 6) {
                Button("A–B LOOP") { toggleLoop() }
                    .foregroundStyle(region.loopEnabled ? signature.accent : Ink.secondary)
                    .overlay(Capsule().strokeBorder(region.loopEnabled ? signature.accent : .clear))
                Spacer(minLength: 0)
                Button("SET A") { move(.a, to: snapshot.positionSecs) }
                Button("SET B") { move(.b, to: snapshot.positionSecs) }
            }.buttonStyle(SmallPill())
            HStack {
                if region.loopEnabled {
                    Text("\(timestamp(region.loopStartSecs)) → \(timestamp(region.loopEndSecs))")
                        .font(.caption.monospacedDigit()).foregroundStyle(signature.accent)
                }
                Spacer()
                Button("RESET REGION") { store.resetRegionParams() }.font(.caption.bold())
            }
        }
        .studioGlass()
        .task(id: "\(track.blake3Hash)-\(retry)") {
            error = nil
            peaks = []
            do {
                let values = try await store.getTrackWaveform(track)
                if !Task.isCancelled { peaks = values }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private var timeline: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 30)
            let r = region
            ZStack(alignment: .topLeading) {
                bars(r, width: width)
                    .frame(width: width, height: 80).offset(x: 15, y: 33)
                Rectangle().fill(Ink.primary).frame(width: 1.5, height: 84)
                    .offset(x: 15 + width * CGFloat(snapshot.positionSecs / duration), y: 31)
                    .allowsHitTesting(false)
                handle(.start, r.trimStartSecs, width)
                handle(.end, r.trimEndSecs, width)
                if r.loopEnabled {
                    handle(.a, r.loopStartSecs, width)
                    handle(.b, r.loopEndSecs, width)
                }
            }
            .frame(width: proxy.size.width, height: 146, alignment: .topLeading)
            .coordinateSpace(name: "wave")
        }
        .frame(height: 146)
        .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 12))
    }

    private func bars(_ r: FfiRegionParams, width: CGFloat) -> some View {
        Canvas { context, size in
            let step = size.width / CGFloat(max(peaks.count, 1))
            if r.loopEnabled {
                let x = size.width * CGFloat(r.loopStartSecs / duration)
                let span = size.width * CGFloat((r.loopEndSecs - r.loopStartSecs) / duration)
                context.fill(Path(CGRect(x: x, y: 0, width: span, height: size.height)),
                             with: .color(signature.accent.opacity(0.14)))
            }
            for (index, peak) in peaks.enumerated() {
                let seconds = (Double(index) + 0.5) / Double(peaks.count) * duration
                let visible = seconds >= r.trimStartSecs && seconds <= r.trimEndSecs
                let color = seconds <= snapshot.positionSecs ? signature.accent : Ink.primary.opacity(0.58)
                let height = max(1.5, size.height * CGFloat(peak))
                let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                                  width: step * 0.72, height: height)
                context.fill(Path(rect), with: .color(visible ? color : Ink.muted.opacity(0.26)))
            }
        }
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged {
            store.send(.seek(duration * Double(min(1, max(0, $0.location.x / width)))))
        })
    }

    private func handle(_ edge: Edge, _ time: Double, _ width: CGFloat) -> some View {
        let loop = edge == .a || edge == .b
        let color = loop ? signature.accent : Ink.primary
        let x = 15 + width * CGFloat(time / duration)
        // Keep both grips reachable even for a short loop on a long track.
        // Only the grips move apart. The lines stay at their exact sample times.
        let pair = loop ? (region.loopStartSecs, region.loopEndSecs) : (region.trimStartSecs, region.trimEndSecs)
        let middle = 15 + width * CGFloat((pair.0 + pair.1) / (2 * duration))
        let center = min(width - 5, max(35, middle))
        let leading = edge == .a || edge == .start
        let grip = leading ? min(x, center - 20) : max(x, center + 20)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(color).frame(width: 2, height: loop ? 57 : 82)
                .position(x: x, y: loop ? 87 : 73).allowsHitTesting(false)
            Path { p in
                p.move(to: CGPoint(x: x, y: loop ? 115 : 32))
                p.addLine(to: CGPoint(x: grip, y: loop ? 128 : 18))
            }.stroke(color, lineWidth: 1.5).allowsHitTesting(false)
            Text(edge.rawValue).font(.system(size: 10, weight: .heavy))
                .foregroundStyle(loop ? signature.onAccentText : Ink.canvas)
                .frame(width: 29, height: 22).background(color, in: Capsule())
                .frame(width: 38, height: 40).contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("wave"))
                    .onChanged { drag in
                        let initial = grabTime ?? time
                        grabTime = initial
                        move(edge, to: initial + Double(drag.translation.width / width) * duration)
                    }
                    .onEnded { _ in grabTime = nil })
                .accessibilityLabel("\(edge.rawValue) \(timestamp(time))")
                .accessibilityAdjustableAction { move(edge, to: time + ($0 == .increment ? 0.1 : -0.1)) }
                .position(x: grip, y: loop ? 128 : 18)
        }
    }

    private func move(_ edge: Edge, to seconds: Double) {
        var r = region
        switch edge {
        case .start:
            r.trimStartSecs = min(r.trimEndSecs - gap, max(0, seconds))
            r.loopStartSecs = max(r.trimStartSecs, r.loopStartSecs)
            r.loopEndSecs = max(r.loopEndSecs, r.loopStartSecs + gap)
        case .end:
            r.trimEndSecs = max(r.trimStartSecs + gap, min(duration, seconds))
            r.loopEndSecs = min(r.trimEndSecs, r.loopEndSecs)
            r.loopStartSecs = min(r.loopStartSecs, r.loopEndSecs - gap)
        case .a:
            r.loopStartSecs = min(r.loopEndSecs - gap, max(r.trimStartSecs, seconds))
        case .b:
            r.loopEndSecs = max(r.loopStartSecs + gap, min(r.trimEndSecs, seconds))
        }
        store.setRegionParams(r)
    }

    private func toggleLoop() {
        var r = region
        r.loopEnabled.toggle()
        store.setRegionParams(r)
    }

    private func timestamp(_ seconds: Double) -> String {
        let tenths = Int(max(0, seconds) * 10)
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }
}
