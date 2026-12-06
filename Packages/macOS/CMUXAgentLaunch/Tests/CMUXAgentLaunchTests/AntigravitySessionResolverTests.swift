import CMUXAgentLaunch
import Foundation
import Testing

@Suite("AntigravitySessionResolver")
struct AntigravitySessionResolverTests {
    private func makeBrain() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agy-brain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func addConversation(_ id: String, children: [String] = [], in brain: URL) throws {
        let subagents = brain
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(".system_generated/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        for child in children {
            try Data("{}".utf8).write(to: subagents.appendingPathComponent("\(child).json"))
        }
    }

    @Test("Keeps a top-level conversation id")
    func keepsTopLevelConversation() throws {
        let brain = try makeBrain()
        defer { try? FileManager.default.removeItem(at: brain) }
        try addConversation("cb0733dc-8a69-4506-b35c-a5a1a491e06a", children: ["2b86c6a7-aacb-4c5e-a72d-af0d77ba8cd6"], in: brain)
        let env = ["CMUX_ANTIGRAVITY_BRAIN_DIR": brain.path]

        #expect(AntigravitySessionResolver.tabConversationId(
            hookSessionId: "cb0733dc-8a69-4506-b35c-a5a1a491e06a", env: env
        ) == "cb0733dc-8a69-4506-b35c-a5a1a491e06a")
    }

    @Test("Drops a subagent conversation id so it cannot replace the tab's conversation")
    func dropsSubagentConversation() throws {
        let brain = try makeBrain()
        defer { try? FileManager.default.removeItem(at: brain) }
        try addConversation("cb0733dc-8a69-4506-b35c-a5a1a491e06a", children: ["2b86c6a7-aacb-4c5e-a72d-af0d77ba8cd6"], in: brain)
        try addConversation("2b86c6a7-aacb-4c5e-a72d-af0d77ba8cd6", in: brain)
        let env = ["CMUX_ANTIGRAVITY_BRAIN_DIR": brain.path]

        #expect(AntigravitySessionResolver.tabConversationId(
            hookSessionId: "2b86c6a7-aacb-4c5e-a72d-af0d77ba8cd6", env: env
        ) == nil)
    }

    @Test("Rejects missing ids and ids that are not a single path component")
    func rejectsUnusableIds() throws {
        let brain = try makeBrain()
        defer { try? FileManager.default.removeItem(at: brain) }
        let env = ["CMUX_ANTIGRAVITY_BRAIN_DIR": brain.path]

        #expect(AntigravitySessionResolver.tabConversationId(hookSessionId: nil, env: env) == nil)
        #expect(AntigravitySessionResolver.tabConversationId(hookSessionId: "  ", env: env) == nil)
        #expect(AntigravitySessionResolver.tabConversationId(hookSessionId: "../etc", env: env) == nil)
    }

    @Test("Keeps the id when the brain folder cannot be read")
    func keepsIdWithoutBrainFolder() {
        let env = ["CMUX_ANTIGRAVITY_BRAIN_DIR": "/nonexistent/cmux-agy-brain-\(UUID().uuidString)"]
        #expect(AntigravitySessionResolver.tabConversationId(
            hookSessionId: "ae40747b-996a-4b4a-ac54-b501a829eaae", env: env
        ) == "ae40747b-996a-4b4a-ac54-b501a829eaae")
    }
}
