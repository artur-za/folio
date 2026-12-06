import Foundation
import Observation

struct AISearchScope: Equatable {
    let query: LibraryQuery
    let folderID: UUID?
    let connectionRevision: Int
}

@MainActor @Observable
final class LibraryAISearch {
    enum Phase { case idle, loading, matches([UUID]), failed(String) }

    private(set) var phase: Phase = .idle
    private(set) var scope: AISearchScope?
    @ObservationIgnored private var request: Task<Void, Never>?

    func submit(_ scope: AISearchScope, store: LibraryStore, candidates: [LibraryItem]) {
        if case .loading = phase, self.scope == scope { return }
        reset()
        self.scope = scope
        guard !candidates.isEmpty else { phase = .matches([]); return }
        phase = .loading
        request = Task {
            do {
                let ids = try await store.searchAI(scope.query.text, in: candidates)
                guard !Task.isCancelled else { return }
                phase = .matches(ids)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
            }
            request = nil
        }
    }

    func reset() {
        request?.cancel()
        request = nil
        phase = .idle
        scope = nil
    }
}
