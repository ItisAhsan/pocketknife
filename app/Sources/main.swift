import AppKit

// Headless diagnostics, so the NTFS paths can be inspected without the menu:
//   Pocketknife.app/Contents/MacOS/Pocketknife --diagnose
if CommandLine.arguments.contains("--diagnose") {
    print(NTFSManager.diagnostics(), terminator: "")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
