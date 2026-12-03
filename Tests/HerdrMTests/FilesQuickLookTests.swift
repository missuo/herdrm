import Foundation
import HerdrKit
import Testing
@testable import herdrm

/// Files → Quick Look: Space or the pane's Quick Look button previews the
/// selected local files. A remote file is not on this Mac, so there is nothing to preview.
@MainActor
final class FakeQuickLook: QuickLookPresenting {
    private(set) var toggled: [[URL]] = []
    private(set) var updated: [[URL]] = []
    var isVisible = false

    func toggle(_ urls: [URL], owner: AnyObject) {
        toggled.append(urls)
        isVisible.toggle()
    }

    func update(_ urls: [URL], owner: AnyObject) {
        // Like the real previewer: a closed preview stays closed.
        guard isVisible else { return }
        updated.append(urls)
    }
}

@Suite(.serialized) @MainActor
struct FilesQuickLookTests {
    private static let listing = DeviceDirectoryListing(path: "/work", entries: [
        DeviceFileEntry(name: "a.png", path: "/work/a.png", kind: .regularFile),
        DeviceFileEntry(name: "dir", path: "/work/dir", kind: .directory),
        DeviceFileEntry(name: "b.pdf", path: "/work/b.pdf", kind: .regularFile),
    ])

    private func browser(_ device: Device = .local, preview: FakeQuickLook) async -> DeviceFileBrowserModel {
        let browser = DeviceFileBrowserModel(
            listDirectory: { _, _, _ in Self.listing },
            quickLook: preview
        )
        await browser.configure(for: device)
        return browser
    }

    @Test func nothingSelectedMeansNothingToPreview() async {
        let preview = FakeQuickLook()
        let browser = await browser(preview: preview)

        #expect(!browser.canQuickLook)
        browser.toggleQuickLook()
        #expect(preview.toggled.isEmpty)
    }

    @Test func selectedLocalFilesPreviewInListingOrder() async {
        let preview = FakeQuickLook()
        let browser = await browser(preview: preview)
        browser.selectedPaths = ["/work/b.pdf", "/work/a.png"]

        #expect(browser.canQuickLook)
        browser.toggleQuickLook()

        #expect(preview.toggled == [[URL(fileURLWithPath: "/work/a.png"), URL(fileURLWithPath: "/work/b.pdf")]])
    }

    @Test func aRemoteFileCannotBePreviewed() async {
        let preview = FakeQuickLook()
        let remote = Device(name: "R", kind: .ssh(target: "u@h"))
        let browser = await browser(remote, preview: preview)
        browser.selectedPaths = ["/work/a.png"]

        #expect(!browser.canQuickLook)
        browser.toggleQuickLook()
        #expect(preview.toggled.isEmpty)
    }

    @Test func changingTheSelectionUpdatesAnOpenPreview() async {
        let preview = FakeQuickLook()
        let browser = await browser(preview: preview)
        browser.selectedPaths = ["/work/a.png"]
        browser.toggleQuickLook()

        browser.selectedPaths = ["/work/b.pdf"]
        browser.selectionChanged()

        #expect(preview.updated == [[URL(fileURLWithPath: "/work/b.pdf")]])
    }

    @Test func aClosedPreviewIsNotReopenedBySelecting() async {
        let preview = FakeQuickLook()
        let browser = await browser(preview: preview)

        browser.selectedPaths = ["/work/a.png"]
        browser.selectionChanged()

        #expect(preview.updated.isEmpty)
        #expect(preview.toggled.isEmpty)
    }
}

import AppKit
import XCTest

@MainActor
final class FilesQuickLookUIUXTests: XCTestCase {
    func testTheQuickLookButtonIsDisabledUntilAFileIsSelectedThenPreviewsIt() async throws {
        let preview = FakeQuickLook()
        let files = try await DeviceFilesHarness(quickLook: preview)
        XCTAssertEqual(try files.heading("Quick Look").isEnabled, false, "nothing is selected")

        files.left.selectedPaths = [try XCTUnwrap(files.left.entries.first { $0.name == "test1.txt" }).path]
        XCTAssertEqual(try files.heading("Quick Look").isEnabled, true)
        try files.click("Quick Look")

        // The temp directory is a symlink (/var → /private/var); the listing resolves it.
        XCTAssertEqual(
            preview.toggled.map { $0.map { $0.resolvingSymlinksInPath() } },
            [[files.directory.appendingPathComponent("test1.txt").resolvingSymlinksInPath()]]
        )
    }
}
