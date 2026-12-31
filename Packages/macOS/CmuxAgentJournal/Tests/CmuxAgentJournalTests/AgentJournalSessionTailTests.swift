import Foundation
import Testing
@testable import CmuxAgentJournal

@Suite("Agent journal session tails")
struct AgentJournalSessionTailTests {
    @Test("a session is ended only when its latest start was followed by an end")
    func endedFollowsLatestStart() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-journal-tail-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("journal.sqlite3")
        let store = try AgentJournalStore(databaseURL: url)
        defer {
            store.close()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        func append(
            _ kind: AgentJournalEventKind,
            _ session: String,
            at ms: Int64,
            subagent: Bool = false,
            source: String = "claude"
        ) throws {
            _ = try store.append(AgentJournalEventDraft(
                kind: kind,
                occurredAtMs: ms,
                source: source,
                agentKey: "claude_code",
                sessionId: session,
                workspaceId: UUID().uuidString,
                surfaceId: UUID().uuidString,
                isSubagent: subagent
            ))
        }
        // Killed mid-turn with the app.
        try append(.sessionStarted, "lost", at: 1_000)
        try append(.turnStarted, "lost", at: 2_000)
        // A newer subagent start for the same provider session cannot
        // replace the top-level session source.
        try append(.sessionStarted, "lost", at: 2_100, subagent: true, source: "subagent")
        // Quit normally.
        try append(.sessionStarted, "done", at: 1_000)
        try append(.sessionEnded, "done", at: 1_500)
        // Ended once, then resumed and killed.
        try append(.sessionStarted, "resumed", at: 1_000)
        try append(.sessionEnded, "resumed", at: 1_100)
        try append(.sessionStarted, "resumed", at: 1_200)
        // Ended before the window; a stray late event must not revive it.
        try append(.sessionStarted, "stray", at: 100)
        try append(.sessionEnded, "stray", at: 200)
        try append(.idleObserved, "stray", at: 2_500)
        // Subagent rows and old rows are ignored.
        try append(.turnStarted, "sub", at: 2_000, subagent: true)
        try append(.turnStarted, "old", at: 10)

        let tails = try store.sessionTails(occurredAtOrAfterMs: 500)
        let byId = Dictionary(uniqueKeysWithValues: tails.map { ($0.sessionId, $0) })
        #expect(Set(byId.keys) == ["lost", "done", "resumed", "stray"])
        #expect(byId["stray"]?.hasEnded == true)
        #expect(byId["lost"]?.hasEnded == false)
        #expect(byId["lost"]?.lastOccurredAtMs == 2_000)
        #expect(byId["done"]?.hasEnded == true)
        #expect(byId["resumed"]?.hasEnded == false)
        #expect(byId["lost"]?.source == "claude")
        // The read-only reader sees the same tails as the owning store.
        let readerTails = try AgentJournalSessionTailReader(databaseURL: url).sessionTails(occurredAtOrAfterMs: 500)
        #expect(Set(readerTails.map(\.sessionId)) == Set(byId.keys))
    }

    @Test("latest top-level sessionStarted source wins and fallback source applies when none exists")
    func latestTopLevelStartSourceWinsOverEarlierStartAndFallback() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-journal-tail-source-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("journal.sqlite3")
        let store = try AgentJournalStore(databaseURL: url)
        defer {
            store.close()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        func append(_ kind: AgentJournalEventKind, _ session: String, at ms: Int64, source: String) throws {
            _ = try store.append(AgentJournalEventDraft(
                kind: kind,
                occurredAtMs: ms,
                source: source,
                agentKey: "claude_code",
                sessionId: session,
                workspaceId: UUID().uuidString,
                surfaceId: UUID().uuidString,
                isSubagent: false
            ))
        }
        try append(.sessionStarted, "restarted", at: 1_000, source: "old-source")
        try append(.sessionEnded, "restarted", at: 1_100, source: "zzz-source")
        try append(.sessionStarted, "restarted", at: 1_200, source: "new-source")
        try append(.turnStarted, "no-start", at: 1_300, source: "fallback-source")

        let tails = try store.sessionTails(occurredAtOrAfterMs: 500)
        let byId = Dictionary(uniqueKeysWithValues: tails.map { ($0.sessionId, $0) })
        #expect(byId["restarted"]?.source == "new-source")
        #expect(byId["restarted"]?.hasEnded == false)
        #expect(byId["no-start"]?.source == "fallback-source")
        #expect(byId["no-start"]?.hasEnded == false)
    }
}
