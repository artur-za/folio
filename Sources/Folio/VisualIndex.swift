import Accelerate
import Foundation
import ImageIO
import SQLite3
import Vision

struct VisualIndexSummary {
    var text: String?
    var hasFeature: Bool
    var isComplete: Bool { text != nil && hasFeature }
}

/// Versioned derived data lives alongside the catalog. Only text and completion flags
/// leave this actor. A similarity query streams one feature vector at a time from SQLite.
actor VisualIndex {
    private let url: URL
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    // Bump when changing the feature-print revision, crop method, or recognition settings.
    private let version: Int32 = 1

    init(url: URL) { self.url = url }
    deinit { sqlite3_close(db) }

    private func prepareDatabase() throws {
        if db != nil { return }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure
            sqlite3_close(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, 2000)
        do {
            try execute("""
                CREATE TABLE IF NOT EXISTS visual_index (
                    id TEXT PRIMARY KEY, version INTEGER NOT NULL, recognized TEXT, feature BLOB
                );
                CREATE TRIGGER IF NOT EXISTS remove_visual_index AFTER DELETE ON items
                BEGIN DELETE FROM visual_index WHERE id=OLD.id; END;
                """)
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    private var failure: LibraryFailure { .database(String(cString: sqlite3_errmsg(db))) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK, let handle else { throw failure }
        defer { sqlite3_finalize(handle) }
        return try body(handle)
    }

    func summaries() throws -> [UUID: VisualIndexSummary] {
        try prepareDatabase()
        return try statement("SELECT id, recognized, feature IS NOT NULL FROM visual_index WHERE version=?") { row in
            sqlite3_bind_int(row, 1, version)
            var found: [UUID: VisualIndexSummary] = [:]
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return found
                case SQLITE_ROW:
                    if let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) {
                        found[id] = VisualIndexSummary(text: sqlite3_column_text(row, 1).map { String(cString: $0) },
                                                       hasFeature: sqlite3_column_int(row, 2) != 0)
                    }
                default: throw failure
                }
            }
        }
    }

    func index(id: UUID, url: URL, previous: VisualIndexSummary?) throws -> VisualIndexSummary? {
        try prepareDatabase()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let orientation = CGImagePropertyOrientation(rawValue: properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
        let handler = VNImageRequestHandler(url: url, orientation: orientation)
        var text = previous?.text
        var feature: Data?
        if previous?.hasFeature != true {
            let request = VNGenerateImageFeaturePrintRequest()
            request.revision = VNGenerateImageFeaturePrintRequestRevision2
            request.imageCropAndScaleOption = .scaleFit
            if (try? handler.perform([request])) != nil, let observation = request.results?.first,
               observation.elementType == .float, observation.data.count == observation.elementCount * MemoryLayout<Float>.size {
                feature = observation.data
            }
        }
        if text == nil {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["ru-RU", "en-US"]
            request.usesLanguageCorrection = true
            if (try? handler.perform([request])) != nil {
                text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }
        }
        let hasFeature = feature != nil || previous?.hasFeature == true
        guard text != nil || hasFeature else { return nil }

        // If a reference is deleted while Vision is working, the SELECT inserts nothing.
        // Partial results survive independent OCR / feature-print failures and retry on launch.
        let saved = try statement("""
            INSERT INTO visual_index(id,version,recognized,feature)
            SELECT ?,?,?,? WHERE EXISTS(SELECT 1 FROM items WHERE id=?)
            ON CONFLICT(id) DO UPDATE SET version=excluded.version, recognized=excluded.recognized,
            feature=CASE WHEN visual_index.version=excluded.version THEN COALESCE(excluded.feature,visual_index.feature)
                         ELSE excluded.feature END
            """) { row in
            sqlite3_bind_text(row, 1, id.uuidString, -1, transient)
            sqlite3_bind_int(row, 2, version)
            if let text { sqlite3_bind_text(row, 3, text, -1, transient) }
            if let feature { _ = feature.withUnsafeBytes { sqlite3_bind_blob(row, 4, $0.baseAddress, Int32($0.count), transient) } }
            sqlite3_bind_text(row, 5, id.uuidString, -1, transient)
            guard sqlite3_step(row) == SQLITE_DONE else { throw failure }
            return sqlite3_changes(db) == 1
        }
        return saved ? VisualIndexSummary(text: text, hasFeature: hasFeature) : nil
    }

    func nearest(to id: UUID, limit: Int) throws -> [UUID] {
        guard limit > 0 else { return [] }
        try prepareDatabase()
        let source: [Float] = try statement("SELECT feature FROM visual_index WHERE id=? AND version=?") { row in
            sqlite3_bind_text(row, 1, id.uuidString, -1, transient)
            sqlite3_bind_int(row, 2, version)
            guard sqlite3_step(row) == SQLITE_ROW, let bytes = sqlite3_column_blob(row, 0) else { return [] }
            let size = Int(sqlite3_column_bytes(row, 0))
            guard size > 0, size.isMultiple(of: MemoryLayout<Float>.stride) else { return [] }
            var vector = [Float](repeating: 0, count: size / MemoryLayout<Float>.stride)
            _ = vector.withUnsafeMutableBytes { memcpy($0.baseAddress!, bytes, size) }
            return vector
        }
        guard !source.isEmpty else { return [] }

        return try statement("SELECT id, feature FROM visual_index WHERE id<>? AND version=? AND feature IS NOT NULL") { row in
            sqlite3_bind_text(row, 1, id.uuidString, -1, transient)
            sqlite3_bind_int(row, 2, version)
            var nearest: [(id: UUID, distance: Float)] = []
            var scratch = [Float](repeating: 0, count: source.count)
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return nearest.map(\.id)
                case SQLITE_ROW:
                    try Task.checkCancellation()
                    let size = Int(sqlite3_column_bytes(row, 1))
                    guard size == source.count * MemoryLayout<Float>.stride,
                          let blob = sqlite3_column_blob(row, 1) else { continue }
                    // SQLite BLOB pointers need not be float-aligned.
                    _ = scratch.withUnsafeMutableBytes { memcpy($0.baseAddress!, blob, size) }
                    var distance: Float = 0
                    vDSP_distancesq(source, 1, scratch, 1, &distance, vDSP_Length(source.count))
                    guard distance.isFinite, nearest.count < limit || distance < nearest.last!.distance,
                          let candidate = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else { continue }
                    let offset = nearest.firstIndex { $0.distance > distance } ?? nearest.endIndex
                    nearest.insert((candidate, distance), at: offset)
                    if nearest.count > limit { nearest.removeLast() }
                default: throw failure
                }
            }
        }
    }
}
