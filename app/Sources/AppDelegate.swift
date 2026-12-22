import AppKit
import CoreGraphics
import ServiceManagement

private var suppressUntil = Date.distantPast

/// C callback: fires on every display change, including the storm our own re-detect causes.
func displayReconfigured(_ id: CGDirectDisplayID,
                         _ flags: CGDisplayChangeSummaryFlags,
                         _ ctx: UnsafeMutableRawPointer?) {
    guard flags.contains(.addFlag) || flags.contains(.setModeFlag)
            || flags.contains(.desktopShapeChangedFlag) else { return }
    if Date() < suppressUntil { return }
    suppressUntil = Date().addingTimeInterval(5)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        (NSApp.delegate as? AppDelegate)?.applyAll()
    }
}

final class DisplaySlider: NSSlider {
    var displayKey = ""
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let rgbKey = "forcedDisplays"
    private let brightKey = "brightness"
    private let brightOffKey = "brightnessOff"

    private var forced: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: rgbKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: rgbKey) }
    }
    private var brightness: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: brightKey) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: brightKey) }
    }
    /// Displays the user has opted out of brightness control entirely.
    /// Absent means enabled, so existing setups keep working.
    private var brightnessOff: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: brightOffKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: brightOffKey) }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "wrench.and.screwdriver",
                                           accessibilityDescription: "Pocketknife")
        statusItem.button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        CGDisplayRegisterReconfigurationCallback(displayReconfigured, nil)
        applyAll()
    }

    /// Never leave a display dimmed with nothing running to undo it.
    func applicationWillTerminate(_ note: Notification) {
        BrightnessManager.shared.restoreAll()
    }

    // MARK: menu building

    func menuWillOpen(_ menu: NSMenu) { rebuild(menu) }

    private func header(_ s: String) -> NSMenuItem {
        let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor])
        i.isEnabled = false
        return i
    }

    private func note(_ s: String) -> NSMenuItem {
        let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.tertiaryLabelColor])
        i.isEnabled = false
        return i
    }

    private func sliderRow(for d: DisplayInfo) -> NSMenuItem {
        let item = NSMenuItem()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))

        let label = NSTextField(labelWithString: "Brightness")
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 22, y: 7, width: 68, height: 16)
        view.addSubview(label)

        let s = DisplaySlider(frame: NSRect(x: 94, y: 5, width: 132, height: 20))
        s.minValue = BrightnessManager.floor
        s.maxValue = 1.0
        s.doubleValue = brightness[d.key] ?? 1.0
        s.displayKey = d.key
        s.isContinuous = true
        s.target = self
        s.action = #selector(brightnessChanged(_:))
        view.addSubview(s)

        item.view = view
        return item
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(header("DISPLAYS"))
        if !DisplayManager.shared.available {
            menu.addItem(note("  Private display API unavailable"))
        } else {
            let displays = DisplayManager.shared.list()
            if displays.isEmpty { menu.addItem(note("  No external displays")) }
            for d in displays {
                let item = NSMenuItem(title: "  \(d.name)",
                                      action: #selector(toggleDisplay(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = d.key
                item.state = forced.contains(d.key) ? .on : .off
                menu.addItem(item)

                let bEnabled = !brightnessOff.contains(d.key)
                if bEnabled {
                    // probing costs I2C traffic, so only do it when the feature is on
                    let how = BrightnessManager.shared.method(for: d)
                    menu.addItem(note("      \(d.encodingLabel) · \(how.rawValue) brightness"))
                } else {
                    menu.addItem(note("      \(d.encodingLabel)"))
                }

                let bt = NSMenuItem(title: "      Brightness Control",
                                    action: #selector(toggleBrightnessControl(_:)), keyEquivalent: "")
                bt.target = self
                bt.representedObject = d.key
                bt.state = bEnabled ? .on : .off
                menu.addItem(bt)

                if bEnabled { menu.addItem(sliderRow(for: d)) }
            }
            if !displays.isEmpty {
                let re = NSMenuItem(title: "  Reapply Now", action: #selector(reapply), keyEquivalent: "")
                re.target = self; menu.addItem(re)
                let cl = NSMenuItem(title: "  Reset Display Overrides", action: #selector(clearAll), keyEquivalent: "")
                cl.target = self; menu.addItem(cl)
            }
        }

        menu.addItem(.separator())
        menu.addItem(header("NTFS VOLUMES"))
        let parts = NTFSManager.partitions()
        if parts.isEmpty {
            menu.addItem(note("  None attached"))
        } else {
            for part in parts {
                let state = part.isMounted ? (part.readOnly ? "read-only" : "read-write") : "not mounted"
                let item = NSMenuItem(title: "  \(part.name) — \(state)",
                                      action: #selector(revealVolume(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = part.device
                item.isEnabled = part.isMounted
                menu.addItem(item)

                if let why = NTFSManager.readOnlyReason(part) { menu.addItem(note("      \(why)")) }

                let act = NSMenuItem(title: part.isMounted ? "      Unmount" : "      Mount",
                                     action: #selector(toggleMount(_:)), keyEquivalent: "")
                act.target = self
                act.representedObject = part.device
                menu.addItem(act)
            }
        }

        let drv = NTFSManager.installedDriver()
        menu.addItem(note(drv == .none
            ? "  No write driver — macOS NTFS is read-only"
            : "  Write driver: \(drv.rawValue)"))
        if drv == .none {
            let g = NSMenuItem(title: "  About write support…", action: #selector(openDriverHelp), keyEquivalent: "")
            g.target = self; menu.addItem(g)
        }

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)
        let q = NSMenuItem(title: "Quit Pocketknife", action: #selector(quit), keyEquivalent: "q")
        q.target = self; menu.addItem(q)
    }

    // MARK: actions

    func applyAll() {
        suppressUntil = Date().addingTimeInterval(5)
        if !forced.isEmpty { DisplayManager.shared.apply(keys: forced) }
        let saved = brightness
        guard !saved.isEmpty else { return }
        for d in DisplayManager.shared.list() {
            if brightnessOff.contains(d.key) { continue }
            if let lvl = saved[d.key], lvl < 1.0 {
                BrightnessManager.shared.set(d, level: lvl)
            }
        }
    }

    @objc private func brightnessChanged(_ sender: DisplaySlider) {
        guard !brightnessOff.contains(sender.displayKey),
              let d = DisplayManager.shared.list().first(where: { $0.key == sender.displayKey })
        else { return }
        BrightnessManager.shared.set(d, level: sender.doubleValue)
        var b = brightness
        b[sender.displayKey] = sender.doubleValue
        brightness = b
    }

    @objc private func toggleBrightnessControl(_ sender: NSMenuItem) {
        guard let k = sender.representedObject as? String else { return }
        var off = brightnessOff
        if off.contains(k) {
            off.remove(k)
            brightnessOff = off
        } else {
            off.insert(k)
            brightnessOff = off
            var b = brightness
            b.removeValue(forKey: k)        // forget the level too, so re-enabling starts clean
            brightness = b
        }
        // Gamma restore is system-wide, so put everything back and reapply what is still on.
        BrightnessManager.shared.restoreAll()
        applyAll()
    }

    @objc private func toggleDisplay(_ sender: NSMenuItem) {
        guard let k = sender.representedObject as? String else { return }
        var f = forced
        if f.contains(k) { f.remove(k); forced = f; DisplayManager.shared.reset(key: k) }
        else             { f.insert(k); forced = f; applyAll() }
    }

    @objc private func reapply() { applyAll() }

    @objc private func clearAll() {
        DisplayManager.shared.reset()
        BrightnessManager.shared.restoreAll()
        brightness = [:]
    }

    @objc private func revealVolume(_ sender: NSMenuItem) {
        guard let dev = sender.representedObject as? String,
              let part = NTFSManager.partitions().first(where: { $0.device == dev }),
              let path = part.mountPath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    /// Mounting goes through Disk Arbitration, the only route both third-party
    /// drivers document as working on a physical disk.
    @objc private func toggleMount(_ sender: NSMenuItem) {
        guard let dev = sender.representedObject as? String,
              let part = NTFSManager.partitions().first(where: { $0.device == dev }) else { return }
        let mounted = part.isMounted
        DispatchQueue.global(qos: .userInitiated).async {
            let out = mounted ? NTFSManager.unmount(dev) : NTFSManager.mount(dev)
            NSLog("Pocketknife: %@ %@ — %@", mounted ? "unmount" : "mount", dev,
                  out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    @objc private func openDriverHelp() {
        if let u = URL(string: "https://github.com/dr-kbadawi/ttntfs") { NSWorkspace.shared.open(u) }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Pocketknife: login item failed — %@", error.localizedDescription) }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
