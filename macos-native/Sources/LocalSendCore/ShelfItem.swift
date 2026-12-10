import Foundation
import UniformTypeIdentifiers

/// Something the user wants to send.
public nonisolated struct ShelfItem: Equatable, Identifiable, Sendable {
    public enum Content: Equatable, Sendable {
        case file(URL)
        case text(String)
    }

    public let id = UUID()
    public let content: Content

    public init(_ content: Content) {
        switch content {
        // The same file is recognized whichever way it was added.
        case .file(let url):
            self.content = .file(URL(filePath: url.standardizedFileURL.path, directoryHint: .checkFileSystem))
        case .text: self.content = content
        }
    }

    public var name: String {
        switch content {
        case .file(let url): FileManager.default.displayName(atPath: url.path(percentEncoded: false))
        case .text(let text): text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public var url: URL? {
        if case .file(let url) = content { url } else { nil }
    }

    public var isLink: Bool {
        guard case .text(let text) = content else { return false }
        return Self.link(in: text) != nil
    }

    /// The web address, when `text` is nothing but one.
    public static func link(in text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: \.isWhitespace), let url = URL(string: text),
            let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host() != nil
        else { return nil }
        return url
    }

    /// The size in bytes. Adds up the content of folders, so it can take a while.
    public func size() -> Int64 {
        switch content {
        case .text(let text): return Int64(text.utf8.count)
        case .file(let url):
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
            guard values.isDirectory == true else { return Int64(values.fileSize ?? 0) }
            var total: Int64 = 0
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
            while let file = files?.nextObject() as? URL {
                guard !Task.isCancelled else { break }
                let values = try? file.resourceValues(forKeys: keys)
                if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
            }
            return total
        }
    }
}

extension Sequence<ShelfItem> {
    /// Describes the items, like "3 Items" or "Report.pdf".
    public var summary: String {
        let items = Array(self)
        guard items.count == 1 else { return "\(items.count) items" }
        return switch items[0].content {
        case .file: items[0].name
        case .text: items[0].isLink ? "Link" : "Text"
        }
    }
}

/// The folder for files that only exist because they were dragged here, like
/// an image from a web page.
public nonisolated enum TemporaryFiles {
    public static let root = URL.temporaryDirectory.appending(path: "LocalSend", directoryHint: .isDirectory)

    public static func makeDirectory() throws -> URL {
        let url = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public static func removeAll() { try? FileManager.default.removeItem(at: root) }
}

nonisolated enum OutgoingItems {
    /// Prepares items for the engine. Apps and other bundles look like files,
    /// but are folders that other systems cannot use. They are sent as ZIP.
    @concurrent
    static func prepare(_ items: [ShelfItem]) async throws -> [OutgoingItem] {
        try items.map { item in
            switch item.content {
            case .text(let text): return .text(text)
            case .file(let url):
                let values = try? url.resourceValues(forKeys: [.isPackageKey, .isDirectoryKey])
                guard values?.isPackage == true, values?.isDirectory == true else { return .file(url) }
                return .file(try zip(url))
            }
        }
    }

    /// Prepares items for browsers, which only get files.
    @concurrent
    static func files(_ items: [ShelfItem]) async throws -> [URL] {
        try await prepare(items).map { item in
            switch item {
            case .file(let url): return url
            case .text(let text):
                let url = try TemporaryFiles.makeDirectory().appending(path: "Text.txt")
                try Data(text.utf8).write(to: url)
                return url
            }
        }
    }

    private static func zip(_ url: URL) throws -> URL {
        let target = try TemporaryFiles.makeDirectory().appending(path: url.lastPathComponent + ".zip")
        var coordinationError: NSError?
        var copyError: (any Error)?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &coordinationError) {
            do { try FileManager.default.copyItem(at: $0, to: target) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError { throw error }
        return target
    }
}
