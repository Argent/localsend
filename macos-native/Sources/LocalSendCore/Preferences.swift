import Foundation
import IOKit
import Observation

public nonisolated enum SendMode: String, Codable, CaseIterable, Sendable {
    /// Items gather on the shelf until the user presses Send.
    case collect
    /// Items are sent as soon as there is also a device to send them to.
    case instant
}

public nonisolated enum ReceivePolicy: String, Codable, CaseIterable, Sendable {
    case everyone, favorites, nobody

    public var title: String {
        switch self {
        case .everyone: "Everyone"
        case .favorites: "Favorites Only"
        case .nobody: "No One"
        }
    }
}

/// Whose files are accepted without asking.
public nonisolated enum QuickSave: String, CaseIterable, Sendable {
    case off, paired, on

    public var title: String {
        switch self {
        case .off: "Never"
        case .paired: "From Favorites"
        case .on: "Always"
        }
    }
}

public nonisolated enum Theme: String, CaseIterable, Sendable {
    case system, light, dark

    public var title: String {
        switch self {
        case .system: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// The settings. The Flutter app stores its settings in the same place, so
/// both apps share them: keys that start with `flutter.` have the format of
/// `app/lib/provider/persistence_provider.dart` and must keep it.
@Observable
public final class Preferences {
    @ObservationIgnored private let defaults: UserDefaults

    /// Upstream format, see `_latestVersion` in `persistence_provider_migrations.dart`.
    private static let version = 4
    private static let maxHistory = 30

    // MARK: Shared with the Flutter app

    public var deviceName: String { didSet { set(deviceName, "alias") } }
    public var pin: String { didSet { set(pin.isEmpty ? nil : pin, "receive_pin") } }
    public var quickSave: QuickSave { didSet { set(quickSave.rawValue, "quick_save") } }
    public var theme: Theme { didSet { set(theme.rawValue, "theme") } }
    public var savesHistory: Bool { didSet { set(savesHistory, "save_to_history") } }
    public var favorites: [Favorite] { didSet { set(favorites.map(\.json), "favorites") } }
    /// The newest comes first.
    public var history: [HistoryEntry] {
        didSet {
            if history.count > Self.maxHistory {
                history = Array(history.prefix(Self.maxHistory))
            } else {
                set(history.map(\.json), "receive_history")
            }
        }
    }
    public private(set) var destination: URL

    // MARK: Only for this app

    public var mode: SendMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    public var receivePolicy: ReceivePolicy {
        didSet { defaults.set(receivePolicy.rawValue, forKey: "receivePolicy") }
    }
    public var playSounds: Bool { didSet { defaults.set(playSounds, forKey: "playSounds") } }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func string(_ key: String) -> String? { defaults.string(forKey: "flutter.ls_" + key) }
        func strings(_ key: String) -> [String] { defaults.stringArray(forKey: "flutter.ls_" + key) ?? [] }
        func choice<T: RawRepresentable>(_ value: String?, _ fallback: T) -> T where T.RawValue == String {
            value.flatMap { T(rawValue: $0) } ?? fallback
        }
        let storedName = string("alias") ?? ""
        deviceName = storedName.isEmpty ? RandomName.make() : storedName
        pin = string("receive_pin") ?? ""
        theme = choice(string("theme"), .system)
        savesHistory = defaults.object(forKey: "flutter.ls_save_to_history") as? Bool ?? true
        favorites = strings("favorites").compactMap(Favorite.init(json:))
        history = strings("receive_history").compactMap(HistoryEntry.init(json:))
        // It was a Bool until version 3.
        if let isOn = defaults.object(forKey: "flutter.ls_quick_save") as? NSNumber {
            quickSave = isOn.boolValue ? .on : .paired
        } else {
            quickSave = choice(string("quick_save"), .paired)
        }
        destination = Self.storedDestination(in: defaults) ?? Self.downloads

        mode = choice(defaults.string(forKey: "mode"), .collect)
        receivePolicy = choice(defaults.string(forKey: "receivePolicy"), .everyone)
        playSounds = defaults.object(forKey: "playSounds") as? Bool ?? true

        // Otherwise the Flutter app takes these settings for ones it has to migrate.
        if !defaults.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix("flutter.ls_") }) {
            set(Self.version, "version")
        }
        // Other devices have to see the same name each time.
        if storedName.isEmpty { set(deviceName, "alias") }
    }

    private func set(_ value: Any?, _ key: String) { defaults.set(value, forKey: "flutter.ls_" + key) }

    public func favorite(_ fingerprint: String?) -> Favorite? {
        favorites.first { $0.fingerprint == fingerprint }
    }

    public func isFavorite(_ fingerprint: String?) -> Bool { favorite(fingerprint) != nil }

    /// Whether browsers may download shared files without asking.
    var acceptsBrowsers: Bool { defaults.bool(forKey: "flutter.ls_share_via_link_auto_accept") }

    /// Settings that only the Flutter app can change.
    var network: NetworkOptions {
        func strings(_ key: String) -> [String]? { defaults.stringArray(forKey: "flutter.ls_" + key) }
        let port = defaults.object(forKey: "flutter.ls_port") as? Int ?? 53317
        return NetworkOptions(
            port: port, discoveryPort: port, multicastGroup: defaults.string(forKey: "flutter.ls_multicast_group"),
            whitelist: strings("network_whitelist"), blacklist: strings("network_blacklist"))
    }
    var deviceType: String? { defaults.string(forKey: "flutter.ls_device_type") }
    var deviceModel: String { defaults.string(forKey: "flutter.ls_device_model") ?? Mac.name }

    // MARK: Identity

    /// The certificate and the key by which other devices recognize this one.
    func identity(generate: () -> String?) -> StoredIdentity? {
        if let json = defaults.string(forKey: "flutter.ls_security_context"), let identity = StoredIdentity(json: json) {
            return identity
        }
        guard let json = generate(), let identity = StoredIdentity(json: json) else { return nil }
        set(json, "security_context")
        return identity
    }

    // MARK: Destination

    /// The actual folder: in a sandbox, the standard one is a link to it.
    public nonisolated static let downloads = URL.downloadsDirectory.resolvingSymlinksInPath()
    private nonisolated static let bookmarkKey = "destinationFolderBookmark"

    /// Saves received files in `url`, or in Downloads.
    public func setDestination(_ url: URL?) {
        let url = url?.resolvingSymlinksInPath()
        let isDefault = url == nil || url?.path == Self.downloads.path
        destination = url ?? Self.downloads
        set(isDefault ? nil : destination.path(percentEncoded: false), "destination")
        // Without it, the sandbox allows access only until the app quits.
        let bookmark = isDefault ? nil : try? destination.bookmarkData(options: .withSecurityScope)
        defaults.set(bookmark, forKey: Self.bookmarkKey)
    }

    private static func storedDestination(in defaults: UserDefaults) -> URL? {
        guard let path = defaults.string(forKey: "flutter.ls_destination") else { return nil }
        if let bookmark = defaults.data(forKey: bookmarkKey) {
            var isStale = false
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                bookmarkDataIsStale: &isStale)
            _ = url?.startAccessingSecurityScopedResource()
        }
        // The folder can be gone, or the bookmark can belong to another copy of the app.
        guard FileManager.default.isWritableFile(atPath: path) else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}

/// How this device is reached. `nil` stands for the default.
public nonisolated struct NetworkOptions: Equatable, Sendable {
    public var port: Int
    public var discoveryPort: Int
    public var scan = true
    public var multicastGroup: String?
    /// Only network interfaces with one of these addresses are used.
    public var whitelist: [String]?
    public var blacklist: [String]?

    public init(
        port: Int, discoveryPort: Int, scan: Bool = true, multicastGroup: String? = nil, whitelist: [String]? = nil,
        blacklist: [String]? = nil
    ) {
        self.port = port
        self.discoveryPort = discoveryPort
        self.scan = scan
        self.multicastGroup = multicastGroup
        self.whitelist = whitelist
        self.blacklist = blacklist
    }
}

public nonisolated enum Mac {
    /// The kind of Mac, like "MacBook Pro".
    public static let name: String = {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        defer { if entry != 0 { IOObjectRelease(entry) } }
        guard entry != 0,
            let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, nil, 0)?
                .takeRetainedValue() as? Data
        else { return "Mac" }
        let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return name.components(separatedBy: " (").first.flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
    }()
}
