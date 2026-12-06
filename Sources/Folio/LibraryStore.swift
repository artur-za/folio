import Foundation
import Observation

@MainActor @Observable
final class LibraryStore {
    private(set) var items: [LibraryItem] = []
    private(set) var folders: [LibraryFolder] = []
    var errorMessage: String?
    var isImporting: Bool { activeImports > 0 }

    var visualIndexRevision: Int { visualIndex.revision }
    var isVisualIndexing: Bool { visualIndex.isIndexing }
    var visualIndexError: String? { visualIndex.error }

    let root: URL
    let aiConnection: AIConnection
    private(set) var aiAnalyzingID: UUID?
    private(set) var aiPendingCount = 0
    private(set) var aiAnalysisError: String?
    var aiAutoAnalyze: Bool {
        didSet {
            defaults.set(aiAutoAnalyze, forKey: "aiAutoAnalyze")
            if !aiAutoAnalyze { updateAIRequests { $0.aiRequest?.automatic == true ? nil : $0.aiRequest } }
        }
    }
    @ObservationIgnored private let aiClient: any FolioAIClient
    @ObservationIgnored private var aiQueue: [UUID] = []
    @ObservationIgnored private var aiTask: Task<Void, Never>?
    @ObservationIgnored private let visualIndex: VisualIndexController
    private var activeImports = 0
    @ObservationIgnored private var db: LibraryDatabase?
    @ObservationIgnored private let importer = LibraryImporter()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var hashIndex: [String: UUID] = [:]
    @ObservationIgnored private var analysisQueue: [UUID] = []
    @ObservationIgnored private var analyzing = false

