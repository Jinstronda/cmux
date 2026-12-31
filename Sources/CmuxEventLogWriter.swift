import Foundation
import os

nonisolated private let cmuxEventLogLogger = Logger(subsystem: "com.cmuxterm.app", category: "event-log")

// Sendable safety: pending state is protected by `lock`; file IO and
// `openLogHandle` are confined to `queue`.
final class CmuxEventLogWriter: @unchecked Sendable {
    static let defaultMaxPendingLines = 1_024

    private static let queue = DispatchQueue(label: "com.cmuxterm.event-log", qos: .utility)

    private let eventLogURL: URL
    private let maxEventLogBytes: UInt64
    private let maxPendingLines: Int
    private let writeData: @Sendable (FileHandle, Data) throws -> Void
    private let lock = NSLock()
    private var pendingLines: [String] = []
    private var flushScheduled = false
    private var droppedLineCount = 0
    /// The append-only log descriptor kept open across flushes.
    private var openLogHandle: FileHandle?
#if DEBUG
    private var flushSuspendedForTesting = false
#endif

    init(
        eventLogURL: URL,
        maxEventLogBytes: UInt64,
        maxPendingLines: Int,
        writeData: @escaping @Sendable (FileHandle, Data) throws -> Void = { handle, data in
            try handle.write(contentsOf: data)
        }
    ) {
        self.eventLogURL = eventLogURL
        self.maxEventLogBytes = max(1, maxEventLogBytes)
        self.maxPendingLines = max(1, maxPendingLines)
        self.writeData = writeData
    }

    func enqueue(_ line: String) {
        var shouldSchedule = false
        lock.lock()
        if pendingLines.count >= maxPendingLines {
            let removedCount = pendingLines.count - maxPendingLines + 1
            pendingLines.removeFirst(removedCount)
            droppedLineCount += removedCount
        }
        pendingLines.append(line)
#if DEBUG
        if flushSuspendedForTesting {
            lock.unlock()
            return
        }
#endif
        if !flushScheduled {
            flushScheduled = true
            shouldSchedule = true
        }
        lock.unlock()

        if shouldSchedule {
            Self.queue.async { [self] in flushPendingLines() }
        }
    }

#if DEBUG
    func flushForTesting() {
        scheduleFlushIfNeeded()
        Self.queue.sync {}
    }

    func setFlushSuspendedForTesting(_ suspended: Bool) {
        lock.lock()
        flushSuspendedForTesting = suspended
        lock.unlock()
        if !suspended {
            scheduleFlushIfNeeded()
        }
    }

    func backlogSnapshotForTesting() -> (pending: Int, dropped: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (pendingLines.count, droppedLineCount)
    }

    func resetForTesting() {
        lock.lock()
        pendingLines.removeAll()
        flushScheduled = false
        droppedLineCount = 0
        flushSuspendedForTesting = false
        lock.unlock()
    }
#endif

    private func scheduleFlushIfNeeded() {
        var shouldSchedule = false
        lock.lock()
#if DEBUG
        guard !flushSuspendedForTesting else {
            lock.unlock()
            return
        }
#endif
        if !pendingLines.isEmpty, !flushScheduled {
            flushScheduled = true
            shouldSchedule = true
        }
        lock.unlock()

        if shouldSchedule {
            Self.queue.async { [self] in flushPendingLines() }
        }
    }

    private func flushPendingLines() {
        while true {
            let lines: [String]
            let droppedCount: Int
            lock.lock()
            if pendingLines.isEmpty {
                flushScheduled = false
                droppedCount = droppedLineCount
                droppedLineCount = 0
                lock.unlock()
                if droppedCount > 0 {
                    cmuxEventLogLogger.warning("Dropped \(droppedCount, privacy: .public) cmux event log line(s) under disk backpressure")
                }
                return
            }
            lines = pendingLines
            pendingLines.removeAll(keepingCapacity: true)
            lock.unlock()
            append(lines)
        }
    }

