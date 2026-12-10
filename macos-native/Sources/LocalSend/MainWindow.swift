import AppKit
import LocalSendCore
import Observation
import SwiftUI

/// What the main window shows besides the model.
@Observable
final class WindowState {
    enum Sheet: String, Identifiable {
        case text, address
        var id: String { rawValue }
    }

    struct Drag: Equatable {
        /// The device under the pointer.
        var device: String?
    }

    var sheet: Sheet?
    /// Set while something is dragged over the window.
    var drag: Drag?
    /// Whether the user sees the window and works with it.
    var isFront = false
    /// Where the devices are, in window coordinates with the origin at the top left.
    @ObservationIgnored var deviceFrames: [String: CGRect] = [:]
}

extension AppModel {
    /// The main window asks for the PIN of this transfer. The picker asks for the
    /// PIN of its own ones.
    var pinTransfer: Transfer? {
        guard let transfer = transferNeedingPIN else { return nil }
        return picker?.transfers.contains(transfer.id) == true ? nil : transfer
    }
}

extension WindowState {
    /// Whether a card covers the main window.
    func hasCard(_ model: AppModel) -> Bool {
        model.link != nil || sheet != nil || model.pinTransfer != nil
    }
}

/// The main window. Things can be dropped anywhere on it.
final class MainWindow: GlassWindow, NSDraggingDestination {
    private let model: AppModel
    private let state: WindowState
    private let modeGroup: NSToolbarItemGroup
    private var historyPopover: NSPopover?

    init(model: AppModel, state: WindowState) {
        self.model = model
        self.state = state
        modeGroup = NSToolbarItemGroup(
            itemIdentifier: .mode, titles: ["Collect", "Instant"], selectionMode: .selectOne,
            labels: ["Collect", "Instant"], target: nil, action: nil)
        super.init(
            size: NSSize(width: 640, height: 600), styleMask: [.closable, .miniaturizable, .resizable],
            content: RootView(model: model, state: state))
        title = "LocalSend"
        titleVisibility = .hidden
        contentMinSize = NSSize(width: 600, height: 460)
        collectionBehavior = [.fullScreenNone]
        center()
        setFrameAutosaveName("Main")
        registerForDraggedTypes(DropReader.types)

        modeGroup.target = self
        modeGroup.action = #selector(modeSelected)
        for (item, tip) in zip(
            modeGroup.subitems,
            [
                "Collect items, then press Send",
                "Send as soon as an item is dropped and a device is selected",
            ])
        {
            item.toolTip = tip
        }
        let toolbar = NSToolbar(identifier: "Main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [.mode]
        self.toolbar = toolbar
        toolbarStyle = .unified

        onChanges { [weak self] in
            guard let self else { return }
            modeGroup.selectedIndex = model.preferences.mode == .collect ? 0 : 1
        }
    }

    @objc private func modeSelected() {
        model.preferences.mode = modeGroup.selectedIndex == 1 ? .instant : .collect
    }

    // MARK: Adding items

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose files and folders to send."
        panel.beginSheetModal(for: self) { [model] response in
            if response == .OK { model.add(panel.urls.map { ShelfItem(.file($0)) }) }
        }
    }

    @objc func chooseFiles(_ sender: Any?) { chooseFiles() }
    @objc func writeText(_ sender: Any?) { state.sheet = .text }
    @objc func connectToAddress(_ sender: Any?) { state.sheet = .address }

    @objc func paste(_ sender: Any?) {
        DropReader.read(.general) { [model] items in model.add(items) }
    }

    @objc func shareViaLink(_ sender: Any?) { model.shareViaLink() }
    @objc func receiveViaLink(_ sender: Any?) { model.receiveViaLink() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(shareViaLink(_:)): model.canStartLink && !model.shelf.isEmpty
        case #selector(receiveViaLink(_:)): model.canStartLink
        default: super.validateMenuItem(item)
        }
    }

    @objc func showHistory(_ sender: Any?) {
        if let historyPopover, historyPopover.isShown { return historyPopover.close() }
        let popover = NSPopover()
        popover.behavior = .transient
        let content = NSHostingController(
            rootView: HistoryView(model: model) { [weak popover] in popover?.close() })
        // A size that changes after it is shown moves the popover away.
        content.sizingOptions = []
        popover.contentViewController = content
        popover.contentSize = HistoryView.size(entries: model.history.count)
        if let item = toolbar?.items.first(where: { $0.itemIdentifier == .history }) {
            popover.show(relativeTo: item)
        }
        historyPopover = popover
    }

    // MARK: Dropping

    private func device(at info: any NSDraggingInfo) -> Device? {
        guard let contentView else { return nil }
        let location = info.draggingLocation
        let point = CGPoint(x: location.x, y: contentView.frame.height - location.y)
        return model.devices.first { state.deviceFrames[$0.id]?.contains(point) == true }
    }

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard attachedSheet == nil, state.sheet == nil, model.link == nil, DropReader.canRead(sender.draggingPasteboard) else { return [] }
        let drag = WindowState.Drag(device: device(at: sender)?.id)
        if state.drag != drag { withAnimation(.snappy(duration: 0.2)) { state.drag = drag } }
        return .copy
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) { endDrag() }
    func draggingEnded(_ sender: any NSDraggingInfo) { endDrag() }
    private func endDrag() { withAnimation(.snappy(duration: 0.2)) { state.drag = nil } }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard attachedSheet == nil, state.sheet == nil, model.link == nil, DropReader.canRead(sender.draggingPasteboard) else { return false }
        let device = device(at: sender)
        DropReader.read(sender.draggingPasteboard) { [model] items in
            withAnimation(.snappy) { model.add(items, to: device) }
        }
        return true
    }
}

extension NSToolbarItem.Identifier {
    static let mode = Self("mode")
    static let add = Self("add")
    static let history = Self("history")
}

extension MainWindow: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.mode, .flexibleSpace, .history, .add]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case .mode: return modeGroup
        case .add:
            let item = NSMenuToolbarItem(itemIdentifier: .add)
            item.label = "Add"
            item.toolTip = "Add something to send"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add")
            item.showsIndicator = false
            item.menu = NSMenu(items: [
                menuItem("Files and Folders…", "folder", #selector(chooseFiles(_:))),
                menuItem("Text…", "text.alignleft", #selector(writeText(_:))),
                menuItem("Paste", "doc.on.clipboard", #selector(paste(_:))),
                .separator(),
                menuItem("Share via Link…", "link", #selector(shareViaLink(_:))),
                menuItem("Receive via Link…", "qrcode", #selector(receiveViaLink(_:))),
                .separator(),
                menuItem("Connect to Address…", "network", #selector(connectToAddress(_:))),
            ])
            return item
        case .history:
            let item = NSToolbarItem(itemIdentifier: .history)
            item.label = "Received"
            item.toolTip = "Recently received"
            item.image = NSImage(systemSymbolName: "clock", accessibilityDescription: "Received")
            item.target = self
            item.action = #selector(showHistory(_:))
            item.isBordered = true
            return item
        default: return nil
        }
    }

    private func menuItem(_ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }
}

extension NSMenu {
    convenience init(title: String = "", items: [NSMenuItem]) {
        self.init(title: title)
        self.items = items
    }
}
