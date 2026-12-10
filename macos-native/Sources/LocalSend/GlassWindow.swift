import AppKit
import SwiftUI

/// Puts views on a sheet of Liquid Glass that shows what is behind the window.
enum Glass {
    static let cornerRadius: CGFloat = 26
    /// macOS cuts the corners of windows with this radius.
    static let windowCornerRadius: CGFloat = 16

    static func sheet(_ content: some View, cornerRadius: CGFloat = cornerRadius) -> NSGlassEffectView {
        #if HARNESS
            // Tests take pictures while another app is active.
            let content = content.environment(\.appearsActive, true)
        #endif
        let hosting = ClickThroughView(rootView: content)
        hosting.sizingOptions = []
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = cornerRadius
        glass.contentView = hosting
        return glass
    }
}

/// Reacts to the first click, although the window is not active. Things are often
/// dragged here from an app that stays active.
final class ClickThroughView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A window made of glass.
class GlassWindow: NSWindow {
    init(size: NSSize, styleMask: NSWindow.StyleMask, content: some View) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: styleMask.union([.titled, .fullSizeContentView]), backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        // No round corners: macOS cuts them, and next to a different radius the
        // shadow of the glass shows.
        contentView = Glass.sheet(content, cornerRadius: 0)
    }
}

/// Calls `apply` now and whenever something it reads from a model changes.
func onChanges(_ apply: @escaping @MainActor @Sendable () -> Void) {
    withObservationTracking(apply) {
        Task { @MainActor in onChanges(apply) }
    }
}
