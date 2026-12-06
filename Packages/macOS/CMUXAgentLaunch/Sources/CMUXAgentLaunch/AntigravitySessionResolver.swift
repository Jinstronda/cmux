import Foundation

/// Maps an Antigravity (agy) hook session id to the conversation that owns the tab.
///
/// Subagent conversations run their hooks with the parent's cmux environment, so
/// their ids reach the parent's surface. agy lists each child at
/// `brain/<parent>/.system_generated/subagents/<child>.json`; a child id is never
/// the tab's conversation and must not replace it.
public enum AntigravitySessionResolver {
    public static func tabConversationId(hookSessionId: String?, env: [String: String]) -> String? {
        guard let id = hookSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty,
              !id.contains("/"),
              id != ".", id != ".." else {
            return nil
        }
        return isSubagentConversation(id, brainRoot: brainRoot(env: env)) ? nil : id
    }

    public static func brainRoot(env: [String: String]) -> String {
        if let override = env["CMUX_ANTIGRAVITY_BRAIN_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent(".gemini/antigravity-cli/brain")
    }

    // ponytail: one stat per brain folder (~800 on a busy Mac); index parents if hooks get slow
    private static func isSubagentConversation(_ id: String, brainRoot: String) -> Bool {
        let fileManager = FileManager.default
        guard let parents = try? fileManager.contentsOfDirectory(atPath: brainRoot) else { return false }
        let childFile = ".system_generated/subagents/\(id).json"
        return parents.contains { parent in
            parent != id && fileManager.fileExists(
                atPath: (brainRoot as NSString).appendingPathComponent("\(parent)/\(childFile)")
            )
        }
    }
}
