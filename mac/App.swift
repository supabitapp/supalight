import SwiftUI

struct Supalight: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate

    var body: some Scene {
        Window("Supalight", id: "main") {
            Root().environment(delegate.model)
        }
        .defaultSize(width: 960, height: 640)
        .windowResizability(.contentMinSize)
        .commands { MainMenu(model: delegate.model, updates: delegate.updates) }

        Settings {
            Preferences().environment(delegate.model)
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    static let personal = (ProcessInfo.processInfo.environment["SUPALIGHT_HOME"] ?? "").isEmpty
    private(set) static weak var shared: Delegate?
    let model: Model
    let updates = Updates()
    private var menuBar: MenuBar?

    override init() {
        guard let core = Core() else { fatalError("Supalight could not start. Check that your home folder can be read.") }
        model = Model(core: core)
        super.init()
        Self.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBar = MenuBar(model: model)
        updates.start()
        if Self.personal { sl_install_offer_links() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { Windows.showMain() }
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.send(.focus(on: true)) }

    func applicationDidResignActive(_ notification: Notification) { model.send(.focus(on: false)) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let leaving = model.screen.leaving
        if leaving.unsaved.isEmpty && leaving.transfer.isEmpty { return .terminateNow }
        let alert = NSAlert()
        if leaving.unsaved.isEmpty {
            alert.messageText = "Stop the transfer and quit?"
            alert.informativeText = leaving.transfer
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
        }
        alert.messageText = "Quit without saving \(leaving.unsaved)?"
        alert.informativeText = "Your edits will be lost."
        if leaving.reachable { alert.addButton(withTitle: "Review Edits") }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard and Quit").hasDestructiveAction = true
        let discard: NSApplication.ModalResponse = leaving.reachable ? .alertThirdButtonReturn : .alertSecondButtonReturn
        let answer = alert.runModal()
        if answer == discard { return .terminateNow }
        if leaving.reachable && answer == .alertFirstButtonReturn {
            model.send(.file(action: .review))
            Windows.showMain()
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { model.close() }
}

@MainActor enum Windows {
    static var open: OpenWindowAction?
    static var openSettings: OpenSettingsAction?

    static func showMain() {
        NSApp.activate()
        open?(id: "main")
    }

    static func showSettings() {
        NSApp.activate()
        openSettings?()
    }
}

@MainActor @Observable final class Updates {
    private(set) var available = false
    var automatic = false {
        didSet { if automatic != oldValue { sl_updates_set_automatic(automatic) } }
    }

    func start() {
        available = sl_updates_start()
        automatic = sl_updates_automatic()
    }
}

struct MainMenu: Commands {
    let model: Model
    let updates: Updates
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        let _ = remember()
        CommandGroup(after: .appInfo) { UpdateCommands(updates: updates) }
        CommandGroup(replacing: .newItem) {
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
        }
        CommandGroup(after: .textEditing) {
            Button("Find…") { model.find() }.keyboardShortcut("f")
        }
        SidebarCommands()
        CommandGroup(before: .sidebar) { GoCommands(model: model) }
        CommandMenu("Engine") { EngineCommand(model: model) }
        CommandGroup(replacing: .help) {
            Link("Supalight Help", destination: URL(string: "https://github.com/supabitapp/supalight/blob/main/docs/usage.md")!)
        }
    }

    private func remember() {
        Windows.open = openWindow
        Windows.openSettings = openSettings
    }
}

private struct UpdateCommands: View {
    @Bindable var updates: Updates

    var body: some View {
        if updates.available {
            Button("Check for Updates…") { sl_updates_check() }
            Toggle("Automatically Check for Updates", isOn: $updates.automatic)
        }
    }
}

private struct GoCommands: View {
    let model: Model

    var body: some View {
        ForEach(Array(Section.allCases.enumerated()), id: \.element) { index, section in
            Button(section.title) {
                Windows.showMain()
                model.send(.show(section: section))
            }
            .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            .disabled(model.screen.question != nil)
        }
        Divider()
        Button("Back") { model.goBack() }
            .keyboardShortcut("[")
            .disabled(!model.canGoBack)
        Divider()
    }
}

private struct EngineCommand: View {
    let model: Model

    var body: some View {
        let engine = model.screen.engine
        Button(engine.running ? "Stop Engine" : "Start Engine") { model.send(.power) }.disabled(engine.waiting)
    }
}
