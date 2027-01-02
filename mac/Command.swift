enum Section: String, Codable, CaseIterable, Identifiable {
    case containers, images, volumes, networks, storage
    var id: Self { self }
}

enum Tab: String, Codable, CaseIterable, Identifiable {
    case info, logs, terminal, files, stats
    var id: Self { self }
}

enum ImagePage: String, Codable, CaseIterable, Identifiable {
    case details, history, run
    var id: Self { self }
}

enum Act: String, Encodable { case start, stop, restart }

enum InputField: String, Encodable { case name, host, guest, network }

enum Target: Encodable {
    case containers(ids: [String], name: String)
    case image(id: String, name: String)
    case volume(name: String, made: String)
    case network(id: String, name: String)
    case prune(cache: Bool)
}

enum Command: Encodable {
    case show(section: Section)
    case filter(query: String)
    case open(id: String)
    case openTab(id: String, tab: Tab)
    case selectTab(tab: Tab)
    case back
    case project(name: String, logs: Bool)
    case image(id: String, page: ImagePage)
    case imagePage(page: ImagePage)
    case input(field: InputField, text: String)
    case runImage
    case browseVolume(name: String, made: String)
    case reload
    case addNetwork
    case inspectNetwork(id: String)
    case log(action: Log)
    case file(action: File)
    case terminal(action: Terminal)
    case settings(action: Settings)
    case `do`(act: Act, ids: [String])
    case ask(target: Target)
    case delete
    case dismiss
    case power
    case peek
    case focus(on: Bool)

    enum Log: Encodable {
        case search(query: String), step(older: Bool), only, stamps, wrap, pause, resume
    }

    enum File: Encodable {
        case allow, go(path: String), open(path: String, link: Bool), close, save(leave: Bool, force: Bool)
        case reload, discard, dismiss, upload(files: [String]), replace, download(path: String, pack: Bool, to: String), stop, review
    }

    enum Terminal: Encodable {
        case size(rows: Int, cols: Int), again
    }

    enum Settings: Encodable {
        case show(on: Bool), cpus(count: Int), memory(mib: Int), sync(mode: String), save, reset
    }
}
