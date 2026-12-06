import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

private final class AIHTTPFixture: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, [String: Any])
    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func install(_ handler: @escaping Handler, id: String) {
        lock.withLock { handlers[id] = handler }
    }

    static func remove(_ id: String) {
        _ = lock.withLock { handlers.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let code = request.value(forHTTPHeaderField: "X-Fixture") ?? ""
            let handler = try XCTUnwrap(Self.lock.withLock { Self.handlers[code] })
            let (status, json) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: json))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class OpenAIClientTests: XCTestCase {
    private let fixtureKey = "folio-transport-test"
    private let terra = "gpt-6.1-terra"

    private func client(_ handler: @escaping AIHTTPFixture.Handler) -> OpenAIClient {
        let id = UUID().uuidString
        AIHTTPFixture.install(handler, id: id)
        addTeardownBlock { AIHTTPFixture.remove(id) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AIHTTPFixture.self]
        config.httpAdditionalHeaders = ["X-Fixture": id]
        return OpenAIClient(configuration: config)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    private func requestJSON(_ request: URLRequest) throws -> [String: Any] {
        if let data = request.httpBody { return try json(data) }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var result = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            result.append(bytes, count: count)
        }
        return try json(result)
    }
    private func response(_ payload: [String: Any]) throws -> (Int, [String: Any]) {
        let data = try JSONSerialization.data(withJSONObject: payload)
        return (200, ["status": "completed", "output": [
            ["type": "reasoning", "summary": []],
            ["type": "message", "content": [["type": "output_text", "text": String(decoding: data, as: UTF8.self)]]]
        ]])
    }

    func testModelsAndAuthorization() async throws {
        let api = client { [self] request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + fixtureKey)
            return (200, ["data": [["id": terra], ["id": "test-alt"], ["id": terra]]])
        }
        let models = try await api.models(key: fixtureKey)
        XCTAssertEqual(models, [terra, "test-alt"])
    }

    func testAnalysisSendsOnlyDownsampledJPEGAndDecodesStructuredRussianFields() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("private-name-\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: source) }
        let color = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 1800, height: 900, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let original = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, original, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Private camera owner"]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let api = client { [self] request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
            let body = try requestJSON(request)
            XCTAssertEqual(body["model"] as? String, terra)
            XCTAssertEqual(body["store"] as? Bool, false)
            let format = (body["text"] as? [String: Any])?["format"] as? [String: Any]
            XCTAssertEqual(format?["type"] as? String, "json_schema")
            XCTAssertEqual(format?["strict"] as? Bool, true)
            let content = try XCTUnwrap((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
            XCTAssertEqual(content.count, 2)
            let uri = try XCTUnwrap(content.last?["image_url"] as? String)
            let prefix = "data:image/jpeg;base64,"
            XCTAssertTrue(uri.hasPrefix(prefix))
            let bytes = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
            let image = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
            XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, 1024)
            XCTAssertEqual(info[kCGImagePropertyPixelHeight] as? Int, 512)
            let tiff = info[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            XCTAssertNil(tiff?[kCGImagePropertyTIFFArtist])
            XCTAssertFalse(String(describing: body).contains(source.lastPathComponent))
            return try response(["summary": " Геометрическая композиция. ", "tags": ["форма", "Форма", " " ,"плакат"]])
        }
        let result = try await api.analyze(preview: source, isVideo: false, model: terra, key: fixtureKey)
        XCTAssertEqual(result, AIMetadata(summary: "Геометрическая композиция.", tags: ["форма", "плакат"], model: terra))
    }

    func testSearchChecksAllBatchesRejectsInventedIDsAndMergesAbsoluteScores() async throws {
        let cards = (0..<50).map { AISearchCandidate(id: UUID(), text: "Карточка \($0)") }
        let api = client { [self] request in
            let body = try requestJSON(request)
            XCTAssertEqual(body["model"] as? String, terra)
            let content = try XCTUnwrap((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
            let input = try json(Data(try XCTUnwrap(content.first?["text"] as? String).utf8))
            XCTAssertEqual(input["query"] as? String, "тёплый интерьер")
            let group = try XCTUnwrap(input["cards"] as? [[String: Any]])
            if group.count == 48 {
                return try response(["matches": [["id": 3, "score": 70], ["id": 80, "score": 100],
                                                 ["id": 4, "score": 103], ["id": 1, "score": 3], ["id": 3, "score": 68]]])
            }
            XCTAssertEqual(group.count, 2)
            XCTAssertEqual(group.first?["text"] as? String, cards[48].text)
            return try response(["matches": [["id": 1, "score": 95]]])
        }
        let results = try await api.search(query: "тёплый интерьер", candidates: cards, model: terra, key: fixtureKey)
        XCTAssertEqual(results, [cards[49].id, cards[3].id])
    }

    func testCancellationPreventsTheNextSearchBatch() async {
        let reached = expectation(description: "First request")
        reached.assertForOverFulfill = true
        let gate = DispatchSemaphore(value: 0)
        let api = client { [self] _ in
            reached.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return try response(["matches": []])
        }
        let candidates = (0..<50).map { AISearchCandidate(id: UUID(), text: "Карточка " + String($0)) }
        let task = Task { try await api.search(query: "уютное кафе", candidates: candidates, model: terra, key: fixtureKey) }
        await fulfillment(of: [reached], timeout: 5)
        task.cancel()
        gate.signal()
        do {
            _ = try await task.value
            XCTFail("Cancelled search accepted")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testAuthQuotaRefusalsAndIncompleteResponsesDoNotBecomeEmptyResults() async {
        let cases: [(Int, [String: Any], OpenAIClientError)] = [
            (401, ["error": ["message": "echoed private material"]], .http(401)),
            (429, ["error": ["code": "insufficient_quota"]], .quota),
            (200, ["status": "completed", "output": [["type": "message", "content": [["type": "refusal","refusal": "test"]]]]], .refusal),
            (200, ["status": "incomplete", "output": []], .incomplete)
        ]
        for (status, body, expected) in cases {
            let api = client { _ in (status, body) }
            do {
                _ = try await api.search(query: "пример", candidates: [.init(id: UUID(), text: "пример")], model: terra, key: fixtureKey)
                XCTFail("Expected failure for \(status)")
            } catch {
                XCTAssertEqual(error as? OpenAIClientError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private material"))
            }
        }
    }
}
