import AppKit
import GhosttyVt

struct TerminalPointerState {
    var reported: Set<Int> = []
    var isSelecting = false
    var link: URL?
    var location: CGPoint?
    var wantsLink = false
    var shape = NSCursor.iBeam
    var wheel = CGSize.zero
    var autoscroll: Timer?
}

extension TerminalView {
    private static let linesPerNotch: CGFloat = 3
    private static let autoscrollInterval: TimeInterval = 0.04

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: pointer.shape) }

    override func mouseMoved(with event: NSEvent) {
        pointer.location = convert(event.locationInWindow, from: nil)
        pointer.wantsLink = event.modifierFlags.contains(.command)
        updatePointer()
        if isReported(event) { report(event, GHOSTTY_MOUSE_ACTION_MOTION, button: nil) }
    }

    override func mouseExited(with event: NSEvent) {
        pointer.location = nil
        updatePointer()
    }

    override func mouseDown(with event: NSEvent) {
        takeFocus()
        pointer.location = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.command), let link = link(at: event) {
            pointer.link = link.url
            return
        }
        if beginReport(event) { return }
        pointer.isSelecting = true
        session.select {
            if event.modifierFlags.contains(.shift), session.selector.canExtend {
                session.selector.drag(place(event), geometry: geometry, isBlock: false)
            } else {
                session.selector.press(place(event), time: event.nanoseconds, interval: UInt64(NSEvent.doubleClickInterval * 1e9))
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        pointer.location = convert(event.locationInWindow, from: nil)
        if continueReport(event) { return }
        guard pointer.isSelecting else { return }
        session.select { session.selector.drag(place(event), geometry: geometry, isBlock: event.modifierFlags.contains(.option)) }
        if session.selector.autoscroll == nil {
            stopAutoscroll()
        } else if pointer.autoscroll == nil {
            startAutoscroll()
        }
    }

    override func mouseUp(with event: NSEvent) {
        stopAutoscroll()
        if let url = pointer.link {
            pointer.link = nil
            if link(at: event)?.url == url { session.openLink(url) }
            return
        }
        if endReport(event) { return }
        guard pointer.isSelecting else { return }
        pointer.isSelecting = false
        session.selector.release(place(event))
    }

    override func rightMouseDown(with event: NSEvent) { if !beginReport(event) { super.rightMouseDown(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { if !continueReport(event) { super.rightMouseDragged(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !endReport(event) { super.rightMouseUp(with: event) } }
    override func otherMouseDown(with event: NSEvent) { if !beginReport(event) { super.otherMouseDown(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { if !continueReport(event) { super.otherMouseDragged(with: event) } }
    override func otherMouseUp(with event: NSEvent) { if !endReport(event) { super.otherMouseUp(with: event) } }

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began { pointer.wheel = .zero }
        let steps = advanceWheel(event)
        if isReported(event) {
            wheel(event, steps.rows, GHOSTTY_MOUSE_BUTTON_FOUR, GHOSTTY_MOUSE_BUTTON_FIVE)
            wheel(event, steps.columns, GHOSTTY_MOUSE_BUTTON_SIX, GHOSTTY_MOUSE_BUTTON_SEVEN)
        } else if engine.isAlternate {
            guard engine.isOn(.alternateScroll) else { return }
            let key = steps.rows > 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN
            for _ in 0..<abs(steps.rows) { session.press(TerminalKeystroke(key: key)) }
        } else if steps.rows != 0 {
            session.select { engine.scroll(by: -steps.rows) }
            enclosingScrollView?.flashScrollers()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if isReported(event) { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear", action: #selector(clearTerminal(_:)), keyEquivalent: "")
        menu.items.forEach { $0.target = self }
        return menu
    }

    func updatePointer() {
        let cell = pointer.wantsLink ? pointer.location.map(cell) : nil
        hoveredLink = cell.flatMap { TerminalLinkFinder(engine: engine).link(row: $0.row, column: $0.column) }
        let shape = hoveredLink == nil ? programShape : .pointingHand
        guard shape != pointer.shape else { return }
        pointer.shape = shape
        window?.invalidateCursorRects(for: self)
    }

    func stopAutoscroll() {
        pointer.autoscroll?.invalidate()
        pointer.autoscroll = nil
    }

    private func startAutoscroll() {
        let timer = Timer(timeInterval: Self.autoscrollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoscroll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointer.autoscroll = timer
    }

    private func autoscroll() {
        guard let location = pointer.location, session.selector.autoscroll != nil else { return stopAutoscroll() }
        session.select {
            session.selector.scroll(place(location), geometry: geometry, isBlock: NSEvent.modifierFlags.contains(.option))
        }
    }

    private func link(at event: NSEvent) -> TerminalLink? {
        let cell = cell(at: convert(event.locationInWindow, from: nil))
        return TerminalLinkFinder(engine: engine).link(row: cell.row, column: cell.column)
    }

    private func cell(at point: CGPoint) -> (row: Int, column: Int) {
        let column = ((point.x - TerminalMetrics.padding.width) / metrics.cell.width).rounded(.down)
        let row = ((point.y - TerminalMetrics.padding.height) / metrics.cell.height).rounded(.down)
        return (min(max(0, Int(row)), engine.grid.rows - 1), min(max(0, Int(column)), engine.grid.columns - 1))
    }

    private func place(_ event: NSEvent) -> TerminalPointer { place(convert(event.locationInWindow, from: nil)) }

    private func place(_ point: CGPoint) -> TerminalPointer {
        let cell = cell(at: point)
        return TerminalPointer(row: cell.row, column: cell.column, position: pixels(point))
    }

    private func pixels(_ point: CGPoint) -> GhosttySurfacePosition {
        GhosttySurfacePosition(x: point.x * metrics.scale, y: point.y * metrics.scale)
    }

    private var geometry: GhosttySelectionGestureGeometry {
        GhosttySelectionGestureGeometry(
            columns: UInt32(clamping: engine.grid.columns), cell_width: UInt32(clamping: engine.grid.cellWidth),
            padding_left: UInt32(clamping: metrics.pixels(TerminalMetrics.padding.width)), screen_height: UInt32(clamping: max(1, metrics.pixels(bounds.height)))
        )
    }

    private var surface: GhosttyMouseEncoderSize {
        let sides = UInt32(clamping: metrics.pixels(TerminalMetrics.padding.width))
        let ends = UInt32(clamping: metrics.pixels(TerminalMetrics.padding.height))
        return GhosttyMouseEncoderSize(
            size: MemoryLayout<GhosttyMouseEncoderSize>.size,
            screen_width: UInt32(clamping: metrics.pixels(bounds.width)), screen_height: UInt32(clamping: metrics.pixels(bounds.height)),
            cell_width: UInt32(clamping: engine.grid.cellWidth), cell_height: UInt32(clamping: engine.grid.cellHeight),
            padding_top: ends, padding_bottom: ends, padding_right: sides, padding_left: sides
        )
    }

    private func isReported(_ event: NSEvent) -> Bool {
        guard !session.ended, engine.tracksMouse else { return false }
        return !event.modifierFlags.contains(.shift) || engine.capturesShift
    }

    private func beginReport(_ event: NSEvent) -> Bool {
        guard isReported(event) else { return false }
        pointer.reported.insert(event.buttonNumber)
        report(event, GHOSTTY_MOUSE_ACTION_PRESS, button: event.terminalButton)
        return true
    }

    private func continueReport(_ event: NSEvent) -> Bool {
        guard pointer.reported.contains(event.buttonNumber) else { return false }
        report(event, GHOSTTY_MOUSE_ACTION_MOTION, button: event.terminalButton)
        return true
    }

    private func endReport(_ event: NSEvent) -> Bool {
        guard pointer.reported.remove(event.buttonNumber) != nil else { return false }
        report(event, GHOSTTY_MOUSE_ACTION_RELEASE, button: event.terminalButton)
        return true
    }

    private func report(_ event: NSEvent, _ action: GhosttyMouseAction, button: GhosttyMouseButton?) {
        let position = pixels(convert(event.locationInWindow, from: nil))
        let input = TerminalMouseInput(
            action: action, button: button, mods: event.modifierFlags.terminalMods, position: position, isPressed: !pointer.reported.isEmpty
        )
        session.point(input, surface: surface)
    }

    private func wheel(_ event: NSEvent, _ steps: Int, _ back: GhosttyMouseButton, _ forward: GhosttyMouseButton) {
        for _ in 0..<abs(steps) { report(event, GHOSTTY_MOUSE_ACTION_PRESS, button: steps > 0 ? back : forward) }
    }

    private func advanceWheel(_ event: NSEvent) -> (rows: Int, columns: Int) {
        func distance(_ delta: CGFloat, _ extent: CGFloat) -> CGFloat {
            if event.hasPreciseScrollingDeltas || delta == 0 { return delta }
            return max(1, abs(delta)) * (delta < 0 ? -1 : 1) * extent * Self.linesPerNotch
        }
        func take(_ travelled: inout CGFloat, _ delta: CGFloat, _ extent: CGFloat) -> Int {
            travelled = min(max(travelled + distance(delta, extent), -extent * 200), extent * 200)
            let steps = (travelled / extent).rounded(.towardZero)
            travelled -= steps * extent
            return Int(steps)
        }
        return (
            take(&pointer.wheel.height, event.scrollingDeltaY, metrics.cell.height),
            take(&pointer.wheel.width, event.scrollingDeltaX, metrics.cell.width)
        )
    }

    private var programShape: NSCursor {
        switch engine.pointerShape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT: return .arrow
        case GHOSTTY_MOUSE_SHAPE_POINTER: return .pointingHand
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR, GHOSTTY_MOUSE_SHAPE_CELL: return .crosshair
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP: return .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_GRAB: return .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: return .closedHand
        case GHOSTTY_MOUSE_SHAPE_COL_RESIZE, GHOSTTY_MOUSE_SHAPE_EW_RESIZE: return .columnResize
        case GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, GHOSTTY_MOUSE_SHAPE_NS_RESIZE: return .rowResize
        default: return .iBeam
        }
    }
}

private extension NSEvent {
    var nanoseconds: UInt64 { UInt64(max(0, timestamp) * 1e9) }

    var terminalButton: GhosttyMouseButton {
        let buttons = [
            GHOSTTY_MOUSE_BUTTON_LEFT, GHOSTTY_MOUSE_BUTTON_RIGHT, GHOSTTY_MOUSE_BUTTON_MIDDLE, GHOSTTY_MOUSE_BUTTON_EIGHT,
            GHOSTTY_MOUSE_BUTTON_NINE, GHOSTTY_MOUSE_BUTTON_SIX, GHOSTTY_MOUSE_BUTTON_SEVEN,
        ]
        return buttons.indices.contains(buttonNumber) ? buttons[buttonNumber] : GHOSTTY_MOUSE_BUTTON_UNKNOWN
    }
}