    private func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let fileManager = FileManager.default
        do {
            var (handle, currentSize) = try logHandleForAppending(fileManager: fileManager)
            // One file segment at a time bounds the extra buffer to the rotation limit,
            // except for an indivisible oversized record (the existing write-whole policy).
            var batchData = Data()

            func writeBatch() throws {
                guard !batchData.isEmpty else { return }
                try writeData(handle, batchData)
                batchData.removeAll(keepingCapacity: true)
            }

            for line in lines {
                let lineBytes = UInt64(line.utf8.count) + 1
                if currentSize + lineBytes > maxEventLogBytes {
                    try writeBatch()
                    closeOpenLog()
                    try rotate(fileManager: fileManager)
                    (handle, currentSize) = try logHandleForAppending(fileManager: fileManager)
                }
                batchData.append(contentsOf: line.utf8)
                batchData.append(0x0a)
                currentSize += lineBytes
            }
            try writeBatch()
        } catch {
            closeOpenLog()
            cmuxEventLogLogger.error("Failed to append cmux event log: \(String(describing: error), privacy: .private)")
        }
    }

    /// Returns an append-only handle for the log and the log's current size.
    ///
    /// Events are flushed one burst at a time, often a single line. Reopening,
    /// creating the directory, and stat'ing the file on every flush dominated the
    /// event-log queue, so the handle stays open. Other cmux processes share this
    /// log and may rotate, delete, or append to it:
    /// - The open handle is reused only while the path still names the same file
    ///   (device and inode match).
    /// - The descriptor is opened with `O_APPEND`, so every write lands at the
    ///   current end of file even when another process appended since our last
    ///   write. A seek-then-write handle could overwrite those lines.
    /// - The size used for rotation comes from `fstat` on the open descriptor.
    private func logHandleForAppending(fileManager: FileManager) throws -> (FileHandle, UInt64) {
        let path = eventLogURL.path
        var pathStatus = stat()
        let pathExists = stat(path, &pathStatus) == 0
        if let handle = openLogHandle {
            var handleStatus = stat()
            if pathExists,
               fstat(handle.fileDescriptor, &handleStatus) == 0,
               handleStatus.st_dev == pathStatus.st_dev,
               handleStatus.st_ino == pathStatus.st_ino {
                return (handle, UInt64(max(0, handleStatus.st_size)))
            }
            closeOpenLog()
        }

        // Directory creation runs only when the open reports a missing parent.
        var descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        if descriptor < 0, errno == ENOENT {
            try fileManager.createDirectory(
                at: eventLogURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        }
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var handleStatus = stat()
        guard fstat(descriptor, &handleStatus) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? handle.close()
            throw POSIXError(code)
        }
        openLogHandle = handle
        return (handle, UInt64(max(0, handleStatus.st_size)))
    }

    private func closeOpenLog() {
        guard let handle = openLogHandle else { return }
        try? handle.close()
        openLogHandle = nil
    }

    private func rotate(fileManager: FileManager) throws {
        let currentSize = Self.fileSize(at: eventLogURL, fileManager: fileManager)
        let rotatedURL = eventLogURL.appendingPathExtension("1")
        if Self.fileSize(at: rotatedURL, fileManager: fileManager) > maxEventLogBytes {
            try fileManager.removeItem(at: rotatedURL)
        }
        if currentSize > maxEventLogBytes {
            try fileManager.removeItem(at: eventLogURL)
            _ = fileManager.createFile(atPath: eventLogURL.path, contents: nil)
            return
        }

        if fileManager.fileExists(atPath: rotatedURL.path) {
            try fileManager.removeItem(at: rotatedURL)
        }
        if fileManager.fileExists(atPath: eventLogURL.path) {
            try fileManager.moveItem(at: eventLogURL, to: rotatedURL)
        }
        _ = fileManager.createFile(atPath: eventLogURL.path, contents: nil)
    }

    private static func fileSize(at url: URL, fileManager: FileManager) -> UInt64 {
        guard let size = try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            return 0
        }
        return size.uint64Value
    }
}

