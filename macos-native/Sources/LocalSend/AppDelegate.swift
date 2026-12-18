import AppKit
import LocalSendCore
import Network
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    let state = WindowState()
    private(set) lazy var window = MainWindow(model: model, state: state)
    private(set) lazy var panel = ReceptionPanel(model: model, state: state)
    private(set) lazy var pickerWindow = PickerWindow(model: model)
    private var statusItem: StatusItem?
    private(set) var settingsWindow: NSWindow?
    private let pathMonitor = NWPathMonitor()
    private var lastInterfaces: [String]?

    override init() {
        let environment = ProcessInfo.processInfo.environment
        // For tests that run next to the real app.
        if let home = environment["LOCALSEND_HOME"] {
            let home = URL(filePath: home, directoryHint: .isDirectory)
            let preferences = Preferences(defaults: UserDefaults(suiteName: "test")!)
            preferences.setDestination(home.appending(path: "Received", directoryHint: .isDirectory))
            let port = environment["LOCALSEND_PORT"].flatMap { Int($0) } ?? 53400
            model = AppModel(
                engine: Engine(), preferences: preferences,
                network: NetworkOptions(port: port, discoveryPort: port, scan: false))
        } else {
            model = AppModel(engine: Engine(), preferences: Preferences())
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TemporaryFiles.removeAll()
        NSApp.mainMenu = makeMenu()
        window.delegate = self
        _ = panel
        _ = pickerWindow
        NSApp.servicesProvider = self
        statusItem = StatusItem { [self] items in pick(items) }
        onChanges { [model] in
            NSApp.appearance =
                switch model.preferences.theme {
                case .system: nil
                case .light: NSAppearance(named: .aqua)
                case .dark: NSAppearance(named: .darkAqua)
                }
        }
        #if HARNESS
            window.orderFrontRegardless()
        #else
            // Not when macOS opens the app at login, or to send something.
            let isOrdinary = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
            if isOrdinary, !wasOpenedAtLogin {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate()
            }
        #endif

        model.onFeedback = { [model] feedback in
            guard model.preferences.playSounds else { return }
            let sound =
                switch feedback {
                case .sent, .received: "Glass"
                case .request: "Submarine"
                case .failed: "Basso"
                }
            NSSound(named: sound)?.play()
        }
        model.keepsReception = { [self] in window.isVisible }
        model.onCopy = { url in
            guard Clipboard.copyImage(at: url) else { return false }
            // The Trash keeps it, in case the user wants the file after all.
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return true
        }
        model.onReceivedFiles = { urls in
            // Lets the folder in the Dock bounce.
            for url in urls {
                DistributedNotificationCenter.default().post(
                    name: .init("com.apple.DownloadFileFinished"), object: url.path(percentEncoded: false))
            }
        }
        model.start()
        watchNetwork()
        #if HARNESS
            Harness.start(self)
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) { model.stop() }

    /// The app keeps receiving when its window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return false
    }

    private var wasOpenedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    // MARK: Sending from other apps

    /// Files from the menu in Finder, or dropped on the icon in the Dock.
    func application(_ application: NSApplication, open urls: [URL]) {
        pick(urls.filter(\.isFileURL).map { ShelfItem(.file($0)) })
    }

    /// The service in the menus of Finder and other apps, see `NSServices` in
    /// Info.plist.
    @objc func sendFromService(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        DropReader.read(pasteboard) { [self] items in pick(items) }
    }

    private func pick(_ items: [ShelfItem]) {
        guard !items.isEmpty else { return }
        model.pick(items)
        model.setActive(true)
        model.refresh()
    }

    // MARK: Network

    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let interfaces =
                path.availableInterfaces.map(\.name).filter { !$0.hasPrefix("utun") } + path.gateways.map(\.debugDescription)
            Task { @MainActor in self?.networkChanged(interfaces.sorted()) }
        }
        pathMonitor.start(queue: .global())
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.restart() }
        }
    }

    private func networkChanged(_ interfaces: [String]) {
        defer { lastInterfaces = interfaces }
        // The first one is the state at launch.
        guard let lastInterfaces, lastInterfaces != interfaces else { return }
        model.restart()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        model.setActive(window.occlusionState.contains(.visible) || model.picker != nil)
        windowChanged()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.setActive(true)
        windowChanged()
    }

    func applicationDidBecomeActive(_ notification: Notification) { windowChanged() }
    func applicationDidResignActive(_ notification: Notification) { windowChanged() }

    func windowWillClose(_ notification: Notification) { model.clearKeptReception() }

    private func windowChanged() {
        let isFront = NSApp.isActive && window.isVisible && window.occlusionState.contains(.visible)
        if state.isFront != isFront { state.isFront = isFront }
    }

    // MARK: Menu

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let window = GlassWindow(
                size: NSSize(width: 440, height: 600), styleMask: [.closable],
                content: SettingsView(model: model))
            window.title = "Settings"
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc func showMainWindow(_ sender: Any?) {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    @objc func changeName(_ sender: Any?) {
        showMainWindow(sender)
        state.sheet = .name
    }
    @objc func sendShelf(_ sender: Any?) { model.send() }
    @objc func clearShelf(_ sender: Any?) { model.clearShelf() }
    @objc func refresh(_ sender: Any?) { model.refresh() }
    @objc func openDestination(_ sender: Any?) { NSWorkspace.shared.open(model.preferences.destination) }

    private func makeMenu() -> NSMenu {
        func item(
            _ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = NSMenu(title: title, items: items)
            return item
        }
        return NSMenu(items: [
            menu(
                "LocalSend",
                [
                    item("About LocalSend", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                    .separator(),
                    item("Settings…", #selector(showSettings(_:)), ","),
                    item("Change Device Name…", #selector(changeName(_:))),
                    .separator(),
                    item("Hide LocalSend", #selector(NSApplication.hide(_:)), "h"),
                    item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
                    .separator(),
                    item("Quit LocalSend", #selector(NSApplication.terminate(_:)), "q"),
                ]),
            menu(
                "File",
                [
                    item("Add Files…", #selector(MainWindow.chooseFiles(_:)), "o"),
                    item("Add Text…", #selector(MainWindow.writeText(_:)), "n"),
                    item("Clear Items", #selector(clearShelf(_:)), "\u{8}"),
                    .separator(),
                    item("Send", #selector(sendShelf(_:)), "\r"),
                    item("Share via Link…", #selector(MainWindow.shareViaLink(_:))),
                    item("Receive via Link…", #selector(MainWindow.receiveViaLink(_:))),
                    .separator(),
                    item("Show Received Files", #selector(openDestination(_:)), "r", [.command, .shift]),
                    item("Close", #selector(NSWindow.performClose(_:)), "w"),
                ]),
            menu(
                "Edit",
                [
                    item("Undo", Selector(("undo:")), "z"),
                    item("Redo", Selector(("redo:")), "z", [.command, .shift]),
                    .separator(),
                    item("Cut", #selector(NSText.cut(_:)), "x"),
                    item("Copy", #selector(NSText.copy(_:)), "c"),
                    item("Paste", #selector(NSText.paste(_:)), "v"),
                    item("Select All", #selector(NSText.selectAll(_:)), "a"),
                ]),
            menu(
                "View",
                [
                    item("Search for Devices", #selector(refresh(_:)), "r"),
                    item("Connect to Address…", #selector(MainWindow.connectToAddress(_:)), "k"),
                ]),
            menu(
                "Window",
                [
                    item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                    item("LocalSend", #selector(showMainWindow(_:)), "0"),
                ]),
        ])
    }
}
