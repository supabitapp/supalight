import SwiftUI

struct VolumeList: View {
    @Environment(Model.self) private var model

    var body: some View {
        let shown = model.screen.volumes.filter(\.shown)
        Group {
            if model.screen.volumes.isEmpty {
                Empty(title: "No volumes yet", note: "Volumes keep a container’s data after you delete it.", symbol: "externaldrive")
            } else if shown.isEmpty {
                NoMatches(fields: "name")
            } else {
                Rows(ids: shown.map(\.id)) { id in shown.first { $0.id == id }.map(browse) } content: {
                    ForEach(shown) { volume in
                        HStack(spacing: 12) {
                            NameAndNote(name: volume.name, note: "")
                            Spacer()
                            if volume.used { Text("In use").foregroundStyle(.secondary) }
                            Menu { actions(volume) } label: { Label("More actions for \(volume.name)", systemImage: "ellipsis").frame(width: 22, height: 22) }
                                .menuIndicator(.hidden)
                                .fixedSize()
                        }
                        .labelStyle(.iconOnly)
                        .menuStyle(.borderlessButton)
                        .padding(.vertical, 5)
                        .contentShape(.rect)
                        .onTapGesture { browse(volume) }
                        .contextMenu { actions(volume) }
                        .accessibilityAction(named: "Browse Files") { browse(volume) }
                        .tag(volume.id)
                    }
                }
            }
        }
        .navigationTitle(Section.volumes.title)
        .modifier(Searching(prompt: "Search volumes"))
    }

    private func browse(_ volume: Volume) { model.send(.browseVolume(name: volume.name, made: volume.made)) }

    @ViewBuilder private func actions(_ volume: Volume) -> some View {
        Button("Browse Files") { browse(volume) }
        Button("Copy Name") { Pasteboard.copy(volume.name) }
        Divider()
        Button("Delete…", role: .destructive) { model.send(.ask(target: .volume(name: volume.name, made: volume.made))) }
    }
}

struct VolumeBrowser: View {
    let files: FilesPanel
    @Environment(Model.self) private var model

    var body: some View {
        Group {
            if files.agreed {
                FileBrowser(files: files)
            } else {
                Empty(
                    title: "Browse the files in this volume?",
                    note: "Supalight reads them through a temporary container that cannot change the volume or reach the network. No image is pulled, and the container is removed after each read.",
                    symbol: "externaldrive",
                    action: "Browse Files"
                ) { model.send(.file(action: .allow)) }
            }
        }
        .navigationTitle(files.name)
        .navigationSubtitle("Read-only")
        .toolbar { BackButton(label: "Back to volumes") { model.send(.back) } }
        .onExitCommand { model.goBack() }
    }
}
