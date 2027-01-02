import SwiftUI
import UniformTypeIdentifiers

struct FileBrowser: View {
    let files: FilesPanel
    @Environment(Model.self) private var model
    @State private var selected: String?

    var body: some View {
        VStack(spacing: 0) {
            Group { if files.pane == .folder { FolderBar(files: files, selected: model.entries.first { $0.id == selected }) } else { FileBar(files: files) } }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .padding(.horizontal, 12)
                .frame(height: 42)
            Divider()
            if let notice = files.notice { NoticeStrip(notice: notice) } else if !files.transfer.isEmpty {
                Strip(text: files.transfer) {
                    ProgressView().controlSize(.small)
                    CloseButton(label: "Cancel") { model.send(.file(action: .stop)) }
                }
            }
            switch files.pane {
            case .folder: FolderTable(files: files, selected: $selected)
            case .text: FileEditor(text: model.document, revision: files.document, name: files.file, editable: !files.volume, finds: model.finds) { model.edit($0) }
            case .large: blocked("This file is too large to open here", "Text files up to 1 MB open in Supalight.")
            case .binary: blocked("This file is not text", "Download it to open it in another app.")
            case .special:
                Empty(
                    title: "This item is not a regular file",
                    note: files.volume ? "It is not a regular file, or it points outside the volume." : "Devices, sockets and pipes cannot be opened."
                )
            }
        }
    }

    private func blocked(_ title: String, _ note: String) -> some View {
        Empty(title: title, note: note, symbol: "doc", action: "Download…") { download(files.filePath, pack: false, model: model) }
    }
}

@MainActor func download(_ path: String, pack: Bool, model: Model) {
    let name = (path as NSString).lastPathComponent
    let panel = NSSavePanel()
    panel.title = "Download \(name)"
    panel.prompt = "Download"
    panel.nameFieldStringValue = pack ? "\(name).tar" : name
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    panel.begin { answer in
        guard answer == .OK, let url = panel.url else { return }
        model.send(.file(action: .download(path: path, pack: pack, to: url.path(percentEncoded: false))))
    }
}

private struct FolderBar: View {
    let files: FilesPanel
    let selected: Entry?
    @Environment(Model.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Button("Go to the parent folder", systemImage: "arrow.up") { go(files.parent) }
                .keyboardShortcut(.upArrow)
                .disabled(files.path == "/")
                .help("Go to the parent folder")
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(crumbs, id: \.path) { crumb in
                        if crumb.path != "/" && crumb.path != crumbs[safe: 1]?.path { Text("/").foregroundStyle(.tertiary) }
                        if crumb.path == files.path {
                            Text(crumb.name).fontWeight(.medium).padding(.horizontal, 4).accessibilityLabel("Current folder: \(crumb.path)")
                        } else {
                            Button(crumb.name) { go(crumb.path) }.padding(.horizontal, 4).accessibilityLabel("Go to \(crumb.path)")
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.trailing, for: .initialOffset)
            .id(files.path)
            if files.slow { ProgressView().controlSize(.small) }
            Button("Refresh this folder", systemImage: "arrow.clockwise") { model.send(.file(action: .reload)) }.keyboardShortcut("r").help("Refresh this folder")
            let pack = selected?.opens == true ? selected.flatMap { $0.packs(in: files) } : nil
            Button("Download", systemImage: "square.and.arrow.down") { if let selected, let pack { download(selected.path, pack: pack, model: model) } }
                .disabled(pack == nil)
                .help(selected.map { "Download \($0.printable)" } ?? "Select an item to download")
            if !files.volume { Button("Upload files to this folder", systemImage: "square.and.arrow.up", action: upload).help("Upload files to this folder") }
        }
    }

    private var crumbs: [(name: String, path: String)] {
        var found = [(name: "/", path: "/")]
        var path = ""
        for part in files.path.split(separator: "/") {
            path += "/\(part)"
            found.append((String(part), path))
        }
        return found
    }

    private func go(_ path: String) { model.send(.file(action: .go(path: path))) }

    private func upload() {
        let panel = NSOpenPanel()
        panel.title = "Upload to \(files.path)"
        panel.prompt = "Upload"
        panel.allowsMultipleSelection = true
        panel.begin { answer in
            guard answer == .OK else { return }
            model.send(.file(action: .upload(files: panel.urls.map { $0.path(percentEncoded: false) })))
        }
    }
}

