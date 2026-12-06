import Foundation

enum QueryOrientation: String, Codable, Hashable, CaseIterable {
    case portrait, landscape, square

    var title: String {
        switch self {
        case .portrait: "Вертикальные"
        case .landscape: "Горизонтальные"
        case .square: "Квадратные"
        }
    }

    func matches(_ item: LibraryItem) -> Bool {
        switch self {
        case .portrait: item.pixelHeight > item.pixelWidth
        case .landscape: item.pixelWidth > item.pixelHeight
        case .square: item.pixelWidth == item.pixelHeight
        }
    }
}

enum QueryCondition: Codable, Hashable {
    case orientation(QueryOrientation)
    case tag(String), format(String), sourceDomain(String), recognizedText(String), nearColor(String)
    case folder(UUID)
    case favorites, recent, untagged

    var title: String {
        switch self {
        case .orientation: "Ориентация"
        case .tag: "Тег"
        case .format: "Формат"
        case .sourceDomain: "Домен страницы"
        case .recognizedText: "Текст на изображении"
        case .nearColor: "Близкий цвет"
        case .folder: "В папке"
        case .favorites: "В избранном"
        case .recent: "Добавлено за 7 дней"
        case .untagged: "Без своих тегов"
        }
    }

    private static func domain(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = value.contains("://") ? value : "https://\(value)"
        guard let parts = URLComponents(string: url), let host = parts.host?.lowercased(),
              !host.isEmpty, !host.contains(where: \.isWhitespace) else { return nil }
        return host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    var isValid: Bool {
        switch self {
        case .tag(let value), .format(let value), .recognizedText(let value):
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .sourceDomain(let value): Self.domain(value)?.isEmpty == false
        case .nearColor(let value): QueryColor(value) != nil
        default: true
        }
    }

    var basicRule: SmartRule? {
        switch self {
        case .orientation(.portrait): .portrait
        case .orientation(.landscape): .landscape
        case .favorites: .favorites
        case .recent: .recent
        case .untagged: .untagged
        case .tag(let value): .tag(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .format(let value): .format(value.trimmingCharacters(in: .whitespacesAndNewlines))
        default: nil
        }
    }

    func matches(_ item: LibraryItem, now: Date, recognizedText: () -> String) -> Bool {
        switch self {
        case .orientation(let orientation): return orientation.matches(item)
        case .tag(let tag):
            let target = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            return item.searchableTags.contains { $0.localizedCaseInsensitiveCompare(target) == .orderedSame }
        case .format(let format):
            func normalized(_ input: String) -> String {
                let value = input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                return value == "JPG" ? "JPEG" : value
            }
            return normalized(item.format) == normalized(format) || normalized(item.displayFormat) == normalized(format)
        case .sourceDomain(let text):
            guard let domain = Self.domain(text), !domain.isEmpty,
                  let host = item.sourcePageURL?.host()?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
            return host == domain || host.hasSuffix(".\(domain)")
        case .recognizedText(let text):
            let recognized = recognizedText()
            return text.split(whereSeparator: \.isWhitespace).allSatisfy { recognized.localizedCaseInsensitiveContains($0) }
        case .nearColor(let hex):
            guard let reference = QueryColor(hex), let color = QueryColor(item.colorHex) else { return false }
            return reference.isNear(color)
        case .folder(let id): return item.folderIDs.contains(id)
        case .favorites: return item.isFavorite
        case .recent: return item.addedAt >= now.addingTimeInterval(-7 * 24 * 3600)
        case .untagged: return item.tags.isEmpty
        }
    }
}

struct LibraryQuery: Codable, Hashable {
    var text = ""
    var conditions: [QueryCondition] = []

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && conditions.isEmpty }
    var isValid: Bool { !isEmpty && conditions.allSatisfy(\.isValid) }

    var smartRule: SmartRule {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, conditions.count == 1,
           let basic = conditions[0].basicRule { return basic }
        return .query(self)
    }

    // Ordinary folder membership is stored directly on the item. For smart folders
    // embed a flat copy of their predicates, so a saved query never recurses into another.
    func scoped(to folder: LibraryFolder?) -> LibraryQuery {
        guard let folder else { return self }
        var result = folder.rule?.libraryQuery ?? LibraryQuery(conditions: [.folder(folder.id)])
        result.text = [result.text, text].filter { !$0.isEmpty }.joined(separator: " ")
        for condition in conditions where !result.conditions.contains(condition) { result.conditions.append(condition) }
        return result
    }

    func matches(_ item: LibraryItem, recognizedText: @autoclosure () -> String = "", now: Date = Date()) -> Bool {
        var cachedText: String?
        func ocr() -> String {
            if let cachedText { return cachedText }
            let value = recognizedText()
            cachedText = value
            return value
        }
        guard conditions.allSatisfy({ $0.matches(item, now: now, recognizedText: ocr) }) else { return false }
        let terms = text.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return true }
        var fields = [item.title, item.filename, item.notes, item.colorHex, item.format, item.aiMetadata?.summary ?? "",
                      item.sourcePageTitle ?? "", item.sourcePageURL?.absoluteString ?? "",
                      item.sourceImageURL?.absoluteString ?? ""] + item.searchableTags
        if let page = item.savedPage {
            fields += [page.siteName, page.canonicalURL?.absoluteString, item.displayFormat].compactMap { $0 }
        }
        return terms.allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(term) } || ocr().localizedCaseInsensitiveContains(term)
        }
    }
}

// Euclidean distance in OKLab compares perceptual differences, including
// lightness. Near-red swatches at either end of the hue wheel remain neighbors.
private struct QueryColor {
    let lightness: Double
    let a: Double
    let b: Double

    init?(_ hex: String) {
        var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if digits.hasPrefix("#") { digits.removeFirst() }
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6, let rgb = UInt32(digits, radix: 16) else { return nil }
        func linear(_ channel: UInt32) -> Double {
            let value = Double(channel & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let r = linear(rgb >> 16), g = linear(rgb >> 8), b = linear(rgb)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        self.b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    }

    func isNear(_ other: QueryColor) -> Bool {
        let dl = lightness - other.lightness, da = a - other.a, db = b - other.b
        return dl * dl + da * da + db * db <= 0.13 * 0.13
    }
}
