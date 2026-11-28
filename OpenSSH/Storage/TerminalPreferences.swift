import AppKit

/// Terminal appearance, edited in Settings and read when a terminal opens.
struct TerminalPreferences {
    enum Theme: String, CaseIterable, Identifiable {
        case dark, light, solarizedDark

        var id: String { rawValue }

        var label: String {
            switch self {
            case .dark: return "Dark"
            case .light: return "Light"
            case .solarizedDark: return "Solarized Dark"
            }
        }

        var background: NSColor {
            switch self {
            case .dark: return NSColor(calibratedWhite: 0.11, alpha: 1)
            case .light: return NSColor(calibratedWhite: 0.98, alpha: 1)
            case .solarizedDark: return NSColor(srgbRed: 0, green: 0.169, blue: 0.212, alpha: 1)
            }
        }

        var foreground: NSColor {
            switch self {
            case .dark: return NSColor(calibratedWhite: 0.9, alpha: 1)
            case .light: return NSColor(calibratedWhite: 0.12, alpha: 1)
            case .solarizedDark: return NSColor(srgbRed: 0.514, green: 0.580, blue: 0.588, alpha: 1)
            }
        }
    }

    enum Keys {
        static let fontName = "terminal.fontName"
        static let fontSize = "terminal.fontSize"
        static let theme = "terminal.theme"
        static let optionAsMeta = "terminal.optionAsMeta"
    }

    var fontName: String
    var fontSize: Double
    var theme: Theme
    var optionAsMeta: Bool

    static var current: TerminalPreferences {
        let defaults = UserDefaults.standard
        let size = defaults.double(forKey: Keys.fontSize)
        return TerminalPreferences(
            fontName: defaults.string(forKey: Keys.fontName) ?? "",
            fontSize: size > 0 ? size : 13,
            theme: Theme(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .dark,
            optionAsMeta: defaults.object(forKey: Keys.optionAsMeta) as? Bool ?? true
        )
    }

    var font: NSFont {
        let size = CGFloat(fontSize)
        if !fontName.isEmpty, let font = NSFont(name: fontName, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    var background: NSColor { theme.background }
    var foreground: NSColor { theme.foreground }

    /// Installed fixed-pitch font families, for the Settings picker.
    static var monospacedFontNames: [String] {
        let manager = NSFontManager.shared
        return (manager.availableFontNames(with: .fixedPitchFontMask) ?? []).sorted()
    }
}
