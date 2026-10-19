import SwiftUI
import AppKit

// MARK: - GlucyScopeApp (@main: menu bar popover + workbench + settings)

@main
struct GlucyScopeApp: App {
    @State private var store = GlucoseStore.shared

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView()
                .environment(store)
                .onAppear {
                    NSApp.setActivationPolicy(.accessory)
                    // Activation is what lets trackpad gestures (pinch) reach
                    // us at all: macOS routes touch-gesture events only to the
                    // active app, while clicks/scroll work inactive. A faceless
                    // agent never activates on its own.
                    NSApp.activate(ignoringOtherApps: true)
                    store.startPolling()
                }
        } label: {
            MenuBarLabelView()
                .environment(store)
        }
        .menuBarExtraStyle(.window)

        Window("GlucyScope Workbench", id: "workbench") {
            WorkbenchWindowView()
                .environment(store)
                .onAppear {
                    NSApp.setActivationPolicy(.accessory)
                    NSApp.activate(ignoringOtherApps: true)
                    Task { await store.fetchFullHistory() }
                }
        }
        .defaultSize(width: 1320, height: 720)

        Window("GlucyScope Settings", id: "settings") {
            SettingsWindowView()
                .environment(store)
                .onAppear {
                    NSApp.setActivationPolicy(.accessory)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 560, height: 640)
    }
}
