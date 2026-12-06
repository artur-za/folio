import Foundation

struct LibraryItem: Codable, Identifiable, Hashable {
    let id: UUID
    var title: String
    let filename: String
    let pixelWidth: Int
    let pixelHeight: Int
    let addedAt: Date
    var isFavorite = false
    var tags: [String] = []
    var autoTags: [String] = []
    var notes = ""
    var colorHex: String
    let fileSize: Int64
    var folderIDs: [UUID] = []
    let format: String
    var capturedAt: Date?
    var cameraModel: String?
    var credit: String?
    var sourcePageURL: URL?
    var sourceImageURL: URL?
    var sourcePageTitle: String?
    var savedPage: SavedPageInfo?
    var starterFile: String?
    var analysisComplete = false
    var contentHash: String?
    var previewFile = "Preview.jpg"

    var duration: TimeInterval?
    var aiMetadata: AIMetadata?
    var aiRequest: AIAnalysisRequest?
    var searchableTags: [String] { tags + autoTags + (aiMetadata?.tags ?? []) }
    var isVideo: Bool { duration != nil }
    var displayFormat: String { savedPage == nil ? format : "Сайт" }
    var isStarter: Bool { starterFile != nil }
    var aspectRatio: Double { Double(pixelWidth) / Double(max(1, pixelHeight)) }
    var orientation: String {
        if pixelWidth == pixelHeight { return "Квадрат" }
        return pixelWidth > pixelHeight ? "Горизонтальный" : "Вертикальный"
    }
}

struct AIAnalysisRequest: Codable, Hashable {
    let model: String
    let connectionRevision: Int
    let automatic: Bool
}

struct LibraryFolder: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var rule: SmartRule?
    var tintHex: String?
}

enum SmartRule: Codable, Hashable {
    case favorites, recent, landscape, portrait, untagged
    case tag(String), format(String)

    case query(LibraryQuery)

    var libraryQuery: LibraryQuery {
        let condition: QueryCondition
        switch self {
        case .favorites: condition = .favorites
        case .recent: condition = .recent
        case .landscape: condition = .orientation(.landscape)
        case .portrait: condition = .orientation(.portrait)
        case .untagged: condition = .untagged
        case .tag(let value): condition = .tag(value)
        case .format(let value): condition = .format(value)
        case .query(let query): return query
        }
        return LibraryQuery(conditions: [condition])
    }

    func matches(_ item: LibraryItem, now: Date = Date(), recognizedText: @autoclosure () -> String = "") -> Bool {
        libraryQuery.matches(item, recognizedText: recognizedText(), now: now)
    }
}

enum LibraryFailure: LocalizedError {
    case invalidMedia(String)
    case database(String)
    case notReady

    var errorDescription: String? {
        switch self {
        case .invalidMedia(let name): return "Не удалось прочитать изображение или видео «\(name)»."
        case .database(let message): return "Ошибка хранилища библиотеки. \(message)"
        case .notReady: return "Хранилище библиотеки недоступно."
        }
    }
}
