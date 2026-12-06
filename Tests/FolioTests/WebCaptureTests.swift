import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class WebCaptureTests: XCTestCase {
    let page = URL(string: "https://studio.example/work/marble")!
    let image = URL(string: "https://cdn.example/photo.png?width=1280&v=2")!

    func testIntakeOnlyAcceptsExplicitRemoteImageAction() throws {
        var request = URLComponents(string: "folio://save-image")!
        request.queryItems = [URLQueryItem(name: "image", value: image.absoluteString),
                              URLQueryItem(name: "page", value: page.absoluteString),
                              URLQueryItem(name: "title", value: "Marble & Light + White")]
        let source = try XCTUnwrap(PlatformWebCapture.parse(request.url!))
        XCTAssertEqual(source.pageURL, page)
        XCTAssertEqual(source.imageURL, image)
        XCTAssertEqual(source.pageTitle, "Marble & Light + White")
        XCTAssertNil(PlatformWebCapture.parse(URL(string: "folio://open?image=https://example.com/a.png")!))
        XCTAssertNil(PlatformWebCapture.parse(URL(string: "folio://save-image?image=file:///etc/hosts")!))
        XCTAssertNil(PlatformWebCapture.parse(URL(string: "folio://save-image?image=https://name:password@example.com/a.png")!))
        let direct = WebSource(pageURL: image, imageURL: image, pageTitle: "photo.png")
        XCTAssertNil(direct.pageURL)
        XCTAssertNil(direct.pageTitle)
        XCTAssertEqual(direct.imageURL, image)
        let imageDocument = WebSource(pageURL: image)
        XCTAssertNil(imageDocument.pageURL)
        XCTAssertEqual(imageDocument.imageURL, image)
    }

    func testHTMLAndWebArchiveSeparatePageURLFromAssetAndLinkTarget() throws {
        let html = Data("<html><head><title>Marble Study</title></head><body><a href='https://shop.example/'><img src='../img/a.png?x=1&amp;y=2'></a></body></html>".utf8)
        let archive = try PropertyListSerialization.data(fromPropertyList: [
            "WebMainResource": ["WebResourceURL": page.absoluteString, "WebResourceMIMEType": "text/html", "WebResourceData": html]
        ], format: .binary, options: 0)
        let a = WebSource(browserPage: nil, html: nil, archive: archive, offeredURL: URL(string: "https://shop.example/"), offeredTitle: "Shop")
        XCTAssertEqual(a.pageURL, page)
        XCTAssertEqual(a.pageTitle, "Marble Study")
        XCTAssertEqual(a.imageURL?.absoluteString, "https://studio.example/img/a.png?x=1&y=2")
        let b = WebSource(browserPage: nil, html: nil, archive: nil, offeredURL: image, offeredTitle: "Unknown")
        XCTAssertEqual(b.imageURL, image)
        XCTAssertNil(b.pageURL)
        XCTAssertNil(b.pageTitle)
        XCTAssertEqual(WebSource(browserPage: nil, html: nil, archive: nil,
                                 offeredURL: URL(string: "https://shop.example/"), offeredTitle: "Shop"), WebSource())
    }

    @MainActor
    func testClipboardAndProviderEnrichOnePersistentItemWithoutInventingOrErasingASource() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.register(defaults: ["analyzeImages": false, "localImageIndex": false])
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let store = LibraryStore(root: root, defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let picture = NSImage(size: .init(width: 20, height: 12), flipped: false) { rect in
            NSColor.systemOrange.setFill(); rect.fill(); return true
        }
        let bytes = try XCTUnwrap(NSBitmapImageRep(data: picture.tiffRepresentation!)?.representation(using: .png, properties: [:]))
        board.setData(bytes, forType: .png)
        await PlatformPaste.importImages(from: board, into: nil, store: store)
        let first = try XCTUnwrap(store.items.first)
        XCTAssertNil(first.sourcePageURL)
        XCTAssertNil(first.sourceImageURL)
        board.clearContents()
        let pasted = NSPasteboardItem()
        pasted.setData(bytes, forType: .png)
        pasted.setString(page.absoluteString, forType: .init("org.chromium.source-url"))
        pasted.setString("<img src='\(image.absoluteString)'>", forType: .html)
        XCTAssertTrue(board.writeObjects([pasted]))
        await PlatformPaste.importImages(from: board, into: nil, store: store)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.sourcePageURL, page)
        XCTAssertEqual(store.items.first?.sourceImageURL, image)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .png, visibility: .all) { completion in completion(bytes, nil); return nil }
        let pageBytes = Data(page.absoluteString.utf8)
        let markup = Data("<title>Marble &amp; Light</title><img src='\(image.absoluteString)'>".utf8)
        provider.registerDataRepresentation(forTypeIdentifier: WebSource.chromiumPage, visibility: .all) { completion in
            completion(pageBytes, nil); return nil
        }
        provider.registerDataRepresentation(for: .html, visibility: .all) { completion in
            completion(markup, nil); return nil
        }
        try await PlatformDrop.deliver(provider, to: store, folderID: nil)
        await store.importData(bytes, name: "unattributed.png")
        let reloaded = LibraryStore(root: root, defaults: defaults)
        XCTAssertEqual(reloaded.items.count, 1)
        let item = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(item.id, first.id)
        XCTAssertEqual(item.sourcePageURL, page)
        XCTAssertEqual(item.sourceImageURL, image)
        XCTAssertEqual(item.sourcePageTitle, "Marble & Light")
    }
}
