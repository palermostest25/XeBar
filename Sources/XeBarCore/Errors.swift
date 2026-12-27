import Foundation

public enum XeBarError: Error, Equatable, Sendable, LocalizedError {
    case invalidPlist(String)
    case unsafePath(String)
    case archive(String)
    case catalogSignature
    case catalogMalformed(String)
    case catalogRollback
    case catalogExpired
    case digestMismatch(String)
    case payloadMissing(String)
    case targetChanged(String)
    case planChanged
    case blocked([Blocker])
    case approvalRequired
    case unauthorized
    case busy
    case cancelled
    case wrongPhase(String)
    case lowSpace(needed: Int64, available: Int64)
    case backup(String)
    case backupTampered(String)
    case installer(String)
    case verification(String)
    case network(String)
    case tool(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPlist(let s): return "A property list could not be read safely. \(s)"
        case .unsafePath(let s): return "XeBar refused an unsafe file path: \(s)"
        case .archive(let s): return "A downloaded archive was rejected. \(s)"
        case .catalogSignature: return "The compatibility catalog's signature is not valid. The last verified catalog is still in use."
        case .catalogMalformed(let s): return "The compatibility catalog could not be read. \(s)"
        case .catalogRollback: return "An older compatibility catalog was offered and refused."
        case .catalogExpired: return "The compatibility catalog has expired. Connect to the internet and check again."
        case .digestMismatch(let s): return "\(s) does not match its reviewed SHA-256 checksum. Nothing was installed from it."
        case .payloadMissing(let s): return "\(s) is not available to the helper."
        case .targetChanged(let s): return "The boot disk changed since it was checked. \(s)"
        case .planChanged: return "Something changed after you reviewed this update. Check again and review the new plan."
        case .blocked(let b): return b.map(\.reason).joined(separator: " ")
        case .approvalRequired: return "This update adds a system-wide trust anchor and needs your explicit approval."
        case .unauthorized: return "Administrator authorization was not granted. Nothing was changed."
        case .busy: return "Another XeBar operation is already in progress."
        case .cancelled: return "The update was cancelled before anything was replaced."
        case .wrongPhase(let s): return "That action is not available right now. \(s)"
        case .lowSpace(let n, let a):
            return "Not enough free space: \(ByteCountFormatter.string(fromByteCount: n, countStyle: .file)) needed, \(ByteCountFormatter.string(fromByteCount: a, countStyle: .file)) available."
        case .backup(let s): return "The backup could not be completed. \(s)"
        case .backupTampered(let s): return "This backup no longer matches its manifest: \(s)"
        case .installer(let s): return "The graphics installer failed. \(s)"
        case .verification(let s): return "Verification failed. \(s)"
        case .network(let s): return "Network error. \(s)"
        case .tool(let s): return "A macOS tool failed. \(s)"
        case .unsupported(let s): return s
        }
    }
}
