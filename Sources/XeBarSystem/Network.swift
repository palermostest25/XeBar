import Foundation
import XeBarCore

/// Talks only to GitHub hosts. Redirects anywhere else are refused.
public final class LiveHTTP: NSObject, HTTPFetching, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Job { var limit: Int64; var progress: @Sendable (Int64) -> Void; var destination: URL; var done: CheckedContinuation<Int, Error>; var moveError: Error? }
    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 3600
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    public func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        guard DownloadPolicy.allows(url) else { throw XeBarError.network("That address is not allowed.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, response) = try await session.data(for: request)
            guard let r = response as? HTTPURLResponse, data.count < 32 << 20 else { throw XeBarError.network("The answer could not be read.") }
            return HTTPResponse(status: r.statusCode, headers: Dictionary(uniqueKeysWithValues: r.allHeaderFields.compactMap { k, v in (k as? String).map { ($0, "\(v)") } }), body: data)
        } catch let e as URLError { throw XeBarError.network(e.localizedDescription) }
    }

    /// Downloads a reviewed asset and checks its size and digest before handing it on.
    public func download(_ release: CatalogRelease, to folder: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        guard let url = release.downloadURL, DownloadPolicy.allows(url) else { throw XeBarError.network("That address is not allowed.") }
        try SafeFiles.makeDirectory(folder, mode: 0o700)
        let file = folder.appendingPathComponent(release.sha256)
        if let r = try? SafeFiles.hash(file), r.sha256 == release.sha256 { progress(release.size); return file }
        var status = try await transfer(url, release: release, to: file, progress: progress)
        if status == 403 || status == 429 || status >= 500, let alternate = release.alternateURL, DownloadPolicy.allows(alternate) {
            status = try await transfer(alternate, release: release, to: file, progress: progress)
        }
        guard status == 200 else { try? SafeFiles.remove(file); throw XeBarError.network("GitHub answered with status \(status) for \(release.assetName).") }
        let record = try SafeFiles.hash(file)
        guard record.sha256 == release.sha256, record.size == release.size else { try SafeFiles.remove(file); throw XeBarError.digestMismatch(release.assetName) }
        return file
    }

    private func transfer(_ url: URL, release: CatalogRelease, to file: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> Int {
        try SafeFiles.remove(file)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("XeBar", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    lock.withLock { jobs[task.taskIdentifier] = Job(limit: release.size, progress: progress, destination: file, done: c) }
                    task.resume()
                }
            } onCancel: { task.cancel() }
        } catch let e as URLError {
            if Task.isCancelled { throw XeBarError.cancelled }
            throw XeBarError.network(e.code == .cancelled ? "\(release.assetName) is larger than the reviewed file." : e.localizedDescription)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(DownloadPolicy.allows) == true ? request : nil)
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData n: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let job = lock.withLock({ jobs[downloadTask.taskIdentifier] }) else { return }
        if totalBytesWritten > job.limit { downloadTask.cancel() } else { job.progress(totalBytesWritten) }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.withLock {
            guard let destination = jobs[downloadTask.taskIdentifier]?.destination else { return }
            do { try FileManager.default.moveItem(at: location, to: destination) } catch { jobs[downloadTask.taskIdentifier]?.moveError = error }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = lock.withLock({ jobs.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error = error ?? job.moveError { job.done.resume(throwing: error) } else { job.done.resume(returning: (task.response as? HTTPURLResponse)?.statusCode ?? 0) }
    }
}
