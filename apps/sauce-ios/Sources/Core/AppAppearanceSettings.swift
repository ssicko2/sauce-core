import SwiftUI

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

@MainActor
final class AppAppearanceSettings: ObservableObject {
    @Published var themeMode: ThemeMode {
        didSet { defaults.set(themeMode.rawValue, forKey: "themeMode") }
    }
    @Published var dynamicCoverAccent: Bool {
        didSet { defaults.set(dynamicCoverAccent, forKey: "dynamicCoverAccent") }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["themeMode": "dark", "dynamicCoverAccent": true])
        themeMode = ThemeMode(rawValue: defaults.string(forKey: "themeMode") ?? "dark") ?? .dark
        dynamicCoverAccent = defaults.bool(forKey: "dynamicCoverAccent")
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
