import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - SettingsWindowView (native grouped Form + Quit)

struct SettingsWindowView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var importResult: String?
    @State private var testResult: String?
    @State private var isTesting = false

    var body: some View {
        @Bindable var s = store
        Form {
            MirrorSettingsSections()
            connectionSection(store: $s)
            thresholdsSection(store: $s)
            displaySection(store: $s)
            alertsSection(store: $s)
            dataSection()
            quitSection()
        }
        .formStyle(.grouped)
        .frame(minWidth: 560, idealWidth: 620, maxWidth: .infinity,
               minHeight: 560, idealHeight: 760, maxHeight: .infinity)
        .navigationTitle("GlucyScope Settings")
        .onAppear {
            NSApp.setActivationPolicy(.accessory)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: Connection & failover

    private func connectionSection(store: Bindable<GlucoseStore>) -> some View {
        Section {
            LabeledContent("Primary endpoint") {
                TextField("http://192.168.1.142:17580/sgv.json", text: store.config.primaryEndpoint)
                    .font(ThemeFont.mono(11))
                    .labelsHidden()
                    .frame(maxWidth: 300)
            }
            .help("Juggluco LAN URL, e.g. http://192.168.1.142:17580/sgv.json")
            Picker("Primary mode", selection: store.config.primaryMode) {
                Text("Juggluco Web").tag(EndpointMode.jugglucoWeb)
                Text("Nightscout").tag(EndpointMode.nightscout)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle("Enable fallback endpoint", isOn: store.config.fallbackEnabled)
            if store.wrappedValue.config.fallbackEnabled {
                LabeledContent("Fallback endpoint") {
                    TextField("https://…/api/v1/entries/sgv.json", text: store.config.fallbackEndpoint)
                        .font(ThemeFont.mono(11))
                        .labelsHidden()
                        .frame(maxWidth: 300)
                }
                .help("Remote Nightscout URL or Tailscale IP (10s timeout)")
                Picker("Fallback mode", selection: store.config.fallbackMode) {
                    Text("Juggluco Web").tag(EndpointMode.jugglucoWeb)
                    Text("Nightscout").tag(EndpointMode.nightscout)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            HStack {
                Button(isTesting ? "Testing…" : "Test Connection") { testConnection() }
                    .buttonStyle(.bordered)
                    .disabled(isTesting)
                if let t = testResult {
                    Text(t).font(ThemeFont.mono(11)).foregroundStyle(.secondary)
                }
            }
        } header: {
            Label("HTTP source (Juggluco web / Nightscout)", systemImage: "wifi")
        } footer: {
            Text("Source: \(store.wrappedValue.activeSource.rawValue) · LAN → 3s timeout · Cloud → 10s")
                .font(ThemeFont.mono(10))
        }
        .onChange(of: store.wrappedValue.config.primaryEndpoint) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.fallbackEndpoint) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.fallbackEnabled) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.primaryMode) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.fallbackMode) { store.wrappedValue.saveConfiguration() }
    }

    private func testConnection() {
        isTesting = true
        testResult = nil
        Task {
            let client = TelemetryClient()
            let cfg = store.config
            let r = await client.fetchWithFailover(
                count: 5,
                primaryBase: cfg.primaryEndpoint,
                primaryMode: cfg.primaryMode,
                fallbackBase: cfg.effectiveFallbackURL,
                fallbackMode: cfg.fallbackMode
            )
            await MainActor.run {
                if !r.entries.isEmpty {
                    testResult = "OK via \(r.source.rawValue) — \(r.entries.count) rows"
                } else {
                    testResult = r.errorMessage ?? "Failed"
                }
                isTesting = false
            }
        }
    }

    // MARK: Thresholds

    private func thresholdsSection(store: Bindable<GlucoseStore>) -> some View {
        Section {
            HStack {
                Text("Low").frame(width: 130, alignment: .leading)
                Slider(value: store.config.lowThreshold, in: 2.5...5.0, step: 0.1)
                Text(String(format: "%.1f", store.wrappedValue.config.lowThreshold))
                    .font(ThemeFont.mono(11)).frame(width: 36, alignment: .trailing)
            }
            HStack {
                Text("High").frame(width: 130, alignment: .leading)
                Slider(value: store.config.highThreshold, in: 6.0...12.0, step: 0.1)
                Text(String(format: "%.1f", store.wrappedValue.config.highThreshold))
                    .font(ThemeFont.mono(11)).frame(width: 36, alignment: .trailing)
            }
            HStack {
                Text("Urgent low alert <").frame(width: 130, alignment: .leading)
                Slider(value: store.config.urgentLowThreshold, in: 2.0...4.0, step: 0.1)
                Text(String(format: "%.1f", store.wrappedValue.config.urgentLowThreshold))
                    .font(ThemeFont.mono(11)).frame(width: 36, alignment: .trailing)
            }
            HStack {
                Text("High alert >").frame(width: 130, alignment: .leading)
                Slider(value: store.config.highAlertThreshold, in: 10.0...18.0, step: 0.1)
                Text(String(format: "%.1f", store.wrappedValue.config.highAlertThreshold))
                    .font(ThemeFont.mono(11)).frame(width: 36, alignment: .trailing)
            }
            Stepper("\(store.wrappedValue.config.retentionDays) days retention (7–90)",
                    value: store.config.retentionDays, in: 7...90)
        } header: {
            Label("Thresholds (mmol/L)", systemImage: "gauge.with.dots.needle.67percent")
        }
        .onChange(of: store.wrappedValue.config.lowThreshold) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.highThreshold) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.urgentLowThreshold) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.highAlertThreshold) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.retentionDays) { store.wrappedValue.saveConfiguration() }
    }

    // MARK: Display

    private func displaySection(store: Bindable<GlucoseStore>) -> some View {
        Section {
            Toggle("Use mmol/L (off = mg/dL)", isOn: store.config.useMmol)
            Toggle("Show 5-minute delta in menu bar", isOn: store.config.showDeltaInMenuBar)
            HStack {
                Text("Poll interval").frame(width: 130, alignment: .leading)
                Slider(value: store.config.pollIntervalSeconds, in: 5...120, step: 5)
                Text("\(Int(store.wrappedValue.config.pollIntervalSeconds))s")
                    .font(ThemeFont.mono(11)).frame(width: 40, alignment: .trailing)
            }
        } header: {
            Label("Display", systemImage: "eye")
        }
        .onChange(of: store.wrappedValue.config.useMmol) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.showDeltaInMenuBar) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.pollIntervalSeconds) { store.wrappedValue.saveConfiguration() }
    }

    // MARK: Alerts

    private func alertsSection(store: Bindable<GlucoseStore>) -> some View {
        Section {
            Toggle("Enable notifications", isOn: store.config.alertsEnabled)
            Toggle("Urgent low", isOn: store.config.urgentLowAlertEnabled)
            Toggle("High", isOn: store.config.highAlertEnabled)
            Toggle("Rapid fall (DoubleDown ≤ −2 mg/dL/min)", isOn: store.config.rapidFallAlertEnabled)
            Toggle("Stale data (> 20 min without reading)", isOn: store.config.staleAlertEnabled)
        } header: {
            Label("Alerts", systemImage: "bell")
        } footer: {
            Text("Rate-limited: one notification per kind per 30 minutes.")
        }
        .onChange(of: store.wrappedValue.config.alertsEnabled) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.urgentLowAlertEnabled) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.highAlertEnabled) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.rapidFallAlertEnabled) { store.wrappedValue.saveConfiguration() }
        .onChange(of: store.wrappedValue.config.staleAlertEnabled) { store.wrappedValue.saveConfiguration() }
    }

    // MARK: Data

    private func dataSection() -> some View {
        Section {
            HStack {
                Button("Import JSON…") { importJSON() }.buttonStyle(.bordered)
                Button("Export JSON") { exportJSON() }.buttonStyle(.bordered)
                Button("Backfill 32d") {
                    Task { await store.fetchFullHistory() }
                }.buttonStyle(.bordered)
            }
            if let r = importResult {
                Text(r).font(ThemeFont.mono(11)).foregroundStyle(.secondary)
            }
            LabeledContent("Store", value: "~/Library/Application Support/GlucyScope/glucose_history.json")
                .font(ThemeFont.mono(10))
            LabeledContent("Held in memory", value: "\(store.entries.count) readings")
                .font(ThemeFont.mono(10))
            // Build fingerprint: proves which binary is on screen.
            LabeledContent("Build", value: Self.buildTag)
                .font(ThemeFont.mono(10))
        } header: {
            Label("Data", systemImage: "folder")
        }
    }

    private static var buildTag: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    }

    private func importJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let n = store.importJSON(from: url)
            importResult = n > 0 ? "Imported \(n) new readings" : "No new readings (or import failed)"
        }
    }

    private func exportJSON() {
        if let url = StorageManager.shared.exportURL() {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
            importResult = "Exported to \(url.lastPathComponent)"
        } else {
            importResult = "Export failed — no data file yet"
        }
    }

    // MARK: Quit

    private func quitSection() -> some View {
        Section {
            Button {
                GlancePanelController.shared.toggle()
            } label: {
                Label(GlancePanelController.shared.isVisible ? "Hide Glance Panel" : "Show Glance Panel",
                      systemImage: "rectangle.on.rectangle")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit GlucyScope", systemImage: "power")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        } header: {
            Label("Application", systemImage: "app")
        } footer: {
            Text("The Glance panel floats above other windows and needs no widget permissions. System widgets (Desktop, Notification Center) appear once GlucyScope is signed with an Apple Development certificate.")
                .font(ThemeFont.ui(10))
        }
    }
}
