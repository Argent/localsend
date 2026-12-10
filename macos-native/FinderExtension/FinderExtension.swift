import Cocoa
import FinderSync

/// Adds “Send to LocalSend” to the context menu of Finder.
@objc(FinderExtension)
final class FinderExtension: FIFinderSync {
    override init() {
        super.init()
        // Everywhere, not only in certain folders.
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems else { return nil }
        let item = NSMenuItem(title: "Send to LocalSend", action: #selector(send(_:)), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "dot.radiowaves.up.forward", accessibilityDescription: nil)
        let menu = NSMenu(title: "")
        menu.addItem(item)
        return menu
    }

    @objc private func send(_ sender: Any?) {
        guard let urls = FIFinderSyncController.default().selectedItemURLs(), !urls.isEmpty else { return }
        // This extension is in LocalSend.app/Contents/PlugIns.
        let app = Bundle.main.bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: .init()) { _, error in
            if let error { NSLog("LocalSend: could not open the selection: \(error)") }
        }
    }
}
