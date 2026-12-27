import Foundation
import XeBarCore

// Signs and checks the compatibility catalog. The private key is read from the environment and never printed.
let args = Array(CommandLine.arguments.dropFirst())
func fail(_ s: String) -> Never { FileHandle.standardError.write(Data("catalogtool: \(s)\n".utf8)); exit(1) }

do {
    switch args.first {
    case "keygen" where args.count == 2:
        let key = CatalogEnvelope.makeKey()
        try SafeFiles.writeAtomically(Data(key.privateKey.base64EncodedString().utf8), to: URL(fileURLWithPath: args[1]), mode: 0o600)
        print(key.publicKey.base64EncodedString())
    case "sign" where args.count == 4:
        guard let text = ProcessInfo.processInfo.environment["CATALOG_SIGNING_KEY"], let key = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { fail("CATALOG_SIGNING_KEY is not set") }
        let signed = try CatalogEnvelope.sign(payload: Data(contentsOf: URL(fileURLWithPath: args[1])), keyID: args[3], privateKey: key)
        let catalog = try CatalogEnvelope.open(signed)
        try signed.write(to: URL(fileURLWithPath: args[2]))
        print("Signed sequence \(catalog.sequence), \(catalog.stacks.count) combinations, expires \(catalog.expiresAt)")
    case "verify" where args.count == 2:
        let catalog = try CatalogEnvelope.open(Data(contentsOf: URL(fileURLWithPath: args[1])))
        print("Valid. Sequence \(catalog.sequence), expires \(catalog.expiresAt)")
    default: fail("usage: keygen <private-key-file> | sign <payload> <output> <key-id> | verify <signed>")
    }
} catch { fail("\(error.localizedDescription) \(error)") }
