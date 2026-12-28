import Foundation
import Cocoa
import BizneoCore

// Entry point. Two modes:
//   • default            → run the menu-bar agent
//   • --probe / --once   → fetch once, print a text report, exit (for validation from Terminal)
//   • --dump             → (with --probe) also write raw HTML of each endpoint to /tmp for debugging
//   • --version / -v     → print the version and exit
//   • --clock <word>     → one clock action (in|break|resume|out), then exit (see ClockCLI.swift)
//   • --demo [state]     → run the menu-bar agent on the test fixtures (see Demo.swift)

let args = Set(CommandLine.arguments.dropFirst())

if let idx = CommandLine.arguments.firstIndex(of: "--selftest") {
    let dir = CommandLine.arguments.count > idx + 1 ? CommandLine.arguments[idx + 1]
        : "Tests/BizneoCompanionTests/Fixtures"
    exit(Int32(SelfTest.run(dir: dir)))
}

if args.contains("--version") || args.contains("-v") {
    print("\(AppInfo.name) \(AppInfo.displayVersion)")
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--clock") {
    ClockCLI.run(CommandLine.arguments.dropFirst(i + 1).first)
}

if args.contains("--probe") || args.contains("--once") {
    Probe.run(dump: args.contains("--dump"))
    exit(0)
}

let demo: Snapshot? = {
    guard let i = CommandLine.arguments.firstIndex(of: "--demo") else { return nil }
    let state = CommandLine.arguments.dropFirst(i + 1).first ?? "working"
    guard let s = Demo.snapshot(state) else {
        print("usage: BizneoCompanion --demo [\(Demo.states.joined(separator: "|"))]")
        print("Run it from the repo root: it reads Tests/BizneoCompanionTests/Fixtures.")
        exit(2)
    }
    return s
}()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // menu-bar only, no Dock icon (equivalent to LSUIElement)

// Never displayed (accessory apps don't own the menu bar), but AppKit routes ⌘X/C/V/A/Z
// through the main menu's key equivalents — without it, paste is dead in Settings.
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
let editItem = NSMenuItem()
editItem.submenu = editMenu
app.mainMenu = NSMenu()
app.mainMenu?.addItem(editItem)

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: StatusItemController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            let c = StatusItemController(config: demo == nil ? Config.load() : Demo.config)
            self.controller = c
            c.start(demo: demo)
        }
    }

    /// Quit, logout and shutdown all come through here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let c = controller, c.slackPresenceNeedsReset else { return .terminateNow }
            Task { @MainActor in
                await c.resetSlackPresence()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }
}
let delegate = AppDelegate()
app.delegate = delegate
app.run()
