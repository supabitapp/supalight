import AppKit
import GhosttyVt

struct TerminalTheme {
    let scheme: GhosttyColorScheme
    let foreground: RGB
    let background: RGB
    let selection: RGB
    let idleSelection: RGB
    let match: RGB
    let currentMatch: RGB
    let palette: [GhosttyColorRgb]
    private let text: [RGB]

    private static let fills = [
        0x1D1D1F, 0xD9443A, 0x4CB85C, 0xD9A92E, 0x2F74E0, 0xA64BC4, 0x35A9B8, 0xC7C7CC,
        0x8E8E93, 0xFF6B61, 0x6FDC80, 0xF2CF5B, 0x6CA8FF, 0xD58CF2, 0x5CCBD8, 0xFFFFFF,
    ].map(RGB.init)
    private static let darkText = [
        0x7C7C80, 0xFF6B61, 0x5BD06A, 0xE5C04B, 0x6CA8FF, 0xD58CF2, 0x5CCBD8, 0xD1D1D6,
        0x8E8E93, 0xFF9087, 0x83E08E, 0xF4D77A, 0x93C0FF, 0xE4AFF8, 0x8ADFE8, 0xFFFFFF,
    ].map(RGB.init)
    private static let lightText = [
        0x1D1D1F, 0xC4291C, 0x1F7A33, 0x8A6100, 0x0A5BD0, 0x9A35B8, 0x0B7285, 0x6E6E73,
        0x6E6E73, 0xD23325, 0x26803B, 0x946900, 0x2A6DD8, 0xA743C4, 0x187A8D, 0x48484A,
    ].map(RGB.init)

    @MainActor init(_ appearance: NSAppearance) {
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var background = RGB(0), foreground = RGB(0), selection = RGB(0), idle = RGB(0), match = RGB(0)
        appearance.performAsCurrentDrawingAppearance {
            background = RGB(.textBackgroundColor, over: isDark ? RGB(0) : RGB(0xFFFFFF))
            foreground = RGB(.labelColor, over: background)
            selection = RGB(.selectedTextBackgroundColor, over: background)
            idle = RGB(.unemphasizedSelectedTextBackgroundColor, over: background)
            match = RGB(.findHighlightColor, over: background)
        }
        scheme = isDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
        self.background = background
        self.foreground = foreground
        self.selection = selection
        idleSelection = idle
        currentMatch = match
        self.match = match.mixed(with: background, by: 0.6)
        text = isDark ? Self.darkText : Self.lightText
        palette = Self.extended(Self.fills)
    }

    func text(_ color: RGB, index: Int) -> RGB {
        Self.fills.indices.contains(index) && Self.fills[index] == color ? text[index] : color
    }

    private static func extended(_ base: [RGB]) -> [GhosttyColorRgb] {
        var colors = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
        ghostty_color_palette_default(&colors)
        colors.replaceSubrange(base.indices, with: base.map(\.vt))
        return colors
    }
}

extension RGB {
    init(_ color: NSColor, over background: RGB) {
        guard let color = color.usingColorSpace(.sRGB) else {
            self = background
            return
        }
        func channel(_ value: CGFloat) -> UInt8 { UInt8(clamping: Int((value * 255).rounded())) }
        let solid = RGB(channel(color.redComponent), channel(color.greenComponent), channel(color.blueComponent))
        self = background.mixed(with: solid, by: Double(color.alphaComponent))
    }

    var cgColor: CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
