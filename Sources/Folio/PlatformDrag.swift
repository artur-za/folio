import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LibraryCardDrag {
    nonisolated static let marker = NSPasteboard.PasteboardType("studio.folio.references.card-drag")
    static fileprivate(set) var active: Self?

    let token = UUID().uuidString
    let itemID: UUID
    let folderID: UUID?
    let store: LibraryStore
}

/// A destination can request the actual file or its original media bytes from the same drag item.
final class MediaFileWriter: NSObject, NSPasteboardWriting {
    let url: URL
    private let cardToken: String?

    init(_ url: URL, cardToken: String? = nil) {
        self.url = url
        self.cardToken = cardToken
    }

    private var mediaType: UTType? {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
        return type
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [.fileURL]
        if cardToken != nil { types.append(LibraryCardDrag.marker) }
        if let mediaType {
            types.append(.init(mediaType.identifier))
            if mediaType.conforms(to: .image), mediaType != .tiff { types.append(.tiff) }
        }
        return types
    }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == .fileURL || type == LibraryCardDrag.marker ? [] : .promised
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .fileURL { return url.absoluteString }
        if type == LibraryCardDrag.marker { return cardToken }
        if type.rawValue == mediaType?.identifier { return try? Data(contentsOf: url, options: .mappedIfSafe) }
        if type == .tiff, mediaType?.conforms(to: .image) == true { return NSImage(contentsOf: url)?.tiffRepresentation }
        return nil
    }
}

struct PlatformDragSource: NSViewRepresentable {
    let fileURL: URL
    let thumbnail: NSImage?
    let onClick: () -> Void
    var onFindSimilar: (() -> Void)? = nil
    var loadThumbnail: (() -> NSImage?)? = nil
    var title: String? = nil
    var libraryCard: (store: LibraryStore, itemID: UUID, folderID: UUID?)? = nil

    func makeNSView(context: Context) -> ImageHandle {
        let handle = ImageHandle()
        handle.setAccessibilityElement(true)
        handle.setAccessibilityRole(.button)
        return handle
    }

    func updateNSView(_ view: ImageHandle, context: Context) {
        view.fileURL = fileURL
        view.thumbnail = thumbnail
        view.onClick = onClick
        view.onFindSimilar = onFindSimilar
        view.loadThumbnail = loadThumbnail
        view.libraryCard = libraryCard
        view.setAccessibilityLabel(title ?? fileURL.deletingPathExtension().lastPathComponent)
    }

    final class ImageHandle: NSView, NSDraggingSource {
        var fileURL: URL?
        var thumbnail: NSImage?
        var onClick: (() -> Void)?
        var onFindSimilar: (() -> Void)?
        var loadThumbnail: (() -> NSImage?)?
        var libraryCard: (store: LibraryStore, itemID: UUID, folderID: UUID?)?
        private var down: NSPoint?
        private var controlAtDown = false
        private var sessionActive = false
        private var hidesForExport = false
        private var cardToken: String?

        override func accessibilityPerformPress() -> Bool {
            guard let onClick else { return false }
            onClick()
            return true
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { beginPress(event) }
        override func mouseDragged(with event: NSEvent) { trackPress(event) }
        override func mouseUp(with event: NSEvent) { endPress(event) }

        // macOS may route Control + primary button through the secondary-button path.
        override func rightMouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                beginPress(event)
            } else if onFindSimilar != nil {
                showCardMenu(event)
            } else {
                super.rightMouseDown(with: event)
            }
        }
        override func rightMouseDragged(with event: NSEvent) { trackPress(event) }
        override func rightMouseUp(with event: NSEvent) { endPress(event) }

        private func showCardMenu(_ event: NSEvent) {
            let menu = NSMenu()
            menu.addItem(withTitle: "Открыть карточку", action: #selector(openCard), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Найти похожие", action: #selector(openSimilar), keyEquivalent: "").target = self
            menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
        }

        @objc private func openCard() { onClick?() }
        @objc private func openSimilar() { onFindSimilar?() }

        private func beginPress(_ event: NSEvent) {
            down = event.locationInWindow
            controlAtDown = event.modifierFlags.contains(.control)
        }

        private func endPress(_ event: NSEvent) {
            guard down != nil, !sessionActive else { return }
            down = nil
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            if controlAtDown {
                if onFindSimilar != nil { showCardMenu(event) }
            } else {
                onClick?()
            }
        }

        private func trackPress(_ event: NSEvent) {
            guard !sessionActive, let down, let fileURL else { return }
            let point = event.locationInWindow
            guard hypot(point.x - down.x, point.y - down.y) >= 3 else { return }
            self.down = nil
            let preview = thumbnail ?? loadThumbnail?() ?? NSWorkspace.shared.icon(forFile: fileURL.path)
            let factor = min(144 / max(preview.size.width, 1), 144 / max(preview.size.height, 1))
            let size = NSSize(width: max(preview.size.width * factor, 1), height: max(preview.size.height * factor, 1))
            let cursor = convert(point, from: nil)
            let frame = NSRect(x: cursor.x - size.width / 2, y: cursor.y - size.height / 2, width: size.width, height: size.height)
            hidesForExport = controlAtDown || event.modifierFlags.contains(.control)
            if !hidesForExport, let libraryCard {
                let drag = LibraryCardDrag(itemID: libraryCard.itemID, folderID: libraryCard.folderID, store: libraryCard.store)
                LibraryCardDrag.active = drag
                cardToken = drag.token
            }
            let item = NSDraggingItem(pasteboardWriter: MediaFileWriter(fileURL, cardToken: cardToken))
            item.setDraggingFrame(frame, contents: preview)
            sessionActive = true
            let session = beginDraggingSession(with: [item], event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
        func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            guard hidesForExport else { return }
            // The session must take ownership of its writer and preview before the source goes away.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { PlatformOverlay.shared.hide() }
            }
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            if LibraryCardDrag.active?.token == cardToken { LibraryCardDrag.active = nil }
            cardToken = nil
            sessionActive = false
            down = nil
        }
    }
}
