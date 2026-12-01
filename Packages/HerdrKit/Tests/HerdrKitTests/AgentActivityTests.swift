import Foundation
import XCTest
@testable import HerdrKit

final class AgentActivityTests: XCTestCase {
    private let local = UUID()
    private let mini = UUID()
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func pane(
        _ id: String, _ status: AgentStatus = .idle, revision: Int? = 1
    ) -> AgentActivity.PaneState {
        .init(paneID: id, status: status, revision: revision)
    }

    private func key(_ id: String, on device: UUID? = nil) -> String {
        AgentActivity.key(deviceID: device ?? local, paneID: id)
    }

    // MARK: - Opening

    func testTouchingAPaneStampsItWithTheTime() {
        var log = AgentActivity()
        log.touch(key("a"), at: at(5))
        XCTAssertEqual(log.date(for: key("a")), at(5))
        XCTAssertNil(log.date(for: key("b")))
    }

    func testTouchingAgainMovesTheStampForward() {
        var log = AgentActivity()
        log.touch(key("a"), at: at(5))
        log.touch(key("a"), at: at(9))
        XCTAssertEqual(log.date(for: key("a")), at(9))
    }

    func testSamePaneIDOnTwoDevicesAreDifferentStamps() {
        var log = AgentActivity()
        log.touch(key("w1:p1", on: local), at: at(1))
        log.touch(key("w1:p1", on: mini), at: at(2))
        XCTAssertEqual(log.date(for: key("w1:p1", on: local)), at(1))
        XCTAssertEqual(log.date(for: key("w1:p1", on: mini)), at(2))
    }

    // MARK: - Observing snapshots

    func testTheFirstSnapshotStampsNothing() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a"), pane("b")], now: at(1))
        XCTAssertNil(log.date(for: key("a")))
        XCTAssertNil(log.date(for: key("b")))
    }

    func testAStatusChangeStampsThatPaneOnly() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a"), pane("b")], now: at(1))
        log.observe(deviceID: local, panes: [pane("a", .working), pane("b")], now: at(2))
        XCTAssertEqual(log.date(for: key("a")), at(2))
        XCTAssertNil(log.date(for: key("b")))
    }

    func testARevisionChangeStampsThatPane() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a", revision: 1)], now: at(1))
        log.observe(deviceID: local, panes: [pane("a", revision: 2)], now: at(2))
        XCTAssertEqual(log.date(for: key("a")), at(2))
    }

    func testAnUnchangedSnapshotStampsNothing() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a", .working, revision: 3)], now: at(1))
        log.observe(deviceID: local, panes: [pane("a", .working, revision: 3)], now: at(2))
        XCTAssertNil(log.date(for: key("a")))
    }

    func testANewPaneAppearingLaterStampsNothingUntilItChanges() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a")], now: at(1))
        log.observe(deviceID: local, panes: [pane("a"), pane("b")], now: at(2))
        XCTAssertNil(log.date(for: key("b")))
        log.observe(deviceID: local, panes: [pane("a"), pane("b", .working)], now: at(3))
        XCTAssertEqual(log.date(for: key("b")), at(3))
    }

    func testDevicesAreObservedIndependently() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a")], now: at(1))
        log.observe(deviceID: mini, panes: [pane("a")], now: at(1))
        log.observe(deviceID: mini, panes: [pane("a", .blocked)], now: at(2))
        XCTAssertEqual(log.date(for: key("a", on: mini)), at(2))
        XCTAssertNil(log.date(for: key("a", on: local)))
    }

    func testAPaneThatLeftAndCameBackIsNotStampedForReturning() {
        var log = AgentActivity()
        log.observe(deviceID: local, panes: [pane("a")], now: at(1))
        log.observe(deviceID: local, panes: [], now: at(2))
        log.observe(deviceID: local, panes: [pane("a", .working)], now: at(3))
        XCTAssertNil(log.date(for: key("a")))
    }

    // MARK: - Bounds and persistence

    func testOnlyTheNewestStampsAreKept() {
        var log = AgentActivity()
        for i in 0..<(AgentActivity.limit + 5) {
            log.touch(key("p\(i)"), at: at(TimeInterval(i)))
        }
        XCTAssertEqual(log.stamps.count, AgentActivity.limit)
        XCTAssertNil(log.date(for: key("p0")))
        XCTAssertNotNil(log.date(for: key("p\(AgentActivity.limit + 4)")))
    }

    func testStampsSurviveSavingAndLoading() throws {
        let suite = "AgentActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var log = AgentActivity()
        log.touch(key("a"), at: at(7))
        log.save(to: defaults)

        let loaded = AgentActivity.load(from: defaults)
        XCTAssertEqual(loaded.date(for: key("a")), at(7))
    }

    func testLoadingFromEmptyDefaultsIsEmpty() throws {
        let suite = "AgentActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(AgentActivity.load(from: defaults).stamps.isEmpty)
    }

    // MARK: - Ordering

    func testMostRecentlyActiveComesFirstAndNeverActiveKeepGivenOrder() {
        var log = AgentActivity()
        log.touch(key("b"), at: at(1))
        log.touch(key("c"), at: at(2))
        let ordered = log.ordered(["a", "b", "c", "d"], key: { self.key($0) })
        XCTAssertEqual(ordered, ["c", "b", "a", "d"])
    }
}
