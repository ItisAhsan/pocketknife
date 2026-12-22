import Foundation

struct VolumeInfo {
    let name: String
    let path: String
    let fsType: String
    let readOnly: Bool
}

struct NTFSPartition {
    let device: String            // e.g. disk4s1
    let name: String
    let mountPath: String?
    let readOnly: Bool
    let sizeBytes: Int64
    let hibernated: Bool          // Windows fast-shutdown left hiberfil.sys
    var isMounted: Bool { mountPath != nil }
}

enum NTFSDriver: String {
    case ttntfs   = "TT NTFS Native"
    case ntfs4mac = "NTFS4Mac"
    case ntfs3g   = "ntfs-3g"
    case none     = "none"
}

enum NTFSManager {

    /// The content hint macOS uses for NTFS media. Taken from the Content Hint in
    /// /System/Library/Filesystems/ntfs.fs/Contents/Info.plist, not guessed.
    static let contentHint = "Windows_NTFS"

    // MARK: processes

    static func runData(_ path: String, _ args: [String]) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return d
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> String {
        guard let d = runData(path, args) else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    // MARK: discovery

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

    /// NTFS partitions whether or not they are mounted — an unmounted one is
    /// invisible to statfs, and that is exactly the case worth surfacing.
    static func partitions() -> [NTFSPartition] {
        guard let data = runData("/usr/sbin/diskutil", ["list", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = plist as? [String: Any],
              let disks = root["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }

        var out: [NTFSPartition] = []

        func consider(_ entry: [String: Any]) {
            guard (entry["Content"] as? String) == contentHint,
                  let dev = entry["DeviceIdentifier"] as? String else { return }
            let name = (entry["VolumeName"] as? String) ?? dev
            let rawMount = entry["MountPoint"] as? String
            let mount = (rawMount?.isEmpty ?? true) ? nil : rawMount
            let size = (entry["Size"] as? NSNumber)?.int64Value ?? 0

            var ro = false, hib = false
            if let m = mount {
                var s = statfs()
                if statfs(m, &s) == 0 { ro = (s.f_flags & UInt32(MNT_RDONLY)) != 0 }
                hib = FileManager.default.fileExists(atPath: m + "/hiberfil.sys")
            }
            out.append(NTFSPartition(device: dev, name: name, mountPath: mount,
                                     readOnly: ro, sizeBytes: size, hibernated: hib))
        }

        for disk in disks {
            // A whole disk formatted NTFS with no partition table is common on USB
            // sticks, and Apple registers a "Partitionless" NTFS probe for exactly
            // that case. Walking only the Partitions array would miss it.
            consider(disk)
            for p in (disk["Partitions"] as? [[String: Any]]) ?? [] { consider(p) }
        }
        return out
    }

    static func ntfsVolumes() -> [VolumeInfo] { volumes().filter { $0.fsType.contains("ntfs") } }

    // MARK: driver

    /// Apple's /System/Library/Filesystems/ntfs.fs is read-only and deliberately
    /// does not count here — only a third-party driver can actually write.
    static func installedDriver() -> NTFSDriver {
        let fm = FileManager.default
        if fm.fileExists(atPath: "/Library/Filesystems/ttntfs.fs")   { return .ttntfs }
        if fm.fileExists(atPath: "/Library/Filesystems/ntfs4mac.fs") { return .ntfs4mac }
        for p in ["/usr/local/bin/ntfs-3g", "/opt/homebrew/bin/ntfs-3g"] where fm.fileExists(atPath: p) {
            return .ntfs3g
        }
        return .none
    }

    /// Plain-language reason a volume is not writable.
    static func readOnlyReason(_ p: NTFSPartition) -> String? {
        guard p.isMounted, p.readOnly else { return nil }
        if p.hibernated { return "Windows is hibernated — unsafe to write" }
        if installedDriver() == .none { return "macOS NTFS driver is read-only" }
        return "mounted read-only"
    }

    // MARK: mount control
    //
    // Both third-party drivers document that `mount -F` on a physical disk fails
    // with EACCES on /dev/rdiskN. Disk Arbitration is the route that works, so
    // everything goes through diskutil.

    @discardableResult
    static func mount(_ device: String) -> String { run("/usr/sbin/diskutil", ["mount", device]) }

    @discardableResult
    static func unmount(_ device: String) -> String { run("/usr/sbin/diskutil", ["unmount", device]) }
}
