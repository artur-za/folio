import AppKit
import UniformTypeIdentifiers

enum PlatformDrop {
    static let types = [UTType.fileURL.identifier, UTType.image.identifier, UTType.movie.identifier, UTType.url.identifier]

    @MainActor
    static func receive(_ providers: [NSItemProvider], store: LibraryStore, folderID: UUID? = nil) -> Bool {
        // SwiftUI can omit Chromium-specific representations when bridging a file promise.
        // Capture those supplemental fields while its source drag pasteboard is still valid.
        let boardItems = NSPasteboard(name: .drag).pasteboardItems ?? []
        if let card = LibraryCardDrag.active, card.store === store,
           boardItems.contains(where: { $0.string(forType: LibraryCardDrag.marker) == card.token }) {
            if let folderID { store.move(card.itemID, from: card.folderID, to: folderID) }
            return true
        }
        let items = providers.enumerated().compactMap { index, provider -> (NSItemProvider, WebSource)? in
            guard types.contains(where: provider.hasItemConformingToTypeIdentifier) else { return nil }
            let source = boardItems.count == providers.count ? WebSource(pasteboardItem: boardItems[index]) : WebSource()
            return (provider, source)
        }
        guard !items.isEmpty else { return false }
        Task {
            var failures: [String] = []
            for (item, source) in items {
                do {
                    try await deliver(item, to: store, folderID: folderID, fallback: source)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if !failures.isEmpty { store.errorMessage = failures.joined(separator: "\n") }
        }
        return true
    }

    @MainActor
    static func deliver(_ provider: NSItemProvider, to store: LibraryStore, folderID: UUID?, fallback: WebSource = .init()) async throws {
        func extra(_ type: String) async -> Data? {
            guard provider.registeredTypeIdentifiers.contains(type) else { return nil }
            return try? await providerData(provider, identifier: type)
        }
        let pageData = await extra(WebSource.chromiumPage)
        let regularHTML = await extra(UTType.html.identifier)
        let html: Data?
        if let regularHTML { html = regularHTML } else { html = await extra(WebSource.chromiumHTML) }
        let archive = await extra(WebSource.archiveType)
        let offered = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) ? try? await providerURL(provider, type: .url) : nil
        let offeredTitle = await extra(WebSource.urlName)
        let metadata = WebSource(browserPage: pageData.flatMap { String(data: $0, encoding: .utf8) },
                                 html: html, archive: archive, offeredURL: offered,
                                 offeredTitle: offeredTitle.flatMap { String(data: $0, encoding: .utf8) })
        let source = WebSource(pageURL: metadata.pageURL ?? fallback.pageURL,
                               imageURL: metadata.imageURL ?? fallback.imageURL,
                               pageTitle: metadata.pageTitle ?? fallback.pageTitle)
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = try? await providerURL(provider, type: .fileURL), url.isFileURL {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            await store.importFiles([url], into: folderID, source: source)
            return
        }

        let mediaTypes = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        if let type = mediaTypes.first(where: { $0.conforms(to: .movie) }) ?? mediaTypes.first(where: { $0.conforms(to: .image) }) {
            let identifier = type.identifier
            // File representations can disappear when their completion handler returns.
            // Copy inside the callback, then keep the copy alive until the library has committed it.
            if let file = try? await copyRepresentation(provider, identifier: identifier) {
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                await store.importFiles([file], into: folderID, source: source)
                return
            }
            if let data = try? await providerData(provider, identifier: identifier) {
                let name = safeName(provider.suggestedName, type: type)
                await store.importData(data, name: name, into: folderID, source: source)
                return
            }
        }

        guard let url = source.imageURL ?? offered else { throw DeliveryError.unreadable }
        if url.isFileURL {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            await store.importFiles([url], into: folderID, source: source)
            return
        }
        let remote = WebSource(pageURL: source.pageURL, imageURL: url, pageTitle: source.pageTitle)
        try await PlatformWebCapture.importImage(remote, into: folderID, store: store)
    }

    private static func providerURL(_ provider: NSItemProvider, type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                let url: URL?
                switch item {
                case let address as URL: url = address
                case let bytes as Data: url = URL(dataRepresentation: bytes, relativeTo: nil)
                case let string as String: url = URL(string: string)
                default: url = nil
                }
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? DeliveryError.unreadable) }
            }
        }
    }

    private static func providerData(_ provider: NSItemProvider, identifier: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { bytes, error in
                if let bytes { continuation.resume(returning: bytes) }
                else { continuation.resume(throwing: error ?? DeliveryError.unreadable) }
            }
        }
    }

    private static func copyRepresentation(_ provider: NSItemProvider, identifier: String) async throws -> URL {
        let suggestion = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                do {
                    guard let url else { throw error ?? DeliveryError.unreadable }
                    let directory = try temporaryDirectory()
                    let name = safeName(suggestion ?? url.lastPathComponent, type: UTType(identifier))
                    let copy = directory.appendingPathComponent(name)
                    do { try FileManager.default.copyItem(at: url, to: copy) }
                    catch {
                        try? FileManager.default.removeItem(at: directory)
                        throw error
                    }
                    continuation.resume(returning: copy)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func safeName(_ suggestion: String?, type: UTType?) -> String {
        let leaf = suggestion.map { ($0 as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = leaf.flatMap { $0.isEmpty || $0 == "." || $0 == ".." || $0 == "/" ? nil : $0 } ?? (type?.conforms(to: .movie) == true ? "Video" : "Image")
        let ext = (name as NSString).pathExtension
        if let preferred = type?.preferredFilenameExtension {
            if ext.isEmpty { return name + "." + preferred }
            if type?.conforms(to: .movie) == true, UTType(filenameExtension: ext)?.conforms(to: .movie) != true {
                return (name as NSString).deletingPathExtension + "." + preferred
            }
        }
        return name
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private enum DeliveryError: LocalizedError {
        case unreadable
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Не удалось получить изображение или видео из перетаскиваемого объекта."
            }
        }
    }
}
