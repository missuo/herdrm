import Foundation
import HerdrKit
import SwiftUI

enum ConnectionState: Equatable {
    case idle
    case connecting
    case connected(version: String)
    case failed(String)
}

/// Agent kinds offered by the picker. Local manifests are filtered through the
/// login-shell search PATH; remote manifests stay server-owned.
enum AgentCatalogState: Equatable {
    case loading
    case loaded(kinds: [String], paths: [String: String] = [:])
    case failed(String)

    var kinds: [String] {
        guard case .loaded(let kinds, _) = self else { return [] }
        return kinds
    }

    var paths: [String: String] {
        guard case .loaded(_, let paths) = self else { return [:] }
        return paths
    }
}

/// Global pane identity: pane ids like "w1:p1" collide across devices.
struct PaneRef: Hashable {
    let deviceID: UUID
    let paneID: String
}

struct SpaceRef: Hashable {
    let deviceID: UUID
    let workspaceID: String
}

/// Global tab identity, like `PaneRef` for panes.
struct TabRef: Hashable {
    let deviceID: UUID
    let tabID: String
}

/// Live state for one device's herdr session.
struct DeviceSessionState {
    var connection: ConnectionState = .idle
    var agents: [AgentInfo] = []
    var workspaces: [WorkspaceInfo] = []
    var tabs: [TabInfo] = []
    var panes: [PaneInfo] = []
    var agentCatalog: AgentCatalogState = .loading
    var attachmentCapabilities = AgentAttachmentCapabilityRegistry()
    /// The agent row's context menu, grouped per plugin. Empty until loaded,
    /// or when the device runs no plugin with actions.
    var pluginActions: [PluginActionGroup] = []
    /// grazr's accounts, for the menu's Switch to Account list. Nil until
    /// read, or when the device runs no grazr.
    var grazrReport: GrazrReport?
    /// The device runs grazr (its plugin is installed), read with the plugin
    /// actions. Gates the automatic model switch.
    var usesGrazr = false
}

struct SSHAuthenticationRequest: Identifiable {
    let deviceID: UUID
    let target: String

    var id: UUID { deviceID }
}

/// vertical = panes side by side with a vertical divider (iTerm2's convention).
enum SplitAxis { case vertical, horizontal }

/// Identifies one of the two panes in the local-shell split. Used for focus tracking and
/// keyboard-driven resize.
enum SplitSide { case agent, shell }

/// A standalone local or SSH shell shown as its own sidebar entry — app-owned,
/// outside any herdr space (unlike the persistent herdr terminals under
/// TERMINALS) and not the local-shell split.
struct ShellSession: Identifiable, Equatable {
    let id: UUID
    var title: String
    let device: Device
}

/// Per-kind CLI path overrides persisted in user defaults. Empty means automatic
/// lookup on the login-shell search PATH. Invalid paths hide that kind until
/// the user fixes or clears the field — they never silently fall back.
enum AgentBinaryOverrides {
    static let defaultsKey = "agent.binaryOverrides"

    static func load(defaults: UserDefaults = .standard) -> [String: String] {
        (defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:])
            .reduce(into: [:]) { result, entry in
                let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { result[entry.key] = value }
            }
    }

    static func save(_ overrides: [String: String], defaults: UserDefaults = .standard) {
        let trimmed = overrides.reduce(into: [String: String]()) { result, entry in
            let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[entry.key] = value }
        }
        if trimmed.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(trimmed, forKey: defaultsKey)
        }
    }
}

/// Per-kind default launch arguments, as shell-style strings. A stored key —
/// even an empty string — is user-owned; a missing key follows YOLO mode
/// (the kind's YOLO flags when on, nothing when off).
enum AgentLaunchArgsStore {
    static let defaultsKey = "agent.launchArgs"
    /// Kept from the old per-sheet "Bypass permissions" toggle so existing
    /// users keep their choice.
    static let yoloModeKey = "agent.bypassDefault"

    static func stored(defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    static func yoloMode(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: yoloModeKey) as? Bool ?? true
    }

    static func resolved(for kind: String, defaults: UserDefaults = .standard) -> String {
        if let value = stored(defaults: defaults)[kind] { return value }
        guard yoloMode(defaults: defaults) else { return "" }
        return AgentLaunchArguments.yoloArguments(for: kind) ?? ""
    }

    static func save(_ value: String, for kind: String, defaults: UserDefaults = .standard) {
        var all = stored(defaults: defaults)
        all[kind] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(all, forKey: defaultsKey)
    }

    static func reset(_ kind: String, defaults: UserDefaults = .standard) {
        var all = stored(defaults: defaults)
        all.removeValue(forKey: kind)
        defaults.set(all, forKey: defaultsKey)
    }

    /// Flips YOLO mode and pre-fills (or strips) the YOLO flags in every
    /// customized kind, so their other arguments survive the switch.
    static func setYoloMode(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: yoloModeKey)
        let updated = stored(defaults: defaults).reduce(into: [String: String]()) { result, entry in
            result[entry.key] = AgentLaunchArguments.setYolo(enabled, in: entry.value, kind: entry.key)
        }
        defaults.set(updated, forKey: defaultsKey)
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [Device]
    /// All devices stay connected in parallel; this only filters the sidebar.
    @Published var deviceFilter: UUID? {
        didSet {
            // Persisted so a relaunch restores the last selection (nil = All
            // Devices, which removes the key). Every reset path — removing the
            // filtered device, a notification jump to another device — goes
            // through this property, so the stored value can never go stale.
            UserDefaults.standard.set(deviceFilter?.uuidString, forKey: Self.deviceFilterKey)
        }
    }
    private static let deviceFilterKey = "device.filter"
    @Published var sessions: [UUID: DeviceSessionState] = [:] {
        didSet { synchronizeConversationHistory() }
    }
    let conversationHistory = ConversationHistoryController()
    /// Claude transcripts HerdrM reads itself; one reader per open conversation.
    private let claudeTranscripts = ClaudeTranscriptStore()
    private var isConversationHistoryVisible = false
    @Published private(set) var conversationCanReturnToLive = false
    /// The last jump paged the agent's own history (fullscreen Claude), not herdr's.
    private var conversationScrolledApp = false
    private let conversationViewportMutations = ConversationViewportMutationLane()
    private var conversationNavigationPane: PaneRef?
    private var conversationNavigationSessionID: String?
    private var conversationLastVisible = false
    private var conversationResumeNeedsLatest = false
    @Published var selectedSpace: SpaceRef?
    /// Explicit navigation can reveal a pane's row even when it is selected.
    /// Terminal input focus and status refreshes never increment this.
    @Published private(set) var sidebarRevealGeneration = 0
    /// Sidebar selection and terminal input focus preserve the list's position.
    @Published private(set) var sidebarSelectionGeneration = 0
    @Published var selectedPane: PaneRef? {
        didSet {
            // Refreshes can change selection in a background or covered window.
            // Only a visible result or an explicit navigation action is read.
            markVisibleAgentRead()
            if selectedPane != oldValue {
                // Release the previous terminal during the selection event. The
                // first attach can take time to mount; it must not leave input
                // going to the agent we just left.
                AttachViewRegistry.select(selectedAttachedEntry?.id)
            }
            noteVisibleAttachSessions()
            if selectedPane != oldValue { widenSpaceFilterToSelectedPane() }
            if let pane = selectedPane, pane != oldValue {
                recordRecentPane(pane)
                snapPaneViewportToBottom(pane)
                refreshSelectedTabLayout()
            }
            synchronizeConversationHistory()
        }
    }

    /// Selecting a pane begins at its live origin viewport. Explicit history
    /// jumps then move that viewport; their task waits for this initial snap.
    private func snapPaneViewportToBottom(_ pane: PaneRef) {
        guard let device = device(pane.deviceID) else { return }
        let service = service(for: device)
        conversationViewportMutations.submit(kind: .snap, key: "\(pane.deviceID)-\(pane.paneID)") { [weak self] in
            guard let self, self.selectedPane == pane else { return }
            do {
                try await service.scrollToBottom(paneID: pane.paneID)
                guard self.selectedPane == pane else { return }
                self.conversationCanReturnToLive = false
                if self.isClaudeHistorySelected {
                    self.conversationHistory.showLatest()
                    if self.conversationWindowIsVisible {
                        self.conversationResumeNeedsLatest = false
                        if let entry = self.selectedAttachedEntry {
                            AttachViewRegistry.view(for: entry.id)?.performBindingAction("scroll_to_bottom")
                        }
                    }
                }
            } catch { /* A disconnected source will be retried on reappearance. */ }
        }
    }

    /// Kept-alive attaches: every agent/terminal the user has opened stays
    /// mounted (hidden) so switching back preserves its scrollback and running
    /// state instead of re-attaching. Evicted when its pane closes.
    @Published var attachSessions: [AttachedEntry] = []

    /// Keeps every visible pane's attach alive so switching back preserves its content.
    /// Runs synchronously inside the `selectedPane` assignment, so the kept-alive entry
    /// is in `attachSessions` in the same update the selection lands in — a separate
    /// onAppear/onChange would leave a one-frame window with no view for the new pane.
    /// With a tab layout showing, the selected pane's neighbours get their entries here too.
    private func noteVisibleAttachSessions() {
        for ref in visiblePaneRefs {
            guard let entry = attachedEntry(for: ref),
                  !attachSessions.contains(where: { $0.id == entry.id })
            else { continue }
            attachSessions.append(entry)
        }
    }

    // MARK: - Tab layout

    /// Draw every pane of the selected tab the way the herdr TUI arranges them,
    /// instead of one pane at a time. Persisted by ContentView's `@AppStorage`;
    /// the model only mirrors it so selection logic can read it.
    @Published var showsTabLayout = true {
        didSet {
            guard showsTabLayout != oldValue else { return }
            noteVisibleAttachSessions()
            refreshSelectedTabLayout()
        }
    }
    /// Split trees fetched with `layout.export`, refreshed on `layout.updated`
    /// and after pane topology changes. Missing means single-pane mode.
    @Published var tabLayouts: [TabRef: TabLayoutDescription] = [:]
    /// Ratios of dividers being dragged, applied over the server's tree until
    /// `layout.set_split_ratio` has confirmed the drop. Scoped by tab: a path
    /// like `[]` (the root split) repeats across tabs, so a drag in flight on one
    /// tab must not shift the same-path divider of another tab the user switches to.
    @Published var splitRatioOverrides: [TabRef: [SplitPath: Double]] = [:]
    /// The latest `layout.export` / `set_split_ratio` request per tab. A response
    /// whose generation is no longer current is dropped, so a slow export can't
    /// clobber a ratio a newer drop already committed.
    private var tabLayoutFetchGen: [TabRef: Int] = [:]
    /// Finished agents the user has not opened since they flipped to `done`.
    @Published private(set) var unreadAgents: Set<AgentUnreadKey> = []
    /// New Agent's Recent list: the last launches, newest first.
    @Published private(set) var recentLaunches: [RecentAgentLaunch] = RecentAgentLaunches.load()
    /// Panes in the order they were last selected, newest first, for ⌃Tab.
    /// Kept across launches; a device's closed panes drop out when it reports.
    @Published private(set) var recentPanes: [RecentPane]
    private let recentPanesDefaults: UserDefaults
    /// The open ⌃Tab session; nil when no switch is in progress.
    @Published private(set) var paneSwitcher: RecentSwitcher<PaneRef>?
    /// The switcher panel is on screen. A quick tap switches without showing it.
    @Published var paneSwitcherShown = false

    @Published var showAddDevice = false
    @Published var showNewAgent = false
    @Published var showNewTerminal = false
    @Published var showNewSpace = false
    /// The space a New Agent / New Terminal sheet opens on when it was started
    /// from that space's menu; the sheet reads it once, then clears it.
    @Published var newItemSpace: SpaceRef?
    @Published var showSearch = false
    /// What the right pane shows. `.terminal` is the attached terminal; the other
    /// modes cover it with a view of their own.
    enum DetailMode: Equatable { case terminal, files, project }
    @Published var detailMode: DetailMode = .terminal {
        didSet {
            if detailMode != .project { projectSpaceOverride = nil }
            synchronizeConversationHistory()
            if detailMode == .terminal { markVisibleAgentRead() }
        }
    }
    /// The Space "Project…" was opened on. Kept apart from `selectedSpace`, the
    /// sidebar's filter, so opening a Project never narrows the sidebar or
    /// leaves it listing a different Space than the selected pane.
    @Published private(set) var projectSpaceOverride: SpaceRef?
    /// True while the file manager specifically is showing. Setting it is the
    /// shorthand the many "go back to the terminal" sites use.
    var isFileManagerActive: Bool {
        get { detailMode == .files }
        set { detailMode = newValue ? .files : .terminal }
    }
    /// True whenever something other than the terminal fills the right pane.
    var isDetailCovered: Bool { detailMode != .terminal }
    @Published var shellSplitAxis: SplitAxis?
    /// Set by `reveal` when a jump lands while the local-shell split is open, and consumed once the
    /// main window is key again. Only an actual jump sets it: dismissing the search with
    /// Escape never calls `reveal`, and the sidebar assigns `selectedPane` directly.
    @Published var pendingSplitAgentFocus = false
    /// The pane that currently holds the keyboard within the local-shell split. Reset to
    /// the agent side whenever the split closes so reopening it is predictable.
    @Published var activeSplitSide: SplitSide = .agent
    /// Persisted divider ratio for the local-shell split, shared with the resize commands.
    /// Deliberately not `@AppStorage`: that publishes only from inside a View, so the
    /// menu commands would write UserDefaults without ever redrawing the split.
    @Published var splitRatio: Double =
        UserDefaults.standard.object(forKey: AppModel.splitRatioKey) as? Double ?? 0.5
    {
        didSet { UserDefaults.standard.set(splitRatio, forKey: AppModel.splitRatioKey) }
    }
    static let splitRatioKey = "terminal.splitRatio"
    /// Live terminal views of the local-shell split, used by menu commands to move focus.
    /// The agent side is resolved from the attach registry by the current selection
    /// (kept-alive attach views persist across switches, so a stored ref would go
    /// stale); the shell side stays a weak ref since the split shell is a single view.
    var splitAgentView: LineBreakTerminalView? {
        selectedAttachedEntry.flatMap { AttachViewRegistry.view(for: $0.id) }
    }
    weak var splitShellView: LineBreakTerminalView?
    /// Standalone terminals. Their views stay alive while deselected —
    /// unlike agents, a local shell has no server side to reattach to.
    @Published var shellSessions: [ShellSession] = []
    @Published var selectedShellID: UUID? {
        didSet { synchronizeConversationHistory() }
    }
    /// In-window device panel (NSPopover crashes in ViewBridge on macOS 26+ betas).
    @Published var showDevicePanel = false {
        // Switching devices takes over the card; the hover details step aside.
        didSet { if showDevicePanel { setMachineStatsHover(card: false, panel: false, immediately: true) } }
    }
    /// Machine stats under the terminal: the sampler state lives in its own object so its
    /// two-second ticks don't republish the whole app model.
    let machineStats = MachineStatsModel()
    /// Per-Space project probes behind the Project detail view.
    let projects = ProjectInspectorModel()
    @Published var showMachineStats = false
    private var machineStatsHoverCard = false
    private var machineStatsHoverPanel = false
    private var machineStatsHoverTask: Task<Void, Never>?

