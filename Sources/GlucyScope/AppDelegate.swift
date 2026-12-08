import SwiftUI
import AppKit

// MARK: - AppDelegate
//
// Handles URL events (glucyscope://glance, glucyscope://quit) and starts
// telemetry polling at launch — previously polling only began when the
// popover was first opened.

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusPopover: StatusPopoverController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusPopover = StatusPopoverController()
        GlucoseStore.shared.startPolling()
        MirrorController.shared.start()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            switch url.host?.lowercased() {
            case "glance": GlancePanelController.shared.toggle()
            case "workbench": AuxiliaryWindowController.shared.showWorkbench()
            case "settings": AuxiliaryWindowController.shared.showSettings()
            case "pair":
                MirrorController.shared.pairNewPhone()
                AuxiliaryWindowController.shared.showSettings()
            case "quit": NSApplication.shared.terminate(nil)
            default: break
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false   // menu bar agent: closing windows must not quit
    }
}
