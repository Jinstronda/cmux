import Darwin
import Foundation
import os

/// Thread-safe POSIX `stat(2)`-fingerprinted cache for synchronous
/// `JSONConfigStore.snapshotValue(for:)` / `snapshotRoot()` reads.
///
/// Keyed by `(device, inode, size, mtimespec, ctimespec)` captured via `stat(2)`
/// (which follows symlinks), so external overwrites, atomic replacements,
/// deletions, and symlink retargets invalidate immediately while unchanged
/// repeated main-thread reads return without re-reading or re-sanitizing disk.
final class JSONConfigSnapshotCache: Sendable {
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

    // Sendable safety: `root` comes from `JSONSerialization` and is never
    // mutated after publication into the cache.
    private struct CachedRoot: @unchecked Sendable {
        let fingerprint: FileFingerprint
        let root: [String: Any]
    }

    private let state = OSAllocatedUnfairLock<CachedRoot?>(initialState: nil)

    func invalidate() {
        state.withLock { $0 = nil }
    }

    func read(
        at url: URL,
        parse: (URL) throws -> [String: Any]
    ) throws -> [String: Any] {
        let path = url.path
        let probe = FileFingerprint.capture(path: path)
        if probe.missing {
            invalidate()
            return [:]
        }
        if let fingerprint = probe.fingerprint,
           let cached = state.withLock({ current -> CachedRoot? in
               guard let current, current.fingerprint == fingerprint else { return nil }
               return current
           }) {
            return cached.root
        }

        let root: [String: Any]
        do {
            root = try parse(url)
        } catch {
            invalidate()
            throw error
        }

        if let fingerprint = probe.fingerprint {
            let postProbe = FileFingerprint.capture(path: path)
            if postProbe.fingerprint == fingerprint {
                let entry = CachedRoot(fingerprint: fingerprint, root: root)
                state.withLock { $0 = entry }
            }
        }
        return root
    }

    static func readParsedRoot(
        at url: URL,
        sanitizer: JSONCSanitizer
    ) throws -> [String: Any] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return [:]
        }
        if data.isEmpty { return [:] }
        let sanitized = try sanitizer.sanitize(data)
        let object = try JSONSerialization.jsonObject(with: sanitized, options: [])
        guard let dictionary = object as? [String: Any] else {
            throw JSONConfigStoreReadError.notADictionary
        }
        return dictionary
    }
}
