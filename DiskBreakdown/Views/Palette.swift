import AppKit
import SwiftUI

/// Chart colours: the validated categorical palette (light and dark steps of the same hues),
/// assigned in fixed order and never cycled. Text stays in primary/secondary ink.
enum Palette {
    /// Fixed slot order; a slot belongs to an entity, never to a rank.
    static let categorical: [Color] = [
        dynamic(light: 0x2A78D6, dark: 0x3987E5), // 1 blue
        dynamic(light: 0xEB6834, dark: 0xD95926), // 2 orange
        dynamic(light: 0x1BAF7A, dark: 0x199E70), // 3 aqua
        dynamic(light: 0xEDA100, dark: 0xC98500), // 4 yellow
        dynamic(light: 0xE87BA4, dark: 0xD55181), // 5 magenta
        dynamic(light: 0x008300, dark: 0x008300), // 6 green
        dynamic(light: 0x4A3AA7, dark: 0x9085E9), // 7 violet
        dynamic(light: 0xE34948, dark: 0xE66767), // 8 red
    ]
    /// Single-hue magnitude (sequential blue, mid step).
    static let sequential = dynamic(light: 0x2A78D6, dark: 0x3987E5)
    /// "Everything else" and de-emphasis.
    static let neutral = dynamic(light: 0xB9B7B0, dark: 0x5C5B56)
    /// Free-space track.
    static let track = dynamic(light: 0xE9E8E4, dark: 0x2E2E2B)

    // Safety colours. "text" passes 4.5:1 on the window, on cards and on every tint below, in light and dark;
    // "bar" is for shapes only; "tint" is a soft surface.
    static let safeText = dynamic(light: 0x14713F, dark: 0x6FE0A4)
    static let safeBar = dynamic(light: 0x2FBF73, dark: 0x3FCB82)
    static let safeTint = dynamic(light: 0xE2F4E9, dark: 0x1C382A)
    static let reviewText = dynamic(light: 0x8A4F00, dark: 0xF5B860)
    static let reviewBar = dynamic(light: 0xF0A133, dark: 0xE79A2E)
    static let reviewTint = dynamic(light: 0xFCEEDA, dark: 0x3A2C15)
    static let elsewhereText = dynamic(light: 0x1B5CB5, dark: 0x8BBBFF)
    static let elsewhereBar = dynamic(light: 0x4B8CEF, dark: 0x4F8EF0)
    static let elsewhereTint = dynamic(light: 0xE3EDFB, dark: 0x1B2D47)
    static let dangerText = dynamic(light: 0xB42318, dark: 0xFF8E85)
    static let dangerBar = dynamic(light: 0xE5484D, dark: 0xF0565B)
    static let dangerTint = dynamic(light: 0xFDE8E6, dark: 0x46201D)
    /// "macOS, apps and other files" (space DiskBreakdown leaves alone).
    static let otherBar = dynamic(light: 0xC8CECB, dark: 0x4B514E)
    static let otherTint = dynamic(light: 0xECEFED, dark: 0x2E3230)
    /// Accent for filled buttons and toggles: white text on it passes 4.5:1 in both modes.
    static let accentFill = dynamic(light: 0x0E7552, dark: 0x16825C)
    /// Accent as text or an icon on the window background.
    static let accentText = dynamic(light: 0x0E7552, dark: 0x6FE6B2)

    static func text(_ safety: Safety) -> Color {
        switch safety {
        case .safe: safeText
        case .review: reviewText
        case .manual: elsewhereText
        }
    }

    static func bar(_ safety: Safety) -> Color {
        switch safety {
        case .safe: safeBar
        case .review: reviewBar
        case .manual: elsewhereBar
        }
    }

    static func tint(_ safety: Safety) -> Color {
        switch safety {
        case .safe: safeTint
        case .review: reviewTint
        case .manual: elsewhereTint
        }
    }

    static func group(_ group: TargetGroup) -> Color {
        switch group {
        case .developer: categorical[0]
        case .packages: categorical[1]
        case .system: categorical[2]
        case .personal: categorical[3]
        case .tools: categorical[4]
        case .apps: categorical[5]
        }
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
