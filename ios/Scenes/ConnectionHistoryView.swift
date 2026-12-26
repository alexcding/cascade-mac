import SwiftUI

/// Why connections to the paired Macs were lost, newest first (`MacRoads.drops`).
struct ConnectionHistoryView: View {
    let roads: MacRoads
    let macs: [PairedMac]

    var body: some View {
        List(roads.drops) { drop in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(macs.first { $0.id == drop.mac }?.name ?? "Mac").font(.headline)
                    Spacer()
                    Text(drop.at, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
                Text(summary(drop)).font(.subheadline).foregroundStyle(.secondary)
                if let unmet = drop.unmet { Text("iCloud: \(unmet)").font(.footnote).textSelection(.enabled) }
                Text(drop.why).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .overlay {
            if roads.drops.isEmpty { ContentUnavailableView("No lost connections", systemImage: "checkmark.circle") }
        }
        .navigationTitle("Connection History")
        .toolbar { if !roads.drops.isEmpty { Button("Clear") { roads.clearDrops() } } }
    }

    private func summary(_ drop: ConnectionDrop) -> String {
        guard let road = drop.road else {
            return drop.times > 1 ? String(localized: "Couldn’t connect, \(drop.times) times") : String(localized: "Couldn’t connect")
        }
        let up = Duration.seconds(drop.seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        return String(localized: "\(MacRoads.name(of: road)), lost after \(up)")
    }
}
