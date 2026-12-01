import HerdrKit
import SwiftUI

/// Command-palette style search over agents, terminals, and spaces across all devices (⌘K).
struct SearchSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var fieldFocused: Bool
    /// The keyboard to put back when the sheet closes (Force Keyboard).
    @State private var keyboardToRestore: String?

    enum Result: Identifiable {
        case agent(AppModel.AgentEntry)
        case terminal(AppModel.TerminalEntry)
        case space(AppModel.SpaceEntry)

        var id: String {
            switch self {
            case .agent(let entry): return "agent-\(entry.id)"
            case .terminal(let entry): return "terminal-\(entry.id)"
            case .space(let entry): return "space-\(entry.id)"
            }
        }
    }

    private func computeResults() -> [Result] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let agents = model.devices.flatMap { device in
            model.session(device.id).agents.map { model.agentEntry(device: device, agent: $0) }
        }.filter { entry in
            q.isEmpty || entry.title.lowercased().contains(q)
        }
        let spaces = model.devices.flatMap { device in
            model.session(device.id).workspaces.map { AppModel.SpaceEntry(device: device, workspace: $0) }
        }.filter { entry in
            q.isEmpty || entry.workspace.label.lowercased().contains(q)
        }
        let terminals = model.devices.flatMap { model.terminalEntries(for: $0) }.filter { entry in
            q.isEmpty || entry.title.lowercased().contains(q)
        }
        // Sidebar follows herdr tab order so drag-reorder sticks. ⌘K lists
        // agents by recency: the one opened or changed last comes first.
        let ranked = model.agentsByRecency(agents)
        return ranked.map(Result.agent) + terminals.map(Result.terminal) + spaces.map(Result.space)
    }

    var body: some View {
        // Once per render: the filter walks every device, and the key handlers
        // and rows below all read the same list.
        let results = computeResults()
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textTertiary)
                TextField("Search agents, terminals, and spaces…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($fieldFocused)
                    .onSubmit {
                        if results.indices.contains(highlighted) { choose(results[highlighted]) }
                    }
                    .onKeyPress(.downArrow) {
                        highlighted = min(highlighted + 1, max(results.count - 1, 0))
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        highlighted = max(highlighted - 1, 0)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        dismiss()
                        return .handled
                    }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            if results.isEmpty {
                Text("No matches")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                                row(result, isHighlighted: index == highlighted)
                                    .onTapGesture { choose(result) }
                                    .onHover { if $0 { highlighted = index } }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 320)
                    // anchor: nil moves the minimum to reveal the row — a no-op when it
                    // is already visible, so hovering never yanks the scroll position.
                    .onChange(of: highlighted) { _, index in
                        guard results.indices.contains(index) else { return }
                        proxy.scrollTo(results[index].id, anchor: nil)
                    }
                    // Reopening ⌘K starts at the top even if the sheet was left
                    // scrolled to the bottom.
                    .onAppear {
                        if let first = results.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)

            HStack(spacing: 12) {
                KeyHint(key: "↑↓", label: "navigate")
                KeyHint(key: "↩", label: "open")
                Spacer()
                KeyHint(key: "esc", label: "cancel")
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
        }
        .frame(width: 440)
        .onAppear {
            fieldFocused = true
            keyboardToRestore = SearchKeyboard.engage()
        }
        .onDisappear {
            SearchKeyboard.release(keyboardToRestore)
            keyboardToRestore = nil
        }
        .onChange(of: query) { _, _ in highlighted = 0 }
    }

    @ViewBuilder
    private func row(_ result: Result, isHighlighted: Bool) -> some View {
        HStack(spacing: 9) {
            switch result {
            case .agent(let entry):
                PaneRowLabel(model: model, entry: .agent(entry))
            case .terminal(let entry):
                PaneRowLabel(model: model, entry: .terminal(entry))
            case .space(let entry):
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 16)
                Text(entry.workspace.label)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                RowTrailing(
                    model: model,
                    text: String(localized: "Space · \(model.agentCount(in: entry)) agents"),
                    device: entry.device
                )
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isHighlighted ? AnyShapeStyle(Theme.itemWashSelected) : AnyShapeStyle(.clear))
        )
        .contentShape(Rectangle())
    }

    private func choose(_ result: Result) {
        switch result {
        case .agent(let entry):
            model.reveal(entry.ref)
        case .terminal(let entry):
            model.reveal(entry.ref)
        case .space(let entry):
            if let filter = model.deviceFilter, filter != entry.device.id {
                model.setDeviceFilter(nil)
            }
            model.selectSpace(entry.ref)
        }
        dismiss()
    }
}
