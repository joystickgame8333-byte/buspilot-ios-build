import AVFoundation
import Foundation

func check(_ value: @autoclosure () -> Bool, _ label: String) {
    guard value() else { fatalError(label) }
}

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let database = input.appendingPathComponent("ComponentTestCache.db")
let cache = try CacheDatabase.inspect(database)
check(cache.rows == 4 && cache.decoded == 2 && cache.directories == 2, "Reject truncated and non-WZDF records")
check(cache.observations == 2 && cache.points.count == 1, "Validate coordinates and remove duplicates")
check(cache.points.first == CachePoint(latMicro: 31_525_000, lonMicro: 35_105_000), "Coordinate order")
print("PASS tile lab: counted four rows, decompressed two valid envelopes, deduplicated one point")

let roadFixture = input.appendingPathComponent("ComponentTestRoads.db")
let roadMap = try WZDFRoadMap.read(roadFixture, corridor: WZDFBounds(west: 35_100_000, south: 31_520_000,
                                                                      east: 35_110_000, north: 31_530_000))
check(roadMap.tileCount == 1 && roadMap.roads.count == 2, "Reject invalid point and shape references")
let detailed = roadMap.roads[0]
check(detailed.number == "60" && detailed.name == "60 דרך ניסוי", "Resolve UTF-8 street name and route number")
check(detailed.vertices == [CachePoint(latMicro: 31_521_000, lonMicro: 35_101_000),
                            CachePoint(latMicro: 31_521_800, lonMicro: 35_102_300),
                            CachePoint(latMicro: 31_522_500, lonMicro: 35_102_100),
                            CachePoint(latMicro: 31_522_800, lonMicro: 35_103_600)],
      "Decode signed shape deltas and append the road endpoint")
check(roadMap.roads[1].roundabout && roadMap.roads[1].name == "רחוב הבדיקה", "Resolve roundabout flags")
check(roadMap.areas.map(\.kind) == [.building, .vegetation], "Read building and named vegetation boundaries")
check(roadMap.areas.allSatisfy { $0.vertices.count == 4 && $0.vertices.first == $0.vertices.last },
      "Close polygon rings after validating the tile references")
print("PASS WZDF roads: endpoints, signed shapes, UTF-8 street/number, roundabout and malformed references")

let dictionary = try DictionaryAudit(Data(contentsOf: input.appendingPathComponent("ComponentTestDictionary.txt")))
check(dictionary.entries == 3 && dictionary.unique == 2 && dictionary.stringSlots == 1
      && dictionary.integerSlots == 1, "Only inspect valid lines, percent slots, and duplicates")
print("PASS dictionary lab: classified entries, duplicate keys and placeholders")

let shield = try LabLocalFile.shield(Data(contentsOf: input.appendingPathComponent("ComponentTestShield.png")))
check(shield.width == 24 && shield.height == 16, "PNG decoder must return actual decoded dimensions")
print("PASS shield lab: decoded the synthetic PNG")

let songURL = input.appendingPathComponent("ComponentTestTone.mp3")
let song = try AVAudioFile(forReading: songURL)
let frames = AVAudioFrameCount(song.length)
let buffer = AVAudioPCMBuffer(pcmFormat: song.processingFormat, frameCapacity: frames)!
try song.read(into: buffer)
check(buffer.frameLength > 1000, "Native audio decode must produce PCM frames")
let samples = UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength))
check(samples.contains { abs($0) > 0.001 }, "Native decode must produce non-silent samples")
print("PASS audio lab: AVAudioFile decoded \(buffer.frameLength) PCM frames from the synthetic MP3")

let racheliRows = try RacheliIndex.read(input.appendingPathComponent("ComponentTestRacheli.db"))
check(racheliRows.count == 5 && racheliRows.allSatisfy { $0.path.hasPrefix(RacheliIndex.clipPath) },
      "Read only the indexed recording paths")
let toneBytes = try Data(contentsOf: songURL)
let catalog = try RacheliCatalog(racheliRows.map { RacheliClip(phrase: $0.phrase, bytes: toneBytes) })
check(catalog.clips.filter { $0.category == .turn }.count == 1, "Turn classification")
check(catalog.clips.filter { $0.category == .distance }.count == 1, "Distance classification")
check(RacheliClip(phrase: "בעוד חצי מיל", bytes: toneBytes).category == .distance, "Imperial distance classification")
check(catalog.clips.filter { $0.category == .roundabout }.count == 2, "Roundabout classification")
check(catalog.clips.filter { $0.category == .other }.count == 1, "Other classification")
check(catalog.playlist(text: "פנה ימינה")?.count == 1, "Match a pointed recording")
check(catalog.playlist(text: "", parts: ["בעוד 200 מטרים", "פנה ימינה"])?.count == 2, "Compose a complete advance cue")
check(catalog.playlist(text: "", parts: ["בעוד 190 מטרים", "פנה ימינה"]) == nil, "Never invent a distance")
check(catalog.playlist(text: "פנה שמאלה") == nil, "Never use a right recording for left guidance")
check(catalog.playlist(text: "פנה ימינה אל גילה") == nil, "Keep street names")
check(catalog.playlist(text: "דרך הנתיב הימני פנה ימינה") == nil, "Keep lane directions")
check(catalog.playlist(text: "פנה ימינה. לאחר מכן המשך ישר") == nil, "Keep linked maneuvers")
check(catalog.playlist(text: "היכנס לכיכר וצא ביציאה השנייה אל שדרות כלב בן יפונה")?.count == 1,
      "Match equivalent roundabout wording, including its road")
check(catalog.playlist(text: "בכיכר, צא ביציאה מספר 2 אל 3268")?.count == 1,
      "Match a recording of the specified roundabout exit")
check(catalog.playlist(text: "היכנס לכיכר וצא ביציאה השלישית אל 3268") == nil, "Never substitute an exit")
print("PASS Racheli: index, categories, equivalent Hebrew, complete advance cue and strict fallback")
