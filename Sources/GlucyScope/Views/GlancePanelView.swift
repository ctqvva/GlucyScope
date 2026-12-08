import SwiftUI
import AppKit

// MARK: - GlancePanel (always-on-top desktop glance, no signing required)
//
// A floating, non-activating panel that shows the current reading, trend
// arrow, delta, and a recent curve. It is the zero-setup sibling of the
// WidgetKit widgets: same snapshot data, but rendered by the app itself, so
// it works without a code-signing identity.

@MainActor
@Observable
public final class GlancePanelController {
    public static let shared = GlancePanelController()

    public private(set) var isVisible = false

    private var panel: NSPanel?
    private var frameAutosaveName = "GlucyScopeGlancePanel"

    private init() {}

    public func toggle() {
        isVisible ? hide() : show()
    }

    /// URL hook: glucyscope://glance toggles the panel, ://quit exits.
    public func handle(url: URL) {
        switch url.host?.lowercased() {
        case "glance": toggle()
        case "quit": NSApplication.shared.terminate(nil)
        default: break
        }
    }

    public func show() {
        if panel == nil { makePanel() }
        panel?.orderFrontRegardless()
        isVisible = true
    }

    public func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    private func makePanel() {
        let view = GlancePanelView()
            .environment(GlucoseStore.shared)

        let hosting = NSHostingView(rootView: view)
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 236, height: 116),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.contentView = hosting
        p.setFrameAutosaveName(frameAutosaveName)
        if !p.setFrameUsingName(frameAutosaveName) {
            // Default: top-right of the main screen, below the menu bar.
            if let screen = NSScreen.main {
                let r = screen.visibleFrame
                p.setFrameOrigin(NSPoint(x: r.maxX - 252, y: r.maxY - 132))
            }
        }
        p.orderFrontRegardless()
        panel = p
    }
}

// MARK: - Panel content

struct GlancePanelView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = Palette.current(colorScheme)
        let useMmol = store.config.useMmol
        let low = store.config.lowThreshold
        let high = store.config.highThreshold
        let latest = store.latestEntry
        let metrics = store.latestMetrics
        let comparison = store.comparisonReadings
        let comparing = !comparison.isEmpty
        let hasPrimary = comparison.contains { $0.isPrimary == true }
        let spark = !comparing || hasPrimary ? sparkValues() : []

        VStack(alignment: .leading, spacing: 6) {
            if comparing {
                MenuSensorValues(readings: comparison, useMmol: useMmol, now: store.comparisonAsOf)
                    .font(.system(size: 24, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 41)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let latest {
                        Text(latest.formattedValue(useMmol: useMmol))
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(valueColor(latest, palette: palette, low: low, high: high))
                        Text(metrics.trendArrow)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    } else {
                        Text("--")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                    Spacer()
                    if let latest {
                        let d = useMmol ? metrics.delta5mMmol : metrics.delta5mMmol * GlucoseEntry.mgdlToMmol
                        Text(useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.textLabel)
                            .monospacedDigit()
                    }
                }
            }
            Sparkline(valuesMgdl: spark, useMmol: useMmol, color: palette.line)
                .frame(height: 46)
            HStack(spacing: 6) {
                if comparing {
                    if hasPrimary {
                        Text("Primary sensor trend")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.textLabel)
                    }
                } else if latest != nil {
                    Text(metrics.trendName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textLabel)
                    if let stale = store.minutesSinceLastReading, stale > 10 {
                        Text("stale \(Int(stale))m")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Text(store.activeSource.rawValue.capitalized)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textLabel)
            }
        }
        .padding(14)
        .frame(width: 236, height: 116)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .monospacedDigit()
    }

    private func valueColor(_ e: GlucoseEntry, palette: Palette, low: Double, high: Double) -> Color {
        if e.mmol < low { return palette.low }
        if e.mmol > high { return palette.high }
        return palette.textMain
    }

    private func sparkValues() -> [Double] {
        let cutoff = Date().addingTimeInterval(-6 * 3600)
        let slice = store.entries.filter { $0.timestamp >= cutoff }
        return Downsampler.lttb(slice, threshold: 64).map(\.sgv)
    }
}
