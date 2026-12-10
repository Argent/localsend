import AppKit
import LocalSendCore
import SwiftUI

/// Asks for the device when something is sent from Finder or another app.
final class PickerWindow: GlassWindow, NSWindowDelegate {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        super.init(size: NSSize(width: 520, height: 350), styleMask: [.closable], content: PickerView(model: model))
        title = "Send"
        titleVisibility = .hidden
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        delegate = self
        onChanges { [weak self] in
            let isOpen = model.picker != nil
            DispatchQueue.main.async { self?.setOpen(isOpen) }
        }
    }

    private func setOpen(_ isOpen: Bool) {
        guard isOpen != isVisible else { return }
        guard isOpen else { return orderOut(nil) }
        center()
        #if HARNESS
            orderFrontRegardless()
        #else
            makeKeyAndOrderFront(nil)
            NSApp.activate()
        #endif
    }

    func windowWillClose(_ notification: Notification) { model.closePicker() }

    /// Escape closes it, like the sheet of AirDrop.
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

struct PickerView: View {
    let model: AppModel

    var body: some View {
        let items = model.picker?.items ?? []
        VStack(spacing: 0) {
            header(items)
            Divider().padding(.horizontal, 20)
            Group {
                if model.devices.isEmpty {
                    SearchingView(model: model)
                } else {
                    devices
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .glassCard(isPresented: pinTransfer != nil) {
            if let pinTransfer { PINSheet(model: model, transfer: pinTransfer).id(pinTransfer.id) }
        }
    }

    private func header(_ items: [ShelfItem]) -> some View {
        HStack(spacing: 14) {
            ZStack {
                // The first item lies on top.
                ForEach(Array(items.prefix(3).enumerated().reversed()), id: \.element.id) { index, item in
                    ItemThumbnail(item: item)
                        .frame(width: 46, height: 46)
                        .rotationEffect(.degrees([0, 7, -7][index]))
                        .offset(x: [0, 5, -5][index])
                }
            }
            .frame(width: 60, height: 54)
            VStack(alignment: .leading, spacing: 2) {
                Text("Send \(items.summary)")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Choose a device").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(hasStarted ? "Done" : "Cancel") { model.closePicker() }
                .buttonStyle(.glass)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private var hasStarted: Bool { model.picker?.transfers.isEmpty == false }

    @ViewBuilder private var devices: some View {
        let cells = ForEach(model.devices) { device in
            DeviceView(model: model, device: device) { model.sendPicked(to: device) }
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
        Group {
            if model.devices.count <= 4 {
                HStack(alignment: .top, spacing: 8) { cells }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 12) { cells }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
        }
        .animation(.spring(duration: 0.45, bounce: 0.25), value: model.devices.map(\.id))
    }

    private var pinTransfer: Transfer? {
        guard let transfer = model.transferNeedingPIN, model.picker?.transfers.contains(transfer.id) == true
        else { return nil }
        return transfer
    }
}
