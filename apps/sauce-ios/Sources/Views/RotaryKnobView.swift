import SwiftUI

struct HairlineMeter: View {
    let fraction: Float
    var reduction = false
    @Environment(\.signature) private var signature

    var body: some View {
        GeometryReader { proxy in
            let amount = CGFloat(min(1, max(0, fraction)))
            Capsule().fill(Ink.muted.opacity(0.25))
                .overlay(alignment: reduction ? .top : .bottom) {
                    Capsule().fill(fraction >= 1 ? Ink.rgb(0xFB7185) : signature.accent)
                        .frame(height: proxy.size.height * amount)
                }
        }
        .frame(width: 2.5)
        .accessibilityHidden(true)
    }
}

struct RotaryKnobView: View {
    let title: String
    let value: Float
    let range: ClosedRange<Float>
    let display: String
    let change: (Float) -> Void
    @Environment(\.signature) private var signature
    @State private var anchor: Float?

    var body: some View {
        let span = range.upperBound - range.lowerBound
        let ratio = Double((value - range.lowerBound) / span)
        let angle = 135 + 270 * ratio
        return ZStack {
            Canvas { context, size in
                let diameter = min(size.width, size.height)
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = diameter * 0.455
                func ring(to end: Double) -> Path {
                    var path = Path()
                    path.addArc(center: center, radius: radius, startAngle: .degrees(135),
                                endAngle: .degrees(end), clockwise: false)
                    return path
                }
                let style = StrokeStyle(lineWidth: 3, lineCap: .round)
                context.stroke(ring(to: 405), with: .color(Ink.muted.opacity(0.24)), style: style)
                if ratio > 0 {
                    context.drawLayer { layer in
                        layer.addFilter(.shadow(color: signature.accent.opacity(0.55), radius: 3))
                        layer.stroke(ring(to: angle), with: .color(signature.accent), style: style)
                    }
                }
            }
            Circle().fill(LinearGradient(colors: [Ink.recessed, Ink.chrome], startPoint: .top, endPoint: .bottom))
                .overlay(Circle().strokeBorder(Ink.stroke))
                .overlay(alignment: .top) {
                    Capsule().fill(signature.accent).frame(width: 2.5, height: 9).padding(.top, 3)
                }.rotationEffect(.degrees(angle + 90)).padding(8)
        }
        .aspectRatio(1, contentMode: .fit)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { change(0) }
        .highPriorityGesture(DragGesture(minimumDistance: 3)
            .onChanged { drag in
                let start = anchor ?? value
                anchor = start
                change(min(range.upperBound, max(range.lowerBound, start - Float(drag.translation.height) * span / 175)))
            }.onEnded { _ in anchor = nil })
        .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(display)
        .accessibilityAdjustableAction { direction in
            let step = span > 1 ? Float(0.5) : 0.01
            change(min(range.upperBound, max(range.lowerBound, value + (direction == .increment ? step : -step))))
        }
    }
}

struct RotaryRack: View {
    let snapshot: FfiPlaybackSnapshot
    @EnvironmentObject private var store: SauceAppStore
    @State private var detail: Int?
    @Environment(\.signature) private var signature
    private let names = ["COMP", "REVERB", "DELAY", "GAIN"]
    private var dsp: FfiDspParams { snapshot.dsp }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioHeading(number: "03", title: "Dynamics & space")
            HStack(alignment: .top, spacing: 8) {
                ForEach(0..<4, id: \.self) { i in channel(i) }
            }
            if let detail {
                Divider()
                editor(detail)
            }
        }.studioGlass()
    }

    private func channel(_ i: Int) -> some View {
        let value = [dsp.compAmount, dsp.reverbMix, dsp.delayMix, dsp.gainDb][i]
        let label = i == 3 ? String(format: "%+.1f dB", Double(value)) : "\(Int((value * 100).rounded()))%"
        return VStack(spacing: 5) {
            Text(names[i]).smallLabel()
            RotaryKnobView(title: names[i], value: value, range: i == 3 ? -24...12 : 0...1, display: label) { new in
                store.editDSP { p in
                    switch i {
                    case 0:
                        // The amount macro controls threshold and ratio in Rust.
                        p.compAmount = new
                        p.compThresholdDb = nil
                        p.compRatio = nil
                    case 1: p.reverbMix = new
                    case 2: p.delayMix = new
                    default: p.gainDb = new
                    }
                }
            }
            .padding(.horizontal, 4)
            .overlay(alignment: .leading) {
                if i == 0 { HairlineMeter(fraction: -snapshot.compGrDb / 24, reduction: true).padding(.vertical, 7) }
            }
            .overlay(alignment: .trailing) {
                if i == 3 {
                    HStack(spacing: 2) {
                        HairlineMeter(fraction: snapshot.masterPeakL)
                        HairlineMeter(fraction: snapshot.masterPeakR)
                    }.padding(.vertical, 7)
                }
            }
            Text(label).font(.caption.monospacedDigit().bold()).lineLimit(1).minimumScaleFactor(0.72)
            if i < 3 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { detail = detail == i ? nil : i }
                } label: {
                    HStack(spacing: 4) {
                        if i == 0 { Text("GR").font(.caption2.monospaced()) }
                        Image(systemName: "ellipsis")
                    }
                    .foregroundStyle(detail == i ? signature.accent : Ink.secondary)
                    .frame(maxWidth: .infinity, minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Fine tune \(names[i])")
            } else {
                Text("OUT L/R").font(.caption2.monospaced()).foregroundStyle(Ink.secondary).frame(height: 34)
            }
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private func editor(_ detail: Int) -> some View {
        switch detail {
        case 0:
            fine("Threshold", dsp.compThresholdDb ?? -28 * dsp.compAmount, -60...0, "%.1f dB") { $0.compThresholdDb = $1 }
            fine("Ratio", dsp.compRatio ?? (1 + 5 * dsp.compAmount), 1...20, "%.1f:1") { $0.compRatio = $1 }
            fine("Attack", dsp.compAttackMs ?? 10, 0.1...100, "%.1f ms") { $0.compAttackMs = $1 }
            fine("Release", dsp.compReleaseMs ?? 150, 10...1000, "%.0f ms") { $0.compReleaseMs = $1 }
            Text("Turning COMP sets threshold and ratio together.").font(.caption).foregroundStyle(Ink.secondary)
        case 1:
            fine("Room size", dsp.reverbRoomSize, 0.2...0.95, "%.2f") { $0.reverbRoomSize = $1 }
            fine("Damping", dsp.reverbDamping, 0.1...0.9, "%.2f") { $0.reverbDamping = $1 }
        default:
            fine("Time", dsp.delayTimeMs, 60...800, "%.0f ms") { $0.delayTimeMs = $1 }
            fine("Feedback", dsp.delayFeedback, 0...0.75, "%.2f") { $0.delayFeedback = $1 }
            Toggle("Ping-Pong", isOn: Binding(get: { dsp.delayPingPong }, set: { value in
                store.editDSP { $0.delayPingPong = value }
            })).tint(Ink.active)
        }
    }

    private func fine(_ name: String, _ value: Float, _ range: ClosedRange<Float>, _ format: String,
                      _ change: @escaping (inout FfiDspParams, Float) -> Void) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(String(format: format, Double(value))).monospacedDigit().foregroundStyle(Ink.secondary)
            }.font(.subheadline)
            Slider(value: Binding(get: { value }, set: { next in store.editDSP { change(&$0, next) } }),
                   in: range).accessibilityLabel(name)
        }
    }
}
