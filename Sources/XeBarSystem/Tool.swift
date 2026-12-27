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
                let process = Process(), out = Pipe(), err = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
                process.currentDirectoryURL = URL(fileURLWithPath: "/")
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = out
                process.standardError = err
                do { try process.run() } catch { return continuation.resume(throwing: XeBarError.tool("\(executable.lastPathComponent) could not start.")) }
                let timedOut = Flag()
                let watchdog = DispatchWorkItem { timedOut.value = true; process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                // Drain both pipes at the same time so neither can fill up and stall the tool.
                let errors = Box(), group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { errors.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                let output = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                watchdog.cancel()
                if timedOut.value { return continuation.resume(throwing: XeBarError.tool("\(executable.lastPathComponent) took too long.")) }
                continuation.resume(returning: Result(status: process.terminationStatus, output: output, error: errors.data))
            }
        }
    }

    private final class Flag: @unchecked Sendable { var value = false }
    private final class Box: @unchecked Sendable { var data = Data() }
}