private struct FileBar: View {
    let files: FilesPanel
    @Environment(Model.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Button("Back to \(files.path)", systemImage: "arrow.up") { model.send(.file(action: .close)) }.help("Back to \(files.path)")
            Text(files.file).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(files.filePath)
            Text(files.status).foregroundStyle(.secondary).fixedSize()
            Spacer()
            Button("Reload \(files.file)", systemImage: "arrow.clockwise") { model.send(.file(action: .reload)) }.keyboardShortcut("r").help("Reload \(files.file)")
            Button("Download \(files.file)", systemImage: "square.and.arrow.down") { download(files.filePath, pack: false, model: model) }.help("Download \(files.file)")
            if files.pane == .text && !files.volume {
                Button("Save") { model.send(.file(action: .save(leave: false, force: false))) }
                    .labelStyle(.titleOnly)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut("s")
                    .disabled(!files.dirty || !files.transfer.isEmpty || [.leave, .reload, .changed].contains(files.notice?.kind))
            }
        }
    }
}

private struct NoticeStrip: View {
    let notice: Notice
    @Environment(Model.self) private var model

    var body: some View {
        let bad = notice.kind == .failed || notice.kind == .changed
        Strip(text: notice.text, symbol: bad ? "exclamationmark.triangle.fill" : notice.kind == .done ? "checkmark.circle.fill" : "", bad: bad) {
            switch notice.kind {
            case .leave:
                Button("Discard") { send(.discard) }
                Button("Save") { send(.save(leave: true, force: false)) }.buttonStyle(.borderedProminent)
            case .reload: Button("Reload") { send(.reload) }
            case .changed:
                Button("Reload") { send(.reload) }
                Button("Overwrite") { send(.save(leave: false, force: true)) }
            case .replace: Button("Replace") { send(.replace) }.buttonStyle(.borderedProminent)
            case .done: if !notice.reveal.isEmpty { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: notice.reveal)]) } }
            case .failed: EmptyView()
            }
            CloseButton(label: notice.kind == .failed || notice.kind == .done ? "Dismiss" : "Cancel") { send(.dismiss) }
        }
    }

    private func send(_ action: Command.File) { model.send(.file(action: action)) }
}

extension Entry {
    var opens: Bool { kind != .other }
    var isFolder: Bool { kind == .folder || kind == .folderLink }
    func packs(in files: FilesPanel) -> Bool? { isFolder ? (files.volume ? nil : true) : false }
    var symbol: String {
        switch kind {
        case .folder: "folder.fill"
        case .folderLink: "folder"
        case .file: "doc"
        case .fileLink: "link"
        case .other: "gearshape"
        }
    }
    var printable: String { String(String.UnicodeScalarView(name.unicodeScalars.map { $0.properties.generalCategory == .control ? "·" : $0 })) }
}

private struct FolderTable: View {
    let files: FilesPanel
    @Environment(Model.self) private var model
    @Binding var selected: String?

    var body: some View {
        if !files.listed {
            if files.notice?.kind == .failed {
                Empty(title: "These files could not be read", action: "Try Again") { model.send(.file(action: .go(path: files.path))) }
            } else {
                Loading(title: "Loading files…")
            }
        } else if model.entries.isEmpty {
            Empty(title: "This folder is empty", note: files.volume ? "" : "Files you upload appear here.", symbol: "folder")
        } else {
            Table(model.entries, selection: $selected) {
                TableColumn("Name") { entry in
                    Label {
                        Text(entry.printable).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: entry.symbol).foregroundStyle(entry.kind == .folder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                    .foregroundStyle(entry.opens ? .primary : .secondary)
                }
                .width(min: 180, ideal: 360)
                TableColumn("Modified") { Text(ago($0.modified)).foregroundStyle(.secondary) }.width(min: 90, ideal: 120)
                TableColumn("Size") { entry in
                    if let size = entry.size { Text(Int64(size), format: .byteCount(style: .file)).monospacedDigit().foregroundStyle(.secondary) }
                }
                .width(min: 64, ideal: 80)
            }
            .contextMenu(forSelectionType: String.self) { paths in
                if let entry = entry(paths), entry.opens {
                    Button("Open") { open(entry) }
                    if let pack = entry.packs(in: files) { Button(pack ? "Download as Archive…" : "Download…") { download(entry.path, pack: pack, model: model) } }
                    Divider()
                    Button("Copy Path") { Pasteboard.copy(entry.path) }
                }
            } primaryAction: { paths in
                if let entry = entry(paths) { open(entry) }
            }
            .id(files.path)
        }
    }

    private func entry(_ ids: Set<String>) -> Entry? { model.entries.first { ids.contains($0.id) } }

    private func open(_ entry: Entry) {
        guard entry.opens else { return }
        model.send(.file(action: entry.isFolder ? .go(path: entry.path) : .open(path: entry.path, link: entry.kind == .fileLink)))
    }
}
