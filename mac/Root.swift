import SwiftUI

struct Root: View {
    @Environment(Model.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let screen = model.screen
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: {
            VStack(spacing: 0) {
                if !screen.problem.isEmpty {
                    Strip(text: screen.problem, symbol: "exclamationmark.triangle.fill", bad: true) {
                        CloseButton(label: "Dismiss") { model.send(.dismiss) }
                    }
                }
                Destination()
            }
        }
        .frame(minWidth: 680, minHeight: 420)
        .alert(screen.question?.title ?? "", isPresented: asking, presenting: screen.question) { question in
            Button(question.action, role: .destructive) { model.send(.delete) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.text) }
        .onAppear {
            Windows.open = openWindow
            Windows.openSettings = openSettings
        }
    }

    private var asking: Binding<Bool> {
        Binding { model.screen.question != nil } set: { if !$0 && model.screen.question != nil { model.send(.dismiss) } }
    }
}

struct Sidebar: View {
    @Environment(Model.self) private var model

    var body: some View {
        List(selection: section) {
            ForEach(Section.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
        .safeAreaInset(edge: .bottom) { EngineStatus(engine: model.screen.engine) { model.send(.power) } }
    }

    private var section: Binding<Section?> {
        Binding { model.screen.section } set: { if let chosen = $0 { model.send(.show(section: chosen)) } }
    }
}

struct EngineStatus: View {
    let engine: Engine
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if engine.waiting {
                ProgressView().controlSize(.mini).frame(width: 8, height: 8)
            } else if engine.phase == .failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
            } else {
                StatusDot(running: engine.running).accessibilityHidden(true)
            }
            Text(engine.label).font(.callout).foregroundStyle(.secondary)
            Spacer()
            if !engine.waiting {
                let label = engine.running ? "Stop engine" : "Start engine"
                Button(label, systemImage: "power", action: toggle).labelStyle(.iconOnly).buttonStyle(.borderless).help(label)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
    }
}

struct Destination: View {
    @Environment(Model.self) private var model

    var body: some View {
        let screen = model.screen
        if screen.engine.waiting {
            Loading(title: screen.engine.title).navigationTitle("Supalight")
        } else if !screen.engine.running {
            Empty(title: screen.engine.title, note: screen.engine.detail, symbol: screen.engine.phase == .failed ? "exclamationmark.triangle" : "shippingbox", action: "Start Engine") { model.send(.power) }
                .navigationTitle("Supalight")
        } else if !screen.loaded {
            Loading(title: "Starting the engine…").navigationTitle("Supalight")
        } else if let files = screen.files, files.volume {
            VolumeBrowser(files: files)
        } else if let image = screen.image {
            ImageDetail(image: image)
        } else if let project = screen.project {
            ProjectDetail(project: project)
        } else if let container = model.opened {
            ContainerDetail(container: container)
        } else {
            switch screen.section {
            case .containers: ContainerList()
            case .images: ImageList()
            case .volumes: VolumeList()
            case .networks: NetworkList()
            case .storage: Storage(disk: screen.disk)
            }
        }
    }
}

struct Searching: ViewModifier {
    let prompt: String
    @Environment(Model.self) private var model
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .searchable(text: query, prompt: prompt)
            .searchFocused($focused)
            .onChange(of: model.finds) { focused = true }
            .navigationSubtitle(model.screen.summary)
    }

    private var query: Binding<String> {
        Binding { model.screen.query } set: { if $0 != model.screen.query { model.send(.filter(query: $0)) } }
    }
}

struct NoMatches: View {
    let fields: String
    @Environment(Model.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("No matches", systemImage: "magnifyingglass")
        } description: {
            Text("“\(model.screen.query)” is not in any \(fields).").lineLimit(3)
        } actions: {
            Button("Clear Search") { model.send(.filter(query: "")) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BackButton: ToolbarContent {
    let label: String
    let act: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button(label, systemImage: "chevron.left", action: act).help(label)
        }
    }
}
