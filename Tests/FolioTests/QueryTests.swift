import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class QueryTests: XCTestCase {
    private func reference() -> Folio.LibraryItem {
        var item = LibraryItem(id: UUID(), title: "Экран", filename: "screen.png", pixelWidth: 450, pixelHeight: 700,
                               addedAt: Date(), colorHex: "#C38D79", fileSize: 1234, format: "PNG")
        item.tags = ["Интерфейс"]
        item.autoTags = ["Экран телефона"]
        item.sourcePageTitle = "Store page"
        item.sourcePageURL = URL(string: "https://design.example.org/mobile")
        item.sourceImageURL = URL(string: "https://cdn.example.net/assets/tiles.png")
        return item
    }

    func testTextCanMatchDifferentFieldsAndEveryFilterMustPass() {
        let item = reference()
        let query = LibraryQuery(text: "store checkout tiles", conditions: [
            .orientation(.portrait), .format(" png "), .tag("интерфейс"), .sourceDomain("Example.Org"),
            .recognizedText("payment CHECKOUT"), .nearColor("#C88F77"), .tag("экран телефона")
        ])
        XCTAssertTrue(query.matches(item, recognizedText: "Checkout · secure payment"))
        XCTAssertFalse(query.matches(item, recognizedText: "checkout"))
        for condition in [QueryCondition.orientation(.square), .format("JPEG"), .sourceDomain("xample.org"),
                          .sourceDomain("cdn.example.net"), .nearColor("#2843EA"), .tag("логотип")] {
            var changed = query
            changed.conditions.append(condition)
            XCTAssertFalse(changed.matches(item, recognizedText: "Checkout payment"), "\(condition)")
        }
        XCTAssertFalse(LibraryQuery(conditions: [.nearColor("wrong")]).isValid)
        XCTAssertFalse(LibraryQuery(conditions: [.tag("  ")]).isValid)
        XCTAssertTrue(LibraryQuery(text: "   ").isEmpty)
    }

    func testLegacyRulesAndFlattenedFolderScope() throws {
        for (original, rule) in [(#"{"favorites":{}}"#, SmartRule.favorites),
                                 (#"{"tag":{"_0":"Идея"}}"#, .tag("Идея")),
                                 (#"{"format":{"_0":"JPEG"}}"#, .format("JPEG")),
                                 (#"{"landscape":{}}"#, .landscape)] {
            let decoded = try JSONDecoder().decode(SmartRule.self, from: Data(original.utf8))
            XCTAssertEqual(decoded, rule)
            XCTAssertEqual(decoded.libraryQuery.smartRule, rule)
        }

        let manual = LibraryFolder(id: UUID(), name: "Проект")
        let withinManual = LibraryQuery(text: "store", conditions: [.orientation(.portrait)]).scoped(to: manual)
        let smart = LibraryFolder(id: UUID(), name: "Экраны", rule: withinManual.smartRule)
        let nested = LibraryQuery(text: "checkout").scoped(to: smart)
        var item = reference()
        XCTAssertFalse(nested.matches(item, recognizedText: "Checkout"))
        item.folderIDs = [manual.id]
        XCTAssertTrue(nested.matches(item, recognizedText: "Checkout"))
        XCTAssertEqual(nested.conditions, [.folder(manual.id), .orientation(.portrait)])
        XCTAssertEqual(nested.text, "store checkout")
        XCTAssertEqual(try JSONDecoder().decode(SmartRule.self, from: JSONEncoder().encode(nested.smartRule)).libraryQuery, nested)
    }

    private func artwork(_ text: String, width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.textPosition = CGPoint(x: 32, y: height / 2)
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue" as CFString, 64, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        let bytes = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return bytes as Data
    }

    @MainActor
    func testSavedQueryPicksUpNewOCRAndRemainsLiveAfterRelaunch() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defaults.register(defaults: ["analyzeImages": true])
        let store = LibraryStore(root: root, defaults: defaults)
        let query = LibraryQuery(text: "Checkout", conditions: [.orientation(.portrait)])
        let id = try XCTUnwrap(store.createFolder(name: "Оплата", rule: query.smartRule))
        XCTAssertTrue(store.items(in: id).isEmpty)
        await store.importData(try artwork("Checkout", width: 540, height: 900), name: "one.png")
        await store.importData(try artwork("Checkout", width: 900, height: 540), name: "two.png")
        await store.importData(try artwork("Welcome", width: 540, height: 900), name: "three.png")
        func wait(_ library: LibraryStore) async throws {
            let deadline = Date().addingTimeInterval(60)
            while library.isVisualIndexing && Date() < deadline {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertFalse(library.isVisualIndexing)
            XCTAssertNil(library.visualIndexError)
        }
        try await wait(store)
        XCTAssertEqual(store.items(in: id).map(\.filename), ["one.png"])
        let reopened = LibraryStore(root: root, defaults: defaults)
        try await wait(reopened)
        XCTAssertEqual(reopened.items(in: id).map(\.filename), ["one.png"])
        await reopened.importData(try artwork("Checkout", width: 620, height: 1000), name: "four.png")
        try await wait(reopened)
        XCTAssertEqual(Set(reopened.items(in: id).map(\.filename)), ["one.png", "four.png"])
    }
}
