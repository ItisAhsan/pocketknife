import Foundation
import IOKit
import CoreGraphics

struct DisplayInfo: Hashable {
    let key: String          // "vendor:product:serial" — stable across ports and reboots
    let name: String
    let vendor: UInt32
    let product: UInt32
    let serial: String
    let encoding: Int        // 0 = RGB 4:4:4 only
    var advertisesYCbCr: Bool { encoding != 0 }
    var encodingLabel: String {
        ["RGB only", "RGB + YCbCr 4:4:4", "RGB + YCbCr 4:2:2", "RGB + YCbCr 4:4:4 + 4:2:2"][encoding & 3]
    }
}

final class DisplayManager {
    static let shared = DisplayManager()

    private typealias CreateFn   = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyEDIDFn = @convention(c) (CFTypeRef?, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias SetVirtFn  = @convention(c) (CFTypeRef?, UInt32, CFData?) -> IOReturn
    private typealias DetectFn   = @convention(c) () -> Void

    private var createFn: CreateFn?
    private var copyEDIDFn: CopyEDIDFn?
    private var setVirtFn: SetVirtFn?
    private var detectFn: DetectFn?
    private(set) var available = false

    private init() {
        guard let iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return }
        let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        func sym<T>(_ h: UnsafeMutableRawPointer?, _ n: String, _ t: T.Type) -> T? {
            guard let h = h, let p = dlsym(h, n) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        createFn   = sym(iok, "IOAVServiceCreateWithService", CreateFn.self)
        copyEDIDFn = sym(iok, "IOAVServiceCopyEDID", CopyEDIDFn.self)
        setVirtFn  = sym(iok, "IOAVServiceSetVirtualEDIDMode", SetVirtFn.self)
        detectFn   = sym(sky, "SLSDetectDisplays", DetectFn.self)
        available  = createFn != nil && copyEDIDFn != nil && setVirtFn != nil
    }

    // MARK: EDID

    private func descriptor(_ e: [UInt8], _ tag: UInt8) -> String {
        var off = 54
        while off <= 108 {
            if e[off] == 0, e[off+1] == 0, e[off+2] == 0, e[off+3] == tag {
                var s = ""
                for i in 5..<18 {
                    let c = e[off+i]
                    if c == 0x0A { break }
                    s.append(Character(UnicodeScalar(c)))
                }
                return s.trimmingCharacters(in: .whitespaces)
            }
            off += 18
        }
        return ""
    }

    private func fixChecksum(_ e: inout [UInt8], _ base: Int) {
        var s = 0
        for i in 0..<127 { s += Int(e[base + i]) }
        e[base + 127] = UInt8((256 - (s % 256)) % 256)
    }

    /// Clear every YCbCr capability bit, then repair both checksums.
    private func stripYCbCr(_ e: [UInt8]) -> [UInt8] {
        var p = e
        p[24] &= ~0x18                                        // base: colour encoding -> RGB only
        if p.count >= 132, p[128] == 0x02 { p[131] &= ~0x30 } // CTA: drop 4:4:4 and 4:2:2
        fixChecksum(&p, 0)
        if p.count >= 256 { fixChecksum(&p, 128) }
        return p
    }

    // MARK: enumeration

    private func forEachExternal(_ body: (DisplayInfo, CFTypeRef, [UInt8]) -> Void) {
        guard available else { return }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }

        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            let loc = IORegistryEntrySearchCFProperty(svc, kIOServicePlane, "Location" as CFString,
                        kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)) as? String
            if loc == "Embedded" { continue }               // never touch the built-in panel

            guard let avU = createFn?(kCFAllocatorDefault, svc) else { continue }
            let av = avU.takeRetainedValue()

            var outData: Unmanaged<CFData>?
            guard copyEDIDFn?(av, &outData) == kIOReturnSuccess,
                  let cf = outData?.takeRetainedValue() else { continue }
            let e = [UInt8](cf as Data)
            guard e.count >= 128 else { continue }

            let vendor  = UInt32(e[8]) << 8 | UInt32(e[9])
            let product = UInt32(e[10]) | UInt32(e[11]) << 8
            let serial  = descriptor(e, 0xFF)
            var name    = descriptor(e, 0xFC)
            if name.isEmpty { name = "Display" }

            let info = DisplayInfo(key: "\(vendor):\(product):\(serial.isEmpty ? "*" : serial)",
                                   name: name, vendor: vendor, product: product,
                                   serial: serial, encoding: Int((e[24] >> 3) & 3))
            body(info, av, e)
        }
    }

    func list() -> [DisplayInfo] {
        var out: [DisplayInfo] = []
        forEachExternal { info, _, _ in out.append(info) }
        return out
    }

    // MARK: actions

    @discardableResult
    func apply(keys: Set<String>) -> Int {
        var n = 0
        forEachExternal { info, av, edid in
            guard keys.contains(info.key), info.advertisesYCbCr else { return }
            let patched = self.stripYCbCr(edid)
            let data = Data(patched) as CFData
            if self.setVirtFn?(av, 1, data) == kIOReturnSuccess { n += 1 }
        }
        if n > 0 { detectFn?() }
        return n
    }

    /// Run `body` with the live IOAVService for one display, if it is attached.
    func withService(key: String, _ body: (CFTypeRef) -> Void) {
        forEachExternal { info, av, _ in
            if info.key == key { body(av) }
        }
    }

    func reset(key: String? = nil) {
        var any = false
        forEachExternal { info, av, _ in
            guard key == nil || key == info.key else { return }
            _ = self.setVirtFn?(av, 0, nil)
            any = true
        }
        if any { detectFn?() }
    }
}
