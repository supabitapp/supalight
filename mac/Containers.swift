import SwiftUI

struct ContainerList: View {
    @Environment(Model.self) private var model

    var body: some View {
        let containers = model.screen.containers
        let shown = containers.filter(\.shown)
        Group {
            if containers.isEmpty {
                Empty(title: "No containers yet", note: "Containers you run with Docker appear here.", symbol: "shippingbox")
            } else if shown.isEmpty {
                NoMatches(fields: "name, project, image, port or ID")
            } else {
                Rows(ids: shown.map(\.id)) { model.send(.open(id: $0)) } content: {
                    ForEach(Dictionary(grouping: shown, by: \.project).sorted { order($0.key) < order($1.key) }, id: \.key) { project, members in
                        SwiftUI.Section {
                            ForEach(members) { ContainerRow(container: $0).tag($0.id) }
                        } header: {
                            if !project.isEmpty { ProjectHeader(name: project, shown: members.count) }
                        }
                    }
                }
            }
        }
        .navigationTitle(Section.containers.title)
        .modifier(Searching(prompt: "Search containers"))
    }

    private func order(_ project: String) -> (Int, String) { (project.isEmpty ? 1 : 0, project) }
}

struct Rows<Content: View>: View {
    let ids: [String]
    let open: (String) -> Void
    @ViewBuilder let content: Content
    @State private var selected: String?

    var body: some View {
        List(selection: $selected) { content }
            .listStyle(.inset)
            .alternatingRowBackgrounds(.disabled)
            .onKeyPress(.return) {
                guard let selected, ids.contains(selected) else { return .ignored }
                open(selected)
                return .handled
            }
    }
}

struct ProjectHeader: View {
    let name: String
    let shown: Int
    @Environment(Model.self) private var model

