import Foundation
import Observation

/// Something being sent to one device.
public struct Transfer: Identifiable {
    public enum State: Equatable {
        /// Waits for an earlier transfer to the same device.
        case queued
        case preparing
        /// The other device asks its user.
        case waiting
        case sending(fraction: Double)
        case needsPIN(wrong: Bool)
        case sent
        case failed(String)
    }

    public let id: String
    public let fingerprint: String
    public let deviceName: String
    public let items: [ShelfItem]
    public internal(set) var state: State
    var pin: String?

    public var isActive: Bool {
        switch state {
        case .queued, .preparing, .waiting, .sending, .needsPIN: true
        case .sent, .failed: false
        }
    }
}

/// What the panel for incoming transfers shows.
public struct Reception: Identifiable, Equatable {
    public enum State: Equatable {
        case asking
        case receiving(fraction: Double)
        case received([URL])
        /// The image with this name is on the clipboard, and not kept as a file.
        case copied(String)
        case message(String)
        case failed(String)
    }

    public let request: IncomingRequest
    public internal(set) var state: State
    /// Whether the received image goes to the clipboard instead of the folder.
    public internal(set) var copies = false

    public var id: String { request.id }
    public var isOver: Bool {
        switch state {
        case .asking, .receiving: false
        case .received, .copied, .message, .failed: true
        }
    }
}

/// What browsers can do at a link to this Mac.
public struct LinkSharing: Equatable {
    public enum Mode: Equatable {
        /// Download these files and folders.
        case share([URL])
        /// Upload files.
        case receive
    }

    /// A browser that wants to download.
    public struct Request: Identifiable, Equatable {
        public let id: String
        public let ip: String
        public let userAgent: String?

        public var browser: String {
            let agent = userAgent ?? ""
            // Most browsers claim to be several others, too.
            let names = [("Edg", "Edge"), ("OPR", "Opera"), ("Firefox", "Firefox"), ("FxiOS", "Firefox"),
                ("CriOS", "Chrome"), ("Chrome", "Chrome"), ("Safari", "Safari")]
            return names.first { agent.contains($0.0 + "/") }?.1 ?? "A browser"
        }
    }

    public let mode: Mode
    /// Empty until the link works.
    public internal(set) var urls: [URL] = []
    public internal(set) var requests: [Request] = []
}

public enum EngineStatus: Equatable {
    case starting
    case running
    case failed(String)
}

public enum Feedback { case sent, received, request, failed }

@Observable
public final class AppModel {
    public let preferences: Preferences
    @ObservationIgnored private let engine: any EngineClient
    @ObservationIgnored private let network: NetworkOptions?

    public private(set) var status = EngineStatus.starting
    /// The fingerprint by which other devices recognize this Mac. It is known when the engine runs.
    public private(set) var fingerprint: String?
    public private(set) var allDevices: [Device] = []
    public private(set) var shelf: [ShelfItem] = []
    /// The size of the shelf in bytes, `nil` while it is being determined.
    public private(set) var shelfSize: Int64?
    public private(set) var transfers: [Transfer] = []
    public private(set) var reception: Reception?
    /// Whether the reception deserves attention outside of the main window.
    public private(set) var isReceptionNews = false
    /// Whether what was received stays until the user closes it. It does in the
    /// main window, and goes away by itself where there is only the panel.
    @ObservationIgnored public var keepsReception: () -> Bool = { false }
    public var history: [HistoryEntry] { preferences.history }
    /// The fingerprints the user selected. Can contain devices that went away.
    private var selected: Set<String> = []

    /// What the picker sends, `nil` while it is closed.
    public private(set) var picker: Picker?

    /// What browsers can do, `nil` when there is no link.
    public private(set) var link: LinkSharing?

    /// The running search for a device at an address, and how it ended.
    public private(set) var probe: ProbeState?

