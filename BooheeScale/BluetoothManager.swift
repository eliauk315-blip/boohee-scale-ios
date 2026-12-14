import Foundation
import CoreBluetooth

/// Scans for the scale, connects, subscribes to every notify/indicate
/// characteristic, parses weight frames, and writes one stable value per
/// weighing session to HealthKit.
final class BluetoothManager: NSObject, ObservableObject {

    // MARK: Published state for the UI

    @Published var bluetoothState: String = "蓝牙初始化中…"
    @Published var isScanning: Bool = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedName: String? = nil
    @Published var statusMessage: String = "踩上秤唤醒它，然后点「开始扫描」"
    @Published var currentKilograms: Double? = nil
    @Published var currentSource: String = ""
    @Published var lockedKilograms: Double? = nil
    @Published var logs: [String] = []
    @Published var history: [WeightRecord] = []

    /// Set from the view so finished weighings can be written to Health.
    weak var health: HealthKitManager?

    // MARK: Private state

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connectedPeripheral: CBPeripheral?

    /// Recent (time, kg) samples used for the stability check.
    private var recentReadings: [(date: Date, kilograms: Double)] = []
    /// True once this stepping-on session has produced its one Health write.
    private var sessionFinished: Bool = false

    private let historyKey = "weightHistory.v1"
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        loadHistory()
    }

    // MARK: - Scanning / connecting

    func startScan() {
        guard central.state == .poweredOn else {
            statusMessage = "蓝牙未开启或未授权（当前状态：\(bluetoothState)）"
            return
        }
        devices.removeAll()
        peripherals.removeAll()
        isScanning = true
        statusMessage = "扫描中…（秤要踩上去才会广播）"
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
    }

    func connect(to device: DiscoveredDevice) {
        guard let peripheral = peripherals[device.id] else { return }
        stopScan()
        statusMessage = "正在连接 \(device.name)…"
        connectedPeripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func disconnect() {
        if let peripheral = connectedPeripheral {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    /// Allows the next stepping-on to write again without reconnecting.
    func resetSession() {
        sessionFinished = false
        lockedKilograms = nil
        currentKilograms = nil
        recentReadings.removeAll()
        statusMessage = "已重置，可以再次上秤称重"
        appendLog("— 手动重置本次称重 —")
    }

    // MARK: - Logging

    func appendLog(_ line: String) {
        let stamp = timeFormatter.string(from: Date())
        logs.append("[\(stamp)] \(line)")
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    var allLogsText: String {
        logs.joined(separator: "\n")
    }

    // MARK: - History persistence

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let decoded = try? JSONDecoder().decode([WeightRecord].self, from: data) else {
            return
        }
        history = decoded
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    func deleteHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        saveHistory()
    }

    // MARK: - Reading handling

    private func handle(reading: WeightReading, rawHex: String) {
        currentKilograms = reading.kilograms
        currentSource = reading.source
        appendLog("\(rawHex)  →  \(String(format: "%.2f", reading.kilograms)) kg"
            + (reading.isLocked ? " [锁定]" : "")
            + (reading.impedanceOhms.map { " 阻抗\($0)Ω" } ?? "")
            + " (\(reading.source))")

        guard !sessionFinished else { return }

        if reading.isStoredRecord {
            // The scale repeats the last committed record forever. Only
            // write a record whose scale timestamp is newer than the last
            // one we wrote, so reconnecting does not duplicate old weighs.
            let key = "afu.lastWrittenRecordTimestamp"
            let lastWritten = UserDefaults.standard.object(forKey: key) as? Int64 ?? 0
            if let timestamp = reading.recordTimestamp, timestamp > lastWritten {
                UserDefaults.standard.set(timestamp, forKey: key)
                finishSession(kilograms: reading.kilograms)
            }
            return
        }

        if reading.isLocked {
            finishSession(kilograms: reading.kilograms)
            return
        }

        // AF45 live frames are rough estimates; never lock on them. The
        // committed 0x54 record that follows is authoritative.
        if reading.source.hasPrefix("AF45") { return }

        // Stability fallback (AF45 frames carry no known lock flag):
        // at least 3 samples spanning ~1.5 s, all within 0.05 kg.
        let now = Date()
        recentReadings.append((date: now, kilograms: reading.kilograms))
        recentReadings.removeAll { now.timeIntervalSince($0.date) > 3.0 }

        let window = recentReadings.filter { now.timeIntervalSince($0.date) <= 1.5 }
        if window.count >= 3,
           let first = window.first,
           now.timeIntervalSince(first.date) >= 1.4 {
            let values = window.map { $0.kilograms }
            if let minValue = values.min(), let maxValue = values.max(),
               maxValue - minValue <= 0.05 {
                let average = values.reduce(0, +) / Double(values.count)
                finishSession(kilograms: (average * 100).rounded() / 100)
            }
        }
    }

    private func finishSession(kilograms: Double) {
        sessionFinished = true
        lockedKilograms = kilograms
        let record = WeightRecord(date: Date(), kilograms: kilograms, healthStatus: "等待写入健康…")
        history.insert(record, at: 0)
        saveHistory()
        statusMessage = "已锁定 \(String(format: "%.2f", kilograms)) kg，正在写入 Apple 健康…"
        appendLog("★ 锁定 \(String(format: "%.2f", kilograms)) kg，写入 HealthKit")

        guard let health = health else {
            updateRecord(id: record.id, healthStatus: "写入失败：HealthKit 未就绪")
            return
        }
        health.saveWeight(kilograms: kilograms, date: record.date) { [weak self] errorText in
            guard let self = self else { return }
            if let errorText = errorText {
                self.updateRecord(id: record.id, healthStatus: "写入失败：\(errorText)")
                self.statusMessage = "写入健康失败：\(errorText)"
                self.appendLog("✗ HealthKit 写入失败：\(errorText)")
            } else {
                self.updateRecord(id: record.id, healthStatus: "已写入 Apple 健康")
                self.statusMessage = "已写入 Apple 健康：\(String(format: "%.2f", kilograms)) kg。下秤后点「重置」可再称"
                self.appendLog("✓ 已写入 Apple 健康")
            }
        }
    }

    private func updateRecord(id: UUID, healthStatus: String) {
        if let index = history.firstIndex(where: { $0.id == id }) {
            history[index].healthStatus = healthStatus
            saveHistory()
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bluetoothState = "蓝牙已开启"
        case .poweredOff:
            bluetoothState = "蓝牙已关闭"
        case .unauthorized:
            bluetoothState = "蓝牙未授权（去设置里允许本 App 使用蓝牙）"
        case .unsupported:
            bluetoothState = "此设备不支持蓝牙"
        case .resetting:
            bluetoothState = "蓝牙重置中"
        case .unknown:
            bluetoothState = "蓝牙状态未知"
        @unknown default:
            bluetoothState = "蓝牙状态未知"
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName ?? peripheral.name ?? "未知设备"
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }

        peripherals[peripheral.identifier] = peripheral

        if let index = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            devices[index].name = name
            devices[index].rssi = RSSI.intValue
            if !serviceUUIDs.isEmpty {
                devices[index].serviceUUIDs = serviceUUIDs
            }
        } else {
            devices.append(DiscoveredDevice(
                id: peripheral.identifier,
                name: name,
                rssi: RSSI.intValue,
                serviceUUIDs: serviceUUIDs
            ))
        }

        devices.sort { a, b in
            if a.isLikelyScale != b.isLikelyScale { return a.isLikelyScale }
            return a.rssi > b.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedName = peripheral.name ?? "体脂秤"
        statusMessage = "已连接，正在发现服务…站上秤保持不动"
        appendLog("已连接 \(connectedName ?? "")，发现服务中")
        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        statusMessage = "连接失败：\(error?.localizedDescription ?? "未知错误")。确认阿福 App 已关闭蓝牙占用，再重试"
        appendLog("✗ 连接失败：\(error?.localizedDescription ?? "未知错误")")
        connectedPeripheral = nil
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        connectedName = nil
        connectedPeripheral = nil
        // Stepping off / disconnect ends the session: next weighing may write.
        sessionFinished = false
        lockedKilograms = nil
        recentReadings.removeAll()
        statusMessage = "已断开。再次称重：踩秤唤醒后重新扫描连接"
        appendLog("已断开连接" + (error.map { "（\($0.localizedDescription)）" } ?? ""))
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            appendLog("✗ 发现服务失败：\(error.localizedDescription)")
            return
        }
        for service in peripheral.services ?? [] {
            appendLog("服务 \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error = error {
            appendLog("✗ 发现特征失败（\(service.uuid.uuidString)）：\(error.localizedDescription)")
            return
        }
        for characteristic in service.characteristics ?? [] {
            let properties = characteristic.properties
            appendLog("  特征 \(characteristic.uuid.uuidString) 属性 \(properties.rawValue)")
            if properties.contains(.notify) || properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
                appendLog("  已订阅通知 \(characteristic.uuid.uuidString)")
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error = error {
            appendLog("✗ 读取特征失败（\(characteristic.uuid.uuidString)）：\(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let hex = ScaleParser.hexString(data)
        if let reading = ScaleParser.parse(data) {
            handle(reading: reading, rawHex: hex)
        } else {
            appendLog("\(hex)  →  未识别帧（\(characteristic.uuid.uuidString)）")
        }
    }
}
