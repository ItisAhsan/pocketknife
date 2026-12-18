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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let key = "forcedDisplays"

    private var forced: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: key) }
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

    // MARK: menu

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

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()

        // ---- Displays ----
        menu.addItem(header("DISPLAYS"))
        if !DisplayManager.shared.available {
            menu.addItem(note("  Private display API unavailable"))
        } else {
            let displays = DisplayManager.shared.list()
            if displays.isEmpty {
                menu.addItem(note("  No external displays"))
            }
            for d in displays {
                let item = NSMenuItem(title: "  \(d.name)",
                                      action: #selector(toggleDisplay(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = d.key
                item.state = forced.contains(d.key) ? .on : .off
                menu.addItem(item)
                menu.addItem(note("      \(d.encodingLabel) · \(d.serial.isEmpty ? "no serial" : d.serial)"))
            }
            if !displays.isEmpty {
                let re = NSMenuItem(title: "  Reapply Now", action: #selector(reapply), keyEquivalent: "")
                re.target = self
                menu.addItem(re)
                let cl = NSMenuItem(title: "  Clear All Overrides", action: #selector(clearAll), keyEquivalent: "")
                cl.target = self
                menu.addItem(cl)
            }
        }

        // ---- NTFS ----
        menu.addItem(.separator())
        menu.addItem(header("NTFS VOLUMES"))
        let vols = NTFSManager.ntfsVolumes()
        if vols.isEmpty {
            menu.addItem(note("  None attached"))
        } else {
            for v in vols {
                let item = NSMenuItem(title: "  \(v.name) — \(v.readOnly ? "read-only" : "read-write")",
                                      action: #selector(openVolume(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = v.path
                menu.addItem(item)
            }
        }
        if let drv = NTFSManager.writeDriver() {
            menu.addItem(note("  Write driver: \((drv as NSString).lastPathComponent)"))
        } else {
            menu.addItem(note("  No write driver installed"))
            let g = NSMenuItem(title: "  Get a write driver…", action: #selector(openDriverHelp), keyEquivalent: "")
            g.target = self
            menu.addItem(g)
        }

        // ---- App ----
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)
        let q = NSMenuItem(title: "Quit Pocketknife", action: #selector(quit), keyEquivalent: "q")
        q.target = self
        menu.addItem(q)
    }

    // MARK: actions

    func applyAll() {
        guard !forced.isEmpty else { return }
        suppressUntil = Date().addingTimeInterval(5)
        DisplayManager.shared.apply(keys: forced)
    }

    @objc private func toggleDisplay(_ sender: NSMenuItem) {
        guard let k = sender.representedObject as? String else { return }
        var f = forced
        if f.contains(k) {
            f.remove(k)
            forced = f
            DisplayManager.shared.reset(key: k)
        } else {
            f.insert(k)
            forced = f
            applyAll()
        }
    }

    @objc private func reapply()  { applyAll() }
    @objc private func clearAll() { DisplayManager.shared.reset() }

    @objc private func openVolume(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: p)
    }

    @objc private func openDriverHelp() {
        if let u = URL(string: "https://github.com/dr-kbadawi/ttntfs") { NSWorkspace.shared.open(u) }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("Pocketknife: login item failed — %@", error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
