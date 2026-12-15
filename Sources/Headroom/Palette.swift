import AppKit
import SwiftUI

/// Colour means status and nothing else: how a reading is doing. Agents,
/// usage meters and chart series are grey, so no colour suggests a link
/// that isn't there.
///
/// The optional status colours come from the Okabe–Ito palette.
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

    // Give the first two series the widest separation in both appearances.
    static func series(_ index: Int) -> Color {
        Color.primary.opacity([1.0, 0.40, 0.70][index])
    }

    /// Usage meters (plan limits, per-app memory) before they need attention.
    static var neutralMeter: NSColor { .secondaryLabelColor }

    /// Secondary text that clears 4.5:1 in light mode. The system grey
    /// (#767676 on the #ECECEC header) measures 3.84:1 under the text floor;
    /// the owner decided to raise the unselected Settings tab labels and the
    /// panel's × button to at least 4.5:1 and keep the drawer disc as is.
    /// Dark mode already clears 4.5:1 (5.08:1), so it keeps the system grey.
    static var secondaryText: Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? .secondaryLabelColor
                : NSColor(srgbRed: 100 / 255, green: 100 / 255, blue: 100 / 255, alpha: 1)
        })
    }
}
