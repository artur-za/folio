import AppKit
import SwiftUI

@main
enum FolioMain {
    @MainActor
    static func main() {
        if PageCaptureBridge.runIfRequested() { return }
        let app = NSApplication.shared
        let delegate = ApplicationDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var store: LibraryStore?
    private var pendingCaptures: [PlatformWebCapture.Request] = []
    private var importingCaptures = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = LibraryStore()
        self.store = store
        configureMenus()
        PlatformPasteCommand.shared.install()
        PlatformOverlay.shared.prepare(LibraryView(store: store))
        PlatformOverlay.shared.show()
        Task.detached(priority: .utility) { PageCaptureBridge.registerInstalledBrowsers() }
        Task { await store.loadStarterIfNeeded() }
        // A browser can finish writing a packet just before Folio quits.
        let packets = (try? FileManager.default.contentsOfDirectory(at: PageCaptureBridge.inbox,
                       includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        pendingCaptures += packets.filter { $0.pathExtension == "json" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
            .map(PlatformWebCapture.Request.page)
        importPendingCaptures()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        pendingCaptures.append(contentsOf: urls.compactMap(PlatformWebCapture.Request.init))
        importPendingCaptures()
    }

    private func importPendingCaptures() {
        guard let store, !pendingCaptures.isEmpty, !importingCaptures else { return }
        importingCaptures = true
        PlatformOverlay.shared.show()
        NotificationCenter.default.post(name: .folioWebCapture, object: nil)
        Task {
            defer { importingCaptures = false }
            while !pendingCaptures.isEmpty {
                do {
                    switch pendingCaptures.removeFirst() {
                    case .image(let source): try await PlatformWebCapture.importImage(source, store: store)
                    case .page(let id): try await store.importSavedPage(id, from: PageCaptureBridge.inbox)
                    }
                }
                catch { store.errorMessage = error.localizedDescription }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        PlatformOverlay.shared.show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        PlatformPasteCommand.shared.stop()
        PlatformOverlay.shared.tearDown()
    }

    private func configureMenus() {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "Скрыть Folio", action: #selector(hideOverlay), keyEquivalent: "h").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Завершить Folio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = app
        main.addItem(appItem)
        let edit = NSMenu(title: "Правка")
        for (title, action, key) in [("Вырезать", #selector(NSText.cut(_:)), "x"),
                                     ("Скопировать", #selector(NSText.copy(_:)), "c"),
                                     ("Вставить", #selector(PlatformPasteCommand.paste(_:)), "v"),
                                     ("Выбрать всё", #selector(NSText.selectAll(_:)), "a")] {
            let item = edit.addItem(withTitle: title, action: action, keyEquivalent: key)
            if key == "v" { item.target = PlatformPasteCommand.shared }
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func hideOverlay() { PlatformOverlay.shared.hide() }
}
