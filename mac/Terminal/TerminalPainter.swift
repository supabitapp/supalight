import AppKit

struct TerminalDecoration: Equatable {
    var highlights: [TerminalHighlight] = []
    var link: [TerminalHighlight] = []
}

@MainActor struct TerminalPainter {
    let context: CGContext
    let metrics: TerminalMetrics
    let theme: TerminalTheme
    let glyphs: TerminalGlyphs
    let background: RGB
    let isFocused: Bool

    private struct Look: Equatable {
        var ink: RGB
        var paper: RGB?
    }

    func draw(_ row: TerminalRow, at index: Int, _ decoration: TerminalDecoration) {
        let looks = looks(row, highlights: decoration.highlights.filter { $0.row == index })
        context.saveGState()
        context.clip(to: metrics.rect(row: index, columns: row.cells.indices))
        for run in runs(looks, by: \.paper) {
            guard let paper = looks[run.lowerBound].paper, paper != background else { continue }
            context.setFillColor(paper.cgColor)
            context.fill(metrics.rect(row: index, columns: run))
        }
        drawLines(row, at: index, looks)
        for run in runs(looks, by: \.ink) { drawText(row, at: index, run, looks[run.lowerBound].ink) }
        for link in decoration.link where link.row == index && link.columns.upperBound < row.cells.count {
            underline(.single, metrics.rect(row: index, columns: Range(link.columns)), looks[link.columns.lowerBound].ink.cgColor)
        }
        context.restoreGState()
    }

