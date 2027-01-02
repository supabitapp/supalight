import Foundation
import GhosttyVt

struct TerminalLink: Equatable {
    var url: URL
    var cells: [TerminalHighlight]

    static func openable(_ text: String) -> URL? {
        guard text.utf8.count <= 4096, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        return ["http", "https", "mailto"].contains(scheme) ? url : nil
    }
}

struct TerminalLinkFinder {
    private static let reach = 32
    private static let stops = CharacterSet(charactersIn: "<>\"`{}|\\^").union(.whitespacesAndNewlines).union(.controlCharacters)
    private static let trailing = CharacterSet(charactersIn: ".,;:!?'*_~")

    private struct Cell {
        var row: Int
        var column: Int
        var text: String
    }

    let engine: TerminalEngine

    func link(row: Int, column: Int) -> TerminalLink? {
        let top = engine.scroll.offset
        guard let target = engine.reference(GHOSTTY_POINT_TAG_SCREEN, column: column, row: top + row) else { return nil }
        let address = address(at: target)
        let line = line(around: top + row)
        guard let index = line.firstIndex(where: { $0.row == top + row && $0.column == column }) else { return nil }
        if !address.isEmpty {
            guard let url = TerminalLink.openable(address) else { return nil }
            return TerminalLink(url: url, cells: visible(run(in: line, around: index, address: address), top: top))
        }
        return plain(in: line, at: index, top: top)
    }

    private func plain(in line: [Cell], at index: Int, top: Int) -> TerminalLink? {
        let isStop = { (cell: Cell) in cell.text.unicodeScalars.contains(where: Self.stops.contains) }
        guard !isStop(line[index]) else { return nil }
        let start = (line[..<index].lastIndex(where: isStop) ?? -1) + 1
        let end = line[index...].firstIndex(where: isStop) ?? line.endIndex
        let word = Array(line[start..<end])
        for offset in stride(from: index - start, through: 0, by: -1) {
            let rest = word[offset...]
            let head = rest.prefix(8).map(\.text).joined().lowercased()
            guard head.hasPrefix("http://") || head.hasPrefix("https://") else { continue }
            let cells = trimmed(Array(rest))
            guard offset + cells.count > index - start, let url = TerminalLink.openable(cells.map(\.text).joined()), url.host() != nil else { return nil }
            return TerminalLink(url: url, cells: visible(cells, top: top))
        }
        return nil
    }

    private func trimmed(_ cells: [Cell]) -> [Cell] {
        var cells = cells
        while let last = cells.last?.text {
            let isTrailing = last.unicodeScalars.allSatisfy(Self.trailing.contains)
            guard isTrailing || isUnmatched(last, in: cells) else { break }
            cells.removeLast()
        }
        return cells
    }

    private func isUnmatched(_ close: String, in cells: [Cell]) -> Bool {
        guard let open = [")": "(", "]": "["][close] else { return false }
        return cells.count { $0.text == close } > cells.count { $0.text == open }
    }

    private func run(in line: [Cell], around index: Int, address: String) -> [Cell] {
        let matches = { (cell: Cell) in
            engine.reference(GHOSTTY_POINT_TAG_SCREEN, column: cell.column, row: cell.row).map(self.address) == address
        }
        var start = index
        while start > 0, matches(line[start - 1]) { start -= 1 }
        var end = index
        while end + 1 < line.count, matches(line[end + 1]) { end += 1 }
        return Array(line[start...end])
    }

    private func visible(_ cells: [Cell], top: Int) -> [TerminalHighlight] {
        Dictionary(grouping: cells, by: \.row).compactMap { row, cells in
            let columns = cells.map(\.column)
            guard let first = columns.min(), let last = columns.max(), (top..<top + engine.grid.rows).contains(row) else { return nil }
            return TerminalHighlight(row: row - top, columns: first...last, isCurrent: false)
        }
    }

    private func line(around row: Int) -> [Cell] {
        var first = row
        while first > 0, row - first < Self.reach, wraps(first - 1) { first -= 1 }
        var last = row
        while last - row < Self.reach, wraps(last) { last += 1 }
        return (first...last).flatMap(cells)
    }

    private func wraps(_ row: Int) -> Bool {
        guard var reference = engine.reference(GHOSTTY_POINT_TAG_SCREEN, column: 0, row: row) else { return false }
        var raw = GhosttyRow()
        var wraps = false
        _ = ghostty_grid_ref_row(&reference, &raw)
        _ = ghostty_row_get(raw, GHOSTTY_ROW_DATA_WRAP, &wraps)
        return wraps
    }

    private func cells(_ row: Int) -> [Cell] {
        (0..<engine.grid.columns).compactMap { column in
            guard var reference = engine.reference(GHOSTTY_POINT_TAG_SCREEN, column: column, row: row) else { return nil }
            var raw = GhosttyCell()
            var scalar: UInt32 = 0
            var wide = GHOSTTY_CELL_WIDE_NARROW
            _ = ghostty_grid_ref_cell(&reference, &raw)
            _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &scalar)
            _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
            if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD { return Cell(row: row, column: column, text: "") }
            return Cell(row: row, column: column, text: scalar == 0 ? " " : Unicode.Scalar(scalar).map { String(Character($0)) } ?? " ")
        }
    }

    private func address(at reference: GhosttyGridRef) -> String {
        var reference = reference
        let bytes = Vt.bytes { ghostty_grid_ref_hyperlink_uri(&reference, $0, $1, $2) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
