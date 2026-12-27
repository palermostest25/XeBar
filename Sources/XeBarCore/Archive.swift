import Foundation
import ZIPFoundation

public enum ArchiveExtractor {
    /// Extracts one folder of a verified ZIP. Every entry in the archive is vetted before anything is written.
    public static func extract(_ archiveURL: URL, folder: String, to destination: URL, maxTotal: Int64 = 256 << 20) throws {
        let archive: Archive
        do { archive = try Archive(url: archiveURL, accessMode: .read) } catch { throw XeBarError.archive("It is not a readable ZIP file.") }
        var total: Int64 = 0, count = 0, seen = Set<String>(), wanted: [(Entry, String)] = []
        for entry in archive {
            count += 1
            guard count <= 10_000 else { throw XeBarError.archive("It has too many entries.") }
            var path = entry.path
            if entry.type == .directory, path.hasSuffix("/") { path.removeLast() }
            do { try SafeFiles.relative(path) } catch { throw XeBarError.archive("It contains the unsafe path \(path.prefix(80)).") }
            guard entry.type != .symlink else { throw XeBarError.archive("It contains a symbolic link.") }
            guard seen.insert(path.lowercased()).inserted else { throw XeBarError.archive("It contains duplicate paths.") }
            guard entry.uncompressedSize <= UInt64(maxTotal) else { throw XeBarError.archive("It expands to too much data.") }
            total += Int64(entry.uncompressedSize)
            guard total <= maxTotal else { throw XeBarError.archive("It expands to too much data.") }
            if entry.type == .file, path.hasPrefix(folder + "/") { wanted.append((entry, String(path.dropFirst(folder.count + 1)))) }
        }
        guard !wanted.isEmpty else { throw XeBarError.archive("\(folder) was not found inside it.") }
        try SafeFiles.makeDirectory(destination)
        for (entry, path) in wanted {
            let url = try SafeFiles.resolve(path, in: destination)
            try SafeFiles.makeDirectory(url.deletingLastPathComponent())
            var data = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    data.append(chunk)
                    if data.count > Int(entry.uncompressedSize) { throw XeBarError.archive("An entry is larger than declared.") }
                }
            } catch let error as XeBarError { throw error } catch { throw XeBarError.archive("\(path) is damaged.") }
            let executable = !MachO.architectures(data).isEmpty
            try SafeFiles.writeAtomically(data, to: url, mode: executable ? 0o755 : 0o644)
        }
    }
}
