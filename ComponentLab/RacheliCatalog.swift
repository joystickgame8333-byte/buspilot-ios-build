import Foundation
import SQLite3

enum RacheliCategory: String, CaseIterable {
    case turn, distance, roundabout, other

    var title: String {
        switch self {
        case .turn: "פניות"
        case .distance: "מרחקים"
        case .roundabout: "כיכרות ויציאות"
        case .other: "הקלטות נוספות"
        }
    }
}

struct RacheliClip: Codable, Identifiable, Sendable {
    let phrase: String
    let bytes: Data
    var id: String { phrase }

    var category: RacheliCategory {
        let words = RacheliCatalog.key(phrase).split(separator: " ")
        if words.contains("בככר") || words.contains("ביציאה") { return .roundabout }
        if words.contains(where: {
            ["מטר", "מטרים", "קילומטר", "קילומטרים", "מיל", "מייל", "רגל", "פיט", "יארד"].contains($0)
        }) {
            return .distance
        }
        if words.contains(where: { ["פנה", "פנית", "הצמד", "סטה", "ישר", "צא"].contains($0) }),
           !words.contains("במשך") {
            return .turn
        }
        return .other
    }
}

struct RacheliCatalog: Sendable {
    static let clipLimit = 500
    static let clipByteLimit = 512 * 1024
    static let packByteLimit = 24 * 1024 * 1024
    let clips: [RacheliClip]
    private let byKey: [String: RacheliClip]

    init(_ clips: [RacheliClip]) throws {
        guard (1...Self.clipLimit).contains(clips.count),
              Set(clips.map(\.phrase)).count == clips.count,
              clips.reduce(0, { $0 + $1.bytes.count }) <= Self.packByteLimit,
              clips.allSatisfy({ !$0.bytes.isEmpty && $0.bytes.count <= Self.clipByteLimit
                  && !$0.phrase.isEmpty && $0.phrase.utf8.count <= 1024 && !$0.phrase.contains("\0") })
        else { throw RacheliError.invalidPack }
        self.clips = clips
        var index: [String: RacheliClip] = [:]
        for clip in clips where index[Self.key(clip.phrase)] == nil {
            index[Self.key(clip.phrase)] = clip
        }
        byKey = index
    }

    func playlist(text: String, parts: [String]? = nil) -> [RacheliClip]? {
        if let exact = recording(for: text) { return [exact] }
        guard let parts, !parts.isEmpty else { return nil }
        let matches = parts.compactMap { recording(for: $0) }
        return matches.count == parts.count ? matches : nil
    }

    private func recording(for text: String) -> RacheliClip? {
        let key = Self.key(text)
        if let exact = byKey[key] { return exact }
        // Equivalent roundabout wording. Keep the exit, destination, and any later maneuver.
        let enter = "היכנס לככר וצא ביציאה "
        let exit = "בככר צא ביציאה "
        let wording = key.hasPrefix(enter) ? exit + key.dropFirst(enter.count) : key
        if let exact = byKey[wording] { return exact }
        let numbered = exit + "מספר "
        guard wording.hasPrefix(numbered) else { return nil }
        let fields = wording.dropFirst(numbered.count).split(separator: " ", maxSplits: 1)
        let ordinals = ["הראשונה", "השניה", "השלישית", "הרביעית", "החמישית", "הששית", "השביעית"]
        guard let first = fields.first, let exitNumber = Int(first), (1...ordinals.count).contains(exitNumber)
        else { return nil }
        return byKey[([exit + ordinals[exitNumber - 1]] + fields.dropFirst().map(String.init)).joined(separator: " ")]
    }

    static func key(_ text: String) -> String {
        let unpointed = text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            !CharacterSet.nonBaseCharacters.contains($0)
        }
        let words = String(String.UnicodeScalarView(unpointed)).components(separatedBy: CharacterSet.alphanumerics.inverted)
        return words.filter { !$0.isEmpty }.map { word in
            switch word {
            case "בכיכר": "בככר"
            case "לכיכר": "לככר"
            case "פניית": "פנית"
            case "השנייה": "השניה"
            case "השישית": "הששית"
            case "מאתיים": "מאתים"
            case "שד": "שדרות"
            default: word
            }
        }.joined(separator: " ")
    }
}

enum RacheliError: LocalizedError {
    case invalidPack, invalidRecording, playback

    var errorDescription: String? {
        switch self {
        case .invalidPack: "יש לבחור ארכיון ZIP תקין שמכיל את tts.db ואת תיקיית Racheli."
        case .invalidRecording: "לפחות הקלטה אחת בארכיון אינה ניתנת לניגון."
        case .playback: "לא ניתן לנגן את ההקלטה."
        }
    }
}

enum RacheliIndex {
    static let cachePath = "Library/Caches/tts/"
    static let clipPath = cachePath + "database/Racheli/"
    static let databasePath = cachePath + "tts.db"

    static func read(_ url: URL) throws -> [(phrase: String, path: String)] {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.absoluteString + "?mode=ro&immutable=1", &handle,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard status == SQLITE_OK, let db = handle else { throw RacheliError.invalidPack }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 8192)
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK
        else { throw RacheliError.invalidPack }
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        let sql = """
            SELECT text, path FROM Racheli
            WHERE storage_type = 2 AND data IS NULL
            AND EXISTS (SELECT 1 FROM pragma_table_list WHERE name = 'Racheli' AND type = 'table')
            ORDER BY text
            LIMIT \(RacheliCatalog.clipLimit + 1)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { throw RacheliError.invalidPack }
        var entries: [(String, String)] = []
        var files = Set<String>()
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let phrase = string(query, column: 0),
                  let path = string(query, column: 1),
                  path.hasPrefix("database//Racheli//")
            else { throw RacheliError.invalidPack }
            let name = String(path.dropFirst("database//Racheli//".count))
            guard name.range(of: #"^[0-9]+-[0-9]+-[0-9]+\.tts$"#, options: .regularExpression) != nil,
                  files.insert(name).inserted else { throw RacheliError.invalidPack }
            entries.append((phrase, clipPath + name))
        }
        guard (1...RacheliCatalog.clipLimit).contains(entries.count) else { throw RacheliError.invalidPack }
        return entries
    }

    private static func string(_ query: OpaquePointer?, column: Int32) -> String? {
        let length = Int(sqlite3_column_bytes(query, column))
        guard sqlite3_column_type(query, column) == SQLITE_TEXT, (1...1024).contains(length),
              let bytes = sqlite3_column_text(query, column) else { return nil }
        let value = String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8)
        return value.flatMap { $0.contains("\0") ? nil : $0 }
    }
}
