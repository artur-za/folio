import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SavedPageInfo: Codable, Hashable {
    let siteName: String?
    let canonicalURL: URL?
    let hasArchive: Bool
    static let archiveFilename = "Page.mhtml"
}

struct SavedPagePayload {
    let url: URL
    let title: String
    let description: String
    let keywords: [String]
    let info: SavedPageInfo
    let screenshot: Data
    let archive: Data?

    private struct Message: Decodable {
        let version: Int
        let url: String
        let title, description, siteName, canonicalURL: String?
        let keywords: [String]?
        let screenshot: String
        let archive: String?
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= PageCaptureBridge.maxMessageBytes else { throw PageCaptureError.size }
        let message = try JSONDecoder().decode(Message.self, from: data)
        guard message.version == 1, let url = WebSource.webURL(message.url) else { throw PageCaptureError.invalid }
        let prefix = "data:image/jpeg;base64,"
        guard message.screenshot.hasPrefix(prefix) else { throw PageCaptureError.invalid }
        let screenshot = try decodeBase64(message.screenshot.dropFirst(prefix.count), limit: 12 * 1024 * 1024)
        guard let image = CGImageSourceCreateWithData(screenshot as CFData, nil),
              CGImageSourceGetType(image) as String? == UTType.jpeg.identifier else { throw PageCaptureError.invalid }
        let archive = try message.archive.map { try decodeBase64($0[...], limit: 24 * 1024 * 1024) }
        if let archive {
            let header = String(decoding: archive.prefix(16384), as: UTF8.self)
                .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")[0]
            guard header.range(of: #"(?im)^content-type:\s*(multipart/related|text/html)\b"#,
                               options: .regularExpression) != nil else { throw PageCaptureError.invalid }
        }
        func text(_ value: String?, limit: Int) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return String(trimmed.prefix(limit))
        }
        let site = text(message.siteName, limit: 250)
        let info = SavedPageInfo(siteName: site, canonicalURL: WebSource.webURL(message.canonicalURL), hasArchive: archive != nil)
        var seen = Set<String>()
        let keywords = (message.keywords ?? []).prefix(100).compactMap { text($0, limit: 120) }
            .filter { seen.insert($0.lowercased()).inserted }
        return Self(url: url, title: text(message.title, limit: 1000) ?? site ?? url.host ?? url.absoluteString,
                    description: text(message.description, limit: 8000) ?? "", keywords: keywords,
                    info: info, screenshot: screenshot, archive: archive)
    }

    private static func decodeBase64(_ value: Substring, limit: Int) throws -> Data {
        guard value.utf8.count <= 4 * ((limit + 2) / 3) else { throw PageCaptureError.size }
        guard !value.isEmpty, let data = Data(base64Encoded: String(value)), data.count <= limit else {
            throw PageCaptureError.invalid
        }
        return data
    }

    static func read(from file: URL) throws -> Self {
        let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, let size = attrs.fileSize,
              size <= PageCaptureBridge.maxMessageBytes else { throw PageCaptureError.size }
        return try decode(Data(contentsOf: file, options: .mappedIfSafe))
    }
}

enum PageCaptureError: LocalizedError {
    case invalid, size
    var errorDescription: String? {
        switch self {
        case .invalid: "Не удалось прочитать сохранённую страницу или её снимок."
        case .size: "Снимок или архив страницы превышает допустимый размер."
        }
    }
}
