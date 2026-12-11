import AppKit
import SwiftUI
import HeadroomCore

/// Colour means status and nothing else: how a reading is doing. Agents,
/// usage meters and chart series are grey, so no colour suggests a link
/// that isn't there.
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

    // MARK: Agents. Like Readout, agents are told apart by name, not hue:
    // the burn chart stacks them in grey shades by their order in the
    // legend, so no agent colour can be mistaken for a status.

    static func series(_ index: Int) -> Color {
        Color.primary.opacity([0.55, 0.3, 0.18][min(index, 2)])
    }

    /// Usage meters (plan limits, per-app memory) before they need attention.
    static var neutralMeter: NSColor { .secondaryLabelColor }
}
