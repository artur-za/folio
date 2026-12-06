import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class VisualIndexTests: XCTestCase {
    private func defaults(analysis: Bool) -> UserDefaults {
        let suite = UserDefaults(suiteName: UUID().uuidString)!
        suite.register(defaults: ["analyzeImages": analysis])
        return suite
    }

    private func encode(_ image: CGImage, type: UTType = .png) throws -> Data {
        let data = NSMutableData()
        let out = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return data as Data
    }

    private func bilingualImage() throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1100, height: 320, bitsPerComponent: 8,
                                         bytesPerRow: 4400, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1100, height: 320))
        ctx.textMatrix = .identity
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue" as CFString, 70, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        for (text, y) in [("Весенняя коллекция", 210), ("Editorial collection", 75)] {
            ctx.textPosition = CGPoint(x: 50, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs)), ctx)
        }
        return try encode(XCTUnwrap(ctx.makeImage()))
    }

    @MainActor
    private func waitForIndex(_ store: LibraryStore, seconds: TimeInterval = 45) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while store.isVisualIndexing, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(store.isVisualIndexing, "Vision indexing timed out")
        XCTAssertNil(store.visualIndexError)
    }

    @MainActor
    func testRussianEnglishOCRBackfillsAndSurvivesRestartWithAnalysisDisabled() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Create the pre-index catalog directly, with a real managed original and no visual_index table.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ready = try await LibraryImporter().prepare(.bytes(bilingualImage(), "original.png"), root: root)
        let id = ready.item.id
        let legacy = try LibraryDatabase(url: root.appending(path: "Library.sqlite"))
        try legacy.put(ready.item)
        let rule = LibraryQuery(conditions: [.recognizedText("весенняя collection")]).smartRule
        let folder = LibraryFolder(id: UUID(), name: "Билингвальные", rule: rule)
        try legacy.put(folder)
        let migrated = LibraryStore(root: root, defaults: defaults(analysis: true))
        XCTAssertTrue(migrated.items(in: folder.id).isEmpty)
        try await waitForIndex(migrated)
        XCTAssertEqual(migrated.items(in: folder.id).map(\.id), [id])
        let text = migrated.recognizedText(for: id)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Весенняя"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("collection"), text)
        XCTAssertTrue(migrated.isVisualIndexReady(for: id))
        let reopened = LibraryStore(root: root, defaults: defaults(analysis: false))
        try await waitForIndex(reopened)
        XCTAssertEqual(reopened.recognizedText(for: id), text)
        XCTAssertTrue(reopened.isVisualIndexReady(for: id))
        XCTAssertEqual(reopened.items(in: folder.id).map(\.id), [id])
        reopened.removeItem(id)
        XCTAssertEqual(reopened.recognizedText(for: id), "")
        let afterRemoval = LibraryStore(root: root, defaults: defaults(analysis: false))
        try await waitForIndex(afterRemoval)
        XCTAssertFalse(afterRemoval.isVisualIndexReady(for: id))
    }

    @MainActor
    func testNewAndStarterItemsRankAResizedReferenceAheadOfUnrelatedArt() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults(analysis: true))
        await store.loadStarterIfNeeded()
        let original = try XCTUnwrap(store.items.first { $0.starterFile == "stair.jpg" })
        let unrelated = try XCTUnwrap(store.items.first { $0.starterFile == "agave.jpg" })
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(store.originalURL(for: original) as CFURL, nil))
        let resized = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 480
        ] as CFDictionary))
        await store.importData(try encode(resized), name: "Меньшая копия.png")
        let transformed = try XCTUnwrap(store.items.first { !$0.isStarter })
        let cropped = try XCTUnwrap(resized.cropping(to: CGRect(x: 12, y: 10, width: resized.width - 30, height: resized.height - 20)))
        await store.importData(try encode(cropped, type: .jpeg), name: "Кадрированная копия.jpg")
        let second = try XCTUnwrap(store.items.first { $0.filename == "Кадрированная копия.jpg" })
        try await waitForIndex(store)
        XCTAssertTrue(store.items.allSatisfy { store.isVisualIndexReady(for: $0.id) })
        let matches = await store.similarItems(to: original.id)
        XCTAssertEqual(Set(matches.prefix(2).map(\.id)), [transformed.id, second.id])
        XCTAssertFalse(matches.contains { $0.id == original.id })
        XCTAssertTrue(matches.contains { $0.id == unrelated.id })
        let reopened = LibraryStore(root: root, defaults: defaults(analysis: false))
        try await waitForIndex(reopened)
        let persisted = await reopened.similarItems(to: original.id, limit: 1)
        XCTAssertEqual(persisted.map(\.id), Array(matches.prefix(1).map(\.id)))
    }
}
