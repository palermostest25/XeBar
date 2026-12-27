import Foundation

public enum XeBarIdentity {
    public static let appID = "io.github.palermostest25.XeBar"
    public static let helperID = "io.github.palermostest25.XeBar.Helper"
    public static let helperPlist = "io.github.palermostest25.XeBar.Helper.plist"
    public static let authorizationRight = "io.github.palermostest25.XeBar.modify"
    public static let repository = "palermostest25/XeBar"
    public static let catalogURL = URL(string: "https://raw.githubusercontent.com/palermostest25/XeBar/catalog/catalog.signed.json")!
    public static let releasesPage = URL(string: "https://github.com/palermostest25/XeBar/releases/latest")!
    public static let installPage = URL(string: "https://github.com/palermostest25/XeBar#install")!
    public static let installerURL = URL(string: "https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh")!
    public static let installCommand = "curl -fsSL \(installerURL.absoluteString) | bash"
    /// SHA-1 fingerprint of the owner's own signing certificate, in the form that code requirements use. The private key is never in this repository.
    public static let personalCertificate = "0000000000000000000000000000000000000000"
    public static let storePath = "/Library/Application Support/XeBar"

    /// The version that the install command installs.
    public static func installerVersion(_ script: String) -> Version? {
        script.split(separator: "\n").first { $0.hasPrefix("VERSION=") }.flatMap { Version(String($0.dropFirst(8))) }
    }

    /// Code requirement for the personal build: exact identifier and exactly the owner's certificate. The certificate does not have to be trusted by the system.
    public static func personalRequirement(identifier: String) -> String {
        "identifier \"\(identifier)\" and certificate leaf = H\"\(personalCertificate)\""
    }

    /// Code requirement for the other half of the app: Apple-issued Developer ID, exact identifier, same team.
    public static func requirement(identifier: String, team: String) -> String? {
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// Who signed the running program. Ad-hoc and unsigned builds, and builds signed by anyone else, have no signer.
public enum Signer: Equatable, Sendable {
    case developerID(team: String)
    case personal

    /// What the other half of the app must satisfy.
    public func requirement(identifier: String) -> String? {
        switch self {
        case .developerID(let team): return XeBarIdentity.requirement(identifier: identifier, team: team)
        case .personal: return XeBarIdentity.personalRequirement(identifier: identifier)
        }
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
