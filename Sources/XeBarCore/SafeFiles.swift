import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct FileRecord: Codable, Equatable, Sendable {
    public var sha256: String
    public var size: Int64
    public var mode: UInt16
}

/// File primitives that never follow links and never write through an existing file.
public enum SafeFiles {
    /// Volume housekeeping that macOS rewrites on its own.
    static let volatile: Set<String> = [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DS_Store"]

    public static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    /// Validates a relative path. Rejects absolute paths, traversal, control characters and FAT-hostile names.
    @discardableResult
    public static func relative(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let bad = path.isEmpty || path.utf8.count > 1024 || path.contains("\\") || path.contains(":")
            || path.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
            || parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        if bad { throw XeBarError.unsafePath(String(path.prefix(120))) }
        return path
    }

    static func info(_ url: URL) -> stat? {
        var s = stat()
        return lstat(url.path, &s) == 0 ? s : nil
    }

    public static func exists(_ url: URL) -> Bool { info(url) != nil }
    static func isLink(_ s: stat) -> Bool { (s.st_mode & S_IFMT) == S_IFLNK }
    static func isDirectory(_ s: stat) -> Bool { (s.st_mode & S_IFMT) == S_IFDIR }
    static func isRegular(_ s: stat) -> Bool { (s.st_mode & S_IFMT) == S_IFREG }

    /// Joins `path` to `root`, refusing any symbolic link among the existing components.
    public static func resolve(_ path: String, in root: URL) throws -> URL {
        try relative(path)
        var url = root
        for part in path.split(separator: "/") {
            url.appendPathComponent(String(part))
            if let s = info(url), isLink(s) { throw XeBarError.unsafePath("\(path) contains a symbolic link") }
        }
        return url
    }

    static func open(_ url: URL, _ flags: Int32, _ mode: mode_t = 0o600) throws -> FileHandle {
        #if canImport(Darwin)
        let fd = Darwin.open(url.path, flags | O_NOFOLLOW | O_CLOEXEC, mode)
        #else
        let fd = Glibc.open(url.path, flags | O_NOFOLLOW | O_CLOEXEC, mode)
        #endif
        guard fd >= 0 else {
            throw XeBarError.unsafePath("\(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    public static func read(_ url: URL, limit: Int = 64 << 20) throws -> Data {
        guard let s = info(url), isRegular(s) else { throw XeBarError.unsafePath("\(url.lastPathComponent) is not a regular file") }
        guard s.st_size <= limit else { throw XeBarError.unsafePath("\(url.lastPathComponent) is unexpectedly large") }
        let h = try open(url, O_RDONLY)
        defer { try? h.close() }
        return try h.readToEnd() ?? Data()
    }

    public static func hash(_ url: URL) throws -> FileRecord {
        guard let s = info(url), isRegular(s) else { throw XeBarError.unsafePath("\(url.lastPathComponent) is not a regular file") }
        let h = try open(url, O_RDONLY)
        defer { try? h.close() }
        var sha = SHA256(), size: Int64 = 0
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { sha.update(data: chunk); size += Int64(chunk.count) }
        return FileRecord(sha256: hex(sha.finalize()), size: size, mode: UInt16(s.st_mode & 0o777))
    }

    /// Writes data to a sibling temporary file, flushes it, then renames it into place.
    public static func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8))")
        let h = try open(tmp, O_WRONLY | O_CREAT | O_EXCL, mode)
        do {
            try h.write(contentsOf: data)
            try h.synchronize()
            try h.close()
        } catch { unlink(tmp.path); throw error }
        try rename(tmp, url)
    }

    public static func rename(_ from: URL, _ to: URL) throws {
        #if canImport(Darwin)
        let r = Darwin.rename(from.path, to.path)
        #else
        let r = Glibc.rename(from.path, to.path)
        #endif
        guard r == 0 else { throw XeBarError.tool("Could not move \(to.lastPathComponent): \(String(cString: strerror(errno)))") }
        syncDirectory(to.deletingLastPathComponent())
        if from.deletingLastPathComponent() != to.deletingLastPathComponent() { syncDirectory(from.deletingLastPathComponent()) }
    }

    public static func syncDirectory(_ url: URL) {
        if let h = try? open(url, O_RDONLY) { _ = fsync(h.fileDescriptor); try? h.close() }
    }

