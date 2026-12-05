import Foundation
import HerdrKit
import Testing
@testable import herdrm

/// A remote file is previewed from a copy downloaded into the system cache:
/// the first file opens Quick Look as soon as it arrives, the rest join it.
@MainActor
final class FakeQuickLookDownloads {
    private(set) var paths: [String] = []
    private(set) var cacheDirectory: URL
    var failing: Set<String> = []
    /// Paths whose download waits until `release` is called.
    var held: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]

    init(cacheDirectory: URL) { self.cacheDirectory = cacheDirectory }

    func download(_ service: DeviceFileService, _ path: String, _ directory: URL) async throws -> URL {
        paths.append(path)
        if held.contains(path) { await withCheckedContinuation { waiting[path] = $0 } }
        if failing.contains(path) { throw CocoaError(.fileReadNoPermission) }
        let url = directory.appendingPathComponent((path as NSString).lastPathComponent)
        try Data("remote".utf8).write(to: url)
        return url
    }

    func release(_ path: String) {
        held.remove(path)
        waiting.removeValue(forKey: path)?.resume()
    }

    func waitUntilStarted(_ path: String) async {
        for _ in 0..<2_000 where !(paths.contains(path) && (waiting[path] != nil || !held.contains(path))) {
            await Task.yield()
        }
    }
}

@Suite(.serialized) @MainActor
struct FilesQuickLookRemoteTests {
    private let remote = Device(name: "R", kind: .ssh(target: "u@h"))
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func listing(bigSize: Int64 = 10) -> DeviceDirectoryListing {
        DeviceDirectoryListing(path: "/srv", entries: [
            DeviceFileEntry(name: "a.png", path: "/srv/a.png", kind: .regularFile, size: 6, modificationDate: date),
            DeviceFileEntry(name: "b.pdf", path: "/srv/b.pdf", kind: .regularFile, size: 6, modificationDate: date),
            DeviceFileEntry(name: "big.iso", path: "/srv/big.iso", kind: .regularFile, size: bigSize, modificationDate: date),
        ])
    }

    private struct Rig {
        let browser: DeviceFileBrowserModel
        let preview: FakeQuickLook
        let downloads: FakeQuickLookDownloads
        let cache: URL
    }

    private func rig(_ listing: DeviceDirectoryListing) async -> Rig {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdrm-quicklook-\(UUID().uuidString)")
        let preview = FakeQuickLook()
        let downloads = FakeQuickLookDownloads(cacheDirectory: cache)
        let browser = DeviceFileBrowserModel(
            listDirectory: { _, _, _ in listing },
            quickLook: preview,
            quickLookDownload: downloads.download,
            quickLookCache: cache
        )
        await browser.configure(for: remote)
        return Rig(browser: browser, preview: preview, downloads: downloads, cache: cache)
    }

    private func cleanUp(_ rig: Rig) { try? FileManager.default.removeItem(at: rig.cache) }

    @Test func aRemoteSelectionIsDownloadedIntoTheCacheAndPreviewed() async throws {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/b.pdf", "/srv/a.png"]

        #expect(rig.browser.canQuickLook)
        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        let urls = try #require(rig.preview.updated.last ?? rig.preview.toggled.last)
        #expect(urls.map(\.lastPathComponent) == ["a.png", "b.pdf"])
        #expect(urls.allSatisfy { $0.path.hasPrefix(rig.cache.path) })
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(rig.downloads.paths == ["/srv/a.png", "/srv/b.pdf"])
        #expect(rig.browser.error == nil)
    }

    @Test func theFirstFileOpensThePreviewBeforeTheRestHaveArrived() async throws {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.downloads.held = ["/srv/b.pdf"]
        rig.browser.selectedPaths = ["/srv/a.png", "/srv/b.pdf"]

        rig.browser.toggleQuickLook()
        await rig.downloads.waitUntilStarted("/srv/b.pdf")

        #expect(rig.preview.toggled.map { $0.map(\.lastPathComponent) } == [["a.png"]])
        #expect(rig.browser.isPreparingQuickLook)

        rig.downloads.release("/srv/b.pdf")
        await rig.browser.waitForQuickLook()

        #expect(rig.preview.updated.last?.map(\.lastPathComponent) == ["a.png", "b.pdf"])
        #expect(!rig.browser.isPreparingQuickLook)
    }

    @Test func aFileAlreadyInTheCacheIsNotDownloadedAgain() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/a.png"]

        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()
        rig.browser.toggleQuickLook()   // closes
        rig.browser.toggleQuickLook()   // opens again
        await rig.browser.waitForQuickLook()

