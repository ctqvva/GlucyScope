import AppKit
import Observation
import OSLog
import SwiftUI

/// Owns the status-button click and focus handoff. A retained SwiftUI
/// MenuBarExtra does not reliably reactivate the app on subsequent opens,
/// leaving trackpad gestures routed to the previously active application.
@MainActor
final class StatusPopoverController: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let store = GlucoseStore.shared
    private let log = Logger(subsystem: "com.glucyscope.app", category: "chart-focus")

    override init() {
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: PopoverRootView().environment(store))
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        observeStatus()
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button else { return }
        // Do this on every click, not just on initial SwiftUI appearance.
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidShow(_ notification: Notification) {
        makeChartKey()
        // The native window is attached by AppKit during the show transition.
        // Confirm focus again on the next run-loop turn, guarded by visibility.
        Task { @MainActor [weak self] in
            guard let self, self.popover.isShown else { return }
            self.makeChartKey()
            self.log.debug("Popover active=\(NSApp.isActive) key=\(self.popover.contentViewController?.view.window?.isKeyWindow == true)")
        }
    }

    private func makeChartKey() {
        guard popover.isShown, let window = popover.contentViewController?.view.window else { return }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        if let panel = window as? NSPanel { panel.becomesKeyOnlyIfNeeded = false }
        if !window.isKeyWindow { window.makeKey() }
    }

    private func observeStatus() {
        withObservationTracking {
            let comparison = store.comparisonReadings
            let useMmol = store.config.useMmol
            let title: String
            let tooltip: String?
            if !comparison.isEmpty {
                let readout = MenuSensorValues(readings: comparison, useMmol: useMmol, now: store.comparisonAsOf)
                title = readout.statusText
                tooltip = readout.accessibilitySummary
            } else if let latest = store.latestEntry {
                let metrics = store.latestMetrics
                let arrow = metrics.trendArrow.isEmpty ? "→" : metrics.trendArrow
                let d = useMmol ? metrics.delta5mMmol : metrics.delta5mMmol * GlucoseEntry.mgdlToMmol
                let delta = useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d)
                title = "\(latest.formattedValue(useMmol: useMmol)) \(arrow)" +
                    (store.config.showDeltaInMenuBar ? " \(delta)" : "") + (store.isStale ? " ◷" : "")
                tooltip = store.isStale ? "Stale: no fresh reading" : metrics.trendName
            } else {
                title = "--"
                tooltip = store.lastError
            }
            if item.button?.title != title { item.button?.title = title }
            if item.button?.toolTip != tooltip {
                item.button?.toolTip = tooltip
                item.button?.setAccessibilityLabel(tooltip.map { "\(title), \($0)" } ?? title)
            }
            let count = MirrorController.shared.selectedHistoryTraces.count
            let size = NSSize(width: 720 + CGFloat(max(0, count - 2)) * 54, height: 330)
            if popover.contentSize != size { popover.contentSize = size }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
    }
}
