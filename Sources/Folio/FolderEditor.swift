import SwiftUI

struct FolderEditor: View {
    let store: LibraryStore
    let folder: LibraryFolder?
    let onSave: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var isSmart: Bool
    @State private var query: LibraryQuery
    @State private var tintHex: String?
    @FocusState private var nameFocused: Bool

    init(store: LibraryStore, folder: LibraryFolder?, initialQuery: LibraryQuery? = nil, onSave: @escaping (UUID) -> Void = { _ in }) {
        self.store = store
        self.onSave = onSave
        self.folder = folder
        _tintHex = State(initialValue: folder?.tintHex)
        let saved = initialQuery ?? folder?.rule?.libraryQuery
        _name = State(initialValue: folder?.name ?? String((initialQuery?.text ?? "").prefix(64)))
        _isSmart = State(initialValue: saved != nil)
        _query = State(initialValue: saved ?? LibraryQuery())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: isSmart ? "folder.badge.gearshape" : "folder.badge.plus").foregroundStyle(Palette.accent)
                Text(folder == nil ? "Новая папка" : "Изменить папку").font(.title2.weight(.semibold))
            }
            Picker("Тип", selection: $isSmart) { Text("Папка").tag(false); Text("Смарт-папка").tag(true) }.pickerStyle(.segmented)
            LabeledContent("Название") {
                TextField("Например, Типографика", text: $name).textFieldStyle(.roundedBorder).focused($nameFocused)
            }
            LabeledContent("Цвет папки") {
                HStack(spacing: 6) {
                    Button("Авто") { tintHex = nil }.buttonStyle(.plain)
                        .font(.caption.weight(tintHex == nil ? .bold : .regular)).padding(.trailing, 4)
                    ForEach(Array(folderColors.enumerated()), id: \.offset) { index, value in
                        Button {
                            tintHex = value
                        } label: {
                            Circle().fill(Color(folioHex: value)).frame(width: 19, height: 19)
                                .overlay { if tintHex == value { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.black) } }
                        }.buttonStyle(.plain)
                            .accessibilityLabel(["Персиковый", "Шалфей", "Лавандовый", "Голубой", "Охра", "Бежевый", "Стальной"][index])
                    }
                }
            }
            if isSmart {
                Divider()
                TextField("Поиск по тексту, OCR и метаданным", text: $query.text)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Поисковый запрос")
                QueryFilters(query: $query, folders: store.folders.filter { $0.id != folder?.id })
                Text("Папка обновляется, когда изображение соответствует всем условиям.")
                    .font(.caption).foregroundStyle(.secondary)

            }
            Divider()
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(folder == nil ? "Создать" : "Сохранить") {
                    let rule = isSmart ? query.smartRule : nil
                    if let id = folder?.id {
                        store.updateFolder(id, name: name, rule: rule, tintHex: tintHex)
                        if store.errorMessage == nil { dismiss() }
                    } else if let id = store.createFolder(name: name, rule: rule, tintHex: tintHex) {
                        onSave(id)
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (isSmart && !query.isValid))
            }
        }.padding(26).frame(width: 440).onAppear { nameFocused = true }
    }
}
