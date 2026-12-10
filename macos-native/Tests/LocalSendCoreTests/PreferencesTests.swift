import Foundation
import Testing

@testable import LocalSendCore

/// The settings of the Flutter app, in exactly the format in which it stores them.
struct PreferencesTests {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!

    @Test func readsWhatTheFlutterAppStored() throws {
        defaults.set(4, forKey: "flutter.ls_version")
        defaults.set("Clever Mango", forKey: "flutter.ls_alias")
        defaults.set("1234", forKey: "flutter.ls_receive_pin")
        defaults.set("off", forKey: "flutter.ls_quick_save")
        defaults.set("dark", forKey: "flutter.ls_theme")
        defaults.set(false, forKey: "flutter.ls_save_to_history")
        defaults.set(50000, forKey: "flutter.ls_port")
        defaults.set("224.0.0.168", forKey: "flutter.ls_multicast_group")
        defaults.set(["192.168.1.*"], forKey: "flutter.ls_network_whitelist")
        defaults.set(
            [#"{"id":"8c0","fingerprint":"AB12","ip":"192.168.1.7","port":53317,"alias":"Phone","customAlias":true}"#],
            forKey: "flutter.ls_favorites")
        defaults.set(
            [
                #"{"id":"1","fileName":"a.png","fileType":"image","path":"/x/a.png","savedToGallery":false,"isMessage":false,"fileSize":42,"senderAlias":"Phone","timestamp":"2026-12-08T10:11:12.345678Z"}"#,
                #"{"id":"2","fileName":"hi","fileType":"text","path":null,"savedToGallery":false,"isMessage":true,"fileSize":2,"senderAlias":"Phone","timestamp":"2026-12-08T10:11:12.000Z"}"#,
            ], forKey: "flutter.ls_receive_history")
        defaults.set(
            #"{"privateKey":"K","publicKey":"P","certificate":"C","certificateHash":"H"}"#,
            forKey: "flutter.ls_security_context")

        let preferences = Preferences(defaults: defaults)
        #expect(preferences.deviceName == "Clever Mango")
        #expect(preferences.pin == "1234")
        #expect(preferences.quickSave == .off)
        #expect(preferences.theme == .dark)
        #expect(!preferences.savesHistory)
        #expect(preferences.network.port == 50000)
        #expect(preferences.network.discoveryPort == 50000)
        #expect(preferences.network.multicastGroup == "224.0.0.168")
        #expect(preferences.network.whitelist == ["192.168.1.*"])
        #expect(
            preferences.favorites == [
                Favorite(
                    id: "8c0", fingerprint: "AB12", ip: "192.168.1.7", port: 53317, alias: "Phone",
                    hasCustomAlias: true)
            ])
        #expect(preferences.history.map(\.title) == ["a.png", "hi"])
        #expect(preferences.history.map(\.isMessage) == [false, true])
        #expect(abs(preferences.history[0].date.timeIntervalSince1970 - 1_796_724_672.345678) < 0.01)
        #expect(preferences.history[1].path == nil)
        let identity = preferences.identity { Issue.record("must keep the identity"); return nil }
        #expect(identity == StoredIdentity(certificate: "C", privateKey: "K"))
    }

    @Test func keepsTheRandomName() throws {
        let name = Preferences(defaults: defaults).deviceName
        let words = name.split(separator: " ").map(String.init)
        try #require(words.count == 2)
        #expect(RandomName.adjectives.contains(words[0]))
        #expect(RandomName.fruits.contains(words[1]))
        #expect(defaults.string(forKey: "flutter.ls_alias") == name)
        #expect(Preferences(defaults: defaults).deviceName == name)
        #expect(defaults.integer(forKey: "flutter.ls_version") == 4)
    }

    @Test func writesWhatTheFlutterAppReads() throws {
        let preferences = Preferences(defaults: defaults)
        #expect(defaults.integer(forKey: "flutter.ls_version") == 4)
        preferences.favorites = [Favorite(id: "1", fingerprint: "AB", ip: "10.0.0.1", port: 53317, alias: "Phone")]
        preferences.history = [HistoryEntry(message: "hi", sender: "Phone", date: Date(timeIntervalSince1970: 0.5))]
        preferences.quickSave = .on
        preferences.pin = "1"
        preferences.pin = ""

        func object(_ key: String) throws -> [String: Any] {
            let json = try #require(defaults.stringArray(forKey: key)?.first)
            return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
        let favorite = try object("flutter.ls_favorites")
        #expect(Set(favorite.keys) == ["id", "fingerprint", "ip", "port", "alias", "customAlias"])
        #expect(favorite["port"] as? Int == 53317)
        let entry = try object("flutter.ls_receive_history")
        #expect(
            Set(entry.keys) == [
                "id", "fileName", "fileType", "path", "savedToGallery", "isMessage", "fileSize", "senderAlias",
                "timestamp",
            ])
        #expect(entry["timestamp"] as? String == "1970-01-01T00:00:00.500Z")
        #expect(entry["fileType"] as? String == "text")
        #expect(entry["path"] is NSNull)
        #expect(defaults.string(forKey: "flutter.ls_quick_save") == "on")
        #expect(defaults.object(forKey: "flutter.ls_receive_pin") == nil)

        let again = Preferences(defaults: defaults)
        #expect(again.favorites == preferences.favorites)
        #expect(again.history == preferences.history)
    }

    @Test func doesNotTouchTheVersionOfExistingSettings() {
        defaults.set("Clever Mango", forKey: "flutter.ls_alias")
        _ = Preferences(defaults: defaults)
        #expect(defaults.object(forKey: "flutter.ls_version") == nil)
    }

    @Test func storesANewIdentityForBothApps() throws {
        let preferences = Preferences(defaults: defaults)
        let generated = try #require(Engine().generateIdentity())
        let identity = try #require(preferences.identity { generated })
        #expect(identity.privateKey.contains("PRIVATE KEY"))
        #expect(defaults.string(forKey: "flutter.ls_security_context") == generated)
        #expect(preferences.identity { nil } == identity)
    }

    @Test func keepsOnly30Entries() {
        let preferences = Preferences(defaults: defaults)
        preferences.history = (0..<40).map { HistoryEntry(message: "\($0)", sender: "x") }
        #expect(preferences.history.count == 30)
        #expect(defaults.stringArray(forKey: "flutter.ls_receive_history")?.count == 30)
    }

    @Test func fallsBackToDownloads() throws {
        defaults.set("/does/not/exist", forKey: "flutter.ls_destination")
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.destination == Preferences.downloads)
        #expect(defaults.string(forKey: "flutter.ls_destination") == "/does/not/exist", "it can come back")
        preferences.setDestination(URL.temporaryDirectory)
        #expect(defaults.string(forKey: "flutter.ls_destination") != nil)
        preferences.setDestination(nil)
        #expect(defaults.string(forKey: "flutter.ls_destination") == nil)
    }
}