    init(root: URL? = nil, defaults: UserDefaults = .standard, aiClient: any FolioAIClient = OpenAIClient(),
         aiConnection: AIConnection? = nil) {
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "Folio", directoryHint: .isDirectory)
        self.defaults = defaults
        self.aiClient = aiClient
        self.aiConnection = aiConnection ?? AIConnection(defaults: defaults, client: aiClient)
        self.aiAutoAnalyze = defaults.bool(forKey: "aiAutoAnalyze")
        self.visualIndex = VisualIndexController(database: self.root.appending(path: "Library.sqlite"), defaults: defaults)
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
            let database = try LibraryDatabase(url: self.root.appending(path: "Library.sqlite"))
            if try !database.hasFlag("initialized") {
                try database.transaction {
                    try database.put(LibraryFolder(id: UUID(), name: "Недавние", rule: .recent))
                    try database.put(LibraryFolder(id: UUID(), name: "Избранное", rule: .favorites))
                    try database.put(LibraryFolder(id: UUID(), name: "Скриншоты", rule: .tag("скриншот")))
                    try database.put(LibraryFolder(id: UUID(), name: "Вертикальные", rule: .portrait))
                    try database.setFlag("initialized")
                }
            }
            items = try database.allItems()
            folders = try database.allFolders()
            for item in items { if let hash = item.contentHash { hashIndex[hash] = item.id } }
            db = database
            visualIndex.restore { [weak self] in
                guard let self else { return }
                self.visualIndex.enqueue(self.items, originalURL: self.visualAnalysisURL)
            }
            resumeImageAnalysis()
            self.aiConnection.onConfigurationChange = { [weak self] in self?.cancelAIAnalysis() }
            restoreAIRequests()
        } catch { errorMessage = error.localizedDescription }
    }

    private var analysisEnabled: Bool { defaults.object(forKey: "analyzeImages") as? Bool ?? true }

    private var starterDirectory: URL? {
        Bundle.main.url(forResource: "Starter", withExtension: nil) ??
            Bundle.module.url(forResource: "Starter", withExtension: nil)
    }

    func originalURL(for item: LibraryItem) -> URL {
        if let file = item.starterFile, let starterDirectory { return starterDirectory.appending(component: file) }
        return objectDirectory(item.id).appending(path: "Original").appending(component: item.filename)
    }

    func thumbnailURL(for item: LibraryItem) -> URL {
        if item.isStarter { return originalURL(for: item) }
        return objectDirectory(item.id).appending(component: item.previewFile)
    }

    func pageArchiveURL(for item: LibraryItem) -> URL? {
        guard item.savedPage?.hasArchive == true else { return nil }
        return objectDirectory(item.id).appending(component: SavedPageInfo.archiveFilename)
    }

    private func visualAnalysisURL(for item: LibraryItem) -> URL {
        item.isVideo ? thumbnailURL(for: item) : originalURL(for: item)
    }

    private func objectDirectory(_ id: UUID) -> URL {
        root.appending(path: "Objects/\(id.uuidString)", directoryHint: .isDirectory)
    }

    func recognizedText(for id: UUID) -> String { visualIndex.text(for: id) }

    func isVisualIndexReady(for id: UUID) -> Bool { visualIndex.hasFeature(for: id) }

    func similarItems(to id: UUID, limit: Int = 24) async -> [LibraryItem] {
        let ids = await visualIndex.nearest(to: id, limit: limit)
        guard !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        let matches = Dictionary(uniqueKeysWithValues: items.filter { wanted.contains($0.id) }.map { ($0.id, $0) })
        return ids.compactMap { matches[$0] }
    }

    func items(in folderID: UUID?) -> [LibraryItem] {
        guard let folderID else { return items }
        guard let folder = folders.first(where: { $0.id == folderID }) else { return [] }
        if let rule = folder.rule {
            let now = Date()
            return items.filter { rule.matches($0, now: now, recognizedText: recognizedText(for: $0.id)) }
        }
        return items.filter { $0.folderIDs.contains(folderID) }
    }

    @discardableResult
    func createFolder(name: String, rule: SmartRule? = nil, tintHex: String? = nil) -> UUID? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let folder = LibraryFolder(id: UUID(), name: cleaned, rule: rule, tintHex: tintHex)
        guard persist({ try $0.put(folder) }) else { return nil }
        folders.append(folder)
        return folder.id
    }

    func updateFolder(_ id: UUID, name: String, rule: SmartRule?, tintHex: String? = nil) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let folder = LibraryFolder(id: id, name: cleaned, rule: rule, tintHex: tintHex)
        guard persist({ try $0.put(folder) }) else { return }
        folders[index] = folder
    }

    func removeFolder(_ id: UUID) {
        let updates = items.enumerated().compactMap { offset, item -> (Int, LibraryItem)? in
            guard item.folderIDs.contains(id) else { return nil }
            var copy = item
            copy.folderIDs.removeAll { $0 == id }
            return (offset, copy)
        }
        guard persist({ database in
            try database.transaction {
                for (_, item) in updates { try database.put(item) }
                try database.deleteFolder(id)
            }
        }) else { return }
        for (index, item) in updates { items[index] = item }
        folders.removeAll { $0.id == id }
    }

    func toggleFavorite(_ id: UUID) { edit(id) { $0.isFavorite.toggle() } }

    func updateItem(_ id: UUID, title: String, tags: [String], notes: String) {
        edit(id) { item in
            let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { item.title = cleaned }
            var seen = Set<String>()
            item.tags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            item.notes = notes
        }
    }

    func add(_ id: UUID, to folderID: UUID) {
        var warning: String?
        edit(id) { item in warning = apply(folderID, to: &item) }
        if let warning { errorMessage = warning }
    }

    func move(_ id: UUID, from source: UUID?, to destination: UUID) {
        guard source != destination else { return }
        guard let folder = folders.first(where: { $0.id == destination && $0.rule == nil }) else {
            add(id, to: destination)
            return
        }
        edit(id) { item in
            if let source {
                item.folderIDs.removeAll { $0 == source }
                if !item.folderIDs.contains(folder.id) { item.folderIDs.append(folder.id) }
            } else {
                item.folderIDs = [folder.id]
            }
        }
    }

    func remove(_ id: UUID, from folderID: UUID) {
        edit(id) { $0.folderIDs.removeAll { $0 == folderID } }
    }

    func removeItem(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), persist({ try $0.deleteItem(id) }) else { return }
        items.removeAll { $0.id == id }
        if item.aiRequest != nil { refreshAIQueue() }
        visualIndex.forget([id])
        if let hash = item.contentHash { hashIndex[hash] = nil }
        if !item.isStarter {
            do { try FileManager.default.removeItem(at: objectDirectory(id)) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func removeStarterItems() {
        let ids = items.filter(\.isStarter).map(\.id)
        guard persist({ database in
            try database.transaction {
                for id in ids { try database.deleteItem(id) }
                try database.setFlag("starterLoaded")
            }
        }) else { return }
        items.removeAll(where: \.isStarter)
        refreshAIQueue()
        visualIndex.forget(ids)
    }

    private func edit(_ id: UUID, _ mutation: (inout LibraryItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var copy = items[index]
        mutation(&copy)
        guard copy != items[index], persist({ try $0.put(copy) }) else { return }
        items[index] = copy
    }

    private func apply(_ folderID: UUID?, to item: inout LibraryItem) -> String? {
        guard let folderID else { return nil }
        guard let folder = folders.first(where: { $0.id == folderID }) else {
            return "Папка удалена. Файл доступен в библиотеке."
        }
        switch folder.rule {
        case nil:
            if !item.folderIDs.contains(folderID) { item.folderIDs.append(folderID) }
        case .favorites?: item.isFavorite = true
        case .tag(let tag)?:
            if !SmartRule.tag(tag).matches(item) { item.tags.append(tag) }
        case let rule?:
            if !rule.matches(item, recognizedText: recognizedText(for: item.id)) {
                return "Файл сохранён в библиотеке. Он появится в папке «\(folder.name)», когда выполнится её правило."
            }
        }
        return nil
    }

    private func persist(_ block: (LibraryDatabase) throws -> Void) -> Bool {
        do {
            guard let db else { throw LibraryFailure.notReady }
            try block(db)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func importFiles(_ urls: [URL], into folderID: UUID? = nil, source: WebSource = .init()) async {
        await importInputs(urls.map(LibraryInput.file), into: folderID, source: source)
    }

    func importData(_ data: Data, name: String, into folderID: UUID? = nil, source: WebSource = .init()) async {
        await importInputs([.bytes(data, name)], into: folderID, source: source)
    }

    func importSavedPage(_ id: UUID, from inbox: URL) async throws {
        let packet = PageCaptureBridge.fileURL(for: id, in: inbox)
        if hashIndex["page:" + id.uuidString] == nil {
            activeImports += 1
            defer { activeImports -= 1 }
            _ = try await importInput(.page(id: id, packet: packet), into: nil, source: .init())
        }
        if FileManager.default.fileExists(atPath: packet.path) { try FileManager.default.removeItem(at: packet) }
    }

    /// Internal drags carry the same file URL as a Finder export. Recover the library item
    /// before making a copy, including starter references that live in the application bundle.
    private func existingOriginal(at url: URL) -> UUID? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        let directory = path.deletingLastPathComponent()
        if directory.lastPathComponent == "Starter",
           let starter = starterDirectory?.standardizedFileURL.resolvingSymlinksInPath(),
           directory.path == starter.path {
            return items.first { $0.starterFile == path.lastPathComponent }?.id
        }
        guard directory.lastPathComponent == "Original",
              let id = UUID(uuidString: directory.deletingLastPathComponent().lastPathComponent),
              let item = items.first(where: { $0.id == id }),
              originalURL(for: item).standardizedFileURL.resolvingSymlinksInPath().path == path.path
        else { return nil }
        return id
    }

    private func importInputs(_ inputs: [LibraryInput], into folderID: UUID?, source: WebSource) async {
        activeImports += 1
        defer { activeImports -= 1 }
        var warnings: [String] = []
        for input in inputs {
            do {
                if let warning = try await importInput(input, into: folderID, source: source) { warnings.append(warning) }
            } catch { warnings.append(error.localizedDescription) }
        }
        if !warnings.isEmpty { errorMessage = warnings.prefix(3).joined(separator: "\n") }
    }

    private func importInput(_ input: LibraryInput, into folderID: UUID?, source: WebSource) async throws -> String? {
        var warning: String?
        if case .file(let url) = input, let existing = existingOriginal(at: url) {
            edit(existing) { item in
                source.enrich(&item)
                warning = apply(folderID, to: &item)
            }
            return warning
        }
        let ready = try await importer.prepare(input, root: root)
        if let hash = ready.item.contentHash, let existing = hashIndex[hash] {
            try? FileManager.default.removeItem(at: ready.directory)
            edit(existing) { item in
                source.enrich(&item)
                warning = apply(folderID, to: &item)
            }
            return warning
        }
        var item = ready.item
        source.enrich(&item)
        warning = apply(folderID, to: &item)
        if aiAutoAnalyze && aiConnection.isConfigured {
            item.aiRequest = AIAnalysisRequest(model: aiConnection.model, connectionRevision: aiConnection.connectionRevision,
                                               automatic: true)
        }
        do {
            guard let db else { throw LibraryFailure.notReady }
            try db.put(item)
        } catch {
            try? FileManager.default.removeItem(at: ready.directory)
            throw error
        }
        items.insert(item, at: 0)
        if item.aiRequest != nil {
            aiPendingCount += 1
            aiQueue.append(item.id)
            startAIWork()
        }
        visualIndex.enqueue([item], originalURL: visualAnalysisURL)
        if let hash = item.contentHash { hashIndex[hash] = item.id }
        if analysisEnabled {
            analysisQueue.append(item.id)
            startAnalysisIfNeeded()
        }
        return warning
    }

    func resumeImageAnalysis() {
        guard analysisEnabled else { return }
        visualIndex.enqueue(items, originalURL: visualAnalysisURL)
        analysisQueue = items.reversed().filter { !$0.isStarter && !$0.analysisComplete }.map(\.id)
        startAnalysisIfNeeded()
    }

    private func startAnalysisIfNeeded() {
        guard !analyzing, !analysisQueue.isEmpty else { return }
        analyzing = true
        Task { [weak self] in
            guard let self else { return }
            defer { analyzing = false }
            while analysisEnabled, let id = analysisQueue.popLast() {
                guard let item = items.first(where: { $0.id == id }) else { continue }
                guard let tags = await LibraryImporter.classify(thumbnailURL(for: item)) else { continue }
                guard analysisEnabled else { analysisQueue.append(id); break }
                edit(id) {
                    $0.autoTags = tags
                    $0.analysisComplete = true
                }
            }
        }
    }

    func loadStarterIfNeeded() async {
        struct Entry: Decodable {
            let file, title, folder, credit, colorHex: String
            let tags: [String]
            let pixelWidth, pixelHeight: Int
        }
        do {
            guard let db, try !db.hasFlag("starterLoaded"), let starterDirectory else { return }
            let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: starterDirectory.appending(path: "manifest.json")))
            var newFolders: [LibraryFolder] = []
            var newItems: [LibraryItem] = []
            let now = Date()
            for entry in entries {
                guard entry.file == (entry.file as NSString).lastPathComponent else { continue }
                let file = starterDirectory.appending(component: entry.file)
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let folder: LibraryFolder
                if let existing = (folders + newFolders).first(where: { $0.rule == nil && $0.name == entry.folder }) {
                    folder = existing
                } else {
                    folder = LibraryFolder(id: UUID(), name: entry.folder, rule: nil)
                    newFolders.append(folder)
                }
                var item = LibraryItem(id: UUID(), title: entry.title, filename: entry.file,
                                       pixelWidth: entry.pixelWidth, pixelHeight: entry.pixelHeight,
                                       addedAt: now.addingTimeInterval(-Double(newItems.count)), colorHex: entry.colorHex,
                                       fileSize: Int64(size), format: "JPEG", credit: entry.credit, starterFile: entry.file)
                item.tags = entry.tags
                item.folderIDs = [folder.id]
                newItems.append(item)
            }
            try db.transaction {
                for folder in newFolders { try db.put(folder) }
                for item in newItems.reversed() { try db.put(item) }
                try db.setFlag("starterLoaded")
            }
            folders.append(contentsOf: newFolders)
            items = (items + newItems).sorted { $0.addedAt > $1.addedAt }
            visualIndex.enqueue(newItems, originalURL: visualAnalysisURL)
        } catch { errorMessage = error.localizedDescription }
    }
}

// MARK: - OpenAI metadata and search

extension LibraryStore {
    /// A preview upload is authorized for a particular model and connection. Preserve pending
    /// requests on disk so reopening Folio never turns a backfill into an upload of the whole library.
    private func restoreAIRequests() {
        guard items.contains(where: { $0.aiRequest != nil }) else { return }
        updateAIRequests { item in
            guard let job = item.aiRequest, aiConnection.isConfigured, job.model == aiConnection.model,
                  job.connectionRevision == aiConnection.connectionRevision,
                  !job.automatic || aiAutoAnalyze else { return nil }
            return job
        }
    }

    private func updateAIRequests(prioritizing id: UUID? = nil, _ request: (LibraryItem) -> AIAnalysisRequest?) {
        let changes = items.enumerated().compactMap { offset, item -> (Int, LibraryItem)? in
            let updated = request(item)
            guard item.aiRequest != updated else { return nil }
            var copy = item
            copy.aiRequest = updated
            return (offset, copy)
        }
        if !changes.isEmpty {
            guard persist({ db in
                try db.transaction { for (_, item) in changes { try db.put(item) } }
            }) else {
                pauseAIWork(errorMessage ?? "Не удалось сохранить очередь.")
                return
            }
            for (offset, item) in changes { items[offset] = item }
        }
        refreshAIQueue(prioritizing: id)
    }

    func analyzeAI(_ id: UUID) {
        enqueueAI(prioritizing: id) { $0.id == id }
    }

    func isAIQueued(_ id: UUID) -> Bool {
        items.first(where: { $0.id == id })?.aiRequest != nil
    }

    func analyzeMissingAI() {
        enqueueAI { $0.aiMetadata?.model != aiConnection.model }
    }

    func resumePendingAI() {
        guard aiConnection.isConfigured, aiPendingCount > 0 else { return }
        aiAnalysisError = nil
        defaults.removeObject(forKey: "aiAnalysisPaused")
        refreshAIQueue()
    }

    private func enqueueAI(prioritizing id: UUID? = nil, _ selected: (LibraryItem) -> Bool) {
        guard aiConnection.isConfigured else {
            aiAnalysisError = "Сначала подключите модель OpenAI в настройках."
            return
        }
        aiAnalysisError = nil
        defaults.removeObject(forKey: "aiAnalysisPaused")
        let manual = AIAnalysisRequest(model: aiConnection.model, connectionRevision: aiConnection.connectionRevision, automatic: false)
        updateAIRequests(prioritizing: id) { selected($0) ? manual : $0.aiRequest }
    }

    private func refreshAIQueue(prioritizing id: UUID? = nil) {
        if let active = aiAnalyzingID, !items.contains(where: { $0.id == active && $0.aiRequest != nil }) {
            aiTask?.cancel()
            aiTask = nil
            aiAnalyzingID = nil
        }
        aiQueue = items.reversed().compactMap { $0.aiRequest != nil && $0.id != aiAnalyzingID ? $0.id : nil }
        if let id, let index = aiQueue.firstIndex(of: id) {
            aiQueue.remove(at: index)
            aiQueue.append(id)
        }
        aiPendingCount = aiQueue.count + (aiAnalyzingID == nil ? 0 : 1)
        if aiPendingCount == 0 {
            aiAnalysisError = nil
            defaults.removeObject(forKey: "aiAnalysisPaused")
        } else if aiAnalysisError == nil, defaults.bool(forKey: "aiAnalysisPaused") {
            aiAnalysisError = "Предыдущая обработка была приостановлена. Можно повторить её в настройках OpenAI."
        }
        startAIWork()
    }

    func cancelAIAnalysis() {
        aiTask?.cancel()
        aiTask = nil
        aiAnalyzingID = nil
        aiAnalysisError = nil
        defaults.removeObject(forKey: "aiAnalysisPaused")
        updateAIRequests { _ in nil }
    }

    private func pauseAIWork(_ message: String) {
        aiAnalysisError = message
        defaults.set(true, forKey: "aiAnalysisPaused")
    }

    private func startAIWork() {
        guard aiTask == nil, aiAnalysisError == nil, aiConnection.isConfigured,
              let id = aiQueue.popLast(), let item = items.first(where: { $0.id == id }), let job = item.aiRequest else { return }
        aiAnalyzingID = id
        let preview = thumbnailURL(for: item)
        aiTask = Task { [weak self, aiClient, aiConnection] in
            do {
                let credentials = try await aiConnection.credentials()
                try Task.checkCancellation()
                guard credentials.model == job.model, aiConnection.connectionRevision == job.connectionRevision else {
                    throw CancellationError()
                }
                let result = try await aiClient.analyze(preview: preview, isVideo: item.isVideo, model: credentials.model, key: credentials.key)
                try Task.checkCancellation()
                guard aiConnection.connectionRevision == job.connectionRevision else { throw CancellationError() }
                guard let self, let index = items.firstIndex(where: { $0.id == id }) else { return }
                // Read the latest copy after the network round trip to retain intervening user edits.
                var updated = items[index]
                updated.aiMetadata = result
                updated.aiRequest = nil
                guard let db else { throw LibraryFailure.notReady }
                try db.put(updated)
                items[index] = updated
                aiPendingCount -= 1
            } catch {
                guard !Task.isCancelled, let self else { return }
                if aiConnection.connectionRevision != job.connectionRevision || aiConnection.model != job.model {
                    aiTask = nil
                    aiAnalyzingID = nil
                    restoreAIRequests()
                    return
                }
                aiQueue.append(id)
                pauseAIWork(error.localizedDescription)
            }
            guard !Task.isCancelled, let self else { return }
            aiTask = nil
            aiAnalyzingID = nil
            startAIWork()
        }
    }

    func searchAI(_ query: String, in candidates: [LibraryItem]) async throws -> [UUID] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !candidates.isEmpty else { return [] }
        let revision = aiConnection.connectionRevision
        let credentials = try await aiConnection.credentials()
        try Task.checkCancellation()
        guard revision == aiConnection.connectionRevision else { throw CancellationError() }
        let references = try await Self.searchCandidates(candidates)
        try Task.checkCancellation()
        guard revision == aiConnection.connectionRevision else { throw CancellationError() }
        let ids = try await aiClient.search(query: text, candidates: references, model: credentials.model, key: credentials.key)
        try Task.checkCancellation()
        guard revision == aiConnection.connectionRevision else { throw CancellationError() }
        return ids
    }

    nonisolated private static func searchCandidates(_ items: [LibraryItem]) async throws -> [AISearchCandidate] {
        try items.map { item in
            try Task.checkCancellation()
            let tags = item.searchableTags.prefix(24).map { String($0.prefix(42)) }.joined(separator: ", ")
            let mediaKind = item.savedPage == nil ? (item.isVideo ? "Видео" : "Изображение") : "Сайт"
            var fields = [String(item.title.prefix(140)), mediaKind,
                          item.format, item.orientation, item.colorHex,
                          String((item.aiMetadata?.summary ?? "").prefix(530)), String(tags.prefix(250))]
            if let page = item.savedPage {
                fields += [page.siteName ?? "", String(item.notes.prefix(250))]
            }
            return AISearchCandidate(id: item.id, text: fields.filter { !$0.isEmpty }.joined(separator: " · "))
        }
    }
}
