import Foundation
import Observation

@MainActor @Observable
final class VisualIndexController {
    private(set) var revision = 0
    private(set) var isIndexing = false
    private(set) var error: String?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var removedDuringRestore = Set<UUID>()
    @ObservationIgnored private var working = false
    @ObservationIgnored private var results: [UUID: VisualIndexSummary] = [:]
    @ObservationIgnored private var queued = Set<UUID>()
    @ObservationIgnored private var jobs: [(UUID, URL)] = []
    @ObservationIgnored private let index: VisualIndex
    @ObservationIgnored private let defaults: UserDefaults

    init(database: URL, defaults: UserDefaults) {
        self.index = VisualIndex(url: database)
        self.defaults = defaults
    }

    private var enabled: Bool { defaults.object(forKey: "analyzeImages") as? Bool ?? true }

    func restore(then enqueueCurrentItems: @escaping @MainActor () -> Void) {
        isIndexing = true
        Task(priority: .utility) { [weak self, index] in
            do {
                let summaries = try await index.summaries()
                guard let self else { return }
                results = summaries
                for id in removedDuringRestore { results.removeValue(forKey: id) }
                removedDuringRestore.removeAll()
                ready = true
                isIndexing = false
                revision &+= 1
                enqueueCurrentItems()
            } catch {
                self?.error = error.localizedDescription
                self?.isIndexing = false
            }
        }
    }

    func text(for id: UUID) -> String {
        _ = revision
        return results[id]?.text ?? ""
    }

    func hasFeature(for id: UUID) -> Bool {
        _ = revision
        return results[id]?.hasFeature == true
    }

    func enqueue(_ items: [LibraryItem], originalURL: (LibraryItem) -> URL) {
        guard ready, enabled else { return }
        for item in items.reversed() where results[item.id]?.isComplete != true {
            if queued.insert(item.id).inserted { jobs.append((item.id, originalURL(item))) }
        }
        guard !working, !jobs.isEmpty else { return }
        working = true
        error = nil
        isIndexing = true
        Task(priority: .utility) { [weak self] in await self?.processQueue() }
    }

    private func processQueue() async {
        defer { working = false; isIndexing = false }
        while enabled, let (id, url) = jobs.popLast() {
            guard queued.contains(id) else { continue }
            do {
                let summary = try await index.index(id: id, url: url, previous: results[id])
                guard queued.remove(id) != nil else { continue }
                if let summary {
                    results[id] = summary
                    revision &+= 1
                }
            } catch {
                queued.remove(id)
                self.error = error.localizedDescription
            }
        }
    }

    func forget(_ ids: [UUID]) {
        if !ready { removedDuringRestore.formUnion(ids) }
        for id in ids { queued.remove(id); results.removeValue(forKey: id) }
        revision &+= 1
    }

    func nearest(to id: UUID, limit: Int) async -> [UUID] {
        do { return try await index.nearest(to: id, limit: limit) }
        catch is CancellationError { return [] }
        catch { self.error = error.localizedDescription; return [] }
    }
}
