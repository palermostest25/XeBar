import Foundation
import XeBarCore

/// The only programs XeBar runs, each by absolute path and with structured arguments.
enum Tool: String {
    case kmutil = "/usr/bin/kmutil"
    case pkgutil = "/usr/sbin/pkgutil"
    case diskutil = "/usr/sbin/diskutil"
    case ioreg = "/usr/sbin/ioreg"
    case systemProfiler = "/usr/sbin/system_profiler"
    case installer = "/usr/sbin/installer"

    struct Result { var status: Int32; var output: Data; var error: Data
        var text: String { String(decoding: output, as: UTF8.self) }
        var errorText: String { String(decoding: error, as: UTF8.self) }
    }

    @discardableResult
    func run(_ arguments: [String], timeout: TimeInterval = 60) async throws -> Data {
        let r = try await Tool.launch(URL(fileURLWithPath: rawValue), arguments, timeout: timeout)
        guard r.status == 0 else {
            let message = (r.errorText.isEmpty ? r.text : r.errorText).split(separator: "\n").suffix(4).joined(separator: " ")
            throw XeBarError.tool("\((rawValue as NSString).lastPathComponent) stopped with status \(r.status). \(message)")
        }
        return r.output
    }

    static func launch(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Swift.Result { try launchAndWait(executable, arguments, timeout: timeout) })
            }
        }
    }

    /// Output goes to unlinked files, not pipes: a background child that keeps a pipe open could otherwise stall XeBar after the tool has ended.
    private static func launchAndWait(_ executable: URL, _ arguments: [String], timeout: TimeInterval) throws -> Result {
        let process = Process(), out = try scratchFile(), err = try scratchFile(), ended = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { throw XeBarError.tool("\(executable.lastPathComponent) could not start.") }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if ended.wait(timeout: .now() + 5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = ended.wait(timeout: .now() + 5)
            }
            throw XeBarError.tool("\(executable.lastPathComponent) took too long.")
        }
        return Result(status: process.terminationStatus, output: try contents(out), error: try contents(err))
    }

    private static func scratchFile() throws -> FileHandle {
        var path = Array(FileManager.default.temporaryDirectory.appendingPathComponent("XeBar.XXXXXX").path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw XeBarError.tool("A temporary file could not be created.") }
        unlink(path)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func contents(_ file: FileHandle) throws -> Data {
        try file.seek(toOffset: 0)
        return try file.readToEnd() ?? Data()
    }
}
