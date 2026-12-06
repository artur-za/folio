import SwiftUI
import UniformTypeIdentifiers

private enum LibrarySheet: Identifiable {
    case settings, folder(UUID?), saveSearch(LibraryQuery)
    var id: String {
        switch self {
        case .settings: "settings"
        case .folder(let id): "folder-\(id?.uuidString ?? "new")"
        case .saveSearch: "save-search"
        }
    }
}

private struct SimilarSelection {
    let sourceID: UUID
    let previousFolder: UUID?
    let previousQuery: LibraryQuery
}

private struct SimilarRequest: Equatable {
    let sourceID: UUID?
    let indexRevision: Int
}

private struct EntranceOffset: ViewModifier {
    let fromTop: Bool

    func body(content: Content) -> some View {
        let distance = PlatformOverlay.shared.entrance.remainingTravel
        content.offset(y: fromTop ? -distance : distance)
    }
}

enum LibraryDestination {
    case website(URL), reveal(URL), directory(URL), pageArchive(URL, source: URL)

    @MainActor func open() {
        switch self {
        case .website(let url):
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        case .reveal(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .directory(let url):
            NSWorkspace.shared.open(url)
        case .pageArchive(let file, let source):
            let workspace = NSWorkspace.shared
            let browsers = ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac",
                            "com.brave.Browser", "org.chromium.Chromium", "ru.yandex.desktop.yandex-browser"]
            let preferred = workspace.urlForApplication(toOpen: source)
                .flatMap { Bundle(url: $0)?.bundleIdentifier }
            let choices = [preferred].compactMap { $0 }.filter(browsers.contains) + browsers
            guard let browser = choices.lazy.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first else {
                workspace.activateFileViewerSelecting([file])
                return
            }
            workspace.open([file], withApplicationAt: browser, configuration: .init()) { _, error in
                if error != nil { DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([file]) } }
            }
        }
    }
}

struct LibraryView: View {
    let store: LibraryStore
    @ObservedObject private var overlay = PlatformOverlay.shared
    @State private var activeFolder: UUID?
    @State private var query = LibraryQuery()
    @State private var aiEnabled = false
    @State private var ai = LibraryAISearch()
    @State private var showingFilters = false
    @State private var similar: SimilarSelection?
    @State private var similarIDs: [UUID]?
    @State private var externalDestination: LibraryDestination?
    @FocusState private var searching: Bool
    @State private var sheet: LibrarySheet?
    @State private var viewedID: UUID?
    @State private var importPanel = false
    @State private var dropTarget = false
    @State private var removeFolder: LibraryFolder?
    @AppStorage("showShelf") private var showShelf = true
    @AppStorage("galleryLayout") private var layout = GalleryLayout.mosaic
    @AppStorage("librarySort") private var sort = LibrarySort.newest
    @AppStorage("folioTheme") private var theme = "light"

    private var folder: LibraryFolder? { store.folders.first { $0.id == activeFolder } }
    private var usingAI: Bool { aiEnabled && similar == nil }
    private var aiScope: AISearchScope {
        AISearchScope(query: query, folderID: activeFolder, connectionRevision: store.aiConnection.connectionRevision)
    }

    private func aiCandidates() -> [LibraryItem] {
        let items = store.items(in: activeFolder)
        guard !query.conditions.isEmpty else { return items }
        let filters = LibraryQuery(conditions: query.conditions)
        return items.filter { filters.matches($0, recognizedText: store.recognizedText(for: $0.id)) }
    }

    private func submitAI() {
        guard usingAI, query.isValid, !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ai.submit(aiScope, store: store, candidates: aiCandidates())
    }

    private func toggleAI() {
        guard store.aiConnection.isConfigured else { sheet = .settings; return }
        let enable = !usingAI
        if similar != nil { returnFromSimilar() }
        aiEnabled = enable
        ai.reset()
        searching = true
    }

