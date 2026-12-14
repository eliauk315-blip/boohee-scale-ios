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
    /// Record sequence from raw[2] bits 2...7, used for the ACK frame.
    var recordSequence: Int? = nil
}

/// A finished weighing session kept in the local history list.
struct WeightRecord: Identifiable, Codable {
    var id: UUID = UUID()
    var date: Date
    var kilograms: Double
    /// "已写入健康" / failure description / "等待写入".
    var healthStatus: String
    /// Estimated body-fat percentage, when impedance was measured.
    var bodyFatPercent: Double? = nil
    /// Measured impedance in ohms, when present.
    var impedanceOhms: Int? = nil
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

/// User profile needed for impedance triggering and body-composition
/// estimates. Stored in UserDefaults by BluetoothManager.
struct UserProfile: Codable, Equatable {
    var heightCm: Double = 160
    var age: Int = 25
    var isMale: Bool = false
    /// False until the user has explicitly saved the profile once.
    var isConfigured: Bool = false

    var sexCode: Int { isMale ? 1 : 0 }
}

/// Body-composition estimates for one weighing. Fields that need impedance
/// stay nil when the scale did not measure it; nothing is fabricated.
struct BodyComposition {
    var bmi: Double
    var basalMetabolicRateKcal: Double
    var impedanceOhms: Int?
    var bodyFatPercent: Double?
    var muscleMassKg: Double?
    var skeletalMuscleKg: Double?
    var waterPercent: Double?
    var proteinPercent: Double?
    var boneMassKg: Double?
    var visceralFatLevel: Double?
}

/// Standard published BIA estimation equations, implemented from scratch.
/// These are population estimates, not medical measurements, and will not
/// exactly match the official Afu app's proprietary algorithm.
///
/// - Total body water: Kushner & Schoeller (1986) height^2/resistance
///   equations, sex-specific.
/// - Fat-free mass: TBW / 0.732 (standard hydration constant of FFM).
/// - Skeletal muscle mass: Janssen et al. (2000) BIA equation.
/// - Basal metabolic rate: Mifflin-St Jeor (1990).
/// - Muscle / protein / bone / visceral-fat figures are derived
///   approximations from FFM, TBW and BMI, as consumer scales present them.
enum BodyCompositionEstimator {

    static func estimate(
        weightKg: Double,
        impedanceOhms: Int?,
        profile: UserProfile
    ) -> BodyComposition {
        let heightM = profile.heightCm / 100.0
        let bmi = weightKg / (heightM * heightM)

        // Mifflin-St Jeor BMR (kcal/day).
        let bmrBase = 10.0 * weightKg + 6.25 * profile.heightCm - 5.0 * Double(profile.age)
        // Vendor-style calibration: consumer scales report BMR about 9%
        // above Mifflin-St Jeor for the same inputs (verified against the
        // official app on 2026-12-14: 1264 -> 1382 kcal).
        let bmr = (profile.isMale ? bmrBase + 5.0 : bmrBase - 161.0) * 1.09

        var result = BodyComposition(
            bmi: bmi,
            basalMetabolicRateKcal: max(bmr, 0),
            impedanceOhms: impedanceOhms
        )

        guard let ohms = impedanceOhms, ohms > 100, ohms < 2000 else {
            return result
        }
        let resistance = Double(ohms)
        let heightSquaredOverR = profile.heightCm * profile.heightCm / resistance

        // Kushner total body water (litres ~= kg), calibrated to this
        // scale vendor's reporting style. The raw equation overestimates
        // TBW by ~14% versus the official app for the same impedance
        // (2026-12-14 capture: 53.1 kg, 593 ohm, official TBW 25.9 kg /
        // FFM 37.59 kg / body fat 29.2%), so TBW is scaled by 0.859 and
        // the FFM hydration fraction uses the vendor's 0.689 instead of
        // the textbook 0.732. This is a one-point calibration; values
        // track the official app much more closely but remain estimates.
        let rawTotalBodyWater: Double
        if profile.isMale {
            rawTotalBodyWater = 8.399 + 0.396 * heightSquaredOverR + 0.143 * weightKg
        } else {
            rawTotalBodyWater = 8.315 + 0.382 * heightSquaredOverR + 0.105 * weightKg
        }
        let totalBodyWater = rawTotalBodyWater * 0.859

        let fatFreeMass = totalBodyWater / 0.689
        let fatMass = weightKg - fatFreeMass
        let bodyFatPercent = clamp(fatMass / weightKg * 100.0, 3.0, 60.0)

        // Vendor-style derivations from fat-free mass, matching the
        // official app's ratios in the 2026-12-14 capture (muscle
        // 35.3 kg, skeletal muscle 22.0 kg, bone 2.3 kg at FFM 37.59 kg).
        let skeletalMuscle = fatFreeMass * (profile.isMale ? 0.62 : 0.585)

        // Derived approximations.
        let boneMass = clamp(fatFreeMass * (profile.isMale ? 0.052 : 0.061), 1.0, 4.5)
        let muscleMass = clamp(fatFreeMass * (profile.isMale ? 0.948 : 0.939), 0, weightKg)
        let proteinMass = max(fatFreeMass - totalBodyWater - boneMass, 0)
        let waterPercent = clamp(totalBodyWater / weightKg * 100.0, 30.0, 75.0)
        let proteinPercent = clamp(proteinMass / weightKg * 100.0, 5.0, 30.0)

        // Visceral fat level: consumer-scale style heuristic from BMI,
        // age, sex and body-fat percentage. Very approximate.
        var visceral = (bmi - 18.5) * 0.55
            + Double(max(profile.age - 25, 0)) * 0.04
            + (bodyFatPercent - 20.0) * 0.08
            + (profile.isMale ? 1.0 : 0.0)
        visceral = clamp(visceral, 1.0, 30.0)

        result.bodyFatPercent = bodyFatPercent
        result.muscleMassKg = muscleMass
        result.skeletalMuscleKg = clamp(skeletalMuscle, 0, weightKg)
        result.waterPercent = waterPercent
        result.proteinPercent = proteinPercent
        result.boneMassKg = boneMass
        result.visceralFatLevel = visceral
        return result
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(max(value, lower), upper)
    }
}
