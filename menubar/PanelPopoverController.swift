import AppKit
import SwiftUI

/// AppKit owns the panel's point size; SwiftUI fills a stable content view.
final class PanelPopoverController<Content: View>: NSViewController {
    let hostingView: NSHostingView<Content>

    init(rootView: Content, size: NSSize) {
        hostingView = NSHostingView(rootView: rootView)
        // The panel has an explicit size. SwiftUI's measured min/intrinsic/max
        // constraints must not compete with the popover's content rectangle.
        hostingView.sizingOptions = []
        super.init(nibName: nil, bundle: nil)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hostingView.frame = container.bounds
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: container.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
        preferredContentSize = size
        settleLayout()
    }

    required init?(coder: NSCoder) { nil }

    func present(
        in popover: NSPopover, rootView: Content, size: NSSize,
        relativeTo rect: NSRect, of anchor: NSView
    ) {
        popover.animates = false
        if popover.contentViewController !== self { popover.contentViewController = self }
        // AppKit must resize its existing window before the content view.
        // Resizing the view first leaves the old window size cached, which
        // can reassert itself on the next layout pass.
        popover.contentSize = size
        hostingView.rootView = rootView
        preferredContentSize = size
        view.setFrameSize(size)
        settleLayout()
        // AppKit can retarget an already visible popover without closing it.
        popover.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
        settleLayout()
    }

    private func settleLayout() {
        view.layoutSubtreeIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        hostingView.needsDisplay = true
        hostingView.displayIfNeeded()
    }
}