    private var results: [LibraryItem] {
        if similar != nil {
            guard let similarIDs, !similarIDs.isEmpty else { return [] }
            let available = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
            return similarIDs.compactMap { available[$0] }
        }
        if usingAI {
            if case .matches(let ids) = ai.phase, ai.scope == aiScope {
                let ranked = Dictionary(uniqueKeysWithValues: aiCandidates().map { ($0.id, $0) })
                return ids.compactMap { ranked[$0] }
            }
            if query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return sort.order(aiCandidates()) }
            return []
        }
        let items = store.items(in: activeFolder)
        guard !query.isEmpty else { return sort.order(items) }
        return sort.order(items.filter { query.matches($0, recognizedText: store.recognizedText(for: $0.id)) })
    }

    private func findSimilar(_ item: LibraryItem) {
        let selection = SimilarSelection(sourceID: item.id, previousFolder: similar?.previousFolder ?? activeFolder,
                                         previousQuery: similar?.previousQuery ?? query)
        similarIDs = nil
        query = LibraryQuery()
        activeFolder = nil
        similar = selection
        viewedID = nil
        searching = false
    }

    private func returnFromSimilar() {
        guard let selection = similar else { return }
        similar = nil
        similarIDs = nil
        activeFolder = store.folders.first { $0.id == selection.previousFolder }?.id
        query = selection.previousQuery
    }

    private func openOutside(_ destination: LibraryDestination) {
        if viewedID != nil {
            overlay.hide()
            destination.open()
        } else {
            externalDestination = destination
            sheet = nil
        }
    }

    private func selectNewFolder(_ id: UUID) {
        activeFolder = id
        query = LibraryQuery()
        similar = nil
    }

    var body: some View {
        let visibleItems = results
        GeometryReader { geo in
            let inset: CGFloat = geo.size.width < 950 ? 24 : 52
            let width = max(1, geo.size.width - 2 * inset)
            let top: CGFloat = geo.size.height < 750 ? 18 : 28
            let compact = width < 820
            ZStack {
                libraryContent(visibleItems, width: width, inset: inset, top: top, compact: compact)
                    .overlay(alignment: .top) {
                        toolbar(width: width).padding(.top, top)
                            .modifier(EntranceOffset(fromTop: true))
                    }
                    .overlay(alignment: .bottom) {
                        bottomControls(compact: compact)
                            .padding(.horizontal, inset).padding(.bottom, geo.size.height < 750 ? 14 : 22)
                            .modifier(EntranceOffset(fromTop: false))
                    }
                    .opacity(viewedID == nil ? 1 : 0)
                    .allowsHitTesting(viewedID == nil)
                    .accessibilityHidden(viewedID != nil)
                if let viewedID, let index = visibleItems.firstIndex(where: { $0.id == viewedID }) {
                    let item = visibleItems[index]
                    ReferenceInspector(store: store, item: item,
                                       canGoPrevious: index > 0, canGoNext: index + 1 < visibleItems.count,
                                       previous: { if index > 0 { self.viewedID = visibleItems[index - 1].id } },
                                       next: { if index + 1 < visibleItems.count { self.viewedID = visibleItems[index + 1].id } },
                                       close: { self.viewedID = nil }, findSimilar: { findSimilar(item) },
                                       openOutside: openOutside)
                }
            }
        }
        .scrollIndicators(.never)
        .foregroundStyle(.white)
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .fileImporter(isPresented: $importPanel, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let target = activeFolder
                Task { await store.importFiles(urls, into: target) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { store.errorMessage = error.localizedDescription }
            }
        }
        .task(id: SimilarRequest(sourceID: similar?.sourceID, indexRevision: similar == nil ? 0 : store.visualIndexRevision)) {
            guard let id = similar?.sourceID else { return }
            let matches = await store.similarItems(to: id)
            if !Task.isCancelled, similar?.sourceID == id { similarIDs = matches.map(\.id) }
        }
        .onChange(of: query) { _, value in
            if !value.isEmpty, similar != nil { similar = nil }
        }
        .onChange(of: store.items.count) {
            if let id = similar?.sourceID, !store.items.contains(where: { $0.id == id }) { returnFromSimilar() }
        }
        .onChange(of: aiScope) { _, scope in
            if similar == nil, ai.scope != nil, ai.scope != scope { ai.reset() }
        }
        .onChange(of: store.aiConnection.connectionRevision) {
            ai.reset()
            if !store.aiConnection.isConfigured { aiEnabled = false }
        }
        .sheet(item: $sheet, onDismiss: {
            if let destination = externalDestination {
                externalDestination = nil
                Task {
                    if await overlay.hideAfterSheetDismissal() { destination.open() }
                }
            }
        }) { destination in
            Group {
                switch destination {
                case .settings: LibrarySettings(store: store, openOutside: openOutside)
                case .folder(let id):
                    FolderEditor(store: store, folder: store.folders.first { $0.id == id }, onSave: selectNewFolder)
                case .saveSearch(let savedQuery):
                    FolderEditor(store: store, folder: nil, initialQuery: savedQuery, onSave: selectNewFolder)
                }
            }
            .preferredColorScheme(theme == "system" ? nil : theme == "dark" ? .dark : .light)
            .foregroundStyle(.primary)
            .tint(Palette.accent)
        }
        .onChange(of: viewedID != nil && !visibleItems.contains { $0.id == viewedID }) { _, missing in
            if missing { viewedID = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioOverlayWillHide)) { _ in
            if case .loading = ai.phase { ai.reset() }
            viewedID = nil
            searching = false
            showingFilters = false
            sheet = nil
            importPanel = false
            removeFolder = nil
            store.errorMessage = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioPasteImages)) { notification in
            guard let board = notification.object as? NSPasteboard else { return }
            let folderID = activeFolder
            Task { await PlatformPaste.importImages(from: board, into: folderID, store: store) }
        }
        .alert("Удалить папку «\(removeFolder?.name ?? "")»?", isPresented: Binding(get: { removeFolder != nil }, set: { if !$0 { removeFolder = nil } })) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить папку", role: .destructive) {
                if let id = removeFolder?.id { store.removeFolder(id); if activeFolder == id { activeFolder = nil } }
            }
        } message: { Text("Изображения останутся в библиотеке.") }
        .alert("Библиотека Folio", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("Закрыть") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .background {
            Button("Поиск") { if viewedID == nil { searching = true } }.keyboardShortcut("f").hidden()
        }
    }

    private func libraryContent(_ items: [LibraryItem], width: CGFloat, inset: CGFloat, top: CGFloat, compact: Bool) -> some View {
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: top + 60).id("library-top")
                    if showShelf {
                        CollectionShelf(store: store, width: width, inset: inset, selected: activeFolder,
                                        select: { id in
                                            similar = nil
                                            activeFolder = activeFolder == id ? nil : id
                                        }, create: { sheet = .folder(nil) }, edit: { sheet = .folder($0) },
                                        delete: { removeFolder = $0 })
                            .padding(.bottom, 12)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        if let selection = similar {
                            similarHeader(selection, count: items.count)
                        } else {
                            HStack(spacing: 8) {
                                if let folder {
                                    Button { activeFolder = nil } label: { Label(folder.name, systemImage: "chevron.left") }
                                        .buttonStyle(.plain).help("Вернуться ко всем изображениям")
                                } else {
                                    Text(usingAI && ai.scope != nil ? "Результаты AI-поиска" : "Все изображения")
                                }
                                Text("\(items.count)").foregroundStyle(.white.opacity(0.7)).monospacedDigit()
                                Spacer()
                            }.font(.system(size: 13, weight: .semibold)).padding(.bottom, 12)
                        }
                        if items.isEmpty { emptyState }
                        else {
                            ReferenceGallery(store: store, items: items, folderID: folder.flatMap { $0.rule == nil ? $0.id : nil },
                                             width: width, layout: layout,
                                             open: { searching = false; viewedID = $0.id }, findSimilar: findSimilar)
                        }
                    }.frame(width: width)
                }
                .padding(.bottom, compact ? 130 : 90)
                .frame(maxWidth: .infinity)
                .background { Color.clear.contentShape(Rectangle()).onTapGesture { overlay.hide() } }
            }
            .accessibilityIdentifier("library-scroll")
            .onChange(of: activeFolder) { reader.scrollTo("library-top", anchor: .top) }
            .onChange(of: query) { reader.scrollTo("library-top", anchor: .top) }
            .onChange(of: similar?.sourceID) { reader.scrollTo("library-top", anchor: .top) }
            .onReceive(NotificationCenter.default.publisher(for: .folioWebCapture)) { _ in
                viewedID = nil
                activeFolder = nil
                similar = nil
                similarIDs = nil
                aiEnabled = false
                ai.reset()
                query = LibraryQuery()
                reader.scrollTo("library-top", anchor: .top)
            }
        }
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { overlay.hide() } }
        .onDrop(of: PlatformDrop.types, isTargeted: $dropTarget) { PlatformDrop.receive($0, store: store, folderID: activeFolder) }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [8, 8]))
                    .padding(9).allowsHitTesting(false)
            }
        }
    }

    private func toolbar(width: CGFloat) -> some View {
        ZStack {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .medium))
                TextField(text: $query.text, prompt: Text(usingAI ? "Опишите, что ищете…" : "Поиск по библиотеке").foregroundStyle(.white.opacity(0.73))) {
                    Text(usingAI ? "AI-поиск по описанию" : "Поиск по библиотеке")
                }
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($searching)
                    .accessibilityIdentifier("library-search")
                    .onSubmit { submitAI() }
                if !query.isEmpty {
                    Button { query = LibraryQuery() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Очистить поиск")
                    if usingAI {
                        Button(action: submitAI) { Image(systemName: "return") }
                            .buttonStyle(.plain).disabled(query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !query.isValid)
                            .help("Искать по смыслу (Return)").accessibilityLabel("Искать по смыслу")
                    } else {
                        Button { sheet = .saveSearch(query.scoped(to: folder)) } label: { Image(systemName: "folder.badge.plus") }
                            .buttonStyle(.plain).disabled(!query.isValid).accessibilityLabel("Сохранить поиск")
                            .help("Сохранить поиск как смарт-папку")
                    }
                }
                Button(action: toggleAI) {
                    Label("AI", systemImage: "sparkles").font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(usingAI ? .white.opacity(0.25) : .clear, in: Capsule())
                }.buttonStyle(.plain)
                    .accessibilityLabel("AI-поиск").accessibilityValue(usingAI ? "Включён" : "Выключен")
                    .help(usingAI ? "Вернуться к обычному поиску" : "Искать референсы по смыслу")
                Button { showingFilters.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "line.3.horizontal.decrease")
                        if !query.conditions.isEmpty { Text("\(query.conditions.count)").font(.caption.bold()) }
                    }.frame(minWidth: 22, minHeight: 28)
                }.buttonStyle(.plain).accessibilityLabel("Фильтры поиска").help("Фильтры поиска")
                .popover(isPresented: $showingFilters) {
                    QueryFilterPopover(query: $query, folders: store.folders)
                }
            }
            .padding(.horizontal, 17).frame(width: min(475, max(170, width - 190)), height: 48)
            .glassEffect(.regular, in: Capsule())
            HStack(spacing: 9) {
                Spacer()
                RoundButton(symbol: "slider.horizontal.3", label: "Настройки") { sheet = .settings }.keyboardShortcut(",")
                RoundButton(symbol: "xmark", label: "Скрыть оверлей (Esc)") { overlay.hide() }
            }
        }.frame(width: width)
    }

    private var viewControls: some View {
        HStack(spacing: 9) {
            if similar != nil || (usingAI && ai.scope != nil) {
                Label(similar != nil ? "По сходству" : "По релевантности", systemImage: similar != nil ? "square.on.square" : "sparkles").font(.system(size: 12, weight: .medium)).padding(.horizontal, 5)
            } else {
                Menu {
                    Picker("Сортировка", selection: $sort) { ForEach(LibrarySort.allCases, id: \.self) { Text($0.title).tag($0) } }
                } label: {
                    Label(sort.title, systemImage: "arrow.up.arrow.down").font(.system(size: 12, weight: .medium))
                        .padding(.vertical, 5).padding(.horizontal, 5)
                }.menuStyle(.borderlessButton).fixedSize().help("Сортировка")
            }
            Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 14)
            HStack(spacing: 2) {
                ForEach(GalleryLayout.allCases, id: \.self) { choice in
                    Button { layout = choice } label: {
                        Image(systemName: choice.symbol).font(.system(size: 13, weight: .medium))
                            .frame(width: 28, height: 26).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .background(layout == choice ? .white.opacity(0.17) : .clear, in: .rect(cornerRadius: 7))
                        .help(choice.title).accessibilityLabel(choice.title)
                }
            }
            Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 14)
            GalleryZoomSlider().frame(width: 106)
        }
        .padding(.leading, 7).padding(.trailing, 11).padding(.vertical, 4)
        .glassEffect(.regular, in: Capsule())
    }

    private func similarHeader(_ selection: SimilarSelection, count: Int) -> some View {
        let item = store.items.first { $0.id == selection.sourceID }
        return HStack(spacing: 9) {
            Button(action: returnFromSimilar) { Image(systemName: "chevron.left").frame(width: 23, height: 25) }
                .buttonStyle(.plain).help("Вернуться к предыдущему виду").accessibilityLabel("Назад из похожих")
            if let item {
                Artwork(url: store.thumbnailURL(for: item), maxPixel: 100)
                    .frame(width: 32, height: 27).clipShape(.rect(cornerRadius: 4))
                Text("Похожие на «\(item.title)»").lineLimit(1)
            }
            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
            if store.isVisualIndexing { ProgressView().controlSize(.mini).help("Обновляем индекс изображений") }
            Spacer()
        }.font(.system(size: 13, weight: .semibold)).padding(.bottom, 8)
    }

    @ViewBuilder private var emptyState: some View {
        if usingAI && !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(spacing: 10) {
                switch ai.phase {
                case .idle:
                    Button("Искать по смыслу", action: submitAI).buttonStyle(.glass)
                        .disabled(!query.isValid)
                    Text("Return отправит запрос в OpenAI.").font(.callout)
                case .loading:
                    ProgressView().controlSize(.small)
                    Text("Ищем по описаниям референсов…").font(.callout)
                    Button("Отменить поиск") { ai.reset() }.buttonStyle(.glass)
                case .matches:
                    Text("Совпадений по описанию нет").font(.headline)
                    Text("Попробуйте другие слова или дополните карточки AI-описаниями.").font(.callout)
                case .failed(let message):
                    Text(message).font(.callout)
                    Button("Повторить поиск", action: submitAI).buttonStyle(.glass)
                }
            }.frame(maxWidth: .infinity, minHeight: 182)
        } else if similar != nil {
            VStack(spacing: 12) {
                if similarIDs == nil || store.isVisualIndexing {
                    ProgressView().controlSize(.small)
                    Text("Сравниваем изображения…")
                } else {
                    Image(systemName: "square.on.square").font(.system(size: 30, weight: .light))
                    Text("Похожие изображения не найдены").font(.headline)
                    if let error = store.visualIndexError {
                        Text(error).font(.callout)
                    } else if let id = similar?.sourceID, !store.isVisualIndexReady(for: id) {
                        Text("Для сравнения нужно распознавание изображений на Mac.").font(.callout)
                        Button("Настройки") { sheet = .settings }.buttonStyle(.glass)
                    }
                    Button("Назад", action: returnFromSimilar).buttonStyle(.glass)
                }
            }.frame(maxWidth: .infinity, minHeight: 182)
        } else {
            VStack(spacing: 12) {
                Image(systemName: query.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass").font(.system(size: 32, weight: .light))
                Text(query.isEmpty ? "Здесь пока нет референсов" : "Совпадений нет").font(.title3.weight(.medium))
                if !query.isEmpty && store.isVisualIndexing {
                    Label("Распознаём текст в библиотеке…", systemImage: "text.viewfinder").font(.callout)
                } else {
                    Text(query.isEmpty ? "Перетащите изображение или видео сюда или на нужную папку." : "Попробуйте другой запрос или измените фильтры.")
                        .font(.callout).foregroundStyle(.white.opacity(0.8))
                }
                Button(query.isEmpty ? "Выбрать файлы…" : "Очистить поиск") {
                    if query.isEmpty { importPanel = true } else { query = LibraryQuery() }
                }.buttonStyle(.glass)
            }.frame(maxWidth: .infinity, minHeight: 182)
        }
    }

    private func bottomControls(compact: Bool) -> some View {
        ZStack(alignment: .bottom) {
            HStack(alignment: .center) {
                if let issue = overlay.shortcutError {
                    Button(issue) { sheet = .settings }.buttonStyle(.glass).font(.caption)
                } else if store.isImporting {
                    ProgressView().controlSize(.small).accessibilityLabel("Импорт файлов")
                }
                Spacer()
                viewControls
            }.padding(.bottom, compact ? 56 : 5)
            Button { importPanel = true } label: {
                Image(systemName: "plus").font(.system(size: 21, weight: .medium)).frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.white.opacity(0.15)).interactive(), in: Circle())
            .keyboardShortcut("o")
            .help("Добавить изображения или видео (⌘O)").accessibilityLabel("Добавить")
        }.frame(maxWidth: .infinity)
    }

}

