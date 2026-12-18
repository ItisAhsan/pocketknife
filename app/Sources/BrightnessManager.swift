import Foundation
import IOKit
import CoreGraphics

/// Brightness for external displays.
///
/// Prefers DDC/CI, which drives the monitor's real backlight. Many links cannot carry
/// DDC at all — notably DisplayPort-to-HDMI adapters that do not bridge the I2C lines —
/// so this falls back to a gamma ramp, which dims the signal rather than the backlight.
final class BrightnessManager {
    static let shared = BrightnessManager()

    /// Never go below this. A display left near zero with the app not running looks broken.
    static let floor: Double = 0.25

    private typealias I2CFn = @convention(c) (CFTypeRef?, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> IOReturn
    private var writeI2C: I2CFn?
    private var readI2C: I2CFn?

    private var ddcCapable: [String: Bool] = [:]   // cached per display key

    private init() {
        guard let iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return }
        func sym<T>(_ n: String, _ t: T.Type) -> T? {
            guard let p = dlsym(iok, n) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        writeI2C = sym("IOAVServiceWriteI2C", I2CFn.self)
        readI2C  = sym("IOAVServiceReadI2C", I2CFn.self)
    }

    // MARK: DDC

    private func ddcGet(_ av: CFTypeRef, vcp: UInt8) -> [UInt8]? {
        guard let writeI2C = writeI2C, let readI2C = readI2C else { return nil }
        var req: [UInt8] = [0x82, 0x01, vcp, 0]
        req[3] = 0x6E ^ 0x82 ^ 0x01 ^ vcp
        usleep(10_000)
        _ = req.withUnsafeMutableBytes { writeI2C(av, 0x37, 0x51, $0.baseAddress, 4) }
        usleep(50_000)
        var reply = [UInt8](repeating: 0, count: 11)
        let r = reply.withUnsafeMutableBytes { readI2C(av, 0x37, 0, $0.baseAddress, 11) }
        return r == kIOReturnSuccess ? reply : nil
    }

    /// A link with no DDC still returns bytes — the same bytes, whatever you ask for.
    /// Asking for a real code and a nonsense one and comparing is what separates a
    /// talking monitor from a stale buffer.
    private func probeDDC(_ av: CFTypeRef) -> Bool {
        guard let a = ddcGet(av, vcp: 0x10), let b = ddcGet(av, vcp: 0xAA) else { return false }
        if a == b { return false }                       // static buffer, nobody home
        var ck: UInt8 = 0x50
        for i in 0..<10 { ck ^= a[i] }
        return ck == a[10]
    }

    @discardableResult
    private func ddcSet(_ av: CFTypeRef, vcp: UInt8, value: UInt16) -> Bool {
        guard let writeI2C = writeI2C else { return false }
        var p: [UInt8] = [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF), 0]
        var ck: UInt8 = 0x6E ^ 0x51
        for i in 0..<5 { ck ^= p[i] }
        p[5] = ck
        var ok = false
        for _ in 0..<2 {                                  // MonitorControl sends twice
            usleep(10_000)
            ok = p.withUnsafeMutableBytes { writeI2C(av, 0x37, 0x51, $0.baseAddress, 6) } == kIOReturnSuccess
        }
        return ok
    }

    // MARK: gamma

    private func setGamma(_ display: CGDirectDisplayID, _ level: Double) {
        let n = 256
        var r = [CGGammaValue](repeating: 0, count: n)
        var g = r, b = r
        for i in 0..<n {
            let v = CGGammaValue(Double(i) / Double(n - 1) * level)
            r[i] = v; g[i] = v; b[i] = v
        }
        CGSetDisplayTransferByTable(display, UInt32(n), &r, &g, &b)
    }

    func cgDisplayID(for info: DisplayInfo) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        for i in 0..<Int(n) where CGDisplayVendorNumber(ids[i]) == info.vendor
                               && CGDisplayModelNumber(ids[i]) == info.product {
            return ids[i]
        }
        return nil
    }

    // MARK: public

    enum Method: String { case ddc = "hardware", gamma = "software", none = "unavailable" }

    func method(for info: DisplayInfo) -> Method {
        if let cached = ddcCapable[info.key] { return cached ? .ddc : .gamma }
        var result = Method.gamma
        DisplayManager.shared.withService(key: info.key) { av in
            let ok = self.probeDDC(av)
            self.ddcCapable[info.key] = ok
            result = ok ? .ddc : .gamma
        }
        return result
    }

    /// `level` is 0...1 and is clamped to `floor`.
    func set(_ info: DisplayInfo, level: Double) {
        let lvl = min(1.0, max(Self.floor, level))
        if method(for: info) == .ddc {
            DisplayManager.shared.withService(key: info.key) { av in
                self.ddcSet(av, vcp: 0x10, value: UInt16(lvl * 100))
            }
        } else if let d = cgDisplayID(for: info) {
            setGamma(d, lvl)
        }
    }

    /// Put every display back to its colour profile. Called on quit so nothing is left dim.
    func restoreAll() {
        CGDisplayRestoreColorSyncSettings()
    }
}
