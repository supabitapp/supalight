import SwiftUI

@MainActor struct Fixture {
    let name: String
    let model: Model

    init(_ url: URL) throws {
        name = url.deletingPathExtension().lastPathComponent
        let parts = try Data(contentsOf: url).split(separator: 10)
        let decoder = JSONDecoder()
        model = try Model(
            screen: decoder.decode(Screen.self, from: parts[0]),
            logs: decoder.decode(LogLines.self, from: parts[1]),
            entries: decoder.decode([Entry].self, from: parts[2]),
            document: decoder.decode(String.self, from: parts[3])
        )
    }

    var size: NSSize { name == "settings" ? NSSize(width: 520, height: 520) : name.hasPrefix("small-") ? NSSize(width: 680, height: 420) : NSSize(width: 960, height: 640) }

    var content: AnyView { name == "settings" ? AnyView(Preferences().environment(model)) : AnyView(Root().environment(model)) }
}

@MainActor func open(_ scene: Fixture, dark: Bool) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: scene.size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentViewController = NSHostingController(rootView: scene.content)
    window.setContentSize(scene.size)
    window.orderFront(nil)
    return window
}

@MainActor func save(_ window: NSWindow, to url: URL) throws {
    guard let frame = window.contentView?.superview, let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw CocoaError(.fileWriteUnknown) }
    frame.cacheDisplay(in: frame.bounds, to: image)
    try image.representation(using: .png, properties: [:])?.write(to: url)
}

let fixtures = URL(filePath: CommandLine.arguments[1])
let files = try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
let scenes = try files.map { try Fixture($0) }
guard !scenes.isEmpty else { fatalError("No screens in \(fixtures.path)") }
if CommandLine.arguments.count > 2 {
    NSApplication.shared.setActivationPolicy(.accessory)
    let chosen = CommandLine.arguments.dropFirst(3)
    let windows = scenes.filter { chosen.isEmpty || chosen.contains($0.name) }.flatMap { scene in
        [(scene.name + "-light", open(scene, dark: false)), (scene.name + "-dark", open(scene, dark: true))]
    }
    RunLoop.main.run(until: Date().addingTimeInterval(2))
    for (name, window) in windows { try save(window, to: URL(filePath: CommandLine.arguments[2]).appending(path: "\(name).png")) }
}
print("\(scenes.count) screens decoded")
