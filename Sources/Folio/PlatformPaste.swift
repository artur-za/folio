import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

extension Notification.Name {
    static let folioPasteImages = Self("FolioPasteImages")
}

@MainActor
enum PlatformPaste {
    static func offersImagesWithoutText(_ board: NSPasteboard) -> Bool {
        let types = board.types ?? []
        let hasText = types.contains { $0 == .string || UTType($0.rawValue)?.conforms(to: .plainText) == true }
        return !hasText && types.contains { type in
            if type == .fileURL { return true }
            guard let media = UTType(type.rawValue) else { return false }
            return media.conforms(to: .image) || media.conforms(to: .movie)
        }
    }

    /// Capture every representation while the paste still refers to the same clipboard contents.
    static func importImages(from board: NSPasteboard, into folderID: UUID?, store: LibraryStore) async {
        enum Input {
            case file(URL, WebSource)
            case media(Data, String, WebSource)
            case web(WebSource)
        }
        let inputs = (board.pasteboardItems ?? []).compactMap { item -> Input? in
            let source = WebSource(pasteboardItem: item)
            if let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL {
                return .file(url, source)
            }
            // A movie can also advertise its poster as an image. Import the original.
            let movies = item.types.filter { UTType($0.rawValue)?.conforms(to: .movie) == true }
            let types = movies + [NSPasteboard.PasteboardType.png, .tiff] + item.types
            for type in types where item.types.contains(type) {
                guard let media = UTType(type.rawValue), media.conforms(to: .movie) || media.conforms(to: .image),
                      let data = item.data(forType: type), !data.isEmpty else { continue }
                let title = media.conforms(to: .movie) ? "Видео из буфера" : "Изображение из буфера"
                let name = media.preferredFilenameExtension.map { "\(title).\($0)" } ?? title
                return .media(data, name, source)
            }
            if let remote = source.imageURL ?? WebSource.webURL(item.string(forType: .URL) ?? item.string(forType: .string)) {
                return .web(WebSource(pageURL: source.pageURL, imageURL: remote, pageTitle: source.pageTitle))
            }
            return nil
        }
        guard !inputs.isEmpty else {
            store.errorMessage = "В буфере нет изображений или видео. Скопируйте картинку либо медиафайл в Finder."
            return
        }
        for input in inputs {
            switch input {
            case .file(let url, let source): await store.importFiles([url], into: folderID, source: source)
            case .media(let bytes, let name, let source): await store.importData(bytes, name: name, into: folderID, source: source)
            case .web(let source):
                do { try await PlatformWebCapture.importImage(source, into: folderID, store: store) }
                catch { store.errorMessage = error.localizedDescription }
            }
        }
    }
}

/// Nonactivating panels can have keyboard focus while another application's menu bar is active.
/// Handle only the library's own Cmd+V events; text fields keep standard responder-chain paste.
@MainActor
final class PlatformPasteCommand: NSObject, NSMenuItemValidation {
    static let shared = PlatformPasteCommand()
    private let board: () -> NSPasteboard
    private var monitor: Any?

    init(board: @escaping () -> NSPasteboard = { .general }) { self.board = board }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleKey(event) else { return event }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .command else { return false }
        let letter = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let physicalPaste = event.keyCode == kVK_ANSI_V && !letter.unicodeScalars.allSatisfy(\.isASCII)
        guard letter == "v" || physicalPaste else { return false }
        return pasteInLibrary(in: event.window ?? NSApp.keyWindow, sender: nil)
    }

    private func isLibraryWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.identifier?.rawValue == "FolioLibrary" && window.isVisible && window.attachedSheet == nil
    }

    private func pasteInLibrary(in window: NSWindow?, sender: Any?) -> Bool {
        guard isLibraryWindow(window) else { return false }
        let source = board()
        if let editor = textTarget(in: window), !PlatformPaste.offersImagesWithoutText(source) {
            // Search uses AppKit's text editor. Keep ordinary/mixed text paste working even
            // when another application's menu bar is active above this nonactivating panel.
            editor.paste(sender)
        } else {
            NotificationCenter.default.post(name: .folioPasteImages, object: source)
        }
        return true
    }

    private func textTarget(in window: NSWindow?) -> NSText? {
        if let editor = window?.firstResponder as? NSText, editor.isEditable { return editor }
        if let field = window?.firstResponder as? NSTextField, field.isEditable { return field.currentEditor() }
        return nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let window = NSApp.keyWindow
        return textTarget(in: window) != nil || isLibraryWindow(window)
    }

    @objc func paste(_ sender: Any?) {
        let window = NSApp.keyWindow
        if !pasteInLibrary(in: window, sender: sender) {
            textTarget(in: window)?.paste(sender)
        }
    }
}
