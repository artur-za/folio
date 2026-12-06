import SwiftUI

struct ReferenceInspector: View {
    let store: LibraryStore
    let item: LibraryItem
    let canGoPrevious: Bool
    let canGoNext: Bool
    let previous: () -> Void
    let next: () -> Void
    let close: () -> Void
    let findSimilar: () -> Void
    let openOutside: (LibraryDestination) -> Void

    @AppStorage("viewerShowsMetadata") private var showsMetadata = false
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ZStack {
                    GeometryReader { stage in
                        if item.isVideo {
                            ViewerMovie(url: store.originalURL(for: item))
                                .frame(width: stage.size.width, height: stage.size.height)
                        } else {
                            let pixels = Int(ceil(max(stage.size.width, stage.size.height) * displayScale))
                            Artwork(url: store.originalURL(for: item), maxPixel: max(1, pixels), fit: true, fill: .clear)
                                .id(pixels)
                        }
                    }
                    HStack {
                        pageButton(symbol: "chevron.left", label: "Предыдущий референс", enabled: canGoPrevious, action: previous)
                        Spacer()
                        pageButton(symbol: "chevron.right", label: "Следующий референс", enabled: canGoNext, action: next)
                    }.padding(.horizontal, 18)
                }
                .background {
                    ViewerNavigation(previous: canGoPrevious ? previous : nil, next: canGoNext ? next : nil)
                }
                .overlay(alignment: .top) { toolbar }
                .accessibilityIdentifier("viewer-stage")
                if showsMetadata {
                    ReferenceMetadata(store: store, item: item, close: close, openOutside: openOutside)
                        .id(item.id)
                        .frame(width: min(320, max(240, geometry.size.width * 0.26)))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.54).contentShape(Rectangle()))
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .tint(.white)
        .accessibilityIdentifier("reference-viewer")
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            RoundButton(symbol: "arrow.backward", label: "Вернуться в библиотеку", action: close)
            Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                .truncationMode(.middle).shadow(color: .black.opacity(0.9), radius: 4)
            Spacer(minLength: 10)
            if item.savedPage != nil, let url = item.sourcePageURL {
                RoundButton(symbol: "globe", label: "Открыть сайт") { openOutside(.website(url)) }
            }
            if !item.isVideo {
                RoundButton(symbol: "square.on.square", label: "Найти похожие", action: findSimilar)
            }
            RoundButton(symbol: item.isFavorite ? "heart.fill" : "heart", label: item.isFavorite ? "Убрать из избранного" : "В избранное") {
                store.toggleFavorite(item.id)
            }
            RoundButton(symbol: showsMetadata ? "sidebar.right" : "info.circle", label: showsMetadata ? "Скрыть сведения" : "Показать сведения") {
                showsMetadata.toggle()
            }
        }
        .padding(.horizontal, 20).padding(.top, 16)
    }

    private func pageButton(symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        RoundButton(symbol: symbol, label: label, action: action)
            .opacity(enabled ? 1 : 0).disabled(!enabled).accessibilityHidden(!enabled)
    }
}

private struct ReferenceMetadata: View {
    let store: LibraryStore
    let item: LibraryItem
    let close: () -> Void
    let openOutside: (LibraryDestination) -> Void
    @State private var name: String
    @State private var tags: String
    @State private var notes: String
    @State private var confirmRemove = false

