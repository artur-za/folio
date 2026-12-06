import Foundation
import SQLite3

/// Each edit updates only the affected rows. A commit can include a folder and its membership changes.
final class LibraryDatabase {
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure
            sqlite3_close(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, 2000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS folders (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY)")
    }

    deinit { sqlite3_close(db) }

    private var failure: LibraryFailure { .database(String(cString: sqlite3_errmsg(db))) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private func withStatement<T>(_ sql: String, _ block: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else { throw failure }
        defer { sqlite3_finalize(statement) }
        return try block(statement)
    }

    func transaction(_ changes: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try changes()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func allItems() throws -> [LibraryItem] { try read("SELECT payload FROM items ORDER BY rowid DESC") }
    func allFolders() throws -> [LibraryFolder] { try read("SELECT payload FROM folders ORDER BY rowid") }

    private func read<T: Decodable>(_ sql: String) throws -> [T] {
        try withStatement(sql) { statement in
            var values: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return values
                case SQLITE_ROW:
                    guard let blob = sqlite3_column_blob(statement, 0) else { throw failure }
                    let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))
                    values.append(try decoder.decode(T.self, from: data))
                default: throw failure
                }
            }
        }
    }

    func put(_ item: LibraryItem) throws { try put(item, id: item.id, table: "items") }
    func put(_ folder: LibraryFolder) throws { try put(folder, id: folder.id, table: "folders") }

    private func put<T: Encodable>(_ value: T, id: UUID, table: String) throws {
        let data = try encoder.encode(value)
        try withStatement("INSERT INTO \(table)(id,payload) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload") { statement in
            sqlite3_bind_text(statement, 1, id.uuidString, -1, transient)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func deleteItem(_ id: UUID) throws { try delete(id, table: "items") }
    func deleteFolder(_ id: UUID) throws { try delete(id, table: "folders") }

    private func delete(_ id: UUID, table: String) throws {
        try withStatement("DELETE FROM \(table) WHERE id=?") { statement in
            sqlite3_bind_text(statement, 1, id.uuidString, -1, transient)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func hasFlag(_ key: String) throws -> Bool {
        try withStatement("SELECT 1 FROM settings WHERE key=?") { statement in
            sqlite3_bind_text(statement, 1, key, -1, transient)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func setFlag(_ key: String) throws {
        try withStatement("INSERT OR IGNORE INTO settings(key) VALUES(?)") { statement in
            sqlite3_bind_text(statement, 1, key, -1, transient)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }
}
