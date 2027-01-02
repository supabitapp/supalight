import SwiftUI

@MainActor enum Launch {
    static var failures = 0

    static func expect(_ met: Bool, _ what: String) {
        print("\(met ? "ok  " : "FAIL") \(what)")
        if !met { failures += 1 }
    }

    static func until(_ what: String, _ met: () -> Bool) async {
        for _ in 0..<1000 where !met() { try? await Task.sleep(for: .milliseconds(10)) }
        expect(met(), what)
    }

    static func shown(_ name: String) -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.contains(name) == true } }

    static func item(_ title: String, in menu: NSMenu? = NSApp.mainMenu) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.title == title { return item }
            if let found = self.item(title, in: item.submenu) { return found }
        }
        return nil
    }

    static func openMenus(_ menu: NSMenu? = NSApp.mainMenu) {
        guard let menu else { return }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        for item in menu.items { openMenus(item.submenu) }
    }

    static func choose(_ title: String) {
        guard let item = item(title), let menu = item.menu else { return expect(false, "menu has \(title)") }
        menu.update()
        menu.performActionForItem(at: menu.index(of: item))
    }

    static func run() async {
        guard let delegate = Delegate.shared else { return expect(false, "the app has its delegate") }
        let model = delegate.model
        await until("the main window opens") { shown("main") != nil }
        await until("the engine starts") { model.screen.engine.running && model.screen.loaded }
        await until("the window is titled after its screen") { shown("main")?.title == "Containers" }
        openMenus()
        for title in ["Containers", "Disk Usage", "Back", "Find…", "Settings…", "Copy", "Undo", "Close Window", "Minimize", "Supalight Help"] { expect(item(title) != nil, "the menus have \(title)") }
        await until("the Engine menu follows the engine") { openMenus(); return item("Stop Engine") != nil }
        expect(item("Hide Sidebar") != nil || item("Toggle Sidebar") != nil || item("Show Sidebar") != nil, "the sidebar can be toggled")
        expect(item("Back")?.isEnabled == false, "Back is off on a list")
        choose("Images")
        await until("a menu command changes the screen") { model.screen.section == .images && shown("main")?.title == "Images" }
        model.send(.show(section: .storage))
        await until("Disk Usage is titled") { shown("main")?.title == "Disk Usage" }
        shown("main")?.makeKeyAndOrderFront(nil)
        shown("main")?.performClose(nil)
        await until("the window closes and the app stays") { shown("main") == nil }
        choose("Volumes")
        await until("a menu command brings the window back") { shown("main") != nil && model.screen.section == .volumes }
        shown("main")?.performClose(nil)
        await until("the window closes again") { shown("main") == nil }
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        await until("a Dock click brings it back") { shown("main") != nil }
        Windows.showSettings()
        await until("Settings opens and reads the engine") { NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.contains("ettings") == true } && model.screen.settings.limits != nil }
        expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow, "quitting with nothing unsaved asks nothing")
    }
}

DispatchQueue.main.async {
    NSApp.setActivationPolicy(.accessory)
    Task { @MainActor in
        await Launch.run()
        print(Launch.failures == 0 ? "ok" : "\(Launch.failures) failed")
        Delegate.shared?.model.close()
        exit(Launch.failures == 0 ? 0 : 1)
    }
}
Supalight.main()
