import Darwin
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

    /// Scans `brainRoot` directly with POSIX `opendir`/`readdir` and a single
    /// reusable path buffer, skipping non-directory entries and avoiding
    /// per-directory `String`/`NSString` allocations on large brain folders.
    private static func isSubagentConversation(_ id: String, brainRoot: String) -> Bool {
        guard let dir = brainRoot.withCString({ opendir($0) }) else { return false }
        defer { closedir(dir) }

        let idBytes = Array(id.utf8)
        let suffixBytes = Array("/.system_generated/subagents/\(id).json".utf8)
        var pathBuffer: [CChar] = []
        let rootUTF8 = Array(brainRoot.utf8)
        let needsSlash = rootUTF8.last != 0x2F
        pathBuffer.reserveCapacity(rootUTF8.count + (needsSlash ? 1 : 0) + 256 + suffixBytes.count + 1)
        for byte in rootUTF8 {
            pathBuffer.append(CChar(bitPattern: byte))
        }
        if needsSlash {
            pathBuffer.append(CChar(bitPattern: 0x2F))
        }
        let prefixCount = pathBuffer.count

        while let entryPointer = readdir(dir) {
            let entryType = Int32(entryPointer.pointee.d_type)
            if entryType != DT_DIR && entryType != DT_LNK && entryType != DT_UNKNOWN {
                continue
            }
            let nameLen = Int(entryPointer.pointee.d_namlen)
            guard nameLen > 0 else { continue }

            let matchesSelfOrDot: Bool = withUnsafePointer(to: &entryPointer.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { nameBytes in
                    if nameLen == 1 && nameBytes[0] == 0x2E { return true }
                    if nameLen == 2 && nameBytes[0] == 0x2E && nameBytes[1] == 0x2E { return true }
                    if nameLen == idBytes.count {
                        var equal = true
                        for i in 0..<nameLen where nameBytes[i] != idBytes[i] {
                            equal = false
                            break
                        }
                        if equal { return true }
                    }
                    pathBuffer.removeSubrange(prefixCount..<pathBuffer.count)
                    for i in 0..<nameLen {
                        pathBuffer.append(CChar(bitPattern: nameBytes[i]))
                    }
                    for byte in suffixBytes {
                        pathBuffer.append(CChar(bitPattern: byte))
                    }
                    pathBuffer.append(0)
                    return false
                }
            }
            if matchesSelfOrDot { continue }

            let exists = pathBuffer.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return false }
                return access(base, F_OK) == 0
            }
            if exists {
                return true
            }
        }
        return false
    }
}
