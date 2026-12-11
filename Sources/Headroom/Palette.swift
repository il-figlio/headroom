import AppKit
import HeadroomCore

/// Every colour in the panel plays one role. Status colours say how a reading
/// is doing; provider colours say which agent tool a session or chart bar
/// belongs to; usage meters are neutral until they need attention. No colour
/// serves two roles, so nothing suggests a link that isn't there.
///
/// The colour-blind set is Okabe–Ito, the same values MC Desktop's
/// colour-blind swarm tiles use, so the apps match. Colour only: no glyphs.
enum Palette {
    /// Settings → General → "Colour-blind colours"; off by default. Set by
    /// AppPreferences, which owns the stored setting.
    static var colorBlind = false

    private static func hex(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    // MARK: Status: fine, needs attention, critical.

    static var good: NSColor { colorBlind ? hex(0x009E73) : .systemGreen }
    static var attention: NSColor { colorBlind ? hex(0xE69F00) : .systemOrange }
    static var critical: NSColor { colorBlind ? hex(0xD55E00) : .systemRed }

    // MARK: Providers. None of these is green, orange or red, so a provider
    // never reads as a status.

    static func provider(_ kind: AgentKind) -> NSColor {
        if colorBlind {
            switch kind {
            case .claude: return hex(0xCC79A7)
            case .codex: return hex(0x0072B2)
            case .openclaw: return hex(0x56B4E9)
            case .gemini: return hex(0xF0E442)
            default: return hex(0x999999)
            }
        }
        switch kind {
        case .claude: return .systemPurple
        case .codex: return .systemBlue
        case .openclaw: return .systemCyan
        case .gemini: return .systemPink
        case .devin: return .systemBrown
        default: return .systemGray
        }
    }

    /// Usage meters (plan limits, per-app memory) before they need attention.
    static var neutralMeter: NSColor { .secondaryLabelColor }
}