    /// Called for events that deserve a sound.
    @ObservationIgnored public var onFeedback: (Feedback) -> Void = { _ in }
    /// Called with the files and folders of a finished transfer.
    @ObservationIgnored public var onReceivedFiles: ([URL]) -> Void = { _ in }
    /// Puts a received image on the clipboard and removes the file. Returns
    /// whether the image is on the clipboard.
    @ObservationIgnored public var onCopy: (URL) -> Bool = { _ in false }

    @ObservationIgnored private var sizeTask: Task<Void, Never>?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var staleTask: Task<Void, Never>?
    @ObservationIgnored private var restartPending = false

    /// How long a finished transfer stays visible.
    @ObservationIgnored public var lingerDuration = Duration.seconds(4)
    @ObservationIgnored public var panelDuration = Duration.seconds(12)

    /// Items from Finder or another app that only need a device. They are
    /// separate from the shelf, and a click on a device sends them.
    public struct Picker {
        public internal(set) var items: [ShelfItem]
        /// The transfers that were started with it.
        public internal(set) var transfers: Set<String> = []
    }

    public enum ProbeState: Equatable {
        case searching(id: String)
        case failed(String)
    }

    public init(engine: any EngineClient, preferences: Preferences, network: NetworkOptions? = nil) {
        self.engine = engine
        self.preferences = preferences
        self.network = network
        engine.onEvent = { [weak self] event in self?.handle(event) }
    }

    // MARK: Engine

    public func start() {
        retryTask?.cancel()
        restartPending = false
        status = .starting
        link?.urls = []
        link?.requests = []
        guard let identity = preferences.identity(generate: engine.generateIdentity) else {
            status = .failed("Could not create a certificate")
            return
        }
        let name = preferences.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let network = network ?? preferences.network
        engine.start(
            EngineConfig(
                alias: name.isEmpty ? Mac.name : name,
                deviceModel: preferences.deviceModel,
                deviceType: preferences.deviceType,
                identity: identity,
                destination: preferences.destination.path(percentEncoded: false),
                port: network.port,
                discoveryPort: network.discoveryPort,
                pin: preferences.pin.isEmpty ? nil : preferences.pin,
                knownHosts: preferences.favorites.filter { !$0.ip.isEmpty }.map {
                    .init(host: $0.ip, port: $0.port, https: true)
                },
                scan: network.scan,
                multicastGroup: network.multicastGroup,
                networkWhitelist: network.whitelist,
                networkBlacklist: network.blacklist,
                link: link.map { link in
                    switch link.mode {
                    case .share(let urls): .init(mode: .share, paths: urls.map { $0.path(percentEncoded: false) })
                    case .receive: .init(mode: .receive, paths: [])
                    }
                }))
    }

    public func stop() {
        retryTask?.cancel()
        engine.stop()
    }

    /// Restarts the engine, e.g. after the network changed. Waits for running
    /// transfers, because the restart would end them.
    public func restart() {
        if hasActiveTransfers {
            restartPending = true
        } else {
            start()
        }
    }

    /// Changes the name that other devices see.
    public func rename(to name: String) {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !name.isEmpty, name != preferences.deviceName else { return }
        preferences.deviceName = name
        restart()
    }

    public var hasActiveTransfers: Bool {
        if let reception, !reception.isOver { return true }
        return transfers.contains(where: \.isActive)
    }

    private func restartIfPending() {
        if restartPending, !hasActiveTransfers { start() }
    }

