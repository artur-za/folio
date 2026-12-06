import XCTest
@testable import Folio

private actor ConnectionTestVault: AIKeyVault {
    var secret: String?
    var reads = 0
    func read() -> String? { reads += 1; return secret }
    func write(_ value: String) { secret = value }
    func remove() { secret = nil }
}

private struct ConnectionTestClient: FolioAIClient {
    func models(key: String) async throws -> [String] {
        guard key != "test-denied" else { throw URLError(.userAuthenticationRequired) }
        return ["fixture-model", "fixture-vision"]
    }

    func analyze(preview: URL, isVideo: Bool, model: String, key: String) async throws -> AIMetadata {
        throw URLError(.unsupportedURL)
    }

    func search(query: String, candidates: [AISearchCandidate], model: String, key: String) async throws -> [UUID] {
        throw URLError(.unsupportedURL)
    }
}

final class AIConnectionTests: XCTestCase {
    @MainActor func testPersistsSuccessfulConnectionAndReadsSecretLazily() async throws {
        let suite = "test.folio.ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = ConnectionTestVault()
        func launch() -> AIConnection { AIConnection(defaults: defaults, client: ConnectionTestClient(), vault: vault) }
        let connection = launch()
        XCTAssertFalse(connection.isConfigured)
        try await connection.connect(key: "test-key", model: "fixture-model")
        let reloaded = launch()
        XCTAssertTrue(reloaded.isConfigured)
        XCTAssertEqual(reloaded.model, "fixture-model")
        XCTAssertEqual(reloaded.connectionRevision, connection.connectionRevision)
        let before = await vault.reads
        XCTAssertEqual(before, 0)
        let first = try await reloaded.credentials()
        let second = try await reloaded.credentials()
        XCTAssertTrue(first.key == "test-key" && first.key == second.key)
        let after = await vault.reads
        XCTAssertEqual(after, 1)
        let configuration = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertFalse(configuration.values.contains { ($0 as? String) == "test-key" })
        try await reloaded.disconnect()
        XCTAssertFalse(launch().isConfigured)
        let deleted = await vault.secret == nil
        XCTAssertTrue(deleted)
    }

    @MainActor func testRejectedReplacementKeepsPreviouslyWorkingCredentials() async throws {
        let suite = "test.folio.ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = ConnectionTestVault()
        let connection = AIConnection(defaults: defaults, client: ConnectionTestClient(), vault: vault)
        var changes = 0
        connection.onConfigurationChange = { changes += 1 }
        try await connection.connect(key: "test-initial", model: "fixture-model")
        let revision = connection.connectionRevision
        for (key, model) in [("test-denied", "fixture-model"), ("test-different", "missing-model")] {
            do {
                try await connection.connect(key: key, model: model)
                XCTFail("Unverified replacement was saved")
            } catch {
                if case ConnectionError.unavailableModel(let choices) = error { XCTAssertTrue(choices.contains("fixture-vision")) }
            }
        }
        XCTAssertEqual(connection.connectionRevision, revision)
        XCTAssertEqual(changes, 1)
        let oldKeySurvived = await vault.secret == "test-initial"
        XCTAssertTrue(oldKeySurvived)
        try await connection.connect(key: "test-different", model: "fixture-vision")
        let updated = try await connection.credentials()
        XCTAssertTrue(updated.key == "test-different")
        XCTAssertEqual(updated.model, "fixture-vision")
        XCTAssertEqual(changes, 2)
    }
}
