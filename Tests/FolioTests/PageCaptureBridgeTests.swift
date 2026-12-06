import AppKit
import CryptoKit
import XCTest
@testable import Folio

final class PageCaptureBridgeTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func frame(_ bytes: Data, declaredSize: UInt32? = nil) -> Data {
        var size = declaredSize ?? UInt32(bytes.count)
        return withUnsafeBytes(of: &size) { Data($0) } + bytes
    }

    private func receive(_ frame: Data, origin: String = PageCaptureBridge.origin,
                         open: (URL) throws -> Void) throws -> PageCaptureBridge.Reply {
        let file = root.appendingPathComponent("request")
        try frame.write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return PageCaptureBridge.receive(from: origin, input: input, directory: root.appendingPathComponent("queue"), open: open)
    }

    func testNativeMessageQueuesOriginalBytesBeforeOpeningIDAndRespondsInFramedJSON() throws {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 9,
                                                  bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try XCTUnwrap(image.representation(using: .jpeg, properties: [:]))
        let archive = Data("Content-Type: text/html\r\n\r\n<html>Folio</html>".utf8)
        let json = try JSONSerialization.data(withJSONObject: ["version": 1, "url": "https://example.test/one",
            "title": "Взгляд", "screenshot": "data:image/jpeg;base64," + jpeg.base64EncodedString(),
            "archive": archive.base64EncodedString()])
        var opens = 0
        let queue = root.appendingPathComponent("queue")
        let reply = try receive(frame(json)) { link in
            let parts = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "folio")
            XCTAssertEqual(parts.host, "save-page")
            XCTAssertEqual(parts.queryItems?.map(\.name), ["id"])
            let id = try XCTUnwrap(UUID(uuidString: parts.queryItems?.first?.value ?? ""))
            XCTAssertEqual(try Data(contentsOf: PageCaptureBridge.fileURL(for: id, in: queue)), json)
            opens += 1
        }
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(reply.archiveSaved, true)
        let output = Pipe()
        try PageCaptureBridge.writeReply(reply, to: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        let response = try XCTUnwrap(try output.fileHandleForReading.readToEnd())
        let body = response.dropFirst(4)
        XCTAssertEqual(response.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, UInt32(body.count))
        XCTAssertEqual((try JSONDecoder().decode(PageCaptureBridge.Reply.self, from: body)).archiveSaved, true)
        let failedLaunch = try receive(frame(json)) { _ in throw CocoaError(.executableNotLoadable) }
        XCTAssertFalse(failedLaunch.ok)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: queue.path).count, 2)
    }

    func testUntrustedOriginOversizeShortAndMalformedFramesNeverReachInbox() throws {
        for bytes in [Data([2, 0]), frame(Data(), declaredSize: UInt32(PageCaptureBridge.maxMessageBytes + 1)),
                      frame(Data([123]), declaredSize: 64), frame(Data([255, 254, 123, 0])),
                      frame(Data("{}".utf8))] {
            let result = try receive(bytes) { _ in XCTFail("Opened a rejected message") }
            XCTAssertFalse(result.ok)
            XCTAssertNotNil(result.error)
        }
        XCTAssertFalse(try receive(Data(), origin: "chrome-extension://other/") { _ in XCTFail() }.ok)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("queue").path))
    }

    func testRegistrationIsRestrictedToPackagedExtensionAndExistingProfiles() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ext = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appending(path: "BrowserExtension/manifest.json"))) as? [String: Any]
        let key = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(ext?["key"] as? String)))
        let letters = Array("abcdefghijklmnop")
        let id = SHA256.hash(data: key).prefix(16).flatMap { [letters[Int($0 >> 4)], letters[Int($0 & 15)]] }
        XCTAssertEqual(PageCaptureBridge.origin, "chrome-extension://" + String(id) + "/")
        let profiles = ["Arc/User Data", "Google/Chrome", "Microsoft Edge", "BraveSoftware/Brave-Browser", "Chromium", "Yandex/YandexBrowser"]
        for path in profiles.dropLast() { try fm.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true) }
        let exe = root.appending(path: "Папка с пробелами/Folio.app/Contents/MacOS/Folio")
        XCTAssertTrue(PageCaptureBridge.registerInstalledBrowsers(in: root, executable: exe).isEmpty)
        for path in profiles.dropLast() {
            let file = root.appending(path: path + "/NativeMessagingHosts/studio.folio.capture.json")
            let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(manifest["path"] as? String, exe.path)
            XCTAssertEqual(manifest["allowed_origins"] as? [String], [PageCaptureBridge.origin])
            XCTAssertEqual(manifest["type"] as? String, "stdio")
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "Yandex").path))
        let moved = root.appendingPathComponent("moved/Folio")
        XCTAssertTrue(PageCaptureBridge.registerInstalledBrowsers(in: root, executable: moved).isEmpty)
        let chrome = root.appending(path: "Google/Chrome/NativeMessagingHosts/studio.folio.capture.json")
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: chrome)) as? [String: Any])
        XCTAssertEqual(manifest["path"] as? String, moved.path)
    }
}
