import Foundation

struct AIMetadata: Codable, Hashable, Sendable {
    let summary: String
    let tags: [String]
    let model: String
}

struct AISearchCandidate: Sendable {
    let id: UUID
    let text: String
}

protocol FolioAIClient: Sendable {
    func models(key: String) async throws -> [String]
    func analyze(preview: URL, isVideo: Bool, model: String, key: String) async throws -> AIMetadata
    func search(query: String, candidates: [AISearchCandidate], model: String, key: String) async throws -> [UUID]
}
