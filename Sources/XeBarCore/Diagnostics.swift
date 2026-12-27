import Foundation

/// Produces a report that is safe to share: identifiers, addresses, names and home folders are replaced.
public enum Diagnostics {
    public static func redact(_ text: String, userName: String = NSUserName(), hostName: String = ProcessInfo.processInfo.hostName) -> String {
        var out = text
        var seen: [String: String] = [:]
        func replace(_ pattern: String, _ label: String, numbered: Bool = false) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            for m in regex.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
                guard let r = Range(m.range, in: out) else { continue }
                var name = "<\(label)>"
                if numbered {
                    let key = out[r].uppercased()
                    if seen[key] == nil { seen[key] = "<\(label)-\(seen.count + 1)>" }
                    name = seen[key]!
                }
                out.replaceSubrange(r, with: name)
            }
        }
        replace(#"[0-9A-F]{8}-(?:[0-9A-F]{4}-){3}[0-9A-F]{12}"#, "uuid", numbered: true)
        replace(#"\b(?:[0-9A-F]{2}[:-]){5}[0-9A-F]{2}\b"#, "mac-address")
        replace(#"\b(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}\b"#, "ip-address")
        replace(#"\b(?:[0-9A-F]{1,4}:){3,7}[0-9A-F]{1,4}\b"#, "ip-address")
        replace(#"(?<=["'\s:=])(?:C02|C07|C17|F5K|G8|H4T|W8|D25)[0-9A-Z]{7,9}\b"#, "serial")
        replace(#""?(?:SystemSerialNumber|MLB|SystemUUID|ROM|serial[-_ ]?number)"?\s*[:=]\s*"?[^\s",}]+"#, "serial-field")
        replace(#"/Users/[^/\s"\\]+"#, "home")
        replace(#"/Volumes/[^/"\n\\]+"#, "volume")
        for (name, label) in [(userName, "user"), (hostName, "computer")] where name.count > 2 && !["root", "runner", "localhost"].contains(name) {
            replace(#"(?<![A-Z0-9])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Z0-9])"#, label)
        }
        return out
    }

    public static func report(_ inspection: Inspection?, upstream: [Component: UpstreamStatus], appVersion: String, log: [String]) -> String {
        var lines = ["XeBar \(appVersion) diagnostics", ""]
        if var i = inspection {
            // Volume names are chosen by people and can identify them.
            i.host.partitions = i.host.partitions.map { var p = $0; p.volumeName = p.volumeName == nil ? nil : "<name>"; p.mountPoint = nil; return p }
            i.candidates = i.candidates.map { var c = $0; c.partition.volumeName = nil; c.partition.mountPoint = nil; return c }
            i.graphics.files = [:]
            i.backups = i.backups.map { var b = $0; b.efi = [:]; b.graphics = [:]; b.support = [:]; return b }
            lines.append(String(decoding: (try? JSON.encoder.encode(i)) ?? Data(), as: UTF8.self))
        } else { lines.append("No inspection has completed.") }
        lines.append("\nUpstream releases")
        for (c, s) in upstream.sorted(by: { $0.key < $1.key }) { lines.append("  \(c.title): \(s.latest?.description ?? "unknown") \(s.problem ?? "")") }
        lines.append("\nLog")
        lines += log
        return redact(lines.joined(separator: "\n"))
    }
}
