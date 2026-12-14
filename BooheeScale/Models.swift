import Foundation

/// One parsed weight value coming from the scale.
struct WeightReading {
    /// Weight in kilograms.
    let kilograms: Double
    /// Body impedance in ohms, when the frame carries it.
    let impedanceOhms: Int?
    /// True when the frame itself says the value is locked/stable.
    let isLocked: Bool
    /// Human readable note about which frame layout produced this value.
    let source: String
    /// Scale-side record timestamp (epoch seconds) for stored-record frames.
    var recordTimestamp: Int64? = nil
    /// True only for a committed stored record (AF45 wire type 0x54).
    var isStoredRecord: Bool = false
}

/// A finished weighing session kept in the local history list.
struct WeightRecord: Identifiable, Codable {
    var id: UUID = UUID()
    var date: Date
    var kilograms: Double
    /// "已写入健康" / failure description / "等待写入".
    var healthStatus: String
}

/// A Bluetooth peripheral seen while scanning.
struct DiscoveredDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var serviceUUIDs: [String]

    /// Scales we are looking for are listed first.
    var isLikelyScale: Bool {
        let upper = name.uppercased()
        return upper.contains("AFU") || upper.contains("BH-TZ") || upper.contains("WL-TZ")
    }
}
