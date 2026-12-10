import AppKit
import LocalSendCore
import SwiftUI

/// The panel in the corner of the screen that asks about incoming transfers
/// and shows how they go, unless the user is in the main window.
final class ReceptionPanel: NSPanel {
    private static let width: CGFloat = 348
    private let hosting: ClickThroughView<ReceptionContainer>

    init(model: AppModel, state: WindowState) {
        hosting = ClickThroughView(rootView: ReceptionContainer(model: model))
        hosting.sizingOptions = [.intrinsicContentSize]
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        title = "Incoming Transfer"

        let glass = NSGlassEffectView()
        glass.cornerRadius = Glass.cornerRadius
        glass.contentView = hosting
        contentView = glass

        onChanges { [weak self] in
            // Read at once, so that all of them are observed.
            let (isNews, isFront, hasCard) = (model.isReceptionNews, state.isFront, state.hasCard(model))
            _ = model.reception
            // The main window shows it instead, when nothing covers that.
            let isShown = isNews && (!isFront || hasCard)
            // The views have to update before their size is known.
            DispatchQueue.main.async { self?.update(isShown: isShown) }
        }
    }

    override var canBecomeKey: Bool { true }

    private func update(isShown: Bool) {
        guard isShown else { return orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: hosting.fittingSize.height)
        guard let screen = isVisible ? screen : NSScreen.main else { return }
        var top = NSPoint(x: frame.minX, y: frame.maxY)
        if !isVisible {
            let area = screen.visibleFrame
            top = NSPoint(x: area.maxX - size.width - 14, y: area.maxY - 14)
        }
        setFrame(NSRect(x: top.x, y: top.y - size.height, width: size.width, height: size.height), display: true)
        orderFrontRegardless()
        invalidateShadow()
    }
}

/// A button that does not look disabled in a window that is not active.
private struct ReceptionButtonStyle: ButtonStyle {
    var isProminent = false
    var isWide = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .frame(maxWidth: isWide ? .infinity : nil)
            .padding(.vertical, 6)
            .padding(.horizontal, isWide ? 0 : 14)
            .contentShape(.capsule)
            .background(isProminent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.1)), in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct ReceptionContainer: View {
    let model: AppModel

    var body: some View {
        if let reception = model.reception {
            ReceptionView(model: model, reception: reception)
                .onHover { model.holdReception($0) }
        }
    }
}

struct ReceptionView: View {
    let model: AppModel
    let reception: Reception

    private var request: IncomingRequest { reception.request }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            AvatarView(symbol: request.symbol, seed: request.fingerprint ?? request.alias, size: 48)
                .overlay {
                    if case .receiving(let fraction) = reception.state {
                        TransferRing(state: .sending(fraction: fraction), isSelected: false)
                    }
                }
                .overlay(alignment: .bottomTrailing) { badge }
                .padding(4)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.alias).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(text)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(isMessage ? 8 : 3)
                        .truncationMode(isMessage ? .tail : .middle)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.numericText())
                }
                HStack(spacing: 8) { ReceptionButtons(model: model, reception: reception, place: .panel) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(width: 348)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var isMessage: Bool { if case .message = reception.state { true } else { false } }

    private var text: String {
        switch reception.state {
        case .asking: "would like to send you \(request.what) (\(request.totalBytes.formatted(.byteCount(style: .file))))."
        case .receiving(let fraction): "Receiving \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .received(let urls): urls.count == 1 ? "Received “\(urls[0].lastPathComponent)”." : "Received \(urls.count) items."
        case .message(let message): message
        case .failed(let message): message
        }
    }

    @ViewBuilder private var badge: some View {
        switch reception.state {
        case .received: Badge(symbol: "checkmark", color: .green).scaleEffect(0.8).offset(x: 4, y: 4)
        case .failed: Badge(symbol: "exclamationmark", color: .red).scaleEffect(0.8).offset(x: 4, y: 4)
        default: EmptyView()
        }
    }
}

/// What the user can do with a reception.
struct ReceptionButtons: View {
    enum Place { case panel, window }

    let model: AppModel
    let reception: Reception
    let place: Place

    var body: some View {
        switch reception.state {
        case .asking:
            button("Decline") { model.dismissReception() }
            button("Accept", isProminent: true) { withAnimation { model.accept() } }
        case .receiving:
            button("Cancel") { model.dismissReception() }
        case .received(let urls):
            button("Show in Finder", isProminent: place == .window && urls.count > 1) {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
                closePanel()
            }
            if urls.count == 1 {
                button("Open", isProminent: true) {
                    NSWorkspace.shared.open(urls[0])
                    closePanel()
                }
            } else if place == .panel {
                button("Done", isProminent: true) { model.dismissReception() }
            }
            if place == .window { closeButton }
        case .message(let message):
            if place == .panel { button("Close") { model.dismissReception() } }
            if let link = ShelfItem.link(in: message) {
                button("Open Link", isProminent: true) {
                    NSWorkspace.shared.open(link)
                    model.dismissReception()
                }
            } else {
                button("Copy", isProminent: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                    model.dismissReception()
                }
            }
            if place == .window { closeButton }
        case .failed:
            if place == .panel { button("Close") { model.dismissReception() } } else { closeButton }
        }
    }

    /// In the window, the items stay for more.
    private func closePanel() {
        if place == .panel { model.dismissReception() }
    }

    private func button(
        _ title: String, isProminent: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(title, action: action)
            .buttonStyle(ReceptionButtonStyle(isProminent: isProminent, isWide: place == .panel))
    }

    private var closeButton: some View {
        Button("Close", systemImage: "xmark.circle.fill") { model.dismissReception() }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close")
    }
}
