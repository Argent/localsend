import Foundation
import UniformTypeIdentifiers

/// A device on the network.
public nonisolated struct Device: Codable, Equatable, Identifiable, Sendable {
    public var fingerprint: String
    public var alias: String
    public var model: String?
    public var kind: String
    public var host: String?
    public var port: Int?
    public var https: Bool
    public var online: Bool

    public var id: String { fingerprint }

    public init(
        fingerprint: String, alias: String, model: String? = nil, kind: String = "desktop",
        host: String? = nil, port: Int? = nil, https: Bool = true, online: Bool = true
    ) {
        self.fingerprint = fingerprint
        self.alias = alias
        self.model = model
        self.kind = kind
        self.host = host
        self.port = port
        self.https = https
        self.online = online
    }

    /// The SF Symbol that looks like this device.
    public var symbol: String { Self.symbol(kind: kind, model: model) }

    public static func symbol(kind: String, model: String?) -> String {
        let model = model?.lowercased() ?? ""
        if model.contains("ipad") { return "ipad" }
        if model.contains("iphone") { return "iphone" }
        if model.contains("imac") { return "desktopcomputer" }
        if model.contains("mac mini") { return "macmini.fill" }
        if model.contains("mac") { return "laptopcomputer" }
        return switch kind {
        case "mobile": model.contains("apple") ? "iphone" : "smartphone"
        case "web": "globe"
        case "headless": "apple.terminal.fill"
        case "server": "server.rack"
        default: model.contains("windows") || model.contains("linux") ? "desktopcomputer" : "laptopcomputer"
        }
    }
}

public nonisolated struct IncomingFile: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var size: Int64
    public var mime: String

    public init(id: String, name: String, size: Int64, mime: String) {
        self.id = id
        self.name = name
        self.size = size
        self.mime = mime
    }
}

/// Another device wants to send something.
public nonisolated struct IncomingRequest: Codable, Equatable, Identifiable, Sendable {
    public var sessionId: String
    public var alias: String
    public var model: String?
    public var kind: String
    /// Proven by the sender's certificate, `nil` when it has none.
    public var fingerprint: String?
    public var files: [IncomingFile]
    /// The text, when the request is just a message.
    public var message: String?

    public var id: String { sessionId }
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    public var symbol: String { Device.symbol(kind: kind, model: model) }
    /// Whether the request is for one image, which can go to the clipboard.
    public var isSingleImage: Bool {
        guard files.count == 1, message == nil else { return false }
        let type = UTType(filenameExtension: (files[0].name as NSString).pathExtension)
        return type?.conforms(to: .image) ?? files[0].mime.hasPrefix("image/")
    }

    public init(
        sessionId: String, alias: String, model: String? = nil, kind: String = "mobile",
        fingerprint: String?, files: [IncomingFile], message: String? = nil
    ) {
        self.sessionId = sessionId
        self.alias = alias
        self.model = model
        self.kind = kind
        self.fingerprint = fingerprint
        self.files = files
        self.message = message
    }
}

public nonisolated enum SendOutcome: String, Codable, Sendable {
    case sent, declined, cancelled, cancelledByPeer, pinRequired, busy, unreachable, empty, failed
}

public nonisolated enum ReceiveOutcome: String, Codable, Sendable {
    case finished, incomplete, cancelled, stopped, lost
}

