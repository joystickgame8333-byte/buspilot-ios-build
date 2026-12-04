import Foundation
import SQLite3
import zlib

enum LabInputError: LocalizedError {
    case unexpectedFile, excessiveSize, invalidCache, invalidEnvelope, invalidAudio, invalidText, invalidPNG, noRoads

    var errorDescription: String? {
        switch self {
        case .unexpectedFile: "סוג הקובץ אינו מתאים לבדיקה שנבחרה."
        case .excessiveSize: "הקובץ גדול מדי לבדיקה מקומית."
        case .invalidCache: "לא ניתן לקרוא את מסד האריחים."
        case .invalidEnvelope: "מבנה WZDF אינו תקין או אינו נתמך."
        case .invalidAudio: "לא ניתן לפענח את קובץ השמע."
        case .invalidText: "לא נמצא מילון טקסט תקין בקידוד UTF-8."
        case .invalidPNG: "לא ניתן לקרוא את תמונת ה־PNG."
        case .noRoads: "לא נמצאו במטמון מקטעי כביש בתוואי הנתמך."
        }
    }
}

struct CacheEnvelope {
    static let maximumPayload = 256 * 1024

    let bytes: Data
    let sectionCount: Int
    let ranges: [Range<Int>]
    private let offsets: [Int]

    init(_ blob: Data) throws {
        guard blob.count >= 22, blob.count <= Self.maximumPayload + 20,
              blob.prefix(4) == Data([87, 90, 68, 70]),
              blob.littleWord(4) == 1, blob.littleWord(8) == 0x0003_0000,
              Int(blob.littleWord(12)) == blob.count - 20 else { throw LabInputError.invalidEnvelope }
        let length = Int(blob.littleWord(16))
        guard (12...Self.maximumPayload).contains(length) else { throw LabInputError.invalidEnvelope }
        var decoded = Data(count: length)
        var targetLength = uLongf(length)
        var inputLength = uLong(blob.count - 20)
        let status = decoded.withUnsafeMutableBytes { target in
            blob.withUnsafeBytes { source in
                uncompress2(target.bindMemory(to: Bytef.self).baseAddress, &targetLength,
                            source.bindMemory(to: Bytef.self).baseAddress?.advanced(by: 20), &inputLength)
            }
        }
        guard status == Z_OK, Int(targetLength) == length, Int(inputLength) == blob.count - 20
        else { throw LabInputError.invalidEnvelope }
        bytes = decoded
        let count = Int(decoded.littleWord(0))
        sectionCount = count
        let directoryStart = (count + 2) * 4
        guard [28, 46].contains(count), decoded.littleWord(4) == 2, directoryStart < decoded.count else {
            ranges = []
            offsets = []
            return
        }
        let boundaries = (0..<count).map { Int(decoded.littleWord(8 + $0 * 4)) }
        guard let first = boundaries.first, let last = boundaries.last, first == 1, last <= decoded.count - directoryStart,
              decoded.count - directoryStart - last <= 3,
              zip(boundaries, boundaries.dropFirst()).allSatisfy({ $0.0 <= $0.1 }) else {
            ranges = []
            offsets = []
            return
        }
        offsets = [0] + boundaries
        ranges = zip(boundaries, boundaries.dropFirst()).map { (directoryStart + $0.0)..<(directoryStart + $0.1) }
    }

    func section(_ number: Int) -> Range<Int>? {
        guard number >= 0, number + 1 < offsets.count else { return nil }
        let offset = offsets[number]
        let size = offsets[number + 1] - offset
        let aligned = (offset + 3) & ~3
        let start = (sectionCount + 2) * 4 + aligned
        guard start <= bytes.count, size <= bytes.count - start else { return nil }
        return start..<(start + size)
    }

    // Observed 16-byte records in section 25. The remaining attributes and any road links are unknown.
    var regionalPoints: [CachePoint] {
        guard sectionCount == 46, ranges.count > 24 else { return [] }
        let span = ranges[24]
        guard !span.isEmpty, span.count.isMultiple(of: 16) else { return [] }
        var result = [CachePoint]()
        for cursor in stride(from: span.lowerBound, to: span.upperBound, by: 16) {
            let lon = Int32(bitPattern: bytes.littleWord(cursor))
            let lat = Int32(bitPattern: bytes.littleWord(cursor + 4))
            guard (34_000_000...36_000_000).contains(lon), (29_000_000...34_000_000).contains(lat),
                  bytes.littleWord(cursor + 12) <= 65_535 else { return [] }
            result.append(CachePoint(latMicro: lat, lonMicro: lon))
        }
        return result
    }
}

struct CachePoint: Codable, Hashable, Sendable {
    let latMicro: Int32
    let lonMicro: Int32
    var lat: Double { Double(latMicro) / 1_000_000 }
    var lon: Double { Double(lonMicro) / 1_000_000 }
}

