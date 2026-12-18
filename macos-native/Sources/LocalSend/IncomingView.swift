import LocalSendCore
import SwiftUI
import UniformTypeIdentifiers

/// What somebody sends to this Mac, in the main window.
struct IncomingView: View {
    let model: AppModel
    let reception: Reception

    private var request: IncomingRequest { reception.request }

    var body: some View {
        HStack(spacing: 14) {
            picture
                .overlay(alignment: .bottomTrailing) {
                    AvatarView(symbol: request.symbol, seed: request.fingerprint ?? request.alias, size: 24)
                        .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5) }
                        .offset(x: 7, y: 5)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(isMessage ? 6 : 2)
                    .truncationMode(isMessage ? .tail : .middle)
                    .monospacedDigit()
                    .textSelection(.enabled)
                if case .receiving(let fraction) = reception.state {
                    ProgressBar(fraction: fraction)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                ReceptionButtons(model: model, reception: reception, place: .window)
            }
            .fixedSize()
        }
        .padding(.leading, 18)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 84)
        .glassEffect(tint, in: .rect(cornerRadius: 26))
        .animation(.snappy, value: reception.state)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("incoming")
    }

    private var isMessage: Bool { if case .message = reception.state { true } else { false } }

    private var tint: SwiftUI.Glass {
        if case .asking = reception.state { .regular.tint(.accentColor.opacity(0.18)) } else { .regular }
    }

    private var title: String {
        switch reception.state {
        case .asking, .message, .failed: request.alias
        case .receiving: "Receiving \(request.what)"
        case .received(let urls): urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        case .copied(let name): name
        }
    }

    private var subtitle: String {
        func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
        switch reception.state {
        case .asking: return "would like to send you \(request.what) (\(size(request.totalBytes)))."
        case .receiving(let fraction):
            let received = Int64(Double(request.totalBytes) * fraction)
            return "\(size(received)) of \(size(request.totalBytes)) from \(request.alias)"
        case .received: return "Received from \(request.alias)"
        case .copied: return "Copied to the clipboard. From \(request.alias)"
        case .message(let message), .failed(let message): return message
        }
    }

    // MARK: Picture

    @ViewBuilder private var picture: some View {
        switch reception.state {
        case .received(let urls):
            stack(urls, id: \.self) { url in
                ItemThumbnail(item: ShelfItem(.file(url)))
                    .draggable(url)
                    .help("Drag “\(url.lastPathComponent)” to another app")
            }
        case .copied:
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 30))
                .foregroundStyle(.tint)
                .frame(width: 52, height: 52)
        case .message:
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
                .frame(width: 52, height: 52)
        case .asking, .receiving, .failed:
            stack(request.files, id: \.id) { file in
                Image(nsImage: file.icon).resizable().scaledToFit()
            }
        }
    }

    /// The first ones of several things, the first one on top.
    private func stack<Item, ID: Hashable>(
        _ items: [Item], id: KeyPath<Item, ID>, @ViewBuilder view: @escaping (Item) -> some View
    ) -> some View {
        HStack(spacing: -34) {
            let shown = Array(items.prefix(3))
            ForEach(shown, id: id) { item in
                view(item)
                    .frame(width: 52, height: 52)
                    .zIndex(-Double(shown.firstIndex { $0[keyPath: id] == item[keyPath: id] } ?? 0))
            }
        }
    }
}

/// Stays blue in a window that is not active.
private struct ProgressBar: View {
    let fraction: Double

    var body: some View {
        Capsule().fill(.primary.opacity(0.12))
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule().fill(Color.accentColor).frame(width: max(5, geometry.size.width * fraction))
                }
            }
            .frame(height: 5)
            .padding(.top, 3)
            .animation(.linear(duration: 0.15), value: fraction)
            .accessibilityElement()
            .accessibilityLabel("Receiving")
            .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

extension IncomingRequest {
    /// The names of the files, as short as possible.
    var what: String {
        files.count == 1 ? "“\(files[0].name)”" : "\(files.count) files"
    }
}

extension IncomingFile {
    /// What Finder shows for files with such a name.
    fileprivate var icon: NSImage {
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}
