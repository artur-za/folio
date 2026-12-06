import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum LibraryInput {
    case file(URL)
    case bytes(Data, String)
    case page(id: UUID, packet: URL)
}

struct PreparedLibraryItem {
    let item: LibraryItem
    let directory: URL
}

/// File I/O, downsampling and pixel sampling run outside the view's actor.
actor LibraryImporter {
    func prepare(_ input: LibraryInput, root: URL) async throws -> PreparedLibraryItem {
        let id = UUID()
        let directory = root.appending(path: "Objects/\(id.uuidString)", directoryHint: .isDirectory)
        let originalDirectory = directory.appending(path: "Original", directoryHint: .isDirectory)
        let temporary = directory.appending(path: "input")
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: originalDirectory, withIntermediateDirectories: true)
            let proposedName: String
            var pageCapture: SavedPagePayload?
            switch input {
            case .file(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                proposedName = url.lastPathComponent
                let source = url.resolvingSymlinksInPath()
                guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw LibraryFailure.invalidMedia(proposedName)
                }
                try manager.copyItem(at: source, to: temporary)
            case .bytes(let data, let name):
                proposedName = URL(fileURLWithPath: name).lastPathComponent
                try data.write(to: temporary)
            case .page(_, let packet):
                let page = try SavedPagePayload.read(from: packet)
                proposedName = (page.url.host ?? "Страница") + ".jpg"
                try page.screenshot.write(to: temporary)
                try page.archive?.write(to: directory.appending(component: SavedPageInfo.archiveFilename))
                pageCapture = page
            }

            let media: MediaPreview
            let stagedURL: URL
            if let source = CGImageSourceCreateWithURL(temporary as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let typeID = CGImageSourceGetType(source), let type = UTType(typeID as String), type.conforms(to: .image) {
                stagedURL = temporary
                media = try Self.imagePreview(source, type: type, name: proposedName)
            } else if let type = try Self.movieType(for: proposedName, at: temporary) {
                // AVFoundation also consults the extension when selecting its decoder.
                stagedURL = temporary.appendingPathExtension(type.preferredFilenameExtension ?? "mov")
                try manager.moveItem(at: temporary, to: stagedURL)
                media = try await Self.moviePreview(at: stagedURL, type: type, name: proposedName)
            } else {
                throw LibraryFailure.invalidMedia(proposedName)
            }
            let filename = Self.filename(proposedName, detected: media.type)
            let original = originalDirectory.appending(component: filename)
            try manager.moveItem(at: stagedURL, to: original)
            let alpha = media.duration == nil && [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(media.thumbnail.alphaInfo)
            let preview = alpha ? "Preview.png" : "Preview.jpg"
            let previewType = alpha ? UTType.png : .jpeg
            guard let dest = CGImageDestinationCreateWithURL(directory.appending(path: preview) as CFURL, previewType.identifier as CFString, 1, nil) else {
                throw LibraryFailure.invalidMedia(proposedName)
            }
            CGImageDestinationAddImage(dest, media.thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw LibraryFailure.invalidMedia(proposedName) }
            let size = (try manager.attributesOfItem(atPath: original.path)[.size] as? NSNumber)?.int64Value ?? 0
            let ext = (media.type.preferredFilenameExtension ?? original.pathExtension).uppercased()
            var item = LibraryItem(id: id, title: original.deletingPathExtension().lastPathComponent,
                                   filename: filename, pixelWidth: media.width, pixelHeight: media.height,
                                   addedAt: Date(), colorHex: Self.dominantColor(of: media.thumbnail), fileSize: size,
                                   format: ext == "JPG" ? "JPEG" : ext)
            item.cameraModel = media.camera
            item.capturedAt = media.capturedAt
            item.duration = media.duration
            if case .page(let captureID, _) = input, let page = pageCapture {
                item.title = page.title
                item.sourcePageTitle = page.title
                item.sourcePageURL = page.url
                item.notes = page.description
                item.tags = page.keywords
                item.savedPage = page.info
                // Two URLs can produce identical screenshots. Deduplicate deliveries of this capture only.
                item.contentHash = "page:" + captureID.uuidString
            } else {
                item.contentHash = try Self.hash(original)
            }
            item.previewFile = preview
            return PreparedLibraryItem(item: item, directory: directory)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    private struct MediaPreview {
        let type: UTType
        let thumbnail: CGImage
        let width: Int
        let height: Int
        var duration: TimeInterval?
        var camera: String?
        var capturedAt: Date?
    }

    private static func imagePreview(_ source: CGImageSource, type: UTType, name: String) throws -> MediaPreview {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 720
              ] as CFDictionary) else { throw LibraryFailure.invalidMedia(name) }
        let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        var result = MediaPreview(type: type, thumbnail: thumbnail, width: rotated ? height : width, height: rotated ? width : height)
        result.camera = tiff?[kCGImagePropertyTIFFModel] as? String
        if let value = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
            result.capturedAt = parser.date(from: value)
        }
        return result
    }

    private static func movieType(for name: String, at url: URL) throws -> UTType? {
        if let declared = UTType(filenameExtension: (name as NSString).pathExtension), declared.conforms(to: .movie) {
            return declared
        }
        // Some pasteboards supply public.movie bytes without a filename. Avoid guessing
        // for other ISO media (HEIF, AVIF or M4A can have the same box layout).
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        guard let header = try reader.read(upToCount: 12), header.count == 12,
              String(decoding: header[4..<8], as: UTF8.self) == "ftyp" else { return nil }
        switch String(decoding: header[8..<12], as: UTF8.self) {
        case "qt  ": return .quickTimeMovie
        case "isom", "iso2", "mp41", "mp42", "avc1", "M4V ": return .mpeg4Movie
        default: return nil
        }
    }

    private static func moviePreview(at url: URL, type: UTType, name: String) async throws -> MediaPreview {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable), let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw LibraryFailure.invalidMedia(name)
        }
        let duration = try await asset.load(.duration).seconds
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        guard duration.isFinite, duration > 0, bounds.width > 0, bounds.height > 0 else {
            throw LibraryFailure.invalidMedia(name)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        let time = CMTime(seconds: min(1, duration / 10), preferredTimescale: 600)
        let (thumbnail, _) = try await generator.image(at: time)
        return MediaPreview(type: type, thumbnail: thumbnail, width: Int(bounds.width.rounded()),
                            height: Int(bounds.height.rounded()), duration: duration)
    }

    private static func filename(_ name: String, detected type: UTType) -> String {
        let clean = name.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let path = clean as NSString
        let stem = path.deletingPathExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let extensionMatches = UTType(filenameExtension: path.pathExtension)?.conforms(to: type) == true
        let ext = extensionMatches ? path.pathExtension : (type.preferredFilenameExtension ?? "image")
        // Keep the extension when Finder's 255-byte filename limit is reached.
        let limit = 254 - ext.utf8.count
        var base = ""
        for character in (stem.isEmpty ? "Изображение" : stem) {
            guard base.utf8.count + String(character).utf8.count <= limit else { break }
            base.append(character)
        }
        return base + "." + ext
    }

    private static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var state = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { state.update(data: chunk) }
        return state.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func dominantColor(of image: CGImage) -> String {
        let side = 32
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        return rgba.withUnsafeMutableBytes { pixels in
            guard let ctx = CGContext(data: pixels.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return "#808080" }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var bins: [Int: (n: Int, r: Int, g: Int, b: Int)] = [:]
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let alpha = Int(pixels[i + 3])
                guard alpha > 125 else { continue }
                let r = min(255, Int(pixels[i]) * 255 / alpha)
                let g = min(255, Int(pixels[i + 1]) * 255 / alpha)
                let b = min(255, Int(pixels[i + 2]) * 255 / alpha)
                let key = ((r >> 5) << 6) | ((g >> 5) << 3) | (b >> 5)
                let v = bins[key, default: (0, 0, 0, 0)]
                bins[key] = (v.n + 1, v.r + r, v.g + g, v.b + b)
            }
            guard let v = bins.max(by: { ($0.value.n, $0.key) < ($1.value.n, $1.key) })?.value else { return "#808080" }
            return String(format: "#%02X%02X%02X", v.r / v.n, v.g / v.n, v.b / v.n)
        }
    }

    nonisolated static func classify(_ preview: URL) async -> [String]? {
        await Task.detached(priority: .utility) {
            let request = VNClassifyImageRequest()
            do {
                try VNImageRequestHandler(url: preview).perform([request])
                let labels = (request.results ?? []).filter { $0.confidence >= 0.35 }.prefix(5).map {
                    $0.identifier.replacingOccurrences(of: "_", with: " ")
                }
                let translations = ["screenshot": "скриншот", "document": "документ", "poster": "плакат",
                                    "architecture": "архитектура", "building": "здание", "plant": "растение",
                                    "landscape": "пейзаж", "furniture": "мебель", "flower": "цветок",
                                    "illustration": "иллюстрация", "tree": "дерево", "art": "искусство"]
                return labels.compactMap { translations[$0] } + labels
            } catch { return nil }
        }.value
    }
}
