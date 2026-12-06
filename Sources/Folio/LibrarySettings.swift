import SwiftUI

struct LibrarySettings: View {
    let store: LibraryStore
    let openOutside: (LibraryDestination) -> Void
    @ObservedObject private var overlay = PlatformOverlay.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("showShelf") private var showShelf = true
    @AppStorage("captions") private var captions = true
    @AppStorage("folioTheme") private var theme = "light"
    @AppStorage("analyzeImages") private var analyze = true
    @State private var confirmRemove = false

    private var browserExtensionFolder: URL? {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        return [parent, Bundle.main.resourceURL].compactMap { $0?.appendingPathComponent("BrowserExtension", isDirectory: true) }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
    }

    private var aiAnalysisSection: some View {
        Section("AI-метаданные") {
            Toggle("Описывать новые файлы при импорте", isOn: Binding(
                get: { store.aiAutoAnalyze }, set: { store.aiAutoAnalyze = $0 }))
            Text("Для описания и тегов Folio отправляет в OpenAI миниатюру или один кадр видео. Запросы оплачиваются по тарифу вашего API-проекта.")
                .font(.caption).foregroundStyle(.secondary)
            let remaining = store.items.filter { $0.aiMetadata?.model != store.aiConnection.model }.count
            if store.aiPendingCount > 0 {
                LabeledContent("Осталось в очереди") {
                    Text("\(store.aiPendingCount)").monospacedDigit()
                    Button("Остановить") { store.cancelAIAnalysis() }
                }
            }
            if let error = store.aiAnalysisError {
                Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if store.aiPendingCount > 0 {
                    Button("Продолжить очередь") { store.resumePendingAI() }
                }
            } else if remaining > 0 {
                Button("Описать файлы без метаданных этой модели (\(remaining))") {
                    store.analyzeMissingAI()
                }.disabled(store.aiAnalyzingID != nil)
            }
            Text("Поиск по смыслу отправляет запрос и текстовые сведения о карточках из выбранной папки или библиотеки.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Настройки").font(.title2.weight(.semibold))
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 22).padding(.vertical, 16)
            Form {
                AIConnectionSettings(connection: store.aiConnection)
                if store.aiConnection.isConfigured {
                    aiAnalysisSection
                }
                Section("Оверлей") {
                    Picker("Глобальное сочетание", selection: $overlay.shortcut) {
                        ForEach(OverlayShortcut.allCases) { Text($0.label).tag($0) }
                    }
                    if let issue = overlay.shortcutError { Text(issue).font(.caption).foregroundStyle(.red) }
                    LabeledContent("Затемнение экрана") {
                        Slider(value: $overlay.dimAmount, in: 0...0.95, step: 0.01).frame(width: 155)
                        Text(overlay.dimAmount, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 38)
                    }
                }
                Section("Библиотека") {
                    Picker("Оформление панелей", selection: $theme) {
                        Text("Светлое").tag("light"); Text("Тёмное").tag("dark"); Text("Системное").tag("system")
                    }
                    LabeledContent("Размер миниатюр") {
                        GalleryZoomSlider().frame(width: 165)
                    }
                    Toggle("Полка с папками", isOn: $showShelf)
                    Toggle("Названия и формат под изображениями", isOn: $captions)
                }
                Section("Импорт") {
                    Toggle("Распознавать содержимое на Mac", isOn: $analyze)
                    Text("Apple Vision в фоне подбирает теги, распознаёт надписи для поиска и сравнивает изображения. Обработка выполняется на Mac.").font(.caption).foregroundStyle(.secondary)
                    Button("Показать хранилище в Finder") { openOutside(.directory(store.root)) }
                    if let extensionFolder = browserExtensionFolder {
                        LabeledContent("Сохранение из браузера") {
                            Button("Показать расширение") {
                                let failures = PageCaptureBridge.registerInstalledBrowsers()
                                if failures.isEmpty { openOutside(.directory(extensionFolder)) }
                                else { store.errorMessage = "Не удалось подключить расширение для " + failures.joined(separator: ", ") }
                            }
                        }
                        Text("В Chrome откройте chrome://extensions, включите режим разработчика и загрузите распакованную папку BrowserExtension. Нажмите значок Folio, чтобы сохранить страницу. Правый клик на изображении позволяет сохранить его отдельно.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if store.items.contains(where: \.isStarter) {
                        Button("Убрать стартовую подборку…") { confirmRemove = true }
                    }
                }
            }.formStyle(.grouped).scrollIndicators(.never)
        }
        .frame(width: 474, height: min(620, (NSScreen.main?.visibleFrame.height ?? 800) - 60))
        .onChange(of: analyze) { if analyze { store.resumeImageAnalysis() } }
        .alert("Убрать стартовую подборку Folio?", isPresented: $confirmRemove) {
            Button("Отмена", role: .cancel) {}
            Button("Убрать подборку", role: .destructive) { store.removeStarterItems() }
        } message: { Text("Будут удалены примеры из комплекта приложения. Импортированные вами файлы сохранятся.") }
    }
}