    func draw(_ cursor: TerminalCursor, over row: TerminalRow) {
        guard row.cells.indices.contains(cursor.column) else { return }
        let span = max(cursor.span, row.cells[cursor.column].span)
        let columns = cursor.column..<min(row.cells.count, cursor.column + span)
        let rect = metrics.rect(row: cursor.row, columns: columns)
        context.setFillColor(cursor.color.cgColor)
        switch isFocused ? cursor.shape : .hollow {
        case .hollow:
            let frame = rect.insetBy(dx: metrics.stroke / 2, dy: metrics.stroke / 2)
            context.setStrokeColor(cursor.color.cgColor)
            context.stroke(frame, width: metrics.stroke)
        case .bar:
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: metrics.stroke * 2, height: rect.height))
        case .underline:
            context.fill(CGRect(x: rect.minX, y: rect.maxY - metrics.stroke * 2, width: rect.width, height: metrics.stroke * 2))
        case .block:
            context.saveGState()
            context.clip(to: rect)
            context.fill(rect)
            drawText(row, at: cursor.row, columns, background)
            context.restoreGState()
        }
    }

    func draw(_ marked: TerminalMarkedText, in rect: CGRect) {
        let line = marked.line
        context.setFillColor(background.cgColor)
        context.fill(rect)
        context.setFillColor(theme.foreground.cgColor)
        withText(at: CGPoint(x: rect.minX, y: rect.minY + metrics.baseline)) {
            context.textPosition = .zero
            CTLineDraw(line, context)
        }
        let caret = { CTLineGetOffsetForStringIndex(line, $0, nil) }
        let floor = rect.maxY - metrics.stroke
        context.fill(CGRect(x: rect.minX, y: floor, width: rect.width, height: metrics.stroke))
        let start = caret(marked.selection.location)
        let end = caret(NSMaxRange(marked.selection))
        if end > start {
            context.fill(CGRect(x: rect.minX + start, y: floor - metrics.stroke, width: end - start, height: metrics.stroke * 2))
        } else {
            context.fill(CGRect(x: min(rect.minX + start, rect.maxX - metrics.stroke), y: rect.minY, width: metrics.stroke, height: rect.height))
        }
    }

    private func looks(_ row: TerminalRow, highlights: [TerminalHighlight]) -> [Look] {
        var looks = row.cells.map { Look(ink: $0.ink, paper: $0.paper) }
        if let selection = row.selection?.clamped(to: 0...max(0, looks.count - 1)), !looks.isEmpty {
            for column in selection {
                if looks[column].paper != nil { looks[column].ink = theme.foreground }
                looks[column].paper = isFocused ? theme.selection : theme.idleSelection
            }
        }
        for highlight in highlights {
            for column in highlight.columns where looks.indices.contains(column) {
                looks[column] = Look(ink: highlight.isCurrent ? RGB(0) : theme.foreground, paper: highlight.isCurrent ? theme.currentMatch : theme.match)
            }
        }
        return looks
    }

    private func runs<Value: Equatable>(_ looks: [Look], by value: (Look) -> Value) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0
        for index in looks.indices.dropFirst() where value(looks[index]) != value(looks[start]) {
            runs.append(start..<index)
            start = index
        }
        if start < looks.count { runs.append(start..<looks.count) }
        return runs
    }

    private func drawText(_ row: TerminalRow, at index: Int, _ columns: Range<Int>, _ ink: RGB) {
        let color = ink.cgColor
        let origin = metrics.rect(row: index, columns: columns)
        var batches: [TerminalStyle: (glyphs: [CGGlyph], positions: [CGPoint])] = [:]
        context.setFillColor(color)
        for column in columns {
            let cell = row.cells[column]
            guard cell.scalar > 0x20, let scalar = Unicode.Scalar(cell.scalar) else { continue }
            if let cluster = row.clusters[column] {
                drawCluster(cluster, cell, metrics.rect(row: index, columns: column..<column + cell.span))
            } else if TerminalSprite.covers(cell.scalar) {
                TerminalSprite(context: context, rect: metrics.rect(row: index, columns: column..<column + 1), metrics: metrics).draw(cell.scalar, color)
            } else if cell.span == 1, let glyph = glyphs.glyph(scalar, cell.style) {
                let position = CGPoint(x: CGFloat(column - columns.lowerBound) * metrics.cell.width, y: 0)
                batches[cell.style.intersection(.face), default: ([], [])].glyphs.append(glyph)
                batches[cell.style.intersection(.face), default: ([], [])].positions.append(position)
            } else {
                drawCluster(String(Character(scalar)), cell, metrics.rect(row: index, columns: column..<column + cell.span))
            }
        }
        guard !batches.isEmpty else { return }
        withText(at: CGPoint(x: origin.minX, y: origin.minY + metrics.baseline)) {
            for (face, batch) in batches {
                CTFontDrawGlyphs(TerminalFonts.face(face), batch.glyphs, batch.positions, batch.glyphs.count, context)
            }
        }
    }

    private func drawCluster(_ text: String, _ cell: TerminalCell, _ rect: CGRect) {
        let entry = glyphs.line(text, cell.style)
        guard entry.width > 0 else { return }
        let fit = entry.width > rect.width + 1 ? rect.width / entry.width : 1
        let slack = max(0, rect.width - entry.width * fit) / 2
        let inset = (slack * metrics.scale).rounded(.down) / metrics.scale
        withText(at: CGPoint(x: rect.minX + inset, y: rect.minY + metrics.baseline)) {
            context.scaleBy(x: fit, y: fit)
            context.textPosition = .zero
            CTLineDraw(entry.line, context)
        }
    }

    private func withText(at origin: CGPoint, _ body: () -> Void) {
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        body()
        context.restoreGState()
    }

    private func drawLines(_ row: TerminalRow, at index: Int, _ looks: [Look]) {
        var column = 0
        while column < row.cells.count {
            let cell = row.cells[column]
            let start = column
            repeat { column += 1 } while column < row.cells.count && row.cells[column].style == cell.style && row.cells[column].line == cell.line && looks[column].ink == looks[start].ink
            guard !cell.style.contains(.invisible) else { continue }
            let rect = metrics.rect(row: index, columns: start..<column)
            let ink = looks[start].ink.cgColor
            underline(cell.style.underline, rect, cell.line.cgColor)
            context.setFillColor(ink)
            if cell.style.contains(.strikethrough) {
                let middle = metrics.baseline - TerminalFonts.regular.xHeight / 2
                context.fill(CGRect(x: rect.minX, y: rect.minY + snap(middle), width: rect.width, height: metrics.stroke))
            }
            if cell.style.contains(.overline) {
                context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: metrics.stroke))
            }
        }
    }

    private func underline(_ kind: TerminalStyle.Underline, _ rect: CGRect, _ color: CGColor) {
        let stroke = metrics.stroke
        let top = min(rect.minY + metrics.baseline + snap(2), rect.maxY - stroke)
        context.setFillColor(color)
        switch kind {
        case .none: break
        case .single: context.fill(CGRect(x: rect.minX, y: top, width: rect.width, height: stroke))
        case .double:
            context.fill(CGRect(x: rect.minX, y: rect.maxY - stroke, width: rect.width, height: stroke))
            context.fill(CGRect(x: rect.minX, y: rect.maxY - stroke * 3, width: rect.width, height: stroke))
        case .dotted: repeated(length: stroke, period: stroke * 2, rect, top: top)
        case .dashed: repeated(length: snap(metrics.cell.width / 2), period: metrics.cell.width, rect, top: top)
        case .curly: wave(rect, color)
        }
    }

    private func repeated(length: CGFloat, period: CGFloat, _ rect: CGRect, top: CGFloat) {
        for x in stride(from: rect.minX, to: rect.maxX, by: period) {
            context.fill(CGRect(x: x, y: top, width: min(length, rect.maxX - x), height: metrics.stroke))
        }
    }

    private func wave(_ rect: CGRect, _ color: CGColor) {
        let depth = metrics.stroke * 1.5
        let middle = rect.maxY - depth - metrics.stroke / 2
        let half = metrics.cell.width / 2
        context.setStrokeColor(color)
        context.setLineWidth(metrics.stroke)
        context.move(to: CGPoint(x: rect.minX, y: middle))
        for (index, x) in stride(from: rect.minX, to: rect.maxX - 0.01, by: half).enumerated() {
            let y = middle + (index.isMultiple(of: 2) ? -depth : depth) * 1.3
            context.addQuadCurve(to: CGPoint(x: x + half, y: middle), control: CGPoint(x: x + half / 2, y: y))
        }
        context.strokePath()
    }

    private func snap(_ value: CGFloat) -> CGFloat { (value * metrics.scale).rounded() / metrics.scale }
}

struct TerminalMarkedText {
    let text: String
    let selection: NSRange
    let line: CTLine

    @MainActor init?(_ text: String, selection: NSRange) {
        guard !text.isEmpty else { return nil }
        let length = (text as NSString).length
        self.text = text
        let start = selection.location == NSNotFound ? length : min(max(0, selection.location), length)
        self.selection = NSRange(location: start, length: min(max(0, selection.length), length - start))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: TerminalFonts.regular,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    var width: CGFloat { CTLineGetTypographicBounds(line, nil, nil, nil) }
}
