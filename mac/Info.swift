import SwiftUI

struct Info: View {
    let panel: InfoPanel

    var body: some View {
        switch panel.load {
        case .waiting: Loading(title: "Loading details…")
        case .failed: Empty(title: "Details are not available", note: panel.reason)
        case .ready: Facts(sections: panel.sections)
        }
    }
}

struct Facts: View {
    let sections: [InfoSection]

    var body: some View {
        Form {
            ForEach(sections, id: \.title) { FactSection(section: $0) }
        }
        .formStyle(.grouped)
    }
}

struct FactSection: View {
    let section: InfoSection
    @State private var revealed: Set<Int> = []

    var body: some View {
        let secrets = Set(section.rows.indices.filter { section.rows[$0].kind == .secret })
        SwiftUI.Section {
            if section.rows.isEmpty { Text(section.none).foregroundStyle(.secondary) }
            ForEach(section.rows.indices, id: \.self) { index in
                FactRow(row: section.rows[index], shown: Binding { revealed.contains(index) } set: { if $0 { revealed.insert(index) } else { revealed.remove(index) } })
            }
        } header: {
            HStack {
                Text(section.title)
                Spacer()
                if !secrets.isEmpty {
                    let all = secrets.isSubset(of: revealed)
                    Button(all ? "Hide All" : "Show All") { revealed = all ? [] : secrets }.buttonStyle(.borderless).font(.callout)
                }
            }
        }
    }
}

struct FactRow: View {
    let row: InfoRow
    @Binding var shown: Bool

    var body: some View {
        LabeledContent {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                value.multilineTextAlignment(.trailing).textSelection(.enabled)
                if row.kind == .secret {
                    let label = shown ? "Hide \(row.label)" : "Show \(row.label)"
                    Button(label, systemImage: shown ? "eye.slash" : "eye") { shown.toggle() }.labelStyle(.iconOnly).buttonStyle(.borderless).help(label)
                }
                if let text = row.copy { CopyButton(label: "Copy \(row.label)", text: text) }
            }
        } label: {
            Text(row.label).lineLimit(1).truncationMode(.middle).help(row.label)
        }
    }

    @ViewBuilder private var value: some View {
        switch row.kind {
        case .text: Text(row.text).foregroundStyle(.primary)
        case .quiet: Text(row.text).foregroundStyle(.secondary)
        case .bad: Label(row.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .note: Text(row.text).foregroundStyle(.primary)
        case .code: code
        case .secret: if shown { code } else { Text("••••••••").foregroundStyle(.secondary).accessibilityLabel("Hidden") }
        case .link: Button(row.text) { visit(row.text) }.buttonStyle(.link).help("Open http://\(row.text)")
        }
    }

    private var code: some View {
        Text(row.text).font(.callout.monospaced()).foregroundStyle(.primary).lineLimit(4).truncationMode(.middle).help(row.text)
    }
}
