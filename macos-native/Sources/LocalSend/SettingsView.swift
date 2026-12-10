import LocalSendCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @State private var name = ""
    @State private var pin = ""
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            Section {
                LabeledContent("Device name") {
                    HStack(spacing: 8) {
                        TextField("Device name", text: $name)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .onSubmit(apply)
                            .accessibilityIdentifier("deviceName")
                        Button("Random Name", systemImage: "dice") {
                            name = RandomName.make()
                            apply()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Choose a random name")
                    }
                }
                LabeledContent("Save to") {
                    Button(preferences.destination.lastPathComponent, systemImage: "folder", action: chooseFolder)
                        .contextMenu { Button("Use Downloads") { model.setDestination(nil) } }
                }
            }
            Section("Receiving") {
                Picker("Receive from", selection: $preferences.receivePolicy) {
                    ForEach(ReceivePolicy.allCases, id: \.self) { Text($0.title) }
                }
                Picker("Accept without asking", selection: $preferences.quickSave) {
                    ForEach(QuickSave.allCases, id: \.self) { Text($0.title) }
                }
                TextField("PIN", text: $pin, prompt: Text("None"))
                    .onSubmit(apply)
                    .help("Senders have to enter this PIN")
                Toggle("Keep a history", isOn: $preferences.savesHistory)
            }
            Section("Sending") {
                Picker("Mode", selection: $preferences.mode) {
                    Text("Collect, then send").tag(SendMode.collect)
                    Text("Send instantly").tag(SendMode.instant)
                }
            }
            Section {
                Picker("Appearance", selection: $preferences.theme) {
                    ForEach(Theme.allCases, id: \.self) { Text($0.title) }
                }
                Toggle("Open at login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { _, isOn in setOpensAtLogin(isOn) }
                Toggle("Play sounds", isOn: $preferences.playSounds)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .onAppear {
            name = preferences.deviceName
            pin = preferences.pin
        }
        .onDisappear(perform: apply)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in apply() }
    }

    /// The name and the PIN only take effect when the engine restarts, so they
    /// are not applied with every key press.
    private func apply() {
        let preferences = model.preferences
        guard !name.isEmpty, name != preferences.deviceName || pin != preferences.pin else { return }
        preferences.deviceName = name
        preferences.pin = pin
        model.restart()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.preferences.destination
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { model.setDestination(url) }
    }

    private func setOpensAtLogin(_ isOn: Bool) {
        let isEnabled = SMAppService.mainApp.status == .enabled
        guard isOn != isEnabled else { return }
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            opensAtLogin = isEnabled
            NSApp.presentError(error)
        }
    }
}
