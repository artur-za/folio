import SwiftUI

struct AIConnectionSettings: View {
    let connection: AIConnection
    @State private var key = ""
    @State private var model: String
    @State private var choices: [String] = []
    @State private var message: String?
    @State private var working: Task<Void, Never>?

    init(connection: AIConnection) {
        self.connection = connection
        _model = State(initialValue: connection.model)
    }

    var body: some View {
        Section("OpenAI") {
            if connection.isConfigured {
                LabeledContent("Подключена модель", value: connection.model)
            }
            SecureField(connection.isConfigured ? "Новый API-ключ" : "API-ключ OpenAI", text: $key)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("API-ключ OpenAI")
                .onChange(of: key) { choices = []; message = nil }
            HStack {
                TextField("API ID модели", text: $model)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("API ID модели")
                if !choices.isEmpty {
                    Menu("Выбрать") {
                        ForEach(choices, id: \.self) { id in
                            Button(id) { model = id; message = nil }
                        }
                    }.fixedSize().accessibilityLabel("Доступные модели")
                }
            }
            Text("Ключ хранится в Связке ключей macOS. Для фото и видеокадров выберите модель с поддержкой изображений и Responses API.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Список моделей") {
                    run {
                        choices = try await connection.availableModels(key: key)
                        if choices.isEmpty { message = "Этот ключ вернул пустой список моделей." }
                    }
                }.disabled(key.isEmpty && !connection.isConfigured)
                Button(connection.isConfigured ? "Сохранить" : "Подключить") {
                    run {
                        try await connection.connect(key: key, model: model)
                        key = ""
                        model = connection.model
                    }
                }
                .disabled((key.isEmpty && !connection.isConfigured) || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                if working != nil { ProgressView().controlSize(.small) }
                if connection.isConfigured {
                    Button("Удалить ключ", role: .destructive) {
                        run {
                            try await connection.disconnect()
                            key = ""
                            model = connection.model
                            choices = []
                        }
                    }
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .disabled(working != nil || connection.isSaving)
        .onDisappear {
            working?.cancel()
            key = ""
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard working == nil else { return }
        message = nil
        working = Task { @MainActor in
            defer { working = nil }
            do { try await operation() }
            catch ConnectionError.unavailableModel(let available) {
                guard !Task.isCancelled else { return }
                choices = available
                message = ConnectionError.unavailableModel(available).localizedDescription
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
