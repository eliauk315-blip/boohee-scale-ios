import Foundation
import CoreBluetooth

/// Scans for the scale, auto-connects to the last used one, subscribes to
/// every notify/indicate characteristic, parses weight frames, triggers the
/// impedance measurement with a user-profile frame, and writes weight (and
/// estimated body-fat percentage) to HealthKit.
final class BluetoothManager: NSObject, ObservableObject {

    // MARK: Published state for the UI

    @Published var bluetoothState: String = "蓝牙初始化中…"
    @Published var isScanning: Bool = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedName: String? = nil
    @Published var statusMessage: String = "打开 App 后会自动连接上次的秤，站上秤即可"
    @Published var currentKilograms: Double? = nil
    @Published var currentSource: String = ""
    @Published var lockedKilograms: Double? = nil
    @Published var logs: [String] = []
    @Published var history: [WeightRecord] = []
    /// User profile for impedance triggering and body-composition estimates.
    @Published var profile: UserProfile = UserProfile()
    /// Latest body-composition estimate (nil until a weighing finishes).
    @Published var lastComposition: BodyComposition? = nil
    /// True when the last weighing produced no impedance measurement.
    @Published var impedanceMissing: Bool = false
    /// Name of the remembered scale, for display.
    @Published var rememberedScaleName: String? = nil

    /// Set from the view so finished weighings can be written to Health.
    weak var health: HealthKitManager?

    // MARK: Private state

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connectedPeripheral: CBPeripheral?
    private var connectingPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?

    /// Recent (time, kg) samples used for the stability check.
    private var recentReadings: [(date: Date, kilograms: Double)] = []
    /// True once this stepping-on session has produced its one Health write.
    private var sessionFinished: Bool = false
    /// Handshake frames sent for the current connection.
    private var handshakeSent: Bool = false
    /// User-profile frame sent for the current weigh-in (arms impedance).
    private var profileSentThisWeighIn: Bool = false
    /// User tapped disconnect: do not auto-reconnect until they scan/connect.
    private var manualDisconnect: Bool = false
    private var reconnectWorkItem: DispatchWorkItem?

