import XCTest
import HerdrKit
@testable import herdrm

/// The pane that was open when Herdrm quit is open again after it starts, once its
/// device reports it. What the app picks on its own meanwhile never replaces it.
@MainActor
final class LastPaneRestoreTests: XCTestCase {
    private let device = Device.local.id
    private let other = UUID()

    private func suite() throws -> UserDefaults {
        let name = "LastPaneRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func model(recent: UserDefaults) throws -> AppModel {
        let model = AppModel(recentPanesDefaults: recent, attentionDefaults: try suite())
        model.devices = [.local]
        return model
    }

    /// A run of the app in which `panes` were opened in order, then it quit.
    private func quitAfterOpening(_ panes: [String], on deviceID: UUID? = nil) throws -> UserDefaults {
        let defaults = try suite()
        let first = try model(recent: defaults)
        for pane in panes { first.selectedPane = PaneRef(deviceID: deviceID ?? device, paneID: pane) }
        return defaults
    }

    func testTheLastOpenPaneIsOpenAgainOnceItsDeviceReports() throws {
        let defaults = try quitAfterOpening(["w1:p1", "w1:p2", "w1:p3"])
        let relaunched = try model(recent: defaults)
        XCTAssertNil(relaunched.selectedPane)

        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1", "w1:p2", "w1:p3"])

        XCTAssertEqual(relaunched.selectedPane, PaneRef(deviceID: device, paneID: "w1:p3"))
    }

    func testAPaneThatIsGoneLeavesTheSelectionToTheUsualChoice() throws {
        let defaults = try quitAfterOpening(["w1:p1", "w1:p2"])
        let relaunched = try model(recent: defaults)

        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])
        XCTAssertNil(relaunched.selectedPane)

        // A later snapshot does not bring it back.
        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1", "w1:p2"])
        XCTAssertNil(relaunched.selectedPane)
    }

    func testAnotherDevicesSnapshotDoesNotUseItUp() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)

        relaunched.restoreLaunchPane(deviceID: other, paneIDs: ["w1:p1"])
        XCTAssertNil(relaunched.selectedPane, "a pane id from another device is another pane")

        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])
        XCTAssertEqual(relaunched.selectedPane, PaneRef(deviceID: device, paneID: "w1:p1"))
    }

    func testWhereYouGoYourselfBeforeItArrivesIsKept() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)

        relaunched.selectedPane = PaneRef(deviceID: device, paneID: "w1:p9")
        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1", "w1:p9"])

        XCTAssertEqual(relaunched.selectedPane, PaneRef(deviceID: device, paneID: "w1:p9"))
    }

    func testWhatTheAppPicksOnItsOwnNeitherBlocksNorReplacesIt() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)

        // The first snapshot of another device already has a focused pane.
        relaunched.autoSelectPane(PaneRef(deviceID: other, paneID: "w9:p9"))
        XCTAssertEqual(relaunched.recentPanes.first, RecentPane(deviceID: device, paneID: "w1:p1"),
                       "the automatic choice is not what you last opened")

        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])

        XCTAssertEqual(relaunched.selectedPane, PaneRef(deviceID: device, paneID: "w1:p1"))
    }

    func testTheSavedPaneSurvivesAQuitBeforeItsDeviceReports() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)
        relaunched.autoSelectPane(PaneRef(deviceID: other, paneID: "w9:p9"))

        let again = try model(recent: defaults)
        again.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])

        XCTAssertEqual(again.selectedPane, PaneRef(deviceID: device, paneID: "w1:p1"))
    }

    func testADeviceFilterOnAnotherDeviceIsRespected() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)
        relaunched.deviceFilter = other

        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])

        XCTAssertNil(relaunched.selectedPane)
    }

    func testNothingToRestoreOnAFirstRun() throws {
        let fresh = try model(recent: try suite())

        fresh.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1"])

        XCTAssertNil(fresh.selectedPane)
    }

    func testAfterTheRestoreOpeningPanesIsRecordedAsUsual() throws {
        let defaults = try quitAfterOpening(["w1:p1"])
        let relaunched = try model(recent: defaults)
        relaunched.restoreLaunchPane(deviceID: device, paneIDs: ["w1:p1", "w1:p2"])

        relaunched.selectedPane = PaneRef(deviceID: device, paneID: "w1:p2")

        XCTAssertEqual(relaunched.recentPanes.first, RecentPane(deviceID: device, paneID: "w1:p2"))
    }
}
