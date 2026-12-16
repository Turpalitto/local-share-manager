import Foundation

/// Owned by the application's shared store, never by a window or menu view.
@MainActor
final class ApplicationMonitor {
    private var task: Task<Void, Never>?
    private let wait: @MainActor () async throws -> Void

    init(wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }) {
        self.wait = wait
    }

    func start(refresh: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        let wait = wait
        task = Task {
            while !Task.isCancelled {
                await refresh()
                do { try await wait() } catch { return }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}
