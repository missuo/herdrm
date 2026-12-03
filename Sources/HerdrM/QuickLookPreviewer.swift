import AppKit
import Quartz

/// What the Files panes call to preview files. A seam so the panes can be
/// tested without opening the system's Quick Look window.
@MainActor
protocol QuickLookPresenting: AnyObject {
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
