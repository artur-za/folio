import SwiftUI

struct QueryFilterPopover: View {
    @Binding var query: LibraryQuery
    let folders: [LibraryFolder]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Фильтры").font(.headline)
                Spacer()
                if !query.conditions.isEmpty {
                    Button("Сбросить") { query.conditions = [] }.font(.callout)
                }
            }
            QueryFilters(query: $query, folders: folders)
            HStack {
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 380)
        .foregroundStyle(.primary)
    }
}

struct QueryFilters: View {
    @Binding var query: LibraryQuery
    let folders: [LibraryFolder]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !query.conditions.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(query.conditions.enumerated()), id: \.offset) { index, condition in
                            HStack(spacing: 8) {
                                conditionInput(condition, at: index)
                                Spacer(minLength: 0)
                                Button {
                                    query.conditions.remove(at: index)
                                } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Убрать условие «\(condition.title)»")
                            }.frame(minHeight: 28)
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(187, CGFloat(query.conditions.count) * 35 - 7))
            }
            Menu {
                ForEach(QueryOrientation.allCases, id: \.self) { orientation in
                    Button(orientation.title) { append(.orientation(orientation)) }
                }
                Divider()
                Button("Тег") { append(.tag("")) }
                Button("Формат файла") { append(.format("PNG")) }
                Button("Домен страницы") { append(.sourceDomain("")) }
                Button("Текст на изображении") { append(.recognizedText("")) }
                Button("Близкий цвет") { append(.nearColor("#C88F71")) }
                Menu("В папке") {
                    ForEach(folders.filter { $0.rule == nil }) { folder in
                        Button(folder.name) { append(.folder(folder.id)) }
                    }
                }.disabled(!folders.contains { $0.rule == nil })
                Divider()
                Button("В избранном") { append(.favorites) }
                Button("За последние 7 дней") { append(.recent) }
                Button("Без своих тегов") { append(.untagged) }
            } label: {
                Label("Добавить условие", systemImage: "plus")
            }
            .fixedSize()
        }
    }

    private func append(_ condition: QueryCondition) {
        if query.conditions.contains(condition) { return }
        // A single orientation is sufficient; a second distinct one would match no images.
        if case .orientation = condition, let index = query.conditions.firstIndex(where: {
            if case .orientation = $0 { return true }; return false
        }) { query.conditions[index] = condition }
        else { query.conditions.append(condition) }
    }

    private func update(_ condition: QueryCondition, at index: Int) {
        guard query.conditions.indices.contains(index) else { return }
        query.conditions[index] = condition
    }

    @ViewBuilder
    private func conditionInput(_ condition: QueryCondition, at index: Int) -> some View {
        switch condition {
        case .orientation(let current):
            Picker("Ориентация", selection: Binding(get: { current }, set: { update(.orientation($0), at: index) })) {
                ForEach(QueryOrientation.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        case .tag(let value): field("Тег", "Типографика", value, make: QueryCondition.tag, at: index)
        case .format(let value): field("Формат", "PNG", value, make: QueryCondition.format, at: index)
        case .sourceDomain(let value): field("Домен", "example.com", value, make: QueryCondition.sourceDomain, at: index)
        case .recognizedText(let value): field("Текст на изображении", "Checkout", value, make: QueryCondition.recognizedText, at: index)
        case .nearColor(let value):
            HStack(spacing: 6) {
                field("Близкий цвет", "#C88F71", value, make: QueryCondition.nearColor, at: index)
                ColorPicker("Образец цвета", selection: Binding(get: { Color(folioHex: value) }, set: { color in
                    guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                    let hex = String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                                     Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
                    update(.nearColor(hex), at: index)
                }), supportsOpacity: false).labelsHidden()
            }
        case .folder(let id):
            Label(folders.first { $0.id == id }?.name ?? "Удалённая папка", systemImage: "folder")
                .help("Только изображения этой папки")
        default:
            Label(condition.title, systemImage: condition == .favorites ? "heart" : "line.3.horizontal.decrease")
        }
    }

    private func field(_ label: String, _ prompt: String, _ value: String,
                       make: @escaping (String) -> QueryCondition, at index: Int) -> some View {
        HStack(spacing: 7) {
            Text(label).font(.callout).fixedSize()
            TextField(prompt, text: Binding(get: { value }, set: { update(make($0), at: index) }))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }
}
