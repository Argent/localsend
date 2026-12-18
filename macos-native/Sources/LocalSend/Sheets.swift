import CoreImage.CIFilterBuiltins
import LocalSendCore
import SwiftUI

extension View {
    /// Shows a card of glass above this view, which a system sheet is not.
    func glassCard(isPresented: Bool, @ViewBuilder card: () -> some View) -> some View {
        let content = card()
        return disabled(isPresented)
            .accessibilityHidden(isPresented)
            .overlay {
                if isPresented {
                    ZStack {
                        Rectangle()
                            .fill(.black.opacity(0.22))
                            .ignoresSafeArea()
                            .contentShape(.rect)
                            .onTapGesture {}
                            .transition(.opacity)
                        content
                            .glassEffect(.regular, in: .rect(cornerRadius: 24))
                            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
                            .padding(20)
                            .transition(.scale(scale: 0.92).combined(with: .opacity))
                    }
                }
            }
            .animation(.snappy(duration: 0.25), value: isPresented)
    }

    /// The background of a field on a card.
    fileprivate func field() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.primary.opacity(0.08), in: .rect(cornerRadius: 10))
    }
}

struct TextSheet: View {
    let model: AppModel
    let close: () -> Void
    @FocusState private var isFocused: Bool
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Text").font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.primary.opacity(0.08), in: .rect(cornerRadius: 12))
                .frame(height: 150)
                .focused($isFocused)
                .accessibilityIdentifier("text")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    close()
                    model.add([ShelfItem(.text(text))])
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { isFocused = true }
    }
}

struct AddressSheet: View {
    let model: AppModel
    let close: () -> Void
    @FocusState private var isFocused: Bool
    @State private var address = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to Address").font(.headline)
            Text("For a device that is not found automatically. LocalSend shows the address of a device in its settings.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("192.168.1.20", text: $address)
                .field()
                .focused($isFocused)
                .onSubmit(connect)
                .accessibilityIdentifier("address")
            if case .failed(let message) = model.probe {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            HStack {
                if isSearching { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Connect", action: connect)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.isEmpty || isSearching)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { isFocused = true }
        .onChange(of: model.probe) { old, new in
            if case .searching = old, new == nil { close() }
        }
        .onDisappear { model.clearProbe() }
    }

    private var isSearching: Bool { if case .searching = model.probe { true } else { false } }
    private func connect() { model.connect(to: address) }
}

struct NameSheet: View {
    let model: AppModel
    let close: () -> Void
    @State private var name = ""
    @State private var selection: TextSelection?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Device Name").font(.headline)
            Text("Other devices see this Mac with this name.")
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("Device name", text: $name, selection: $selection)
                    .field()
                    .focused($isFocused)
                    .onSubmit(save)
                    .accessibilityIdentifier("name")
                Button("Random Name", systemImage: "dice") {
                    name = RandomName.make()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .help("Choose a random name")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            name = model.preferences.deviceName
            selection = TextSelection(range: name.startIndex..<name.endIndex)
            isFocused = true
        }
    }

    private var isEmpty: Bool { name.allSatisfy(\.isWhitespace) }

    private func save() {
        guard !isEmpty else { return }
        model.rename(to: name)
        close()
    }
}

struct PINSheet: View {
    let model: AppModel
    let transfer: Transfer
    @State private var pin = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("“\(transfer.deviceName)” asks for a PIN").font(.headline)
            SecureField("PIN", text: $pin)
                .field()
                .focused($isFocused)
                .onSubmit(submit)
                .accessibilityIdentifier("pin")
            if transfer.state == .needsPIN(wrong: true) {
                Label("That PIN is wrong.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancel(transfer) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Send", action: submit)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(pin.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear { isFocused = true }
    }

    private func submit() {
        guard !pin.isEmpty else { return }
        model.enter(pin: pin, for: transfer)
    }
}

struct HistoryView: View {
    let model: AppModel
    let close: () -> Void

    static func size(entries: Int) -> NSSize {
        NSSize(width: 300, height: entries == 0 ? 230 : min(380, 56 + CGFloat(entries) * 48))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Recently Received").font(.headline)
                Spacer()
                if !model.history.isEmpty {
                    Button("Clear") { model.clearHistory() }.buttonStyle(.glass).controlSize(.small)
                }
            }
            .padding(14)
            if model.history.isEmpty {
                ContentUnavailableView("Nothing Yet", systemImage: "tray", description: Text("What you receive shows up here."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.history) { entry in
                            Button { open(entry) } label: { row(entry) }
                                .buttonStyle(.plain)
                                .help(entry.isMessage ? "Copy" : "Show in Finder")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func row(_ entry: HistoryEntry) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: icon(entry)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title).lineLimit(1).truncationMode(.middle)
                Text("\(entry.sender), \(entry.date.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(6)
        .contentShape(.rect)
    }

    private func icon(_ entry: HistoryEntry) -> NSImage {
        if let path = entry.path { return NSWorkspace.shared.icon(forFile: path) }
        return NSWorkspace.shared.icon(for: entry.isMessage ? .plainText : .data)
    }

    private func open(_ entry: HistoryEntry) {
        if entry.isMessage {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.name, forType: .string)
        } else if let url = entry.url, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(model.preferences.destination)
        }
        close()
    }
}

/// Shows the link that browsers open.
struct LinkSheet: View {
    let model: AppModel
    let link: LinkSharing

    var body: some View {
        VStack(spacing: 14) {
            Text(link.mode == .receive ? "Receive via Link" : "Share via Link").font(.headline)
            if let url = link.urls.first {
                QRCode(text: url.absoluteString)
                    .frame(width: 150, height: 150)
                    .padding(10)
                    .background(.white, in: .rect(cornerRadius: 16))
                HStack(spacing: 8) {
                    Text(url.absoluteString)
                        .font(.system(size: 15, weight: .medium).monospacedDigit())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("link")
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                }
            } else if model.status == .running {
                Text("This Mac is not connected to a network.").foregroundStyle(.secondary)
            } else {
                ProgressView().frame(height: 170)
            }
            Text(
                link.mode == .receive
                    ? "Open the link in a browser to send files to this Mac. The connection is not encrypted."
                    : "Open the link in a browser to download the items. The connection is not encrypted."
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            ForEach(link.requests) { request in
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(request.browser) wants to download")
                        Text(request.ip).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Decline") { model.answer(request, accept: false) }.buttonStyle(.glass)
                    Button("Allow") { model.answer(request, accept: true) }.buttonStyle(.glassProminent)
                }
            }
            Button(link.mode == .receive ? "Stop Receiving" : "Stop Sharing") { model.endLink() }
                .buttonStyle(.glass)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(width: 360)
    }
}

private struct QRCode: View {
    let text: String

    var body: some View {
        if let image {
            Image(nsImage: image).resizable().interpolation(.none).accessibilityLabel("QR code of the link")
        }
    }

    private var image: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage else { return nil }
        let image = NSImage(size: output.extent.size)
        image.addRepresentation(NSCIImageRep(ciImage: output))
        return image
    }
}
