import AppKit
import Observation
import SwiftUI
import os

extension Notification.Name {
    static let folioOverlayWillHide = Self("FolioOverlayWillHide")
}

private final class CanvasPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // Borderless windows otherwise cannot cover the menu bar and Dock on every display.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class CanvasBackdrop: NSView {
    private let tint = NSView()
    private let blur = NSVisualEffectView()

    init() {
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        tint.wantsLayer = true
        for layerView in [blur as NSView, tint] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
    }

    required init?(coder: NSCoder) { nil }

    func setDim(_ amount: Double) {
        blur.alphaValue = amount * 0.75
        tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(amount).cgColor
    }
}

// Only the two rows of controls observe this value. The gallery fades with the window.
@MainActor @Observable
final class OverlayEntrance {
    fileprivate(set) var remainingTravel: CGFloat = 0
}

@MainActor
final class PlatformOverlay: ObservableObject {
    static let shared = PlatformOverlay()
    @Published private var selectedShortcut: OverlayShortcut
    @Published private(set) var shortcutError: String?
    @Published var dimAmount: Double {
        didSet {
            let amount = min(max(dimAmount, 0), 0.95)
            UserDefaults.standard.set(amount, forKey: "overlay.dim")
            for panel in [mainPanel].compactMap({ $0 }) + shades.values {
                (panel.contentView as? CanvasBackdrop)?.setDim(amount)
            }
        }
    }

    var shortcut: OverlayShortcut {
        get { selectedShortcut }
        set {
            guard newValue != selectedShortcut || shortcutError != nil else { return }
            if hotKey.register(newValue) {
                selectedShortcut = newValue
                UserDefaults.standard.set(newValue.rawValue, forKey: "overlay.shortcut")
                shortcutError = nil
            } else {
                shortcutError = "Сочетание \(newValue.label) занято. Выберите другое."
            }
        }
    }

    private let hotKey = PlatformHotKey()
    let entrance = OverlayEntrance()
    private let entranceDuration: TimeInterval = 0.2
    private var entranceLink: CADisplayLink?
    private var entranceStart: CFTimeInterval = 0
    private var needsFirstFrame = true
    private var movesControls = false
    private var mainPanel: NSPanel?
    private var shades: [CGDirectDisplayID: NSPanel] = [:]
    private var screenObserver: NSObjectProtocol?
    private var escapeMonitor: Any?
    private let log = Logger(subsystem: "app.folio.mac", category: "Presentation")
    private(set) var lastOrderMilliseconds: Double = 0
    var isVisible: Bool { mainPanel?.isVisible == true && !NSApp.isHidden }

    private init() {
        selectedShortcut = UserDefaults.standard.string(forKey: "overlay.shortcut")
            .flatMap(OverlayShortcut.init(rawValue:)) ?? .optionSpace
        let stored = UserDefaults.standard.object(forKey: "overlay.dim") as? Double ?? 0.66
        dimAmount = min(max(stored, 0), 0.95)
    }

