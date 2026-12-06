import AppKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let folioWebCapture = Self("FolioWebCapture")
}

extension WebSource {
    init(pasteboardItem item: NSPasteboardItem) {
        func data(_ type: String) -> Data? {
            let name = NSPasteboard.PasteboardType(type)
            return item.types.contains(name) ? item.data(forType: name) : nil
        }
        let offered = Self.webURL(item.string(forType: .URL))
        self.init(browserPage: item.string(forType: .init(Self.chromiumPage)),
                  html: data(UTType.html.identifier) ?? data(Self.chromiumHTML),
                  archive: data(Self.archiveType),
                  offeredURL: offered, offeredTitle: item.string(forType: .init(Self.urlName)))
    }
}

enum PlatformWebCapture {
    enum Request {
        case image(WebSource), page(UUID)

        init?(_ url: URL) {
            if let source = PlatformWebCapture.parse(url) {
                self = .image(source)
                return
            }
            guard url.absoluteString.utf8.count < 150,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme?.lowercased() == "folio", parts.host == "save-page",
                  parts.path.isEmpty, parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.fragment == nil, let query = parts.queryItems, query.count == 1,
                  query[0].name == "id", let raw = query[0].value, let id = UUID(uuidString: raw)
            else { return nil }
            self = .page(id)
        }
    }

    static func parse(_ url: URL) -> WebSource? {
        guard url.absoluteString.utf8.count <= 40_000,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "folio", parts.host == "save-image",
              parts.path.isEmpty, parts.user == nil, parts.password == nil, parts.port == nil,
              let query = parts.queryItems else { return nil }
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        guard let image = WebSource.webURL(value("image")) else { return nil }
        return WebSource(pageURL: WebSource.webURL(value("page")), imageURL: image, pageTitle: value("title"))
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    @MainActor
    static func importImage(_ source: WebSource, into folderID: UUID? = nil, store: LibraryStore,
                            session: URLSession = session) async throws {
        guard let url = source.imageURL else { throw CaptureError.invalidImageURL }
        let (download, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: download) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              WebSource.webURL(http.url?.absoluteString) != nil else { throw CaptureError.download }
        if response.mimeType?.lowercased() == "text/html" { throw CaptureError.notAnImage }
        let name = PlatformDrop.safeName(response.suggestedFilename ?? url.lastPathComponent,
                                         type: response.mimeType.flatMap { UTType(mimeType: $0) })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: download, to: file)
        await store.importFiles([file], into: folderID, source: source)
    }

    enum CaptureError: LocalizedError {
        case invalidImageURL, download, notAnImage
        var errorDescription: String? {
            switch self {
            case .invalidImageURL: return "Нужна прямая HTTP- или HTTPS-ссылка на изображение."
            case .download: return "Сайт не отдал изображение. Если оно доступно после входа, скопируйте картинку в браузере и вставьте в Folio."
            case .notAnImage: return "По этой ссылке открывается веб-страница. В браузере нажмите правой кнопкой на само изображение."
            }
        }
    }
}
