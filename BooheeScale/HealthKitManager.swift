import Foundation
import HealthKit

/// Thin wrapper around HealthKit for writing body-mass samples.
final class HealthKitManager: ObservableObject {

    @Published var authorizationStatus: String = "尚未请求授权"

    private let store = HKHealthStore()

    private var bodyMassType: HKQuantityType? {
        HKQuantityType.quantityType(forIdentifier: .bodyMass)
    }

    private var bodyFatType: HKQuantityType? {
        HKQuantityType.quantityType(forIdentifier: .bodyFatPercentage)
    }

    func requestAuthorization() {
        guard HKHealthStore.isHealthDataAvailable() else {
            authorizationStatus = "此设备不支持健康数据"
            return
        }
        guard let bodyMass = bodyMassType else {
            authorizationStatus = "无法获取体重数据类型"
            return
        }

        var shareTypes: Set<HKSampleType> = [bodyMass]
        if let bodyFat = bodyFatType {
            shareTypes.insert(bodyFat)
        }
        if let height = HKQuantityType.quantityType(forIdentifier: .height) {
            shareTypes.insert(height)
        }
        if let bmi = HKQuantityType.quantityType(forIdentifier: .bodyMassIndex) {
            shareTypes.insert(bmi)
        }

        store.requestAuthorization(toShare: shareTypes, read: [bodyMass]) { [weak self] success, error in
            DispatchQueue.main.async {
                if success {
                    self?.authorizationStatus = "已请求授权（如弹窗请允许写入体重和体脂率）"
                } else {
                    self?.authorizationStatus = "授权失败：\(error?.localizedDescription ?? "未知错误")"
                }
            }
        }
    }

    /// Saves one weight sample. Completion is called on the main queue with
    /// nil on success or an error description on failure.
    func saveWeight(kilograms: Double, date: Date, completion: @escaping (String?) -> Void) {
        guard HKHealthStore.isHealthDataAvailable(), let bodyMass = bodyMassType else {
            completion("健康数据不可用")
            return
        }

        let quantity = HKQuantity(unit: HKUnit.gramUnit(with: .kilo), doubleValue: kilograms)
        let sample = HKQuantitySample(type: bodyMass, quantity: quantity, start: date, end: date)

        store.save(sample) { success, error in
            DispatchQueue.main.async {
                if success {
                    completion(nil)
                } else {
                    completion(error?.localizedDescription ?? "写入失败（未知错误）")
                }
            }
        }
    }

    /// Saves one body-fat-percentage sample. `percent` is 0...100; HealthKit
    /// stores it as a fraction (0...1) with the percent unit.
    /// Completion is called on the main queue, nil on success.
    func saveBodyFat(percent: Double, date: Date, completion: @escaping (String?) -> Void) {
        guard HKHealthStore.isHealthDataAvailable(), let bodyFat = bodyFatType else {
            completion("健康数据不可用")
            return
        }

        let quantity = HKQuantity(unit: HKUnit.percent(), doubleValue: percent / 100.0)
        let sample = HKQuantitySample(type: bodyFat, quantity: quantity, start: date, end: date)

        store.save(sample) { success, error in
            DispatchQueue.main.async {
                if success {
                    completion(nil)
                } else {
                    completion(error?.localizedDescription ?? "体脂率写入失败（未知错误）")
                }
            }
        }
    }
}
