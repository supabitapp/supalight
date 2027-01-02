import SwiftUI

struct TerminalPane: View {
    private let session: TerminalSession

    init(session: TerminalSession) { self.session = session }

    var body: some View {
        TerminalSurface(session: session)
            .id(ObjectIdentifier(session))
            .overlay(alignment: .topTrailing) {
                if session.find.isShown {
                    TerminalFindBar(find: session.find).padding(12)
                }
            }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> TerminalScrollView { TerminalScrollView(session) }

    func updateNSView(_ view: TerminalScrollView, context: Context) {}
}

private struct TerminalFindBar: View {
    @Bindable var find: TerminalFind
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find", text: $find.needle)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .frame(width: 160)
                .onKeyPress(.return, phases: .down) { press in
                    press.modifiers.contains(.shift) ? find.selectNewer() : find.selectOlder()
                    return .handled
                }
            Text(find.summary)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 72, alignment: .trailing)
            ControlGroup {
                Button("Find Next", systemImage: "chevron.up", action: find.selectOlder)
                    .help("Next match, toward older output")
                Button("Find Previous", systemImage: "chevron.down", action: find.selectNewer)
                    .help("Previous match, toward newer output")
            }
            .disabled(find.count == 0)
            .fixedSize()
            Button("Close", systemImage: "xmark", action: find.hide)
                .buttonStyle(.borderless)
                .help("Close the find bar")
        }
        .labelStyle(.iconOnly)
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .onExitCommand(perform: find.hide)
        .onAppear { isFocused = true }
        .onChange(of: isFocused) { find.isFocused = isFocused }
        .onChange(of: find.focusRequests) { isFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find in terminal")
    }
}
