import AppKit
import Observation

extension Container: Identifiable {}
extension DockerImage: Identifiable {}
extension Network: Identifiable {}
extension Member: Identifiable {}
extension Volume: Identifiable { var id: String { "\(made) \(name)" } }
extension Entry: Identifiable {}
extension DiskPart: Identifiable { var id: String { label } }
extension Graph: Identifiable { var id: String { title } }
extension Series: Identifiable { var id: String { label } }

extension Engine {
    var running: Bool { phase == .running }
    var waiting: Bool { phase == .starting || phase == .stopping }
}

@MainActor @Observable final class Model {
    private(set) var screen: Screen
    private(set) var logs = LogLines(lines: [], target: nil)
    private(set) var entries: [Entry] = []
    private(set) var document = ""
    private(set) var finds = 0
    @ObservationIgnored private var shells: [String: (key: Int?, session: TerminalSession)] = [:]
    @ObservationIgnored private let core: Core?

    init(core: Core) {
        self.core = core
        screen = Self.decode(core.read(.screen))
        take([.logs, .entries])
        core.watch { [weak self] in self?.take($0) }
    }

    init(screen: Screen, logs: LogLines, entries: [Entry], document: String) {
        core = nil
        self.screen = screen
        self.logs = logs
        self.entries = entries
        self.document = document
    }

    var opened: Container? { screen.containers.first { $0.id == screen.open } }

    func send(_ command: Command) { take(core?.send(command) ?? []) }

    func edit(_ text: String) {
        document = text
        take(core?.edit(text) ?? [])
    }

    func find() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        if let terminal = NSApp.keyWindow?.firstResponder as? TerminalView { terminal.performTextFinderAction(item) } else { finds += 1 }
    }

    func close() { core?.close() }

    func logText() -> String { core.map { String(decoding: $0.read(.logText), as: UTF8.self) } ?? "" }

    func members(of project: String) -> [Container] { screen.containers.filter { $0.project == project } }

    func shell(of container: String) -> TerminalSession {
        if let known = shells[container] { return known.session }
        let session = TerminalSession()
        session.sized = { [weak self] rows, cols in self?.send(.terminal(action: .size(rows: rows, cols: cols))) }
        session.send = { [weak self] bytes in
            guard let self, let key = shells[container]?.key, let core else { return }
            core.type(key, bytes)
        }
        session.again = { [weak self] in self?.restartShell(of: container) }
        shells[container] = (nil, session)
        return session
    }

    func restartShell(of container: String) {
        shells[container] = nil
        send(.terminal(action: .again))
    }

    private func take(_ changed: Slices) {
        guard let core else { return }
        if changed.contains(.screen) {
            let next: Screen = Self.decode(core.read(.screen))
            if next.files?.document != screen.files?.document { document = String(decoding: core.read(.document), as: UTF8.self) }
            screen = next
        }
        if changed.contains(.logs) { logs = Self.decode(core.read(.logs)) }
        if changed.contains(.entries) { entries = Self.decode(core.read(.entries)) }
        listen(core)
    }

    private func listen(_ core: Core) {
        for shell in screen.terminals {
            let session = self.shell(of: shell.id)
            if shells[shell.id]?.key == nil { shells[shell.id]?.key = shell.key }
            core.hear(shell.key) { session.feed($0) }
            if session.ended == shell.open { session.ended = !shell.open }
        }
        for id in shells.keys where !screen.containers.contains(where: { $0.id == id }) { shells[id] = nil }
    }

    private static func decode<T: Decodable>(_ data: Data) -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { fatalError("The core sent \(T.self) that cannot be read: \(error)") }
    }
}
