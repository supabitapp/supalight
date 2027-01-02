import GhosttyVt

struct TerminalPointer {
    var row: Int
    var column: Int
    var position: GhosttySurfacePosition
}

final class TerminalSelector {
    enum Autoscroll { case up, down }

    private let engine: TerminalEngine
    private let gesture: GhosttySelectionGesture?
    private let press = TerminalSelector.event(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS)
    private let release = TerminalSelector.event(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE)
    private let drag = TerminalSelector.event(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG)
    private let tick = TerminalSelector.event(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_AUTOSCROLL_TICK)

    init(_ engine: TerminalEngine) {
        self.engine = engine
        var handle: GhosttySelectionGesture?
        _ = ghostty_selection_gesture_new(nil, &handle)
        gesture = handle
    }

    deinit {
        [press, release, drag, tick].forEach(ghostty_selection_gesture_event_free)
        ghostty_selection_gesture_free(gesture, engine.terminal)
    }

    func press(_ pointer: TerminalPointer, time: UInt64, interval: UInt64) {
        guard place(pointer, on: press) else { return }
        var time = time
        var interval = interval
        var distance = Double(engine.grid.cellWidth)
        _ = ghostty_selection_gesture_event_set(press, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_TIME_NS, &time)
        _ = ghostty_selection_gesture_event_set(press, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_INTERVAL_NS, &interval)
        _ = ghostty_selection_gesture_event_set(press, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_DISTANCE, &distance)
        engine.selection = apply(press)
    }

    func drag(_ pointer: TerminalPointer, geometry: GhosttySelectionGestureGeometry, isBlock: Bool) {
        guard place(pointer, on: drag) else { return }
        var geometry = geometry
        var isBlock = isBlock
        _ = ghostty_selection_gesture_event_set(drag, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry)
        _ = ghostty_selection_gesture_event_set(drag, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, &isBlock)
        engine.selection = apply(drag)
    }

    func scroll(_ pointer: TerminalPointer, geometry: GhosttySelectionGestureGeometry, isBlock: Bool) {
        var geometry = geometry
        var isBlock = isBlock
        var position = pointer.position
        var cell = Vt.point(GHOSTTY_POINT_TAG_VIEWPORT, column: pointer.column, row: pointer.row).value.coordinate
        _ = ghostty_selection_gesture_event_set(tick, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry)
        _ = ghostty_selection_gesture_event_set(tick, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, &isBlock)
        _ = ghostty_selection_gesture_event_set(tick, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position)
        _ = ghostty_selection_gesture_event_set(tick, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_VIEWPORT, &cell)
        if let next = apply(tick) { engine.selection = next }
    }

    func release(_ pointer: TerminalPointer) {
        var reference = engine.reference(GHOSTTY_POINT_TAG_VIEWPORT, column: pointer.column, row: pointer.row) ?? GhosttyGridRef()
        _ = ghostty_selection_gesture_event_set(release, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &reference)
        _ = apply(release)
    }

    var canExtend: Bool {
        engine.selection != nil && read(GHOSTTY_SELECTION_GESTURE_DATA_ANCHOR, GhosttyGridRef()) != nil
    }

    var autoscroll: Autoscroll? {
        switch read(GHOSTTY_SELECTION_GESTURE_DATA_AUTOSCROLL, GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_NONE) {
        case GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_UP: .up
        case GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_DOWN: .down
        default: nil
        }
    }

    private func place(_ pointer: TerminalPointer, on event: GhosttySelectionGestureEvent?) -> Bool {
        guard var reference = engine.reference(GHOSTTY_POINT_TAG_VIEWPORT, column: pointer.column, row: pointer.row) else { return false }
        var position = pointer.position
        _ = ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &reference)
        _ = ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position)
        return true
    }

    private func apply(_ event: GhosttySelectionGestureEvent?) -> GhosttySelection? {
        Vt.read(GhosttySelection()) {
            ghostty_selection_gesture_event(gesture, engine.terminal, event, $0.assumingMemoryBound(to: GhosttySelection.self))
        }
    }

    private func read<Value>(_ data: GhosttySelectionGestureData, _ initial: Value) -> Value? {
        Vt.read(initial) { ghostty_selection_gesture_get(gesture, engine.terminal, data, $0) }
    }

    private static func event(_ type: GhosttySelectionGestureEventType) -> GhosttySelectionGestureEvent? {
        var handle: GhosttySelectionGestureEvent?
        _ = ghostty_selection_gesture_event_new(nil, &handle, type)
        return handle
    }
}
