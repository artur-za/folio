import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class PlatformPasteTests: XCTestCase {
    private func pixels(_ type: UTType, red: CGFloat) throws -> Data {
        let data = NSMutableData()
        let context = try XCTUnwrap(CGContext(data: nil, width: 48, height: 24, bitsPerComponent: 8,
                                              bytesPerRow: 48 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: 0.1, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 24))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @MainActor
    func testSearchAcceptsImageOnlyAndKeepsTextPasteNative() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let mixed = NSPasteboardItem()
        mixed.setData(try pixels(.png, red: 1), forType: .png)
        mixed.setString("Обычный текст", forType: .string)
        XCTAssertTrue(board.writeObjects([mixed]))
        XCTAssertFalse(PlatformPaste.offersImagesWithoutText(board))
        board.clearContents()
        board.setData(try pixels(.png, red: 0), forType: .png)
        XCTAssertTrue(PlatformPaste.offersImagesWithoutText(board))
        board.clearContents()
        board.setString("Только текст", forType: .string)
        XCTAssertFalse(PlatformPaste.offersImagesWithoutText(board))
    }

    @MainActor
    func testPastingBitmapRepresentationsImportsExactlyOneOriginal() async throws {
        let board = NSPasteboard.withUniqueName()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.register(defaults: ["analyzeImages": false])
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults)
        let folder = try XCTUnwrap(store.createFolder(name: "Буфер"))
        let png = try pixels(.png, red: 1)
        let tiff = try pixels(.tiff, red: 0)
        let item = NSPasteboardItem()
        item.setData(tiff, forType: .tiff)
        item.setData(png, forType: .png)
        XCTAssertTrue(board.writeObjects([item]))
        await PlatformPaste.importImages(from: board, into: folder, store: store)
        let original = try XCTUnwrap(store.items(in: folder).first)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(try Data(contentsOf: store.originalURL(for: original)), png)
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        await PlatformPaste.importImages(from: board, into: nil, store: store)
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(try Data(contentsOf: store.originalURL(for: store.items[0])), tiff)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testPastingFinderSelectionAddsEachFileToSelectedFolder() async throws {
        let board = NSPasteboard.withUniqueName()
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.register(defaults: ["analyzeImages": false])
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root, defaults: defaults)
        let folder = try XCTUnwrap(store.createFolder(name: "Finder"))
        let first = root.appending(component: "Один.png")
        let second = root.appending(component: "Два.jpg")
        try pixels(.png, red: 0.2).write(to: first)
        try pixels(.jpeg, red: 0.9).write(to: second)
        XCTAssertTrue(board.writeObjects([first as NSURL, second as NSURL]))
        await PlatformPaste.importImages(from: board, into: folder, store: store)
        XCTAssertEqual(Set(store.items(in: folder).map(\.filename)), Set([first.lastPathComponent, second.lastPathComponent]))
        XCTAssertNil(store.errorMessage)
    }
}
