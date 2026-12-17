import SwiftUI

// Integrate a smoothstep velocity ramp analytically. Each tempo change starts
// at the current phase and velocity, even if a previous ramp is unfinished.
struct PlatterMotion {
    private var start = ProcessInfo.processInfo.systemUptime
    private var origin = 0.0
    private var from = 0.0
    private var target = 0.0
    private let ramp = 0.62

    mutating func drive(tempo: Float, playing: Bool, now: Double) {
        let next = playing ? 33.3 * 6 * Double(tempo) : 0
        guard next != target else { return }
        let u = min(1, max(0, (now - start) / ramp))
        origin = degrees(at: now).truncatingRemainder(dividingBy: 360)
        from += (target - from) * u * u * (3 - 2 * u)
        start = now
        target = next
    }

    func degrees(at now: Double) -> Double {
        let t = max(0, now - start)
        let u = min(1, t / ramp)
        let integral = u * u * u * (1 - 0.5 * u)
        return origin + ramp * (from * u + (target - from) * integral) + target * max(0, t - ramp)
    }
}

struct VinylDiscView: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var settings: AppAppearanceSettings
    @Environment(\.signature) private var signature
    @State private var stopped = true

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let size = side * 0.94
            ZStack {
                wax
                grooves
                // The studio light is fixed in the room while the label rotates.
                Circle().fill(LinearGradient(colors: [
                    .clear, .white.opacity(0.025), .white.opacity(0.19), .clear,
                    .black.opacity(0.08), .white.opacity(0.085), .clear
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.85), .clear, .white.opacity(0.45)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2)
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: stopped)) { _ in
                    label(size)
                        .rotationEffect(.degrees(store.clock.motion.degrees(at: ProcessInfo.processInfo.systemUptime)))
                        .transaction { $0.animation = nil }
                }
                Circle().fill(.black).frame(width: size * 0.044, height: size * 0.044)
                    .overlay(Circle().strokeBorder(.white.opacity(0.68), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.6), radius: 1, y: 1)
            }
            .frame(width: size, height: size)
            .frame(width: side, height: side)
            .overlay { arm(side) }
            .contentShape(Circle())
            .onTapGesture { store.send(.toggle) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(store.playing ? "Pause" : "Play")
            .accessibilityAddTraits(.isButton)
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: store.playing) {
            stopped = false
            if !store.playing {
                do { try await Task.sleep(for: .milliseconds(660)) } catch { return }
                stopped = true
            }
        }
    }

    @ViewBuilder private var wax: some View {
        switch settings.vinylStyle {
        case .transparent: Circle().fill(.white.opacity(0.11))
        case .black:
            Circle().fill(LinearGradient(colors: [Ink.rgb(0x0B0B0D), Ink.rgb(0x141417)],
                                         startPoint: .top, endPoint: .bottom))
        case .custom:
            Circle().fill(RadialGradient(colors: [settings.wax.opacity(0.55), settings.wax.opacity(0.93)],
                                         center: .center, startRadius: 0, endRadius: 180))
        }
    }

    private var grooves: some View {
        Canvas { context, bounds in
            let side = bounds.width
            let rect = CGRect(origin: .zero, size: bounds)
            for i in 0..<72 {
                let inset = side * (0.008 + CGFloat(i) * 0.0043)
                let path = Path(ellipseIn: rect.insetBy(dx: inset, dy: inset))
                let opacity = i % 12 == 0 ? 0.29 : (i % 3 == 0 ? 0.14 : 0.085)
                context.stroke(path, with: .color(.white.opacity(opacity)), lineWidth: max(0.24, side * 0.00155))
            }
        }
    }

    @ViewBuilder private func label(_ size: CGFloat) -> some View {
        if let cover = store.cover {
            Image(uiImage: cover).resizable().scaledToFill()
                .frame(width: size * 0.36, height: size * 0.36).clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.7))
        } else {
            // The ring spans 72% of the square PNG. Leave room for the drips.
            Image("SauceVinylLabel").resizable().scaledToFit()
                .frame(width: size * 0.50, height: size * 0.50)
        }
    }

    private func arm(_ side: CGFloat) -> some View {
        let pivot = UnitPoint(x: 0.92, y: 0.095)
        let metal = LinearGradient(colors: [.white, .gray, .white, .gray],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
        return ZStack(alignment: .topLeading) {
            Path { p in
                p.move(to: CGPoint(x: side * pivot.x, y: side * pivot.y))
                p.addLine(to: CGPoint(x: side * 1.01, y: side * 0.44))
                p.addLine(to: CGPoint(x: side * 0.99, y: side * 0.54))
            }
            .stroke(metal, style: StrokeStyle(lineWidth: side * 0.009, lineCap: .round, lineJoin: .round))
            RoundedRectangle(cornerRadius: 2).fill(Ink.rgb(0x17171D))
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.white.opacity(0.4), lineWidth: 0.6))
                .frame(width: side * 0.04, height: side * 0.10)
                .rotationEffect(.degrees(12)).position(x: side * 0.99, y: side * 0.545)
            Circle().fill(signature.accent).frame(width: side * 0.018, height: side * 0.018)
                .shadow(color: signature.accent, radius: store.playing ? 5 : 0)
                .opacity(store.playing ? 1 : 0.32).position(x: side * 0.982, y: side * 0.577)
            Circle().fill(metal).overlay(Circle().fill(.black.opacity(0.68)).padding(side * 0.012))
                .overlay(Circle().fill(metal).padding(side * 0.025))
                .frame(width: side * 0.085, height: side * 0.085)
                .position(x: side * pivot.x, y: side * pivot.y)
        }
        .frame(width: side, height: side)
        .rotationEffect(.degrees(store.playing ? 26 : -3), anchor: pivot)
        .shadow(color: .black.opacity(0.5), radius: store.playing ? 2 : 5, y: 3)
        .animation(.easeInOut(duration: 0.5), value: store.playing)
        .allowsHitTesting(false)
    }
}
