import Foundation
import Testing
@testable import CmuxSettings

@Suite("JSONConfigSnapshotCache")
struct JSONConfigSnapshotCacheTests {
    @Test func snapshotCacheInvalidatesOnExternalOverwriteDeletionAndSymlinkRetarget() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-settings-snapshot-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetA = tempDir.appendingPathComponent("a.json")
        let targetB = tempDir.appendingPathComponent("b.json")
        let linkURL = tempDir.appendingPathComponent("cmux.json")
        try Data(#"{"app":{"devWindowDisplay":"Display A"}}"#.utf8).write(to: targetA)
        try Data(#"{"app":{"devWindowDisplay":"Display B"}}"#.utf8).write(to: targetB)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetA)

        let store = JSONConfigStore(fileURL: linkURL)
        let key = JSONKey<String>(id: "app.devWindowDisplay", defaultValue: "default")
        #expect(store.snapshotValue(for: key) == "Display A")
        #expect(store.snapshotValue(for: key) == "Display A")

        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetB)
        #expect(store.snapshotValue(for: key) == "Display B")

        try Data(#"{"app":{"devWindowDisplay":"Display C"}}"#.utf8).write(to: targetB, options: [.atomic])
        #expect(store.snapshotValue(for: key) == "Display C")

        try FileManager.default.removeItem(at: targetB)
        #expect(store.snapshotValue(for: key) == "default")
    }

    @Test func sanitizerHandlesCommentsTrailingCommasAndUnicodeWhitespace() throws {
        let sanitizer = JSONCSanitizer()
        let raw = "\u{feff}" + "{\n  // line comment\r\n  \"a\": \"http://x/*y*/\",\n  \"b\": [1, /* block */ ],\n  \"c\": { \"k\": true, // trailing\n  },\n}"
        let sanitized = try sanitizer.sanitize(Data(raw.utf8))
        let parsed = try #require(JSONSerialization.jsonObject(with: sanitized) as? [String: Any])
        #expect(parsed["a"] as? String == "http://x/*y*/")
        #expect(parsed["b"] as? [Int] == [1])
        #expect((parsed["c"] as? [String: Any])?["k"] as? Bool == true)

        let nbspTrailing = try sanitizer.sanitize(Data("{\"a\": [1,\u{00A0}]}".utf8))
        #expect(String(decoding: nbspTrailing, as: UTF8.self) == "{\"a\": [1\u{00A0}]}")

        var threwUnterminated = false
        do {
            _ = try sanitizer.sanitize(Data("{\"a\": 1} /*/".utf8))
        } catch JSONCSanitizer.Failure.unterminatedBlockComment {
            threwUnterminated = true
        }
        #expect(threwUnterminated)

        var threwEncoding = false
        do {
            _ = try sanitizer.sanitize(Data([0x80, 0xC0, 0xFF]))
        } catch JSONCSanitizer.Failure.invalidTextEncoding {
            threwEncoding = true
        }
        #expect(threwEncoding)
    }
}
