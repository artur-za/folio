import AppKit
import SwiftUI
import ImageIO

extension Color {
    init(folioHex hex: String) {
        let value = Int(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0xaaa79f
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}

enum Palette {
    private static func adaptive(_ light: String, _ dark: String) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(folioHex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light))
        })
    }

    static let paper = adaptive("F9F8F5", "242423")
    static let bar = adaptive("F0EFEB", "2C2C2A")
    static let tile = adaptive("ECEBE6", "333331")
    static let ink = adaptive("242622", "F0EEE8")
    static let secondary = adaptive("64665F", "B5B5AA")
    static let edge = adaptive("DBDAD3", "41423E")
    static let accent = adaptive("B64A2A", "F29A79")
}

enum GalleryLayout: String, CaseIterable {
    case mosaic, grid, list
    var symbol: String {
        switch self { case .mosaic: "rectangle.3.group"; case .grid: "square.grid.2x2"; case .list: "list.bullet" }
    }
    var title: String {
        switch self { case .mosaic: "Мозаика"; case .grid: "Сетка"; case .list: "Список" }
    }
}

enum LibrarySort: String, CaseIterable {
    case newest, oldest, title, size
    var title: String {
        switch self { case .newest: "Сначала новые"; case .oldest: "Сначала старые"; case .title: "По названию"; case .size: "По размеру файла" }
    }
    func order(_ items: [LibraryItem]) -> [LibraryItem] {
        switch self {
        case .newest: return items
        case .oldest: return items.sorted { $0.addedAt < $1.addedAt }
        case .title: return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .size: return items.sorted { $0.fileSize > $1.fileSize }
        }
    }
}

enum ShelfFilter: String, CaseIterable {
    case all = "Все", folders = "Папки", smart = "Смарт-папки"
}

struct RoundButton: View {
    var symbol: String
    var label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium)).frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .help(label).accessibilityLabel(label)
    }
}

enum ArtworkCache {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    static func residentImage(_ url: URL, maxPixel: Int) -> NSImage? {
        images.object(forKey: "\(url.path):\(maxPixel)" as NSString)
    }

    static func cachedImage(_ url: URL, maxPixel: Int) -> NSImage? {
        if let cached = residentImage(url, maxPixel: maxPixel) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        images.setObject(image, forKey: "\(url.path):\(maxPixel)" as NSString, cost: cg.bytesPerRow * cg.height)
        return image
    }

    static func image(_ url: URL, maxPixel: Int) async -> NSImage? {
        let decode = Task.detached(priority: .userInitiated) {
            Task.isCancelled ? nil : cachedImage(url, maxPixel: maxPixel)
        }
        return await withTaskCancellationHandler { await decode.value } onCancel: { decode.cancel() }
    }
}

struct Artwork: View {
    let url: URL
    var maxPixel = 640
    var fit = false
    var fill = Palette.tile
    @State private var bitmap: NSImage?
    var body: some View {
        GeometryReader { geo in
            ZStack {
                fill
                if let bitmap {
                    Image(nsImage: bitmap).resizable().interpolation(.high)
                        .aspectRatio(contentMode: fit ? .fit : .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }.clipped()
        }
        .task(id: Request(url: url, maxPixel: maxPixel)) {
            if let cached = ArtworkCache.residentImage(url, maxPixel: maxPixel) {
                bitmap = cached
            } else {
                bitmap = nil
                let result = await ArtworkCache.image(url, maxPixel: maxPixel)
                if !Task.isCancelled { bitmap = result }
            }
        }
        .accessibilityHidden(true)
    }

    private struct Request: Equatable {
        let url: URL
        let maxPixel: Int
    }
}

func fileSizeLabel(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
