import Foundation

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
    }
}

public protocol HTTPFetching: Sendable {
    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse
}

public struct UpstreamAsset: Codable, Equatable, Sendable {
    public var id: Int
    public var name: String
    public var size: Int64
    public var digest: String?
}

public struct UpstreamRelease: Codable, Equatable, Sendable {
    public var tag_name: String
    public var draft: Bool
    public var prerelease: Bool
    public var html_url: String
    public var published_at: String?
    public var assets: [UpstreamAsset]
    public var version: Version? { Version(tag_name) }
}

/// Newest upstream release per component, as last seen. Detection only: this never authorizes an installation.
public struct UpstreamStatus: Codable, Equatable, Sendable {
    public var latest: Version?
    public var assetName: String?
    public var notesURL: String?
    public var checkedAt: Date?
    public var problem: String?
    public init(latest: Version? = nil, assetName: String? = nil, notesURL: String? = nil, checkedAt: Date? = nil, problem: String? = nil) {
        self.latest = latest; self.assetName = assetName; self.notesURL = notesURL; self.checkedAt = checkedAt; self.problem = problem
    }
}

public enum AssetSelector {
    /// The exact official file name for a version. Debug, source, dSYM and AutoPkg files never match.
    public static func expectedName(_ component: Component, _ v: Version) -> String {
        switch component {
        case .whateverXe: return "WhateverXe-\(v)-RELEASE.zip"
        case .graphics: return "WhateverXe-Graphics-\(v).pkg"
        case .lilu: return "Lilu-\(v)-RELEASE.zip"
        case .amfiAnchor: return "AMFIAnchor-\(v)-Release.zip"
        case .openCore: return "OpenCore-\(v)-RELEASE.zip"
        case .amfiPass: return "AMFIPass-v\(v)-RELEASE.zip"
        case .amfiAnchorInjector: return "Info.plist"
        }
    }

    public static func newest(_ releases: [UpstreamRelease], for component: Component) -> (UpstreamRelease, Version, UpstreamAsset?)? {
        releases.compactMap { r -> (UpstreamRelease, Version)? in
            guard !r.draft, !r.prerelease, let v = r.version, !v.isPrerelease else { return nil }
            return (r, v)
        }.max { $0.1 < $1.1 }.map { r, v in (r, v, r.assets.first { $0.name == expectedName(component, v) }) }
    }
}

/// Polls GitHub's public releases API politely: ETags, bounded pages, backoff and a disk cache.
public actor ReleaseMonitor {
    public static let repositories: [(Component, String)] = [
        (.whateverXe, "b00t0x/WhateverXe"), (.graphics, "b00t0x/WhateverXe-Graphics"), (.lilu, "acidanthera/Lilu"),
        (.amfiAnchor, "b00t0x/AMFIAnchor"), (.openCore, "acidanthera/OpenCorePkg"),
    ]
    struct Cached: Codable { var etag: String?; var releases: [UpstreamRelease]; var checkedAt: Date }
    struct Cache: Codable { var entries: [String: Cached] = [:]; var retryAfter: Date?; var failures = 0 }

    let http: HTTPFetching
    let file: URL
    let now: @Sendable () -> Date
    private var cache: Cache

    public init(http: HTTPFetching, directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.http = http
        self.now = now
        file = directory.appendingPathComponent("releases.json")
        cache = (try? SafeFiles.read(file)).flatMap { try? JSON.decoder.decode(Cache.self, from: $0) } ?? Cache()
    }

    public func status() -> [Component: UpstreamStatus] {
        Dictionary(uniqueKeysWithValues: Self.repositories.map { ($0.0, status($0.0, $0.1, problem: nil)) })
    }

    private func status(_ component: Component, _ repo: String, problem: String?) -> UpstreamStatus {
        guard let c = cache.entries[repo] else { return UpstreamStatus(problem: problem ?? "Not checked yet") }
        guard let (release, version, asset) = AssetSelector.newest(c.releases, for: component) else {
            return UpstreamStatus(checkedAt: c.checkedAt, problem: problem ?? "No published release was found")
        }
        return UpstreamStatus(latest: version, assetName: asset?.name, notesURL: release.html_url, checkedAt: c.checkedAt,
                              problem: problem ?? (asset == nil ? "The official release file is missing" : nil))
    }

    public func refresh() async -> [Component: UpstreamStatus] {
        var result: [Component: UpstreamStatus] = [:]
        for (component, repo) in Self.repositories {
            var problem: String?
            if let until = cache.retryAfter, until > now() { problem = "GitHub asked XeBar to wait. Showing the last result" } else {
                do { try await update(repo) } catch {
                    cache.failures += 1
                    if cache.retryAfter == nil || cache.retryAfter! < now() { cache.retryAfter = now().addingTimeInterval(min(3600, 30 * pow(2, Double(min(cache.failures, 7))))) }
                    problem = error.localizedDescription
                }
            }
            result[component] = status(component, repo, problem: problem)
        }
        try? SafeFiles.makeDirectory(file.deletingLastPathComponent())
        if let data = try? JSON.encoder.encode(cache) { try? SafeFiles.writeAtomically(data, to: file) }
        return result
    }

    private func update(_ repo: String) async throws {
        var releases: [UpstreamRelease] = [], etag: String?
        for page in 1...3 {
            let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=50&page=\(page)")!
            var headers = ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "XeBar"]
            if page == 1, let old = cache.entries[repo]?.etag { headers["If-None-Match"] = old }
            let r = try await http.get(url, headers: headers)
            switch r.status {
            case 200: break
            case 304:
                cache.entries[repo]?.checkedAt = now()
                cache.failures = 0
                return
            case 403, 429:
                let wait = r.headers["retry-after"].flatMap(Double.init) ?? r.headers["x-ratelimit-reset"].flatMap(Double.init).map { $0 - now().timeIntervalSince1970 } ?? 900
                cache.retryAfter = now().addingTimeInterval(min(max(wait, 60), 7200))
                throw XeBarError.network("GitHub's hourly limit was reached. Showing the last result.")
            default: throw XeBarError.network("GitHub answered with status \(r.status).")
            }
            guard let batch = try? JSONDecoder().decode([UpstreamRelease].self, from: r.body) else { throw XeBarError.network("GitHub's answer could not be read.") }
            if page == 1 { etag = r.headers["etag"] }
            releases += batch
            if batch.count < 50 { break }
        }
        cache.entries[repo] = Cached(etag: etag, releases: releases, checkedAt: now())
        cache.failures = 0
        cache.retryAfter = nil
    }
}
