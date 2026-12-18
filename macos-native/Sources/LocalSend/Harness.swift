#if HARNESS
    import AppKit
    import LocalSendCore
    import SwiftUI

    /// Lets tests drive the running app with commands on standard input.
    /// Only part of builds with `-Xswiftc -DHARNESS`.
    enum Harness {
        private static var backdrop: NSWindow?

        static func start(_ app: AppDelegate) {
            setvbuf(stdout, nil, _IOLBF, 0)
            // Never the user's clipboard, and never the user's Trash.
            app.model.onCopy = { url in
                let pasteboard = NSPasteboard.withUniqueName()
                let isCopied = Clipboard.copyImage(at: url, to: pasteboard)
                print("copied \(url.lastPathComponent) \(pasteboard.types?.map(\.rawValue) ?? [])")
                pasteboard.releaseGlobally()
                try? FileManager.default.removeItem(at: url)
                return isCopied
            }
            FileHandle.standardInput.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { for line in lines { run(line, app) } }
                }
            }
            print("ready")
        }

        private static func run(_ line: String, _ app: AppDelegate) {
            let words = line.split(separator: " ").map(String.init)
            let model = app.model
            switch words[0] {
            case "backdrop": showBackdrop(words[1], app)
            case "appearance":
                NSApp.appearance = NSAppearance(named: words[1] == "dark" ? .darkAqua : .aqua)
            case "size": app.window.setContentSize(NSSize(width: Double(words[1])!, height: Double(words[2])!))
            case "snap": snap(to: words[1], app)
            case "focus":
                NSApp.activate()
                app.window.makeKeyAndOrderFront(nil)
            case "connect": model.connect(to: words[1])
            case "fake": fake(Int(words[1])!, app)
            case "event":
                let json = Data(words.dropFirst().joined(separator: " ").utf8)
                model.inject(try! JSONDecoder().decode(EngineEvent.self, from: json))
            // Presses a control by its identifier or label, like VoiceOver does.
            case "press": press(words.dropFirst().joined(separator: " "))
            case "click":
                let alias = words.dropFirst().joined(separator: " ")
                model.devices.first { $0.alias == alias }.map { model.click($0) }
            case "cancel":
                let alias = words.dropFirst().joined(separator: " ")
                model.transfers.first { $0.deviceName == alias }.map(model.cancel)
            case "elements": elements { print($0) }
            case "settings": app.showSettings(nil)
            case "history": app.window.showHistory(nil)
            case "sheet": app.state.sheet = words[1] == "none" ? nil : .init(rawValue: words[1])
            // drag over|drop|leave <device or -> <path or text>...
            case "drag":
                drag(
                    words[1], words[2].replacing("_", with: " "),
                    words.dropFirst(3).map { $0.hasPrefix("/") ? $0 : $0.replacing("_", with: " ") }, app)
            // What the menu in Finder does.
            case "service":
                let pasteboard = NSPasteboard.withUniqueName()
                pasteboard.writeObjects(words.dropFirst().map { NSURL(fileURLWithPath: $0) })
                var error: NSString = ""
                app.sendFromService(pasteboard, userData: nil, error: &error)
            // As if the user worked in the main window.
            case "front": app.state.isFront = words[1] == "yes"
            case "radius":
                for window in NSApp.windows where window.isVisible {
                    let selector = Selector(("_cornerRadius"))
                    typealias Getter = @convention(c) (NSObject, Selector) -> CGFloat
                    let radius = unsafeBitCast(window.method(for: selector), to: Getter.self)(window, selector)
                    print("radius \(window.title) \(radius)")
                }
            // Draws the windows like those of an active app.
            case "active":
                for name in ["_hasActiveAppearance", "_hasKeyAppearance", "_hasMainAppearance", "isKeyWindow", "isMainWindow"] {
                    guard let method = class_getInstanceMethod(NSWindow.self, Selector((name))) else { print("no \(name)"); continue }
                    let yes: @convention(block) (NSObject) -> Bool = { _ in true }
                    method_setImplementation(method, imp_implementationWithBlock(yes))
                }
                for window in NSApp.windows where window.isVisible {
                    window.becomeKey()
                    window.becomeMain()
                    window.invalidateShadow()
                }
            case "type": NSApp.windows.compactMap { $0.firstResponder as? NSTextView }.first?.insertText(
                words.dropFirst().joined(separator: " "), replacementRange: NSRange(location: NSNotFound, length: 0))
            case "panel": print("panel=\(app.panel.isVisible)")
            case "hide": app.window.close()
            case "show": app.window.orderFrontRegardless()
            case "link": words[1] == "receive" ? model.receiveViaLink() : model.shareViaLink()
            case "copy":
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(words[1], forType: .string)
            case "paste": app.window.paste(nil)
            // As if the user chose files with "Add Files…".
            case "add": model.add(words.dropFirst().map { ShelfItem(.file(URL(fileURLWithPath: $0))) })
            // What Copy puts on the clipboard for an image, on another pasteboard.
            case "copyimage":
                let pasteboard = NSPasteboard.withUniqueName()
                Clipboard.copyImage(at: URL(filePath: words[1]), to: pasteboard)
                let types = pasteboard.types ?? []
                print("copied \(types.map { "\($0.rawValue)=\(pasteboard.data(forType: $0)?.count ?? 0)" })")
                pasteboard.releaseGlobally()
            case "quit": NSApp.terminate(nil)
            case "state":
                print(
                    """
                    state status=\(model.status) \
                    devices=\(model.devices.map(\.alias)) selected=\(model.selection.map(\.alias)) \
                    shelf=\(model.shelf.map(\.name)) \
                    transfers=\(model.transfers.map { "\($0.deviceName):\($0.state)" }) \
                    reception=\(model.reception.map { "\($0.state)" } ?? "-") drag=\(app.state.drag != nil) \
                    picker=\(model.picker.map { "\($0.items.map(\.name))" } ?? "-")
                    """)
            default: print("unknown \(line)")
            }
        }

        /// SwiftUI's elements answer the accessibility messages without
        /// declaring so.
        private struct Element {
            let object: NSObject

            func read(_ name: String) -> Any? {
                let selector = Selector(name)
                guard object.responds(to: selector) else { return nil }
                return object.perform(selector)?.takeUnretainedValue()
            }

            func flag(_ name: String) -> Bool {
                let selector = Selector(name)
                guard object.responds(to: selector) else { return true }
                typealias Getter = @convention(c) (NSObject, Selector) -> Bool
                return unsafeBitCast(object.method(for: selector), to: Getter.self)(object, selector)
            }

            var role: String { read("accessibilityRole") as? String ?? "" }
            var names: [String] {
                ["accessibilityIdentifier", "accessibilityLabel", "accessibilityTitle"]
                    .compactMap { read($0) as? String }.filter { !$0.isEmpty }
            }
            var children: [Element] {
                (read("accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }.map(Element.init)
            }
        }

        private static func allElements() -> [Element] {
            NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
            var result: [Element] = []
            func visit(_ element: Element, _ depth: Int) {
                guard depth < 60, !(element.object is NSMenu) else { return }
                result.append(element)
                for child in element.children { visit(child, depth + 1) }
            }
            for window in NSApp.windows where window.isVisible && window != backdrop {
                visit(Element(object: window), 0)
                func views(_ view: NSView) {
                    if String(describing: type(of: view)).contains("HostingView") {
                        visit(Element(object: view), 0)
                    }
                    view.subviews.forEach(views)
                }
                if let view = window.contentView { views(view) }
            }
            return result
        }

        private static func elements(_ visit: (String) -> Void) {
            var seen: Set<String> = []
            for element in allElements() where !element.names.isEmpty {
                let value = element.read("accessibilityValue").map { " = \($0)" } ?? ""
                let state = element.flag("isAccessibilityEnabled") ? "" : " (disabled)"
                let line = "\(element.role) \(element.names)\(value)\(state)"
                if seen.insert(line).inserted { visit(line) }
            }
        }

        private static func press(_ name: String) {
            let match = allElements().first { $0.names.contains(name) && $0.role != "AXStaticText" }
            guard let match else { return print("no element \(name)") }
            guard match.flag("isAccessibilityEnabled") else { return print("disabled \(name)") }
            print("pressed \(name)=\(match.flag("accessibilityPerformPress"))")
        }

        private static func drag(_ phase: String, _ device: String, _ things: [String], _ app: AppDelegate) {
            let window = app.window
            let pasteboard = NSPasteboard.withUniqueName()
            pasteboard.writeObjects(
                things.map { thing -> any NSPasteboardWriting in
                    thing.hasPrefix("/") ? NSURL(fileURLWithPath: thing) : thing as NSString
                })
            var point = CGPoint(x: 60, y: 140)
            if let target = app.model.devices.first(where: { $0.alias == device }),
                let frame = app.state.deviceFrames[target.id]
            {
                point = CGPoint(x: frame.midX, y: frame.midY)
            } else if device != "-" {
                print("no device \(device)")
            }
            let height = window.contentView!.frame.height
            let info = FakeDrag(pasteboard, CGPoint(x: point.x, y: height - point.y), window)
            let operation = window.draggingEntered(info)
            print("drag \(phase) accepted=\(operation != []) over=\(app.state.drag?.device ?? "window")")
            if phase == "drop" {
                print("dropped=\(window.performDragOperation(info))")
                window.draggingEnded(info)
            } else if phase == "leave" {
                window.draggingExited(info)
            }
        }

        private static func fake(_ count: Int, _ app: AppDelegate) {
            let all = [
                ("Anna’s iPhone", "iPhone", "mobile"), ("Office iMac", "iMac", "desktop"),
                ("Galaxy S27", "Samsung", "mobile"), ("Gaming PC", "Windows", "desktop"),
                ("Living Room iPad", "iPad", "mobile"), ("NAS", "Linux", "server"),
                ("Studio Mac mini", "Mac mini", "desktop"), ("Pixel 12 Pro with a very long name", "Google", "mobile"),
                ("build-box", "CLI", "headless"),
            ]
            app.model.injectDevices(
                (0..<count).map { i in
                    let (alias, model, kind) = all[i % all.count]
                    return Device(fingerprint: "fake-\(i * 7)", alias: alias, model: model, kind: kind, host: "10.0.0.\(i)")
                })
        }

        private static func showBackdrop(_ style: String, _ app: AppDelegate) {
            backdrop?.orderOut(nil)
            let frame = app.window.frame.insetBy(dx: -50, dy: -50)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Backdrop(style: style))
            window.order(.below, relativeTo: app.window.windowNumber)
            backdrop = window
        }

        /// Captures only the windows of this app.
        private static func snap(to path: String, _ app: AppDelegate) {
            typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
            let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray")!
            let capture = unsafeBitCast(symbol, to: Capture.self)
            let windows = NSApp.orderedWindows.filter(\.isVisible) + (app.panel.isVisible ? [app.panel] : [])
            let others = NSApp.windows.filter { $0.isVisible && !windows.contains($0) && $0 != backdrop }
            var ids = (others + windows.filter { $0 != backdrop } + [backdrop].compactMap { $0 })
                .map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
            let array = CFArrayCreate(nil, &ids, ids.count, nil)!
            guard let image = capture(.null, array, 0)?.takeRetainedValue() else { return print("no image") }
            let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
            try! data.write(to: URL(filePath: path))
            print("snapped \(path)")
        }
    }

    private struct Backdrop: View {
        let style: String

        var body: some View {
            ZStack {
                switch style {
                case "white": Color.white
                case "black": Color.black
                default:
                    MeshGradient(
                        width: 3, height: 3,
                        points: [
                            [0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.6, 0.4], [1, 0.5], [0, 1], [0.5, 1], [1, 1],
                        ],
                        colors: [.indigo, .blue, .cyan, .purple, .pink, .mint, .orange, .red, .yellow])
                }
                Text("Documents behind the window")
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(style == "black" ? .white : .black)
            }
        }
    }

    private final class FakeDrag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        let draggingDestinationWindow: NSWindow?

        init(_ pasteboard: NSPasteboard, _ location: NSPoint, _ window: NSWindow) {
            draggingPasteboard = pasteboard
            draggingLocation = location
            draggingDestinationWindow = window
        }

        var draggingSourceOperationMask: NSDragOperation { .every }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }
#endif
