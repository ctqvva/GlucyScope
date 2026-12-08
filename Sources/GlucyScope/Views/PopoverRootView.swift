import SwiftUI
import AppKit

// MARK: - PopoverRootView (720 x 330 split container + status footer)

struct PopoverRootView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let palette = Palette.current(colorScheme)
        let extraWidth = CGFloat(max(0, MirrorController.shared.selectedHistoryTraces.count - 2)) * 54
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                PopoverChartView()
                    .frame(width: 515)
                Rectangle()
                    .fill(palette.grid.opacity(0.12))
                    .frame(width: 1)
                ReadingsStreamView()
                    .frame(width: 185 + extraWidth)
            }
            .frame(height: 306)
            statusFooter(palette: palette)
                .frame(height: 24)
        }
        .frame(width: 720 + extraWidth, height: 330)
        .background(.regularMaterial)
    }

    private func statusFooter(palette: Palette) -> some View {
        HStack(spacing: 6) {
            sourceDot
            Text(sourceText)
                .font(ThemeFont.mono(10))
                .foregroundStyle(palette.textLabel)
            Spacer()
            Text(store.entries.isEmpty ? "No data" : "\(store.entries.count) readings")
                .font(ThemeFont.mono(10))
                .foregroundStyle(palette.textLabel)
            if store.isLoading { ProgressView().scaleEffect(0.5).frame(width: 12, height: 12) }
            MirrorSensorMenu()
            Button {
                AuxiliaryWindowController.shared.showWorkbench()
            } label: {
                Label("Workbench", systemImage: "chart.bar.xaxis")
            }
            .adaptiveGlassButton()
            .controlSize(.mini)
            Button {
                AuxiliaryWindowController.shared.showSettings()
            } label: {
                Label("Settings", systemImage: "gear")
            }
            .adaptiveGlassButton()
            .controlSize(.mini)
            Button {
                GlancePanelController.shared.toggle()
            } label: {
                Label("Glance", systemImage: "rectangle.on.rectangle")
            }
            .adaptiveGlassButton()
            .controlSize(.mini)
            .help("Floating desktop glance (always on top)")
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit", systemImage: "power")
            }
            .adaptiveGlassButton()
            .controlSize(.mini)
            .help("Quit GlucyScope")
        }
        .padding(.horizontal, 10)
    }

    private var sourceDot: some View {
        let color: Color = {
            switch store.activeSource {
            case .primary: return .green
            case .fallback: return .orange
            case .mirror: return MirrorController.shared.isProvidingData ? .green : .orange
            case .cache: return .gray
            case .none: return .red
            }
        }()
        return Circle().fill(color).frame(width: 6, height: 6)
            .help(sourceText)
    }

    private var sourceText: String {
        let base: String = {
            switch store.activeSource {
            case .primary: return "Primary"
            case .fallback: return "Fallback"
            case .mirror: return "JugglucoNG"
            case .cache: return "Cache"
            case .none: return "Offline"
            }
        }()
        if store.activeSource == .mirror { return MirrorController.shared.summary }
        if let date = store.lastFetchDate {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return "\(base) · \(f.string(from: date))"
        }
        if let err = store.lastError { return "\(base) · \(err)" }
        return base
    }
}
