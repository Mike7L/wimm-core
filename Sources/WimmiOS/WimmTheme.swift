#if os(iOS)
import SwiftUI
import UIKit

/// Colour tokens of the iPhone interface. Each one is a light/dark pair; the dark
/// halves are provisional until the dark theme is designed (decision 2).
/// Cinnabar is only the microphone and a running recording; cobalt is only the
/// secretary and the document; green/orange only the document's "new / changed" strip.
enum WimmTheme {
    static let paper = pair(light: 0xF2F4F3, dark: 0x0E1012)
    static let graphite = pair(light: 0x111315, dark: 0xF2F4F3)
    static let card = pair(light: 0xFFFFFF, dark: 0x16191C)
    static let hairline = pair(light: 0xDDE1E0, dark: 0x2C3035)
    static let secondaryText = pair(light: 0x5B6168, dark: 0x9AA0A6)
    static let selectedTab = pair(light: 0xE4E8E7, dark: 0x2C3035)

    static let cinnabar = pair(light: 0xE8401C, dark: 0xE8401C)
    static let cobalt = pair(light: 0x2747D6, dark: 0x5B7BFF)
    static let changeNew = pair(light: 0x1E9E63, dark: 0x3FBF85)
    static let changeEdited = pair(light: 0xD9822B, dark: 0xE89A4C)

    /// The recording screen is dark in both themes.
    enum Capture {
        static let background = rgb(0x0E1012)
        static let surface = rgb(0x1D2024)
        static let border = rgb(0x2C3035)
        static let text = rgb(0xF2F4F3)
        static let pastText = rgb(0xB8BDC2)
        static let time = rgb(0x6B7178)
        static let currentTime = rgb(0xFF8A70)
        static let control = rgb(0xE6E8EA)
    }

    static func rgb(_ hex: UInt32) -> Color { Color(uiColor(hex)) }

    private static func pair(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? uiColor(dark) : uiColor(light) })
    }

    private static func uiColor(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
#endif
