import Darwin
import Foundation

/// Owns one isolated reader and its bounded request/response pipe protocol.
actor TerminalPlainTextPasteWorkerConnection {
    private enum Phase {
        case idle
        case reading(UUID)
        case closed
    }

    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private let termination: AsyncStream<Int32>
    private var phase: Phase = .idle
    private var needsReadiness = true

    init(executableURL: URL) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--cmux-plain-text-paste-server"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let events = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        termination = events.stream
        process.terminationHandler = { process in
            events.continuation.yield(process.terminationStatus)
            events.continuation.finish()
        }
        self.process = process
        // Prevent unrelated concurrent child spawns from inheriting these pipe
        // descriptors; otherwise Darwin.read never observes EOF if the worker
        // exits or is killed. Foundation's Process dup2's stdin/stdout for this
        // child, which clears FD_CLOEXEC on descriptors 0 and 1 in the worker.
        Self.markCloseOnExec(input)
        Self.markCloseOnExec(output)
        // A crashed reader must report EPIPE instead of terminating the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    private nonisolated static func markCloseOnExec(_ pipe: Pipe) {
        for fd in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] where fd >= 0 {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
            }
        }
    }

    func start() throws {
        do {
            try process.run()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        } catch {
            phase = .closed
            closePipes()
            throw error
        }
    }

    func request(_ data: Data) async throws -> (status: Int32, payload: Data) {
        guard case .idle = phase, data.count < 4095 else {
            throw TerminalPastePreparationWorkerError.invalidWorkerResponse
        }
        let id = UUID()
        phase = .reading(id)
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let descriptor = output.fileHandleForReading.fileDescriptor
                if needsReadiness {
                    let ready = try await Self.readExactly(1, from: descriptor)
                    guard ready == Data([UInt8(ascii: "R")]) else {
                        throw TerminalPastePreparationWorkerError.invalidWorkerResponse
                    }
                    needsReadiness = false
                }
                try Task.checkCancellation()
                var message = data
                message.append(0x0a)
                try input.fileHandleForWriting.write(contentsOf: message)
                let header = try await Self.readExactly(5, from: descriptor)
                let status = Int32(header[0])
                let count = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
                let allowedPayloadStatus = (status == 0 || status == 1)
                let allowedEmptyStatus = (status == 2 || status == 73) && count == 0
                guard (allowedPayloadStatus || allowedEmptyStatus),
                      count <= 16 * 1024 * 1024 else {
                    throw TerminalPastePreparationWorkerError.invalidWorkerResponse
                }
                let payload = try await Self.readExactly(count, from: descriptor)
                try Task.checkCancellation()
                phase = .idle
                return (status, payload)
            } catch {
                await closeAndReap()
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            Task { await self.cancel(requestID: id) }
        }
    }

    /// Blocking pipe reads run on a GCD worker thread (not Swift's cooperative
    /// pool) so stalled clipboard providers cannot starve Swift concurrency and
    /// cancellation can SIGKILL the peer immediately.
    private nonisolated static func readExactly(
        _ count: Int,
        from descriptor: Int32
    ) async throws -> Data {
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var result = Data(count: count)
                do {
                    try result.withUnsafeMutableBytes { bytes in
                        var offset = 0
                        while offset < count {
                            let received = Darwin.read(
                                descriptor,
                                bytes.baseAddress!.advanced(by: offset),
                                count - offset
                            )
                            if received < 0 && errno == EINTR { continue }
                            guard received > 0 else {
                                throw TerminalPastePreparationWorkerError.invalidWorkerResponse
                            }
                            offset += received
                        }
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func cancel(requestID: UUID) {
        guard case .reading(let activeID) = phase,
              activeID == requestID, process.isRunning else { return }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
    }

    private func closeAndReap() async {
        if case .closed = phase { return }
        phase = .closed
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
        // The blocking read has returned before its descriptor is closed.
        // Retain the clipboard lease until Foundation has reaped the child.
        var exits = termination.makeAsyncIterator()
        _ = await exits.next()
        closePipes()
    }

    private func closePipes() {
        try? input.fileHandleForReading.close()
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }

    deinit {
        // EOF ends an idle server. Active requests retain this owner through
        // cancellation/reaping, so a provider cannot outlive an abandoned read.
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
    }
}
