import SwiftUI
import UIKit

enum Ink {
    static func rgb(_ value: Int) -> Color { adaptive(dark: value, light: value) }

    static func adaptive(dark: Int, light: Int, darkAlpha: CGFloat = 1) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: traits.userInterfaceStyle == .dark ? darkAlpha : 1)
        })
    }

    static let canvas = adaptive(dark: 0x0E0E10, light: 0xF4F4F7)
    static let chrome = adaptive(dark: 0x141416, light: 0xEAEAEF)
    static let card = adaptive(dark: 0x18181C, light: 0xFFFFFF)
    static let glass = adaptive(dark: 0x141418, light: 0xFFFFFF, darkAlpha: 0.72)
    static let recessed = adaptive(dark: 0x202024, light: 0xEFEFF4)
    static let stroke = adaptive(dark: 0xFFFFFF, light: 0xD8D8E0, darkAlpha: 0.08)
    static let primary = adaptive(dark: 0xF5F5F7, light: 0x141416)
    static let secondary = adaptive(dark: 0xA1A1AA, light: 0x52525B)
    static let muted = adaptive(dark: 0x636369, light: 0x71717A)
    static let active = rgb(0x22C55E)
    static let createFill = adaptive(dark: 0xF5F5F7, light: 0x18181B)
    static let createGlyph = adaptive(dark: 0x0E0E10, light: 0xFFFFFF)
}

extension View {
    func floatingChrome(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Ink.chrome.opacity(0.76), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Ink.stroke, lineWidth: 0.8).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    func studioGlass() -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return padding(16).background(Ink.glass, in: shape).background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Ink.stroke, lineWidth: 0.7).allowsHitTesting(false))
    }

    func obsidianPanel(radius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Ink.card, in: shape)
            .overlay(shape.strokeBorder(Ink.stroke, lineWidth: 1).allowsHitTesting(false))
    }

    func smallLabel() -> some View {
        font(.system(size: 11, weight: .semibold, design: .monospaced))
            .tracking(1.2)
            .foregroundStyle(Ink.secondary)
    }
}

struct ActionStyle: ButtonStyle {
    var light = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.signature) private var colors

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(light ? colors.onAccentText : Ink.primary)
            .background(light ? colors.accent : Ink.recessed, in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
    }
}

struct ScreenHeading: View {
    let title: String
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showSettings = false

    var body: some View {
        HStack {
            Text(title).font(.system(size: 36, weight: .bold)).tracking(-1.4)
            Spacer()
            if sizeClass != .regular {
                Image("SauceLogoCutout").resizable().scaledToFit()
                    .frame(width: 28, height: 28).accessibilityHidden(true)
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape").font(.body.weight(.medium))
                        .frame(width: 40, height: 40).background(Ink.recessed, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Appearance and app settings")
            }
        }
        .padding(.top, 12)
        .sheet(isPresented: $showSettings) { AppearanceView() }
    }
}

struct Artwork: View {
    let image: UIImage?
    var radius: CGFloat = 12

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Ink.card.aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image("SauceLogoCutout").resizable().scaledToFit().scaleEffect(0.84)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.ultraThinMaterial)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(image == nil ? .clear : Color.white.opacity(0.17), lineWidth: 1 / displayScale))
            .accessibilityHidden(true)
    }

    @Environment(\.displayScale) private var displayScale
}

struct Badge: View {
    let text: String
    var highlighted = false
    @Environment(\.signature) private var signature
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold, design: .monospaced))
            .lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(highlighted ? signature.accent : Ink.secondary)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(highlighted ? signature.accent.opacity(0.1) : Ink.recessed, in: Capsule())
    }
}

extension FfiSauceAsset {
    var displayTitle: String {
        title.isEmpty ? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent : title
    }
    var displayArtist: String { artist.isEmpty ? "Unknown artist" : artist }
    var formatLabel: String {
        (codec.isEmpty ? URL(fileURLWithPath: filePath).pathExtension : codec).uppercased()
    }
}

func playbackTime(_ seconds: Double) -> String {
    let time = Int(max(0, seconds.rounded(.down)))
    return String(format: "%d:%02d", time / 60, time % 60)
}
