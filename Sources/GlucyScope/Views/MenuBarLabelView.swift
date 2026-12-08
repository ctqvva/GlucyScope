import SwiftUI

struct MenuSensorValues: View {
    let readings: [GlanceSnapshot.SensorReading]
    let useMmol: Bool
    let now: Date
    var body: some View {
        Text(statusText)
            .monospacedDigit()
            .accessibilityLabel(accessibilitySummary)
    }

    var statusText: String {
        readings.map { reading in
            readout(reading) + (reading.isStale(at: now) ? " ◷" : "")
        }.joined(separator: "  ")
    }

    private func readout(_ reading: GlanceSnapshot.SensorReading) -> String {
        let value = reading.latest?.formattedValue(useMmol: useMmol) ?? "–"
        return Self.inlineReadout(value, arrow: reading.isStale(at: now) ? nil : reading.latest?.arrow)
    }

    static func inlineReadout(_ value: String, arrow: String?) -> String {
        guard let arrow, !arrow.isEmpty else { return value }
        return "\(value) \(arrow)"
    }

    var accessibilitySummary: String {
        readings.map { reading in
            let status = reading.isStale(at: now) ? ", \(reading.statusLabel)" : ""
            return "\(reading.family), \(reading.label), \(readout(reading))\(status)"
        }.joined(separator: "; ")
    }
}
