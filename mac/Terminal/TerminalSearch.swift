import GhosttyVt

struct TerminalHighlight: Equatable {
    var row: Int
    var columns: ClosedRange<Int>
    var isCurrent: Bool
}

final class TerminalSearch {
    private let engine: TerminalEngine
    private let search: GhosttySearch?

    init(_ engine: TerminalEngine) {
        self.engine = engine
        var handle: GhosttySearch?
        _ = ghostty_search_new(nil, &handle, engine.terminal)
        search = handle
    }

    deinit { ghostty_search_free(search) }

    func look(for needle: String) {
        Vt.withString(needle) { text in
            var text = text
            _ = ghostty_search_set(search, GHOSTTY_SEARCH_OPT_NEEDLE, &text)
        }
    }

    func update() { _ = ghostty_search_run(search) }

    func selectOlder() { _ = ghostty_search_select_next(search) }

    func selectNewer() { _ = ghostty_search_select_prev(search) }

    var count: Int { read(GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, 0) ?? 0 }

    var selectedIndex: Int? { read(GHOSTTY_SEARCH_DATA_SELECTED_INDEX, 0) }

    func highlights() -> [TerminalHighlight] {
        let top = engine.scroll.offset
        let current = read(GHOSTTY_SEARCH_DATA_SELECTED_MATCH, GhosttySelection()).flatMap(span)
        return visibleMatches().compactMap(span).flatMap { match in
            clip(match, top: top, isCurrent: current.map { $0 == match } ?? false)
        }
    }

    private struct Span: Equatable {
        var firstRow: Int
        var firstColumn: Int
        var lastRow: Int
        var lastColumn: Int
    }

    private func span(_ match: GhosttySelection) -> Span? {
        guard
            let start = engine.position(of: match.start, in: GHOSTTY_POINT_TAG_SCREEN),
            let end = engine.position(of: match.end, in: GHOSTTY_POINT_TAG_SCREEN),
            (start.row, start.column) <= (end.row, end.column)
        else { return nil }
        return Span(firstRow: start.row, firstColumn: start.column, lastRow: end.row, lastColumn: end.column)
    }

    private func clip(_ match: Span, top: Int, isCurrent: Bool) -> [TerminalHighlight] {
        let first = max(match.firstRow, top)
        let last = min(match.lastRow, top + engine.grid.rows - 1)
        guard first <= last else { return [] }
        return (first...last).compactMap { row in
            let start = row == match.firstRow ? match.firstColumn : 0
            let end = row == match.lastRow ? match.lastColumn : engine.grid.columns - 1
            return start <= end ? TerminalHighlight(row: row - top, columns: start...end, isCurrent: isCurrent) : nil
        }
    }

    private func visibleMatches() -> [GhosttySelection] {
        var buffer = GhosttySelectionBuffer()
        guard ghostty_search_get(search, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &buffer) == GHOSTTY_OUT_OF_SPACE, buffer.len > 0 else { return [] }
        var matches = [GhosttySelection](repeating: GhosttySelection(), count: buffer.len)
        let count = matches.withUnsafeMutableBufferPointer { room in
            buffer = GhosttySelectionBuffer(ptr: room.baseAddress, cap: room.count, len: 0)
            let result = ghostty_search_get(search, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &buffer)
            return result == GHOSTTY_SUCCESS ? min(buffer.len, room.count) : 0
        }
        return Array(matches.prefix(count))
    }

    private func read<Value>(_ data: GhosttySearchData, _ initial: Value) -> Value? {
        Vt.read(initial) { ghostty_search_get(search, data, $0) }
    }
}
