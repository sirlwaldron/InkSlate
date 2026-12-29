import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Color Extension
extension Color {
    init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 3 || cleaned.count == 6 || cleaned.count == 8 else {
            return nil
        }
        guard cleaned.unicodeScalars.allSatisfy({ scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            (scalar.value >= 0x41 && scalar.value <= 0x46) || // A-F
            (scalar.value >= 0x61 && scalar.value <= 0x66)    // a-f
        }) else {
            return nil
        }

        var int: UInt64 = 0
        let scanner = Scanner(string: cleaned)
        guard scanner.scanHexInt64(&int), scanner.isAtEnd else {
            return nil
        }

        let a, r, g, b: UInt64
        switch cleaned.count {
        case 3:
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            return nil
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }

    func toHex() -> String {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0

        #if canImport(UIKit)
        let uiColor = UIColor(self)
        if !uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            if uiColor.getWhite(&white, alpha: &a) {
                r = white
                g = white
                b = white
            }
        }
        #elseif canImport(AppKit)
        let nsColor = NSColor(self)
        var resolved: NSColor?
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            resolved = nsColor.usingColorSpace(.sRGB)
                ?? nsColor.usingColorSpace(.extendedSRGB)
                ?? nsColor.usingColorSpace(.deviceRGB)
        }
        if let resolved {
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        } else if let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let converted = nsColor.cgColor.converted(to: srgbSpace, intent: .defaultIntent, options: nil),
                  let components = converted.components,
                  components.count >= 3 {
            r = components[0]
            g = components[1]
            b = components[2]
            a = components.count >= 4 ? components[3] : 1
        }
        #endif

        let clampedR = min(max(r, 0), 1)
        let clampedG = min(max(g, 0), 1)
        let clampedB = min(max(b, 0), 1)
        return String(
            format: "#%02lX%02lX%02lX",
            lroundf(Float(clampedR * 255)),
            lroundf(Float(clampedG * 255)),
            lroundf(Float(clampedB * 255))
        )
    }

    static var adaptiveSystemBackground: Color {
        #if canImport(UIKit)
        return Color(.systemBackground)
        #elseif canImport(AppKit)
        return Color(nsColor: .windowBackgroundColor)
        #else
        return Color.white
        #endif
    }

    static var adaptiveSystemGray: Color {
        #if canImport(UIKit)
        return Color(.systemGray5)
        #elseif canImport(AppKit)
        return Color(nsColor: .systemGray)
        #else
        return Color.gray
        #endif
    }
    static var platformSystemBlueCGColor: CGColor {
        #if canImport(UIKit)
        return UIColor.systemBlue.cgColor
        #elseif canImport(AppKit)
        return NSColor.systemBlue.cgColor
        #else
        return CGColor(red: 0, green: 0.478, blue: 1, alpha: 1)
        #endif
    }
    static var adaptiveSeparator: Color {
        #if canImport(UIKit)
        return Color(.separator)
        #elseif canImport(AppKit)
        return Color(nsColor: .separatorColor)
        #else
        return Color.gray.opacity(0.3)
        #endif
    }
}
