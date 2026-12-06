import AppKit
import XCTest
@testable import Folio

final class SavedPageTests: XCTestCase {
    let mhtml = Data("MIME-Version: 1.0\r\nContent-Type: multipart/related; boundary=test\r\n\r\n--test\r\nContent-Type: text/html\r\n\r\n<p>Линогравюра</p>\r\n--test--".utf8)

    @MainActor
    func testScreenshotMetadataAndArchiveSurviveRestartAndRepeatedDelivery() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let inbox = root.appending(component: "PageCaptures")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.register(defaults: ["analyzeImages": false, "localImageIndex": false])
        let store = LibraryStore(root: root, defaults: defaults)
        let image = NSImage(size: .init(width: 48, height: 24), flipped: false) { rect in
            NSColor.systemPink.setFill(); rect.fill(); return true
        }
        let jpeg = try XCTUnwrap(NSBitmapImageRep(data: image.tiffRepresentation!)?.representation(using: .jpeg, properties: [:]))
        let exactURL = "https://studio.example/print?edition=2#detail"
        var message: [String: Any] = [
            "version": 1, "url": exactURL, "title": "Печатная графика", "siteName": "Мастерская",
            "description": "Серии линогравюр", "keywords": ["Референс", "референс", "  графика  "],
            "canonicalURL": "https://studio.example/print", "archive": mhtml.base64EncodedString(),
            "screenshot": "data:image/jpeg;base64," + jpeg.base64EncodedString()
        ]
        let id = UUID()
        let packet = PageCaptureBridge.fileURL(for: id, in: inbox)
        try JSONSerialization.data(withJSONObject: message).write(to: packet)
        try await store.importSavedPage(id, from: inbox)
        try await store.importSavedPage(id, from: inbox)
        let reopened = LibraryStore(root: root, defaults: defaults)
        XCTAssertEqual(reopened.items.count, 1)
        let item = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(item.displayFormat, "Сайт")
        XCTAssertEqual(item.title, "Печатная графика")
        XCTAssertEqual(item.sourcePageURL?.absoluteString, exactURL)
        XCTAssertEqual(item.savedPage?.canonicalURL?.absoluteString, "https://studio.example/print")
        XCTAssertEqual(item.tags, ["Референс", "графика"])
        XCTAssertTrue(LibraryQuery(text: "Мастерская линогравюр графика").matches(item))
        XCTAssertEqual(try Data(contentsOf: reopened.originalURL(for: item)), jpeg)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.pageArchiveURL(for: item))), mhtml)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reopened.thumbnailURL(for: item).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: packet.path))

        message["url"] = "https://other.example/"
        message["archive"] = nil
        let next = UUID()
        try JSONSerialization.data(withJSONObject: message).write(to: PageCaptureBridge.fileURL(for: next, in: inbox))
        try await reopened.importSavedPage(next, from: inbox)
        XCTAssertEqual(reopened.items.count, 2)
        XCTAssertNil(reopened.pageArchiveURL(for: reopened.items[0]))
    }

    func testPageRouteAcceptsOnlyAnInboxIdentifier() throws {
        let id = UUID()
        guard case .page(let parsed)? = PlatformWebCapture.Request(URL(string: "folio://save-page?id=" + id.uuidString)!) else {
            return XCTFail("Registered page route was rejected")
        }
        XCTAssertEqual(parsed, id)
        for value in ["folio://save-page?id=../x", "folio://save-page?id=" + id.uuidString + "&file=/tmp/demo",
                      "folio://save-page?path=/tmp/a", "folio://save-page/extra?id=" + id.uuidString] {
            XCTAssertNil(PlatformWebCapture.Request(URL(string: value)!))
        }
    }
}
