import Foundation

/// When each agent last had activity, for ⌘K's "most recent first". herdr
/// reports no such time, so it is stamped here: when the user opens an agent,
/// and when a snapshot shows its status or revision changed since the last one.
/// The first snapshot of a pane only records what it looked like, so launching
/// the app does not make every agent look active at once.
public struct AgentActivity: Equatable, Sendable {
    public static let limit = 200
    public static let defaultsKey = "search.agentActivity"

    /// What a snapshot says about one pane; what a change is measured against.
    public struct PaneState: Equatable, Sendable {
        public let paneID: String
        public let status: AgentStatus
        public let revision: Int?

        public init(paneID: String, status: AgentStatus, revision: Int?) {
            self.paneID = paneID
            self.status = status
            self.revision = revision
        }
    }

    public private(set) var stamps: [String: Date] = [:]
    /// Last snapshot per device. Not persisted: a relaunch starts a new baseline.
    private var seen: [UUID: [String: PaneState]] = [:]

    public init() {}

    /// Pane ids like "w1:p1" repeat across devices, so the device is part of the key.
    public static func key(deviceID: UUID, paneID: String) -> String {
        "\(deviceID.uuidString)-\(paneID)"
    }

    public func date(for key: String) -> Date? { stamps[key] }

    public mutating func touch(_ key: String, at date: Date) {
        stamps[key] = date
        trim()
    }

    /// Stamps every pane whose status or revision differs from the device's
    /// previous snapshot. Returns whether any stamp changed.
    @discardableResult
    public mutating func observe(deviceID: UUID, panes: [PaneState], now: Date) -> Bool {
        let previous = seen[deviceID] ?? [:]
        var changed = false
        for pane in panes {
            if let before = previous[pane.paneID], before != pane {
                stamps[Self.key(deviceID: deviceID, paneID: pane.paneID)] = now
                changed = true
            }
        }
        seen[deviceID] = Dictionary(panes.map { ($0.paneID, $0) }, uniquingKeysWith: { _, last in last })
        if changed { trim() }
        return changed
    }

    /// `items` with the most recently active first; the ones never stamped keep
    /// the order they came in, after the stamped ones.
    public func ordered<T>(_ items: [T], key: (T) -> String) -> [T] {
        items.enumerated()
            .sorted { lhs, rhs in
                let d0 = stamps[key(lhs.element)] ?? .distantPast
                let d1 = stamps[key(rhs.element)] ?? .distantPast
                if d0 != d1 { return d0 > d1 }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private mutating func trim() {
        guard stamps.count > Self.limit else { return }
        let keep = stamps.sorted { $0.value > $1.value }.prefix(Self.limit)
        stamps = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    public static func load(from defaults: UserDefaults = .standard) -> AgentActivity {
        var log = AgentActivity()
        guard let data = defaults.data(forKey: defaultsKey),
              let raw = try? JSONDecoder().decode([String: Double].self, from: data)
        else { return log }
        log.stamps = raw.mapValues { Date(timeIntervalSince1970: $0) }
        return log
    }

    public func save(to defaults: UserDefaults = .standard) {
        let raw = stamps.mapValues { $0.timeIntervalSince1970 }
        guard let data = try? JSONEncoder().encode(raw) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
