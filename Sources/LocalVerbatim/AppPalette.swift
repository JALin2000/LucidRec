import SwiftUI
import AppKit

enum AppPalette {
    static let accent = adaptive("Accent", light: 0x0B63F6, dark: 0x4C9AFF)
    static let accentAction = adaptive("AccentAction", light: 0x0B63F6, dark: 0x1677FF)
    static let accentSoft = adaptive("AccentSoft", light: 0xEDF4FF, dark: 0x1A2B44)
    static let accentBorder = adaptive("AccentBorder", light: 0x0B63F6, dark: 0x4C9AFF, lightAlpha: 0.24, darkAlpha: 0.34)

    static let canvas = adaptive("Canvas", light: 0xFFFFFF, dark: 0x141517)
    static let paper = adaptive("Paper", light: 0xFFFFFF, dark: 0x141517)
    static let sidebar = adaptive("Sidebar", light: 0xF4F5F7, dark: 0x1C1E22)
    static let card = adaptive("Card", light: 0xFFFFFF, dark: 0x22252A)
    static let cardSubtle = adaptive("CardSubtle", light: 0xF2F3F5, dark: 0x2A2E35)
    static let hairline = adaptive("Hairline", light: 0x1D2129, dark: 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.10)

    static let participantAccent = adaptive("ParticipantAccent", light: 0x4E5969, dark: 0x9AA3B2)
    static let participantSoft = adaptive("ParticipantSoft", light: 0xF2F3F5, dark: 0x2A2E35)
    static let importedAccent = adaptive("ImportedAccent", light: 0x2F6FEB, dark: 0x69B1FF)
    static let importedSoft = adaptive("ImportedSoft", light: 0xEDF4FF, dark: 0x1B2D47)

    static let recording = adaptive("Recording", light: 0xDC2626, dark: 0xFF6B7A)
    static let recordingAction = adaptive("RecordingAction", light: 0xDC2626, dark: 0xC93242)
    static let recordingSoft = adaptive("RecordingSoft", light: 0xFEF2F2, dark: 0x45232A)
    static let warning = adaptive("Warning", light: 0xB45309, dark: 0xF0B45A)
    static let warningSoft = adaptive("WarningSoft", light: 0xFFFBEB, dark: 0x403421)

    static func transcriptColors(source: String) -> (Color, Color) {
        switch source {
        case "microphone": return (accent, accentSoft)
        case "imported": return (importedAccent, importedSoft)
        default: return (participantAccent, participantSoft)
        }
    }

    private static func adaptive(_ name: String, light: UInt32, dark: UInt32,
                                 lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name("LocalVerbatim" + name)) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: isDark ? darkAlpha : lightAlpha
            )
        })
    }
}
