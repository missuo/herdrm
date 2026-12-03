import AppKit
import HerdrKit
import Quartz

/// What the Files panes call to preview files. A seam so the panes can be
/// tested without opening the system's Quick Look window.
@MainActor
protocol QuickLookPresenting: AnyObject {
    /// Whether `owner` has the preview open.
    func isShowing(owner: AnyObject) -> Bool
    /// Opens the preview on `urls`, or closes it when `owner` already has it open.
    func toggle(_ urls: [URL], owner: AnyObject)
    /// Points an open preview at `urls`, but only for the pane that opened it.
    func update(_ urls: [URL], owner: AnyObject)
}

/// The system Quick Look panel (the one Finder shows on Space), shared by every Files pane.
@MainActor
final class QuickLookPreviewer: NSObject, QuickLookPresenting, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreviewer()

    private var urls: [URL] = []
    private weak var owner: AnyObject?

    func isShowing(owner: AnyObject) -> Bool {
        self.owner === owner && QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func toggle(_ urls: [URL], owner: AnyObject) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, self.owner === owner {
            panel.orderOut(nil)
            return
        }
        self.owner = owner
        self.urls = urls
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func update(_ urls: [URL], owner: AnyObject) {
        guard self.owner === owner, let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        guard !urls.isEmpty else {
            panel.orderOut(nil)
            return
        }
        self.urls = urls
        panel.reloadData()
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] as NSURL : nil }
    }
}

/// Where remote files are copied to be previewed: the system's Caches folder,
/// which macOS may clear on its own; Herdrm also empties it at launch and quit.
enum QuickLookCache {
    /// Files over this size are not downloaded for a preview.
    static let sizeLimit: Int64 = 100 * 1024 * 1024

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HerdrM/QuickLook", isDirectory: true)
    }

    static func purge(_ root: URL = QuickLookCache.root) {
        try? FileManager.default.removeItem(at: root)
    }

    /// The folder a remote file's copy goes in: the device, then the file's own folder,
    /// so same-named files from different folders do not overwrite each other.
    static func directory(root: URL, deviceID: UUID, remotePath: String) -> URL? {
        let base = root.appendingPathComponent(deviceID.uuidString, isDirectory: true)
        let folder = (remotePath as NSString).deletingLastPathComponent
        let directory = base.appendingPathComponent(folder, isDirectory: true).standardizedFileURL
        // A path with ".." must not climb out of the cache.
        return directory.path.hasPrefix(base.standardizedFileURL.path) ? directory : nil
    }

    /// The copy is current when it has the listing's size and modification time
    /// (a download stamps the copy with the remote file's time).
    static func isCurrent(_ copy: URL, entry: DeviceFileEntry) -> Bool {
        guard let remoteDate = entry.modificationDate, let remoteSize = entry.size,
              let attributes = try? FileManager.default.attributesOfItem(atPath: copy.path),
              (attributes[.size] as? NSNumber)?.int64Value == remoteSize,
              let localDate = attributes[.modificationDate] as? Date
        else { return false }
        return abs(localDate.timeIntervalSince(remoteDate)) < 1
    }
}
