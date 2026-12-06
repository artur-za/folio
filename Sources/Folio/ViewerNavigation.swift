import SwiftUI

/// Observes this viewer's window so the native player and text fields keep their own hit testing.
struct ViewerNavigation: NSViewRepresentable {
    var previous: (() -> Void)?
    var next: (() -> Void)?

    func makeNSView(context: Context) -> InputView { InputView() }
    func updateNSView(_ view: InputView, context: Context) {
        view.previous = previous
        view.next = next
    }

    final class InputView: NSView {
        var previous: (() -> Void)?
        var next: (() -> Void)?
        private var monitor: Any?
        private var accumulated = CGFloat.zero
        private var didPage = false
        private var lastScroll = -Double.infinity

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown]) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, window.isVisible,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return false }
            // Some wheel events arrive without an AppKit window. Their location is in screen coordinates.
            let point: NSPoint
            if event.window === window {
                point = event.locationInWindow
            } else if event.type == .scrollWheel, event.window == nil, NSApp.modalWindow == nil,
                      window.childWindows?.contains(where: { $0.isVisible }) != true {
                point = window.convertPoint(fromScreen: event.locationInWindow)
            } else {
                return false
            }
            let editing = (window.firstResponder as? NSTextView)?.isEditable == true
            if event.type == .keyDown {
                guard !editing, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
                switch event.keyCode {
                case 123: previous?()
                case 124: next?()
                default: return false
                }
                return true
            }
            guard bounds.contains(convert(point, from: nil)) else { return false }
            if event.type == .leftMouseDown {
                if editing { window.makeFirstResponder(nil) }
                return false
            }
            guard !editing else { return false }
            // Inertia belongs to the gesture that already paged, including after the item changes.
            if !event.momentumPhase.isEmpty { return true }
            let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            if !event.hasPreciseScrollingDeltas {
                if delta != 0 { page(delta) }
                return true
            }
            if event.phase.contains(.began) || (event.phase.isEmpty && event.timestamp - lastScroll > 0.24) {
                accumulated = 0
                didPage = false
            }
            lastScroll = event.timestamp
            if event.phase.contains(.cancelled) || event.phase.contains(.ended) {
                accumulated = 0
                didPage = false
                return true
            }
            accumulated += delta
            if !didPage && abs(accumulated) >= 32 {
                didPage = true
                page(accumulated)
            }
            return true
        }

        private func page(_ delta: CGFloat) {
            if delta < 0 { next?() } else { previous?() }
        }
    }
}