extension CmuxEventBus {
    /// Restores the most recent event window from the append-only log without
    /// duplicating the multi-megabyte log into Swift `String` slices.
    static func loadPersistedEvents(
        eventLogURL: URL,
        maxEventLogBytes: UInt64,
        retainedEventLimit: Int
    ) -> PersistedEventRestore {
        let rotatedURL = eventLogURL.appendingPathExtension("1")
        var loaded: [[String: Any]] = []
        var gap = false
        var needsRewrite = false

        for url in [rotatedURL, eventLogURL] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber,
                  size.uint64Value <= maxEventLogBytes,
                  let data = try? Data(contentsOf: url),
                  isValidUTF8(data) else {
                gap = true
                continue
            }

            data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                let bytes = rawBuffer.bindMemory(to: UInt8.self)
                let count = bytes.count
                var lineStart = 0

                while lineStart < count {
                    autoreleasepool {
                        var linesInPool = 0
                        while lineStart < count, linesInPool < 256 {
                            while lineStart < count, bytes[lineStart] == 0x0A || bytes[lineStart] == 0x0D {
                                lineStart += 1
                            }
                            guard lineStart < count else { break }
                            var lineEnd = lineStart
                            while lineEnd < count, bytes[lineEnd] != 0x0A, bytes[lineEnd] != 0x0D {
                                lineEnd += 1
                            }
                            let slice = Data(
                                bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: lineStart)),
                                count: lineEnd - lineStart,
                                deallocator: .none
                            )
                            if let object = try? JSONSerialization.jsonObject(with: slice) as? [String: Any],
                               object["type"] as? String == "event",
                               let sequence = int64(object["seq"]),
                               sequence > 0 {
                                loaded.append(object)
                            } else {
                                gap = true
                                needsRewrite = true
                            }
                            lineStart = lineEnd
                            linesInPool += 1
                        }
                    }
                }
            }
        }

        let sequenceStore = CmuxEventSequenceStore(eventLogURL: eventLogURL)
        let persistedHighWater = sequenceStore.current()
        var originalSequences = Set<Int64>()
        originalSequences.reserveCapacity(loaded.count)
        var duplicateCount = 0
        var originalMaximum: Int64 = 0
        for event in loaded {
            guard let sequence = int64(event["seq"]) else { continue }
            if !originalSequences.insert(sequence).inserted { duplicateCount += 1 }
            originalMaximum = max(originalMaximum, sequence)
        }
        let rebaseRange = duplicateCount > 0
            ? sequenceStore.reserve(count: duplicateCount, minimum: max(originalMaximum, persistedHighWater))
            : nil

        var highestSequence: Int64 = originalMaximum
        if duplicateCount > 0 {
            highestSequence = 0
            var seenSequences = Set<Int64>()
            seenSequences.reserveCapacity(loaded.count)
            var nextRebaseSequence = rebaseRange?.start
            var writeIndex = 0
            for readIndex in 0..<loaded.count {
                var event = loaded[readIndex]
                guard let originalSequence = int64(event["seq"]) else { continue }
                let normalizedSequence: Int64
                if seenSequences.contains(originalSequence) {
                    guard let rebaseSequence = nextRebaseSequence else {
                        gap = true
                        needsRewrite = true
                        continue
                    }
                    normalizedSequence = rebaseSequence
                    nextRebaseSequence = rebaseSequence < Int64.max ? rebaseSequence + 1 : nil
                } else {
                    normalizedSequence = originalSequence
                }
                if normalizedSequence != originalSequence {
                    event["legacy_seq"] = NSNumber(value: originalSequence)
                    event["seq"] = NSNumber(value: normalizedSequence)
                    needsRewrite = true
                }
                loaded[writeIndex] = event
                writeIndex += 1
                seenSequences.insert(normalizedSequence)
                highestSequence = max(highestSequence, normalizedSequence)
            }
            if writeIndex < loaded.count {
                loaded.removeSubrange(writeIndex..<loaded.count)
            }
        }

        loaded.sort { (int64($0["seq"]) ?? 0) < (int64($1["seq"]) ?? 0) }
        let nextSequence = max(highestSequence, persistedHighWater) + 1
        let retainedWindow = Array(loaded.suffix(max(1, retainedEventLimit)))

        return PersistedEventRestore(
            events: retainedWindow,
            allEvents: needsRewrite ? loaded : [],
            nextSequence: nextSequence,
            gap: gap,
            needsRewrite: needsRewrite
        )
    }

    static func rewritePersistedEvents(
        _ events: [[String: Any]],
        eventLogURL: URL,
        maxEventLogBytes: UInt64
    ) {
        let fileManager = FileManager.default
        var segments: [[String]] = [[]]
        var currentSize: UInt64 = 0

        for event in events {
            var persistedEvent = event
            persistedEvent.removeValue(forKey: "legacy_seq")
            guard let line = encodeLine(persistedEvent) else { return }
            let lineBytes = UInt64(line.utf8.count) + 1
            guard lineBytes <= maxEventLogBytes else { return }
            if currentSize > 0, currentSize + lineBytes > maxEventLogBytes {
                segments.append([])
                currentSize = 0
            }
            segments[segments.count - 1].append(line)
            currentSize += lineBytes
        }

        if segments.count > 2 { segments = Array(segments.suffix(2)) }

        do {
            try fileManager.createDirectory(
                at: eventLogURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let rotatedURL = eventLogURL.appendingPathExtension("1")
            if segments.count == 2 {
                try Data((segments[0].joined(separator: "\n") + "\n").utf8)
                    .write(to: rotatedURL, options: .atomic)
            } else if fileManager.fileExists(atPath: rotatedURL.path) {
                try fileManager.removeItem(at: rotatedURL)
            }
            let current = segments.last ?? []
            try Data((current.isEmpty ? "" : current.joined(separator: "\n") + "\n").utf8)
                .write(to: eventLogURL, options: .atomic)
        } catch {
            // Recovery remains usable in memory; the next restore will retry the rewrite.
        }
    }

    private static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0
            while i < count {
                let b0 = bytes[i]
                if b0 < 0x80 { i += 1; continue }
                if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < count, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                    i += 2
                } else if b0 >= 0xE0 && b0 <= 0xEF {
                    guard i + 2 < count else { return false }
                    let b1 = bytes[i + 1], b2 = bytes[i + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                    if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) { return false }
                    i += 3
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard i + 3 < count else { return false }
                    let b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                    if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 > 0x8F) { return false }
                    i += 4
                } else {
                    return false
                }
            }
            return true
        }
    }
}
