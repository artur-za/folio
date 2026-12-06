import AppKit
import XCTest
@testable import Folio

private actor TestKeyVault: AIKeyVault {
    var key: String?
    func read() -> String? { key }
    func write(_ value: String) { key = value }
    func remove() { key = nil }
}

private actor EnrichmentClient: FolioAIClient {
    var uploads: [URL] = []
    var candidates: [AISearchCandidate] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var hold = false
    private var fail = false

    func holdNext() { hold = true }
    func failNext() { fail = true }
    func release() { gate?.resume(); gate = nil }
    func models(key: String) -> [String] { ["fixture-model", "second-fixture"] }

    func analyze(preview: URL, isVideo: Bool, model: String, key: String) async throws -> AIMetadata {
        uploads.append(preview)
        if fail { fail = false; throw URLError(.timedOut) }
        if hold {
            hold = false
            // Deliberately return an answer even if the request was cancelled while in flight.
            await withCheckedContinuation { gate = $0 }
        }
        return AIMetadata(summary: "Кресло в рассеянном свете", tags: ["Интерьер", "Дерево"], model: model)
    }

    func search(query: String, candidates: [AISearchCandidate], model: String, key: String) -> [UUID] {
        self.candidates = candidates
        return candidates.filter { $0.text.contains("рассеянном") }.map(\.id)
    }
}

final class AIEnrichmentTests: XCTestCase {
    @MainActor private final class Library {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let vault = TestKeyVault()
        let client = EnrichmentClient()
        init() { defaults.register(defaults: ["analyzeImages": false]) }
        deinit { try? FileManager.default.removeItem(at: root) }
        func open() -> LibraryStore {
            let connection = AIConnection(defaults: defaults, client: client, vault: vault)
            return LibraryStore(root: root, defaults: defaults, aiClient: client, aiConnection: connection)
        }
    }

    @MainActor private func image(_ color: NSColor) throws -> Data {
        let picture = NSImage(size: .init(width: 40, height: 33), flipped: false) { rect in
            color.setFill(); rect.fill(); return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(picture.tiffRepresentation)))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    @MainActor private func wait(for condition: () async -> Bool) async throws {
        for _ in 0..<240 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Ожидаемое состояние очереди не наступило")
    }

    @MainActor func testManualEnrichmentKeepsConcurrentEditsAndSearchesAfterRestart() async throws {
        let library = Library()
        let store = library.open()
        try await store.aiConnection.connect(key: "integration-fixture", model: "fixture-model")
        let bytes = try image(.red)
        await store.importData(bytes, name: "reference.png")
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(store.aiPendingCount, 0)
        let uploadsBefore = await library.client.uploads
        XCTAssertTrue(uploadsBefore.isEmpty)
        await library.client.holdNext()
        store.analyzeAI(item.id)
        store.analyzeAI(item.id)
        try await wait { await library.client.uploads.count == 1 }
        XCTAssertEqual(store.aiPendingCount, 1)
        store.updateItem(item.id, title: "Моя карточка", tags: ["проект"], notes: "PRIVATE-NOTE")
        store.toggleFavorite(item.id)
        await library.client.release()
        try await wait { store.aiPendingCount == 0 }
        XCTAssertNil(store.aiAnalysisError)
        let reopened = library.open()
        let loaded = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(loaded.title, "Моя карточка")
        XCTAssertTrue(loaded.isFavorite)
        XCTAssertEqual(loaded.notes, "PRIVATE-NOTE")
        XCTAssertEqual(loaded.tags, ["проект"])
        XCTAssertNil(loaded.aiRequest)
        XCTAssertEqual(loaded.aiMetadata?.model, "fixture-model")
        XCTAssertTrue(LibraryQuery(text: "рассеянном", conditions: [.tag("дерево")]).matches(loaded))
        let found = try await reopened.searchAI("интерьер с мягким светом", in: [loaded])
        XCTAssertEqual(found, [loaded.id])
        let description = await library.client.candidates.first?.text
        XCTAssertTrue(description?.contains("PRIVATE-NOTE") == false)
        XCTAssertTrue(description?.contains("Моя карточка") == true)
        XCTAssertTrue(description?.contains("Интерьер") == true)
        let uploads = await library.client.uploads
        XCTAssertEqual(uploads, [reopened.thumbnailURL(for: loaded)])
        XCTAssertNotEqual(uploads.first, reopened.originalURL(for: loaded))
    }

