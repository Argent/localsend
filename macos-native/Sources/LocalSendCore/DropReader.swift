import AppKit
import UniformTypeIdentifiers

/// Turns what was dragged or copied into items to send.
public enum DropReader {
    /// Everything that can be dropped: files, files that the source creates
    /// on demand (photos, mails), images, links and text.
    public static let types: [NSPasteboard.PasteboardType] =
        NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        + ([.fileURL, .URL, .string, .rtf, .html, .png, .tiff] as [NSPasteboard.PasteboardType])

    public static func canRead(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: types) != nil
    }

    /// Reads the items. Calls `deliver` right away, or once the source has
    /// created its files. Can call it again when a source delivers more files
    /// than it announced.
    public static func read(_ pasteboard: NSPasteboard, deliver: @escaping ([ShelfItem]) -> Void) {
        let files = files(on: pasteboard)
        if !files.isEmpty { return deliver(files) }

        let promises =
            pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        let content = content(of: pasteboard)
        guard !promises.isEmpty, let directory = try? TemporaryFiles.makeDirectory() else {
            return deliver(content)
        }
        let batch = PromiseBatch(count: promises.count, fallback: content, deliver: deliver)
        for promise in promises {
            promise.receivePromisedFiles(atDestination: directory, operationQueue: .main) { url, error in
                MainActor.assumeIsolated { batch.received(error == nil ? url : nil) }
            }
        }
    }

    private static func files(on pasteboard: NSPasteboard) -> [ShelfItem] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [NSURL] ?? []
        return urls.map { ShelfItem(.file($0.filePathURL ?? $0 as URL)) }
    }

    private static func content(of pasteboard: NSPasteboard) -> [ShelfItem] {
        if let image = image(on: pasteboard) { return [image] }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        if !urls.isEmpty { return urls.map { ShelfItem(.text($0.absoluteString)) } }
        let strings = pasteboard.readObjects(forClasses: [NSString.self]) as? [String] ?? []
        let rich =
            pasteboard.readObjects(forClasses: [NSAttributedString.self]) as? [NSAttributedString] ?? []
        return (strings.isEmpty ? rich.map(\.string) : strings)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { ShelfItem(.text($0)) }
    }

    private static func image(on pasteboard: NSPasteboard) -> ShelfItem? {
        // Apps like Numbers add a picture of the copied text.
        if let text = pasteboard.string(forType: .string), ShelfItem.link(in: text) == nil { return nil }
        guard
            let png = pasteboard.data(forType: .png)
                ?? pasteboard.data(forType: .tiff).flatMap({
                    NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
                }),
            let directory = try? TemporaryFiles.makeDirectory()
        else { return nil }
        let time = Date.now.formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) at \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: .init(identifier: .gregorian)))
        let url = directory.appending(path: "Image \(time).png")
        guard (try? png.write(to: url)) != nil else { return nil }
        return ShelfItem(.file(url))
    }
}

/// Collects the files of several promises, so that they arrive together.
private final class PromiseBatch {
    private var missing: Int
    private var items: [ShelfItem] = []
    private let fallback: [ShelfItem]
    private let deliver: ([ShelfItem]) -> Void

    init(count: Int, fallback: [ShelfItem], deliver: @escaping ([ShelfItem]) -> Void) {
        missing = count
        self.fallback = fallback
        self.deliver = deliver
    }

    func received(_ url: URL?) {
        missing -= 1
        if let url { items.append(ShelfItem(.file(url))) }
        guard missing <= 0 else { return }
        let batch = items
        items = []
        // Further files were not announced and are delivered one by one.
        if !batch.isEmpty { deliver(batch) } else if missing == 0 { deliver(fallback) }
    }
}
