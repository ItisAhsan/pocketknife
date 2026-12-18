import Foundation

struct VolumeInfo {
    let name: String
    let path: String
    let fsType: String
    let readOnly: Bool
}

enum NTFSManager {

    /// Every mounted volume, with its real filesystem type from statfs.
    static func volumes() -> [VolumeInfo] {
        var out: [VolumeInfo] = []
        guard let urls = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: [.volumeNameKey], options: []) else { return out }
        for u in urls {
            var s = statfs()
            guard statfs(u.path, &s) == 0 else { continue }
            var type = withUnsafePointer(to: &s.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            type = type.lowercased()
            let name = (try? u.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? u.lastPathComponent
            out.append(VolumeInfo(name: name, path: u.path, fsType: type,
                                  readOnly: (s.f_flags & UInt32(MNT_RDONLY)) != 0))
        }
        return out
    }

    static func ntfsVolumes() -> [VolumeInfo] {
        volumes().filter { $0.fsType.contains("ntfs") }
    }

    /// A third-party NTFS driver that can actually write, if one is installed.
    /// Apple's own /System/Library/Filesystems/ntfs.fs is read-only and does not count.
    static func writeDriver() -> String? {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: "/Library/Filesystems") {
            for i in items where i.lowercased().contains("ntfs") {
                return "/Library/Filesystems/\(i)"
            }
        }
        for p in ["/usr/local/bin/ntfs-3g", "/opt/homebrew/bin/ntfs-3g"] where fm.fileExists(atPath: p) {
            return p
        }
        // FSKit extensions registered on the system
        let out = run("/usr/bin/pluginkit", ["-mv", "-p", "com.apple.fskit.fsmodule"])
        for line in out.split(separator: "\n") where line.lowercased().contains("ntfs") {
            return String(line).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: d, encoding: .utf8) ?? ""
    }
}
