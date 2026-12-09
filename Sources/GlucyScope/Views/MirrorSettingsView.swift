import SwiftUI

// MARK: - JugglucoNG companion settings (Form sections)

struct MirrorSettingsSections: View {
    @State private var mirror = MirrorController.shared
    @State private var showNetwork = false

    var body: some View {
        pairingSection
        if !mirror.sensors.isEmpty { sensorSection }
        networkSection
    }

    // MARK: Pairing

    private var pairingSection: some View {
        Section {
            ForEach(mirror.pairings) { pairing in
                pairingRow(pairing)
            }
            if let advertising = mirror.advertisingPairing {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Visible to phones nearby as “GlucyScope on \(Host.current().localizedName ?? "Mac")”",
                          systemImage: "dot.radiowaves.left.and.right")
                        .font(ThemeFont.ui(12, weight: .medium))
                    Text("On the phone: JugglucoNG → Settings → Synchronization. Under nearby devices, tap GlucyScope and confirm. In Clone network, enable Local network discovery on the phone too. Both devices must be on the same Wi-Fi for local pairing; internet connections also need a reachable rendezvous server and, on some networks, TURN.")
                        .font(ThemeFont.ui(11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(mirror.statuses[advertising.id]?.summary ?? "Waiting for phone")
                            .font(ThemeFont.mono(10)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop") { mirror.stopAdvertising() }.controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }
            ForEach(mirror.discovered.filter { phone in
                !mirror.pairings.contains { $0.name == phone.name && $0.kind == phone.kind }
            }) { phone in
                HStack {
                    Label(phone.name, systemImage: "iphone.radiowaves.left.and.right")
                    Text(phone.kind == .hybrid ? "Hybrid" : "Local network")
                        .font(ThemeFont.mono(10)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Connect") { mirror.addDiscovered(phone) }.controlSize(.small)
                }
            }
            HStack {
                Button {
                    mirror.pairNewPhone()
                } label: {
                    Label("Pair JugglucoNG phone", systemImage: "plus.circle")
                }
                .buttonStyle(.bordered)
                .disabled(mirror.advertisingPairing != nil)
                if let pairing = mirror.pairings.first(where: { $0.kind == .hybrid }), mirror.advertisingPairing == nil {
                    Button("Show to phone again") { mirror.advertise(pairing) }
                        .controlSize(.small)
                }
            }
        } header: {
            Label("JugglucoNG", systemImage: "antenna.radiowaves.left.and.right")
        } footer: {
            Text("Receives every sensor JugglucoNG mirrors (Clone), including auto and raw lanes and calibrations. Hybrid connections use the LAN when both devices are home and the rendezvous server with STUN/TURN elsewhere; glucose data stays end-to-end encrypted. Phones that turn on “Broadcast on Network” appear here for local-only connections.")
                .font(ThemeFont.ui(10))
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }

    private func pairingRow(_ pairing: MirrorPairing) -> some View {
        let status = mirror.statuses[pairing.id] ?? .idle
        return HStack(spacing: 8) {
            Circle()
                .fill(status.isConnected ? Color.green : (pairing.enabled ? Color.orange : Color.gray))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(pairing.name).font(ThemeFont.ui(12, weight: .medium))
                Text("\(pairing.kind == .hybrid ? "Hybrid" : "Local") · \(pairing.enabled ? status.summary : "Disabled")")
                    .font(ThemeFont.mono(10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { pairing.enabled }, set: { mirror.setEnabled($0, for: pairing.id) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            Button(role: .destructive) { mirror.remove(pairing.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Forget this phone (delete the pairing on the phone too)")
        }
    }

    // MARK: Sensor + lane

    private var sensorSection: some View {
        Section {
            if !mirror.selectableSensors.isEmpty {
                ForEach(mirror.selectableSensors) { sensor in
                    HStack {
                        Toggle(mirror.sensorLabel(sensor), isOn: Binding(
                            get: { mirror.isChecked(sensor) },
                            set: { _ in mirror.toggleSensor(sensor) }
                        ))
                        .toggleStyle(.checkbox)
                        Spacer()
                        Picker("Value for \(mirror.sensorDisplayName(sensor))", selection: Binding(
                            get: { mirror.lane(for: sensor) },
                            set: { mirror.setLane($0, for: sensor) }
                        )) {
                            ForEach(MirrorLane.allCases) { lane in Text(lane.title).tag(lane) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                if !mirror.sensorSelection.isAutomatic {
                    Button("Use automatic sensor") { mirror.useAutomaticSensor() }
                }
            }
            if let sensor = mirror.selectedSensor {
                LabeledContent("Phone shows", value: viewModeName(sensor.viewMode))
                    .font(ThemeFont.mono(10))
                LabeledContent("Calibration", value: calibrationSummary(sensor))
                    .font(ThemeFont.mono(10))
            }
        } header: {
            Label("Mirrored sensors", systemImage: "sensor.tag.radiowaves.forward")
        } footer: {
            Text("Value is set separately for each sensor. Auto uses the mirrored Auto value without applying another calibration in GlucyScope.")
                .font(ThemeFont.ui(10))
        }
    }

    private func viewModeName(_ mode: Int) -> String {
        ["Auto", "Raw", "Auto + Raw", "Raw + Auto"][max(0, min(3, mode))]
    }

    private func calibrationSummary(_ sensor: MirrorSensor) -> String {
        guard let p = mirror.profile(for: sensor) else { return "None" }
        var lanes: [String] = []
        if p.autoEnabled { lanes.append("auto") }
        if p.rawEnabled { lanes.append("raw") }
        let points = p.points.filter(\.isEnabled).count
        return lanes.isEmpty ? "Off (\(points) points)" : "\(lanes.joined(separator: " + ")) · \(points) points · \(p.autoAlgorithm.replacingOccurrences(of: "_", with: " "))"
    }

    // MARK: Network

    private var networkSection: some View {
        Section {
            DisclosureGroup("Hybrid network", isExpanded: $showNetwork) {
                LabeledContent("Rendezvous") {
                    TextField(defaultRendezvous, text: $mirror.settings.rendezvousHost)
                        .labelsHidden().font(ThemeFont.mono(11)).frame(maxWidth: 260)
                }
                LabeledContent("Rendezvous port") {
                    TextField("6789", value: $mirror.settings.rendezvousPort, format: .number.grouping(.never))
                        .labelsHidden().font(ThemeFont.mono(11)).frame(width: 80)
                }
                Toggle("Verify rendezvous certificate", isOn: $mirror.settings.verifyRendezvousCertificate)
                Toggle("Local network discovery", isOn: $mirror.settings.useLocalDiscovery)
                LabeledContent("STUN") {
                    TextField("stun.l.google.com", text: $mirror.settings.stunHost)
                        .labelsHidden().font(ThemeFont.mono(11)).frame(maxWidth: 260)
                }
                LabeledContent("TURN host") {
                    TextField("optional", text: turnBinding(\.host))
                        .labelsHidden().font(ThemeFont.mono(11)).frame(maxWidth: 260)
                }
                LabeledContent("TURN user") {
                    TextField("", text: turnBinding(\.username))
                        .labelsHidden().font(ThemeFont.mono(11)).frame(maxWidth: 260)
                }
                LabeledContent("TURN password") {
                    SecureField("", text: turnBinding(\.password))
                        .labelsHidden().font(ThemeFont.mono(11)).frame(maxWidth: 260)
                }
                Toggle("Use TURN server for STUN", isOn: $mirror.settings.useTurnForStun)
                    .disabled(mirror.settings.turn == nil)
            }
            .textFieldStyle(.roundedBorder)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Use the same rendezvous server as the phone (JugglucoNG → Synchronization → Clone network). Empty uses JugglucoNG's default for this pairing. TURN is only needed when neither side can be reached directly.")
                Text("Local network discovery must be enabled on both devices (phone: Synchronization → Clone network). Nearby visibility only advertises the pairing; it does not enable LAN signaling. If the phone stays at “Put description”, check its rendezvous connection and enable local discovery for a same-Wi-Fi route.")
            }
            .font(ThemeFont.ui(10))
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
        }
    }

    private var defaultRendezvous: String {
        if let label = mirror.pairings.first(where: { $0.kind == .hybrid })?.iceLabel {
            return MirrorPairing.defaultRendezvousHost(for: label)
        }
        return "JugglucoNG default"
    }

    private func turnBinding(_ keyPath: WritableKeyPath<TurnServerConfig, String>) -> Binding<String> {
        Binding(
            get: { mirror.settings.turn?[keyPath: keyPath] ?? "" },
            set: { value in
                var turn = mirror.settings.turn ?? TurnServerConfig(host: "", username: "", password: "")
                turn[keyPath: keyPath] = value
                mirror.settings.turn = turn.host.trimmingCharacters(in: .whitespaces).isEmpty ? nil : turn
            })
    }
}

// MARK: - Compact sensor / lane menu for the popover footer

struct MirrorSensorMenu: View {
    @State private var mirror = MirrorController.shared

    private var sensorMenuTitle: String {
        if let history = mirror.historySensor { return mirror.sensorDisplayName(history) }
        let count = mirror.selectableSensors.filter { mirror.isChecked($0) }.count
        if count > 1 { return "\(count) sensors" }
        return mirror.selectedSensor.map { mirror.sensorDisplayName($0) } ?? "Sensor"
    }

    var body: some View {
        if !mirror.sensors.isEmpty {
            Menu {
                Section("Live sensors") {
                    Button {
                        mirror.useAutomaticSensor()
                    } label: {
                        if mirror.sensorSelection.isAutomatic {
                            Label("Automatic", systemImage: "checkmark")
                        } else {
                            Text("Automatic")
                        }
                    }
                    ForEach(mirror.selectableSensors) { sensor in
                        Toggle(mirror.sensorLabel(sensor), isOn: Binding(
                            get: { mirror.isChecked(sensor) },
                            set: { _ in mirror.toggleSensor(sensor) }
                        ))
                    }
                }
                if !mirror.historySensors.isEmpty {
                    Section("Chart history only") {
                        ForEach(mirror.historySensors) { sensor in
                            Button {
                                mirror.chooseHistorySensor(sensor.name)
                            } label: {
                                if sensor.name == mirror.historySensorName {
                                    Label(mirror.sensorLabel(sensor), systemImage: "checkmark")
                                } else {
                                    Text(mirror.sensorLabel(sensor))
                                }
                            }
                        }
                    }
                }
                let valueSensors = mirror.historySensor.map { [$0] }
                    ?? mirror.selectableSensors.filter { mirror.isChecked($0) }
                if !valueSensors.isEmpty {
                    Section("Value") {
                        ForEach(valueSensors) { sensor in
                            Menu(mirror.sensorDisplayName(sensor)) {
                                Picker("Value", selection: Binding(
                                    get: { mirror.lane(for: sensor) },
                                    set: { mirror.setLane($0, for: sensor) }
                                )) {
                                    ForEach(MirrorLane.allCases) { lane in Text(lane.title).tag(lane) }
                                }
                                .pickerStyle(.inline)
                            }
                        }
                    }
                }
            } label: {
                Label(sensorMenuTitle,
                      systemImage: mirror.historySensor == nil ? "sensor.tag.radiowaves.forward" : "clock")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.mini)
            .help("JugglucoNG sensor and value lane")
        }
    }
}