private struct CollectionShelf: View {
    let store: LibraryStore
    let width: CGFloat
    let inset: CGFloat
    let selected: UUID?
    let select: (UUID) -> Void
    let create: () -> Void
    let edit: (UUID) -> Void
    let delete: (LibraryFolder) -> Void
    @AppStorage("shelfFilter") private var filter = ShelfFilter.all
    @AppStorage("shelfOrder") private var shelfOrder = ""
    private var ordered: [LibraryFolder] {
        let regular = store.folders.filter { $0.rule == nil }
        let smart = store.folders.filter { $0.rule != nil }
        let standard = Array(regular.prefix(2)) + Array(smart.prefix(1)) + Array(regular.dropFirst(2)) + Array(smart.dropFirst())
        let ids = shelfOrder.split(separator: "|").compactMap { UUID(uuidString: String($0)) }
        let byID = Dictionary(uniqueKeysWithValues: standard.map { ($0.id, $0) })
        let saved = Set(ids)
        return ids.compactMap { byID[$0] } + standard.filter { !saved.contains($0.id) }
    }
    private var folders: [LibraryFolder] {
        switch filter {
        case .all: ordered
        case .folders: ordered.filter { $0.rule == nil }
        case .smart: ordered.filter { $0.rule != nil }
        }
    }

