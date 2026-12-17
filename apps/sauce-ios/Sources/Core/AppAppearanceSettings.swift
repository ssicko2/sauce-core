import SwiftUI
import UIKit

enum ThemeMode: String, CaseIterable {
    case dark, light, system
    var scheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }
}

enum VinylStyle: String, CaseIterable {
    case transparent, black, custom

    var title: String {
        switch self {
        case .transparent: return "Transparent"
        case .black: return "Classic Black"
        case .custom: return "Custom Color"
        }
    }
}

@MainActor
final class AppAppearanceSettings: ObservableObject {
    @Published var themeMode: ThemeMode {
        didSet { defaults.set(themeMode.rawValue, forKey: "themeMode") }
    }
    @Published var dynamicCoverAccent: Bool {
        didSet { defaults.set(dynamicCoverAccent, forKey: "dynamicCoverAccent") }
    }
    @Published var stemSplitQuality: StemSplitQuality {
        didSet { defaults.set(stemSplitQuality.rawValue, forKey: "stemSplitQuality") }
    }

    @Published var alwaysShowVinyl: Bool {
        didSet { defaults.set(alwaysShowVinyl, forKey: "alwaysShowVinyl") }
    }
    @Published var vinylStyle: VinylStyle {
        didSet { defaults.set(vinylStyle.rawValue, forKey: "vinylStyle") }
    }
    @Published var vinylCustomColorHex: String {
        didSet { defaults.set(vinylCustomColorHex, forKey: "vinylCustomColorHex") }
    }

    var wax: Color {
        get { Ink.rgb(Int(vinylCustomColorHex.dropFirst(), radix: 16) ?? 0x818CF8) }
        set {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard UIColor(newValue).getRed(&r, green: &g, blue: &b, alpha: &a) else { return }
            let bytes = [r, g, b].map { Int((min(1, max(0, $0)) * 255).rounded()) }
            vinylCustomColorHex = String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["themeMode": "dark", "dynamicCoverAccent": true, "stemSplitQuality": "fast"])
        stemSplitQuality = StemSplitQuality(rawValue: defaults.string(forKey: "stemSplitQuality") ?? "") ?? .fast
        themeMode = ThemeMode(rawValue: defaults.string(forKey: "themeMode") ?? "dark") ?? .dark
        dynamicCoverAccent = defaults.bool(forKey: "dynamicCoverAccent")
        alwaysShowVinyl = defaults.bool(forKey: "alwaysShowVinyl")
        vinylStyle = VinylStyle(rawValue: defaults.string(forKey: "vinylStyle") ?? "") ?? .transparent
        vinylCustomColorHex = defaults.string(forKey: "vinylCustomColorHex") ?? "#818CF8"
    }
}

private struct SignatureKey: EnvironmentKey {
    static let defaultValue = CoverSignature.neutral
}

extension EnvironmentValues {
    var signature: CoverSignature {
        get { self[SignatureKey.self] }
        set { self[SignatureKey.self] = newValue }
    }
}
