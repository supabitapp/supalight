import AppKit

struct Slices: OptionSet {
    let rawValue: Int32
    static let screen = Slices(rawValue: 1)
    static let logs = Slices(rawValue: 2)
    static let entries = Slices(rawValue: 4)
    static let document = Slices(rawValue: 8)
    static let logText = Slices(rawValue: 16)
}

@MainActor final class Core {
    private let handle: UInt64
    private var source: DispatchSourceRead?
    private var room = [UInt8](repeating: 0, count: 1 << 18)

    init?() {
        handle = sl_core_open()
        Self.stopAfterTrap()
        if handle == 0 { return nil }
    }

    func watch(_ changed: @escaping @MainActor (Slices) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: sl_core_fd(handle), queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                changed(self.checked(sl_core_turn(self.handle)))
            }
        }
        source.activate()
        self.source = source
    }

    func send(_ command: Command) -> Slices {
        guard let message = try? JSONEncoder().encode(command) else { return [] }
        return Array(message).withUnsafeBufferPointer { checked(sl_core_send(handle, $0.baseAddress, $0.count)) }
    }

    func edit(_ text: String) -> Slices {
        var text = text
        return text.withUTF8 { checked(sl_core_edit(handle, $0.baseAddress, $0.count)) }
    }

    func read(_ slice: Slices) -> Data {
        while true {
            let size = room.withUnsafeMutableBufferPointer { Int(sl_core_read(handle, UInt32(slice.rawValue), $0.baseAddress, $0.count)) }
            Self.stopAfterTrap()
            if size <= room.count { return Data(room[..<size]) }
            room = [UInt8](repeating: 0, count: size + size / 2)
        }
    }

    func hear(_ key: Int, _ take: (UnsafeBufferPointer<UInt8>) -> Void) {
        while true {
            let size = room.withUnsafeMutableBufferPointer { Int(sl_core_hear(handle, UInt64(key), $0.baseAddress, $0.count)) }
            Self.stopAfterTrap()
            if size == 0 { return }
            room.withUnsafeBufferPointer { take(UnsafeBufferPointer(rebasing: $0[..<size])) }
        }
    }

    func type(_ key: Int, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBufferPointer { sl_core_type(handle, UInt64(key), $0.baseAddress, $0.count) }
        Self.stopAfterTrap()
    }

    func close() {
        source?.cancel()
        source = nil
        sl_core_close(handle)
    }

    private func checked(_ result: Int32) -> Slices {
        Self.stopAfterTrap()
        return result < 0 ? [] : Slices(rawValue: result)
    }

    private static func stopAfterTrap() {
        guard blood_last_trap_code() != 0 else { return }
        let reason = String(cString: blood_last_trap_msg())
        NSLog("Supalight stopped: %@", reason)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Supalight has to close"
        alert.informativeText = "Something went wrong inside the app. Your containers keep running.\n\n\(reason)"
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        exit(1)
    }
}