        #expect(rig.downloads.paths == ["/srv/a.png"])
        #expect(rig.preview.toggled.count == 3)
    }

    @Test func aFileThatChangedOnTheHostIsDownloadedAgain() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/a.png"]
        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()
        rig.browser.toggleQuickLook()   // closes

        let changed = DeviceDirectoryListing(path: "/srv", entries: [
            DeviceFileEntry(name: "a.png", path: "/srv/a.png", kind: .regularFile, size: 6,
                            modificationDate: date.addingTimeInterval(60)),
        ])
        let browser = DeviceFileBrowserModel(
            listDirectory: { _, _, _ in changed },
            quickLook: rig.preview,
            quickLookDownload: rig.downloads.download,
            quickLookCache: rig.cache
        )
        await browser.configure(for: remote)
        browser.selectedPaths = ["/srv/a.png"]
        browser.toggleQuickLook()
        await browser.waitForQuickLook()

        #expect(rig.downloads.paths == ["/srv/a.png", "/srv/a.png"])
    }

    @Test func aFileOver100MiBIsSkippedWithAnExplanation() async {
        let rig = await rig(listing(bigSize: 100 * 1024 * 1024 + 1))
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/big.iso", "/srv/a.png"]

        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        #expect(rig.downloads.paths == ["/srv/a.png"])
        #expect(rig.browser.error == String(localized: "Quick Look skips files over 100 MB."))
        #expect(rig.preview.toggled.map { $0.map(\.lastPathComponent) } == [["a.png"]])
    }

    @Test func onlyAnOversizedFileOpensNothing() async {
        let rig = await rig(listing(bigSize: 100 * 1024 * 1024 + 1))
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/big.iso"]

        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        #expect(rig.downloads.paths.isEmpty)
        #expect(rig.preview.toggled.isEmpty)
        #expect(rig.browser.error != nil)
    }

    @Test func exactly100MiBIsStillPreviewed() async {
        let rig = await rig(listing(bigSize: 100 * 1024 * 1024))
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/big.iso"]

        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        #expect(rig.downloads.paths == ["/srv/big.iso"])
    }

    @Test func spaceWhileDownloadingCancelsInsteadOfOpening() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.downloads.held = ["/srv/a.png"]
        rig.browser.selectedPaths = ["/srv/a.png"]

        rig.browser.toggleQuickLook()
        await rig.downloads.waitUntilStarted("/srv/a.png")
        #expect(rig.browser.isPreparingQuickLook)
        #expect(rig.browser.canQuickLook, "the button stays usable to cancel")

        rig.browser.toggleQuickLook()
        rig.downloads.release("/srv/a.png")
        await rig.browser.waitForQuickLook()

        #expect(!rig.browser.isPreparingQuickLook)
        #expect(rig.preview.toggled.isEmpty)
    }

    @Test func aFailedDownloadIsReportedAndTheOthersStillOpen() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.downloads.failing = ["/srv/a.png"]
        rig.browser.selectedPaths = ["/srv/a.png", "/srv/b.pdf"]

        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        #expect(rig.browser.error != nil)
        #expect(rig.preview.toggled.map { $0.map(\.lastPathComponent) } == [["b.pdf"]])
        #expect(!rig.browser.isPreparingQuickLook)
    }

    @Test func changingTheSelectionOfAnOpenRemotePreviewDownloadsTheNewFile() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }
        rig.browser.selectedPaths = ["/srv/a.png"]
        rig.browser.toggleQuickLook()
        await rig.browser.waitForQuickLook()

        rig.browser.selectedPaths = ["/srv/b.pdf"]
        rig.browser.selectionChanged()
        await rig.browser.waitForQuickLook()

        #expect(rig.preview.updated.last?.map(\.lastPathComponent) == ["b.pdf"])
    }

    @Test func selectingWithTheOpenPreviewClosedDownloadsNothing() async {
        let rig = await rig(listing())
        defer { cleanUp(rig) }

        rig.browser.selectedPaths = ["/srv/a.png"]
        rig.browser.selectionChanged()
        await rig.browser.waitForQuickLook()

        #expect(rig.downloads.paths.isEmpty)
    }

    @Test func theCacheIsEmptiedOnDemand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("herdrm-quicklook-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("dev/srv")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: nested.appendingPathComponent("a.png"))

        QuickLookCache.purge(root)

        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
