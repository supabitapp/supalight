import SwiftUI

struct ImageList: View {
    @Environment(Model.self) private var model
    @State private var selected: String?
    @State private var order = [KeyPathComparator(\DockerImage.name, comparator: .localizedStandard)]

    var body: some View {
        let shown = model.screen.images.filter(\.shown)
        Group {
            if model.screen.images.isEmpty {
                Empty(title: "No images yet", note: "Images you pull or build with Docker appear here.", symbol: "square.stack.3d.up")
            } else if shown.isEmpty {
                NoMatches(fields: "tag or ID")
            } else {
                Table(shown.sorted(using: order), selection: $selected, sortOrder: $order) {
                    TableColumn("Name", value: \.name, comparator: .localizedStandard) { image in
                        Text(image.name).fontWeight(.medium).truncationMode(.middle).help(image.name)
                    }
                    .width(min: 180, ideal: 300)
                    TableColumn("Size", value: \.size) { Text(Int64($0.size), format: .byteCount(style: .file)).monospacedDigit().foregroundStyle(.secondary) }.width(min: 64, ideal: 80)
                    TableColumn("Created", value: \.created) { Text(ago($0.created)).foregroundStyle(.secondary) }.width(min: 90, ideal: 120)
                    TableColumn("") { Text($0.used ? "In use" : "").foregroundStyle(.secondary) }.width(min: 48, ideal: 56)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let image = model.screen.images.first(where: { ids.contains($0.id) }) { ImageActions(image: image) }
                } primaryAction: { ids in
                    if let id = ids.first { model.send(.image(id: id, page: .details)) }
                }
                .onDeleteCommand {
                    if let image = model.screen.images.first(where: { $0.id == selected }) { model.send(.ask(target: .image(id: image.id, name: image.name))) }
                }
            }
        }
        .navigationTitle(Section.images.title)
        .modifier(Searching(prompt: "Search images"))
        .toolbar {
            if let image = shown.first(where: { $0.id == selected }) {
                ToolbarItemGroup {
                    Button("Details", systemImage: "info.circle") { model.send(.image(id: image.id, page: .details)) }.help("Show details")
                    Button("Run", systemImage: "play.fill") { model.send(.image(id: image.id, page: .run)) }.help("Run a container from this image")
                }
            }
        }
    }
}

func ago(_ seconds: Int) -> String {
    seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(.relative(presentation: .named)) : ""
}

struct ImageActions: View {
    let image: DockerImage
    @Environment(Model.self) private var model

    var body: some View {
        Button("Show Details") { model.send(.image(id: image.id, page: .details)) }
        Button("Show History") { model.send(.image(id: image.id, page: .history)) }
        Button("Run…") { model.send(.image(id: image.id, page: .run)) }
        Divider()
        if image.tagged { Button("Copy Name") { Pasteboard.copy(image.name) } }
        Button("Copy ID") { Pasteboard.copy(image.id) }
        Divider()
        Button("Delete…", role: .destructive) { model.send(.ask(target: .image(id: image.id, name: image.name))) }
    }
}

struct ImageDetail: View {
    let image: ImagePanel
    @Environment(Model.self) private var model

    var body: some View {
        Group {
            switch image.page {
            case .details: loaded(image.details.load, "details") { Facts(sections: image.details.sections) }
            case .history: loaded(image.history, "history") { History(steps: image.steps) }
            case .run: RunImage(form: image.run)
            }
        }
        .navigationTitle(image.title)
        .navigationSubtitle(image.note)
        .toolbar {
            BackButton(label: "Back to images") { model.send(.back) }
            ToolbarItem(placement: .principal) {
                Picker("Page", selection: page) {
                    ForEach(ImagePage.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .onExitCommand { model.goBack() }
    }

    private var page: Binding<ImagePage> {
        Binding { image.page } set: { model.send(.imagePage(page: $0)) }
    }

    @ViewBuilder private func loaded(_ load: Load, _ what: String, @ViewBuilder _ content: () -> some View) -> some View {
        switch load {
        case .waiting: Loading(title: "Loading \(what)…")
        case .ready: content()
        case .failed:
            Empty(title: "Could not load the \(what)", note: "Docker did not return an answer the app can read.", action: "Try Again") { model.send(.image(id: image.id, page: image.page)) }
        }
    }
}

struct History: View {
    let steps: [BuildStep]

    var body: some View {
        if steps.isEmpty {
            Empty(title: "No history", note: "This image does not record how it was built.")
        } else {
            List {
                SwiftUI.Section(steps.count == 1 ? "1 step" : "\(steps.count) steps, newest first") {
                    ForEach(steps.indices, id: \.self) { index in
                        let step = steps[index]
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 10) {
                                Text(step.verb).fontWeight(.semibold)
                                Text(step.age).foregroundStyle(.secondary)
                                Spacer()
                                Text(step.size).monospacedDigit().foregroundStyle(.secondary)
                                if !step.command.isEmpty { CopyButton(label: "Copy command", text: step.command) }
                            }
                            .font(.callout)
                            if !step.body.isEmpty { Text(step.body).font(.callout.monospaced()).textSelection(.enabled) }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

struct RunImage: View {
    let form: RunForm
    @Environment(Model.self) private var model

    var body: some View {
        if !form.tagged {
            Empty(title: "This image lost its tag", note: "Another build or pull may have replaced it. Open the current one from the list.", action: "Back to Images") { model.send(.back) }
        } else if form.command == "" {
            Empty(title: "This image has no default command", note: "Run it from Terminal and name the command to start.")
        } else {
            Form {
                SwiftUI.Section {
                    field("Container name", form.name, .name)
                    field("Mac port", form.host, .host)
                    field("Container port", form.guest, .guest)
                }
                if let command = form.command {
                    SwiftUI.Section {
                        LabeledContent("Command") {
                            HStack {
                                Text(command).font(.callout.monospaced()).textSelection(.enabled).lineLimit(4)
                                CopyButton(label: "Copy command", text: command)
                            }
                        }
                    }
                }
                HStack {
                    Spacer()
                    if form.creating { ProgressView().controlSize(.small) }
                    Button(form.creating ? "Starting Container…" : "Run Container") { model.send(.runImage) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!form.ready)
                }
                .listRowBackground(Color.clear)
            }
            .formStyle(.grouped)
        }
    }

    private func field(_ label: String, _ field: FormField, _ name: InputField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(label, text: Binding { field.value } set: { if $0 != field.value { model.send(.input(field: name, text: $0)) } }, prompt: Text(field.hint))
            if !field.note.isEmpty {
                Group {
                    if field.wrong { Label(field.note, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red) } else { Text(field.note).foregroundStyle(.secondary) }
                }
                .font(.callout)
            }
        }
    }
}