    func prepare<Content: View>(_ content: Content) {
        guard mainPanel == nil, let screen = screenAtPointer else { return }
        let panel = makePanel(for: screen, interactive: true)
        mainPanel = panel
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: screen.frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView?.addSubview(host)
        hotKey.onPress = { [weak self] in self?.toggle() }
        shortcutError = hotKey.register(selectedShortcut) ? nil : "Сочетание \(selectedShortcut.label) занято. Выберите другое."
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.isVisible == true { self?.show() }
                else { self?.discardDisconnectedScreens() }
            }
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, self.isVisible else { return event }
            self.hide()
            return nil
        }
    }

    private var screenAtPointer: NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    private func makePanel(for screen: NSScreen, interactive: Bool) -> NSPanel {
        let panel = CanvasPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier(interactive ? "FolioLibrary" : "FolioDim")
        panel.title = "Folio"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.isMovable = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        // Keep secondary screens dark while allowing a click there to dismiss the overlay.
        let backdrop = CanvasBackdrop()
        backdrop.frame = NSRect(origin: .zero, size: screen.frame.size)
        backdrop.setDim(dimAmount)
        panel.contentView = backdrop
        if !interactive {
            backdrop.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(dismissShade)))
        }
        panel.setFrame(screen.frame, display: false)
        return panel
    }

    @objc private func dismissShade() { hide() }

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func discardDisconnectedScreens() {
        let connected = Set(NSScreen.screens.map(displayID))
        for id in Array(shades.keys) where !connected.contains(id) {
            shades.removeValue(forKey: id)?.orderOut(nil)
        }
    }

    func show() {
        guard let panel = mainPanel, let screen = screenAtPointer else { return }
        let start = CACurrentMediaTime()
        let appearing = !isVisible
        discardDisconnectedScreens()
        let mainID = displayID(screen)
        shades[mainID]?.orderOut(nil)
        for other in NSScreen.screens where displayID(other) != mainID {
            let id = displayID(other)
            let shade = shades[id] ?? makePanel(for: other, interactive: false)
            shades[id] = shade
            if shade.frame != other.frame { shade.setFrame(other.frame, display: false) }
        }
        if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
        if appearing {
            entranceLink?.invalidate()
            movesControls = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            applyEntrance(at: 0)
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        for (id, shade) in shades where id != mainID { shade.orderFrontRegardless() }
        // Keep the source application in control while its drag loop is already running.
        if NSEvent.pressedMouseButtons & 1 == 0 { panel.makeKeyAndOrderFront(nil) }
        panel.orderFrontRegardless()
        lastOrderMilliseconds = (CACurrentMediaTime() - start) * 1_000
        if appearing {
            entranceStart = start
            if needsFirstFrame {
                // SwiftUI creates the gallery's AppKit views on the first visible layout.
                panel.contentView?.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                CATransaction.flush()
                entranceStart = CACurrentMediaTime()
                needsFirstFrame = false
            }
            let link = screen.displayLink(target: self, selector: #selector(advanceEntrance(_:)))
            entranceLink = link
            link.add(to: .main, forMode: .common)
        }
        log.debug("Overlay order completed in \(self.lastOrderMilliseconds, privacy: .public) ms")
    }

    @objc private func advanceEntrance(_ link: CADisplayLink) {
        guard link === entranceLink else { return }
        let progress = min(1, max(0, (link.targetTimestamp - entranceStart) / entranceDuration))
        applyEntrance(at: progress)
        if progress == 1 { stopEntrance() }
    }

    private func applyEntrance(at progress: Double) {
        let alpha = progress * progress * (3 - 2 * progress)
        mainPanel?.alphaValue = alpha
        for shade in shades.values { shade.alphaValue = alpha }
        let remaining = 1 - progress
        entrance.remainingTravel = movesControls ? 18 * remaining * remaining * remaining : 0
    }

    private func stopEntrance() {
        entranceLink?.invalidate()
        entranceLink = nil
    }

    func hide() {
        guard let mainPanel else { return }
        stopEntrance()
        // A system file picker owns its own cancellation handler.
        if let picker = mainPanel.attachedSheet as? NSOpenPanel { picker.cancel(nil) }
        NotificationCenter.default.post(name: .folioOverlayWillHide, object: nil)
        mainPanel.makeFirstResponder(nil)
        mainPanel.orderOut(nil)
        for shade in shades.values { shade.orderOut(nil) }
    }

    func hideAfterSheetDismissal() async -> Bool {
        // SwiftUI can invoke onDismiss while AppKit is still animating the sheet.
        if let closingSheet = mainPanel?.attachedSheet {
            while mainPanel?.attachedSheet === closingSheet {
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return false }
            }
        }
        guard mainPanel?.attachedSheet == nil else { return false }
        hide()
        return true
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func tearDown() {
        stopEntrance()
        hotKey.stop()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        escapeMonitor = nil
    }
}