    private func swap(_ a: UUID, _ b: UUID) {
        var ids = ordered.map(\.id)
        guard let i = ids.firstIndex(of: a), let j = ids.firstIndex(of: b) else { return }
        ids.swapAt(i, j)
        shelfOrder = ids.map(\.uuidString).joined(separator: "|")
    }

    @State private var position = ScrollPosition(edge: .leading)

    var body: some View {
        let shown = folders
        let cardWidth = min(196, max(154, width / 6.7))
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 2) {
                ForEach(ShelfFilter.allCases, id: \.self) { item in
                    Button(item.rawValue) { filter = item }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium)).padding(.horizontal, 10).padding(.vertical, 5)
                        .foregroundStyle(filter == item ? .black : .white.opacity(0.85))
                        .background(filter == item ? .white.opacity(0.92) : .clear, in: Capsule())
                }
                Spacer()
                Button(action: create) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 16, weight: .medium)).frame(width: 32, height: 30)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Новая папка").accessibilityLabel("Новая папка")
            }.padding(.horizontal, inset)
            if !shown.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 15) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, folder in
                            FolderTile(store: store, folder: folder, items: store.items(in: folder.id),
                                       selected: selected == folder.id, select: { select(folder.id) },
                                       edit: { edit(folder.id) }, delete: { delete(folder) },
                                       moveLeft: index > 0 ? { swap(folder.id, shown[index - 1].id) } : nil,
                                       moveRight: index + 1 < shown.count ? { swap(folder.id, shown[index + 1].id) } : nil)
                                .frame(width: cardWidth)
                                .accessibilityIdentifier(folder.id.uuidString)
                                .id(folder.id)
                        }
                    }.padding(.vertical, 2).scrollTargetLayout()
                }
                .contentMargins(.leading, inset, for: .scrollContent)
                .scrollPosition($position)
                .scrollIndicators(.never)
                .frame(height: 120)
                .accessibilityIdentifier("folder-scroll")
                .onChange(of: filter) { position.scrollTo(edge: .leading) }
                .onChange(of: selected) { _, id in
                    guard let id else { return }
                    if !shown.contains(where: { $0.id == id }) { filter = .all }
                    position.scrollTo(id: id)
                }
            }
        }
    }
}
