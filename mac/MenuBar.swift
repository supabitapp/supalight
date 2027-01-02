import AppKit
import Observation

@MainActor final class MenuBar: NSObject, NSMenuDelegate {
    private let model: Model
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let status = NSMenuItem()
    private let power = NSMenuItem()
    private let containers = NSMenuItem()

    init(model: Model) {
        self.model = model
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        status.isEnabled = false
        menu.addItem(status)
        add(power, "", #selector(togglePower), to: menu)
        menu.addItem(.separator())
        add(NSMenuItem(), "Open Supalight", #selector(openMain), to: menu)
        add(containers, "Containers", #selector(openContainers), to: menu)
        add(NSMenuItem(), "Settings…", #selector(openSettings), key: ",", to: menu)
        menu.addItem(.separator())
        add(NSMenuItem(), "Quit Supalight", #selector(quit), key: "q", to: menu)
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        item.button?.imagePosition = .imageLeading
        item.menu = menu
        show()
    }

    func menuWillOpen(_ menu: NSMenu) { model.send(.peek) }

    private func add(_ item: NSMenuItem, _ title: String, _ action: Selector, key: String = "", to menu: NSMenu) {
        item.title = title
        item.action = action
        item.target = self
        item.keyEquivalent = key
        menu.addItem(item)
    }

    private func show() {
        let (engine, running) = withObservationTracking {
            (model.screen.engine, model.screen.containers.count(where: \.running))
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.show() } }
        }
        let (text, symbol) = switch engine.phase {
        case .running: ("Engine running", "shippingbox.fill")
        case .starting: ("Starting engine…", "shippingbox")
        case .stopping: ("Stopping engine…", "shippingbox")
        case .stopped: ("Engine stopped", "shippingbox")
        case .failed: ("Engine not running", "exclamationmark.triangle")
        }
        let shown = engine.running ? running : 0
        status.title = text
        power.title = engine.running || engine.phase == .stopping ? "Stop Engine" : "Start Engine"
        power.isEnabled = !engine.waiting
        containers.badge = shown > 0 ? NSMenuItemBadge(string: "\(shown) running") : nil
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.title = shown > 0 ? "\(shown)" : ""
        button.toolTip = shown > 0 ? "Supalight: \(text), \(shown) running" : "Supalight: \(text)"
        button.setAccessibilityLabel(button.toolTip)
    }

    @objc private func togglePower() { model.send(.power) }

    @objc private func openMain() { Windows.showMain() }

    @objc private func openContainers() {
        model.send(.show(section: .containers))
        Windows.showMain()
    }

    @objc private func openSettings() { Windows.showSettings() }

    @objc private func quit() { NSApp.terminate(nil) }
}
