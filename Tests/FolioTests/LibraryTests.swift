import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class LibraryTests: XCTestCase {
    private func image(orientation: Int = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8,
                                              bytesPerRow: 96 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.9, green: 0.15, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test camera"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2025:09:17 12:00:00"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }

    private func preferences() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "Folio.Test.\(UUID().uuidString)")!
        defaults.register(defaults: ["analyzeImages": false])
        return defaults
    }

    @MainActor
    func testManagedOriginalSurvivesSourceRemovalAndRelaunch() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = preferences()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults)
        let folder = try XCTUnwrap(store.createFolder(name: "  Фотографии  "))
        let source = root.appending(component: "Снимок.jpg")
        let bytes = try image(orientation: 6)
        try bytes.write(to: source)
        await store.importFiles([source], into: folder)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(item.pixelWidth, 64)
        XCTAssertEqual(item.pixelHeight, 96)
        XCTAssertEqual(item.fileSize, Int64(bytes.count))
        XCTAssertEqual(item.filename, "Снимок.jpg")
        XCTAssertEqual(item.format, "JPEG")
        XCTAssertEqual(item.cameraModel, "Test camera")
        XCTAssertNotNil(item.capturedAt)
        XCTAssertEqual(store.items(in: folder), [item])
        let another = try XCTUnwrap(store.createFolder(name: "Подборка"))
        await store.importFiles([store.originalURL(for: item)], into: another)
        XCTAssertEqual(store.items(in: another).map(\.id), [item.id])
        XCTAssertEqual(store.items.count, 1)
        store.remove(item.id, from: another)
        XCTAssertGreaterThan(Int(item.colorHex.dropFirst().prefix(2), radix: 16) ?? 0, 190)
        let preview = try XCTUnwrap(CGImageSourceCreateWithURL(store.thumbnailURL(for: item) as CFURL, nil))
        let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(preview, 0, nil) as? [CFString: Any])
        XCTAssertEqual(p[kCGImagePropertyPixelWidth] as? Int, 64)
        try FileManager.default.removeItem(at: source)
        store.toggleFavorite(item.id)
        store.updateItem(item.id, title: "Обложка", tags: [" дизайн ", "Дизайн", ""], notes: "Моя заметка")
        let reopened = LibraryStore(root: root, defaults: defaults)
        let loaded = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(loaded.title, "Обложка")
        XCTAssertEqual(loaded.tags, ["дизайн"])
        XCTAssertTrue(loaded.isFavorite)
        XCTAssertEqual(loaded.notes, "Моя заметка")
        XCTAssertEqual(try Data(contentsOf: reopened.originalURL(for: loaded)), bytes)
        reopened.removeFolder(folder)
        XCTAssertEqual(reopened.items.count, 1)
        XCTAssertTrue(reopened.items[0].folderIDs.isEmpty)
        reopened.removeItem(item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.originalURL(for: loaded).path))
        XCTAssertTrue(LibraryStore(root: root, defaults: defaults).items.isEmpty)
    }

    @MainActor
    func testDuplicateDropsAndSmartFolders() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: preferences())
        let mood = try XCTUnwrap(store.createFolder(name: "Альбом", rule: .tag("Весна")))
        let folder = try XCTUnwrap(store.createFolder(name: "Проект"))
        let portrait = try XCTUnwrap(store.createFolder(name: "Портреты", rule: .portrait))
        let faves = try XCTUnwrap(store.folders.first(where: { $0.rule == .favorites })?.id)
        let bytes = try image()
        async let first: Void = store.importData(bytes, name: "Изображение.png", into: mood)
        async let second: Void = store.importData(bytes, name: "Другой файл.jpg", into: folder)
        _ = await (first, second)
        XCTAssertEqual(store.items.count, 1)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.format, "JPEG")
        XCTAssertEqual(store.items(in: mood).map(\.id), [item.id])
        XCTAssertEqual(store.items(in: folder).map(\.id), [item.id])
        store.add(item.id, to: faves)
        XCTAssertEqual(store.items(in: faves).map(\.id), [item.id])
        store.add(item.id, to: portrait)
        XCTAssertTrue(store.items(in: portrait).isEmpty)
        XCTAssertNotNil(store.errorMessage)
        store.updateFolder(portrait, name: "Альбомный", rule: .landscape)
        XCTAssertEqual(store.items(in: portrait).map(\.id), [item.id])
        store.remove(item.id, from: folder)
        XCTAssertTrue(store.items(in: folder).isEmpty)
        store.updateItem(item.id, title: "Мой снимок", tags: [], notes: "")
        XCTAssertTrue(store.items(in: mood).isEmpty)
        let objectFolders = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Objects").path)
        XCTAssertEqual(objectFolders.count, 1)
    }

    @MainActor
    func testMovingAnExistingCardChangesItsFolderAndKeepsOneOriginal() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = preferences()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults)
        let source = try XCTUnwrap(store.createFolder(name: "Исходная"))
        let destination = try XCTUnwrap(store.createFolder(name: "Новая"))
        let other = try XCTUnwrap(store.createFolder(name: "Подборка"))
        let smart = try XCTUnwrap(store.createFolder(name: "Проект", rule: .tag("Проект")))
        let bytes = try image()
        await store.importData(bytes, name: "Оригинал.jpg", into: source)
        let item = try XCTUnwrap(store.items.first)
        store.updateItem(item.id, title: item.title, tags: [], notes: "Моя заметка")
        store.add(item.id, to: other)

        store.move(item.id, from: source, to: destination)
        store.move(item.id, from: destination, to: destination)
        store.move(item.id, from: destination, to: smart)
        let reopened = LibraryStore(root: root, defaults: defaults)
        XCTAssertTrue(reopened.items(in: source).isEmpty)
        XCTAssertEqual(reopened.items(in: destination).map(\.id), [item.id])
        XCTAssertEqual(reopened.items(in: other).map(\.id), [item.id])
        XCTAssertEqual(reopened.items(in: smart).map(\.id), [item.id])
        XCTAssertEqual(reopened.items.map(\.id), [item.id])
        XCTAssertEqual(reopened.items.first?.notes, "Моя заметка")
        XCTAssertEqual(try Data(contentsOf: reopened.originalURL(for: item)), bytes)
        let objects = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Objects").path)
        XCTAssertEqual(objects, [item.id.uuidString])

        reopened.move(item.id, from: nil, to: source)
        XCTAssertEqual(reopened.items.first?.folderIDs, [source])
        XCTAssertEqual(reopened.items(in: smart).map(\.id), [item.id])
    }

    @MainActor
    func testRemovingStarterKeepsPersonalImportsAcrossLaunches() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = preferences()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults)
        await store.loadStarterIfNeeded()
        XCTAssertFalse(store.items.isEmpty)
        XCTAssertTrue(store.items.allSatisfy(\.isStarter))
        XCTAssertTrue(store.items.allSatisfy { FileManager.default.fileExists(atPath: store.originalURL(for: $0).path) })
        let first = store.items.map(\.id)
        let item = try XCTUnwrap(store.items.first)
        let collection = try XCTUnwrap(store.createFolder(name: "Моя подборка"))
        await store.importFiles([store.originalURL(for: item)], into: collection)
        XCTAssertEqual(store.items(in: collection).map(\.id), [item.id])
        XCTAssertEqual(store.items.map(\.id), first)
        let reopened = LibraryStore(root: root, defaults: defaults)
        await reopened.loadStarterIfNeeded()
        XCTAssertEqual(first, reopened.items.map(\.id))
        await reopened.importData(try image(), name: "Личный снимок.jpg")
        reopened.removeStarterItems()
        let personal = LibraryStore(root: root, defaults: defaults)
        await personal.loadStarterIfNeeded()
        XCTAssertEqual(personal.items.map(\.title), ["Личный снимок"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: personal.originalURL(for: try XCTUnwrap(personal.items.first)).path))
    }

    @MainActor
    func testInvalidImportLeavesNoItemOrBrokenOriginal() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: preferences())
        await store.importData(Data("plain text".utf8), name: "sample.png")
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(store.isImporting)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Objects").path)
        XCTAssertTrue(remaining.isEmpty)
    }
}
