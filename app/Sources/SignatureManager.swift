import Foundation

/// One of Mail's signature files as it exists on disk.
struct MailSignature {
    let path: String
    let id: String                      // filename without the extension
    let name: String?                   // display name, if the index gave us one
    let headerLines: [String]           // verbatim, including folded continuations
    let body: String
    let byteCount: Int
    let locked: Bool                    // UF_IMMUTABLE — Mail cannot overwrite it
}

enum SignatureAccess {
    case ok
    case needsFullDiskAccess
    case noMailData

    var label: String {
        switch self {
        case .ok:                  return "readable"
        case .needsFullDiskAccess: return "needs Full Disk Access"
        case .noMailData:          return "Mail has no data folder"
        }
    }
}

enum SignatureManager {

    /// The user's own signature HTML. Deliberately outside ~/Library/Mail so it stays
    /// readable without Full Disk Access and survives Mail being reset or re-synced.
    static var sourcePath: String { NSHomeDirectory() + "/.config/pocketknife/signature.html" }

    /// Where the diagnostic report lands. Also outside the protected folders.
    static var reportPath: String { NSHomeDirectory() + "/.config/pocketknife/mail-report.txt" }

    static var mailRoot: String { NSHomeDirectory() + "/Library/Mail" }

    // MARK: access
    //
    // ~/Library/Mail is protected by TCC. Without Full Disk Access the folder reads as
    // empty rather than failing loudly, so an explicit probe is the only way to tell
    // "no signatures" from "not allowed to look".

    static func access() -> SignatureAccess {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: mailRoot, isDirectory: &isDir), isDir.boolValue else {
            return .noMailData
        }
        guard (try? fm.contentsOfDirectory(atPath: mailRoot)) != nil else {
            return .needsFullDiskAccess
        }
        return .ok
    }

    // MARK: discovery

    /// Mail's data folder is versioned (V2 … V10 …) and the number changes between
    /// macOS releases, so it is discovered, never hard-coded. Newest first.
    static func dataDirs() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: mailRoot) else { return [] }
        return entries
            .compactMap { name -> (Int, String)? in
                guard name.hasPrefix("V"), let n = Int(name.dropFirst()) else { return nil }
                return (n, mailRoot + "/" + name + "/MailData")
            }
            .sorted { $0.0 > $1.0 }
            .map { $0.1 }
            .filter { fm.fileExists(atPath: $0) }
    }

    static func signatureDirs() -> [String] {
        dataDirs().map { $0 + "/Signatures" }.filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Any plist in a MailData folder whose name mentions signatures. Apple has moved
    /// and renamed this index before, so it is matched loosely rather than by one name.
    static func indexPlists() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for dir in dataDirs() {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for e in entries where e.lowercased().contains("signature") && e.hasSuffix(".plist") {
                out.append(dir + "/" + e)
            }
        }
        return out
    }

    /// Best-effort id → display name map, read without assuming Apple's key names.
    static func nameIndex() -> [String: String] {
        var map: [String: String] = [:]
        for path in indexPlists() {
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data,
                                                                          options: [],
                                                                          format: nil) else { continue }
            harvest(plist, into: &map)
        }
        return map
    }

    private static func harvest(_ node: Any, into map: inout [String: String]) {
        if let dict = node as? [String: Any] {
            let id = dict.first { $0.key.lowercased().contains("uniqueid") }?.value as? String
                  ?? dict.first { $0.key == "SignatureID" }?.value as? String
            let name = dict.first { $0.key.lowercased().contains("name") }?.value as? String
            if let id, let name { map[id] = name }
            for v in dict.values { harvest(v, into: &map) }
        } else if let arr = node as? [Any] {
            for v in arr { harvest(v, into: &map) }
        }
    }

    // MARK: reading

    static func isLocked(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
    }

    /// Mail writes these as 7-bit text, but a signature carrying a pasted character
    /// can leave bytes that are not valid UTF-8, so fall back rather than drop the file.
    private static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    static func signatures() -> [MailSignature] {
        let fm = FileManager.default
        let names = nameIndex()
        var out: [MailSignature] = []

        for dir in signatureDirs() {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for e in entries.sorted() where e.hasSuffix(".mailsignature") {
                let path = dir + "/" + e
                guard let data = fm.contents(atPath: path) else { continue }
                let text = decode(data)
                let id = String(e.dropLast(".mailsignature".count))

                // RFC-822 shape: headers, one blank line, then the HTML body.
                var headers: [String] = []
                var body = text
                if let split = text.range(of: "\n\n") {
                    headers = text[text.startIndex..<split.lowerBound]
                        .components(separatedBy: "\n")
                        .filter { !$0.isEmpty }
                    body = String(text[split.upperBound...])
                }

                out.append(MailSignature(path: path, id: id, name: names[id],
                                         headerLines: headers, body: body,
                                         byteCount: data.count, locked: isLocked(path)))
            }
        }
        return out
    }

    // MARK: report

    /// A full dump of what Mail's signature store actually looks like on this machine.
    /// Written so the format can be read rather than guessed before anything writes to it.
    static func report() -> String {
        var s = ""
        func line(_ t: String = "") { s += t + "\n" }

        line("Pocketknife — Mail signature report")
        line("generated \(ISO8601DateFormatter().string(from: Date()))")
        line("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        line()
        line("CONTAINS YOUR SIGNATURE TEXT — read it before sharing it.")
        line()
        line("access to \(mailRoot): \(access().label)")

        guard access() == .ok else {
            line()
            line("Grant Pocketknife Full Disk Access in System Settings →")
            line("Privacy & Security → Full Disk Access, then open this menu again.")
            return s
        }

        let dirs = dataDirs()
        line("MailData folders found: \(dirs.count)")
        for d in dirs { line("  \(d)") }
        line("signature folders: \(signatureDirs().count)")
        for d in signatureDirs() { line("  \(d)") }

        let plists = indexPlists()
        line("index plists: \(plists.count)")
        for p in plists {
            line("  \(p)")
            if let data = FileManager.default.contents(atPath: p),
               let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                line("    top level: \(type(of: obj))")
                line(indent("\(obj)", by: "    "))
            } else {
                line("    unreadable")
            }
        }

        let sigs = signatures()
        line()
        line("signatures: \(sigs.count)")
        for sig in sigs {
            line()
            line("--- \(sig.id) ---")
            line("  name:   \(sig.name ?? "(not in index)")")
            line("  path:   \(sig.path)")
            line("  bytes:  \(sig.byteCount)")
            line("  locked: \(sig.locked)")
            line("  headers:")
            for h in sig.headerLines { line("    | \(h)") }
            line("  body:")
            line(indent(sig.body, by: "    | "))
        }
        return s
    }

    private static func indent(_ text: String, by prefix: String) -> String {
        text.components(separatedBy: "\n").map { prefix + $0 }.joined(separator: "\n")
    }

    @discardableResult
    static func writeReport() -> String? {
        let path = reportPath
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir,
                                                 withIntermediateDirectories: true)
        do {
            try report().write(toFile: path, atomically: true, encoding: .utf8)
            return path
        } catch {
            NSLog("Pocketknife: report write failed — %@", error.localizedDescription)
            return nil
        }
    }
}
