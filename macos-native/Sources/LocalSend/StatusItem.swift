import AppKit
import LocalSendCore

/// The icon in the menu bar. Things can be dropped on it.
final class StatusItem {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(onDrop: @escaping ([ShelfItem]) -> Void) {
        let image = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "svg").flatMap(NSImage.init(contentsOf:))
        image?.size = NSSize(width: 18, height: 18)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.setAccessibilityLabel("LocalSend")
        item.menu = NSMenu(items: [
            NSMenuItem(title: "Open LocalSend", action: #selector(AppDelegate.showMainWindow(_:)), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "Quit LocalSend", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""),
        ])
        if let button = item.button {
            let view = DropView(frame: button.bounds)
            view.autoresizingMask = [.width, .height]
            view.onDrop = onDrop
            button.addSubview(view)
        }
    }

    private final class DropView: NSView {
        var onDrop: ([ShelfItem]) -> Void = { _ in }

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes(DropReader.types)
        }

        required init?(coder: NSCoder) { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            DropReader.canRead(sender.draggingPasteboard) ? .copy : []
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard DropReader.canRead(sender.draggingPasteboard) else { return false }
            DropReader.read(sender.draggingPasteboard, deliver: onDrop)
            return true
        }
    }
}
