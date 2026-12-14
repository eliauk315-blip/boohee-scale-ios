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

    // MARK: - AF 45 frame (heuristic)

    private static func parseAF45Frame(_ raw: [UInt8]) -> WeightReading? {
        struct Candidate {
            let offset: Int
            let grams: Int
            let byteCount: Int
        }

        var candidates: [Candidate] = []

        // 3-byte little-endian candidates. A real weight under 200 kg has a
        // top byte of 0x00, 0x01 or 0x02, which is a strong signal.
        if raw.count >= 5 {
            for offset in 2...(raw.count - 3) {
                let top = raw[offset + 2]
                guard top <= 0x02 else { continue }
                let grams = Int(raw[offset])
                    + (Int(raw[offset + 1]) << 8)
                    + (Int(top) << 16)
                if plausibleGrams.contains(grams) {
                    candidates.append(Candidate(offset: offset, grams: grams, byteCount: 3))
                }
            }
        }

        // 2-byte little-endian candidates (covers up to 65.535 kg exactly,
        // and is also how a 3-byte value with a zero top byte appears).
        if raw.count >= 4 {
            for offset in 2...(raw.count - 2) {
                let grams = Int(raw[offset]) + (Int(raw[offset + 1]) << 8)
                if plausibleGrams.contains(grams) {
                    candidates.append(Candidate(offset: offset, grams: grams, byteCount: 2))
                }
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Prefer the value that appears most often in the frame (the same
        // weight is often repeated or overlapped by the 2- and 3-byte scans),
        // then the earliest offset. The caller's stability check across
        // consecutive frames is the real guard against a wrong pick, and the
        // raw hex log lets us pin down the true offset afterwards.
        var counts: [Int: Int] = [:]
        for candidate in candidates {
            counts[candidate.grams, default: 0] += 1
        }
        let best = candidates.sorted { a, b in
            let countA = counts[a.grams] ?? 0
            let countB = counts[b.grams] ?? 0
            if countA != countB { return countA > countB }
            if a.byteCount != b.byteCount { return a.byteCount > b.byteCount }
            return a.offset < b.offset
        }.first!

        return WeightReading(
            kilograms: Double(best.grams) / 1000.0,
            impedanceOhms: nil,
            isLocked: false,
            source: "AF45启发式@\(best.offset)(待校准)"
        )
    }

    // MARK: - Formatting

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