    /// Copies bytes from an open handle, enforcing a size limit, and returns what was written.
    @discardableResult
    public static func copy(from input: FileHandle, to destination: URL, limit: Int64, mode: mode_t = 0o600) throws -> FileRecord {
        let out = try open(destination, O_WRONLY | O_CREAT | O_EXCL, mode)
        var sha = SHA256(), size: Int64 = 0
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                size += Int64(chunk.count)
                guard size <= limit else { throw XeBarError.archive("\(destination.lastPathComponent) is larger than expected.") }
                sha.update(data: chunk)
                try out.write(contentsOf: chunk)
            }
            try out.synchronize()
            try out.close()
        } catch { unlink(destination.path); throw error }
        return FileRecord(sha256: hex(sha.finalize()), size: size, mode: UInt16(mode & 0o777))
    }

    /// Lists every regular file below `root`. Any link or special file is an error.
    public static func inventory(_ root: URL, skipVolatile: Bool = false) throws -> [String: FileRecord] {
        var result: [String: FileRecord] = [:]
        func walk(_ dir: URL, _ prefix: String, _ depth: Int) throws {
            guard depth < 64 else { throw XeBarError.unsafePath("Folder nesting is too deep") }
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() {
                if skipVolatile && volatile.contains(name) { continue }
                let url = dir.appendingPathComponent(name), path = prefix + name
                guard let s = info(url) else { throw XeBarError.unsafePath(path) }
                if isDirectory(s) { try walk(url, path + "/", depth + 1) }
                else if isRegular(s) { result[path] = try hash(url) }
                else { throw XeBarError.unsafePath("\(path) is a link or special file") }
            }
        }
        guard let s = info(root), isDirectory(s) else { throw XeBarError.unsafePath("\(root.lastPathComponent) is not a folder") }
        try walk(root, "", 0)
        return result
    }

    /// Stable digest of a file or folder. Nil when it does not exist.
    public static func digest(_ url: URL) throws -> String? {
        guard let s = info(url) else { return nil }
        if isRegular(s) { return try hash(url).sha256 }
        return digest(of: try inventory(url).mapValues(\.sha256))
    }

    public static func digest(of files: [String: String]) -> String {
        sha256(Data(files.sorted { $0.key < $1.key }.map { "\($0.key)\u{0}\($0.value)\n" }.joined().utf8))
    }

    public static func makeDirectory(_ url: URL, mode: Int = 0o755) throws {
        if let s = info(url) {
            guard isDirectory(s) else { throw XeBarError.unsafePath("\(url.lastPathComponent) is not a folder") }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
    }

    /// Copies a tree by content only, then re-reads the copy and compares it with the source.
    @discardableResult
    public static func copyTree(_ source: URL, to destination: URL, skipVolatile: Bool = false) throws -> [String: FileRecord] {
        guard !exists(destination) else { throw XeBarError.unsafePath("\(destination.lastPathComponent) already exists") }
        let files = try inventory(source, skipVolatile: skipVolatile)
        try makeDirectory(destination)
        try copyFiles(files, from: source, to: destination)
        return files
    }

    public static func copyFiles(_ files: [String: FileRecord], from source: URL, to destination: URL) throws {
        for (path, record) in files.sorted(by: { $0.key < $1.key }) {
            let from = try resolve(path, in: source), to = try resolve(path, in: destination)
            try makeDirectory(to.deletingLastPathComponent())
            let input = try open(from, O_RDONLY)
            defer { try? input.close() }
            let mode: mode_t = record.mode & 0o111 != 0 ? 0o755 : 0o644
            let written = try copy(from: input, to: to, limit: record.size, mode: mode)
            guard written.sha256 == record.sha256 else { throw XeBarError.digestMismatch(path) }
            chmod(to.path, mode)
            guard try hash(to).sha256 == record.sha256 else { throw XeBarError.digestMismatch(path) }
        }
    }

    public static func remove(_ url: URL) throws {
        guard exists(url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public static func size(_ files: [String: FileRecord]) -> Int64 { files.values.reduce(0) { $0 + $1.size } }

    public static func freeSpace(_ url: URL) throws -> Int64 {
        var s = statvfs()
        guard statvfs(url.path, &s) == 0 else { throw XeBarError.tool("Could not read free space") }
        return Int64(s.f_bavail) * Int64(s.f_frsize)
    }
}

/// CPU architectures declared by a Mach-O header.
public enum MachO {
    public static let x86_64: UInt32 = 0x0100_0007

    public static func architectures(_ data: Data) -> [UInt32] {
        let b = [UInt8](data.prefix(4096))
        guard b.count >= 32 else { return [] }
        func be(_ o: Int) -> UInt32 { b[o..<o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func le(_ o: Int) -> UInt32 { b[o..<o + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        if le(0) == 0xFEED_FACF { return [le(4)] }
        if be(0) == 0xCAFE_BABE {
            let count = Int(be(4))
            guard (1...16).contains(count), b.count >= 8 + count * 20 else { return [] }
            return (0..<count).map { be(8 + $0 * 20) }
        }
        return []
    }
}
