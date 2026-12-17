import SwiftUI

struct EqCurveView: View {
    let gains: [Float]
    let rate: Double
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var active: Int?
    private let names = ["60 Hz", "250 Hz", "1 kHz", "4 kHz", "12 kHz"]
    private let presets: [(String, [Float])] = [
        ("Flat", [0, 0, 0, 0, 0]), ("Bass", [6, 2, -1, 0, 1]),
        ("Vocal", [-3, -2, 2, 4, 1]), ("Lo-Fi", [2, 1, -1, -4, -10]), ("Club", [5, 1, -2, 3, 5])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                StudioHeading(number: "02", title: "Equalizer")
                Spacer()
                if let active {
                    Badge(text: names[active] + String(format: "  %+.1f dB", Double(gains[active])), highlighted: true)
                } else { Badge(text: "5 BAND") }
            }
            GeometryReader { proxy in
                let width = max(1, proxy.size.width - 44)
                ZStack(alignment: .topLeading) {
                    EQGraph(gains: gains, rate: rate, accent: signature.accent)
                        .equatable().frame(width: width, height: 128).offset(x: 24, y: 18)
                    ForEach(0..<3, id: \.self) { i in
                        Text(["+12", "0", "−12"][i]).font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Ink.secondary).position(x: 9, y: 18 + CGFloat(i) * 64)
                    }
                    ForEach(0..<5, id: \.self) { index in
                        node(index, width: width)
                    }
                }
                .frame(width: proxy.size.width, height: 188, alignment: .topLeading)
                .coordinateSpace(name: "curve")
            }.frame(height: 188)
            HStack(spacing: 5) {
                ForEach(presets.indices, id: \.self) { i in
                    let preset = presets[i]
                    Button { store.editDSP { $0.eqGainsDb = preset.1 } } label: {
                        Text(preset.0).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .foregroundStyle(gains == preset.1 ? signature.onAccentText : Ink.secondary)
                            .background(gains == preset.1 ? signature.accent : Ink.recessed, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }.studioGlass()
    }

    @ViewBuilder private func node(_ index: Int, width: CGFloat) -> some View {
        let x = 24 + width * EQGraph.location(index)
        let y = 82 - CGFloat(gains[index]) * 64 / 12
        Text(names[index]).font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(Ink.secondary).position(x: x, y: 174)
        Circle().fill(signature.accent).frame(width: 14, height: 14)
            .overlay(Circle().strokeBorder(signature.onAccentText.opacity(0.55), lineWidth: 1.5))
            .shadow(color: signature.accent.opacity(0.55), radius: 7)
            .scaleEffect(active == index ? 1.3 : 1)
            .frame(width: 40, height: 40).contentShape(Rectangle())
            .onTapGesture(count: 2) { set(index, 0) }
            .highPriorityGesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("curve"))
                .onChanged { drag in
                    active = index
                    set(index, Float((82 - drag.location.y) * 12 / 64))
                }.onEnded { _ in active = nil })
            .accessibilityLabel(names[index])
            .accessibilityValue(String(format: "%.1f dB", Double(gains[index])))
            .accessibilityAdjustableAction { set(index, gains[index] + ($0 == .increment ? 0.5 : -0.5)) }
            .position(x: x, y: y)
    }

    private func set(_ index: Int, _ gain: Float) {
        store.editDSP { $0.eqGainsDb[index] = min(12, max(-12, gain)) }
    }
}

// Evaluate the same two shelves (S=1) and three bells (Q=1) as
// sauce-dsp/src/dsp.rs. Nodes show target gains, the line is the cascade.
private struct EQGraph: View, Equatable {
    let gains: [Float]
    let rate: Double
    let accent: Color
    static let centers = [60.0, 250, 1000, 4000, 12000]
    static func location(_ i: Int) -> CGFloat { CGFloat(log(centers[i] / 30) / log(640.0)) }

    var body: some View {
        Canvas { context, size in
            var grid = Path()
            for i in 0..<5 {
                let x = size.width * Self.location(i)
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for i in 0..<3 {
                let y = size.height * CGFloat(i) / 2
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(Ink.muted.opacity(0.36)), lineWidth: 0.6)
            let filters = (0..<5).map { coefficients($0) }
            var line = Path()
            for i in 0...160 {
                let t = Double(i) / 160
                let frequency = min(rate * 0.49, 30 * pow(640.0, t))
                let w = 2 * Double.pi * frequency / rate
                let c = cos(w), s = sin(w)
                var db = 0.0
                for f in filters {
                    let top = power(f[0], f[1], f[2], c, s)
                    let bottom = power(f[3], f[4], f[5], c, s)
                    db += 10 * log10(top / bottom)
                }
                let point = CGPoint(x: CGFloat(t) * size.width, y: size.height * CGFloat(0.5 - db / 24))
                if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            context.stroke(line, with: .color(accent), lineWidth: 1.8)
            line.addLine(to: CGPoint(x: size.width, y: size.height))
            line.addLine(to: CGPoint(x: 0, y: size.height))
            line.closeSubpath()
            context.fill(line, with: .linearGradient(Gradient(colors: [accent.opacity(0.25), .clear]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        }
    }

    private func power(_ a: Double, _ b: Double, _ d: Double, _ c: Double, _ s: Double) -> Double {
        let re = b + (a + d) * c
        let im = (a - d) * s
        return re * re + im * im
    }

    private func coefficients(_ band: Int) -> [Double] {
        let w = 2 * Double.pi * min(Self.centers[band] / rate, 0.48)
        let s = sin(w), c = cos(w)
        let a = pow(10.0, Double(gains[band]) / 40)
        let p = a + 1, m = a - 1, k = sqrt(2 * a) * s
        if band == 0 {
            return [a * (p - m*c + k), 2*a*(m - p*c), a * (p - m*c - k),
                    p + m*c + k, -2*(m + p*c), p + m*c - k]
        }
        if band == 4 {
            return [a * (p + m*c + k), -2*a*(m + p*c), a * (p + m*c - k),
                    p - m*c + k, 2*(m - p*c), p - m*c - k]
        }
        return [1 + s*a/2, -2*c, 1 - s*a/2, 1 + s/(2*a), -2*c, 1 - s/(2*a)]
    }
}