    init(store: LibraryStore, item: LibraryItem, close: @escaping () -> Void,
         openOutside: @escaping (LibraryDestination) -> Void) {
        self.store = store
        self.item = item
        self.close = close
        self.openOutside = openOutside
        _name = State(initialValue: item.title)
        _tags = State(initialValue: item.tags.joined(separator: ", "))
        _notes = State(initialValue: item.notes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Сведения").font(.title2.weight(.semibold)).padding(.horizontal, 20).frame(height: 66)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    field("Название") { TextField("Название", text: $name).textFieldStyle(.roundedBorder) }
                    sourceLinks
                    field("Свои теги") {
                        TextField("Через запятую", text: $tags, axis: .vertical)
                            .lineLimit(1...4).textFieldStyle(.roundedBorder)
                    }
                    if !item.autoTags.isEmpty {
                        field("Автоматические теги") { Text(item.autoTags.joined(separator: " · ")).font(.callout).textSelection(.enabled) }
                    }
                    if store.aiConnection.isConfigured || item.aiMetadata != nil {
                        field("AI-метаданные") {
                            if let metadata = item.aiMetadata {
                                Text(metadata.summary).font(.callout).textSelection(.enabled)
                                if !metadata.tags.isEmpty {
                                    Text(metadata.tags.joined(separator: " · ")).font(.callout).textSelection(.enabled)
                                }
                                Text(metadata.model).font(.caption2).foregroundStyle(.secondary)
                            }
                            if store.aiConnection.isConfigured {
                                if store.isAIQueued(item.id) && store.aiAnalysisError == nil {
                                    HStack {
                                        ProgressView().controlSize(.small)
                                        Text(store.aiAnalyzingID == item.id ? "Создаём описание…" : "В очереди").font(.caption)
                                    }
                                } else {
                                    Button(item.aiMetadata == nil ? "Создать AI-описание" : "Обновить AI-описание") {
                                        store.analyzeAI(item.id)
                                    }.help("Отправить миниатюру в OpenAI для описания и тегов")
                                }
                                if let error = store.aiAnalysisError, store.isAIQueued(item.id) {
                                    Text(error).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    field(item.savedPage == nil ? "Заметка" : "Описание страницы") {
                        TextField("Добавить заметку", text: $notes, axis: .vertical).lineLimit(2...8).textFieldStyle(.roundedBorder)
                    }
                    let recognized = store.recognizedText(for: item.id)
                    if !recognized.isEmpty {
                        DisclosureGroup("Текст на изображении") {
                            Text(recognized).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
                        }
                    }
                    field("Папки") {
                        Menu {
                            ForEach(store.folders.filter { $0.rule == nil }) { folder in
                                let member = item.folderIDs.contains(folder.id)
                                Button {
                                    if member { store.remove(item.id, from: folder.id) } else { store.add(item.id, to: folder.id) }
                                } label: { Label(folder.name, systemImage: member ? "checkmark" : "folder") }
                            }
                        } label: {
                            Text(store.folders.filter { item.folderIDs.contains($0.id) }.map(\.name).joined(separator: ", ").nonempty ?? "Выбрать папку")
                        }.disabled(store.folders.allSatisfy { $0.rule != nil })
                    }
                    Divider()
                    field("Сведения о файле") {
                        info("Имя файла", item.filename)
                        info("Размеры", "\(item.pixelWidth) × \(item.pixelHeight)")
                        info("Формат", "\(item.format) · \(fileSizeLabel(item.fileSize))")
                        if let duration = item.duration, duration.isFinite {
                            info("Длительность", Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                        }
                        HStack {
                            Text("Цвет").foregroundStyle(.secondary)
                            Spacer()
                            Circle().fill(Color(folioHex: item.colorHex)).frame(width: 13, height: 13)
                                .overlay { Circle().strokeBorder(.white.opacity(0.3)) }
                            Text(item.colorHex).textSelection(.enabled)
                        }.font(.caption)
                        if let camera = item.cameraModel { info("Камера", camera) }
                        if let date = item.capturedAt { info("Снято", date.formatted(date: .abbreviated, time: .omitted)) }
                        info("Добавлено", item.addedAt.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let credit = item.credit { field("Стартовая подборка Folio") { Text(credit).font(.caption).foregroundStyle(.secondary) } }
                    HStack {
                        Button("Показать оригинал") { openOutside(.reveal(store.originalURL(for: item))) }
                        Spacer()
                        Button(role: .destructive) { confirmRemove = true } label: { Image(systemName: "trash") }
                            .help("Удалить из библиотеки").accessibilityLabel("Удалить из библиотеки")
                    }
                }.padding(.horizontal, 20).padding(.bottom, 24)
            }
            .scrollIndicators(.never)
        }
        .background(.ultraThinMaterial)
        .onDisappear { store.updateItem(item.id, title: name, tags: tags.components(separatedBy: ","), notes: notes) }
        .alert("Удалить «\(item.title)» из библиотеки?", isPresented: $confirmRemove) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { store.removeItem(item.id); close() }
        } message: { Text("Folio удалит свою копию файла и его метаданные.") }
    }

    @ViewBuilder private var sourceLinks: some View {
        if let page = item.sourcePageURL, let host = page.host {
            field("Источник") {
                if let title = item.sourcePageTitle?.nonempty { Text(title).font(.callout).textSelection(.enabled) }
                Button { openOutside(.website(page)) } label: { Label(host, systemImage: "arrow.up.right.square") }
                    .buttonStyle(.link).accessibilityLabel("Открыть источник").help(page.absoluteString)
                if let saved = item.savedPage {
                    Text(page.absoluteString).font(.caption).textSelection(.enabled)
                    if let name = saved.siteName { info("Сайт", name) }
                    if let canonical = saved.canonicalURL, canonical != page {
                        info("Канонический URL", canonical.absoluteString)
                    }
                    if let archive = store.pageArchiveURL(for: item) {
                        Button("Открыть офлайн-копию") { openOutside(.pageArchive(archive, source: page)) }
                            .buttonStyle(.link)
                    }
                }
            }
        }
        if let file = item.sourceImageURL, file != item.sourcePageURL {
            Button { openOutside(.website(file)) } label: { Label("Открыть изображение в браузере", systemImage: "globe") }
                .buttonStyle(.link).font(.caption).help(file.absoluteString)
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(.caption)
    }
    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}
