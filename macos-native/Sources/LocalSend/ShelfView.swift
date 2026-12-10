import LocalSendCore
import QuickLookThumbnailing
import SwiftUI

/// The items to send.
struct ShelfView: View {
    let model: AppModel
    let state: WindowState

    var body: some View {
        HStack(spacing: 14) {
            if model.shelf.isEmpty {
                placeholder
            } else {
                items
                Divider().frame(height: 48)
                actions
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 96)
        .glassEffect(
            state.drag == nil ? .regular : .regular.tint(.accentColor.opacity(0.35)),
            in: .rect(cornerRadius: 26))
        .animation(.snappy, value: model.shelf)
    }

    // MARK: Empty

    @ViewBuilder private var placeholder: some View {
        let isInstant = model.preferences.mode == .instant
        Image(systemName: isInstant ? "bolt.fill" : "tray.and.arrow.down.fill")
            .font(.system(size: 26, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: 44)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .lineLimit(2)
        Spacer(minLength: 0)
        Button("Add Files…") { NSApp.sendAction(#selector(MainWindow.chooseFiles(_:)), to: nil, from: nil) }
            .buttonStyle(.glass)
            .controlSize(.large)
    }

    private var target: String? {
        if let id = state.drag?.device { return model.devices.first { $0.id == id }?.alias }
        let selection = model.selection
        return selection.count > 1 ? "\(selection.count) devices" : selection.first?.alias
    }

    private var title: String {
        let isInstant = model.preferences.mode == .instant
        if state.drag != nil {
            return isInstant && target != nil ? "Release to send to \(target!)" : "Release to add"
        }
        guard let target else { return "Drop anything here" }
        return isInstant ? "Drop to send to \(target) right away" : "Drop what you want to send to \(target)"
    }

    private var subtitle: String {
        if state.drag != nil { return "Files, folders, images, links or text" }
        switch (model.preferences.mode, target) {
        case (.instant, nil): return "Then choose a device to send it right away"
        case (.instant, _): return "Every drop is sent immediately"
        case (.collect, nil): return "Files, folders, images, links or text"
        case (.collect, _): return "Collect as much as you like, then press Send"
        }
    }

    // MARK: Filled

    private var items: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(model.shelf) { item in
                    ShelfItemView(item: item) { withAnimation(.snappy) { model.remove(item) } }
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
    }

    private var actions: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Clear", systemImage: "xmark.circle.fill") {
                    withAnimation(.snappy) { model.clearShelf() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove all items")
            }
            Button {
                withAnimation(.snappy) { model.send() }
            } label: {
                Label(sendTitle, systemImage: "paperplane.fill")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 170)
                    .fixedSize()
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canSend)
            .accessibilityIdentifier("send")
        }
        .fixedSize()
    }

    private var summary: String {
        let count = model.shelf.count == 1 ? "1 item" : "\(model.shelf.count) items"
        guard let size = model.shelfSize else { return count }
        return "\(count), \(size.formatted(.byteCount(style: .file)))"
    }

    private var sendTitle: String {
        let selection = model.selection
        switch selection.count {
        case 0: return "Choose a Device"
        case 1: return "Send to \(selection[0].alias)"
        default: return "Send to \(selection.count) Devices"
        }
    }
}

struct ShelfItemView: View {
    let item: ShelfItem
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 4) {
            ItemThumbnail(item: item)
                .frame(width: 48, height: 48)
            Text(item.name)
                .font(.system(size: 10))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 66)
        }
        .padding(.top, 4)
        .overlay(alignment: .topTrailing) {
            if isHovered {
                Button("Remove", systemImage: "xmark.circle.fill", action: remove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.65))
                    .font(.system(size: 16))
            }
        }
        .onHover { isHovered = $0 }
        .help(item.name)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("item-\(item.name)")
    }
}

struct ItemThumbnail: View {
    let item: ShelfItem
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        switch item.content {
        case .text(let text):
            Group {
                if item.isLink {
                    Image(systemName: "link").font(.system(size: 20, weight: .semibold)).foregroundStyle(.blue)
                } else {
                    Text(text.prefix(120))
                        .font(.system(size: 6))
                        .foregroundStyle(.black.opacity(0.8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(5)
                }
            }
            .frame(width: 42, height: 46)
            .background(.white, in: .rect(cornerRadius: 7))
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
        case .file(let url):
            Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                .resizable()
                .scaledToFit()
                .clipShape(.rect(cornerRadius: image == nil ? 0 : 6))
                .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                .task(id: url) { image = await Self.thumbnail(of: url, scale: scale) }
        }
    }

    private static func thumbnail(of url: URL, scale: CGFloat) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: 96, height: 96), scale: scale, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
    }
}
