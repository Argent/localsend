import Cocoa

/// Adds LocalSend to the Share menu. Hands what is shared to the app.
@objc(ShareExtension)
final class ShareExtension: NSViewController {
    override func loadView() { view = NSView() }

    override func beginRequest(with context: NSExtensionContext) {
        let providers = context.inputItems.compactMap { ($0 as? NSExtensionItem)?.attachments }.flatMap { $0 }
        let text = (context.inputItems.first as? NSExtensionItem)?.attributedContentText?.string
        Task { @MainActor in
            var files: [URL] = []
            var strings: [String] = []
            for provider in providers {
                guard let url = await Self.url(from: provider) else { continue }
                if url.isFileURL { files.append(url) } else { strings.append(url.absoluteString) }
            }
            if files.isEmpty, strings.isEmpty, let text { strings = [text] }
            if !files.isEmpty {
                await open(files)
            } else if let string = strings.first {
                let pasteboard = NSPasteboard.withUniqueName()
                pasteboard.setString(string, forType: .string)
                // Waits for the app, which must not block this thread.
                await Task.detached { _ = NSPerformService("Send to LocalSend", pasteboard) }.value
            }
            context.completeRequest(returningItems: nil)
        }
    }

    private static func url(from provider: NSItemProvider) async -> URL? {
        guard provider.canLoadObject(ofClass: URL.self) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }

    private func open(_ urls: [URL]) async {
        // This extension is in LocalSend.app/Contents/PlugIns.
        let app = Bundle.main.bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        do {
            _ = try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: .init())
        } catch {
            NSLog("LocalSend: could not open the shared files: \(error)")
        }
    }
}
