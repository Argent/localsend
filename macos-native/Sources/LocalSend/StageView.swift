import LocalSendCore
import SwiftUI

/// The devices nearby.
struct StageView: View {
    let model: AppModel
    let state: WindowState

    /// More devices than this do not fit on an arc.
    private static let arcLimit = 5
    /// Where the rings start: the avatar of this Mac.
    @State private var origin: CGPoint?

    var body: some View {
        let devices = model.devices
        ZStack {
            RadarView(isActive: devices.isEmpty || state.drag != nil, isDragging: state.drag != nil, origin: origin)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                nearby(devices)
                ThisMacView(model: model, state: state) { origin = $0 }
                    .padding(.top, 6)
                    .padding(.bottom, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture { withAnimation(.snappy) { model.clearSelection() } }
        .animation(.spring(duration: 0.45, bounce: 0.25), value: devices.map(\.id))
    }

    @ViewBuilder private func nearby(_ devices: [Device]) -> some View {
        Group {
            if devices.isEmpty {
                SearchingView(model: model)
                    .transition(.opacity)
            } else if devices.count <= Self.arcLimit {
                ArcLayout {
                    cells(devices)
                }
                .padding(.horizontal, 20)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 12) {
                        cells(devices)
                    }
                    .padding(20)
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func cells(_ devices: [Device]) -> some View {
        ForEach(devices) { device in
            DeviceView(
                model: model, device: device, isTargeted: state.drag?.device == device.id,
                isSelected: model.isSelected(device)
            ) {
                let extend = !NSEvent.modifierFlags.isDisjoint(with: [.command, .shift])
                model.click(device, extend: extend)
            }
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    state.deviceFrames[device.id] = $0
                }
                .onDisappear { state.deviceFrames[device.id] = nil }
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }
}

/// Places devices on an arc, like on one of the rings around the shelf.
struct ArcLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let cell = CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
        let step = min(cell.width + 16, count > 1 ? (bounds.width - cell.width) / CGFloat(count - 1) : 0)
        let halfWidth = step * CGFloat(count - 1) / 2
        // How far the outermost devices hang below the one in the middle.
        let sag = count > 2 ? min(64, max(0, bounds.height - cell.height - 24)) * (count > 3 ? 1 : 0.6) : 0
        let top = bounds.midY - (cell.height + sag) / 2
        for (index, subview) in subviews.enumerated() {
            let offset = step * CGFloat(index) - halfWidth
            let relative = halfWidth > 0 ? offset / halfWidth : 0
            subview.place(
                at: CGPoint(x: bounds.midX + offset, y: top + sag * relative * relative), anchor: .top,
                proposal: .unspecified)
        }
    }
}

struct SearchingView: View {
    let model: AppModel
    @State private var showsHelp = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.up.forward")
                .font(.system(size: 40, weight: .light))
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(.tint)
                .padding(.bottom, 4)
            Text("Looking for Devices…")
                .font(.title3.weight(.semibold))
            Text("Open LocalSend on your other device. Both have to be in the same network.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 300)
            if showsHelp {
                VStack(spacing: 8) {
                    Text("Still nothing? Allow LocalSend to find devices in the Local Network settings.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 300)
                    HStack {
                        Button("Open Settings") {
                            let url = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
                            NSWorkspace.shared.open(URL(string: url)!)
                        }
                        Button("Search Again") { model.refresh() }
                    }
                    .buttonStyle(.glass)
                }
                .padding(.top, 10)
                .transition(.opacity)
            }
        }
        .padding(20)
        .task {
            try? await Task.sleep(for: .seconds(12))
            withAnimation { showsHelp = !Task.isCancelled }
        }
    }
}

struct DeviceView: View {
    let model: AppModel
    let device: Device
    /// Whether something is dragged over this device.
    var isTargeted = false
    var isSelected = false
    let click: () -> Void
    @State private var isHovered = false

    private var transfer: Transfer? { model.transfer(to: device.id) }
    /// What the device sends, when nothing is sent to it.
    private var reception: Reception? { transfer == nil ? model.reception(from: device) : nil }
    private var ring: Transfer.State? {
        switch reception?.state {
        case nil: transfer?.state
        case .asking: .waiting
        case .receiving(let fraction): .sending(fraction: fraction)
        case .received, .copied, .message: .sent
        case .failed: nil
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.25), click)
            } label: {
                AvatarView(symbol: device.symbol, seed: device.id, size: 76)
                    .overlay { TransferRing(state: ring, isSelected: isSelected || isTargeted) }
                    .overlay(alignment: .bottomTrailing) { badge }
                    .contentShape(.circle)
            }
            .buttonStyle(PressableStyle())
            .scaleEffect(isTargeted ? 1.14 : isHovered ? 1.04 : 1)
            .overlay(alignment: .topTrailing) { cancelButton }
            .accessibilityLabel(device.alias)
            .accessibilityValue(status)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("device-\(device.alias)")

            VStack(spacing: 2) {
                HStack(spacing: 3) {
                    if model.preferences.isFavorite(device.id) {
                        Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.yellow)
                    }
                    Text(device.alias)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .contentTransition(.numericText())
                if isFailed, let transfer {
                    Button("Try Again") { model.retry(transfer) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
            .frame(width: 112)
            .help(device.alias)
        }
        .padding(.top, 8)
        .onHover { isHovered = $0 }
        .animation(.snappy(duration: 0.2), value: isHovered)
        .animation(.snappy, value: transfer?.state)
        .animation(.snappy, value: reception?.state)
        .contextMenu { menu }
    }

    private var isFailed: Bool { if case .failed = transfer?.state { true } else { false } }

    private var status: String {
        switch reception?.state {
        case nil, .failed, .message: break
        case .asking: return "Wants to send"
        case .receiving(let fraction):
            return "Receiving \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .received: return "Received"
        case .copied: return "Copied"
        }
        return switch transfer?.state {
        case nil: device.model ?? ""
        case .queued: "Queued"
        case .preparing: "Preparing…"
        case .waiting: "Waiting…"
        case .sending(let fraction): fraction.formatted(.percent.precision(.fractionLength(0)))
        case .needsPIN: "PIN needed"
        case .sent: "Sent"
        case .failed(let message): message
        }
    }

    @ViewBuilder private var badge: some View {
        switch ring {
        case .sent: Badge(symbol: "checkmark", color: .green)
        case .failed: Badge(symbol: "exclamationmark", color: .red)
        default: EmptyView()
        }
    }

    @ViewBuilder private var cancelButton: some View {
        if let transfer, isHovered, transfer.isActive || isFailed {
            Button {
                model.cancel(transfer)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 14, height: 14)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .offset(x: 8, y: -8)
            .help(transfer.isActive ? "Cancel" : "Dismiss")
            .accessibilityIdentifier("cancel-\(device.alias)")
        }
    }

    @ViewBuilder private var menu: some View {
        if let transfer {
            if transfer.isActive {
                Button("Cancel Transfer") { model.cancel(transfer) }
            } else if isFailed {
                Button("Try Again") { model.retry(transfer) }
                Button("Put Items Back") { model.returnToShelf(transfer) }
                Button("Dismiss") { model.cancel(transfer) }
            }
            Divider()
        }
        Button(
            model.preferences.isFavorite(device.id) ? "Remove from Favorites" : "Add to Favorites",
            systemImage: model.preferences.isFavorite(device.id) ? "star.slash" : "star"
        ) { model.toggleFavorite(device) }
        if let host = device.host {
            Button("Copy Address", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(host, forType: .string)
            }
        }
    }
}

/// The round picture of a device.
struct AvatarView: View {
    let symbol: String
    let seed: String
    let size: CGFloat

    private static let colors: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]

    var body: some View {
        // Not `hashValue`, which is different in every launch.
        let hash = seed.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        let index = Int(hash >> 8) % Self.colors.count
        Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Self.colors[index].gradient, in: .circle)
            .glassEffect(.clear.interactive(), in: .circle)
            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
    }
}

/// The ring around a device: the progress of a transfer, or the selection.
struct TransferRing: View {
    let state: Transfer.State?
    let isSelected: Bool

    var body: some View {
        ZStack {
            switch state {
            case .sending(let fraction):
                Circle().stroke(.primary.opacity(0.15), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: max(0.01, fraction))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.15), value: fraction)
            case .preparing, .waiting:
                SpinningRing()
            case .sent:
                Circle().stroke(.green, lineWidth: 4)
            case .failed, .needsPIN, .queued, nil:
                if isSelected {
                    Circle().stroke(Color.accentColor, lineWidth: 4).transition(.opacity)
                }
            }
        }
        .padding(-7)
        .allowsHitTesting(false)
    }
}

struct SpinningRing: View {
    @State private var isTurned = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .rotationEffect(.degrees(isTurned ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { isTurned = true }
            }
    }
}

struct Badge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .heavy))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(color.gradient, in: .circle)
            .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2) }
            .transition(.scale.combined(with: .opacity))
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