/// What the engine reports. Mirrors `Event` in `bridge/src/protocol.rs`.
public nonisolated enum EngineEvent: Decodable, Equatable, Sendable {
    case started(port: Int, fingerprint: String, addresses: [String], multicastError: String?)
    case failed(String)
    case broken(String)
    case devices([Device])
    case probed(id: String, fingerprint: String?, error: String?)
    case incoming(IncomingRequest)
    case incomingAborted(sessionId: String)
    case linkRequest(sessionId: String, ip: String, userAgent: String?)
    case receiveProgress(sessionId: String, received: Int64, total: Int64)
    case receiveEnded(
        sessionId: String, outcome: ReceiveOutcome, paths: [String], finishedFiles: Int, failedFiles: Int,
        error: String?)
    case sendWaiting(id: String, totalBytes: Int64, totalFiles: Int)
    case sendProgress(id: String, sent: Int64, total: Int64, finishedFiles: Int, totalFiles: Int)
    case sendEnded(id: String, outcome: SendOutcome, error: String?)

    private enum Key: String, CodingKey {
        case type, port, fingerprint, addresses, multicastError, error, devices, id, sessionId
        case receivedBytes, totalBytes, outcome, paths, finishedFiles, failedFiles, totalFiles, sentBytes
        case ip, userAgent
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func get<T: Decodable>(_ key: Key) throws -> T { try c.decode(T.self, forKey: key) }
        func optional(_ key: Key) throws -> String? { try c.decodeIfPresent(String.self, forKey: key) }

        switch try c.decode(String.self, forKey: .type) {
        case "started":
            self = .started(
                port: try get(.port), fingerprint: try get(.fingerprint), addresses: try get(.addresses),
                multicastError: try optional(.multicastError))
        case "failed": self = .failed(try get(.error))
        case "broken": self = .broken(try get(.error))
        case "devices": self = .devices(try get(.devices))
        case "probed":
            self = .probed(id: try get(.id), fingerprint: try optional(.fingerprint), error: try optional(.error))
        case "incoming": self = .incoming(try IncomingRequest(from: decoder))
        case "incomingAborted": self = .incomingAborted(sessionId: try get(.sessionId))
        case "linkRequest":
            self = .linkRequest(
                sessionId: try get(.sessionId), ip: try get(.ip), userAgent: try optional(.userAgent))
        case "receiveProgress":
            self = .receiveProgress(
                sessionId: try get(.sessionId), received: try get(.receivedBytes), total: try get(.totalBytes))
        case "receiveEnded":
            self = .receiveEnded(
                sessionId: try get(.sessionId), outcome: try get(.outcome), paths: try get(.paths),
                finishedFiles: try get(.finishedFiles), failedFiles: try get(.failedFiles),
                error: try optional(.error))
        case "sendWaiting":
            self = .sendWaiting(
                id: try get(.id), totalBytes: try get(.totalBytes), totalFiles: try get(.totalFiles))
        case "sendProgress":
            self = .sendProgress(
                id: try get(.id), sent: try get(.sentBytes), total: try get(.totalBytes),
                finishedFiles: try get(.finishedFiles), totalFiles: try get(.totalFiles))
        case "sendEnded":
            self = .sendEnded(id: try get(.id), outcome: try get(.outcome), error: try optional(.error))
        case let type:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown event \(type)")
        }
    }
}

public nonisolated enum OutgoingItem: Equatable, Sendable {
    case file(URL)
    case text(String)

    var json: [String: Any] {
        switch self {
        case .file(let url): ["kind": "file", "path": url.path(percentEncoded: false)]
        case .text(let text): ["kind": "text", "text": text]
        }
    }
}

/// What the engine can be told. Mirrors `Command` in `bridge/src/protocol.rs`.
public nonisolated enum EngineCommand: Equatable, Sendable {
    case refresh
    case setActive(Bool)
    case probe(id: String, host: String, port: Int?)
    case send(id: String, fingerprint: String, items: [OutgoingItem], pin: String?)
    case cancelSend(id: String)
    case answer(sessionId: String, accept: [String]?)
    case cancelReceive(sessionId: String)
    case setDestination(URL)
    case answerLink(sessionId: String, accept: Bool)

    public var json: String {
        let object: [String: Any]
        switch self {
        case .refresh: object = ["type": "refresh"]
        case .setActive(let active): object = ["type": "setActive", "active": active]
        case .probe(let id, let host, let port):
            object = ["type": "probe", "id": id, "host": host, "port": port as Any? ?? NSNull()]
        case .send(let id, let fingerprint, let items, let pin):
            object = [
                "type": "send", "id": id, "fingerprint": fingerprint, "items": items.map(\.json),
                "pin": pin as Any? ?? NSNull(),
            ]
        case .cancelSend(let id): object = ["type": "cancelSend", "id": id]
        case .answer(let sessionId, let accept):
            object = ["type": "answer", "sessionId": sessionId, "accept": accept as Any? ?? NSNull()]
        case .cancelReceive(let sessionId): object = ["type": "cancelReceive", "sessionId": sessionId]
        case .setDestination(let url):
            object = ["type": "setDestination", "path": url.path(percentEncoded: false)]
        case .answerLink(let sessionId, let accept):
            object = ["type": "answerLink", "sessionId": sessionId, "accept": accept]
        }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}

public nonisolated struct EngineConfig: Codable, Equatable, Sendable {
    public struct KnownHost: Codable, Equatable, Sendable {
        public var host: String
        public var port: Int
        public var https: Bool
    }

    public var alias: String
    public var deviceModel: String?
    public var deviceType: String?
    public var identity: StoredIdentity
    public var destination: String
    public var port: Int
    public var discoveryPort: Int
    public var pin: String?
    public var knownHosts: [KnownHost]
    public var scan: Bool
    public var multicastGroup: String?
    public var networkWhitelist: [String]?
    public var networkBlacklist: [String]?
    public var link: Link?

    public struct Link: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, Sendable { case share, receive }

        public var mode: Mode
        public var paths: [String]
    }
}
