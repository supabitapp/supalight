import SwiftUI

struct NetworkList: View {
    @Environment(Model.self) private var model

    var body: some View {
        let networks = model.screen.networks
        let shown = networks.rows.filter(\.shown)
        Group {
            switch networks.load {
            case .waiting: Loading(title: "Loading networks…")
            case .failed: Empty(title: "Networks are not available", note: "Docker did not return its networks.", symbol: "network", action: "Try Again") { model.send(.reload) }
            case .ready:
                VStack(spacing: 0) {
                    NewNetwork(networks: networks)
                    Divider()
                    if shown.isEmpty {
                        NoMatches(fields: "name, project, driver, subnet or ID")
                    } else {
                        List {
                            ForEach(shown) { network in
                                NetworkRow(network: network, detail: networks.detail?.id == network.id ? networks.detail : nil)
                            }
                        }
                        .listStyle(.inset)
                        .alternatingRowBackgrounds(.disabled)
                    }
                }
            }
        }
        .navigationTitle(Section.networks.title)
        .modifier(Searching(prompt: "Search networks"))
        .toolbar {
            Button("Refresh networks", systemImage: "arrow.clockwise") { model.send(.reload) }.keyboardShortcut("r").help("Refresh networks")
        }
    }
}

struct NewNetwork: View {
    let networks: Networks
    @Environment(Model.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("New network name", text: name).textFieldStyle(.roundedBorder).onSubmit(create)
                Button("Create Network", action: create).disabled(!networks.ready)
            }
            if networks.wrong {
                Label(networks.hint, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red).font(.callout)
            } else {
                Text(networks.hint).foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var name: Binding<String> {
        Binding { networks.name } set: { if $0 != networks.name { model.send(.input(field: .network, text: $0)) } }
    }

    private func create() { if networks.ready { model.send(.addNetwork) } }
}

struct NetworkRow: View {
    let network: Network
    let detail: NetworkDetail?
    @Environment(Model.self) private var model

    var body: some View {
        DisclosureGroup(isExpanded: open) {
            if let detail { NetworkFacts(network: network, detail: detail) }
        } label: {
            HStack {
                NameAndNote(name: network.name, note: network.note)
                Spacer()
                if network.free {
                    let label = "Delete \(network.name)"
                    Button(label, systemImage: "trash") { ask() }.labelStyle(.iconOnly).buttonStyle(.borderless).help(label)
                } else {
                    Text(network.hold).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
            .contentShape(.rect)
            .onTapGesture { model.send(.inspectNetwork(id: network.id)) }
            .contextMenu {
                Button("Copy Name") { Pasteboard.copy(network.name) }
                Button("Copy ID") { Pasteboard.copy(network.id) }
                Divider()
                Button("Delete…", role: .destructive) { ask() }.disabled(!network.free)
            }
        }
    }

    private var open: Binding<Bool> {
        Binding { detail != nil } set: { if $0 != (detail != nil) { model.send(.inspectNetwork(id: network.id)) } }
    }

    private func ask() { model.send(.ask(target: .network(id: network.id, name: network.name))) }
}

struct NetworkFacts: View {
    let network: Network
    let detail: NetworkDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Connected containers").fontWeight(.medium)
                Spacer()
                Text(detail.checked).foregroundStyle(.secondary)
            }
            switch detail.load {
            case .waiting: Text("Loading containers…").foregroundStyle(.secondary)
            case .failed: Text("Could not load the containers. Refresh to try again.").foregroundStyle(.secondary)
            case .ready:
                if detail.members.isEmpty { Text("No running container uses this network.").foregroundStyle(.secondary) }
                ForEach(detail.members) { member in
                    HStack(spacing: 8) {
                        StatusDot(running: true)
                        Text(member.name).help(member.name)
                        Spacer()
                        if !member.address.isEmpty {
                            Text(member.address).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
                            CopyButton(label: "Copy address of \(member.name)", text: member.address)
                        }
                    }
                }
            }
            Divider().padding(.vertical, 2)
            ForEach(detail.facts.indices, id: \.self) { index in
                let fact = detail.facts[index]
                HStack {
                    Text(fact.label).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
                    Text(fact.text).monospaced().textSelection(.enabled)
                    Spacer()
                    CopyButton(label: "Copy \(fact.label.lowercased())", text: fact.text)
                }
            }
            Text(network.reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
        }
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.vertical, 8)
        .padding(.trailing, 4)
    }
}
