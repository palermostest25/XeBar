import Foundation

public enum XeBarIdentity {
    public static let appID = "io.github.palermostest25.XeBar"
    public static let helperID = "io.github.palermostest25.XeBar.Helper"
    public static let helperPlist = "io.github.palermostest25.XeBar.Helper.plist"
    public static let authorizationRight = "io.github.palermostest25.XeBar.modify"
    public static let repository = "palermostest25/XeBar"
    public static let catalogURL = URL(string: "https://raw.githubusercontent.com/palermostest25/XeBar/catalog/catalog.signed.json")!
    public static let releasesPage = URL(string: "https://github.com/palermostest25/XeBar/releases/latest")!
    public static let storePath = "/Library/Application Support/XeBar"

    /// Code requirement for the other half of the app: Apple-issued Developer ID, exact identifier, same team.
    public static func requirement(identifier: String, team: String) -> String? {
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// Every operation the privileged helper accepts. There is no way to pass a command or a path.
public enum HelperRequest: Codable, Equatable, Sendable {
    case inspect
    case journal
    case cancel
    case resume
    case hasPayload(sha256: String)
    case importCatalog(Data)
    case confirmTarget(uuid: String)
    case backup
    case start(planDigest: String, trustApproved: Bool)
    case complete(MetalReport, displayUsable: Bool)
    case restore(backupID: String)
    case createFallback(backupID: String, partitionUUID: String)
    case acknowledge
    case revealBootDisk
    case ejectBootDisk

    /// Operations that change the machine need administrator authorization on every request.
    public var needsAuthorization: Bool {
        switch self {
        case .inspect, .journal, .cancel, .hasPayload, .importCatalog: return false
        default: return true
        }
    }
}

public enum HelperResponse: Codable, Sendable {
    case done
    case flag(Bool)
    case inspection(Inspection)
    case journal(Journal?)
    case backup(BackupManifest)
    case path(String)
    case failure(String)
}

public enum HelperCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data { try JSON.encoder.encode(value) }
    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try JSON.decoder.decode(type, from: data) }
}
