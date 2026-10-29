import SwiftUI
import AppKit

// MARK: - AuxiliaryWindowController (Workbench + Settings)
//
// SwiftUI `Window` scenes open themselves at launch and re-appear on every
// app activation — wrong for a menu-bar agent. These windows are created on
// demand instead, so they exist only when the user asks for them.

@MainActor
final class AuxiliaryWindowController {
    static let shared = AuxiliaryWindowController()

    private var workbenchWindow: NSWindow?
    private var settingsWindow: NSWindow?

    private init() {}

    func showWorkbench() {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        if let w = workbenchWindow {
            w.makeKeyAndOrderFront(nil)
            w.orderFrontRegardless()
            return
        }
        let view = WorkbenchWindowView()
            .environment(GlucoseStore.shared)
        let hosting = NSHostingView(rootView: view)
        let w = makeWindow(
            title: "GlucyScope Workbench",
            content: hosting,
            size: NSSize(width: 1320, height: 720),
            minSize: NSSize(width: 1100, height: 620)
        )
        workbenchWindow = w
        w.makeKeyAndOrderFront(nil)
        Task { await GlucoseStore.shared.fetchFullHistory() }
    }

    func showSettings() {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            w.orderFrontRegardless()
            return
        }
        let view = SettingsWindowView()
            .environment(GlucoseStore.shared)
        let hosting = NSHostingView(rootView: view)
        // The window owns its size. A fixed SwiftUI root (or its intrinsic
        // content width) can otherwise overflow a restored, narrower window.
        hosting.sizingOptions = []
        let w = makeWindow(
            title: "GlucyScope Settings",
            content: hosting,
            size: NSSize(width: 620, height: 760),
            minSize: NSSize(width: 560, height: 560)
        )
        settingsWindow = w
        w.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(
        title: String,
        content: NSView,
        size: NSSize,
        minSize: NSSize
    ) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = title
        w.contentView = content
        w.setContentSize(size)
        w.minSize = minSize
        w.isReleasedWhenClosed = false
        w.center()
        w.setFrameAutosaveName("GlucyScope." + title.replacingOccurrences(of: " ", with: ""))
        return w
    }
}
