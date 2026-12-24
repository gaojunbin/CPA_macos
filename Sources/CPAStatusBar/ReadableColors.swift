import AppKit

/// Colors for small text that keep at least 4.5:1 contrast on the window background in both appearances.
extension NSColor {
    static let readableCaption = adaptive(light: 0x636366, dark: 0xB5BBBE)
    static let readableDestructive = adaptive(light: 0xC4170F, dark: 0xFF8A84)
    static let readableLink = adaptive(light: 0x0060C7, dark: 0x6CB8FF)

    private static func adaptive(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light)
        }
    }

    private static func rgb(_ hex: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
