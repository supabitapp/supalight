import AppKit

@MainActor final class TerminalGlyphs {
    struct Line {
        let line: CTLine
        let width: CGFloat
    }

    private struct Key: Hashable {
        var text: String
        var face: TerminalStyle
    }

    private static let limit = 4096
    private var glyphs: [UInt64: CGGlyph] = [:]
    private var lines: [Key: Line] = [:]

    func glyph(_ scalar: Unicode.Scalar, _ style: TerminalStyle) -> CGGlyph? {
        let face = style.intersection(.face)
        let key = UInt64(scalar.value) << 16 | UInt64(face.rawValue)
        if let known = glyphs[key] { return known == 0 ? nil : known }
        if glyphs.count >= Self.limit { glyphs.removeAll(keepingCapacity: true) }
        let units = Array(String(Character(scalar)).utf16)
        var found = [CGGlyph](repeating: 0, count: units.count)
        let exists = CTFontGetGlyphsForCharacters(TerminalFonts.face(face), units, &found, units.count)
        let glyph = exists ? found[0] : 0
        glyphs[key] = glyph
        return glyph == 0 ? nil : glyph
    }

    func line(_ text: String, _ style: TerminalStyle) -> Line {
        let key = Key(text: text, face: style.intersection(.face))
        if let known = lines[key] { return known }
        if lines.count >= Self.limit { lines.removeAll(keepingCapacity: true) }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: TerminalFonts.face(key.face),
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let entry = Line(line: line, width: CTLineGetTypographicBounds(line, nil, nil, nil))
        lines[key] = entry
        return entry
    }
}