    private let historyKey = "weightHistory.v1"
    private let profileKey = "userProfile.v1"
    private let savedScaleIDKey = "afu.savedScaleIdentifier"
    private let savedScaleNameKey = "afu.savedScaleName"
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        loadHistory()
        loadProfile()
        rememberedScaleName = UserDefaults.standard.string(forKey: savedScaleNameKey)
    }

    // MARK: - Profile persistence

    private func loadProfile() {
        guard let data = UserDefaults.standard.data(forKey: profileKey),
              let decoded = try? JSONDecoder().decode(UserProfile.self, from: data) else {
            return
        }
        profile = decoded
    }

    func saveProfile(_ newProfile: UserProfile) {
        var toSave = newProfile
        toSave.isConfigured = true
        profile = toSave
        if let data = try? JSONEncoder().encode(toSave) {
            UserDefaults.standard.set(data, forKey: profileKey)
        }
        appendLog("个人资料已保存：身高 \(String(format: "%.0f", toSave.heightCm))cm，"
            + "\(toSave.age)岁，\(toSave.isMale ? "男" : "女")")
    }

    // MARK: - Scanning / connecting

    /// Manual scan from the UI. Keeps the discovered-device list as fallback.
    func startScan() {
        manualDisconnect = false
        beginScan(manual: true)
    }

    private func beginScan(manual: Bool) {
        guard central.state == .poweredOn else {
            if manual {
                statusMessage = "蓝牙未开启或未授权（当前状态：\(bluetoothState)）"
            }
            return
        }
        if manual {
            devices.removeAll()
            peripherals.removeAll()
        }
        isScanning = true
        if connectedName == nil {
            statusMessage = rememberedScaleName != nil
                ? "正在自动连接「\(rememberedScaleName!)」…站上秤唤醒它"
                : "扫描中…（秤要踩上去才会广播）"
        }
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
        manualDisconnect = false
        beginConnect(peripheral, displayName: device.name)
    }

    private func beginConnect(_ peripheral: CBPeripheral, displayName: String?) {
        guard connectedPeripheral?.identifier != peripheral.identifier,
              connectingPeripheral?.identifier != peripheral.identifier else {
            return
        }
        stopScan()
        connectingPeripheral = peripheral
        connectedPeripheral = peripheral
        peripheral.delegate = self
        statusMessage = "正在连接 \(displayName ?? peripheral.name ?? "体脂秤")…"
        appendLog("正在连接 \(displayName ?? peripheral.name ?? peripheral.identifier.uuidString)")
        central.connect(peripheral, options: nil)
    }

    func disconnect() {
        manualDisconnect = true
        reconnectWorkItem?.cancel()
        if let peripheral = connectedPeripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        stopScan()
    }

    /// Forget the remembered scale; next connection must be manual.
    func forgetRememberedScale() {
        UserDefaults.standard.removeObject(forKey: savedScaleIDKey)
        UserDefaults.standard.removeObject(forKey: savedScaleNameKey)
        rememberedScaleName = nil
        appendLog("已忘记上次的秤")
    }

    private func rememberScale(_ peripheral: CBPeripheral) {
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedScaleIDKey)
        if let name = peripheral.name {
            UserDefaults.standard.set(name, forKey: savedScaleNameKey)
            rememberedScaleName = name
        }
    }

    private var savedScaleIdentifier: UUID? {
        guard let string = UserDefaults.standard.string(forKey: savedScaleIDKey) else {
            return nil
        }
        return UUID(uuidString: string)
    }

    /// Auto-connect on launch / Bluetooth ready / after a drop: first try
    /// retrieving the remembered peripheral (pending connect wakes when it
    /// advertises), and also scan so a freshly woken scale is caught fast.
    private func attemptAutoConnect() {
        guard central.state == .poweredOn,
              !manualDisconnect,
              connectedName == nil,
              connectingPeripheral == nil else {
            return
        }
        if let savedID = savedScaleIdentifier {
            let retrieved = central.retrievePeripherals(withIdentifiers: [savedID])
            if let peripheral = retrieved.first {
                peripherals[peripheral.identifier] = peripheral
                beginConnect(peripheral, displayName: rememberedScaleName)
                return
            }
        }
        // No remembered scale (or it is not retrievable): scan so the user
        // can pick it once; after that it is remembered.
        beginScan(manual: false)
    }

    private func scheduleReconnect() {
        reconnectWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.attemptAutoConnect()
        }
        reconnectWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
    }

    /// Allows the next stepping-on to write again without reconnecting.
    func resetSession() {
        sessionFinished = false
        profileSentThisWeighIn = false
        lockedKilograms = nil
        currentKilograms = nil
        recentReadings.removeAll()
        // Manual reset means "weigh again": forget the last written record
        // timestamp so the scale's repeated committed record can write again
        // instead of being silently dropped as a duplicate.
        UserDefaults.standard.removeObject(forKey: "afu.lastWrittenRecordTimestamp")
        statusMessage = "已重置，可以再次上秤称重"
        appendLog("— 手动重置本次称重 —")
    }

    // MARK: - Scale commands (phone -> scale)

    private func writeToScale(_ data: Data, label: String) {
        guard let peripheral = connectedPeripheral,
              let characteristic = writeCharacteristic else {
            appendLog("⚠ 无法发送\(label)：写特征未就绪")
            return
        }
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: type)
        appendLog("→ 发送\(label)：\(ScaleParser.hexString(data))")
    }

    /// Time-sync + two sync-requests, once per connection, after the write
    /// characteristic is known.
    private func sendHandshakeIfNeeded() {
        guard !handshakeSent, writeCharacteristic != nil else { return }
        handshakeSent = true
        writeToScale(ScaleCommand.timeSync(), label: "时间同步")
        let requests = ScaleCommand.syncRequests()
        for (index, request) in requests.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 * Double(index + 1)) { [weak self] in
                self?.writeToScale(request, label: "同步请求\(index + 1)")
            }
        }
    }

    /// User-profile frame once live weighing starts; this is what makes the
    /// scale measure impedance for this weigh-in.
    private func sendProfileIfNeeded() {
        guard !profileSentThisWeighIn else { return }
        guard profile.isConfigured else {
            appendLog("⚠ 未填写个人资料，无法触发阻抗测量（点右上角填写身高/年龄/性别）")
            statusMessage = "请先填写个人资料（身高/年龄/性别），才能测体脂"
            return
        }
        guard writeCharacteristic != nil else {
            appendLog("⚠ 写特征未就绪，资料帧稍后重试")
            return
        }
        profileSentThisWeighIn = true
        let target = currentKilograms ?? lockedKilograms ?? 55.0
        writeToScale(
            ScaleCommand.userProfile(profile: profile, targetKilograms: target),
            label: "用户资料（触发阻抗）"
        )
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
        appendLog("\(rawHex)  →  \(String(format: "%.2f", reading.kilograms)) kg"
            + (reading.isLocked ? " [锁定]" : "")
            + (reading.impedanceOhms.map { " 阻抗\($0)Ω" } ?? "")
            + " (\(reading.source))")

        // AF45 live estimates can decode to nonsense (e.g. 667 kg) for some
        // sub-frames; never let those reach the UI or the profile trigger.
        if reading.source.hasPrefix("AF45实时"),
           !(25.0...200.0).contains(reading.kilograms) {
            return
        }
        currentKilograms = reading.kilograms
        currentSource = reading.source

        // Live weighing started: send the profile frame to arm impedance.
        if reading.source.hasPrefix("AF45实时") {
            sendProfileIfNeeded()
        }

        guard !sessionFinished else { return }

        if reading.isStoredRecord {
            // The scale repeats the last committed record forever. Only
            // write a record whose scale timestamp is newer than the last
            // one we wrote, so reconnecting does not duplicate old weighs.
            let key = "afu.lastWrittenRecordTimestamp"
            let lastWritten = UserDefaults.standard.object(forKey: key) as? Int64 ?? 0
            if let timestamp = reading.recordTimestamp, timestamp > lastWritten {
                // Only mark the record as written after HealthKit confirms
                // success (in finishSession); marking it here meant a failed
                // health write was never retried.
                finishSession(kilograms: reading.kilograms, impedanceOhms: reading.impedanceOhms,
                              recordTimestamp: timestamp)
            } else {
                // Already-written record repeated by the scale: show it as
                // recorded instead of leaving the UI stuck on "测量中".
                lockedKilograms = reading.kilograms
                statusMessage = "已记录 \(String(format: "%.2f", reading.kilograms)) kg（与上次相同，未重复写入）"
                appendLog("↺ 重复记录帧，已写入过，跳过")
            }
            return
        }

        if reading.isLocked {
            finishSession(kilograms: reading.kilograms, impedanceOhms: reading.impedanceOhms)
            return
        }

        // AF45 live frames are rough estimates; never lock on them. The
        // committed 0x54 record that follows is authoritative.
        if reading.source.hasPrefix("AF45") { return }

        // Stability fallback for AC frames without a lock flag:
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
                finishSession(
                    kilograms: (average * 100).rounded() / 100,
                    impedanceOhms: reading.impedanceOhms
                )
            }
        }
    }

    private func finishSession(kilograms: Double, impedanceOhms: Int?, recordTimestamp: Int64? = nil) {
        sessionFinished = true
        profileSentThisWeighIn = false
        lockedKilograms = kilograms

        let composition = BodyCompositionEstimator.estimate(
            weightKg: kilograms,
            impedanceOhms: impedanceOhms,
            profile: profile
        )
        lastComposition = composition
        impedanceMissing = composition.bodyFatPercent == nil
        if impedanceMissing {
            appendLog("⚠ 未测到阻抗，身体成分无法估算（赤脚站稳重试）")
        } else if let fat = composition.bodyFatPercent {
            appendLog("体脂率估算 \(String(format: "%.1f", fat))%（阻抗 \(impedanceOhms ?? 0)Ω）")
        }

        var record = WeightRecord(date: Date(), kilograms: kilograms, healthStatus: "等待写入健康…")
        record.bodyFatPercent = composition.bodyFatPercent
        record.impedanceOhms = impedanceOhms
        history.insert(record, at: 0)
        saveHistory()
        statusMessage = impedanceMissing
            ? "已锁定 \(String(format: "%.2f", kilograms)) kg。未测到阻抗，赤脚站稳重试可测体脂"
            : "已锁定 \(String(format: "%.2f", kilograms)) kg，正在写入 Apple 健康…"
        appendLog("★ 锁定 \(String(format: "%.2f", kilograms)) kg，写入 HealthKit")

        guard let health = health else {
            updateRecord(id: record.id, healthStatus: "写入失败：HealthKit 未就绪")
            return
        }
        health.saveWeight(kilograms: kilograms, date: record.date) { [weak self] errorText in
            guard let self = self else { return }
            if let errorText = errorText {
                self.sessionFinished = false
                self.updateRecord(id: record.id, healthStatus: "写入失败：\(errorText)")
                self.statusMessage = "写入健康失败：\(errorText)"
                self.appendLog("✗ HealthKit 写入失败：\(errorText)")
                return
            }
            if let recordTimestamp = recordTimestamp {
                UserDefaults.standard.set(recordTimestamp, forKey: "afu.lastWrittenRecordTimestamp")
            }
            self.appendLog("✓ 体重已写入 Apple 健康")
            guard let fatPercent = composition.bodyFatPercent else {
                self.updateRecord(id: record.id, healthStatus: "已写入 Apple 健康（无体脂）")
                self.statusMessage = "已写入 Apple 健康：\(String(format: "%.2f", kilograms)) kg（未测到阻抗）"
                return
            }
            health.saveBodyFat(percent: fatPercent, date: record.date) { [weak self] fatError in
                guard let self = self else { return }
                if let fatError = fatError {
                    self.updateRecord(id: record.id, healthStatus: "体重已写入，体脂率写入失败：\(fatError)")
                    self.appendLog("✗ 体脂率写入失败：\(fatError)")
                } else {
                    self.updateRecord(id: record.id, healthStatus: "已写入 Apple 健康（体重+体脂率）")
                    self.statusMessage = "已写入 Apple 健康：\(String(format: "%.2f", kilograms)) kg，"
                        + "体脂率 \(String(format: "%.1f", fatPercent))%"
                    self.appendLog("✓ 体脂率已写入 Apple 健康")
                }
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
            attemptAutoConnect()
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

        // Auto-connect as soon as the remembered scale advertises.
        if !manualDisconnect,
           connectedName == nil,
           connectingPeripheral == nil,
           peripheral.identifier == savedScaleIdentifier {
            beginConnect(peripheral, displayName: name)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectingPeripheral = nil
        connectedPeripheral = peripheral
        connectedName = peripheral.name ?? rememberedScaleName ?? "体脂秤"
        rememberScale(peripheral)
        handshakeSent = false
        profileSentThisWeighIn = false
        writeCharacteristic = nil
        statusMessage = "已连接，站上秤保持不动"
        appendLog("已连接 \(connectedName ?? "")，发现服务中")
        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        connectingPeripheral = nil
        connectedPeripheral = nil
        statusMessage = "连接失败：\(error?.localizedDescription ?? "未知错误")。确认阿福 App 已关闭蓝牙占用"
        appendLog("✗ 连接失败：\(error?.localizedDescription ?? "未知错误")")
        if !manualDisconnect {
            scheduleReconnect()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        connectedName = nil
        connectedPeripheral = nil
        connectingPeripheral = nil
        writeCharacteristic = nil
        handshakeSent = false
        profileSentThisWeighIn = false
        // Stepping off / disconnect ends the session: next weighing may write.
        sessionFinished = false
        lockedKilograms = nil
        recentReadings.removeAll()
        appendLog("已断开连接" + (error.map { "（\($0.localizedDescription)）" } ?? ""))
        if manualDisconnect {
            statusMessage = "已断开。点「开始扫描」可重新连接"
        } else {
            statusMessage = "连接已断开，正在自动重连…站上秤唤醒它"
            scheduleReconnect()
        }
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
            if characteristic.uuid.uuidString.uppercased()
                == ScaleCommand.writeCharacteristicUUIDString {
                writeCharacteristic = characteristic
                appendLog("  已找到写特征，准备握手")
            }
            if properties.contains(.notify) || properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
                appendLog("  已订阅通知 \(characteristic.uuid.uuidString)")
            }
        }
        sendHandshakeIfNeeded()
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
            if reading.isStoredRecord {
                writeToScale(
                    ScaleCommand.ackStoredRecord(sequence: reading.recordSequence ?? 0),
                    label: "记录帧 ACK"
                )
            }
            handle(reading: reading, rawHex: hex)
        } else {
            appendLog("\(hex)  →  未识别帧（\(characteristic.uuid.uuidString)）")
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error = error {
            appendLog("✗ 写入特征失败（\(characteristic.uuid.uuidString)）：\(error.localizedDescription)")
        }
    }
}