    /// Hovering the device card shows the machine stats panel above it, after a
    /// short pause so passing over the card to click it doesn't flash it. The
    /// pointer may cross the gap into the panel; leaving both hides it.
    func setMachineStatsHover(card: Bool? = nil, panel: Bool? = nil, immediately: Bool = false) {
        if let card { machineStatsHoverCard = card }
        if let panel { machineStatsHoverPanel = panel }
        machineStatsHoverTask?.cancel()
        let wanted = (machineStatsHoverCard || machineStatsHoverPanel) && !showDevicePanel
        guard wanted != showMachineStats else { return }
        if immediately {
            showMachineStats = wanted
            return
        }
        machineStatsHoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: wanted ? 450_000_000 : 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.showMachineStats = wanted && !self.showDevicePanel
        }
    }
    @Published var deviceToEdit: Device?
    @Published var sshAuthenticationRequest: SSHAuthenticationRequest?
    @Published var spaceToRename: SpaceEntry?
    @Published var agentToRename: AgentEntry?
    @Published var terminalToRename: TerminalEntry?
    /// The device whose grazr accounts window is open.
    @Published var grazrAccountsDevice: Device?
    /// What Sync accounts across devices is doing, for the Accounts window.
    @Published var grazrSyncStatus: GrazrSyncStatus = .off
    /// Keeps every grazr device on one order and one active account.
    lazy var grazrSync = GrazrSyncCoordinator(model: self)
    /// Agent usage behind the sidebar's opt-in usage row, in its own object
    /// like `machineStats`, so a reading re-renders only the row. A `var`
    /// so tests can hand in a model whose store runs no real commands;
    /// set it before the sidebar mounts.
    var usage = UsageModel()
    /// The install's tailcat client public key ("nodekey:…") for hosts' allow
    /// lists. Loaded on demand, so users without tailcat devices never create one.
    @Published var tailcatClientPublicKey: String?
    /// Transient action failures: shown as an alert, never by tearing down sessions.
    @Published var actionError: String?

    /// A pending destructive close, confirmed via alert before running.
    struct CloseRequest {
        let title: String
        let message: String
        let perform: () -> Void
    }
    @Published var closeRequest: CloseRequest?

    /// New Agent on a host with no room left (`HostCapacity.Level.critical`): the
    /// alert names the reasons and starts the agent only if asked to.
    struct CapacityWarning {
        let title: String
        let message: String
        let proceed: () -> Void
    }
    @Published var capacityWarning: CapacityWarning?

    private let store: DeviceStore
    private var services: [UUID: HerdrService] = [:]
    private var sessionTasks: [UUID: Task<Void, Never>] = [:]
    private var refreshDebounces: [UUID: Task<Void, Never>] = [:]
    private var refreshDebounceTokens: [UUID: UUID] = [:]
    private var refreshDebouncePending: Set<UUID> = []
    /// Consecutive failed snapshots per device, for the retry backoff.
    private var refreshFailures: [UUID: Int] = [:]
    private var snapshotRefreshTasks: [UUID: Task<Bool, Never>] = [:]
    private var snapshotRefreshTokens: [UUID: UUID] = [:]
    private var refreshRequested: Set<UUID> = []
    private var statusGenerations: [UUID: UInt64] = [:]
    private var previousStatuses: [UUID: [String: AgentStatus]] = [:]
    // Reconnects and relaunches keep this history: restoring an old done state
    // is not a new completion. New sequences still arrive while we are offline.
    private var completionTrackers: [UUID: AgentCompletionTracker] = [:]
    private let attentionDefaults: UserDefaults
    private var savedAttention: AgentAttentionState
    /// Claude panes already checked for the usage-credits dialog during their
    /// current blocked spell, per device. A pane leaves when it stops being
    /// blocked, so a later spell is checked again.
    private var modelSwitchChecked: [UUID: Set<String>] = [:]

    init(recentPanesDefaults: UserDefaults = .standard, attentionDefaults: UserDefaults = .standard,
         sidebarDefaults: UserDefaults = .standard, deviceStore: DeviceStore = DeviceStore()) {
        store = deviceStore
        self.attentionDefaults = attentionDefaults
        self.sidebarDefaults = sidebarDefaults
        pinnedAgents = Set(sidebarDefaults.stringArray(forKey: Self.pinnedAgentsKey) ?? [])
        agentActivity = AgentActivity.load(from: sidebarDefaults)
        let attention = AgentAttentionState.load(from: attentionDefaults)
        savedAttention = attention
        unreadAgents = attention.unread
        completionTrackers = attention.trackers
        self.recentPanesDefaults = recentPanesDefaults
        recentPanes = RecentPanes.load(from: recentPanesDefaults)
        let loaded = deviceStore.load()
        devices = loaded
        // Restore the device filter only if that device still exists;
        // otherwise fall back to All Devices.
        if let raw = UserDefaults.standard.string(forKey: Self.deviceFilterKey),
           let id = UUID(uuidString: raw),
           loaded.contains(where: { $0.id == id }) {
            deviceFilter = id
        }
    }

    // MARK: - Derived state

    func device(_ id: UUID) -> Device? {
        devices.first { $0.id == id }
    }

    /// What the Project view probes for a Space: every pane directory in it, the focused one first.
    /// The Space the Project pane shows: the sidebar's Space filter, else the Space of the
    /// selected pane, so Project works with no filter set.
    var projectSpace: SpaceRef? {
        if let projectSpaceOverride { return projectSpaceOverride }
        if let selectedSpace { return selectedSpace }
        guard let selected = selectedPane else { return nil }
        let state = session(selected.deviceID)
        let workspace = state.agents.first { $0.paneID == selected.paneID }?.workspaceID
            ?? state.panes.first { $0.paneID == selected.paneID }?.workspaceID
        return workspace.map { SpaceRef(deviceID: selected.deviceID, workspaceID: $0) }
    }

    func projectContext(for space: SpaceRef) -> ProjectContext? {
        guard let device = device(space.deviceID) else { return nil }
        let state = session(space.deviceID)
        guard let label = state.workspaces.first(where: { $0.workspaceID == space.workspaceID })?.label else { return nil }
        let agents = state.agents.filter { $0.workspaceID == space.workspaceID }
        let panes = state.panes.filter { $0.workspaceID == space.workspaceID }
        var focused: String?
        if let selected = selectedPane, selected.deviceID == space.deviceID {
            focused = agents.first { $0.paneID == selected.paneID }?.cwd ?? panes.first { $0.paneID == selected.paneID }?.cwd
        }
        if focused?.isEmpty != false { focused = agents.first { $0.focused == true }?.cwd }
        if focused?.isEmpty == true { focused = nil }
        var cwds: [String] = []
        for cwd in [focused] + agents.map(\.cwd) + panes.map(\.cwd) {
            if let cwd, !cwd.isEmpty, !cwds.contains(cwd) { cwds.append(cwd) }
        }
        return ProjectContext(device: device, workspaceLabel: label, cwds: cwds, focusedCwd: focused)
    }

    func session(_ id: UUID) -> DeviceSessionState {
        sessions[id] ?? DeviceSessionState()
    }

    /// The herdr version the device's server reported on its last successful
    /// ping; the terminal attach uses it to pick a protocol-matching CLI binary.
    func serverVersion(deviceID: UUID) -> String? {
        if case .connected(let version) = session(deviceID).connection { return version }
        return nil
    }

    /// Resolved from the live agent list, not the kept-alive attach entry: an
    /// agent started here is attached before herdr has detected its kind, and
    /// that entry's snapshot would keep it kindless (plain-text paste) forever.
    /// The live record wins even while its kind is nil, so an agent restarted
    /// in the same pane does not inherit the previous agent's paste policy.
    func attachmentCapabilities(for entry: AgentEntry) -> AgentAttachmentCapabilities? {
        let session = session(entry.device.id)
        let agentKind = session.agents.first { $0.paneID == entry.agent.paneID }?.agentKindRaw
        return session.attachmentCapabilities.capabilities(for: agentKind)
    }

    var filteredDevice: Device? {
        deviceFilter.flatMap(device)
    }

    private var devicesInScope: [Device] {
        if let filtered = filteredDevice { return [filtered] }
        return devices
    }

    /// Aggregate connection state for the current scope (footer dot, hints).
    var connection: ConnectionState {
        let states = devicesInScope.map { session($0.id).connection }
        if let failed = states.first(where: { if case .failed = $0 { return true }; return false }) {
            return failed
        }
        if states.contains(.connecting) { return .connecting }
        if !states.isEmpty, states.allSatisfy({ if case .connected = $0 { return true }; return false }) {
            return .connected(version: "")
        }
        return states.isEmpty ? .idle : .connecting
    }

    struct AgentEntry: Identifiable {
        let device: Device
        let agent: AgentInfo
        let tabLabel: String?

        var id: String { "\(device.id.uuidString)-\(agent.paneID)" }
        var ref: PaneRef { PaneRef(deviceID: device.id, paneID: agent.paneID) }
        var title: String { agent.title(tabLabel: tabLabel) }
    }

    func agentEntry(device: Device, agent: AgentInfo) -> AgentEntry {
        AgentEntry(
            device: device,
            agent: agent,
            tabLabel: session(device.id).tabs.first { $0.tabID == agent.tabID }?.customLabel
        )
    }

    struct TerminalEntry: Identifiable {
        let device: Device
        let pane: PaneInfo
        let tab: TabInfo?
        let terminalID: String

        var id: String { "\(device.id.uuidString)-\(pane.paneID)" }
        var ref: PaneRef { PaneRef(deviceID: device.id, paneID: pane.paneID) }
        var tabID: String? { pane.tabID ?? tab?.tabID }

        var title: String {
            // User tab labels must win or `tab.rename` is invisible behind OSC.
            if let label = tab?.customLabel {
                return label
            }
            if let terminalTitle = pane.terminalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !terminalTitle.isEmpty {
                return terminalTitle
            }
            if let cwd = pane.cwd, !cwd.isEmpty {
                let basename = URL(fileURLWithPath: cwd).lastPathComponent
                if !basename.isEmpty { return basename }
            }
            return String(localized: "Terminal")
        }
    }

    enum AttachedEntry: Identifiable {
        case agent(AgentEntry)
        case terminal(TerminalEntry)

        var id: String {
            switch self {
            case .agent(let entry): return "agent-\(entry.id)"
            case .terminal(let entry): return "terminal-\(entry.id)"
            }
        }

        var device: Device {
            switch self {
            case .agent(let entry): return entry.device
            case .terminal(let entry): return entry.device
            }
        }

        var ref: PaneRef {
            switch self {
            case .agent(let entry): return entry.ref
            case .terminal(let entry): return entry.ref
            }
        }

        var workspaceID: String {
            switch self {
            case .agent(let entry): return entry.agent.workspaceID
            case .terminal(let entry): return entry.pane.workspaceID
            }
        }

        var attachTarget: TerminalAttachTarget {
            switch self {
            case .agent(let entry): return .agent(paneID: entry.agent.paneID)
            case .terminal(let entry): return .terminal(terminalID: entry.terminalID)
            }
        }

    }

    /// The pane's working directory as the latest snapshot has it, for
    /// resolving relative file paths printed in it. Read from the live session
    /// state, not the kept-alive attach entry: that entry is a value captured
    /// when the pane was first shown, and a `cd` since then would be missed.
    func workingDirectory(for ref: PaneRef) -> String? {
        let state = session(ref.deviceID)
        if let agent = state.agents.first(where: { $0.paneID == ref.paneID }) { return agent.cwd }
        return state.panes.first(where: { $0.paneID == ref.paneID })?.cwd
    }

    struct SpaceEntry: Identifiable {
        let device: Device
        let workspace: WorkspaceInfo
        /// A linked git worktree listed under its repository's main checkout.
        var indented = false

        var id: String { "\(device.id.uuidString)-\(workspace.workspaceID)" }
        var ref: SpaceRef { SpaceRef(deviceID: device.id, workspaceID: workspace.workspaceID) }
    }

    /// Each device's spaces in sidebar order: herdr's, with a repository's
    /// worktrees under its main checkout the way herdr's sidebar groups them.
    var visibleSpaces: [SpaceEntry] {
        devicesInScope.flatMap { device in
            let workspaces = session(device.id).workspaces
            return WorktreeGroups.entries(workspaces).map {
                SpaceEntry(device: device, workspace: workspaces[$0.index], indented: $0.indented)
            }
        }
    }

    /// Agents across the scope, filtered by selected space, in herdr tab order
    /// (device → workspace → snapshot array) so sidebar drag matches the TUI.
    var visibleAgents: [AgentEntry] {
        var entries = devicesInScope.flatMap { device in
            session(device.id).agents.map { agentEntry(device: device, agent: $0) }
        }
        if let space = selectedSpace {
            entries = entries.filter {
                $0.device.id == space.deviceID && $0.agent.workspaceID == space.workspaceID
            }
        }
        let deviceRank = Dictionary(uniqueKeysWithValues: devicesInScope.enumerated().map { ($1.id, $0) })
        return entries.sorted { lhs, rhs in
            let d0 = deviceRank[lhs.device.id] ?? Int.max
            let d1 = deviceRank[rhs.device.id] ?? Int.max
            if d0 != d1 { return d0 < d1 }
            let w0 = workspaceRank(deviceID: lhs.device.id, workspaceID: lhs.agent.workspaceID)
            let w1 = workspaceRank(deviceID: rhs.device.id, workspaceID: rhs.agent.workspaceID)
            if w0 != w1 { return w0 < w1 }
            return tabRank(deviceID: lhs.device.id, tabID: lhs.agent.tabID)
                < tabRank(deviceID: rhs.device.id, tabID: rhs.agent.tabID)
        }
    }

    func terminalEntries(for device: Device) -> [TerminalEntry] {
        let state = session(device.id)
        let tabsByID = Dictionary(uniqueKeysWithValues: state.tabs.map { ($0.tabID, $0) })
        return state.panes.compactMap { pane in
            guard let terminalID = pane.terminalID else { return nil }
            return TerminalEntry(
                device: device,
                pane: pane,
                tab: pane.tabID.flatMap { tabsByID[$0] },
                terminalID: terminalID
            )
        }
    }

    var visibleTerminals: [TerminalEntry] {
        var entries = devicesInScope.flatMap { terminalEntries(for: $0) }
        if let space = selectedSpace {
            entries = entries.filter {
                $0.device.id == space.deviceID && $0.pane.workspaceID == space.workspaceID
            }
        }
        let deviceRank = Dictionary(uniqueKeysWithValues: devicesInScope.enumerated().map { ($1.id, $0) })
        return entries.sorted { lhs, rhs in
            let d0 = deviceRank[lhs.device.id] ?? Int.max
            let d1 = deviceRank[rhs.device.id] ?? Int.max
            if d0 != d1 { return d0 < d1 }
            let w0 = workspaceRank(deviceID: lhs.device.id, workspaceID: lhs.pane.workspaceID)
            let w1 = workspaceRank(deviceID: rhs.device.id, workspaceID: rhs.pane.workspaceID)
            if w0 != w1 { return w0 < w1 }
            return tabRank(deviceID: lhs.device.id, tabID: lhs.tabID)
                < tabRank(deviceID: rhs.device.id, tabID: rhs.tabID)
        }
    }

    func isUnread(_ entry: AgentEntry) -> Bool {
        unreadAgents.contains(AgentUnreadKey(deviceID: entry.device.id, paneID: entry.agent.paneID))
    }

    private func markSelectedAgentRead() {
        guard let pane = selectedPane else { return }
        // The tracker already holds the incoming snapshot, while sessions may
        // still hold the previous one when a visible result is auto-read.
        completionTrackers[pane.deviceID]?.acknowledge(paneID: pane.paneID)
        unreadAgents.remove(AgentUnreadKey(deviceID: pane.deviceID, paneID: pane.paneID))
        saveAttention()
    }

    private func saveAttention() {
        let attention = AgentAttentionState(unread: unreadAgents, trackers: completionTrackers)
        guard attention != savedAttention else { return }
        attention.save(to: attentionDefaults)
        savedAttention = attention
    }

    private func forgetAttention(on deviceID: UUID) {
        completionTrackers[deviceID] = nil
        unreadAgents = unreadAgents.filter { $0.deviceID != deviceID }
        saveAttention()
    }

    /// Saved attention outlives the device list: devices removed while the app
    /// was closed, and named sessions that never came back. Named sessions are
    /// not persisted, so this waits for discovery instead of running at launch.
    private func forgetAttentionOfMissingDevices() {
        let known = Set(devices.map(\.id))
        completionTrackers = completionTrackers.filter { known.contains($0.key) }
        unreadAgents = unreadAgents.filter { known.contains($0.deviceID) }
        saveAttention()
    }

    /// A result already visible in the active terminal needs no unread badge.
    /// Background windows and covering detail views keep their unread state.
    func markVisibleAgentRead() {
        guard NSApplication.shared.isActive, !isDetailCovered, selectedShellID == nil,
              let entry = selectedAttachedEntry,
              AttachViewRegistry.view(for: entry.id)?.window?.isKeyWindow == true
        else { return }
        markSelectedAgentRead()
    }

    func updateUnreadAgents(previous: [String: AgentStatus], agents: [AgentInfo], deviceID: UUID,
                            completedPaneIDs: Set<String>? = nil) {
        unreadAgents = AgentUnread.applying(previous: previous, agents: agents,
                                           unread: unreadAgents, deviceID: deviceID,
                                           completedPaneIDs: completedPaneIDs,
                                           sequencedPaneIDs: completionTrackers[deviceID]?.sequencedPaneIDs ?? [])
        markVisibleAgentRead()
        saveAttention()
    }

    /// Snapshots carry completion_seq; status events do not. Both the badge and
    /// the notification consume this one result, including after a reconnect.
    @discardableResult
    func updateSnapshotAttention(agents: [AgentInfo], deviceID: UUID) -> Set<String> {
        let replaced = completionTrackers[deviceID]?.replacedPaneIDs(in: agents) ?? []
        if !replaced.isEmpty {
            unreadAgents = unreadAgents.filter { $0.deviceID != deviceID || !replaced.contains($0.paneID) }
        }
        let completed = completionTrackers[deviceID, default: AgentCompletionTracker()]
            .update(agents: agents)
        updateUnreadAgents(previous: previousStatuses[deviceID] ?? [:], agents: agents,
                           deviceID: deviceID, completedPaneIDs: completed)
        return completed
    }

    // MARK: - Sidebar tree

    /// One sidebar row: an agent or terminal entry at a depth in the pane tree.
    /// `isChild` marks a secondary pane of its tab (drawn with a pane glyph).
    struct SidebarRow: Identifiable {
        let entry: AttachedEntry
        let indent: Int
        let isChild: Bool

        var id: String { entry.id }
        var agent: AgentEntry? { if case .agent(let agent) = entry { return agent } else { return nil } }
        var terminal: TerminalEntry? { if case .terminal(let terminal) = entry { return terminal } else { return nil } }
    }

    /// Group the sidebar's Spaces section as a tree (space, tab main pane,
    /// children). Persisted by SidebarView's `@AppStorage`; mirrored here so the
    /// sections' expansion can react to it.
    @Published var groupSidebarBySpace = false

    /// Spaces the user collapsed in grouped mode, by `SpaceEntry.id`. Stored
    /// inverted so every space starts expanded.
    @Published var collapsedSpaces: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: AppModel.collapsedSpacesKey) ?? [])
    {
        didSet { UserDefaults.standard.set(Array(collapsedSpaces).sorted(), forKey: AppModel.collapsedSpacesKey) }
    }
    static let collapsedSpacesKey = "sidebar.collapsedSpaces"

    func isSpaceExpanded(_ entry: SpaceEntry) -> Bool { !collapsedSpaces.contains(entry.id) }

    // MARK: - Pinned agents and recent activity

    private let sidebarDefaults: UserDefaults

    /// Agents pinned to the top of the Agents section, by `AgentEntry.id`
    /// (device and pane). Ids of agents that have since closed stay; they are
    /// a few bytes and never match a row.
    @Published private(set) var pinnedAgents: Set<String> = []
    static let pinnedAgentsKey = "sidebar.pinnedAgents"

    /// When each agent was last opened or changed, for ⌘K's recency order.
    private var agentActivity = AgentActivity()

    func isPinned(_ entry: AgentEntry) -> Bool { pinnedAgents.contains(entry.id) }

    func togglePin(_ entry: AgentEntry) {
        if pinnedAgents.contains(entry.id) {
            pinnedAgents.remove(entry.id)
        } else {
            pinnedAgents.insert(entry.id)
        }
        sidebarDefaults.set(Array(pinnedAgents).sorted(), forKey: Self.pinnedAgentsKey)
    }

    func recordActivity(on entry: AgentEntry, at date: Date = Date()) {
        recordActivity(key: entry.id, at: date)
    }

    private func recordActivity(key: String, at date: Date) {
        agentActivity.touch(key, at: date)
        agentActivity.save(to: sidebarDefaults)
    }

    private func observeActivity(_ agents: [AgentInfo], deviceID: UUID) {
        let panes = agents.map { AgentActivity.PaneState(paneID: $0.paneID, status: $0.status, revision: $0.revision) }
        if agentActivity.observe(deviceID: deviceID, panes: panes, now: Date()) {
            agentActivity.save(to: sidebarDefaults)
        }
    }

    /// ⌘K's agent order: the most recently opened or changed first.
    func agentsByRecency(_ entries: [AgentEntry]) -> [AgentEntry] {
        agentActivity.ordered(entries) { $0.id }
    }

    func toggleSpaceExpanded(_ entry: SpaceEntry) {
        if collapsedSpaces.contains(entry.id) {
            collapsedSpaces.remove(entry.id)
        } else {
            collapsedSpaces.insert(entry.id)
        }
    }

    /// One device's panes grouped as the sidebar shows them.
    func sidebarTree(for device: Device) -> [SidebarTree.SpaceGroup] {
        let state = session(device.id)
        return SidebarTree.build(
            agents: state.agents,
            terminalPanes: state.panes,
            tabs: state.tabs,
            workspaces: state.workspaces
        )
    }

    /// The row entry for a pane. A tab label names the tab, so it stands in for
    /// the pane only while the tab is that one pane; once the tab is split every
    /// pane shows its own title (herdr name or OSC title, then cwd). Otherwise
    /// all of them would rename together whenever the tab did, as with herdr's
    /// auto-title following a `cd` in one pane, or calling an agent's tab "Shell"
    /// after a shell was split off it.
    private func attachedEntry(for leaf: SidebarTree.Leaf, device: Device, sharesTab: Bool) -> AttachedEntry {
        switch leaf {
        case .agent(let agent):
            return .agent(sharesTab
                ? AgentEntry(device: device, agent: agent, tabLabel: nil)
                : agentEntry(device: device, agent: agent))
        case .terminal(let pane):
            let tab = sharesTab ? nil : session(device.id).tabs.first { $0.tabID == pane.tabID }
            // `ordinaryTerminalPanes` only keeps panes with a terminal id.
            return .terminal(TerminalEntry(device: device, pane: pane, tab: tab, terminalID: pane.terminalID ?? ""))
        }
    }

    /// Rows of one section of the flat list. A tab's panes list under its main
    /// pane, in the main pane's section: a shell split off an agent sits under
    /// that agent in Agents, a shell split off a shell under it in Terminals. An
    /// agent is always in Agents, so an agent split off a shell sits there at
    /// the top level, with nothing to hang it on.
    private func sectionRows(agents wantAgents: Bool) -> [SidebarRow] {
        var rows: [SidebarRow] = []
        for device in devicesInScope {
            for space in sidebarTree(for: device) {
                if let selected = selectedSpace,
                   selected.deviceID != device.id || selected.workspaceID != space.workspaceID {
                    continue
                }
                for tab in space.tabs {
                    let mainIsAgent: Bool
                    if case .agent = tab.main.leaf { mainIsAgent = true } else { mainIsAgent = false }
                    let shared = !tab.main.children.isEmpty
                    if mainIsAgent == wantAgents {
                        rows.append(SidebarRow(
                            entry: attachedEntry(for: tab.main.leaf, device: device, sharesTab: shared),
                            indent: 0,
                            isChild: false
                        ))
                    }
                    for child in tab.main.children {
                        let childIsAgent: Bool
                        if case .agent = child.leaf { childIsAgent = true } else { childIsAgent = false }
                        let entry = attachedEntry(for: child.leaf, device: device, sharesTab: true)
                        if mainIsAgent == wantAgents, mainIsAgent || !childIsAgent {
                            // Under its main: anything split off an agent, a shell split off a shell.
                            rows.append(SidebarRow(entry: entry, indent: 1, isChild: true))
                        } else if wantAgents, childIsAgent, !mainIsAgent {
                            // An agent split off a shell: in Agents, nothing to hang it on.
                            rows.append(SidebarRow(entry: entry, indent: 0, isChild: false))
                        }
                    }
                }
            }
        }
        return rows
    }

    /// The Agents section: agent mains with everything split off them, plus
    /// agents split off a shell.
    /// Pinned agents come first, each with whatever is split off its tab, the
    /// others keep their order below.
    var agentSectionRows: [SidebarRow] {
        let rows = sectionRows(agents: true)
        guard !pinnedAgents.isEmpty else { return rows }
        var blocks: [[SidebarRow]] = []
        for row in rows {
            if row.indent == 0 || blocks.isEmpty {
                blocks.append([row])
            } else {
                blocks[blocks.count - 1].append(row)
            }
        }
        let isPinned: ([SidebarRow]) -> Bool = { block in
            block.contains { $0.agent.map(self.isPinned) ?? false }
        }
        return (blocks.filter(isPinned) + blocks.filter { !isPinned($0) }).flatMap { $0 }
    }
    /// The Terminals section: shell mains with the shells split off them.
    var terminalSectionRows: [SidebarRow] { sectionRows(agents: false) }

    /// Top-level agent entries of the Agents section, the drag reorder list:
    /// each one stands for its tab, which is what `tab.move` moves.
    var draggableAgents: [AgentEntry] { agentSectionRows.filter { $0.indent == 0 }.compactMap(\.agent) }
    var draggableTerminals: [TerminalEntry] { terminalSectionRows.filter { $0.indent == 0 }.compactMap(\.terminal) }

    /// Grouped mode: every pane of a space, each tab's main at indent 1 and its
    /// children at indent 2, in tab order.
    func spaceTreeRows(_ entry: SpaceEntry) -> [SidebarRow] {
        guard let space = sidebarTree(for: entry.device).first(where: { $0.workspaceID == entry.workspace.workspaceID })
        else { return [] }
        var rows: [SidebarRow] = []
        for tab in space.tabs {
            let shared = !tab.main.children.isEmpty
            rows.append(SidebarRow(
                entry: attachedEntry(for: tab.main.leaf, device: entry.device, sharesTab: shared),
                indent: 1,
                isChild: false
            ))
            for child in tab.main.children {
                rows.append(SidebarRow(
                    entry: attachedEntry(for: child.leaf, device: entry.device, sharesTab: true),
                    indent: 2,
                    isChild: true
                ))
            }
        }
        return rows
    }

    func attention(in entry: SpaceEntry) -> SpaceAttention {
        let agents = session(entry.device.id).agents.filter {
            $0.workspaceID == entry.workspace.workspaceID
        }
        return SpaceAttention.rollup(agents.map {
            (
                status: $0.status,
                unreadDone: unreadAgents.contains(
                    AgentUnreadKey(deviceID: entry.device.id, paneID: $0.paneID)
                )
            )
        })
    }

    var scopeAttention: SpaceAttention {
        SpaceAttention.rollup(devicesInScope.flatMap { device in
            session(device.id).agents.map {
                (
                    status: $0.status,
                    unreadDone: unreadAgents.contains(
                        AgentUnreadKey(deviceID: device.id, paneID: $0.paneID)
                    )
                )
            }
        })
    }

    private func workspaceRank(deviceID: UUID, workspaceID: String) -> Int {
        session(deviceID).workspaces.firstIndex { $0.workspaceID == workspaceID } ?? Int.max
    }

    private func tabRank(deviceID: UUID, tabID: String?) -> Int {
        guard let tabID else { return Int.max }
        return session(deviceID).tabs.firstIndex { $0.tabID == tabID } ?? Int.max
    }

    private func orderedTabIDs(deviceID: UUID, workspaceID: String) -> [String] {
        session(deviceID).tabs
            .filter { $0.workspaceID == workspaceID }
            .map(\.tabID)
    }

    var scopeAgentCount: Int {
        devicesInScope.reduce(0) { $0 + session($1.id).agents.count }
    }

    var selectedEntry: AgentEntry? {
        guard let selected = selectedPane, let device = device(selected.deviceID) else { return nil }
        guard let agent = session(selected.deviceID).agents.first(where: { $0.paneID == selected.paneID })
        else { return nil }
        return agentEntry(device: device, agent: agent)
    }

    var selectedTerminalEntry: TerminalEntry? {
        guard let selected = selectedPane, let device = device(selected.deviceID) else { return nil }
        return terminalEntries(for: device).first { $0.pane.paneID == selected.paneID }
    }

    var selectedAttachedEntry: AttachedEntry? {
        if let selectedEntry { return .agent(selectedEntry) }
        if let selectedTerminalEntry { return .terminal(selectedTerminalEntry) }
        return nil
    }

    /// The right-hand terminal's location, separate from the sidebar's filter.
    /// Standalone shells and covering panels do not display an attached pane.
    var displayedPaneSpace: SpaceRef? {
        guard !isDetailCovered, selectedShellID == nil,
              let entry = selectedAttachedEntry else { return nil }
        return SpaceRef(deviceID: entry.device.id, workspaceID: entry.workspaceID)
    }

    /// The Space highlight is the Agent/Terminal list filter, so it must
    /// always contain the selected row. Every path that selects a pane outside
    /// the filter (a grouped-tree row in another space, the machine-stats
    /// panel, a new agent, a refresh fallback) lands here and widens the
    /// filter to All Spaces, the same rule `reveal` applies.
    private func widenSpaceFilterToSelectedPane() {
        guard let space = selectedSpace, let entry = selectedAttachedEntry,
              entry.device.id != space.deviceID || entry.workspaceID != space.workspaceID
        else { return }
        selectedSpace = nil
    }

    private func revealDisplayedSpaceInSidebar() {
        guard displayedPaneSpace != nil else { return }
        sidebarRevealGeneration += 1
    }

    var isClaudeHistorySelected: Bool {
        guard !isDetailCovered, selectedShellID == nil,
              let entry = selectedEntry else { return false }
        return ["claude", "claude-code"].contains(entry.agent.agent.lowercased())
    }

    /// A sidebar action belongs to its live pane, even when another agent is
    /// currently selected. Bind that pane before presenting any saved messages.
    func toggleConversationHistory(for ref: PaneRef, revealInSidebar: Bool = true) {
        guard device(ref.deviceID) != nil,
              let agent = session(ref.deviceID).agents.first(where: { $0.paneID == ref.paneID }),
              ["claude", "claude-code"].contains(agent.agent.lowercased()) else { return }
        if isClaudeHistorySelected, selectedPane == ref, conversationHistory.isPresented {
            conversationHistory.close()
            return
        }
        selectAgent(ref, revealInSidebar: revealInSidebar)
        synchronizeConversationHistory()
        conversationHistory.open()
    }

    func setConversationHistoryVisible(_ visible: Bool) {
        isConversationHistoryVisible = visible
        synchronizeConversationHistory()
    }

    func refreshConversationHistoryVisibility() {
        synchronizeConversationHistory()
    }

    func jumpToConversationTurn(_ turnID: String) {
        guard isClaudeHistorySelected, let entry = selectedEntry,
              let attachedID = selectedAttachedEntry?.id,
              attachedID == AttachedEntry.agent(entry).id else { return }
        let sessionID = entry.agent.agentSession?.sessionID
        conversationHistory.close()
        conversationViewportMutations.submit(kind: .jump, key: attachedID) { [weak self] in
            guard let self else { return }
            guard self.isClaudeHistorySelected, self.conversationWindowIsVisible,
                  self.selectedAttachedEntry?.id == attachedID,
                  self.selectedEntry?.agent.agentSession?.sessionID == sessionID else { return }
            let result = await self.conversationHistory.jump(turnID: turnID)
            guard self.isClaudeHistorySelected, self.conversationWindowIsVisible,
                  self.selectedAttachedEntry?.id == attachedID,
                  self.selectedEntry?.agent.agentSession?.sessionID == sessionID else { return }
            if let result {
                // Reveal the daemon's new source viewport in its retained native
                // projection only after a verified jump; failures keep the view.
                AttachViewRegistry.view(for: attachedID)?.performBindingAction("scroll_to_bottom")
                self.conversationCanReturnToLive = result.offsetFromBottom > 0
                self.conversationScrolledApp = result.scrolledApp
                AttachViewRegistry.focus(attachedID)
            } else {
                // The terminal cannot show it (scrolled out, ambiguous, …): read it instead.
                self.conversationHistory.open(turnID: turnID)
            }
        }
    }

    func returnConversationToLive() {
        guard isClaudeHistorySelected, let entry = selectedEntry,
              let attachedID = selectedAttachedEntry?.id,
              attachedID == AttachedEntry.agent(entry).id else { return }
        let sessionID = entry.agent.agentSession?.sessionID
        conversationViewportMutations.submit(kind: .live, key: attachedID) { [weak self] in
            guard let self else { return }
            guard self.isClaudeHistorySelected, self.conversationWindowIsVisible,
                  self.selectedAttachedEntry?.id == attachedID,
                  self.selectedEntry?.agent.agentSession?.sessionID == sessionID else { return }
            do {
                try await self.service(for: entry.device).scrollToBottom(paneID: entry.ref.paneID)
                if self.conversationScrolledApp {
                    _ = AttachViewRegistry.view(for: attachedID)?.sendAppScrollKey(.toBottom)
                    self.conversationScrolledApp = false
                }
                guard self.isClaudeHistorySelected, self.conversationWindowIsVisible,
                      self.selectedAttachedEntry?.id == attachedID,
                      self.selectedEntry?.agent.agentSession?.sessionID == sessionID else { return }
                AttachViewRegistry.view(for: attachedID)?.performBindingAction("scroll_to_bottom")
                self.conversationCanReturnToLive = false
                self.conversationHistory.showLatest()
                AttachViewRegistry.focus(attachedID)
            } catch { /* Existing terminal remains usable; another click can retry. */ }
        }
    }

    private var conversationWindowIsVisible: Bool {
        guard isConversationHistoryVisible, !NSApplication.shared.isHidden else { return false }
        let window = selectedAttachedEntry.flatMap { AttachViewRegistry.view(for: $0.id)?.window }
            ?? NSApplication.shared.mainWindow
        return window.map { $0.isVisible && !$0.isMiniaturized } ?? false
    }

    /// History follows the live agent reference, including a new Claude session
    /// reported in a pane whose selection has not changed.
    private func synchronizeConversationHistory() {
        guard isClaudeHistorySelected, let entry = selectedEntry else {
            if let previousPane = conversationNavigationPane {
                // Files or a standalone shell can cover a retained pane without
                // changing selectedPane. Reconcile after any dispatched jump.
                conversationResumeNeedsLatest = true
                snapPaneViewportToBottom(previousPane)
            }
            conversationLastVisible = false
            conversationNavigationPane = nil; conversationNavigationSessionID = nil
            conversationCanReturnToLive = false
            conversationHistory.stop()
            return
        }
        let pane = PaneRef(deviceID: entry.device.id, paneID: entry.agent.paneID)
        let sessionID = entry.agent.agentSession?.sessionID
        if conversationNavigationPane != pane || conversationNavigationSessionID != sessionID {
            conversationNavigationPane = pane; conversationNavigationSessionID = sessionID
            conversationCanReturnToLive = false
            conversationScrolledApp = false
            conversationHistory.close()
        }
        conversationHistory.select(
            deviceID: entry.device.id,
            paneID: entry.agent.paneID,
            session: entry.agent.agentSession,
            provider: ClaudeHistoryProvider(
                store: claudeTranscripts, device: entry.device, service: service(for: entry.device),
                appTerminal: { [attachedID = AttachedEntry.agent(entry).id] in
                    AppTerminal(
                        press: { key in
                            await MainActor.run { AttachViewRegistry.view(for: attachedID)?.sendAppScrollKey(key) ?? false }
                        },
                        screen: { await MainActor.run { AttachViewRegistry.view(for: attachedID)?.viewportText() } }
                    )
                }()
            )
        )
        let connected: Bool
        if case .connected = session(entry.device.id).connection { connected = true }
        else { connected = false }
        let visible = connected && conversationWindowIsVisible
        if conversationLastVisible && !visible && conversationViewportMutations.isRunning {
            conversationResumeNeedsLatest = true
            snapPaneViewportToBottom(pane)
        }
        if !conversationLastVisible && visible && conversationResumeNeedsLatest {
            snapPaneViewportToBottom(pane)
        }
        conversationLastVisible = visible
        conversationHistory.setVisible(visible)
        if visible && conversationResumeNeedsLatest {
            conversationHistory.showLatest()
        }
    }

    /// The tab holding the selected pane.
    var selectedTabRef: TabRef? {
        if let entry = selectedEntry {
            return TabRef(deviceID: entry.device.id, tabID: entry.agent.tabID)
        }
        if let entry = selectedTerminalEntry, let tabID = entry.tabID {
            return TabRef(deviceID: entry.device.id, tabID: tabID)
        }
        return nil
    }

    /// The split tree to draw, or nil when the terminal area shows one pane: the
    /// feature is off, the tab has a single pane, herdr has it zoomed, or the
    /// layout has not been fetched.
    var visibleTabLayout: TabLayoutDescription? {
        guard showsTabLayout,
              let ref = selectedTabRef,
              let layout = tabLayouts[ref],
              !layout.zoomed,
              layout.root.paneCount > 1
        else { return nil }
        return layout
    }

    /// Panes the terminal area shows right now: the selected tab's panes, or
    /// just the selected pane.
    var visiblePaneRefs: Set<PaneRef> {
        guard let selected = selectedPane else { return [] }
        guard let layout = visibleTabLayout else { return [selected] }
        return Set(layout.root.paneIDs.map { PaneRef(deviceID: selected.deviceID, paneID: $0) })
    }

    /// The attachable entry for a pane: its agent, or the bare terminal.
    func attachedEntry(for ref: PaneRef) -> AttachedEntry? {
        guard let device = device(ref.deviceID) else { return nil }
        if let agent = session(ref.deviceID).agents.first(where: { $0.paneID == ref.paneID }) {
            return .agent(agentEntry(device: device, agent: agent))
        }
        if let terminal = terminalEntries(for: device).first(where: { $0.pane.paneID == ref.paneID }) {
            return .terminal(terminal)
        }
        return nil
    }

    /// Fetches the selected tab's split tree. Nothing happens with the feature
    /// off, and a failed call (an older herdr without `layout.export`, a tab
    /// that just closed) leaves whatever was there, which means single-pane mode.
    func refreshSelectedTabLayout() {
        guard let ref = selectedTabRef else { return }
        refreshTabLayout(ref)
    }

    /// Divider overrides for the tab on screen. A stale entry left in the dict for
    /// another tab (its RPC still in flight) never reaches the solver this way.
    var visibleSplitOverrides: [SplitPath: Double] {
        guard let ref = selectedTabRef else { return [:] }
        return splitRatioOverrides[ref] ?? [:]
    }

    /// Bumps and returns the current generation for a tab's layout fetch, so a
    /// response can check it is still the newest before it writes `tabLayouts`.
    private func nextTabLayoutGen(_ ref: TabRef) -> Int {
        let gen = (tabLayoutFetchGen[ref] ?? 0) + 1
        tabLayoutFetchGen[ref] = gen
        return gen
    }

    func refreshTabLayout(_ ref: TabRef) {
        guard showsTabLayout, let device = device(ref.deviceID) else { return }
        let service = service(for: device)
        let gen = nextTabLayoutGen(ref)
        Task { @MainActor [weak self] in
            guard let layout = try? await service.exportLayout(tabID: ref.tabID),
                  let self,
                  self.tabLayoutFetchGen[ref] == gen
            else { return }
            self.tabLayouts[ref] = layout
            self.noteVisibleAttachSessions()
        }
    }

    /// A `layout.updated` event names its tab: refetch the shown tab, forget any
    /// other cached tree so the next visit fetches it fresh.
    private func handleLayoutUpdated(_ event: HerdrEvent, deviceID: UUID) {
        guard let tabID = event.payload["data"]?["layout"]?["tab_id"]?.stringValue else {
            refreshSelectedTabLayout()
            return
        }
        let ref = TabRef(deviceID: deviceID, tabID: tabID)
        if ref == selectedTabRef {
            refreshTabLayout(ref)
        } else {
            tabLayouts[ref] = nil
        }
    }

    /// A divider is being dragged: preview the ratio locally, on the shown tab.
    func updateSplitDrag(path: SplitPath, ratio: Double) {
        guard let ref = selectedTabRef else { return }
        splitRatioOverrides[ref, default: [:]][path] = TabLayoutGeometry.clampRatio(ratio)
    }

    /// The divider was dropped: hand the ratio to herdr, keep the preview until
    /// it answers, then let the server's tree take over again.
    func endSplitDrag(path: SplitPath, ratio: Double) {
        guard let ref = selectedTabRef, let device = device(ref.deviceID) else { return }
        let clamped = TabLayoutGeometry.clampRatio(ratio)
        splitRatioOverrides[ref, default: [:]][path] = clamped
        let service = service(for: device)
        let gen = nextTabLayoutGen(ref)
        Task { @MainActor [weak self] in
            let layout = try? await service.setSplitRatio(tabID: ref.tabID, path: path, ratio: clamped)
            guard let self else { return }
            // The commit's own tree wins only while it is still the newest request;
            // a later drop or a `layout.updated` refetch supersedes it.
            if let layout, self.tabLayoutFetchGen[ref] == gen { self.tabLayouts[ref] = layout }
            self.splitRatioOverrides[ref]?[path] = nil
            if self.splitRatioOverrides[ref]?.isEmpty == true { self.splitRatioOverrides[ref] = nil }
        }
    }

    /// herdr's zoom on the selected pane: zoomed, the tab shows only that pane in the
    /// TUI and here alike (the refetched tree's `zoomed` flag collapses the view); again
    /// to restore the splits. Nothing to zoom in a single-pane tab.
    func toggleSelectedPaneZoom() {
        guard let pane = selectedPane,
              let ref = selectedTabRef,
              let layout = tabLayouts[ref],
              layout.root.paneCount > 1,
              let device = device(pane.deviceID)
        else { return }
        let service = service(for: device)
        Task { @MainActor [weak self] in
            do {
                try await service.toggleZoom(paneID: pane.paneID)
            } catch {
                self?.actionError = self?.actionErrorMessage(error, device: device)
            }
            self?.refreshTabLayout(ref)
        }
    }

    /// A new herdr pane next to the selected one, in the same directory, and the
    /// keyboard moves into it once the snapshot knows it. Turns a single-pane tab
    /// into a layout, so it also enables the setting's effect for that tab.
    func splitSelectedPane(_ direction: SplitDirection) {
        guard let entry = selectedAttachedEntry else { return }
        let cwd: String?
        switch entry {
        case .agent(let agent): cwd = agent.agent.cwd
        case .terminal(let terminal): cwd = terminal.pane.cwd
        }
        let device = entry.device
        let service = service(for: device)
        Task { @MainActor [weak self] in
            do {
                let newPaneID = try await service.splitPane(paneID: entry.ref.paneID, direction: direction, cwd: cwd)
                guard let self else { return }
                await self.refresh(device.id)
                if let ref = self.selectedTabRef { self.refreshTabLayout(ref) }
                self.selectedPane = PaneRef(deviceID: device.id, paneID: newPaneID)
            } catch {
                self?.actionError = self?.actionErrorMessage(error, device: device)
            }
        }
    }

    /// Keyboard focus to the pane next to the selected one in the shown tab layout.
    func focusNeighbourPane(_ direction: PaneNeighborDirection) {
        guard let selected = selectedPane, let layout = visibleTabLayout,
              let next = TabLayoutGeometry.neighbor(of: selected.paneID, in: layout.root, direction: direction)
        else { return }
        selectedPane = PaneRef(deviceID: selected.deviceID, paneID: next)
        markSelectedAgentRead()
    }

    /// Keyboard focus to the next (+1) or previous (-1) pane in the tab's reading
    /// order, wrapping around.
    func focusPane(offset: Int) {
        guard let selected = selectedPane, let layout = visibleTabLayout else { return }
        let order = layout.root.paneIDs
        guard let index = order.firstIndex(of: selected.paneID), order.count > 1 else { return }
        let next = order[((index + offset) % order.count + order.count) % order.count]
        selectedPane = PaneRef(deviceID: selected.deviceID, paneID: next)
        markSelectedAgentRead()
    }

    /// The sidebar's confirmed close, for the selected pane. In a tab layout the
    /// selection moves to the next pane of the tab instead of leaving the tab.
    func requestCloseSelectedPane() {
        guard let entry = selectedAttachedEntry else { return }
        var fallback: PaneRef?
        if let layout = visibleTabLayout {
            let order = layout.root.paneIDs
            if let index = order.firstIndex(of: entry.ref.paneID), order.count > 1 {
                fallback = PaneRef(deviceID: entry.ref.deviceID, paneID: order[(index + 1) % order.count])
            }
        }
        let name: String
        switch entry {
        case .agent(let agent): name = agent.title
        case .terminal(let terminal): name = terminal.title
        }
        requestClosePane(entry.ref, name: name, selectAfter: fallback)
    }

    /// The keyboard landed in a visible pane: update selection and unread marks
    /// in place. Moving input focus must not move the sidebar away from its rows.
    func focusVisiblePane(_ ref: PaneRef) {
        guard visiblePaneRefs.contains(ref) else { return }
        if ref != selectedPane {
            sidebarSelectionGeneration += 1
            selectedPane = ref
        }
        markSelectedAgentRead()
    }

    private var firstVisiblePaneRef: PaneRef? {
        visibleAgents.first?.ref ?? visibleTerminals.first?.ref
    }

    func agentCount(in entry: SpaceEntry) -> Int {
        session(entry.device.id).agents.filter { $0.workspaceID == entry.workspace.workspaceID }.count
    }

    func spaceName(deviceID: UUID, workspaceID: String) -> String {
        session(deviceID).workspaces.first { $0.workspaceID == workspaceID }?.label ?? workspaceID
    }

    /// Show device badges only when more than one device is configured.
    var showsDeviceBadges: Bool {
        devices.count > 1
    }

    /// Badges on sidebar/titlebar rows are scoped by the device filter: with a
    /// single device selected every row belongs to it, so the badge says
    /// nothing. ⌘K search and the New Agent/Space device pickers stay on
    /// `showsDeviceBadges` — search crosses all devices regardless of the
    /// filter, and the pickers must stay reachable while filtered.
    var showsRowDeviceBadges: Bool {
        devices.count > 1 && deviceFilter == nil
    }

    // MARK: - Selection

    func showNewAgent(in space: SpaceRef) {
        newItemSpace = space
        showNewAgent = true
    }

    func showNewTerminal(in space: SpaceRef) {
        newItemSpace = space
        showNewTerminal = true
    }

    /// The space a New Agent / New Terminal sheet should open on.
    func takeNewItemSpace() -> SpaceRef? {
        defer { newItemSpace = nil }
        return newItemSpace ?? selectedSpace ?? selectedAttachedEntry.map {
            SpaceRef(deviceID: $0.device.id, workspaceID: $0.workspaceID)
        }
    }

    func selectSpace(_ ref: SpaceRef?, revealInSidebar: Bool = true) {
        if !revealInSidebar { sidebarSelectionGeneration += 1 }
        defer {
            if revealInSidebar { revealDisplayedSpaceInSidebar() }
        }
        selectedSpace = ref
        selectedShellID = nil
        if let entry = selectedAttachedEntry {
            if ref == nil || (entry.device.id == ref!.deviceID && entry.workspaceID == ref!.workspaceID) {
                isFileManagerActive = false
                markSelectedAgentRead()
                return
            }
        }
        selectedPane = preferredVisibleAgent()?.ref ?? firstVisiblePaneRef
        isFileManagerActive = false
        markSelectedAgentRead()
    }

    func setDeviceFilter(_ id: UUID?) {
        deviceFilter = id
        if let id, let space = selectedSpace, space.deviceID != id {
            selectedSpace = nil
        }
        if let id, let selected = selectedPane, selected.deviceID != id {
            selectedPane = preferredVisibleAgent()?.ref ?? firstVisiblePaneRef
        }
    }

    /// When jumping into a space, land on whoever still needs a look — not
    /// merely the first tab.
    private func preferredVisibleAgent() -> AgentEntry? {
        let agents = visibleAgents
        if let blocked = agents.first(where: { $0.agent.status == .blocked }) { return blocked }
        // Same rule as the dot: an unread result also shows while idle/unknown.
        if let unread = agents.first(where: { $0.agent.status != .working && isUnread($0) }) {
            return unread
        }
        if let working = agents.first(where: { $0.agent.status == .working }) { return working }
        return agents.first
    }

    /// Jump target used by the search sheet and by notification clicks.
    func reveal(_ ref: PaneRef) {
        if let filter = deviceFilter, filter != ref.deviceID {
            deviceFilter = nil
        }
        selectedSpace = nil
        selectedPane = ref
        selectedShellID = nil
        isFileManagerActive = false
        markSelectedAgentRead()
        revealDisplayedSpaceInSidebar()
        // Only the search sheet needs the deferred request: its dismissal restores the
        // parent window's previous responder after the view tree has asked for focus.
        // `showSearch` is still true here — SearchView calls this before dismissing.
        //
        // Notification clicks deliberately do NOT arm it. With the app already frontmost
        // there may be no key-window transition at all, so nothing would consume the flag
        // and a later unrelated activation would cash it in, pulling the keyboard out of
        // the shell. Those clicks get focus from the recreated attach and from the
        // entry-change request instead.
        if shellSplitAxis != nil, showSearch { pendingSplitAgentFocus = true }
    }

    // MARK: - Recent switcher (⌃Tab)

    private func recordRecentPane(_ pane: PaneRef) {
        recentPanes = RecentPanes.recording(RecentPane(deviceID: pane.deviceID, paneID: pane.paneID), into: recentPanes)
        RecentPanes.save(recentPanes, to: recentPanesDefaults)
        recordActivity(key: AgentActivity.key(deviceID: pane.deviceID, paneID: pane.paneID), at: Date())
    }

    private func pruneRecentPanes(deviceID: UUID, keeping paneIDs: Set<String>) {
        let pruned = RecentPanes.pruning(recentPanes, deviceID: deviceID, keeping: paneIDs)
        guard pruned != recentPanes else { return }
        recentPanes = pruned
        RecentPanes.save(recentPanes, to: recentPanesDefaults)
    }

    private func forgetRecentPanes(on deviceID: UUID) {
        recentPanes = RecentPanes.removingDevice(deviceID, from: recentPanes)
        RecentPanes.save(recentPanes, to: recentPanesDefaults)
    }

    /// Every agent and herdr terminal on every device, whatever the device
    /// filter says (like ⌘K): the most recently selected first, then the rest
    /// in device and tab order. A disconnected device keeps its last snapshot,
    /// so its panes stay listed.
    var switcherEntries: [AttachedEntry] {
        let all: [AttachedEntry] = devices.flatMap { device in
            let agents = session(device.id).agents
                .map { agentEntry(device: device, agent: $0) }
                .sorted {
                    let w0 = workspaceRank(deviceID: device.id, workspaceID: $0.agent.workspaceID)
                    let w1 = workspaceRank(deviceID: device.id, workspaceID: $1.agent.workspaceID)
                    if w0 != w1 { return w0 < w1 }
                    return tabRank(deviceID: device.id, tabID: $0.agent.tabID)
                        < tabRank(deviceID: device.id, tabID: $1.agent.tabID)
                }
            return agents.map(AttachedEntry.agent) + terminalEntries(for: device).map(AttachedEntry.terminal)
        }
        let byRef = Dictionary(all.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        let recent = recentPanes.map { PaneRef(deviceID: $0.deviceID, paneID: $0.paneID) }
        return RecentPanes.ordered(all.map(\.ref), recent: recent).compactMap { byRef[$0] }
    }

    /// The pane the detail area is showing, if any: not while a standalone
    /// shell or the file manager covers it.
    private var paneOnScreen: PaneRef? {
        selectedShellID == nil && !isFileManagerActive ? selectedPane : nil
    }

    /// ⌃Tab (`backward` for ⌃⇧Tab). The first press opens a session on the
    /// previous pane; each further press steps through the list and shows it.
    func paneSwitcherTab(backward: Bool) {
        if paneSwitcher != nil {
            paneSwitcher?.step(backward: backward)
            paneSwitcherShown = true
            return
        }
        paneSwitcher = RecentSwitcher(items: switcherEntries.map(\.ref), current: paneOnScreen, backward: backward)
    }

    /// ↑/↓ in the open panel.
    func paneSwitcherStep(backward: Bool) {
        paneSwitcher?.step(backward: backward)
    }

    /// Releasing ⌃ (or Return, or a click): go to the highlighted pane.
    func commitPaneSwitch() {
        guard let ref = paneSwitcher?.selection else { return }
        endPaneSwitch()
        // The list was fixed when it opened; the pane may have closed since.
        guard attachedEntry(for: ref) != nil else { return }
        reveal(ref)
    }

    func choosePaneSwitch(_ ref: PaneRef) {
        paneSwitcher?.highlight(ref)
        commitPaneSwitch()
    }

    func cancelPaneSwitch() {
        endPaneSwitch()
    }

    private func endPaneSwitch() {
        paneSwitcher = nil
        paneSwitcherShown = false
    }

    // MARK: - Shell terminals

    func openFileManager() {
        isFileManagerActive = true
        selectedShellID = nil
    }

    /// Shows the Project pane, on `space` when one is given.
    func openProject(_ space: SpaceRef?) {
        detailMode = .project
        projectSpaceOverride = space
        selectedShellID = nil
    }

    /// The Project panel for the Space a pane lives in: the titlebar button
    /// and the agent/terminal row menus open it from the pane, not from a
    /// Space row.
    func openProject(for entry: AttachedEntry) {
        openProject(SpaceRef(deviceID: entry.device.id, workspaceID: entry.workspaceID))
    }

    /// Back to the terminal that was selected before the panel covered it.
    func closeProject() {
        guard detailMode == .project else { return }
        detailMode = .terminal
    }

    func selectAgent(_ ref: PaneRef, revealInSidebar: Bool = true) {
        if !revealInSidebar { sidebarSelectionGeneration += 1 }
        selectedPane = ref
        selectedShellID = nil
        isFileManagerActive = false
        markSelectedAgentRead()
        if revealInSidebar { revealDisplayedSpaceInSidebar() }
    }

    var selectedShell: ShellSession? {
        selectedShellID.flatMap { id in shellSessions.first { $0.id == id } }
    }

    /// The host the machine stats follow: the selected pane's device.
    var statsDevice: Device? {
        guard !isDetailCovered else { return nil }
        guard let device = selectedShell?.device ?? selectedAttachedEntry?.device else { return nil }
        return MachineStatsStream.isSupported(device) ? device : nil
    }

    /// Every click opens another terminal, like New Agent opens another agent.
    func newShellSession(on device: Device) {
        let n = shellSessions.count + 1
        let session = ShellSession(
            id: UUID(),
            title: String(localized: "Terminal \(n)"),
            device: device
        )
        shellSessions.append(session)
        selectShell(session.id)
    }

    func selectShell(_ id: UUID) {
        selectedShellID = id
        isFileManagerActive = false
        ShellViewRegistry.focus(id)
    }

    func closeShellSession(_ id: UUID) {
        shellSessions.removeAll { $0.id == id }
        if selectedShellID == id {
            selectedShellID = shellSessions.last?.id
            if let remaining = selectedShellID { ShellViewRegistry.focus(remaining) }
        }
    }

    // MARK: - Lifecycle

    func start() {
        // Hosted UI tests use fixture models; never attach their app host to
        // the user's running agents merely because a window appears.
        guard ProcessInfo.processInfo.environment["HERDRM_TEST_MODE"] != "1" else { return }
        NotificationManager.shared.setup(model: self)
        grazrSync.startIfEnabled()
        // Finder-launched apps have launchd's PATH. Capture the login +
        // interactive shell environment on a background thread once; New Agent
        // lookup, herdr spawn, and terminal attach all read the same snapshot.
        Task.detached(priority: .utility) {
            _ = await ShellEnvironment.ensure()
        }
        for device in devices {
            startSession(device)
            probeOSIfNeeded(device)
        }
        // Surface any herdr named sessions running now (issue #81).
        refreshNamedSessions()
    }

    func service(for device: Device) -> HerdrService {
        if let service = services[device.id] { return service }
        // Only the built-in Local device (no socket override) may auto-start a
        // herdr server. A named-session device points at an existing session's
        // socket; that server is the user's to run, and auto-start would spawn a
        // default-session server on the wrong socket.
        let service = HerdrService(
            device: device,
            autoStartLocalServer: device.isLocal && device.socketPath == nil
        )
        services[device.id] = service
        return service
    }

    /// Merges live herdr named sessions in as extra Local devices (issue #81)
    /// and drops ones whose session went away. Discovered, never persisted:
    /// named sessions come and go, unlike user-added SSH/tailcat devices.
    func refreshNamedSessions(configDirectory: URL? = nil) {
        let discovered = HerdrSessionDiscovery.namedSessions(configDirectory: configDirectory)
            .map(HerdrSessionDiscovery.device(for:))
        let discoveredIDs = Set(discovered.map(\.id))
        // Named-session devices already present, by id.
        let existingIDs = Set(devices.filter(\.isNamedSession).map(\.id))

        for device in discovered where !existingIDs.contains(device.id) {
            devices.append(device)
            startSession(device)
            probeOSIfNeeded(device)
        }
        // Remove named-session devices whose session is gone.
        for device in devices where device.isNamedSession && !discoveredIDs.contains(device.id) {
            stopSession(device.id)
            forgetAttention(on: device.id)
            attachSessions.removeAll { $0.device.id == device.id }
            forgetRecentPanes(on: device.id)
            devices.removeAll { $0.id == device.id }
            if deviceFilter == device.id { deviceFilter = nil }
            if selectedSpace?.deviceID == device.id { selectedSpace = nil }
            if selectedPane?.deviceID == device.id {
                selectedPane = preferredVisibleAgent()?.ref ?? firstVisiblePaneRef
            }
        }
        forgetAttentionOfMissingDevices()
    }

    /// Runs one device's session: connect, snapshot, event stream, and reconnect
    /// with exponential backoff (1s → 30s) whenever the connection drops.
    private func startSession(_ device: Device) {
        sessionTasks[device.id]?.cancel()
        if sessions[device.id] == nil { sessions[device.id] = DeviceSessionState() }
        let service = service(for: device)
        sessionTasks[device.id] = Task { [weak self] in
            var backoff: Double = 1
            while !Task.isCancelled {
                guard let self else { return }
                self.sessions[device.id]?.connection = .connecting
                do {
                    let pong = try await service.connect()
                    self.sessions[device.id]?.connection = .connected(version: pong.version)
                    backoff = 1
                    // Prefer the tunnel's platform sniff (Windows vs Unix) so attach
                    // can switch to HERDR_SOCKET_PATH before the async OS icon probe.
                    if let platform = await service.sshRemotePlatform(),
                       let index = self.devices.firstIndex(where: { $0.id == device.id }) {
                        let osID: String?
                        switch platform {
                        case .windows: osID = "windows"
                        case .unix: osID = self.devices[index].osID
                        }
                        if let osID, self.devices[index].osID != osID {
                            self.devices[index].osID = osID
                            self.store.save(self.devices)
                        }
                    }
                    // retried on every successful connect until it sticks (a fresh
                    // device's first probes can fail before its host key is known)
                    if let current = self.device(device.id) {
                        self.probeOSIfNeeded(current)
                    }
                    await self.refresh(device.id)
                    await self.loadAgentCatalog(deviceID: device.id, using: service)
                    await self.loadPluginActions(deviceID: device.id)
                    eventSubscriptions: while !Task.isCancelled {
                        let subscribedPaneIDs = self.statusSubscriptionPaneIDs(device.id)
                        let stream = try await service.events(statusPaneIDs: subscribedPaneIDs)
                        var needsResubscribe = false
                        var resubscribeDelay: UInt64 = 100_000_000
                        for try await event in stream {
                            guard !Task.isCancelled else { return }
                            if event.kind == HerdrEvent.agentStatusChangedKind {
                                if self.applyAgentStatusEvent(event, deviceID: device.id) {
                                    self.scheduleRefresh(device.id)
                                } else {
                                    _ = await self.refreshImmediately(device.id)
                                }
                            } else if event.kind == HerdrEvent.subscriptionStartedKind
                                || Self.paneTopologyEventKinds.contains(event.kind) {
                                if !(await self.refreshImmediately(device.id)) {
                                    needsResubscribe = true
                                    resubscribeDelay = 500_000_000
                                    break
                                }
                                if self.selectedTabRef?.deviceID == device.id {
                                    self.refreshSelectedTabLayout()
                                }
                            } else if event.kind == HerdrEvent.layoutUpdatedKind {
                                self.handleLayoutUpdated(event, deviceID: device.id)
                                self.scheduleRefresh(device.id)
                            } else {
                                self.scheduleRefresh(device.id)
                            }

                            if event.kind == HerdrEvent.subscriptionStartedKind
                                || Self.paneTopologyEventKinds.contains(event.kind) {
                                let currentPaneIDs = self.statusSubscriptionPaneIDs(device.id)
                                if currentPaneIDs != subscribedPaneIDs {
                                    needsResubscribe = true
                                    break
                                }
                            }
                        }
                        if needsResubscribe {
                            try? await Task.sleep(nanoseconds: resubscribeDelay)
                            continue eventSubscriptions
                        }
                        guard !Task.isCancelled else { return }
                        throw HerdrError.connectionFailed("event stream ended")
                    }
                } catch {
                    self.sessions[device.id]?.connection = .failed(error.localizedDescription)
                    // The catalog's initial state is .loading; when connect()
                    // itself fails the load never runs, and without this the
                    // New Agent panel spins on "Checking agents…" forever
                    // while the only hint is the footer indicator (#69).
                    if case .loading = self.sessions[device.id]?.agentCatalog ?? .loading {
                        self.sessions[device.id]?.agentCatalog = .failed(
                            self.actionErrorMessage(error, device: device)
                        )
                    }
                    if let target = device.sshTarget, Self.isSSHAuthenticationFailure(error) {
                        self.sshAuthenticationRequest = SSHAuthenticationRequest(
                            deviceID: device.id,
                            target: target
                        )
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                backoff = min(backoff * 2, 30)
            }
        }
    }

    /// Locally, keeps only advertised CLIs whose binaries are on the login-shell
    /// search PATH (or a Settings override). SSH hosts keep their server-owned
    /// catalog; `agent.start` validates in the target pane instead. Manifests
    /// also feed the attachment-capability registry (paste path vs upload).
    /// Plugins come and go without a reconnect, so the context menu also
    /// reloads this each time it opens, for the next time.
    func loadPluginActions(deviceID: UUID) async {
        guard let service = services[deviceID] else { return }
        // An older server without plugin RPCs keeps an empty menu section.
        guard let actions = try? await service.pluginActions() else { return }
        sessions[deviceID]?.pluginActions = PluginActionGroup.menu(actions)
        let learnedGrazr = sessions[deviceID]?.usesGrazr == false
        sessions[deviceID]?.usesGrazr = actions.contains(where: { $0.pluginID == Grazr.pluginID })
        // A device connecting after launch joins the account sync now, not a minute later.
        if learnedGrazr, session(deviceID).usesGrazr { grazrSync.kick() }
        // The first snapshot came before this, so a pane already waiting on
        // the usage-credits dialog when herdrm connected is checked now.
        if let device = device(deviceID) {
            autoSwitchModels(device: device, agents: session(deviceID).agents)
        }
        if actions.contains(where: { $0.pluginID == Grazr.pluginID }) {
            // Not awaited: an SSH round trip must not hold up the connect.
            Task { await loadGrazrReport(deviceID: deviceID) }
        } else {
            sessions[deviceID]?.grazrReport = nil
        }
    }

    /// A failed read keeps the last list; the menu only offers what it shows.
    /// False then, so the account sync can tell a stale report from a fresh one.
    @discardableResult
    func loadGrazrReport(deviceID: UUID) async -> Bool {
        guard let device = device(deviceID),
              let output = try? await DeviceFileService(device: device).run(Grazr.readerCommand),
              let report = try? JSONDecoder().decode(GrazrReport.self, from: output)
        else { return false }
        sessions[deviceID]?.grazrReport = report
        return true
    }

    /// Moves Claude on `device` to `account` with grazr, like its swap action
    /// but to the account picked rather than the next one with headroom.
    func switchGrazrAccount(_ account: GrazrAccount, on device: Device, onFinish: (() -> Void)? = nil) {
        let title = String(localized: "grazr: switch to \(account.name)")
        Task {
            defer { onFinish?() }
            do {
                let output = try await DeviceFileService(device: device).run(Grazr.switchCommand(to: account.id))
                let result = try JSONDecoder().decode(GrazrSwitchResult.self, from: output)
                if result.ok {
                    NotificationManager.shared.postPluginResult(
                        title: title,
                        body: result.summary ?? String(localized: "Done"),
                        deviceName: device.name
                    )
                } else {
                    actionError = result.summary.map { "\(title): \($0)" }
                        ?? String(localized: "\(title) failed")
                }
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
            await loadGrazrReport(deviceID: device.id)
            grazrSync.kick()
            await refresh(device.id)
        }
    }

    /// Signs a grazr account in again, for one whose login stopped working
    /// (blocked: authentication_failed). Opens a terminal on the device that
    /// runs grazr's own enrol for that account: `claude auth login` with an
    /// isolated config dir, so the account Claude is on is left alone, then
    /// grazr parks the new credential and lifts the block.
    func reauthenticateGrazrAccount(_ account: GrazrAccount, on device: Device, workspaceID: String? = nil) {
        Task {
            await openGrazrTerminal(
                install: Grazr.installEnrolCommand,
                invocation: Grazr.reauthInvocation(accountID: account.id, name: account.name),
                label: String(localized: "grazr sign-in"),
                on: device,
                workspaceID: workspaceID
            )
        }
    }

    /// Saves the login Claude is using on `device` as a grazr account named
    /// `name`, listed in ACCOUNTS when `listInRotation`, with nothing to type:
    /// grazr's enrol, pre-answered. Returns grazr's refusal, nil when saved.
    func saveGrazrLogin(name: String, listInRotation: Bool, on device: Device) async -> String? {
        do {
            let output = try await DeviceFileService(device: device)
                .run(Grazr.saveLoginCommand(name: name, listInRotation: listInRotation))
            let result = try JSONDecoder().decode(GrazrSwitchResult.self, from: output)
            await loadGrazrReport(deviceID: device.id)
            if result.ok { return nil }
            return result.summary ?? String(localized: "grazr could not save the login")
        } catch {
            return actionErrorMessage(error, device: device)
        }
    }

    /// Adds another Claude account to grazr on `device`: a terminal there runs
    /// grazr's enrol with `claude auth login` in an isolated config dir, so the
    /// account Claude is on is left alone, and the new login is enrolled as
    /// `name`. Once it appears in grazr's records, says so.
    func addGrazrAccount(name: String, listInRotation: Bool, on device: Device, workspaceID: String? = nil) {
        Task {
            let known = Set((session(device.id).grazrReport?.accounts ?? []).map(\.id))
            guard let paneID = await openGrazrTerminal(
                install: Grazr.installEnrolCommand,
                invocation: Grazr.enrolInvocation(name: name, listInRotation: listInRotation),
                label: String(localized: "grazr sign-in"),
                on: device,
                workspaceID: workspaceID
            ) else { return }
            if await waitForGrazrAccount(named: name, besides: known, signInPane: paneID, on: device) {
                NotificationManager.shared.postPluginResult(
                    title: String(localized: "grazr: account added"),
                    body: String(localized: "\(name) is enrolled on \(device.name)"),
                    deviceName: device.name
                )
            }
        }
    }

    /// Waits for an account named `name` that grazr did not know before to be
    /// enrolled from the terminal in `signInPane`: true once it is there,
    /// false when that terminal closes without one or after a quarter of an hour.
    private func waitForGrazrAccount(
        named name: String, besides known: Set<String>, signInPane: String, on device: Device
    ) async -> Bool {
        let service = service(for: device)
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await loadGrazrReport(deviceID: device.id)
            let accounts = session(device.id).grazrReport?.accounts ?? []
            if accounts.contains(where: { $0.name == name && !known.contains($0.id) }) { return true }
            if (try? await service.readPane(paneID: signInPane)) == nil { return false }
        }
        return false
    }

    /// Signs `account` in for pinned agents, in a terminal on the device:
    /// `claude setup-token` in the browser makes a long-lived token, and
    /// grazr stores what you paste. With `pinPaneID`, that pane is pinned to
    /// the account once the token is in. The token stays on the device;
    /// HerdrM never sees it.
    func setUpGrazrToken(
        _ account: GrazrAccount, on device: Device, workspaceID: String? = nil, pinPaneID: String? = nil
    ) {
        Task {
            await openGrazrTerminal(
                install: Grazr.installTokenCommand,
                invocation: Grazr.tokenInvocation(accountID: account.id, paneID: pinPaneID),
                label: String(localized: "grazr sign-in"),
                on: device,
                workspaceID: workspaceID
            )
        }
    }

    /// Pins the agent in `paneID` to `account`, or back to the shared rotation
    /// when nil. Claude there moves when it next starts. An account not
    /// signed in for pinned agents yet is signed in first, in a terminal.
    func pinGrazrAccount(
        _ account: GrazrAccount?, paneID: String, on device: Device, workspaceID: String? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        if let account, !account.hasToken(now: Date()) {
            setUpGrazrToken(account, on: device, workspaceID: workspaceID, pinPaneID: paneID)
            onFinish?()
            return
        }
        let title = account.map { String(localized: "grazr: pin to \($0.name)") }
            ?? String(localized: "grazr: back to the shared rotation")
        Task {
            defer { onFinish?() }
            if let account {
                guard await pinGrazrPane(paneID, to: account, on: device) else { return }
            } else {
                guard await runGrazrPins(Grazr.unpinCommand(paneID: paneID), title: title, on: device, successBody: nil)
                else { return }
            }
            NotificationManager.shared.postPluginResult(
                title: title, body: String(localized: "Applies when Claude next starts in that pane"),
                deviceName: device.name
            )
            await refresh(device.id)
        }
    }

    /// Pins `paneID` to `account`, putting grazr's `claude` shim in place
    /// first when the device does not have it yet: without it a pin waits.
    private func pinGrazrPane(_ paneID: String, to account: GrazrAccount, on device: Device) async -> Bool {
        if session(device.id).grazrReport?.pinsInstalled != true {
            guard await runGrazrPins(
                Grazr.installPinsCommand,
                title: String(localized: "grazr: pin support"), on: device,
                successBody: String(localized: "Installed. New panes on \(device.name) run Claude through grazr")
            ) else { return false }
        }
        return await runGrazrPins(
            Grazr.pinCommand(paneID: paneID, accountID: account.id),
            title: String(localized: "grazr: pin to \(account.name)"), on: device, successBody: nil
        )
    }

    /// Waits for `account` to be signed in for pinned agents from the
    /// terminal in `signInPane`: true once grazr has its token, false when
    /// that terminal closes without one or after a quarter of an hour.
    private func waitForGrazrToken(_ account: GrazrAccount, signInPane: String, on device: Device) async -> Bool {
        let service = service(for: device)
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await loadGrazrReport(deviceID: device.id)
            if session(device.id).grazrReport?.accounts.first(where: { $0.id == account.id })?.hasToken(now: Date()) == true {
                return true
            }
            if (try? await service.readPane(paneID: signInPane)) == nil { return false }
        }
        return false
    }

    /// Runs one of grazr's pin commands, says how it went, and rereads grazr.
    @discardableResult
    private func runGrazrPins(_ command: String, title: String, on device: Device, successBody: String?) async -> Bool {
        var ok = false
        do {
            let output = try await DeviceFileService(device: device).run(command)
            let result = try JSONDecoder().decode(GrazrSwitchResult.self, from: output)
            ok = result.ok
            if result.ok {
                if let successBody {
                    NotificationManager.shared.postPluginResult(title: title, body: successBody, deviceName: device.name)
                }
            } else {
                actionError = result.summary.map { "\(title): \($0)" } ?? String(localized: "\(title) failed")
            }
        } catch {
            actionError = actionErrorMessage(error, device: device)
        }
        await loadGrazrReport(deviceID: device.id)
        return ok
    }

    /// A terminal tab on the device running one of grazr's interactive
    /// scripts, written there first so the tab shows one short line. Returns
    /// the tab's pane, nil when it could not be opened.
    @discardableResult
    private func openGrazrTerminal(
        install: String, invocation: String, label: String, on device: Device, workspaceID: String?
    ) async -> String? {
        let workspaceID = workspaceID
            ?? selectedSpace.flatMap { $0.deviceID == device.id ? $0.workspaceID : nil }
            ?? session(device.id).workspaces.first?.workspaceID
        do {
            _ = try await DeviceFileService(device: device).run(install)
            let service = service(for: device)
            let paneID = try await service.createTab(
                workspaceID: workspaceID,
                cwd: nil,
                label: label
            )
            // Typed once the shell has drawn its prompt; a prompt still
            // starting up can drop what arrives before it.
            for _ in 0..<30 {
                let screen = try? await service.readPane(paneID: paneID)
                if screen?.text.contains(where: { !$0.isWhitespace }) == true { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try await service.sendInput(paneID: paneID, text: invocation)
            try await service.sendKeys(paneID: paneID, keys: ["enter"])
            await refresh(device.id)
            grazrAccountsDevice = nil
            isFileManagerActive = false
            if let workspaceID {
                selectedSpace = SpaceRef(deviceID: device.id, workspaceID: workspaceID)
            }
            selectedPane = PaneRef(deviceID: device.id, paneID: paneID)
            selectedShellID = nil
            return paneID
        } catch {
            actionError = actionErrorMessage(error, device: device)
            return nil
        }
    }

    private func loadAgentCatalog(deviceID: UUID, using service: HerdrService) async {
        sessions[deviceID]?.agentCatalog = .loading
        do {
            let manifests = try await service.agentManifests()
            sessions[deviceID]?.attachmentCapabilities =
                AgentAttachmentCapabilityRegistry(manifests: manifests)
            let advertised = manifests.map(\.agent)
            let catalogDevice = await service.device
            if case .tailcat = catalogDevice.kind {
                // Tailcat carries only the RPC socket, with no remote shell.
                sessions[deviceID]?.agentCatalog = .loaded(kinds: advertised)
            } else {
                // Herdr supports OMP through its lifecycle extension, so it has
                // no screen-detection manifest in server.agent_manifests.
                let found = try await service.installedAgents(
                    from: advertised,
                    includingIntegrationKinds: ["omp"],
                    overrides: catalogDevice.isLocal ? AgentBinaryOverrides.load() : [:]
                )
                sessions[deviceID]?.agentCatalog = .loaded(
                    kinds: found.map(\.kind),
                    paths: Dictionary(uniqueKeysWithValues: found.map { ($0.kind, $0.path) })
                )
            }
        } catch {
            sessions[deviceID]?.agentCatalog = .failed(error.localizedDescription)
        }
    }

    func reloadAgentCatalog(deviceID: UUID) {
        guard let device = device(deviceID) else { return }
        let service = service(for: device)
        Task { await loadAgentCatalog(deviceID: deviceID, using: service) }
    }

    /// Tears down every live tunnel. Awaited from the app's terminate hook — `stopSession`
    /// fires its disconnect in a detached `Task`, which never runs when the process is exiting.
    func shutdownAllSessions() async {
        refreshDebounces.values.forEach { $0.cancel() }
        refreshDebounces.removeAll()
        refreshDebounceTokens.removeAll()
        refreshDebouncePending.removeAll()
        refreshFailures.removeAll()
        conversationViewportMutations.discardPending()
        conversationHistory.stop()
        await claudeTranscripts.stopAll()
        let live = services
        services.removeAll()
        sessionTasks.values.forEach { $0.cancel() }
        sessionTasks.removeAll()
        for service in live.values {
            await service.disconnect()
        }
    }

    private func stopSession(_ id: UUID) {
        let service = detachSession(id)
        Task { await service?.disconnect() }
    }

    /// Cancels a device's session and drops its state, returning the service
    /// still to be disconnected. Callers that must order the disconnect before a
    /// restart await it themselves instead of firing it detached.
    private func detachSession(_ id: UUID) -> HerdrService? {
        sessionTasks[id]?.cancel()
        sessionTasks[id] = nil
        refreshDebounces[id]?.cancel()
        refreshDebounces[id] = nil
        refreshDebounceTokens[id] = nil
        refreshDebouncePending.remove(id)
        refreshFailures[id] = nil
        snapshotRefreshTasks[id]?.cancel()
        snapshotRefreshTasks[id] = nil
        snapshotRefreshTokens[id] = nil
        refreshRequested.remove(id)
        statusGenerations[id] = nil
        previousStatuses[id] = nil
        let service = services[id]
        services[id] = nil
        sessions[id] = nil
        return service
    }

    func addDevice(name: String, sshTarget: String, sessionName: String? = nil) {
        let device = Device(name: name, kind: .ssh(target: sshTarget), sessionName: sessionName)
        devices.append(device)
        store.save(devices)
        startSession(device)
        probeOSIfNeeded(device)
        setDeviceFilter(device.id)
    }

    /// Adds a tailcat-tunnel device. The token is a bearer credential and goes
    /// straight to the Keychain — devices.json never sees it.
    func addTailcatDevice(name: String, token: String) {
        let device = Device(name: name, kind: .tailcat)
        do {
            try TailcatCredentialStore.setToken(token, for: device.id)
        } catch {
            actionError = error.localizedDescription
            return
        }
        devices.append(device)
        store.save(devices)
        startSession(device)
        setDeviceFilter(device.id)
    }

    /// Loads the tailcat client public key, generating the key on first use.
    func loadTailcatClientPublicKey() {
        guard tailcatClientPublicKey == nil else { return }
        do {
            tailcatClientPublicKey = try TailcatClientKeyStore.publicKey()
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Replaces the tailcat client key and reconnects every tailcat device so
    /// its bridge comes back up with the new identity.
    func regenerateTailcatClientKey() {
        do {
            tailcatClientPublicKey = try TailcatClientKeyStore.regenerate()
        } catch {
            actionError = error.localizedDescription
            return
        }
        let ids = devices.filter(\.isTailcat).map(\.id)
        let stale = ids.compactMap { detachSession($0) }
        Task { [weak self] in
            // A live bridge is reused as-is by ensureUp, so it must be gone
            // before the new sessions connect — await the teardown rather than
            // let stopSession's detached disconnect race the restart.
            for service in stale { await service.disconnect() }
            for id in ids { await TailcatBridgeManager.shared.tearDown(deviceID: id) }
            guard let self else { return }
            for id in ids {
                if let device = self.device(id) { self.startSession(device) }
            }
        }
    }

    func saveSSHPassword(_ password: String, for request: SSHAuthenticationRequest) {
        guard !password.isEmpty,
              let device = device(request.deviceID),
              device.sshTarget == request.target
        else { return }
        do {
            try SSHCredentialStore.setPassword(password, for: device.id)
            sshAuthenticationRequest = nil
            stopSession(device.id)
            startSession(device)
            probeOSIfNeeded(device)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Leaves the device disconnected but recoverable; the reconnect loop stopped at the prompt.
    func cancelSSHAuthentication(for request: SSHAuthenticationRequest) {
        sshAuthenticationRequest = nil
        sessions[request.deviceID]?.connection =
            .failed(String(localized: "Authentication cancelled — choose Reconnect to try again"))
    }

    var hasReconnectableDevice: Bool {
        devicesInScope.contains { isFailed($0.id) }
    }

    func reconnectFailedDevices() {
        for device in devicesInScope where isFailed(device.id) {
            stopSession(device.id)
            startSession(device)
            probeOSIfNeeded(device)
        }
        // Reconnect is also the natural moment to pick up a named session that
        // started (or dropped) since launch (issue #81).
        refreshNamedSessions()
    }

    private func isFailed(_ deviceID: UUID) -> Bool {
        if case .failed = session(deviceID).connection { return true }
        return false
    }

    /// Renames a device and/or updates its SSH target (e.g. after an IP change)
    /// or the remote herdr session it talks to (issue #190).
    func updateDevice(_ id: UUID, name: String, sshTarget: String, sessionName: String? = nil) {
        guard let index = devices.firstIndex(where: { $0.id == id }), !devices[index].isLocal else { return }
        let targetChanged = devices[index].sshTarget != sshTarget
        let session = Device.normalizedSessionName(sessionName)
        let sessionChanged = devices[index].sessionName != session
        devices[index].name = name
        if targetChanged {
            removeSSHPassword(for: id)
            devices[index].kind = .ssh(target: sshTarget)
            devices[index].osID = nil
        }
        // Another session is another herdr server: its panes, unread results and
        // tunnel all start over. The host and its stored password stay.
        devices[index].sessionName = session
        if targetChanged || sessionChanged {
            forgetAttention(on: id)
            stopSession(id)
            startSession(devices[index])
            probeOSIfNeeded(devices[index])
        }
        store.save(devices)
    }

    /// Live named sessions on an SSH device's host, for the Edit Device picker.
    /// Reuses the device's own tunnel actor, so its credentials and platform probe.
    func remoteNamedSessions(for id: UUID) async throws -> [String] {
        guard let device = device(id), device.sshTarget != nil else { return [] }
        return try await service(for: device).remoteNamedSessions()
    }

    /// Renames a tailcat device and/or replaces its token. A new token
    /// reconnects the device so its bridge comes back up with it.
    func updateTailcatDevice(_ id: UUID, name: String, token: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].isTailcat else { return }
        let stored = (try? TailcatCredentialStore.token(for: id)) ?? nil
        if stored != token {
            do {
                try TailcatCredentialStore.setToken(token, for: id)
            } catch {
                actionError = error.localizedDescription
                return
            }
            let stale = detachSession(id)
            Task { [weak self] in
                // A live bridge is reused as-is by ensureUp, so it must be gone
                // before the session reconnects with the new token.
                await stale?.disconnect()
                await TailcatBridgeManager.shared.tearDown(deviceID: id)
                guard let self, let device = self.device(id) else { return }
                self.startSession(device)
            }
        }
        devices[index].name = name
        store.save(devices)
    }

    func removeDevice(_ device: Device) {
        guard !device.isLocal else { return }
        removeSSHPassword(for: device.id)
        TailcatCredentialStore.removeToken(for: device.id)
        if sshAuthenticationRequest?.deviceID == device.id { sshAuthenticationRequest = nil }
        stopSession(device.id)
        forgetAttention(on: device.id)
        attachSessions.removeAll { $0.device.id == device.id }
        forgetRecentPanes(on: device.id)
        devices.removeAll { $0.id == device.id }
        store.save(devices)
        if deviceFilter == device.id { deviceFilter = nil }
        if selectedSpace?.deviceID == device.id { selectedSpace = nil }
        if selectedPane?.deviceID == device.id {
            selectedPane = preferredVisibleAgent()?.ref ?? firstVisiblePaneRef
        }
    }

    // MARK: - Refresh

    @discardableResult
    func refresh(_ deviceID: UUID) async -> Bool {
        refreshRequested.insert(deviceID)
        if let task = snapshotRefreshTasks[deviceID] {
            return await task.value
        }
        let token = UUID()
        snapshotRefreshTokens[deviceID] = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            var latestSucceeded = false
            while !Task.isCancelled, self.refreshRequested.remove(deviceID) != nil {
                latestSucceeded = await self.performRefresh(deviceID)
            }
            if self.snapshotRefreshTokens[deviceID] == token {
                self.snapshotRefreshTokens[deviceID] = nil
                self.snapshotRefreshTasks[deviceID] = nil
            }
            return latestSucceeded
        }
        snapshotRefreshTasks[deviceID] = task
        return await task.value
    }

    private func performRefresh(_ deviceID: UUID) async -> Bool {
        guard let device = device(deviceID), let service = services[deviceID] else {
            return false
        }
        let statusGeneration = statusGenerations[deviceID, default: 0]
        do {
            let snapshot = try await service.snapshot()
            guard services[deviceID] === service, sessions[deviceID] != nil else {
                return false
            }
            guard statusGenerations[deviceID, default: 0] == statusGeneration else {
                // A direct status event overtook this request on the separate
                // event connection. Discard the older snapshot and let the
                // refresh drain fetch one after that event.
                refreshRequested.insert(deviceID)
                return true
            }
            let completed = updateSnapshotAttention(
                agents: snapshot.agents,
                deviceID: device.id
            )
            notifyTransitions(
                device: device,
                from: previousStatuses[deviceID] ?? [:],
                to: snapshot.agents,
                workspaces: snapshot.workspaces,
                tabs: snapshot.tabs ?? [],
                completedPaneIDs: completed
            )
            autoSwitchModels(device: device, agents: snapshot.agents)
            previousStatuses[deviceID] = Dictionary(
                uniqueKeysWithValues: snapshot.agents.map { ($0.paneID, $0.status) }
            )
            observeActivity(snapshot.agents, deviceID: deviceID)
            sessions[deviceID]?.agents = snapshot.agents
            sessions[deviceID]?.workspaces = snapshot.workspaces
            sessions[deviceID]?.tabs = TabReorder.ordered(
                snapshot.tabs ?? [],
                workspaces: snapshot.workspaces
            )
            sessions[deviceID]?.panes = snapshot.ordinaryTerminalPanes
            seedRecentLaunches(deviceID: deviceID)
            let paneIDs = Set((snapshot.panes ?? []).map(\.paneID))
                .union(snapshot.agents.map(\.paneID))
            // Drop kept-alive attaches whose pane is gone (closed). A pane only taken
            // over by another client still exists, so it stays — its Reconnect overlay
            // needs the kept-alive child to rebuild the attach. An attach whose pane
            // changed kind (a shell that became an agent) goes too: the pane now has a
            // different entry, and two live attaches would share one slot of a tab layout.
            attachSessions.removeAll {
                $0.device.id == deviceID
                    && (!paneIDs.contains($0.ref.paneID) || attachedEntry(for: $0.ref)?.id != $0.id)
            }
            pruneRecentPanes(deviceID: deviceID, keeping: paneIDs)
            if let tabs = snapshot.tabs {
                let tabIDs = Set(tabs.map(\.tabID))
                tabLayouts = tabLayouts.filter { $0.key.deviceID != deviceID || tabIDs.contains($0.key.tabID) }
            }
            if let selected = selectedPane, selected.deviceID == deviceID,
               !paneIDs.contains(selected.paneID) {
                selectedPane = nil
            }
            if let space = selectedSpace, space.deviceID == deviceID,
               !snapshot.workspaces.contains(where: { $0.workspaceID == space.workspaceID }) {
                selectedSpace = nil
            }
            if selectedPane == nil {
                if let focusedPaneID = snapshot.focusedPaneID,
                   paneIDs.contains(focusedPaneID),
                   deviceFilter == nil || deviceFilter == deviceID {
                    let focused = PaneRef(deviceID: deviceID, paneID: focusedPaneID)
                    if selectedSpace == nil
                        || selectedAttachedEntry.map({
                            $0.ref == focused && $0.workspaceID == selectedSpace?.workspaceID
                        }) == true {
                        selectedPane = focused
                    }
                }
                if selectedPane == nil {
                    selectedPane = preferredVisibleAgent()?.ref ?? firstVisiblePaneRef
                }
            }
            return true
        } catch {
            // A snapshot is one request on an otherwise live session. The
            // event/connect loop owns connection health and will mark the
            // device failed if the transport itself is gone.
            return false
        }
    }

    func scheduleRefresh(_ deviceID: UUID, delayNanoseconds: UInt64 = 200_000_000) {
        // Coalesce from the leading edge instead of resetting the timer for
        // every event. A busy pane can emit continuously; a trailing debounce
        // would never fire until output stopped, hiding the working state.
        guard refreshDebounces[deviceID] == nil else {
            refreshDebouncePending.insert(deviceID)
            return
        }
        let token = UUID()
        refreshDebounceTokens[deviceID] = token
        refreshDebounces[deviceID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self, !Task.isCancelled,
                  self.refreshDebounceTokens[deviceID] == token
            else { return }
            let succeeded: Bool
            if case .connected = self.session(deviceID).connection,
               self.services[deviceID] != nil {
                succeeded = await self.refresh(deviceID)
            } else {
                succeeded = false
            }
            if self.refreshDebounceTokens[deviceID] == token {
                let needsTrailing = self.refreshDebouncePending.remove(deviceID) != nil
                self.refreshDebounceTokens[deviceID] = nil
                self.refreshDebounces[deviceID] = nil
                guard case .connected = self.session(deviceID).connection,
                      self.services[deviceID] != nil else { return }
                if !succeeded {
                    // The completion event may be the last event. Retry its
                    // confirmation snapshot without polling at the event rate,
                    // backing off (2 s, 4 s, … 60 s) while it keeps failing.
                    let failures = (self.refreshFailures[deviceID] ?? 0) + 1
                    self.refreshFailures[deviceID] = failures
                    let seconds = min(60, 2 << min(failures - 1, 5))
                    self.scheduleRefresh(deviceID, delayNanoseconds: UInt64(seconds) * 1_000_000_000)
                    return
                }
                self.refreshFailures[deviceID] = nil
                if needsTrailing {
                    self.scheduleRefresh(deviceID)
                }
            }
        }
    }

    private func refreshImmediately(_ deviceID: UUID) async -> Bool {
        refreshDebounces[deviceID]?.cancel()
        refreshDebounces[deviceID] = nil
        refreshDebounceTokens[deviceID] = nil
        refreshDebouncePending.remove(deviceID)
        return await refresh(deviceID)
    }

    @discardableResult
    func applyAgentStatusEvent(_ event: HerdrEvent, deviceID: UUID) -> Bool {
        guard let paneID = event.payload["data"]?["pane_id"]?.stringValue,
              let statusRaw = event.payload["data"]?["agent_status"]?.stringValue,
              let device = device(deviceID),
              var state = sessions[deviceID],
              let index = state.agents.firstIndex(where: { $0.paneID == paneID })
        else { return false }

        let status = AgentStatus(wire: statusRaw)
        guard state.agents[index].status != status else { return true }
        let previous = previousStatuses[deviceID] ?? [:]
        state.agents[index] = state.agents[index].updatingStatus(status)
        // Status events carry no completion sequence. In particular, an idle
        // recovery event must not reuse the prior done sequence as a read ack.
        state.agents[index].completionSeq = nil
        // Older servers have no completion sequence. Retain active-state
        // evidence even when the event arrives between two snapshots; done
        // still waits for the snapshot and cannot consume a completion here.
        completionTrackers[deviceID]?.observeActivity(paneID: paneID, status: status)
        updateUnreadAgents(
            previous: previous,
            agents: state.agents,
            deviceID: deviceID,
            completedPaneIDs: []
        )
        notifyTransitions(
            device: device,
            from: previous,
            to: state.agents,
            workspaces: state.workspaces,
            tabs: state.tabs,
            completedPaneIDs: []
        )
        autoSwitchModels(device: device, agents: state.agents)
        var nextStatuses = previous
        nextStatuses[paneID] = status
        previousStatuses[deviceID] = nextStatuses
        recordActivity(key: AgentActivity.key(deviceID: deviceID, paneID: paneID), at: Date())
        statusGenerations[deviceID, default: 0] &+= 1
        sessions[deviceID] = state
        return true
    }

    private func statusSubscriptionPaneIDs(_ deviceID: UUID) -> [String] {
        Array(Set(
            session(deviceID).agents.map(\.paneID)
                + session(deviceID).panes.map(\.paneID)
        )).sorted()
    }

    private static let paneTopologyEventKinds: Set<String> = [
        "pane.created",
        "pane.closed",
        "pane.moved",
        "pane.agent_detected",
    ]

    /// Blocked events can notify immediately. Completion notifications wait for
    /// a snapshot with a new completion sequence, rather than a replayed status.
    private func notifyTransitions(
        device: Device,
        from previous: [String: AgentStatus],
        to agents: [AgentInfo],
        workspaces: [WorkspaceInfo],
        tabs: [TabInfo],
        completedPaneIDs: Set<String>
    ) {
        for agent in agents {
            let newlyBlocked = agent.status == .blocked
                && previous[agent.paneID] != nil && previous[agent.paneID] != .blocked
            guard newlyBlocked || completedPaneIDs.contains(agent.paneID) else { continue }
            let tabLabel = tabs.first { $0.tabID == agent.tabID }?.customLabel
            NotificationManager.shared.post(
                agent: agent,
                title: agent.title(tabLabel: tabLabel),
                status: agent.status,
                deviceID: device.id,
                deviceName: device.name,
                spaceName: workspaces.first { $0.workspaceID == agent.workspaceID }?.label ?? agent.workspaceID
            )
        }
    }

    // MARK: - Automatic model switch (grazr)

    /// Settings › Agents: answer Claude's usage-credits dialog by switching model.
    static let autoModelSwitchKey = "grazr.autoModelSwitch"
    /// Keep every device's grazr on one order and active account (`GrazrSyncCoordinator`).
    static let syncAccountsKey = "grazr.syncAccounts"
    /// Set once the user applied the first round (or there was nothing to
    /// approve). Enabled but not applied, a launch shows the preview again.
    static let syncAccountsAppliedKey = "grazr.syncAccounts.applied"
    /// The planner's `lastSeen`/`target`, so a restart tells a device's own
    /// change from a push HerdrM made (JSON).
    static let syncAccountsStateKey = "grazr.syncAccounts.state"
    /// Devices the user left out of the sync (uuid strings). Absent means every device is in.
    static let syncAccountsExcludedKey = "grazr.syncAccounts.excluded"

    /// When the week's Fable allowance is spent, Claude Code stops before its
    /// next request and asks whether to switch to its fallback model or pay
    /// for Fable with usage credits. No request fails, so grazr never hears of
    /// it, and an unattended agent waits on the dialog. herdr reports the pane
    /// as blocked; with the setting on, on a device that runs grazr, each
    /// Claude pane that turns blocked is read once and answered with the
    /// switch, so the agent keeps working.
    private func autoSwitchModels(device: Device, agents: [AgentInfo]) {
        let blocked = Set(agents.filter { $0.status == .blocked && $0.agent == "claude" }.map(\.paneID))
        let checked = modelSwitchChecked[device.id, default: []].intersection(blocked)
        modelSwitchChecked[device.id] = checked
        guard UserDefaults.standard.bool(forKey: Self.autoModelSwitchKey),
              session(device.id).usesGrazr
        else { return }
        for paneID in blocked.subtracting(checked) {
            modelSwitchChecked[device.id, default: []].insert(paneID)
            Task { await self.answerModelSwitchPrompt(paneID: paneID, device: device) }
        }
    }

    /// Presses Enter on the dialog, only while its focused option is the switch
    /// to another model, the one choice that spends nothing. The dialog first
    /// checks the credit balance and ignores keys for a moment after each step
    /// appears, so the option must read the same on two looks a second apart
    /// before a key goes in, and a key it swallowed is sent again.
    private func answerModelSwitchPrompt(paneID: String, device: Device) async {
        var lastSeen: String?
        var presses = 0
        var target: String?
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let service = services[device.id],
                  let screen = try? await service.readPaneText(paneID: paneID)
            else { return }
            guard ModelSwitchPrompt.isShowing(in: screen) else {
                if let target { reportModelSwitch(to: target, paneID: paneID, device: device) }
                return
            }
            guard let seen = ModelSwitchPrompt.switchTarget(in: screen) else {
                lastSeen = nil
                continue
            }
            guard seen == lastSeen, presses < 3 else {
                lastSeen = seen
                continue
            }
            do {
                try await service.sendKeys(paneID: paneID, keys: ["enter"])
            } catch {
                return
            }
            presses += 1
            target = seen
            // A key the dialog swallowed is sent again, after two more looks.
            lastSeen = nil
        }
    }

    private func reportModelSwitch(to model: String, paneID: String, device: Device) {
        let state = session(device.id)
        let agent = state.agents.first { $0.paneID == paneID }
        let tabLabel = agent.flatMap { agent in state.tabs.first { $0.tabID == agent.tabID }?.customLabel }
        let name = agent?.title(tabLabel: tabLabel) ?? paneID
        NotificationManager.shared.postPluginResult(
            title: String(localized: "grazr: \(name) switched to \(model)"),
            body: String(localized: "Its Fable allowance ran out and usage credits are off, so it continues on \(model)."),
            deviceName: device.name
        )
    }

    /// Sniffs the device OS once (for the OS brand icon) and persists it.
    private func probeOSIfNeeded(_ device: Device) {
        guard device.osID == nil, let target = device.sshTarget else { return }
        Task {
            guard let os = try? await SSHTunnel.probeOS(
                target: target,
                credentialID: device.id
            ) else { return }
            if let index = self.devices.firstIndex(where: { $0.id == device.id }) {
                self.devices[index].osID = os
                self.store.save(self.devices)
            }
        }
    }

    private static func isSSHAuthenticationFailure(_ error: Error) -> Bool {
        guard let herdrError = error as? HerdrError,
              case .tunnelFailed(let reason) = herdrError
        else { return false }
        return [
            "permission denied",
            "authentication failed",
            "too many authentication failures",
            "no supported authentication methods",
        ].contains { reason.localizedCaseInsensitiveContains($0) }
    }

    private func removeSSHPassword(for deviceID: UUID) {
        do {
            try SSHCredentialStore.removePassword(for: deviceID)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// An action fired while the device session is down surfaces the bare
    /// "connection failed: not connected", which points at nothing. The
    /// reconnect loop already knows why the device is unreachable — say that
    /// instead. (#21)
    func actionErrorMessage(_ error: Error, device: Device) -> String {
        guard let herdrError = error as? HerdrError,
              case .connectionFailed(let reason) = herdrError,
              reason == "not connected"
        else { return error.localizedDescription }
        switch session(device.id).connection {
        case .connecting:
            return String(localized: "Still connecting to \(device.name) — try again in a moment.")
        case .failed(let reason):
            return String(localized: "\(device.name) is unreachable: \(reason)")
        case .idle:
            return String(localized: "\(device.name) isn't connected.")
        case .connected:
            return String(localized: "\(device.name) just reconnected — try again.")
        }
    }

    /// A fresh pane for New Agent: a new tab in the chosen space, or in herdr's
    /// focused one. herdr closes a space with its last pane, so a device can be
    /// left with no space at all, and `tab.create` then fails with
    /// `workspace_not_found`. In that case a space is created (in the home
    /// folder on this Mac) and the agent starts in its first pane.
    private func newAgentPane(
        service: HerdrService,
        device: Device,
        workspaceID: String?,
        kind: String
    ) async throws -> String {
        let label = newAgentLabel(device: device, workspaceID: workspaceID, kind: kind)
        do {
            return try await service.createTab(workspaceID: workspaceID, cwd: nil, label: label)
        } catch HerdrError.rpc(let code, _) where code == "workspace_not_found" && workspaceID == nil {
            let created = try await service.createWorkspace(
                label: nil,
                cwd: device.isLocal ? NSHomeDirectory() : nil
            )
            if let rootPaneID = created.rootPaneID { return rootPaneID }
            return try await service.createTab(workspaceID: created.workspaceID, cwd: nil, label: kind)
        }
    }

    /// The new agent is named after its space (the project), numbered when
    /// the space already has an agent of that name.
    private func newAgentLabel(device: Device, workspaceID: String?, kind: String) -> String {
        let state = session(device.id)
        let space = workspaceID.map { id in state.workspaces.first { $0.workspaceID == id } }
            ?? state.workspaces.first { $0.focused == true }
        let taken = Set(state.agents.map { agent in
            agent.title(tabLabel: state.tabs.first { $0.tabID == agent.tabID }?.customLabel)
        })
        return NewAgentLabel.make(spaceLabel: space?.label, kind: kind, taken: taken)
    }

    // MARK: - Closing

    func requestCloseSpace(_ entry: SpaceEntry) {
        closeRequest = CloseRequest(
            title: String(localized: "Close space \"\(entry.workspace.label)\" on \(entry.device.name)?"),
            message: String(localized: "All terminals and agents in this space will be closed.")
        ) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.service(for: entry.device)
                        .closeWorkspace(workspaceID: entry.workspace.workspaceID)
                    if self.selectedSpace == entry.ref { self.selectedSpace = nil }
                    await self.refresh(entry.device.id)
                } catch {
                    self.actionError = self.actionErrorMessage(error, device: entry.device)
                }
            }
        }
    }

    func requestClosePane(_ ref: PaneRef, name: String, selectAfter: PaneRef? = nil) {
        guard let device = device(ref.deviceID) else { return }
        let message: String
        if let space = spaceClosedWithPane(ref) {
            message = String(localized: "It is the last pane in the space \"\(space)\", so herdr closes the space too. Whatever is running inside it will be terminated.")
        } else {
            message = String(localized: "The pane and whatever is running inside it will be terminated.")
        }
        closeRequest = CloseRequest(
            title: String(localized: "Close \"\(name)\"?"),
            message: message
        ) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.service(for: device).closePane(paneID: ref.paneID)
                    if self.selectedPane == ref { self.selectedPane = selectAfter }
                    await self.refresh(device.id)
                } catch {
                    self.actionError = self.actionErrorMessage(error, device: device)
                }
            }
        }
    }

    /// Closes every space the sidebar lists (the device filter's scope).
    func requestCloseAllSpaces() {
        let spaces = visibleSpaces
        guard !spaces.isEmpty else { return }
        closeRequest = CloseRequest(
            title: String(localized: "Close all \(spaces.count) spaces\(closeAllScope)?"),
            message: String(localized: "Every terminal and agent in them will be closed.")
        ) { [weak self] in
            guard let self else { return }
            self.closeAll(spaces.map { ($0.device, $0.workspace.workspaceID) }) { service, workspaceID in
                try await service.closeWorkspace(workspaceID: workspaceID)
            }
            if let selected = self.selectedSpace, spaces.contains(where: { $0.ref == selected }) {
                self.selectedSpace = nil
            }
        }
    }

    /// Closes every agent the Agents section lists.
    func requestCloseAllAgents() {
        let agents = visibleAgents
        guard !agents.isEmpty else { return }
        closeRequest = CloseRequest(
            title: String(localized: "Close all \(agents.count) agents\(closeAllScope)?"),
            message: String(localized: "Each agent and whatever it is running will be terminated. A space left with no panes closes too.")
        ) { [weak self] in
            self?.closeAll(agents.map { ($0.device, $0.agent.paneID) }) { service, paneID in
                try await service.closePane(paneID: paneID)
            }
        }
    }

    /// Closes every terminal the Terminals section lists.
    func requestCloseAllTerminals() {
        let terminals = visibleTerminals
        guard !terminals.isEmpty else { return }
        closeRequest = CloseRequest(
            title: String(localized: "Close all \(terminals.count) terminals\(closeAllScope)?"),
            message: String(localized: "Each terminal and whatever it is running will be terminated. A space left with no panes closes too.")
        ) { [weak self] in
            self?.closeAll(terminals.map { ($0.device, $0.pane.paneID) }) { service, paneID in
                try await service.closePane(paneID: paneID)
            }
        }
    }

    /// " in Space 3", " on Mac Studio", or nothing for every device.
    private var closeAllScope: String {
        if let space = selectedSpace {
            return String(localized: " in \(spaceName(deviceID: space.deviceID, workspaceID: space.workspaceID))")
        }
        if let device = filteredDevice, devices.count > 1 {
            return String(localized: " on \(device.name)")
        }
        return ""
    }

    /// Runs `close` for each target, device by device, then refreshes each
    /// device once. The first failure is shown; the rest still run.
    private func closeAll(_ targets: [(Device, String)], close: @escaping (HerdrService, String) async throws -> Void) {
        Task {
            var firstError: String?
            var devices: [Device] = []
            for (device, _) in targets where !devices.contains(where: { $0.id == device.id }) {
                devices.append(device)
            }
            for device in devices {
                let service = service(for: device)
                for target in targets where target.0.id == device.id {
                    do {
                        try await close(service, target.1)
                    } catch HerdrError.rpc(let code, _) where code == "pane_not_found" || code == "workspace_not_found" {
                        // Closed already, along with a pane or space closed before it.
                    } catch {
                        if firstError == nil { firstError = actionErrorMessage(error, device: device) }
                    }
                }
                await refresh(device.id)
            }
            if let firstError { actionError = firstError }
        }
    }

    /// The label of the space that closing `ref` would empty, or nil when the
    /// space keeps other panes. herdr removes a space together with its last pane.
    private func spaceClosedWithPane(_ ref: PaneRef) -> String? {
        let state = session(ref.deviceID)
        let workspaceID = state.agents.first { $0.paneID == ref.paneID }?.workspaceID
            ?? state.panes.first { $0.paneID == ref.paneID }?.workspaceID
        guard let workspaceID else { return nil }
        let paneCount = state.agents.filter { $0.workspaceID == workspaceID }.count
            + state.panes.filter { $0.workspaceID == workspaceID }.count
        guard paneCount <= 1 else { return nil }
        return state.workspaces.first { $0.workspaceID == workspaceID }?.label
    }

    // MARK: - Actions

    func renameSpace(_ entry: SpaceEntry, label: String) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label != entry.workspace.label else { return }
        Task {
            do {
                try await service(for: entry.device).renameWorkspace(
                    workspaceID: entry.workspace.workspaceID,
                    label: label
                )
                await refresh(entry.device.id)
            } catch {
                actionError = actionErrorMessage(error, device: entry.device)
            }
        }
    }

    /// Runs a plugin action on the agent's device, as if picked in herdr itself.
    /// herdr's own toasts never reach this window, so the command's last line
    /// comes back as a notification, or as an alert when it failed.
    func runPluginAction(_ action: PluginAction, for entry: AgentEntry) {
        runPluginAction(
            action,
            on: entry.device,
            target: PluginInvocationTarget(
                workspaceID: entry.agent.workspaceID,
                tabID: entry.agent.tabID,
                paneID: entry.agent.paneID
            )
        )
    }

    /// `target` is the agent the action was picked for, nil from a window
    /// that has none. `onFinish` runs once the command is done, either way.
    func runPluginAction(
        _ action: PluginAction,
        on device: Device,
        target: PluginInvocationTarget?,
        onFinish: (() -> Void)? = nil
    ) {
        let service = service(for: device)
        Task {
            defer { onFinish?() }
            do {
                let logID = try await service.invokePluginAction(action, target: target)
                // grazr's swap takes well under a second; give slow ones a while.
                for _ in 0..<60 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    guard let log = try await service.pluginCommandLog(pluginID: action.pluginID, logID: logID),
                          log.isFinished
                    else { continue }
                    if log.succeeded {
                        NotificationManager.shared.postPluginResult(
                            title: action.title,
                            body: log.summary ?? String(localized: "Done"),
                            deviceName: device.name
                        )
                    } else {
                        actionError = log.summary.map { "\(action.title): \($0)" }
                            ?? String(localized: "\(action.title) failed")
                    }
                    break
                }
                await refresh(device.id)
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
            // grazr's own swap moved this device; the others follow.
            if action.pluginID == Grazr.pluginID { grazrSync.kick() }
        }
    }

    func renameAgent(_ entry: AgentEntry, name: String) {
        renameTabLabel(device: entry.device, tabID: entry.agent.tabID, current: entry.title, name: name)
    }

    func renameTerminal(_ entry: TerminalEntry, name: String) {
        guard let tabID = entry.tabID else { return }
        renameTabLabel(device: entry.device, tabID: tabID, current: entry.title, name: name)
    }

    private func renameTabLabel(device: Device, tabID: String, current: String, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != current else { return }
        Task {
            do {
                try await service(for: device).renameTab(tabID: tabID, label: name)
                await refresh(device.id)
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }

    /// Reorders a Space by dropping it on another Space of the same device.
    /// Cross-device drops are ignored; herdr remains the source of truth after refresh.
    func moveSpace(_ source: SpaceEntry, onto target: SpaceEntry, placeAfter: Bool) {
        guard source.device.id == target.device.id else { return }
        // A main checkout brings its worktrees; a drop never splits a group.
        guard let plan = WorktreeGroups.plan(
            moving: source.workspace.workspaceID,
            onto: target.workspace.workspaceID,
            placeAfter: placeAfter,
            workspaces: session(source.device.id).workspaces
        ) else { return }

        if let current = sessions[source.device.id]?.workspaces {
            withAnimation(.easeInOut(duration: 0.2)) {
                sessions[source.device.id]?.workspaces = WorkspaceReorder.applying(
                    current,
                    id: \.workspaceID,
                    plan: plan
                )
            }
        }

        Task {
            do {
                try await service(for: source.device).moveWorkspaceBlock(
                    workspaceIDs: plan.workspaceIDs,
                    beforeWorkspaceID: plan.beforeWorkspaceID
                )
                await refresh(source.device.id)
            } catch {
                await refresh(source.device.id)
                actionError = actionErrorMessage(error, device: source.device)
            }
        }
    }

    /// Reorders an agent tab by dropping it on another agent in the same space.
    /// Cross-space and cross-device drops are ignored (`tab.move` is in-workspace).
    func moveAgent(_ source: AgentEntry, onto target: AgentEntry, placeAfter: Bool) {
        guard source.device.id == target.device.id,
              source.agent.workspaceID == target.agent.workspaceID
        else { return }
        moveTab(
            device: source.device,
            workspaceID: source.agent.workspaceID,
            moving: source.agent.tabID,
            onto: target.agent.tabID,
            placeAfter: placeAfter
        )
    }

    /// Same `tab.move` path as agents. Cross-space / cross-device drops are ignored.
    func moveTerminal(_ source: TerminalEntry, onto target: TerminalEntry, placeAfter: Bool) {
        guard source.device.id == target.device.id,
              source.pane.workspaceID == target.pane.workspaceID,
              let moving = source.tabID,
              let onto = target.tabID
        else { return }
        moveTab(
            device: source.device,
            workspaceID: source.pane.workspaceID,
            moving: moving,
            onto: onto,
            placeAfter: placeAfter
        )
    }

    private func moveTab(
        device: Device,
        workspaceID: String,
        moving: String,
        onto: String,
        placeAfter: Bool
    ) {
        let orderedIDs = orderedTabIDs(deviceID: device.id, workspaceID: workspaceID)
        guard let insertIndex = TabReorder.insertIndex(
            moving: moving,
            onto: onto,
            placeAfter: placeAfter,
            orderedIDs: orderedIDs
        ) else { return }
        guard let plan = WorkspaceReorder.plan(
            moving: moving,
            onto: onto,
            placeAfter: placeAfter,
            orderedIDs: orderedIDs
        ) else { return }

        if let current = sessions[device.id]?.tabs {
            let scoped = current.filter { $0.workspaceID == workspaceID }
            let reordered = WorkspaceReorder.applying(scoped, id: \.tabID, plan: plan)
            withAnimation(.easeInOut(duration: 0.2)) {
                sessions[device.id]?.tabs = Self.replacingTabs(
                    current,
                    workspaceID: workspaceID,
                    with: reordered
                )
            }
        }

        Task {
            do {
                try await service(for: device).moveTab(tabID: moving, insertIndex: insertIndex)
                await refresh(device.id)
            } catch {
                await refresh(device.id)
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }

    private static func replacingTabs(
        _ tabs: [TabInfo],
        workspaceID: String,
        with reordered: [TabInfo]
    ) -> [TabInfo] {
        var result: [TabInfo] = []
        var inserted = false
        for tab in tabs {
            if tab.workspaceID == workspaceID {
                if !inserted {
                    result.append(contentsOf: reordered)
                    inserted = true
                }
            } else {
                result.append(tab)
            }
        }
        if !inserted { result.append(contentsOf: reordered) }
        return result
    }

    /// Creates a workspace rooted at the given directory ("~" expands to the device's
    /// home, local or remote), then goes straight into the New Agent sheet for it.
    func createNewSpace(device: Device, directory: String, label: String?) {
        Task {
            do {
                let service = service(for: device)
                var path = directory.trimmingCharacters(in: .whitespaces)
                // The browser leaves paths slash-terminated; herdr wants them bare.
                while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                if path.isEmpty { path = "~" }
                path = try await service.absolutePath(path)
                let trimmedLabel = label?.trimmingCharacters(in: .whitespaces)
                let created = try await service.createWorkspace(
                    label: (trimmedLabel?.isEmpty ?? true) ? nil : trimmedLabel,
                    cwd: path
                )
                await refresh(device.id)
                selectedSpace = SpaceRef(deviceID: device.id, workspaceID: created.workspaceID)
                showNewAgent = true
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }

    /// Creates a persistent shell tab on the selected Herdr device. Local and
    /// remote terminals use the same server-owned lifecycle and can be detached
    /// and reattached without killing the shell process.
    func startNewTerminal(device: Device, workspaceID: String) {
        Task {
            do {
                let paneID = try await service(for: device).createTab(
                    workspaceID: workspaceID,
                    cwd: nil,
                    label: nil
                )
                await refresh(device.id)
                isFileManagerActive = false
                selectedSpace = SpaceRef(deviceID: device.id, workspaceID: workspaceID)
                selectedPane = PaneRef(deviceID: device.id, paneID: paneID)
                selectedShellID = nil
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }

    /// New Agent: a fresh tab in the space plus agent.start. Agent names are
    /// session-global in herdr, so collisions retry with a unique suffix.
    /// `args` are appended to the kind's command, already tokenized.
    func startNewAgent(
        device: Device,
        kind: String,
        workspaceID: String?,
        args: [String],
        grazrAccount: GrazrAccount? = nil,
        recordedArguments: [String]? = nil,
        closingPane: String? = nil,
        ignoringCapacity: Bool = false
    ) {
        Task {
            // A host whose agents are about to be OOM-killed asks first. A host that
            // cannot be sampled in time starts the agent as before.
            if !ignoringCapacity, let capacity = await hostCapacity(device), capacity.level == .critical {
                capacityWarning = CapacityWarning(
                    title: String(localized: "\(device.name) is full"),
                    message: HostCapacityFormat.summary(capacity, device: device.name)
                        + "\n\n" + HostCapacityFormat.levelHelp(.critical),
                    proceed: { [weak self] in
                        self?.startNewAgent(
                            device: device, kind: kind, workspaceID: workspaceID, args: args,
                            grazrAccount: grazrAccount, recordedArguments: recordedArguments,
                            closingPane: closingPane, ignoringCapacity: true
                        )
                    }
                )
                return
            }
            // An account not signed in for pinned agents yet is signed in
            // first; the agent starts once grazr has the token.
            if let grazrAccount, !grazrAccount.hasToken(now: Date()) {
                guard let signIn = await openGrazrTerminal(
                    install: Grazr.installTokenCommand,
                    invocation: Grazr.tokenInvocation(accountID: grazrAccount.id),
                    label: String(localized: "grazr sign-in"),
                    on: device,
                    workspaceID: workspaceID
                ), await waitForGrazrToken(grazrAccount, signInPane: signIn, on: device)
                else { return }
            }
            let service = service(for: device)
            var createdPane: String?
            do {
                let pane = try await newAgentPane(
                    service: service, device: device, workspaceID: workspaceID, kind: kind
                )
                createdPane = pane
                // Before Claude starts: grazr's shim reads the pin then. A pin
                // that fails leaves the agent on the shared rotation, and says so.
                if let grazrAccount {
                    await pinGrazrPane(pane, to: grazrAccount, on: device)
                }
                do {
                    try await service.startAgent(
                        name: kind,
                        kind: kind,
                        paneID: pane,
                        args: args,
                        waitForShell: true
                    )
                } catch HerdrError.rpc(let code, _) where code == "agent_name_taken" {
                    let suffix = String(UUID().uuidString.prefix(4)).lowercased()
                    try await service.startAgent(
                        name: "\(kind)-\(suffix)",
                        kind: kind,
                        paneID: pane,
                        args: args,
                        waitForShell: true
                    )
                }
                if let closingPane {
                    try? await service.closePane(paneID: closingPane)
                }
                await refresh(device.id)
                recordLaunch(
                    device: device, kind: kind, paneID: pane,
                    arguments: recordedArguments ?? args, grazrAccount: grazrAccount
                )
                isFileManagerActive = false
                selectedPane = PaneRef(deviceID: device.id, paneID: pane)
            } catch {
                if let createdPane {
                    try? await service.closePane(paneID: createdPane)
                }
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }

    /// One sample of `device` for New Agent's capacity check, or nil when the host
    /// is not Linux, cannot be sampled, or takes longer than `timeout`.
    private func hostCapacity(_ device: Device, timeout: Double = 4) async -> HostCapacity? {
        guard MachineStatsStream.isSupported(device) else { return nil }
        return await withTaskGroup(of: HostCapacity?.self) { group in
            group.addTask {
                do {
                    for try await sample in MachineStatsStream.samples(device: device, frames: 1) {
                        return MachineStatsComputer.snapshot(previous: nil, current: sample).capacity
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - Recent launches

    /// Remembers a launch for New Agent's Recent list, by its space's name
    /// and folder, read once the new pane shows up in the snapshot.
    private func recordLaunch(
        device: Device, kind: String, paneID: String, arguments: [String], grazrAccount: GrazrAccount?
    ) {
        let state = session(device.id)
        guard let agent = state.agents.first(where: { $0.paneID == paneID }),
              let space = state.workspaces.first(where: { $0.workspaceID == agent.workspaceID })
        else { return }
        let launch = RecentAgentLaunch(
            deviceID: device.id, kind: kind, spaceLabel: space.label, directory: agent.cwd,
            arguments: arguments, grazrAccountID: grazrAccount?.id, date: Date()
        )
        recentLaunches = RecentAgentLaunches.recording(launch, into: recentLaunches)
        RecentAgentLaunches.save(recentLaunches)
    }

    /// Devices whose running agents were offered to the Recent list this run.
    private var recentSeededDevices: Set<UUID> = []

    /// Once per device and run: agents already running there join the Recent
    /// list (behind recorded launches), with the kind's default arguments.
    private func seedRecentLaunches(deviceID: UUID) {
        guard !recentSeededDevices.contains(deviceID) else { return }
        recentSeededDevices.insert(deviceID)
        let state = session(deviceID)
        let running = state.agents.compactMap { agent -> RecentAgentLaunch? in
            guard let kind = agent.agentKindRaw,
                  let space = state.workspaces.first(where: { $0.workspaceID == agent.workspaceID })
            else { return nil }
            return RecentAgentLaunch(
                deviceID: deviceID, kind: kind, spaceLabel: space.label, directory: agent.cwd,
                arguments: (try? AgentLaunchArguments.tokenize(AgentLaunchArgsStore.resolved(for: kind))) ?? [],
                grazrAccountID: nil, date: Date()
            )
        }
        let seeded = RecentAgentLaunches.seeding(running, into: recentLaunches)
        guard seeded != recentLaunches else { return }
        recentLaunches = seeded
        RecentAgentLaunches.save(recentLaunches)
    }

    func forgetRecentLaunch(_ launch: RecentAgentLaunch) {
        recentLaunches.removeAll { $0.id == launch.id }
        RecentAgentLaunches.save(recentLaunches)
    }

    /// Starts a remembered launch again: same device, agent, arguments and
    /// account, in the space of that name. A space that was closed since is
    /// opened again in the agent's folder. `continueConversation` adds
    /// Claude's `--continue`, which resumes the folder's last conversation.
    func startRecentLaunch(_ launch: RecentAgentLaunch, continueConversation: Bool = false) {
        guard let device = device(launch.deviceID) else { return }
        let state = session(device.id)
        let account = launch.grazrAccountID.flatMap { id in state.grazrReport?.accounts.first { $0.id == id } }
        let args = launch.arguments + (continueConversation ? ["--continue"] : [])
        if let space = state.workspaces.first(where: { $0.label == launch.spaceLabel }) {
            startNewAgent(
                device: device, kind: launch.kind, workspaceID: space.workspaceID, args: args,
                grazrAccount: account, recordedArguments: launch.arguments
            )
            return
        }
        guard let directory = launch.directory else {
            actionError = String(localized: "The space \(launch.spaceLabel) is gone and its folder is unknown.")
            return
        }
        Task {
            do {
                let created = try await service(for: device).createWorkspace(label: launch.spaceLabel, cwd: directory)
                await refresh(device.id)
                // The new space's first pane is a plain shell; the agent gets
                // its own tab, and that shell is closed once it runs.
                startNewAgent(
                    device: device, kind: launch.kind, workspaceID: created.workspaceID, args: args,
                    grazrAccount: account, recordedArguments: launch.arguments, closingPane: created.rootPaneID
                )
            } catch {
                actionError = actionErrorMessage(error, device: device)
            }
        }
    }
}