    var body: some View {
        let members = model.members(of: name)
        HStack(spacing: 6) {
            Button { model.send(.project(name: name, logs: false)) } label: {
                HStack(spacing: 4) {
                    Text(name)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Open \(name)")
            Spacer()
            if shown < members.count {
                Text("\(shown) of \(members.count)").foregroundStyle(.secondary)
            } else {
                Button("Combined logs for \(name)", systemImage: "text.alignleft") { model.send(.project(name: name, logs: true)) }
                    .help("Combined logs for \(name)")
                PowerButton(name: name, containers: members)
                Menu {
                    ProjectActions(name: name, members: members)
                } label: { Label("More actions for \(name)", systemImage: "ellipsis") }
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuStyle(.borderlessButton)
        .padding(.trailing, 8)
    }
}

struct ProjectActions: View {
    let name: String
    let members: [Container]
    @Environment(Model.self) private var model

    var body: some View {
        let running = members.filter(\.running).map(\.id)
        let stopped = members.filter { !$0.running }.map(\.id)
        let busy = members.contains(where: \.busy)
        if !stopped.isEmpty { Button(running.isEmpty ? "Start" : "Start Stopped") { model.send(.do(act: .start, ids: stopped)) }.disabled(busy) }
        if !running.isEmpty {
            Button(stopped.isEmpty ? "Restart" : "Restart Running") { model.send(.do(act: .restart, ids: running)) }.disabled(busy)
            Button("Stop") { model.send(.do(act: .stop, ids: running)) }.disabled(busy)
        }
        Divider()
        Button("Delete…", role: .destructive) { model.send(.ask(target: .containers(ids: members.map(\.id), name: name))) }
    }
}

struct PowerButton: View {
    let name: String
    let containers: [Container]
    @Environment(Model.self) private var model

    var body: some View {
        let running = containers.filter(\.running).map(\.id)
        let label = running.isEmpty ? "Start \(name)" : "Stop \(name)"
        ZStack {
            if containers.contains(where: \.busy) {
                ProgressView().controlSize(.small).accessibilityLabel("Updating \(name)")
            } else {
                Button(label, systemImage: running.isEmpty ? "play.fill" : "stop.fill") {
                    model.send(running.isEmpty ? .do(act: .start, ids: containers.map(\.id)) : .do(act: .stop, ids: running))
                }
                .help(label)
            }
        }
        .frame(width: 22, height: 22)
    }
}

struct ContainerRow: View {
    let container: Container
    @Environment(Model.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            StatusDot(running: container.running)
            NameAndNote(name: container.title, note: "\(container.status)  ·  \(container.image)")
            Spacer(minLength: 12)
            PortLinks(ports: container.ports)
            HStack(spacing: 4) {
                PowerButton(name: container.title, containers: [container])
                Menu {
                    ContainerActions(container: container)
                } label: { Label("More actions for \(container.title)", systemImage: "ellipsis").frame(width: 22, height: 22) }
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuStyle(.borderlessButton)
        .padding(.vertical, 5)
        .contentShape(.rect)
        .onTapGesture { model.send(.open(id: container.id)) }
        .contextMenu { ContainerActions(container: container) }
        .accessibilityAction(named: "Open") { model.send(.open(id: container.id)) }
    }
}

struct PortLinks: View {
    let ports: [String]
    private let most = 3

    var body: some View {
        HStack(spacing: 10) {
            ForEach(ports.prefix(most), id: \.self) { address in
                Button(short(address)) { visit(address) }
                    .buttonStyle(.link)
                    .help("Open http://\(address)")
            }
            if ports.count > most { Text("+\(ports.count - most)").foregroundStyle(.secondary).help(ports.joined(separator: "\n")) }
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }

    private func short(_ address: String) -> String {
        for host in ["localhost", "127.0.0.1"] where address.hasPrefix("\(host):") { return String(address.dropFirst(host.count)) }
        return address
    }
}

struct ContainerActions: View {
    let container: Container
    @Environment(Model.self) private var model

    var body: some View {
        if container.running {
            ForEach(container.ports.prefix(5), id: \.self) { address in Button("Open \(address)") { visit(address) } }
            if container.state == "running" { Button("Open Terminal") { model.send(.openTab(id: container.id, tab: .terminal)) } }
            Divider()
            Button("Stop") { act(.stop) }.disabled(container.busy)
            Button("Restart") { act(.restart) }.disabled(container.busy)
        } else {
            Button("Start") { act(.start) }.disabled(container.busy)
        }
        Divider()
        Button("Copy Name") { Pasteboard.copy(container.name) }
        Button("Copy ID") { Pasteboard.copy(container.id) }
        Divider()
        Button("Delete…", role: .destructive) { model.send(.ask(target: .containers(ids: [container.id], name: container.title))) }
    }

    private func act(_ act: Act) { model.send(.do(act: act, ids: [container.id])) }
}

struct ProjectDetail: View {
    let project: Project
    @Environment(Model.self) private var model

    var body: some View {
        let members = model.members(of: project.name)
        Group {
            if members.isEmpty {
                Empty(title: "No containers in this project", note: "Run docker compose up in its folder to bring the services back.")
            } else if project.logs {
                Logs(empty: "Output from every service appears here.")
            } else {
                Rows(ids: members.map(\.id)) { model.send(.open(id: $0)) } content: {
                    ForEach(members) { ContainerRow(container: $0).tag($0.id) }
                }
            }
        }
        .navigationTitle(project.name)
        .navigationSubtitle(project.summary)
        .toolbar {
            BackButton(label: "Back to containers") { model.send(.back) }
            ToolbarItem(placement: .principal) {
                Picker("View", selection: logs) {
                    Text("Services").tag(false)
                    Text("Combined Logs").tag(true)
                }
                .pickerStyle(.segmented)
            }
            if !members.isEmpty {
                ToolbarItemGroup {
                    PowerButton(name: project.name, containers: members)
                    Menu("More actions", systemImage: "ellipsis") { ProjectActions(name: project.name, members: members) }.menuIndicator(.hidden)
                }
            }
        }
        .onExitCommand { model.goBack() }
    }

    private var logs: Binding<Bool> {
        Binding { project.logs } set: { if $0 != project.logs { model.send(.project(name: project.name, logs: $0)) } }
    }
}

struct ContainerDetail: View {
    let container: Container
    @Environment(Model.self) private var model

    var body: some View {
        let screen = model.screen
        Group {
            switch screen.tab {
            case .info: Info(panel: screen.info)
            case .logs: Logs(empty: "Output from the container appears here.")
            case .terminal: TerminalTab(container: container)
            case .files: if let files = screen.files { FileBrowser(files: files) } else { Loading(title: "Loading files…") }
            case .stats: Stats(container: container, panel: screen.stats)
            }
        }
        .navigationTitle(container.title)
        .navigationSubtitle(container.status)
        .toolbar {
            BackButton(label: screen.parent.isEmpty ? "Back to containers" : "Back to \(screen.parent)") { model.send(.back) }
            ToolbarItem(placement: .principal) {
                Picker("Tab", selection: tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ToolbarItemGroup {
                if let address = container.ports.first {
                    Button("Open \(address)", systemImage: "safari") { visit(address) }.help("Open http://\(address)")
                }
                PowerButton(name: container.title, containers: [container])
                Menu("More actions", systemImage: "ellipsis") { ContainerActions(container: container) }.menuIndicator(.hidden)
            }
        }
        .onExitCommand { if screen.tab != .terminal { model.goBack() } }
    }

    private var tab: Binding<Tab> {
        Binding { model.screen.tab } set: { model.send(.selectTab(tab: $0)) }
    }
}

struct Stopped: View {
    let container: Container
    let reason: String
    @Environment(Model.self) private var model

    var body: some View {
        if container.busy {
            Loading(title: "Updating container…")
        } else if container.state != "exited" && container.state != "created" {
            Empty(title: "Container unavailable", note: container.status)
        } else {
            Empty(title: "Container stopped", note: reason, action: "Start Container") { model.send(.do(act: .start, ids: [container.id])) }
        }
    }
}

struct TerminalTab: View {
    let container: Container
    @Environment(Model.self) private var model

    var body: some View {
        let shell = model.screen.terminals.first { $0.id == container.id }
        if shell?.missing == true {
            Empty(title: "No shell in this container", note: "Its image has neither bash nor sh.")
        } else if shell != nil || container.state == "running" {
            VStack(spacing: 0) {
                let session = model.shell(of: container.id)
                TerminalPane(session: session).id(ObjectIdentifier(session))
                if let shell, !shell.open {
                    Divider()
                    HStack {
                        Text(container.state == "running" ? shell.note : "The container is not running.").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if container.state == "running" { Button("New Session") { model.restartShell(of: container.id) } }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
        } else if container.state == "paused" {
            Empty(title: "The container is paused", note: "Unpause it to open a terminal.")
        } else {
            Stopped(container: container, reason: "Start it to open a terminal.")
        }
    }
}
