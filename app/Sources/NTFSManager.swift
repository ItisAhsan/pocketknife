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
    let scheme: String            // raw diskutil Content string, kept for diagnostics
    var isMounted: Bool { mountPath != nil }
}

enum NTFSDriver: String {
    case ttntfs   = "TT NTFS Native"
    case ntfs4mac = "NTFS4Mac"
    case ntfs3g   = "ntfs-3g"
    case none     = "none"
}

enum NTFSManager {

    /// `diskutil list` reports Content from the PARTITION SCHEME, not from the
    /// filesystem on it. Tested against mkntfs-built images of all three layouts:
    ///
    ///     MBR partition type 0x07   -> "Windows_NTFS"
    ///     GPT basic data partition  -> "Microsoft Basic Data"
    ///     partitionless whole disk  -> ""        (IOContent is None)
    ///
    /// All three are NTFS. Matching only "Windows_NTFS" — the Content Hint in
    /// /System/Library/Filesystems/ntfs.fs/Contents/Info.plist — therefore finds
    /// MBR-formatted sticks and silently misses every GPT-formatted drive.
    /// So Content is only a cheap pre-filter; the filesystem itself is confirmed
    /// with `diskutil info`, whose FilesystemType is "ntfs" for all three.
    static let schemeHints: Set<String> = ["Windows_NTFS", "Microsoft Basic Data", ""]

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

    private static func plist(_ args: [String]) -> [String: Any]? {
        guard let data = runData("/usr/sbin/diskutil", args),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        else { return nil }
        return obj as? [String: Any]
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

    /// Device identifiers whose scheme makes them worth asking about, paired with
    /// the raw Content string. Costs no subprocesses: on a Mac with no NTFS media
    /// attached this is usually empty, so partitions() stays free.
    static func candidates() -> [(device: String, content: String)] {
        guard let root = plist(["list", "-plist"]),
              let disks = root["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
        var out: [(String, String)] = []
        for disk in disks {
            // A whole disk formatted NTFS with no partition table is common on USB
            // sticks; its Content is the empty string, so it must be considered
            // alongside the partitions of disks that do have a map.
            for entry in [disk] + ((disk["Partitions"] as? [[String: Any]]) ?? []) {
                guard let dev = entry["DeviceIdentifier"] as? String,
                      let content = entry["Content"] as? String,
                      schemeHints.contains(content) else { continue }
                out.append((dev, content))
            }
        }
        return out
    }

    /// NTFS partitions whether or not they are mounted — an unmounted one is
    /// invisible to statfs, and that is exactly the case worth surfacing.
    static func partitions() -> [NTFSPartition] {
        var out: [NTFSPartition] = []
        for c in candidates() {
            guard let info = plist(["info", "-plist", c.device]),
                  (info["FilesystemType"] as? String)?.lowercased() == "ntfs" else { continue }

            let name = (info["VolumeName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? c.device
            let mount = (info["MountPoint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let size = (info["TotalSize"] as? NSNumber)?.int64Value
                ?? (info["Size"] as? NSNumber)?.int64Value ?? 0

            // When mounted, statfs is authoritative about how it is actually
            // mounted. When it is not, diskutil's own verdict is all there is.
            var ro = !((info["WritableVolume"] as? Bool) ?? true)
            var hib = false
            if let m = mount {
                var s = statfs()
                if statfs(m, &s) == 0 { ro = (s.f_flags & UInt32(MNT_RDONLY)) != 0 }
                hib = FileManager.default.fileExists(atPath: m + "/hiberfil.sys")
            }
            out.append(NTFSPartition(device: c.device, name: name, mountPath: mount,
                                     readOnly: ro, sizeBytes: size, hibernated: hib,
                                     scheme: c.content))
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
        guard p.readOnly else { return nil }
        if p.hibernated { return "Windows is hibernated — unsafe to write" }
        if installedDriver() == .none { return "macOS NTFS driver is read-only" }
        return p.isMounted ? "mounted read-only" : "volume reports read-only"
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

    // MARK: diagnostics

    /// What the app actually sees, for someone with a real NTFS drive to paste
    /// into a bug report. Every NTFS path in here is hard to test without the
    /// hardware, so the next best thing is making the evidence easy to send.
    static func diagnostics() -> String {
        var s = "Pocketknife NTFS diagnostics\n"
        s += "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        s += "write driver: \(installedDriver().rawValue)\n\n"

        let cands = candidates()
        s += "candidate devices by scheme Content (\(cands.count)):\n"
        if cands.isEmpty { s += "  none\n" }
        for c in cands {
            let info = plist(["info", "-plist", c.device])
            let fs = (info?["FilesystemType"] as? String) ?? "-"
            let pers = (info?["FilesystemName"] as? String) ?? "-"
            let wr = (info?["WritableVolume"] as? Bool).map(String.init) ?? "-"
            s += "  \(c.device)  Content=\"\(c.content)\"  FilesystemType=\(fs)"
            s += "  FilesystemName=\(pers)  WritableVolume=\(wr)\n"
        }

        let parts = partitions()
        s += "\nclassified as NTFS (\(parts.count)):\n"
        if parts.isEmpty { s += "  none\n" }
        for p in parts {
            s += "  \(p.device) \"\(p.name)\" scheme=\"\(p.scheme)\" size=\(p.sizeBytes)\n"
            s += "    mounted=\(p.isMounted) at \(p.mountPath ?? "-")"
            s += " readOnly=\(p.readOnly) hibernated=\(p.hibernated)\n"
            s += "    reason=\(readOnlyReason(p) ?? "none")\n"
            if let m = p.mountPath {
                var st = statfs()
                if statfs(m, &st) == 0 {
                    s += "    statfs f_flags=0x\(String(st.f_flags, radix: 16))"
                    s += " MNT_RDONLY=\((st.f_flags & UInt32(MNT_RDONLY)) != 0)\n"
                }
            }
        }

        let vols = ntfsVolumes()
        s += "\nmounted volumes statfs says are ntfs (\(vols.count)):\n"
        if vols.isEmpty { s += "  none\n" }
        for v in vols { s += "  \"\(v.name)\" at \(v.path) fs=\(v.fsType) readOnly=\(v.readOnly)\n" }
        return s
    }
}