    @MainActor func testOnlyNewImportsAreSentAndDisconnectDiscardsLateAnswer() async throws {
        let library = Library()
        let store = library.open()
        try await store.aiConnection.connect(key: "integration-fixture", model: "fixture-model")
        await store.importData(try image(.red), name: "first.png")
        store.aiAutoAnalyze = true
        let blue = try image(.blue)
        await library.client.holdNext()
        await store.importData(blue, name: "second.png")
        await store.importData(blue, name: "duplicate.png")
        try await wait { await library.client.uploads.count == 1 }
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.aiPendingCount, 1)
        XCTAssertEqual(store.aiAnalyzingID, store.items.first?.id)
        try await store.aiConnection.disconnect()
        XCTAssertEqual(store.aiPendingCount, 0)
        await library.client.release()
        await Task.yield()
        let reopened = library.open()
        XCTAssertTrue(reopened.items.allSatisfy { $0.aiMetadata == nil && $0.aiRequest == nil })
        let uploads = await library.client.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    @MainActor func testResumingOneFailedCardDoesNotUploadTheRestOfTheLibrary() async throws {
        let library = Library()
        let store = library.open()
        try await store.aiConnection.connect(key: "integration-fixture", model: "fixture-model")
        await store.importData(try image(.orange), name: "private.png")
        await store.importData(try image(.blue), name: "selected.png")
        let selected = try XCTUnwrap(store.items.first)
        await library.client.failNext()
        store.analyzeAI(selected.id)
        try await wait { store.aiAnalysisError != nil }
        store.resumePendingAI()
        try await wait { store.aiPendingCount == 0 }
        let sent = await library.client.uploads
        XCTAssertEqual(sent, [store.thumbnailURL(for: selected), store.thumbnailURL(for: selected)])
        XCTAssertNil(store.items.first(where: { $0.id != selected.id })?.aiMetadata)
    }

    @MainActor func testFailedBatchPausesAcrossLaunchAndRetriesOnlyMissingItems() async throws {
        let library = Library()
        let store = library.open()
        try await store.aiConnection.connect(key: "integration-fixture", model: "fixture-model")
        await store.importData(try image(.orange), name: "first.png")
        await store.importData(try image(.blue), name: "second.png")
        await library.client.failNext()
        store.analyzeMissingAI()
        try await wait { store.aiAnalysisError != nil }
        XCTAssertEqual(store.aiPendingCount, 2)
        let reopened = library.open()
        XCTAssertNotNil(reopened.aiAnalysisError)
        XCTAssertEqual(reopened.aiPendingCount, 2)
        reopened.analyzeMissingAI()
        try await wait { reopened.aiPendingCount == 0 }
        reopened.analyzeMissingAI()
        XCTAssertEqual(reopened.aiPendingCount, 0)
        let uploads = await library.client.uploads
        XCTAssertEqual(uploads.count, 3)
        XCTAssertTrue(reopened.items.allSatisfy { $0.aiMetadata?.model == "fixture-model" })
    }

    @MainActor func testInterruptedJobsResumeOnlyForTheAuthorizedConnection() async throws {
        let library = Library()
        let store = library.open()
        try await store.aiConnection.connect(key: "integration-fixture", model: "fixture-model")
        await store.importData(try image(.cyan), name: "allowed.png")
        await store.importData(try image(.green), name: "previous-account.png")
        let database = try LibraryDatabase(url: library.root.appending(component: "Library.sqlite"))
        for var item in store.items {
            let revision = store.aiConnection.connectionRevision - (item.filename == "allowed.png" ? 0 : 1)
            item.aiRequest = AIAnalysisRequest(model: "fixture-model", connectionRevision: revision, automatic: false)
            try database.put(item)
        }
        let reopened = library.open()
        try await wait { reopened.aiPendingCount == 0 }
        let allowed = try XCTUnwrap(reopened.items.first { $0.filename == "allowed.png" })
        let foreign = try XCTUnwrap(reopened.items.first { $0.filename == "previous-account.png" })
        let uploads = await library.client.uploads
        XCTAssertEqual(uploads, [reopened.thumbnailURL(for: allowed)])
        XCTAssertNotNil(allowed.aiMetadata)
        XCTAssertNil(foreign.aiMetadata)
        XCTAssertNil(foreign.aiRequest)
    }
}
