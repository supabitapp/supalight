import SwiftUI

struct Storage: View {
    let disk: Disk
    @Environment(Model.self) private var model

    var body: some View {
        Group {
            if disk.measured {
                Form {
                    SwiftUI.Section {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(disk.total).font(.title.weight(.semibold)).monospacedDigit()
                                Text("used by Docker").foregroundStyle(.secondary)
                            }
                            DiskBar(parts: disk.parts)
                        }
                        .padding(.vertical, 4)
                        ForEach(disk.parts) { part in
                            if let section = part.section {
                                Button { model.send(.show(section: section)) } label: { DiskRow(part: part) }.buttonStyle(.plain)
                            } else {
                                DiskRow(part: part)
                            }
                        }
                    }
                    SwiftUI.Section {
                        cleanup("Dangling images", "Remove…", disk.images, cache: false)
                        cleanup("Build cache", "Clean…", disk.cache, cache: true)
                    } header: {
                        HStack {
                            Text("Clean up")
                            Spacer()
                            Text(disk.result).font(.callout).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("Container sizes leave out volumes. Build cache leaves out layers shared with images. Cleanup never deletes volumes.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .formStyle(.grouped)
            } else if disk.measuring {
                Loading(title: "Measuring disk usage…")
            } else {
                Empty(title: "Disk usage is not available", note: "Docker did not return a measurement. Large volumes may take a while to measure.", symbol: "chart.pie", action: "Measure Again") { model.send(.reload) }
            }
        }
        .navigationTitle(Section.storage.title)
        .navigationSubtitle(disk.note)
        .toolbar {
            Button("Measure again", systemImage: "arrow.clockwise") { model.send(.reload) }.keyboardShortcut("r").disabled(disk.measuring).help("Measure again")
        }
    }

    private func cleanup(_ title: String, _ action: String, _ part: Cleanup, cache: Bool) -> some View {
        LabeledContent {
            Button(action) { model.send(.ask(target: .prune(cache: cache))) }.disabled(!part.ready)
        } label: {
            Text(title)
            Text(part.running ? "Cleaning…" : part.note)
        }
    }
}

extension DiskPart {
    var color: Color {
        switch section {
        case .images: .blue
        case .containers: .orange
        case .volumes: .mint
        default: .yellow
        }
    }
}

struct DiskBar: View {
    let parts: [DiskPart]

    var body: some View {
        let used = parts.filter { $0.size > 0 }
        GeometryReader { space in
            let gap: CGFloat = 2
            let least: CGFloat = 4
            let total = Double(used.reduce(0) { $0 + $1.size })
            let spare = max(space.size.width - gap * CGFloat(used.count - 1) - least * CGFloat(used.count), 0)
            HStack(spacing: gap) {
                if used.isEmpty { Rectangle().fill(.quaternary) }
                ForEach(used) { part in Rectangle().fill(part.color).frame(width: least + spare * Double(part.size) / total) }
            }
        }
        .frame(height: 12)
        .clipShape(.capsule)
        .accessibilityElement()
        .accessibilityLabel(used.isEmpty ? "No disk space used" : used.map { "\($0.label) \($0.share)" }.joined(separator: ", "))
    }
}

struct DiskRow: View {
    let part: DiskPart

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3).fill(part.color).frame(width: 10, height: 10)
            NameAndNote(name: part.label, note: part.note)
            Spacer()
            Text(part.text)
            Text(part.share).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).opacity(part.section == nil ? 0 : 1)
        }
        .monospacedDigit()
        .contentShape(.rect)
    }
}
