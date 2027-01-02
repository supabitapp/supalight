import GhosttyVt

struct TerminalCell: Equatable {
    var scalar: UInt32 = 0
    var span = 1
    var ink: RGB
    var paper: RGB?
    var line: RGB
    var style: TerminalStyle = []
}

struct TerminalRow {
    var cells: [TerminalCell] = []
    var clusters: [Int: String] = [:]
    var selection: ClosedRange<Int>?
}

struct TerminalCursor: Equatable {
    enum Shape { case block, bar, underline, hollow }

    var row: Int
    var column: Int
    var span: Int
    var shape: Shape
    var blinks: Bool
    var color: RGB
}

enum TerminalDamage: Equatable {
    case none
    case rows(Set<Int>)
    case all
}

final class TerminalFrame {
    private static let longestCluster = 64

    private let state: GhosttyRenderState?
    private var iterator: GhosttyRenderStateRowIterator?
    private var reader: GhosttyRenderStateRowCells?
    private var colors = GhosttyRenderStateColors()
    private var room = [UInt32](repeating: 0, count: TerminalFrame.longestCluster)

    private(set) var rows: [TerminalRow] = []
    private(set) var cursor: TerminalCursor?
    private(set) var background = RGB(0)

    init() {
        var handle: GhosttyRenderState?
        _ = ghostty_render_state_new(nil, &handle)
        state = handle
        _ = ghostty_render_state_row_iterator_new(nil, &iterator)
        _ = ghostty_render_state_row_cells_new(nil, &reader)
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
    }

    deinit {
        ghostty_render_state_row_cells_free(reader)
        ghostty_render_state_row_iterator_free(iterator)
        ghostty_render_state_free(state)
    }

    func capture(_ terminal: GhosttyTerminal?) {
        _ = ghostty_render_state_update(state, terminal)
    }

