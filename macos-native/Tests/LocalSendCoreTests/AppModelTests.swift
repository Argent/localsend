import Foundation
import Testing

@testable import LocalSendCore

final class FakeEngine: EngineClient {
    var onEvent: (EngineEvent) -> Void = { _ in }
    var configs: [EngineConfig] = []
    var commands: [EngineCommand] = []

    func start(_ config: EngineConfig) { configs.append(config) }
    func send(_ command: EngineCommand) { commands.append(command) }
    func stop() {}
    func generateIdentity() -> String? { #"{"certificate":"C","privateKey":"K"}"# }

    var sends: [(id: String, fingerprint: String, items: [OutgoingItem], pin: String?)] {
        commands.compactMap { if case .send(let a, let b, let c, let d) = $0 { (a, b, c, d) } else { nil } }
    }

    /// Waits until that many transfers were handed to the engine.
    func sends(_ count: Int) async throws -> [(id: String, fingerprint: String, items: [OutgoingItem], pin: String?)] {
        for _ in 0..<200 where sends.count < count { try await Task.sleep(for: .milliseconds(5)) }
        try #require(sends.count == count)
        return sends
    }
}

struct AppModelTests {
    let engine = FakeEngine()
    let model: AppModel
    let phone = Device(fingerprint: "P", alias: "Phone", kind: "mobile", host: "10.0.0.2", port: 53317)
    let tablet = Device(fingerprint: "T", alias: "Tablet", kind: "mobile")