    private func retryLater(after delay: Duration) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.restart() }
        }
    }

    public func refresh() { engine.send(.refresh) }
    public func setActive(_ active: Bool) { engine.send(.setActive(active)) }

    public func setDestination(_ url: URL?) {
        preferences.setDestination(url)
        engine.send(.setDestination(preferences.destination))
    }

    // MARK: Devices

    /// The devices to show: those that are there, and those that something is
    /// being sent to.
    public var devices: [Device] {
        allDevices
            .filter { device in device.online || transfer(to: device.id)?.isActive == true }
            .sorted { a, b in
                let favorites = (preferences.isFavorite(a.id), preferences.isFavorite(b.id))
                if favorites.0 != favorites.1 { return favorites.0 }
                let order = a.alias.localizedStandardCompare(b.alias)
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            }
    }

    public var selection: [Device] { devices.filter { selected.contains($0.id) } }
    public func isSelected(_ device: Device) -> Bool { selected.contains(device.id) }

    /// The user clicked a device. `extend` adds it to the selection.
    public func click(_ device: Device, extend: Bool = false) {
        if extend {
            selected.formSymmetricDifference([device.id])
        } else if selection.map(\.id) == [device.id] {
            selected = []
        } else {
            selected = [device.id]
        }
    }

    public func clearSelection() { selected = [] }

    public func toggleFavorite(_ device: Device) {
        if preferences.isFavorite(device.id) {
            preferences.favorites.removeAll { $0.fingerprint == device.id }
        } else {
            preferences.favorites.append(
                Favorite(
                    fingerprint: device.id, ip: device.host ?? "", port: device.port ?? 53317, alias: device.alias))
        }
    }

    /// Looks for a device at an address like `192.168.1.5` or `192.168.1.5:53317`.
    public func connect(to address: String) {
        guard let (host, port) = Self.parse(address: address) else {
            probe = .failed("Enter an address like 192.168.1.20.")
            return
        }
        let id = UUID().uuidString
        probe = .searching(id: id)
        engine.send(.probe(id: id, host: host, port: port))
    }

    public func clearProbe() { probe = nil }

    nonisolated static func parse(address: String) -> (host: String, port: Int?)? {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty, !address.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }) else {
            return nil
        }
        if address.hasPrefix("["), let end = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<end])
            let rest = address[address.index(after: end)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()) else { return nil }
            return (host, Int(port))
        }
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1: return (address, nil)
        case 2:
            guard !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else { return nil }
            return (String(parts[0]), Int(port))
        default: return (address, nil)
        }
    }

    // MARK: Shelf

    /// The user added items: by dropping them anywhere, by pasting them or by
    /// choosing files. Items dropped on a device go to it at once, and the
    /// shelf stays as it is.
    public func add(_ items: [ShelfItem], to device: Device? = nil) {
        if let device {
            if !items.isEmpty { send(items, to: device) }
            return
        }
        for item in items where !shelf.contains(where: { $0.content == item.content }) {
            shelf.append(item)
        }
        shelfChanged()
    }

    public func remove(_ item: ShelfItem) {
        shelf.removeAll { $0.id == item.id }
        shelfChanged()
    }

    public func clearShelf() {
        shelf = []
        shelfChanged()
    }

    private func shelfChanged() {
        sizeTask?.cancel()
        shelfSize = nil
        let items = shelf
        sizeTask = Task { [weak self] in
            let size = await Self.size(of: items)
            if !Task.isCancelled { self?.shelfSize = size }
        }
    }

    @concurrent
    private nonisolated static func size(of items: [ShelfItem]) async -> Int64 {
        items.reduce(0) { $0 + $1.size() }
    }

    // MARK: Sending

    public var canSend: Bool { !shelf.isEmpty && !selection.isEmpty }

    /// Sends the shelf to the selected devices.
    public func send() {
        guard canSend else { return }
        let items = shelf
        for device in selection { send(items, to: device) }
        clearShelf()
    }

    @discardableResult
    private func send(_ items: [ShelfItem], to device: Device) -> String {
        // Finished and failed transfers make room for the new one.
        transfers.removeAll { $0.fingerprint == device.id && !$0.isActive }
        let transfer = Transfer(
            id: UUID().uuidString, fingerprint: device.id, deviceName: device.alias, items: items, state: .queued)
        transfers.append(transfer)
        startNext(for: device.id)
        return transfer.id
    }

    // MARK: Picker

    /// Asks for the device to send the items to.
    public func pick(_ items: [ShelfItem]) {
        guard !items.isEmpty else { return }
        if picker?.transfers.isEmpty == true {
            // Finder delivers large selections in several parts.
            let new = items.filter { item in picker?.items.contains { $0.content == item.content } == false }
            picker?.items.append(contentsOf: new)
        } else {
            picker = Picker(items: items)
        }
    }

    public func sendPicked(to device: Device) {
        guard let picker, transfer(to: device.id)?.isActive != true else { return }
        self.picker?.transfers.insert(send(picker.items, to: device))
    }

    /// Closes the picker. What was started continues.
    public func closePicker() { picker = nil }

    private func closePickerIfDone() {
        guard let picker, !picker.transfers.isEmpty else { return }
        let own = transfers.filter { picker.transfers.contains($0.id) }
        if own.allSatisfy({ $0.state == .sent }) { closePicker() }
    }

    // MARK: Links

    /// Lets browsers download what is on the shelf, until `endLink`.
    public func shareViaLink() {
        guard canStartLink, !shelf.isEmpty else { return }
        let items = shelf
        Task {
            guard let files = try? await OutgoingItems.files(items), canStartLink else { return onFeedback(.failed) }
            startLink(.share(files))
        }
    }

    /// Lets browsers send files to this Mac, until `endLink`.
    public func receiveViaLink() {
        if canStartLink { startLink(.receive) }
    }

    /// The engine has to restart, which would end transfers.
    public var canStartLink: Bool { link == nil && !hasActiveTransfers }

    private func startLink(_ mode: LinkSharing.Mode) {
        link = LinkSharing(mode: mode)
        start()
    }

    public func endLink() {
        guard link != nil else { return }
        link = nil
        restart()
    }

    public func answer(_ request: LinkSharing.Request, accept: Bool) {
        link?.requests.removeAll { $0.id == request.id }
        engine.send(.answerLink(sessionId: request.id, accept: accept))
    }

    // MARK: Transfers

    /// The transfer to show for a device.
    public func transfer(to fingerprint: String) -> Transfer? {
        let transfers = transfers.filter { $0.fingerprint == fingerprint }
        return transfers.first(where: { $0.isActive }) ?? transfers.last
    }

    public func queuedCount(for fingerprint: String) -> Int {
        transfers.count { $0.fingerprint == fingerprint && $0.state == .queued }
    }

    public func cancel(_ transfer: Transfer) {
        guard let index = transfers.firstIndex(where: { $0.id == transfer.id }) else { return }
        switch transfers[index].state {
        case .waiting, .sending:
            engine.send(.cancelSend(id: transfer.id))
        case .queued, .preparing, .needsPIN, .sent, .failed:
            transfers.remove(at: index)
            startNext(for: transfer.fingerprint)
            restartIfPending()
        }
    }

    public func retry(_ transfer: Transfer) {
        guard case .failed = transfer.state, let device = allDevices.first(where: { $0.id == transfer.fingerprint })
        else { return }
        let wasPicked = picker?.transfers.contains(transfer.id) == true
        let id = send(transfer.items, to: device)
        if wasPicked { picker?.transfers.insert(id) }
    }

    /// Takes a failed transfer back, so that the items can be sent elsewhere.
    public func returnToShelf(_ transfer: Transfer) {
        guard !transfer.isActive else { return }
        transfers.removeAll { $0.id == transfer.id }
        for item in transfer.items where !shelf.contains(where: { $0.content == item.content }) {
            shelf.append(item)
        }
        shelfChanged()
    }

    public func enter(pin: String, for transfer: Transfer) {
        guard let index = transfers.firstIndex(where: { $0.id == transfer.id }) else { return }
        transfers[index].pin = pin
        start(transfers[index])
    }

    /// The transfer that waits for the user to enter a PIN.
    public var transferNeedingPIN: Transfer? {
        transfers.first { if case .needsPIN = $0.state { true } else { false } }
    }

    private func startNext(for fingerprint: String) {
        let own = transfers.filter { $0.fingerprint == fingerprint && $0.isActive }
        // A device accepts one transfer at a time.
        guard own.allSatisfy({ $0.state == .queued }), let next = own.first else { return }
        start(next)
    }

    private func start(_ transfer: Transfer) {
        update(transfer.id) { $0.state = .preparing }
        Task {
            do {
                let items = try await OutgoingItems.prepare(transfer.items)
                // The user can have cancelled it in the meantime.
                guard transfers.contains(where: { $0.id == transfer.id }) else { return }
                update(transfer.id) { $0.state = .waiting }
                engine.send(
                    .send(id: transfer.id, fingerprint: transfer.fingerprint, items: items, pin: transfer.pin))
            } catch {
                fail(transfer.id, error.localizedDescription)
            }
        }
    }

    private func update(_ id: String, _ change: (inout Transfer) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[index])
    }

    private func fail(_ id: String, _ message: String) {
        guard let transfer = transfers.first(where: { $0.id == id }) else { return }
        update(id) { $0.state = .failed(message) }
        onFeedback(.failed)
        startNext(for: transfer.fingerprint)
    }

    private func sendEnded(_ id: String, _ outcome: SendOutcome, _ error: String?) {
        guard let transfer = transfers.first(where: { $0.id == id }) else { return }
        switch outcome {
        case .sent:
            update(id) { $0.state = .sent }
            onFeedback(.sent)
            Task { [weak self, lingerDuration] in
                try? await Task.sleep(for: lingerDuration)
                self?.closePickerIfDone()
                self?.transfers.removeAll { $0.id == id }
            }
            startNext(for: transfer.fingerprint)
        case .cancelled:
            transfers.removeAll { $0.id == id }
            startNext(for: transfer.fingerprint)
        case .pinRequired: update(id) { $0.state = .needsPIN(wrong: error != nil) }
        case .declined: fail(id, "Declined")
        case .cancelledByPeer: fail(id, "Cancelled by \(transfer.deviceName)")
        case .busy: fail(id, "Busy with another transfer")
        case .unreachable: fail(id, "Not reachable")
        case .empty: fail(id, "The folder is empty")
        case .failed: fail(id, error ?? "Not sent")
        }
        restartIfPending()
    }

    // MARK: Receiving

    private func received(_ request: IncomingRequest) {
        let isFavorite = preferences.isFavorite(request.fingerprint)
        switch preferences.receivePolicy {
        case .nobody: return engine.send(.answer(sessionId: request.sessionId, accept: nil))
        case .favorites where !isFavorite:
            return engine.send(.answer(sessionId: request.sessionId, accept: nil))
        case .everyone, .favorites: break
        }

        if let message = request.message {
            engine.send(.answer(sessionId: request.sessionId, accept: []))
            addToHistory([HistoryEntry(message: message, sender: request.alias)])
            show(Reception(request: request, state: .message(message)))
            onFeedback(.received)
        } else if preferences.quickSave == .on || preferences.quickSave == .paired && isFavorite {
            show(Reception(request: request, state: .asking))
            accept()
        } else {
            show(Reception(request: request, state: .asking))
            onFeedback(.request)
        }
    }

    /// Accepts the request. With `copying`, a single image goes to the
    /// clipboard when it arrives, and no file is kept.
    public func accept(copying: Bool = false) {
        guard let reception, reception.state == .asking else { return }
        self.reception?.state = .receiving(fraction: 0)
        self.reception?.copies = copying && reception.request.isSingleImage
        engine.send(.answer(sessionId: reception.id, accept: reception.request.files.map(\.id)))
    }

    /// Declines, cancels or closes, depending on what the panel shows.
    public func dismissReception() {
        guard let reception else { return }
        switch reception.state {
        case .asking: engine.send(.answer(sessionId: reception.id, accept: nil))
        case .receiving: engine.send(.cancelReceive(sessionId: reception.id))
        case .received, .copied, .message, .failed: break
        }
        show(nil)
        restartIfPending()
    }

    /// Saves the text that the reception shows as a file in the folder for
    /// received files.
    public func saveMessage() {
        guard let reception, case .message(let message) = reception.state else { return }
        do {
            let url = try Self.save(message, in: preferences.destination)
            show(Reception(request: reception.request, state: .received([url])))
            onReceivedFiles([url])
        } catch {
            NSLog("LocalSend: cannot save the text: %@", "\(error)")
            show(Reception(request: reception.request, state: .failed("The text could not be saved.")))
        }
    }

    /// Writes `text` to a new file with a name from its first line.
    nonisolated static func save(_ text: String, in folder: URL) throws -> URL {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var name = String(line.map { "/:\\".contains($0) ? " " : $0 })
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        name = String(name.prefix(40)).trimmingCharacters(in: .whitespaces.union(.init(charactersIn: ".")))
        if name.isEmpty { name = "Text" }
        let data = Data(text.utf8)
        // The engine makes the folder only when the first file arrives.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var number = 1
        while true {
            let url = folder.appending(path: number == 1 ? "\(name).txt" : "\(name) \(number).txt")
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    /// The reception that comes from this device, when it is still news.
    public func reception(from device: Device) -> Reception? {
        guard isReceptionNews, let reception, reception.request.fingerprint == device.id else { return nil }
        return reception
    }

    /// Forgets what the main window kept, when that closes.
    public func clearKeptReception() {
        if !isReceptionNews, reception?.isOver == true { reception = nil }
    }

    /// Keeps the panel open while the pointer is over it.
    public func holdReception(_ hold: Bool) {
        dismissTask?.cancel()
        if !hold { dismissLater() }
    }

    private func show(_ reception: Reception?) {
        dismissTask?.cancel()
        self.reception = reception
        isReceptionNews = reception != nil
        dismissLater()
    }

    private func dismissLater() {
        // A message stays until it was read.
        guard let reception, reception.isOver else { return }
        if case .message = reception.state { return }
        dismissTask = Task { [weak self, panelDuration] in
            try? await Task.sleep(for: panelDuration)
            guard let self, !Task.isCancelled else { return }
            isReceptionNews = false
            if !keepsReception() { self.reception = nil }
        }
    }

    private func receiveEnded(
        _ sessionId: String, _ outcome: ReceiveOutcome, _ urls: [URL], failedFiles: Int, error: String?
    ) {
        defer { restartIfPending() }
        if outcome == .finished, urls.count == 1, let reception, reception.id == sessionId, reception.copies,
            onCopy(urls[0])
        {
            show(Reception(request: reception.request, state: .copied(urls[0].lastPathComponent)))
            onFeedback(.received)
            return
        }
        if !urls.isEmpty, let request = reception?.request, request.id == sessionId {
            addToHistory(urls.map { HistoryEntry(file: $0, sender: request.alias) })
            onReceivedFiles(urls)
        }
        guard let request = reception?.request, request.id == sessionId else { return }
        switch outcome {
        case .finished:
            show(Reception(request: request, state: .received(urls)))
            onFeedback(.received)
        case .stopped: show(nil)
        case .cancelled:
            show(Reception(request: request, state: .failed("\(request.alias) cancelled the transfer.")))
            onFeedback(.failed)
        case .incomplete, .lost:
            let message = error ?? "The connection to \(request.alias) was lost."
            show(Reception(request: request, state: .failed(message)))
            onFeedback(.failed)
        }
    }

    // MARK: Events

    private func handle(_ event: EngineEvent) {
        switch event {
        case .started(let port, let fingerprint, let addresses, _):
            status = .running
            self.fingerprint = fingerprint
            // The addresses of IPv6 are too long to type.
            let hosts = addresses.sorted { !$0.contains(":") && $1.contains(":") }
            link?.urls = hosts.compactMap { URL(string: "http://\($0.contains(":") ? "[\($0)]" : $0):\(port)") }
            forgetOldDevices()
        case .failed(let error):
            status = .failed(error)
            link = nil
            endEverything()
            retryLater(after: .seconds(10))
        case .broken: retryLater(after: .seconds(2))
        case .devices(let devices):
            staleTask?.cancel()
            allDevices = devices
            updateFavorites()
            for favorite in preferences.favorites where favorite.hasCustomAlias {
                guard let index = allDevices.firstIndex(where: { $0.id == favorite.fingerprint }) else { continue }
                allDevices[index].alias = favorite.alias
            }
        case .probed(let id, let fingerprint, let error):
            guard probe == .searching(id: id) else { return }
            if let fingerprint {
                probe = nil
                selected = [fingerprint]
            } else {
                probe = .failed(error ?? "No device was found.")
            }
        case .incoming(let request): received(request)
        case .incomingAborted(let sessionId):
            guard let reception, reception.id == sessionId, !reception.isOver else { return }
            show(Reception(request: reception.request, state: .failed("\(reception.request.alias) cancelled.")))
            restartIfPending()
        case .linkRequest(let sessionId, let ip, let userAgent):
            let request = LinkSharing.Request(id: sessionId, ip: ip, userAgent: userAgent)
            if preferences.acceptsBrowsers { return engine.send(.answerLink(sessionId: sessionId, accept: true)) }
            link?.requests.removeAll { $0.id == sessionId }
            link?.requests.append(request)
            onFeedback(.request)
        case .receiveProgress(let sessionId, let received, let total):
            guard reception?.id == sessionId, case .receiving = reception?.state else { return }
            reception?.state = .receiving(fraction: total > 0 ? min(1, Double(received) / Double(total)) : 0)
        case .receiveEnded(let sessionId, let outcome, let paths, _, let failedFiles, let error):
            receiveEnded(
                sessionId, outcome, paths.map { URL(filePath: $0) }, failedFiles: failedFiles, error: error)
        case .sendWaiting: break
        case .sendProgress(let id, let sent, let total, _, _):
            update(id) { $0.state = .sending(fraction: total > 0 ? Double(sent) / Double(total) : 0) }
        case .sendEnded(let id, let outcome, let error): sendEnded(id, outcome, error)
        }
    }

    /// After a restart, the devices of the last run stay visible until the first
    /// ones are found again, so that the window does not flicker.
    private func forgetOldDevices() {
        staleTask?.cancel()
        staleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.allDevices = [] }
        }
    }

    /// The engine is gone, so nothing that is running will report its end.
    private func endEverything() {
        for transfer in transfers where transfer.isActive {
            update(transfer.id) { $0.state = .failed("Not sent") }
        }
        if let reception, !reception.isOver { show(nil) }
    }

    /// Keeps the stored name and address of favorites current.
    private func updateFavorites() {
        let updated = preferences.favorites.map { favorite in
            guard let device = allDevices.first(where: { $0.id == favorite.fingerprint && $0.online }) else {
                return favorite
            }
            var favorite = favorite
            favorite.ip = device.host ?? favorite.ip
            favorite.port = device.port ?? favorite.port
            if !favorite.hasCustomAlias { favorite.alias = device.alias }
            return favorite
        }
        if updated != preferences.favorites { preferences.favorites = updated }
    }

    #if HARNESS
        /// Shows devices that do not exist.
        public func injectDevices(_ devices: [Device]) { handle(.devices(devices)) }
        public func inject(_ event: EngineEvent) { handle(event) }
    #endif

    // MARK: History

    private func addToHistory(_ entries: [HistoryEntry]) {
        if preferences.savesHistory { preferences.history = entries + preferences.history }
    }

    public func clearHistory() { preferences.history = [] }
}