    func take(_ theme: TerminalTheme) -> TerminalDamage {
        _ = ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors)
        background = RGB(colors.background)
        let previous = cursor
        cursor = readCursor()
        var changed = previous == cursor ? Set<Int>() : Set([previous?.row, cursor?.row].compactMap(\.self))
        let dirty = read(GHOSTTY_RENDER_STATE_DATA_DIRTY, GHOSTTY_RENDER_STATE_DIRTY_FULL) ?? GHOSTTY_RENDER_STATE_DIRTY_FALSE
        if dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE { changed.formUnion(readRows(theme)) }
        if dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL { return .all }
        return changed.isEmpty ? .none : .rows(changed)
    }

    private func readRows(_ theme: TerminalTheme) -> [Int] {
        let count = Int(read(GHOSTTY_RENDER_STATE_DATA_ROWS, UInt16(0)) ?? 0)
        if rows.count != count { rows = [TerminalRow](repeating: TerminalRow(), count: count) }
        var changed: [Int] = []
        _ = ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterator)
        var index: UInt16 = 0
        while ghostty_render_state_row_iterator_next_dirty(iterator, &index), rows.indices.contains(Int(index)) {
            rows[Int(index)] = readRow(theme)
            changed.append(Int(index))
        }
        _ = ghostty_render_state_clean(state)
        return changed
    }

    private func read<Value>(_ data: GhosttyRenderStateData, _ initial: Value) -> Value? {
        Vt.read(initial) { ghostty_render_state_get(state, data, $0) }
    }

    private func readCursor() -> TerminalCursor? {
        var raw = GhosttyRenderStateCursor()
        raw.size = MemoryLayout<GhosttyRenderStateCursor>.size
        guard let cursor = read(GHOSTTY_RENDER_STATE_DATA_CURSOR, raw), cursor.visible, cursor.viewport_has_value else { return nil }
        let shape: TerminalCursor.Shape = switch cursor.visual_style {
        case GHOSTTY_CURSOR_STYLE_BAR: .bar
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: .underline
        case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW: .hollow
        default: .block
        }
        let column = Int(cursor.viewport_x) - (cursor.wide_tail ? 1 : 0)
        return TerminalCursor(
            row: Int(cursor.viewport_y), column: max(0, column), span: cursor.wide_tail ? 2 : 1, shape: shape,
            blinks: cursor.blinking, color: RGB(colors.cursor_has_value ? colors.cursor : colors.foreground)
        )
    }

    private func readRow(_ theme: TerminalTheme) -> TerminalRow {
        var row = TerminalRow()
        row.cells.reserveCapacity(Int(read(GHOSTTY_RENDER_STATE_DATA_COLS, UInt16(0)) ?? 0))
        var range = GhosttyRenderStateRowSelection()
        range.size = MemoryLayout<GhosttyRenderStateRowSelection>.size
        if ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &range) == GHOSTTY_SUCCESS, range.start_x <= range.end_x {
            row.selection = Int(range.start_x)...Int(range.end_x)
        }
        guard ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &reader) == GHOSTTY_SUCCESS else { return row }
        while ghostty_render_state_row_cells_next(reader) {
            row.cells.append(readCell(theme, column: row.cells.count, clusters: &row.clusters))
        }
        return row
    }

    private func readCell(_ theme: TerminalTheme, column: Int, clusters: inout [Int: String]) -> TerminalCell {
        var raw = GhosttyCell()
        _ = ghostty_render_state_row_cells_get(reader, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)
        var wide = GHOSTTY_CELL_WIDE_NARROW
        _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
        var cell = readColors(theme)
        switch wide {
        case GHOSTTY_CELL_WIDE_WIDE: cell.span = 2
        case GHOSTTY_CELL_WIDE_SPACER_TAIL: cell.span = 0
        default: break
        }
        guard !cell.style.contains(.invisible), cell.span > 0 else { return cell }
        _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &cell.scalar)
        var tag = GHOSTTY_CELL_CONTENT_CODEPOINT
        _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CONTENT_TAG, &tag)
        if tag == GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME { clusters[column] = readCluster() }
        return cell
    }

    private func readColors(_ theme: TerminalTheme) -> TerminalCell {
        let foreground = RGB(colors.foreground)
        var cell = TerminalCell(ink: foreground, line: foreground)
        var color = GhosttyColorRgb()
        if ghostty_render_state_row_cells_get(reader, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &color) == GHOSTTY_SUCCESS {
            cell.paper = RGB(color)
        }
        var styled = false
        _ = ghostty_render_state_row_cells_get(reader, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &styled)
        guard styled else { return cell }
        var style = GhosttyStyle()
        _ = ghostty_render_state_row_cells_get(reader, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
        cell.style = TerminalStyle(rawValue: style.flags)
        let isBare = cell.paper == nil
        cell.ink = resolve(style.fg_color, theme, isBare: isBare) ?? foreground
        if cell.style.contains(.inverse) {
            let paper = cell.ink
            cell.ink = cell.paper ?? RGB(colors.background)
            cell.paper = paper
        }
        if cell.style.contains(.faint) { cell.ink = cell.ink.mixed(with: cell.paper ?? RGB(colors.background), by: 0.5) }
        cell.line = resolve(style.underline_color, theme, isBare: isBare) ?? cell.ink
        return cell
    }

    private func resolve(_ color: GhosttyStyleColor, _ theme: TerminalTheme, isBare: Bool) -> RGB? {
        switch UInt32(color.tag) {
        case UInt32(GHOSTTY_STYLE_COLOR_PALETTE.rawValue):
            let index = Int(color.value.palette)
            let entry = withUnsafeBytes(of: colors.palette) { $0.bindMemory(to: GhosttyColorRgb.self)[index] }
            return isBare ? theme.text(RGB(entry), index: index) : RGB(entry)
        case UInt32(GHOSTTY_STYLE_COLOR_RGB.rawValue):
            return RGB(color.value.rgb)
        default:
            return nil
        }
    }

    private func readCluster() -> String {
        let count = room.withUnsafeMutableBufferPointer { room in
            var buffer = GhosttyCodepointBuffer(ptr: room.baseAddress, cap: room.count, len: 0)
            let result = ghostty_render_state_row_cells_get(reader, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &buffer)
            return result == GHOSTTY_SUCCESS || result == GHOSTTY_OUT_OF_SPACE ? min(buffer.len, room.count) : 0
        }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: room.prefix(count).compactMap(Unicode.Scalar.init))
        return String(text)
    }
}
