import AppKit
import Testing

@testable import LocalSendCore

struct DropReaderTests {
    let pasteboard = NSPasteboard.withUniqueName()

    func read() -> [ShelfItem.Content] {
        var result: [ShelfItem.Content] = []
        DropReader.read(pasteboard) { result = $0.map(\.content) }
        return result
    }

    func png() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func readsSeveralFilesAndFolders() {
        pasteboard.writeObjects([NSURL(fileURLWithPath: "/etc/hosts"), NSURL(fileURLWithPath: "/usr/bin")])
        #expect(DropReader.canRead(pasteboard))
        #expect(
            read() == [
                ShelfItem(.file(URL(filePath: "/etc/hosts", directoryHint: .notDirectory))).content,
                // The same folder, whether or not its address ends with a slash.
                ShelfItem(.file(URL(filePath: "/usr/bin", directoryHint: .notDirectory))).content,
            ])
    }

    @Test func readsText() {
        pasteboard.setString("hello", forType: .string)
        #expect(DropReader.canRead(pasteboard))
        #expect(read() == [.text("hello")])
    }

    @Test func readsLinks() {
        pasteboard.writeObjects([NSURL(string: "https://example.com/a")!])
        #expect(read() == [.text("https://example.com/a")])
    }

    @Test func ignoresBlankText() {
        pasteboard.setString("  \n", forType: .string)
        #expect(read().isEmpty)
    }

    @Test(arguments: [true, false]) func savesImages(isPNG: Bool) throws {
        let data = isPNG ? png() : NSBitmapImageRep(data: png())!.tiffRepresentation!
        pasteboard.setData(data, forType: isPNG ? .png : .tiff)
        guard case .file(let url) = try #require(read().first) else {
            Issue.record("not a file")
            return
        }
        #expect(url.pathExtension == "png")
        #expect(NSImage(contentsOf: url) != nil)
    }

    @Test func prefersTextOverItsPicture() {
        pasteboard.declareTypes([.string, .png], owner: nil)
        pasteboard.setString("a\tb", forType: .string)
        pasteboard.setData(png(), forType: .png)
        #expect(read() == [.text("a\tb")])
    }

    @Test func prefersImageOverItsAddress() {
        pasteboard.declareTypes([.string, .png], owner: nil)
        pasteboard.setString("https://example.com/cat.png", forType: .string)
        pasteboard.setData(png(), forType: .png)
        guard case .file = read().first else {
            Issue.record("not a file")
            return
        }
    }

    @Test func rejectsOtherContent() {
        pasteboard.setData(Data([1]), forType: .init("com.example.unknown"))
        #expect(!DropReader.canRead(pasteboard))
    }
}

struct EngineMessageTests {
    @Test func decodesEvents() throws {
        func decode(_ json: String) throws -> EngineEvent {
            try JSONDecoder().decode(EngineEvent.self, from: Data(json.utf8))
        }
        #expect(
            try decode(
                #"{"type":"devices","devices":[{"fingerprint":"F","alias":"A","model":null,"kind":"mobile","host":"1.2.3.4","port":53317,"https":true,"online":true}]}"#
            ) == .devices([Device(fingerprint: "F", alias: "A", kind: "mobile", host: "1.2.3.4", port: 53317)]))
        #expect(
            try decode(#"{"type":"sendEnded","id":"1","outcome":"cancelledByPeer","error":null}"#)
                == .sendEnded(id: "1", outcome: .cancelledByPeer, error: nil))
        #expect(throws: (any Error).self) { try decode(#"{"type":"nope"}"#) }
    }
}