struct CacheAudit: Sendable {
    let rows: Int
    let decoded: Int
    let directories: Int
    let maxPayloadBytes: Int
    let observations: Int
    let points: [CachePoint]
}

enum CacheDatabase {
    static let fileLimit = 48 * 1024 * 1024

    static func inspect(_ file: URL) throws -> CacheAudit {
        var directories = 0, maxBytes = 0, observations = 0
        var points = Set<CachePoint>()
        let counts = try scan(file) { _, envelope in
            maxBytes = max(maxBytes, envelope.bytes.count)
            if !envelope.ranges.isEmpty { directories += 1 }
            let block = envelope.regionalPoints
            observations += block.count
            points.formUnion(block)
            guard points.count <= 20_000 else { throw LabInputError.invalidCache }
        }
        guard counts.decoded > 0 else { throw LabInputError.invalidCache }
        return CacheAudit(rows: counts.rows, decoded: counts.decoded, directories: directories,
                          maxPayloadBytes: maxBytes, observations: observations,
                          points: points.sorted { ($0.latMicro, $0.lonMicro) < ($1.latMicro, $1.lonMicro) })
    }

    static func scan(_ file: URL, select: (Int) -> Bool = { _ in true },
                     progress: ((Int, Int) -> Void)? = nil,
                     visit: (Int, CacheEnvelope) throws -> Void) throws -> (rows: Int, decoded: Int) {
        var rawDatabase: OpaquePointer?
        let code = sqlite3_open_v2(file.absoluteString + "?mode=ro&immutable=1", &rawDatabase,
                                   SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let rawDatabase { sqlite3_close(rawDatabase) } }
        guard code == SQLITE_OK, let db = rawDatabase else { throw diagnostic(rawDatabase, code) }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(fileLimit))
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
            throw LabInputError.invalidCache
        }
        let schema = try prepare(db, "SELECT type,wr,strict FROM pragma_table_list WHERE schema='main' AND name='tiles_table'")
        let ordinary = sqlite3_step(schema) == SQLITE_ROW && sqlite3_column_text(schema, 0)
            .map { String(cString: $0) } == "table"
        sqlite3_finalize(schema)
        guard ordinary else { throw CacheReadError.missingTable }

        var total: Int?
        if let progress {
            let count = try prepare(db, "SELECT count(*) FROM (SELECT 1 FROM main.tiles_table LIMIT 10001)")
            defer { sqlite3_finalize(count) }
            guard sqlite3_step(count) == SQLITE_ROW else { throw diagnostic(db, sqlite3_errcode(db)) }
            let expected = Int(sqlite3_column_int64(count, 0))
            guard (1...10_000).contains(expected) else { throw CacheReadError.unsupportedRowCount(expected) }
            total = expected
            progress(0, expected)
        }

        let query = try prepare(db, "SELECT id,data FROM main.tiles_table LIMIT 10001")
        defer { sqlite3_finalize(query) }
        var rows = 0, decoded = 0
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw diagnostic(db, status) }
            guard rows < 10_000 else { throw CacheReadError.unsupportedRowCount(rows + 1) }
            rows += 1
            if let total, rows.isMultiple(of: 64) { progress?(rows, total) }
            let id = Int(sqlite3_column_int64(query, 0))
            guard select(id) else { continue }
            let length = Int(sqlite3_column_bytes(query, 1))
            guard sqlite3_column_type(query, 1) == SQLITE_BLOB,
                  (22...(CacheEnvelope.maximumPayload + 20)).contains(length),
                  let raw = sqlite3_column_blob(query, 1),
                  let envelope = try? CacheEnvelope(Data(bytes: raw, count: length)) else { continue }
            decoded += 1
            try visit(id, envelope)
        }
        guard rows > 0 else { throw CacheReadError.unsupportedRowCount(rows) }
        if let total { progress?(rows, total) }
        return (rows, decoded)
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
            if let query { sqlite3_finalize(query) }
            throw diagnostic(db, sqlite3_errcode(db))
        }
        return query
    }

    private static func diagnostic(_ db: OpaquePointer?, _ code: Int32) -> CacheReadError {
        let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite"
        return .sqlite(code, message)
    }
}

enum CacheReadError: LocalizedError {
    case missingTable, unsupportedRowCount(Int), sqlite(Int32, String)

    var errorDescription: String? {
        switch self {
        case .missingTable: "במסד הנתונים חסרה טבלת האריחים tiles_table."
        case .unsupportedRowCount(let count): "מספר רשומות האריחים אינו נתמך: \(count)."
        case .sqlite(let code, let message): "SQLite (\(code)): \(message)"
        }
    }
}

private extension Data {
    func littleWord(_ offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