    init() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        model = AppModel(engine: engine, preferences: Preferences(defaults: defaults))
        model.start()
        engine.onEvent(.started(port: 53317, fingerprint: "ME", addresses: [], multicastError: nil))
        engine.onEvent(.devices([phone, tablet]))
    }

    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)

    func text(_ text: String) -> ShelfItem { ShelfItem(.text(text)) }

    func request(
        id: String = "S", fingerprint: String? = "P", message: String? = nil
    ) -> IncomingRequest {
        IncomingRequest(
            sessionId: id, alias: "Phone", fingerprint: fingerprint,
            files: [
                IncomingFile(id: "1", name: "a", size: 3, mime: "x"),
                IncomingFile(id: "2", name: "b", size: 4, mime: "x"),
            ], message: message)
    }

    // MARK: Collecting

    @Test func collectDropFirstThenSelect() async throws {
        model.add([text("a")])
        model.add([text("b")])
        model.click(phone)
        #expect(engine.sends.isEmpty, "the shelf is only sent with Send")
        #expect(model.canSend)
        model.send()
        let send = try await engine.sends(1)[0]
        #expect(send.fingerprint == "P")
        #expect(send.items == [.text("a"), .text("b")])
        #expect(model.shelf.isEmpty)
    }

    @Test func collectSelectFirstThenDrop() async throws {
        model.click(phone)
        model.add([text("a")])
        model.add([text("b")])
        try await Task.sleep(for: .milliseconds(50))
        #expect(engine.sends.isEmpty)
        model.send()
        #expect(try await engine.sends(1)[0].items.count == 2)
    }

    @Test func sendNeedsItemsAndDevice() {
        model.send()
        #expect(!model.canSend)
        model.add([text("a")])
        model.send()
        #expect(!model.canSend)
        #expect(model.transfers.isEmpty)
        #expect(model.shelf.count == 1)
    }

    // MARK: Dropping on a device

    @Test func dropOnDeviceSendsAndKeepsTheShelf() async throws {
        model.click(tablet)
        model.add([text("on the shelf")])
        model.add([text("a")], to: phone)
        let first = try await engine.sends(1)[0]
        #expect(first.fingerprint == "P")
        #expect(first.items == [.text("a")])
        #expect(model.shelf.map(\.content) == [.text("on the shelf")])
        #expect(model.selection == [tablet], "the selection is for the shelf")

        // A device only takes one transfer at a time.
        model.add([text("b")], to: phone)
        try await Task.sleep(for: .milliseconds(50))
        #expect(engine.sends.count == 1)
        #expect(model.queuedCount(for: "P") == 1)
        engine.onEvent(.sendEnded(id: first.id, outcome: .sent, error: nil))
        #expect(try await engine.sends(2)[1].items == [.text("b")])
    }

    @Test func clickingADeviceOnlySelectsIt() async throws {
        model.add([text("a")])
        model.click(phone)
        try await Task.sleep(for: .milliseconds(50))
        #expect(engine.sends.isEmpty)
        #expect(model.shelf.count == 1)
    }

    // MARK: Devices

    @Test func clickTogglesAndExtendsTheSelection() {
        model.click(phone)
        #expect(model.selection == [phone])
        model.click(tablet)
        #expect(model.selection == [tablet])
        model.click(phone, extend: true)
        #expect(model.selection == [phone, tablet])
        model.click(tablet, extend: true)
        #expect(model.selection == [phone])
        model.click(phone)
        #expect(model.selection.isEmpty)
    }

    @Test func sendsToSeveralDevices() async throws {
        model.click(phone)
        model.click(tablet, extend: true)
        model.add([text("a")])
        model.send()
        #expect(Set(try await engine.sends(2).map(\.fingerprint)) == ["P", "T"])
    }

    @Test func favoritesComeFirstAndFollowTheirAddress() {
        model.toggleFavorite(tablet)
        #expect(model.devices.map(\.id) == ["T", "P"])
        var moved = tablet
        moved.host = "10.0.0.9"
        moved.alias = "iPad"
        engine.onEvent(.devices([phone, moved]))
        #expect(model.preferences.favorites[0].ip == "10.0.0.9")
        #expect(model.preferences.favorites[0].alias == "iPad")
        model.toggleFavorite(moved)
        #expect(model.preferences.favorites.isEmpty)
    }

    @Test func hidesDevicesThatAreGone() {
        var gone = phone
        gone.online = false
        engine.onEvent(.devices([gone, tablet]))
        #expect(model.devices == [tablet])
    }

    @Test(arguments: [
        ("192.168.1.5", "192.168.1.5", nil), (" host.local:8080 ", "host.local", 8080),
        ("fe80::1%en0", "fe80::1%en0", nil), ("[fe80::1]:53317", "fe80::1", 53317),
    ] as [(String, String, Int?)])
    func parsesAddresses(input: String, host: String, port: Int?) throws {
        let parsed = try #require(AppModel.parse(address: input))
        #expect(parsed.host == host)
        #expect(parsed.port == port)
    }

    @Test(arguments: ["", "a b", "http://x/y", "host:99999", "host:abc", ":80", "user@host"])
    func rejectsInvalidAddresses(input: String) {
        #expect(AppModel.parse(address: input) == nil)
    }

    @Test func connectingSelectsTheDevice() {
        model.connect(to: "10.0.0.2")
        guard case .probe(let id, "10.0.0.2", nil) = engine.commands.last else {
            Issue.record("no probe")
            return
        }
        engine.onEvent(.probed(id: "other", fingerprint: "T", error: nil))
        #expect(model.selection.isEmpty, "the answer to an older search")
        engine.onEvent(.probed(id: id, fingerprint: "P", error: nil))
        #expect(model.selection == [phone])
        #expect(model.probe == nil)
    }

    // MARK: Transfers

    func startTransfer() async throws -> String {
        model.click(phone)
        model.add([text("a")])
        model.send()
        return try await engine.sends(1)[0].id
    }

    @Test func showsProgressAndForgetsFinishedTransfers() async throws {
        model.lingerDuration = .milliseconds(50)
        let id = try await startTransfer()
        #expect(model.transfer(to: "P")?.state == .waiting)
        engine.onEvent(.sendProgress(id: id, sent: 1, total: 4, finishedFiles: 0, totalFiles: 1))
        #expect(model.transfer(to: "P")?.state == .sending(fraction: 0.25))
        engine.onEvent(.sendEnded(id: id, outcome: .sent, error: nil))
        #expect(model.transfer(to: "P")?.state == .sent)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.transfer(to: "P") == nil)
    }

    @Test func failedTransfersCanBeRetriedOrTakenBack() async throws {
        let id = try await startTransfer()
        engine.onEvent(.sendEnded(id: id, outcome: .declined, error: nil))
        let failed = try #require(model.transfer(to: "P"))
        #expect(failed.state == .failed("Declined"))
        model.retry(failed)
        let again = try await engine.sends(2)[1]
        #expect(again.items == [.text("a")])
        engine.onEvent(.sendEnded(id: again.id, outcome: .unreachable, error: nil))
        model.returnToShelf(try #require(model.transfer(to: "P")))
        #expect(model.shelf.map(\.content) == [.text("a")])
        #expect(model.transfers.isEmpty)
    }

    @Test func asksForThePIN() async throws {
        let id = try await startTransfer()
        engine.onEvent(.sendEnded(id: id, outcome: .pinRequired, error: nil))
        let transfer = try #require(model.transferNeedingPIN)
        #expect(transfer.state == .needsPIN(wrong: false))
        model.enter(pin: "0000", for: transfer)
        let again = try await engine.sends(2)[1]
        #expect(again.pin == "0000")
        engine.onEvent(.sendEnded(id: again.id, outcome: .pinRequired, error: "wrong"))
        #expect(model.transferNeedingPIN?.state == .needsPIN(wrong: true))
        model.cancel(try #require(model.transferNeedingPIN))
        #expect(model.transfers.isEmpty)
    }

    @Test func cancellingContinuesWithTheNextTransfer() async throws {
        let id = try await startTransfer()
        model.add([text("b")])
        model.send()
        model.cancel(try #require(model.transfer(to: "P")))
        #expect(engine.commands.last == .cancelSend(id: id))
        engine.onEvent(.sendEnded(id: id, outcome: .cancelled, error: nil))
        #expect(try await engine.sends(2)[1].items == [.text("b")])
    }

    @Test func aFileThatCannotBePreparedFails() async throws {
        let bundle = directory.appending(path: "Broken.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: bundle.appending(path: "Contents"), withIntermediateDirectories: true)
        model.click(phone)
        model.add([ShelfItem(.file(bundle))])
        model.send()
        // Bundles are sent as ZIP.
        guard case .file(let url) = try await engine.sends(1)[0].items[0] else { return }
        #expect(url.lastPathComponent == "Broken.app.zip")
        #expect(try Data(contentsOf: url).prefix(2) == Data("PK".utf8))
    }

    // MARK: Shelf

    @Test func ignoresDuplicatesAndAddsUpSizes() async throws {
        let folder = directory.appending(path: "folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: folder.appending(path: "a"))
        try Data(count: 50).write(to: folder.appending(path: "sub/b"))
        model.add([ShelfItem(.file(folder)), text("12345")])
        model.add([ShelfItem(.file(folder))])
        #expect(model.shelf.count == 2)
        for _ in 0..<100 where model.shelfSize == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.shelfSize == 155)
        model.remove(model.shelf[0])
        #expect(model.shelf.map(\.name) == ["12345"])
        model.clearShelf()
        #expect(model.shelf.isEmpty)
    }

    @Test func summarizesItems() {
        #expect([text("a"), text("b")].summary == "2 items")
        #expect([text("hello world")].summary == "Text")
        #expect([text(" https://example.com/x ")].summary == "Link")
        #expect(ShelfItem.link(in: "javascript:alert(1)") == nil)
        #expect(ShelfItem.link(in: "file:///etc/passwd") == nil)
    }

    // MARK: Picker

    @Test func pickedItemsAreSentWithOneClick() async throws {
        model.lingerDuration = .milliseconds(50)
        model.add([text("on the shelf")])
        model.pick([text("a")])
        model.pick([text("a"), text("b")])
        #expect(model.picker?.items.count == 2)
        model.sendPicked(to: phone)
        model.sendPicked(to: phone)
        let sends = try await engine.sends(1)
        #expect(sends[0].items == [.text("a"), .text("b")])
        #expect(model.shelf.count == 1, "the shelf is not affected")
        model.sendPicked(to: tablet)
        let both = try await engine.sends(2)
        engine.onEvent(.sendEnded(id: both[0].id, outcome: .sent, error: nil))
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.picker != nil, "the other device is not done yet")
        engine.onEvent(.sendEnded(id: both[1].id, outcome: .sent, error: nil))
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.picker == nil)
    }

    @Test func thePickerStaysOpenAfterAFailure() async throws {
        model.lingerDuration = .milliseconds(20)
        model.pick([text("a")])
        model.sendPicked(to: phone)
        engine.onEvent(.sendEnded(id: try await engine.sends(1)[0].id, outcome: .declined, error: nil))
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.picker != nil)
        model.retry(try #require(model.transfer(to: "P")))
        engine.onEvent(.sendEnded(id: try await engine.sends(2)[1].id, outcome: .sent, error: nil))
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.picker == nil)
    }

    @Test func newItemsReplaceTheOnesThatWereSent() async throws {
        model.pick([text("a")])
        model.sendPicked(to: phone)
        _ = try await engine.sends(1)
        model.pick([text("b")])
        #expect(model.picker?.items.map(\.content) == [.text("b")])
        model.closePicker()
        #expect(model.transfers.count == 1, "closing does not cancel")
    }

    // MARK: Receiving

    @Test func acceptsAndReceives() {
        engine.onEvent(.incoming(request()))
        #expect(model.reception?.state == .asking)
        model.accept()
        #expect(engine.commands.last == .answer(sessionId: "S", accept: ["1", "2"]))
        engine.onEvent(.receiveProgress(sessionId: "S", received: 5, total: 10))
        #expect(model.reception?.state == .receiving(fraction: 0.5))
        engine.onEvent(
            .receiveEnded(
                sessionId: "S", outcome: .finished, paths: ["/tmp/a", "/tmp/b"], finishedFiles: 2,
                failedFiles: 0, error: nil))
        #expect(model.reception?.state == .received([URL(filePath: "/tmp/a"), URL(filePath: "/tmp/b")]))
        #expect(model.history.map(\.path) == ["/tmp/a", "/tmp/b"])
    }

    @Test func copiesASingleImageInsteadOfKeepingIt() {
        var image = request(id: "I")
        image.files = [IncomingFile(id: "1", name: "Beach.HEIC", size: 3, mime: "application/octet-stream")]
        #expect(image.isSingleImage)
        #expect(!request().isSingleImage, "two files")
        var copied: [URL] = []
        var copies = true
        model.onCopy = { copied.append($0); return copies }
        func receive() {
            engine.onEvent(
                .receiveEnded(
                    sessionId: "I", outcome: .finished, paths: ["/tmp/Beach.HEIC"], finishedFiles: 1,
                    failedFiles: 0, error: nil))
        }

        engine.onEvent(.incoming(image))
        model.accept(copying: true)
        #expect(engine.commands.last == .answer(sessionId: "I", accept: ["1"]))
        receive()
        #expect(copied == [URL(filePath: "/tmp/Beach.HEIC")])
        #expect(model.reception?.state == .copied("Beach.HEIC"))
        #expect(model.history.isEmpty, "there is no file to show")

        // When the clipboard does not take it, the file stays.
        copies = false
        engine.onEvent(.incoming(image))
        model.accept(copying: true)
        receive()
        #expect(model.reception?.state == .received([URL(filePath: "/tmp/Beach.HEIC")]))
        #expect(model.history.count == 1)

        // Save keeps the file.
        engine.onEvent(.incoming(image))
        model.accept()
        receive()
        #expect(copied.count == 2)
        #expect(model.reception?.state == .received([URL(filePath: "/tmp/Beach.HEIC")]))

        // Only a single image is copied.
        engine.onEvent(.incoming(request()))
        model.accept(copying: true)
        #expect(model.reception?.copies == false)
    }

    @Test func keepsWhatWasReceivedInTheMainWindow() async throws {
        func receive(_ id: String) {
            engine.onEvent(.incoming(request(id: id)))
            model.accept()
            engine.onEvent(
                .receiveEnded(
                    sessionId: id, outcome: .finished, paths: ["/tmp/a"], finishedFiles: 1, failedFiles: 0, error: nil))
        }
        model.panelDuration = .milliseconds(20)
        receive("S")
        #expect(model.isReceptionNews)
        #expect(model.reception(from: phone) != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.reception == nil, "only the panel showed it")

        model.keepsReception = { true }
        receive("S2")
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.reception?.state == .received([URL(filePath: "/tmp/a")]))
        #expect(!model.isReceptionNews)
        #expect(model.reception(from: phone) == nil)

        model.clearKeptReception()
        #expect(model.reception == nil, "the window is closed")

        engine.onEvent(.incoming(request(id: "S3")))
        model.clearKeptReception()
        #expect(model.reception?.state == .asking, "a question stays")
    }

    @Test func declinesAndCancels() {
        engine.onEvent(.incoming(request()))
        model.dismissReception()
        #expect(engine.commands.last == .answer(sessionId: "S", accept: nil))
        #expect(model.reception == nil)

        engine.onEvent(.incoming(request(id: "S2")))
        model.accept()
        model.dismissReception()
        #expect(engine.commands.last == .cancelReceive(sessionId: "S2"))
    }

    @Test func incompleteTransfersAreNotShownAsReceived() {
        engine.onEvent(.incoming(request()))
        model.accept()
        engine.onEvent(
            .receiveEnded(
                sessionId: "S", outcome: .incomplete, paths: [], finishedFiles: 0, failedFiles: 1, error: nil))
        guard case .failed = model.reception?.state else {
            Issue.record("\(String(describing: model.reception))")
            return
        }
    }

    @Test func showsMessages() {
        engine.onEvent(.incoming(request(message: "hi")))
        #expect(engine.commands.last == .answer(sessionId: "S", accept: []))
        #expect(model.reception?.state == .message("hi"))
        #expect(model.history.first?.name == "hi")
        #expect(model.history.first?.isMessage == true)
    }

    @Test func savesMessages() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.preferences.setDestination(folder)
        var saved: [URL] = []
        model.onReceivedFiles = { saved += $0 }

        engine.onEvent(.incoming(request(message: "Shopping: milk/eggs\nand bread")))
        model.saveMessage()
        let url = folder.appending(path: "Shopping milk eggs.txt")
        #expect(model.reception?.state == .received([url]))
        #expect(try String(contentsOf: url, encoding: .utf8) == "Shopping: milk/eggs\nand bread")
        #expect(saved == [url])

        model.saveMessage()
        #expect(saved.count == 1, "only a message is saved")

        engine.onEvent(.incoming(request(id: "S2", message: "Shopping: milk/eggs\nand more")))
        model.saveMessage()
        #expect(model.reception?.state == .received([folder.appending(path: "Shopping milk eggs 2.txt")]))
        #expect(try AppModel.save("...", in: folder).lastPathComponent == "Text.txt")
        let missing = folder.appending(path: "Received")
        #expect(try AppModel.save("x", in: missing) == missing.appending(path: "x.txt"), "the folder is made")
    }

    @Test func abortedRequestsDisappear() {
        engine.onEvent(.incoming(request()))
        engine.onEvent(.incomingAborted(sessionId: "other"))
        #expect(model.reception?.state == .asking)
        engine.onEvent(.incomingAborted(sessionId: "S"))
        #expect(model.reception?.isOver == true)
    }

    @Test func followsTheReceivePolicy() {
        model.preferences.receivePolicy = .nobody
        engine.onEvent(.incoming(request(message: "hi")))
        #expect(engine.commands.last == .answer(sessionId: "S", accept: nil))
        #expect(model.reception == nil)

        model.preferences.receivePolicy = .favorites
        engine.onEvent(.incoming(request(id: "S2")))
        #expect(engine.commands.last == .answer(sessionId: "S2", accept: nil))
        model.toggleFavorite(phone)
        model.preferences.quickSave = .off
        engine.onEvent(.incoming(request(id: "S3")))
        #expect(model.reception?.state == .asking)
    }

    @Test func acceptsFromFavoritesOnlyWhenProven() {
        model.toggleFavorite(phone)
        engine.onEvent(.incoming(request(fingerprint: nil)))
        #expect(model.reception?.state == .asking, "an anonymous sender is nobody's favorite")
        engine.onEvent(.incoming(request(id: "S2")))
        #expect(model.reception?.state == .receiving(fraction: 0))
        #expect(engine.commands.last == .answer(sessionId: "S2", accept: ["1", "2"]))
    }

    @Test func acceptsEverythingWhenAskedTo() {
        model.preferences.quickSave = .on
        engine.onEvent(.incoming(request(fingerprint: nil)))
        #expect(model.reception?.state == .receiving(fraction: 0))
    }

    // MARK: Links

    @Test func sharesTheShelfViaLink() async throws {
        model.shareViaLink()
        #expect(model.link == nil, "there is nothing to share")
        model.add([text("hello")])
        model.shareViaLink()
        for _ in 0..<200 where engine.configs.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let link = try #require(engine.configs.last?.link)
        #expect(link.mode == .share)
        #expect(try String(contentsOfFile: link.paths[0], encoding: .utf8) == "hello")
        engine.onEvent(.started(port: 5, fingerprint: "ME", addresses: ["fe::1", "10.0.0.9"], multicastError: nil))
        #expect(model.link?.urls.map(\.absoluteString) == ["http://10.0.0.9:5", "http://[fe::1]:5"])

        engine.onEvent(.linkRequest(sessionId: "10.0.0.3", ip: "10.0.0.3", userAgent: "Mozilla/5.0 Chrome/1 Safari/1"))
        let request = try #require(model.link?.requests.first)
        #expect(request.browser == "Chrome")
        model.answer(request, accept: true)
        #expect(engine.commands.last == .answerLink(sessionId: "10.0.0.3", accept: true))
        #expect(model.link?.requests.isEmpty == true)

        model.endLink()
        #expect(engine.configs.count == 3)
        #expect(engine.configs.last?.link == nil)
    }

    @Test func linksWaitForTransfers() async throws {
        _ = try await startTransfer()
        model.receiveViaLink()
        #expect(model.link == nil)
    }

    // MARK: Engine

    @Test func renames() {
        model.rename(to: "  ")
        model.rename(to: model.preferences.deviceName)
        #expect(engine.configs.count == 1, "there is nothing to change")
        model.rename(to: " Kitchen Mac\n")
        #expect(model.preferences.deviceName == "Kitchen Mac")
        #expect(engine.configs.last?.alias == "Kitchen Mac")
        model.rename(to: String(repeating: "x", count: 100))
        #expect(model.preferences.deviceName.count == 40)
    }

    @Test func restartsWaitForTransfers() async throws {
        let id = try await startTransfer()
        model.restart()
        #expect(engine.configs.count == 1)
        engine.onEvent(.sendEnded(id: id, outcome: .sent, error: nil))
        #expect(engine.configs.count == 2)
    }

    @Test func aFailedEngineEndsTransfers() async throws {
        _ = try await startTransfer()
        engine.onEvent(.incoming(request()))
        engine.onEvent(.failed("no"))
        #expect(model.status == .failed("no"))
        #expect(!model.hasActiveTransfers)
    }

    @Test func settingsReachTheEngine() {
        model.preferences.deviceName = "  "
        model.preferences.pin = "12"
        model.toggleFavorite(phone)
        model.start()
        let config = engine.configs.last!
        #expect(config.alias == Mac.name)
        #expect(config.pin == "12")
        #expect(config.knownHosts == [.init(host: "10.0.0.2", port: 53317, https: true)])
    }

    @Test func historyAndPreferencesSurviveRestarts() {
        let name = UUID().uuidString
        let first = Preferences(defaults: UserDefaults(suiteName: name)!)
        first.receivePolicy = .favorites
        first.favorites = [Favorite(fingerprint: "x", ip: "10.0.0.1", port: 1, alias: "X")]
        let second = Preferences(defaults: UserDefaults(suiteName: name)!)
        #expect(second.receivePolicy == .favorites)
        #expect(second.favorites == first.favorites)

        engine.onEvent(.incoming(request(message: "hi")))
        let again = AppModel(engine: FakeEngine(), preferences: second)
        #expect(again.history == second.history)
    }
}
