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
                isStoredRecord: true,
                recordSequence: Int(raw[2] >> 2) & 0x3F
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

/// Builds phone -> scale AF45 command frames for the AFU-BH-TZ-B1.
///
/// Frame layout (20 bytes):
/// `[0xAF][0x45][cmd][body 15 bytes][wire type][crc]`,
/// where `crc = sum(raw[2...18]) & 0x1F`.
///
/// Implemented from the documented protocol behaviour of this scale:
/// a time-sync plus two sync-requests after connecting, a user-profile
/// frame once live weighing starts (this is what makes the scale run the
/// impedance measurement), and an ACK for each stored record.
enum ScaleCommand {

    static let serviceUUIDString = "AF000000-9F2D-4C8A-8D6F-6A7B45F90000"
    static let writeCharacteristicUUIDString = "AF000002-9F2D-4C8A-8D6F-6A7B45F90000"

    private static func frame(cmd: UInt8, wireType: UInt8, body: [UInt8]) -> Data {
        precondition(body.count == 15, "AF45 body must be 15 bytes")
        var raw: [UInt8] = [0xAF, 0x45, cmd] + body + [wireType, 0]
        var sum = 0
        for index in 2...18 {
            sum += Int(raw[index])
        }
        raw[19] = UInt8(sum & 0x1F)
        return Data(raw)
    }

    /// Epoch seconds as 4 big-endian bytes.
    private static func timeBytes(_ date: Date) -> [UInt8] {
        let seconds = UInt32(max(date.timeIntervalSince1970, 0))
        return [
            UInt8((seconds >> 24) & 0xFF),
            UInt8((seconds >> 16) & 0xFF),
            UInt8((seconds >> 8) & 0xFF),
            UInt8(seconds & 0xFF)
        ]
    }

    /// cmd 0x16, wire type 0x5F: sync the scale clock.
    static func timeSync(now: Date = Date()) -> Data {
        let body = timeBytes(now) + [0x20] + [UInt8](repeating: 0, count: 10)
        return frame(cmd: 0x16, wireType: 0x5F, body: body)
    }

    /// cmd 0x04, wire type 0x62: the two handshake sync-requests, in order.
    static func syncRequests() -> [Data] {
        let firstBody: [UInt8] = [
            0x00, 0x01, 0xAF, 0xB6, 0x17, 0x1D, 0x01,
            0x00, 0x02, 0xB4, 0xC6, 0x1B, 0x56, 0x01, 0x00
        ]
        let secondBody: [UInt8] = [
            0x01, 0x03, 0xA5, 0xF8, 0x11, 0x1D, 0x02,
            0x00, 0x04, 0xB4, 0xC6, 0x1B, 0x1D, 0x01, 0x00
        ]
        return [
            frame(cmd: 0x04, wireType: 0x62, body: firstBody),
            frame(cmd: 0x04, wireType: 0x62, body: secondBody)
        ]
    }

    /// cmd 0x3F, wire type 0x61: user profile. Sent once live weighing has
    /// started; this arms the impedance measurement for this weigh-in.
    /// Sex code: 1 = male, 0 = female. Target weight is kg * 100, LE16.
    static func userProfile(
        profile: UserProfile,
        targetKilograms: Double,
        now: Date = Date()
    ) -> Data {
        let targetX100 = UInt16(clamping: Int((targetKilograms * 100).rounded()))
        let body = timeBytes(now) + [
            0x00,
            0x01, // user slot 1
            0xAF, 0xB6, 0x17,
            UInt8(clamping: profile.age),
            UInt8(profile.sexCode),
            UInt8(targetX100 & 0xFF),
            UInt8((targetX100 >> 8) & 0xFF),
            0x03, 0x00
        ]
        return frame(cmd: 0x3F, wireType: 0x61, body: body)
    }

    /// cmd 0x12, wire type 0x5F: acknowledge a stored record (0x54).
    /// Sequence echoes the record's sequence number.
    static func ackStoredRecord(sequence: Int) -> Data {
        let body: [UInt8] = [0x54, 0x00, UInt8(clamping: sequence)]
            + [UInt8](repeating: 0, count: 12)
        return frame(cmd: 0x12, wireType: 0x5F, body: body)
    }
}
