import Foundation
import UniformTypeIdentifiers

// What the Flutter app stores as JSON. The names of the keys must stay as they are.

private nonisolated func object(_ json: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
}

private nonisolated func string(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
}

/// See `packages/localsend_isolates/lib/model/stored_security_context.dart`.
public nonisolated struct StoredIdentity: Codable, Equatable, Sendable {
    public var certificate: String
    public var privateKey: String

    public init(certificate: String, privateKey: String) {
        self.certificate = certificate
        self.privateKey = privateKey
    }

    init?(json: String) {
        guard let object = object(json), let certificate = object["certificate"] as? String,
            let privateKey = object["privateKey"] as? String
        else { return nil }
        self.init(certificate: certificate, privateKey: privateKey)
    }
}

/// See `app/lib/model/persistence/favorite_device.dart`.
public nonisolated struct Favorite: Equatable, Identifiable, Sendable {
    public var id: String
    public var fingerprint: String
    public var ip: String
    public var port: Int
    public var alias: String
    /// Whether the user chose the alias, so that it does not follow the device.
    public var hasCustomAlias: Bool

    public init(
        id: String = UUID().uuidString.lowercased(), fingerprint: String, ip: String, port: Int, alias: String,
        hasCustomAlias: Bool = false
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.ip = ip
        self.port = port
        self.alias = alias
        self.hasCustomAlias = hasCustomAlias
    }

    init?(json: String) {
        guard let object = object(json), let fingerprint = object["fingerprint"] as? String,
            let alias = object["alias"] as? String
        else { return nil }
        self.init(
            id: object["id"] as? String ?? UUID().uuidString.lowercased(), fingerprint: fingerprint,
            ip: object["ip"] as? String ?? "", port: object["port"] as? Int ?? 53317, alias: alias,
            hasCustomAlias: object["customAlias"] as? Bool ?? false)
    }

    var json: String {
        string([
            "id": id, "fingerprint": fingerprint, "ip": ip, "port": port, "alias": alias,
            "customAlias": hasCustomAlias,
        ])
    }
}

/// Something that was received earlier. See
/// `app/lib/model/persistence/receive_history_entry.dart`.
public nonisolated struct HistoryEntry: Equatable, Identifiable, Sendable {
    public var id: String
    /// The name of the file, or the text of a message.
    public var name: String
    public var isMessage: Bool
    public var path: String?
    public var size: Int64
    public var sender: String
    public var date: Date
    private var kind: String
    private var isSavedToGallery = false

    public init(file url: URL, sender: String, date: Date = .now) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        id = UUID().uuidString.lowercased()
        name = url.lastPathComponent
        isMessage = false
        path = url.path(percentEncoded: false)
        size = Int64(values?.fileSize ?? 0)
        self.sender = sender
        self.date = date
        kind = Self.kind(of: values?.contentType ?? UTType(filenameExtension: url.pathExtension))
    }

    public init(message: String, sender: String, date: Date = .now) {
        id = UUID().uuidString.lowercased()
        name = message
        isMessage = true
        size = Int64(message.utf8.count)
        self.sender = sender
        self.date = date
        kind = "text"
    }

    public var url: URL? { path.map { URL(filePath: $0) } }
    public var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    init?(json: String) {
        guard let object = object(json), let name = object["fileName"] as? String,
            let date = (object["timestamp"] as? String).flatMap(Self.date(from:))
        else { return nil }
        id = object["id"] as? String ?? UUID().uuidString.lowercased()
        self.name = name
        isMessage = object["isMessage"] as? Bool ?? false
        path = object["path"] as? String
        size = object["fileSize"] as? Int64 ?? 0
        sender = object["senderAlias"] as? String ?? ""
        self.date = date
        kind = object["fileType"] as? String ?? "other"
        isSavedToGallery = object["savedToGallery"] as? Bool ?? false
    }

    var json: String {
        string([
            "id": id, "fileName": name, "fileType": kind, "path": path ?? NSNull(), "isMessage": isMessage,
            "savedToGallery": isSavedToGallery, "fileSize": size, "senderAlias": sender,
            "timestamp": date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)
                .timeZone(separator: .omitted)),
        ])
    }

    /// Reads what `DateTime.toIso8601String` of Dart writes, which has up to
    /// six digits after the decimal point.
    private static func date(from text: String) -> Date? {
        var text = text
        var fraction = 0.0
        if let range = text.range(of: #"\.\d+"#, options: .regularExpression) {
            fraction = Double("0" + text[range]) ?? 0
            text.removeSubrange(range)
        }
        if !text.hasSuffix("Z") { text += "Z" }
        return (try? Date(text, strategy: .iso8601))?.addingTimeInterval(fraction)
    }

    private static func kind(of type: UTType?) -> String {
        guard let type else { return "other" }
        if type.conforms(to: .image) { return "image" }
        if type.conforms(to: .movie) { return "video" }
        if type.conforms(to: .pdf) { return "pdf" }
        if type.conforms(to: .text) { return "text" }
        return type.preferredFilenameExtension == "apk" ? "apk" : "other"
    }
}
