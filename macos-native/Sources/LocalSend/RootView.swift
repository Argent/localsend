import LocalSendCore
import SwiftUI

struct RootView: View {
    let model: AppModel
    let state: WindowState

    var body: some View {
        VStack(spacing: 0) {
            StageView(model: model, state: state)
            if let reception = model.reception {
                IncomingView(model: model, reception: reception)
                    .id(reception.id)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            ShelfView(model: model, state: state)
                .padding(.horizontal, 18)
                .padding(.bottom, 18)
        }
        .animation(.spring(duration: 0.4, bounce: 0.2), value: model.reception?.id)
        .overlay {
            if state.drag != nil {
                RoundedRectangle(cornerRadius: Glass.windowCornerRadius - 3, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 3)
                    .padding(3)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .glassCard(isPresented: state.hasCard(model)) {
            // One at a time.
            if let link = model.link {
                LinkSheet(model: model, link: link)
            } else if let sheet = state.sheet {
                switch sheet {
                case .text: TextSheet(model: model) { state.sheet = nil }
                case .address: AddressSheet(model: model) { state.sheet = nil }
                case .name: NameSheet(model: model) { state.sheet = nil }
                }
            } else if let pinTransfer = model.pinTransfer {
                PINSheet(model: model, transfer: pinTransfer).id(pinTransfer.id)
            }
        }
    }
}

/// Rings that spread from this Mac.
struct RadarView: View {
    /// Whether the rings move.
    let isActive: Bool
    let isDragging: Bool
    /// Where the rings start, in global coordinates. Without it, they start below the bottom edge.
    var origin: CGPoint?
    @State private var frame = CGRect.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let spacing: CGFloat = 92

    var body: some View {
        let isPaused = !isActive || reduceMotion
        TimelineView(.animation(minimumInterval: 1 / 40, paused: isPaused)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let phase = isPaused ? 0 : (time / 3.2).truncatingRemainder(dividingBy: 1)
            Canvas { context, size in
                let center =
                    origin.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
                    ?? CGPoint(x: size.width / 2, y: size.height + 30)
                let reach = hypot(max(center.x, size.width - center.x), center.y)
                var radius = spacing * (0.6 + phase)
                while radius < reach + spacing {
                    let circle = Path(
                        ellipseIn: CGRect(
                            x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                    let fade = max(0, 1 - radius / reach) * min(1, radius / spacing)
                    let color: Color = isDragging ? .accentColor : .primary
                    context.stroke(
                        circle, with: .color(color.opacity((isDragging ? 0.55 : 0.2) * fade)), lineWidth: 1.5)
                    radius += spacing
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// This Mac, where the rings start: its name, and who can send to it.
struct ThisMacView: View {
    let model: AppModel
    let state: WindowState
    /// Receives the center of the avatar, in global coordinates.
    let onMove: (CGPoint) -> Void

    var body: some View {
        @Bindable var preferences = model.preferences
        VStack(spacing: 4) {
            AvatarView(symbol: preferences.symbol, seed: model.fingerprint ?? preferences.deviceName, size: 40)
                .onGeometryChange(for: CGPoint.self) { proxy in
                    let frame = proxy.frame(in: .global)
                    return CGPoint(x: frame.midX, y: frame.midY)
                } action: { onMove($0) }
            Text(preferences.deviceName)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 7, height: 7)
                if case .running = model.status {
                    Text("Receives from")
                    Picker("Receives from", selection: $preferences.receivePolicy) {
                        ForEach(ReceivePolicy.allCases, id: \.self) { Text($0.title) }
                    }
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("receivePolicy")
                } else {
                    Text(text).lineLimit(1)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .contextMenu {
            Button("Change Device Name…") { state.sheet = .name }
            Button("Settings…") { NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil) }
        }
        .help("This Mac. Other devices see it with this name.")
    }

    private var text: String {
        switch model.status {
        case .starting: "Starting…"
        case .failed(let error): error
        case .running:
            switch model.preferences.receivePolicy {
            case .everyone: "Receives from everyone"
            case .favorites: "Receives from favorites only"
            case .nobody: "Receives from no one"
            }
        }
    }

    private var color: Color {
        switch model.status {
        case .starting: .orange
        case .failed: .red
        case .running: model.preferences.receivePolicy == .nobody ? .secondary : .green
        }
    }
}
