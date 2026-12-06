import Foundation

struct FieldLog {
    let id: UUID
    let url: URL

    init(id: UUID) throws {
        self.id = id
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("FieldTests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var privateDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(attributes)
        url = directory.appendingPathComponent(id.uuidString).appendingPathExtension("jsonl")
    }

    func append(_ observation: FieldObservation) throws {
        var data = try JSONEncoder().encode(observation)
        data.append(0x0A)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        }
    }
}
