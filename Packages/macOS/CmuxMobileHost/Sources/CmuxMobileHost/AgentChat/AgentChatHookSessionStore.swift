import CmuxAgentChat
import Darwin
public import Foundation
import os

/// Reads the per-agent hook session stores (`~/.cmuxterm/<agent>-hook-sessions.json`)
/// the `cmux hooks` CLI maintains, yielding terminal bindings and transcript
/// paths for agent sessions.
///
/// Mirrors `FeedJumpResolver.lookup`'s tolerant parsing (nested `sessions`
/// dict with a flat-layout fallback) but surfaces the additional fields the
/// chat service needs (`cwd`, `transcriptPath`, `pid`).
public struct AgentChatHookSessionStore: Sendable {
    /// One hook-store entry's chat-relevant fields.
    public struct Entry: Sendable {
        /// The agent's session identifier (the store key).
        public let sessionID: String
        /// Owning cmux workspace UUID string.
        public let workspaceID: String?
        /// Hosting cmux terminal surface UUID string.
        public let surfaceID: String?
        /// The session's working directory.
        public let workingDirectory: String?
        /// Absolute transcript JSONL path, when the hook recorded one.
        public let transcriptPath: String?
        /// The agent process id, for liveness checks.
        public let pid: Int?
        /// When the hook store last updated the record.
        public let updatedAt: Date?

        public init(
            sessionID: String,
            workspaceID: String?,
            surfaceID: String?,
            workingDirectory: String?,
            transcriptPath: String?,
            pid: Int?,
            updatedAt: Date?
        ) {
            self.sessionID = sessionID
            self.workspaceID = workspaceID
            self.surfaceID = surfaceID
            self.workingDirectory = workingDirectory
            self.transcriptPath = transcriptPath
            self.pid = pid
            self.updatedAt = updatedAt
        }
    }

    private struct FileFingerprint: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func capture(path: String) -> (fingerprint: FileFingerprint?, missing: Bool) {
            var info = stat()
            guard path.withCString({ stat($0, &info) }) == 0 else {
                let code = errno
                return (nil, code == ENOENT || code == ENOTDIR)
            }
            let fingerprint = FileFingerprint(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            )
            return (fingerprint, false)
        }
    }

    private struct CachedStoreFile: Sendable {
        let fingerprint: FileFingerprint
        let entries: [Entry]
        let entriesByID: [String: Entry]
    }

    private final class FileCache: Sendable {
        private let state = OSAllocatedUnfairLock<[String: CachedStoreFile]>(initialState: [:])

        func lookup(path: String, fingerprint: FileFingerprint) -> CachedStoreFile? {
            state.withLock { cache in
                guard let cached = cache[path], cached.fingerprint == fingerprint else { return nil }
                return cached
            }
        }

        func store(_ file: CachedStoreFile, forPath path: String) {
            state.withLock { $0[path] = file }
        }

        func remove(forPath path: String) {
            state.withLock { _ = $0.removeValue(forKey: path) }
        }
    }

    private let homeDirectory: URL
    private let cache = FileCache()

    /// Creates a store reader.
    ///
    /// - Parameter homeDirectory: The home directory containing
    ///   `.cmuxterm/`; injectable for tests.
    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    /// Reads one agent's hook session store.
    ///
    /// - Parameter agentSource: The agent's `_source` name (`claude`,
    ///   `codex`, ...), which names the store file.
    /// - Returns: All entries, or empty when the store is absent/malformed.
    public func entries(agentSource: String) -> [Entry] {
        loadCachedFile(agentSource: agentSource)?.entries ?? []
    }

    /// Reads one session's entry from one agent's store.
    ///
    /// - Parameters:
    ///   - agentSource: The agent's `_source` name.
    ///   - sessionID: The session to look up.
    /// - Returns: The entry, or `nil` when absent.
    public func entry(agentSource: String, sessionID: String) -> Entry? {
        loadCachedFile(agentSource: agentSource)?.entriesByID[sessionID]
    }

    private func loadCachedFile(agentSource: String) -> CachedStoreFile? {
        let file = homeDirectory
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("\(agentSource)-hook-sessions.json", isDirectory: false)
        let path = file.path
        let probe = FileFingerprint.capture(path: path)
        if probe.missing {
            cache.remove(forPath: path)
            return nil
        }
        if let fingerprint = probe.fingerprint,
           let cached = cache.lookup(path: path, fingerprint: fingerprint) {
            return cached
        }
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            cache.remove(forPath: path)
            return nil
        }
        let sessions = (root["sessions"] as? [String: Any]) ?? root
        var entries: [Entry] = []
        entries.reserveCapacity(sessions.count)
        var entriesByID: [String: Entry] = [:]
        entriesByID.reserveCapacity(sessions.count)
        for (key, value) in sessions {
            guard let raw = value as? [String: Any] else { continue }
            let updatedAt = (raw["updatedAt"] as? TimeInterval).map(Date.init(timeIntervalSince1970:))
            let entry = Entry(
                sessionID: key,
                workspaceID: Self.nonEmpty(raw["workspaceId"] as? String),
                surfaceID: Self.nonEmpty(raw["surfaceId"] as? String),
                workingDirectory: Self.nonEmpty(raw["cwd"] as? String),
                transcriptPath: Self.nonEmpty(raw["transcriptPath"] as? String),
                pid: raw["pid"] as? Int,
                updatedAt: updatedAt
            )
            entries.append(entry)
            entriesByID[key] = entry
        }

        if let fingerprint = probe.fingerprint {
            let postProbe = FileFingerprint.capture(path: path)
            let parsed = CachedStoreFile(
                fingerprint: fingerprint,
                entries: entries,
                entriesByID: entriesByID
            )
            if postProbe.fingerprint == fingerprint {
                cache.store(parsed, forPath: path)
            }
            return parsed
        }
        return CachedStoreFile(
            fingerprint: FileFingerprint(
                device: 0,
                inode: 0,
                size: 0,
                modifiedSeconds: 0,
                modifiedNanoseconds: 0,
                changedSeconds: 0,
                changedNanoseconds: 0
            ),
            entries: entries,
            entriesByID: entriesByID
        )
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
