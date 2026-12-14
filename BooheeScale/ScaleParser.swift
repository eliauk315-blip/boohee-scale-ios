import Foundation

/// Parses notification payloads from Boohee / Ant Afu body-composition scales
/// (advertised as AFU-BH-TZ-B1, same factory family as AFU-WL-TZ-A1).
///
/// Three frame shapes are handled:
/// 1. Classic 0xAC frame: weight grams are encoded in bytes 3...5 as
///    `((raw[3] - 0x68) << 16) + (raw[4] << 8) + raw[5]`, byte 6 in
///    0x02...0x05 means the value is locked, bytes 8...9 are big-endian
///    impedance in ohms.
/// 2. Composite 0xAC frame: weight may live in bytes 10...12 with the same
///    encoding, dual-frequency impedance in bytes 4...5 and 6...7. This is
///    less certain, so it is only used when the classic position does not
///    produce a plausible weight, and the result is range-checked.
/// 3. AF 45 frame: live weight as a little-endian gram integer, but the exact
///    byte offset is not publicly confirmed. We scan the frame for 2- and
///    3-byte little-endian integers in the plausible gram range and let the
///    caller's stability check (same value repeated over ~1.5 s) decide.
///    Raw frames are always logged so the offset can be calibrated later.
enum ScaleParser {

    /// Plausible human weight range in grams used to reject garbage parses.
    static let plausibleGrams = 20_000...200_000

    static func parse(_ data: Data) -> WeightReading? {
        let raw = [UInt8](data)
        guard raw.count >= 2 else { return nil }

        if raw[0] == 0xAC {
            return parseACFrame(raw)
        }
        if raw[0] == 0xAF && raw[1] == 0x45 {
            return parseAF45Frame(raw)
        }
        return nil
    }

    // MARK: - 0xAC frames

    private static func decodeGrams(_ raw: [UInt8], at offset: Int) -> Int? {
        guard raw.count > offset + 2 else { return nil }
        let high = Int(raw[offset]) - 0x68
        guard high >= 0 else { return nil }
        let grams = (high << 16) + (Int(raw[offset + 1]) << 8) + Int(raw[offset + 2])
        guard plausibleGrams.contains(grams) else { return nil }
        return grams
    }

    private static func parseACFrame(_ raw: [UInt8]) -> WeightReading? {
        // Classic layout first: it is the documented one.
        if let grams = decodeGrams(raw, at: 3) {
            let locked = raw.count > 6 && (0x02...0x05).contains(raw[6])
            var impedance: Int? = nil
            if raw.count > 9 {
                let value = (Int(raw[8]) << 8) + Int(raw[9])
                if value > 0 { impedance = value }
            }
            return WeightReading(
                kilograms: Double(grams) / 1000.0,
                impedanceOhms: impedance,
                isLocked: locked,
                source: "AC经典帧"
            )
        }

        // Composite layout fallback: weight in bytes 10...12.
        if let grams = decodeGrams(raw, at: 10) {
            var impedance: Int? = nil
            if raw.count > 5 {
                let value = (Int(raw[4]) << 8) + Int(raw[5])
                if value > 0 { impedance = value }
            }
            return WeightReading(
                kilograms: Double(grams) / 1000.0,
                impedanceOhms: impedance,
                isLocked: false,
                source: "AC复合帧(待校准)"
            )
        }

        return nil
    }

    // MARK: - AF 45 frame (AFU-BH-TZ-B1, calibrated 2026-12-14)
    //
    // Frame layout (20 bytes): [AF][45][sub-cmd][body 3...17][wire type @18][crc @19]
    // - Wire type 0x54 = stored/committed record. Timestamp is LE32 at
    //   bytes 3...6. Weight is the low 18 bits of the LE32 at bytes 7...10,
    //   in grams; bit 31 of that word is the locked flag. Resistance is
    //   LE16 at bytes 13...14. Verified against a real capture:
    //   AF 45 00 3D D3 1F 6B 08 CF 08 80 ... 54 0E -> 53000 g.
    // - Wire type 0x51 = live stream while standing on the scale. The low
    //   18 bits of the LE32 at bytes 2...5 are a raw count (~4100 for a
    //   ~53 kg user), not grams, so it is only shown as a rough live
    //   estimate and never written to HealthKit. The committed 0x54
    //   record that follows is the authoritative weight.

    private static func le32(_ raw: [UInt8], at offset: Int) -> UInt32 {
        UInt32(raw[offset])
            | (UInt32(raw[offset + 1]) << 8)
            | (UInt32(raw[offset + 2]) << 16)
            | (UInt32(raw[offset + 3]) << 24)
    }

    private static func parseAF45Frame(_ raw: [UInt8]) -> WeightReading? {
        guard raw.count == 20 else { return nil }
        let wireType = raw[18]

        if wireType == 0x54 {
            let timestamp = Int64(le32(raw, at: 3))
            let weightFlags = le32(raw, at: 7)
            let grams = Int(weightFlags & 0x3FFFF)
            guard plausibleGrams.contains(grams) else { return nil }
            let resistance = Int(raw[13]) | (Int(raw[14]) << 8)
            return WeightReading(
                kilograms: Double(grams) / 1000.0,
                impedanceOhms: resistance > 0 ? resistance : nil,
                isLocked: (weightFlags >> 31) & 1 == 1,
                source: "AF45记录帧",
                recordTimestamp: timestamp,
                isStoredRecord: true
            )
        }

        if wireType == 0x51 {
            let counts = Int(le32(raw, at: 2) & 0x3FFFF)
            guard counts > 0 else { return nil }
            // Rough live estimate only, calibrated from one capture
            // (4100 counts at ~53 kg). Never locked or written.
            let estimateKg = Double(counts) * 53.0 / 4100.0
            return WeightReading(
                kilograms: estimateKg,
                impedanceOhms: nil,
                isLocked: false,
                source: "AF45实时(估算)"
            )
        }

        return nil
    }

    // MARK: - Formatting

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
