import SwiftUI

extension Section {
    var title: String {
        switch self {
        case .containers: "Containers"
        case .images: "Images"
        case .volumes: "Volumes"
        case .networks: "Networks"
        case .storage: "Disk Usage"
        }
    }

    var symbol: String {
        switch self {
        case .containers: "shippingbox"
        case .images: "square.stack.3d.up"
        case .volumes: "externaldrive"
        case .networks: "network"
        case .storage: "chart.pie"
        }
    }
}

extension Model {
    var canGoBack: Bool { screen.question == nil && (screen.open != nil || screen.project != nil || screen.image != nil || screen.files?.volume == true) }

    func goBack() {
        if let files = screen.files, files.pane != .folder { return send(.file(action: .close)) }
        send(.back)
    }
}

@MainActor enum Pasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

@MainActor func visit(_ address: String) {
    if let url = URL(string: "http://\(address)") { NSWorkspace.shared.open(url) }
}

struct StatusDot: View {
    let running: Bool

    var body: some View {
        Circle()
            .fill(running ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
            .frame(width: 8, height: 8)
            .accessibilityLabel(running ? "Running" : "Stopped")
    }
}

struct NameAndNote: View {
    let name: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).fontWeight(.medium)
            if !note.isEmpty { Text(note).font(.callout).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(name)
    }
}

struct CopyButton: View {
    let label: String
    let text: () -> String
    @State private var copied = false

    init(label: String, text: @autoclosure @escaping () -> String) {
        self.label = label
        self.text = text
    }

    var body: some View {
        Button(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc") {
            Pasteboard.copy(text())
            copied = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .contentTransition(.symbolEffect(.replace))
        .help(copied ? "Copied" : label)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

struct Empty: View {
    let title: String
    var note = ""
    var symbol = ""
    var action = ""
    var act: () -> Void = {}

    var body: some View {
        ContentUnavailableView {
            if symbol.isEmpty { Text(title).font(.title3.weight(.semibold)).foregroundStyle(.secondary) } else { Label(title, systemImage: symbol) }
        } description: {
            if !note.isEmpty { Text(note) }
        } actions: {
            if !action.isEmpty { Button(action, action: act).buttonStyle(.borderedProminent) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Loading: View {
    let title: String
    @State private var late = false

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(title).foregroundStyle(.secondary)
        }
        .opacity(late ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            late = true
        }
    }
}

struct Strip<Actions: View>: View {
    let text: String
    var symbol = ""
    var bad = false
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            if !symbol.isEmpty { Image(systemName: symbol).foregroundStyle(bad ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)) }
            Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            actions.controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(bad ? AnyShapeStyle(.red.opacity(0.1)) : AnyShapeStyle(.quinary))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}

struct CloseButton: View {
    let label: String
    let act: () -> Void

    var body: some View {
        Button(label, systemImage: "xmark", action: act).labelStyle(.iconOnly).buttonStyle(.borderless).help(label)
    }
}
