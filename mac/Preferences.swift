import SwiftUI

struct Preferences: View {
    @Environment(Model.self) private var model

    var body: some View {
        let settings = model.screen.settings
        Form {
            if let limits = settings.limits {
                SwiftUI.Section {
                    limit("CPUs", limits.cpus, "The most cores containers can use at once.", "SUPALIGHT_CPUS", from: 1, by: 1) { .cpus(count: $0) }
                    limit("Memory", limits.memory, "The most memory the engine can take from macOS and your other apps.", "SUPALIGHT_MEMORY_MIB", from: 1024, by: 1024) { .memory(mib: $0) }
                    sync(limits)
                }
                SwiftUI.Section {
                    LabeledContent {
                        Text(limits.disk)
                    } label: {
                        Text("Data disk")
                        Text(limits.diskNote)
                    }
                }
            }
            SwiftUI.Section {
                if !settings.problem.isEmpty { Label(settings.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                if let limits = settings.limits {
                    HStack(alignment: .firstTextBaseline) {
                        Text(limits.state).font(.callout).foregroundStyle(model.screen.engine.phase == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        Spacer()
                        if !limits.action.isEmpty { Button(limits.action) { model.send(.power) } }
                    }
                }
                HStack {
                    Button("Reset to Defaults") { model.send(.settings(action: .reset)) }.disabled(!settings.resettable)
                    Spacer()
                    Button("Save Changes") { model.send(.settings(action: .save)) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s")
                        .disabled(settings.limits?.changed != true)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { model.send(.settings(action: .show(on: true))) }
        .onDisappear { model.send(.settings(action: .show(on: false))) }
    }

    private func overridden(_ name: String) -> String { "Set by \(name) in the environment, which overrides the saved value." }

    @ViewBuilder private func limit(_ title: String, _ limit: Limit, _ note: String, _ name: String, from least: Int, by step: Int, pick: @escaping (Int) -> Command.Settings) -> some View {
        LabeledContent {
            if limit.fixed || limit.most <= least {
                Text(limit.text)
            } else {
                HStack {
                    Slider(value: Binding { Double(limit.value) } set: {
                        let chosen = min(Int(($0 / Double(step)).rounded()) * step, limit.most)
                        if chosen != limit.value { model.send(.settings(action: pick(chosen))) }
                    }, in: Double(least)...Double(limit.most)) { Text(title) }
                        .labelsHidden()
                        .frame(width: 150)
                        .accessibilityValue(limit.text)
                    Text(limit.text).monospacedDigit().frame(width: 84, alignment: .trailing)
                }
            }
        } label: {
            Text(title)
            Text(limit.fixed ? overridden(name) : note)
        }
    }

    private func sync(_ limits: Limits) -> some View {
        LabeledContent {
            if limits.syncFixed {
                Text(limits.full ? "Full" : "Standard")
            } else {
                Picker("Disk sync", selection: Binding { limits.full } set: { model.send(.settings(action: .sync(mode: $0 ? "full" : "fsync"))) }) {
                    Text("Standard").tag(false)
                    Text("Full").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        } label: {
            Text("Disk sync")
            Text(limits.syncFixed ? overridden("SUPALIGHT_DISK_SYNC") : "Full also flushes the drive’s own cache. Writes are slower but safer if the Mac loses power.")
        }
    }
}
