import UIKit
import SwiftUI

struct CoverSignature {
    let accent: Color
    let onAccentText: Color

    static let neutral = CoverSignature(
        accent: Ink.adaptive(dark: 0xF5F5F7, light: 0x18181B),
        onAccentText: Ink.adaptive(dark: 0x111113, light: 0xFFFFFF)
    )
}

struct CoverPalette {
    let top: Color
    let right: Color
    let bottom: Color
    let left: Color
    let signature: CoverSignature

    static let fallback = CoverPalette(top: Ink.rgb(0x38BDF8), right: Ink.rgb(0xF472B6),
                                       bottom: Ink.rgb(0xC084FC), left: Ink.rgb(0x22D3EE),
                                       signature: .neutral)
}

// The digest is BLAKE3 of the entire tagged file, including its embedded art.
// Keep only the most recent revision per asset and bound the whole cache.
actor CoverPaletteExtractor {
    private var cache: [String: (digest: String, palette: CoverPalette)] = [:]

    func invalidate(_ id: String) { cache.removeValue(forKey: id) }
    func removeAll() { cache.removeAll() }

    func palette(for asset: FfiSauceAsset, cover: UIImage?) -> CoverPalette {
        guard let image = cover?.cgImage else { return .fallback }
        if let hit = cache[asset.sauceId], hit.digest == asset.blake3Hash { return hit.palette }
        let palette = Self.measure(image)
        if cache.count >= 100, let first = cache.keys.first { cache.removeValue(forKey: first) }
        cache[asset.sauceId] = (asset.blake3Hash, palette)
        return palette
    }

    private struct Samples {
        var rgb = SIMD3<Double>(repeating: 0)
        var weight = 0.0

        mutating func add(_ pixel: SIMD3<Double>, weight w: Double) {
            rgb += pixel * w
            weight += w
        }

        var average: SIMD3<Double> { rgb / max(weight, 0.00001) }
        var color: Color {
            let v = average
            return Color(.sRGB, red: v.x, green: v.y, blue: v.z)
        }
    }

    private static func measure(_ image: CGImage) -> CoverPalette {
        // Match the visible center crop before sampling eight pixels per edge.
        let side = min(image.width, image.height)
        let rect = CGRect(x: CGFloat((image.width - side) / 2), y: CGFloat((image.height - side) / 2),
                          width: CGFloat(side), height: CGFloat(side))
        guard let crop = image.cropping(to: rect), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                      bytesPerRow: 256, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                          CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return .fallback }
        defer { withExtendedLifetime(context) {} }
        context.interpolationQuality = .medium
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        var edges = [Samples](repeating: Samples(), count: 4)
        var hues = [Samples](repeating: Samples(), count: 24)
        var colorful = 0
        for y in 0..<64 {
            for x in 0..<64 {
                let offset = (y * 64 + x) * 4
                let alpha = Double(bytes[offset + 3])
                guard alpha > 32 else { continue }
                let rgb = SIMD3(Double(bytes[offset]), Double(bytes[offset + 1]), Double(bytes[offset + 2])) / alpha
                let high = max(rgb.x, rgb.y, rgb.z)
                let delta = high - min(rgb.x, rgb.y, rgb.z)
                let weight = alpha / 255
                if y < 8 { edges[0].add(rgb, weight: weight) }
                if x >= 56 { edges[1].add(rgb, weight: weight) }
                if y >= 56 { edges[2].add(rgb, weight: weight) }
                if x < 8 { edges[3].add(rgb, weight: weight) }
                guard delta > 0.085, high > 0.15 else { continue }
                colorful += 1
                let hue: Double
                if high == rgb.x { hue = (rgb.y - rgb.z) / delta }
                else if high == rgb.y { hue = 2 + (rgb.z - rgb.x) / delta }
                else { hue = 4 + (rgb.x - rgb.y) / delta }
                let bin = Int(((hue + 6) * 4).rounded()) % hues.count
                hues[bin].add(rgb, weight: weight * delta)
            }
        }
        let signature: CoverSignature
        if colorful >= 42, let dominant = hues.max(by: { $0.weight < $1.weight }) {
            signature = normalized(dominant.average)
        } else {
            signature = .neutral
        }
        return CoverPalette(top: edges[0].color, right: edges[1].color,
                            bottom: edges[2].color, left: edges[3].color, signature: signature)
    }

    private static func normalized(_ rgb: SIMD3<Double>) -> CoverSignature {
        let minimum = min(rgb.x, rgb.y, rgb.z)
        let range = max(rgb.x, rgb.y, rgb.z) - minimum
        guard range > 0.01 else { return .neutral }
        let hue = (rgb - SIMD3(repeating: minimum)) / range

        // Normalize chroma, then move toward black or white until relative
        // luminance leaves room for at least 4.5:1 on both text and canvas.
        func variant(target: Double) -> UIColor {
            func linear(_ v: Double) -> Double {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            var lower = 0.0, upper = 1.0
            var value = hue
            for _ in 0..<14 {
                let lightness = (lower + upper) / 2
                let chroma = 0.78 * (1 - abs(2 * lightness - 1))
                value = hue * chroma + SIMD3(repeating: lightness - chroma / 2)
                let y = 0.2126 * linear(value.x) + 0.7152 * linear(value.y) + 0.0722 * linear(value.z)
                if y < target { lower = lightness } else { upper = lightness }
            }
            return UIColor(red: CGFloat(value.x), green: CGFloat(value.y), blue: CGFloat(value.z), alpha: 1)
        }
        let dark = variant(target: 0.49), light = variant(target: 0.125)
        let accent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
        return CoverSignature(accent: accent, onAccentText: CoverSignature.neutral.onAccentText)
    }
}
