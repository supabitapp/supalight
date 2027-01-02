import AppKit

struct TerminalMetrics: Equatable {
    static let padding = CGSize(width: 16, height: 12)

    let scale: CGFloat
    let cell: CGSize
    let baseline: CGFloat
    let stroke: CGFloat

    @MainActor init(scale: CGFloat) {
        let font = TerminalFonts.regular
        let snap = { (value: CGFloat) in max(1, (value * scale).rounded()) / scale }
        let natural = font.ascender - font.descender + font.leading
        self.scale = scale
        cell = CGSize(width: snap(font.maximumAdvancement.width), height: snap(natural * 1.12))
        baseline = snap((cell.height - natural) / 2 + font.ascender)
        stroke = snap(1)
    }

    func grid(fitting size: CGSize) -> TerminalGrid? {
        let columns = Int((size.width - Self.padding.width * 2) / cell.width)
        let rows = Int((size.height - Self.padding.height * 2) / cell.height)
        guard columns >= 2, rows >= 1 else { return nil }
        return TerminalGrid(rows: rows, columns: columns, cellWidth: pixels(cell.width), cellHeight: pixels(cell.height))
    }

    func rect(row: Int, columns: Range<Int>) -> CGRect {
        CGRect(
            x: Self.padding.width + CGFloat(columns.lowerBound) * cell.width,
            y: Self.padding.height + CGFloat(row) * cell.height,
            width: CGFloat(columns.count) * cell.width, height: cell.height
        )
    }

    func pixels(_ points: CGFloat) -> Int { Int((points * scale).rounded()) }
}

@MainActor enum TerminalFonts {
    static let size: CGFloat = 12
    static let regular = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)

    private static let faces: [NSFont] = [
        regular,
        NSFont.monospacedSystemFont(ofSize: size, weight: .bold),
        slanted(.italic),
        slanted([.italic, .bold]),
    ]

    static func face(_ style: TerminalStyle) -> NSFont {
        faces[Int(style.intersection(.face).rawValue)]
    }

    private static func slanted(_ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        NSFont(descriptor: regular.fontDescriptor.withSymbolicTraits(traits), size: size) ?? regular
    }
}
