import Foundation

/// Health checks must not download the page body: a shared project can be a
/// multi-megabyte game bundle, and the public check runs every 15 seconds.
/// The delegate cancels each task as soon as its response headers arrive, and
/// every probe shares one session instead of creating and tearing one down per
/// check (a session carries its own connection pool and delegate queue).
enum HTTPProbe {
    /// Status code of `url`, or nil on transport failure/timeout.
    static func status(of url: URL, timeout: TimeInterval = 8) async -> Int? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.httpMethod = "GET"
        // Ask for a single byte so a server that ignores the cancel does not
        // stream the whole payload.
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("LocalShareManager", forHTTPHeaderField: "User-Agent")
        return await ProbeSession.shared.status(for: request)
    }
}

/// One long-lived session shared by the public 15-second check and the local
/// startup probe. Results are multiplexed by task identifier so concurrent
/// projects never see each other's status codes.
private final class ProbeSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = ProbeSession()

    private let lock = NSLock()
    private var pending: [Int: CheckedContinuation<Int?, Never>] = [:]
    private var statuses: [Int: Int] = [:]
    private var session: URLSession!

    override init() {
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    }

    func status(for request: URLRequest) async -> Int? {
        await withCheckedContinuation { continuation in
            let task = session.dataTask(with: request)
            lock.lock()
            pending[task.taskIdentifier] = continuation
            lock.unlock()
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        statuses[dataTask.taskIdentifier] = (response as? HTTPURLResponse)?.statusCode
        lock.unlock()
        // Headers are enough; cancel so the body is never transferred.
        completionHandler(.cancel)
        finish(dataTask.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Also reached by the cancel above: `finish` only resumes once.
        finish(task.taskIdentifier)
    }

    private func finish(_ taskIdentifier: Int) {
        lock.lock()
        let continuation = pending.removeValue(forKey: taskIdentifier)
        let status = statuses.removeValue(forKey: taskIdentifier)
        lock.unlock()
        continuation?.resume(returning: status)
    }
}
