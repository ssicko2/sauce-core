import SwiftUI
import UIKit

enum Ink {
    static let canvas = Color(red: 14/255, green: 14/255, blue: 16/255)
    static let card = Color(red: 20/255, green: 20/255, blue: 22/255)
    static let stroke = Color(red: 35/255, green: 35/255, blue: 41/255)
    static let primary = Color(red: 245/255, green: 245/255, blue: 247/255)
    static let secondary = Color(red: 161/255, green: 161/255, blue: 170/255)
}

extension View {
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

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(light ? Ink.canvas : Ink.primary)
            .background(light ? Ink.primary : Ink.stroke, in: RoundedRectangle(cornerRadius: 14))
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
    }
}

struct ScreenHeading: View {
    let title: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 36, weight: .bold)).tracking(-1.4)
            Spacer()
            Text("sauce.").font(.system(size: 20, weight: .black, design: .rounded).italic())
                .tracking(-1).foregroundStyle(Ink.secondary)
        }
        .padding(.top, 12)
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
                    ZStack {
                        LinearGradient(colors: [Ink.stroke, Ink.canvas], startPoint: .topLeading, endPoint: .bottomTrailing)
                        ForEach(0..<6, id: \.self) { ring in
                            Circle().stroke(Ink.secondary.opacity(0.13), lineWidth: 0.7)
                                .scaleEffect(0.56 + CGFloat(ring) * 0.075)
                        }
                        Image(systemName: "waveform").resizable().scaledToFit()
                            .scaleEffect(0.36).foregroundStyle(Ink.primary)
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.07)))
            .accessibilityHidden(true)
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
