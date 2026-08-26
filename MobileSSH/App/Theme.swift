import SwiftUI
import UIKit

enum AppTheme {
    static let bg     = Color(hex: "070A0D")
    static let bg2    = Color(hex: "0C1018")
    static let bg3    = Color(hex: "121920")
    static let border = Color(hex: "1E2D3A")
    static let green  = Color(hex: "00E87A")
    static let amber  = Color(hex: "F0A500")
    static let blue   = Color(hex: "4D9CFF")
    static let red    = Color(hex: "FF5F56")
    static let text   = Color(hex: "B8C8D8")
    static let muted  = Color(hex: "6E8599")
    static let white  = Color(hex: "E8F0F8")

    static let uiBg     = UIColor(hex: "070A0D")
    static let uiBg2    = UIColor(hex: "0C1018")
    static let uiBg3    = UIColor(hex: "121920")
    static let uiBorder = UIColor(hex: "1E2D3A")
    static let uiGreen  = UIColor(hex: "00E87A")
    static let uiAmber  = UIColor(hex: "F0A500")
    static let uiBlue   = UIColor(hex: "4D9CFF")
    static let uiRed    = UIColor(hex: "FF5F56")
    static let uiText   = UIColor(hex: "B8C8D8")
    static let uiMuted  = UIColor(hex: "6E8599")
    static let uiWhite  = UIColor(hex: "E8F0F8")
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension UIColor {
    convenience init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension SSHHost {
    var displayName: String {
        name.isEmpty ? hostname : name
    }
}
