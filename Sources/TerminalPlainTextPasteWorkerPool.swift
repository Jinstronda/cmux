import Foundation

/// Keeps the plain-text/image fast-path reader warm and serializes concurrent
/// requests so overlapping callers never collide on a single connection.
/// A failed or cancelled reader is reaped before its replacement is admitted.
actor TerminalPlainTextPasteWorkerPool {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let executableURL: URL
    private var reader: Task<TerminalPlainTextPasteWorkerConnection, Error>
    private var generation = UUID()
    private var isRequestInFlight = false
    private var waiters: [Waiter] = []

    init(executableURL: URL) {
        self.executableURL = executableURL
        reader = Self.startReader(executableURL: executableURL)
    }

    func request(_ data: Data) async throws -> (status: Int32, payload: Data) {
        try await acquireTurn()
        defer { releaseTurn() }

        try Task.checkCancellation()
        let currentGeneration = generation
        do {
            let connection = try await reader.value
            return try await connection.request(data)
        } catch {
            if generation == currentGeneration {
                generation = UUID()
                reader = Self.startReader(executableURL: executableURL)
            }
            throw error
        }
    }

    private func acquireTurn() async throws {
        try Task.checkCancellation()
        if !isRequestInFlight {
            isRequestInFlight = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isRequestInFlight {
                    isRequestInFlight = true
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseTurn() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        isRequestInFlight = false
    }

    private static func startReader(
        executableURL: URL
    ) -> Task<TerminalPlainTextPasteWorkerConnection, Error> {
        Task {
            let connection = TerminalPlainTextPasteWorkerConnection(executableURL: executableURL)
            try await connection.start()
            return connection
        }
    }
}
