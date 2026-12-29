import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var bluetooth: BluetoothManager
    @EnvironmentObject private var health: HealthKitManager
    @State private var showingProfile = false
    @State private var showingDevices = false
    @State private var showingLogs = false
    @State private var showingAllHistory = false

    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ZStack {
                backgroundGradient
                ScrollView {
                    VStack(spacing: 16) {
                        weightCard
                        if !bluetooth.profile.isConfigured {
                            profilePromptCard
                        }
                        compositionCard
                        connectionCard
                        historyCard
                        logCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("薄荷体脂秤")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingProfile = true
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .accessibilityLabel("个人资料")
                }
            }
            .sheet(isPresented: $showingProfile) {
                ProfileEditorView(profile: bluetooth.profile) { edited in
                    bluetooth.saveProfile(edited)
                }
            }
        }
        .onAppear {
            bluetooth.health = health
            health.requestAuthorization()
        }
    }

    // MARK: - Background / card style

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [
                Color(red: 0.62, green: 0.83, blue: 0.98),
                Color(red: 0.78, green: 0.93, blue: 0.88),
                Color(red: 0.97, green: 0.90, blue: 0.82)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }

    private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.45), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 14, x: 0, y: 6)
    }

    // MARK: - Weight

    private var weightCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(bluetooth.connectedName != nil ? Color.green : Color.orange)
                        .frame(width: 10, height: 10)
                    Text(bluetooth.connectedName.map { "已连接 \($0)" } ?? "未连接")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(bluetooth.bluetoothState)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let locked = bluetooth.lockedKilograms {
                    weightText(locked)
                    Text("已锁定")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)
                } else if let current = bluetooth.currentKilograms {
                    weightText(current)
                    Text("测量中…赤脚站稳别动")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("--")
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text("站上秤即可开始")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Text(bluetooth.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button("重置本次称重") {
                        bluetooth.resetSession()
                    }
                    .buttonStyle(.bordered)
                    Button("请求健康授权") {
                        health.requestAuthorization()
                    }
                    .buttonStyle(.bordered)
                }
                Text("健康授权：\(health.authorizationStatus)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func weightText(_ kilograms: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(String(format: "%.2f", kilograms))
                .font(.system(size: 64, weight: .bold, design: .rounded))
                .contentTransition(.numericText())
            Text("kg")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private var profilePromptCard: some View {
        glassCard {
            HStack(spacing: 12) {
                Image(systemName: "person.text.rectangle")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("先填写个人资料")
                        .font(.headline)
                    Text("身高、年龄、性别用于触发阻抗测量和估算体脂，未填写只能称体重。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("填写") {
                    showingProfile = true
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Body composition

    private var compositionCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("身体成分")
                        .font(.headline)
                    Text("估算")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.teal.opacity(0.18), in: Capsule())
                        .foregroundStyle(.teal)
                    Spacer()
                    if let ohms = bluetooth.lastComposition?.impedanceOhms {
                        Text("阻抗 \(ohms)Ω")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if bluetooth.impedanceMissing {
                    Label("未测到阻抗，赤脚站稳重试", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.orange)
                }

                let composition = bluetooth.lastComposition
                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    spacing: 12
                ) {
                    metricCell("体脂率", composition?.bodyFatPercent, unit: "%", digits: 1)
                    metricCell("BMI", composition?.bmi, unit: "", digits: 1)
                    metricCell("肌肉量", composition?.muscleMassKg, unit: "kg", digits: 1)
                    metricCell("骨骼肌量", composition?.skeletalMuscleKg, unit: "kg", digits: 1)
                    metricCell("水分率", composition?.waterPercent, unit: "%", digits: 1)
                    metricCell("蛋白质率", composition?.proteinPercent, unit: "%", digits: 1)
                    metricCell("骨量", composition?.boneMassKg, unit: "kg", digits: 1)
                    metricCell("内脏脂肪等级", composition?.visceralFatLevel, unit: "", digits: 0)
                    metricCell("基础代谢", composition?.basalMetabolicRateKcal, unit: "kcal", digits: 0)
                }

                Text("身体成分为 BIA 公式估算，与阿福 App 的算法会有差异，仅供参考。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func metricCell(_ title: String, _ value: Double?, unit: String, digits: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let value = value {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(format: "%.\(digits)f", value))
                        .font(.system(.title3, design: .rounded).weight(.semibold))
                    if !unit.isEmpty {
                        Text(unit)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("--")
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.35), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Connection / devices

    private var connectionCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("连接")
                    .font(.headline)
                if let remembered = bluetooth.rememberedScaleName {
                    Text("自动连接上次的秤：\(remembered)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("首次连接成功后会记住这台秤，之后打开 App 自动连接。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    if bluetooth.connectedName != nil {
                        Button("断开连接", role: .destructive) {
                            bluetooth.disconnect()
                        }
                        .buttonStyle(.bordered)
                    } else if bluetooth.isScanning {
                        Button("停止扫描") {
                            bluetooth.stopScan()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("开始扫描") {
                            bluetooth.startScan()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if bluetooth.rememberedScaleName != nil {
                        Button("忘记这台秤") {
                            bluetooth.forgetRememberedScale()
                        }
                        .buttonStyle(.bordered)
                    }
                }

                DisclosureGroup("附近设备（手动连接兜底）", isExpanded: $showingDevices) {
                    if bluetooth.devices.isEmpty {
                        Text("暂无设备。先踩上秤唤醒它，再开始扫描；同时关掉阿福 App，避免它抢占蓝牙连接。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                    ForEach(bluetooth.devices) { device in
                        Button {
                            bluetooth.connect(to: device)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(device.name)
                                            .fontWeight(device.isLikelyScale ? .semibold : .regular)
                                        if device.isLikelyScale {
                                            Text("疑似体脂秤")
                                                .font(.caption)
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    if !device.serviceUUIDs.isEmpty {
                                        Text("服务：\(device.serviceUUIDs.joined(separator: ", "))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text("\(device.rssi) dBm")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                        }
                        .disabled(bluetooth.connectedName != nil)
                    }
                }
                .font(.subheadline)
            }
        }
    }

    // MARK: - History

    /// Records from the most recent 7 days (today included).
    private var recentHistory: [WeightRecord] {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        guard let cutoff = calendar.date(byAdding: .day, value: -6, to: startOfToday) else {
            return bluetooth.history
        }
        return bluetooth.history.filter { $0.date >= cutoff }
    }

    private var visibleHistory: [WeightRecord] {
        showingAllHistory ? bluetooth.history : recentHistory
    }

    private var historyCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("本地历史")
                    .font(.headline)
                if bluetooth.history.isEmpty {
                    Text("还没有记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if visibleHistory.isEmpty {
                    Text("最近 7 天没有记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(visibleHistory) { record in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(String(format: "%.2f kg", record.kilograms))
                                    .fontWeight(.semibold)
                                if let fat = record.bodyFatPercent {
                                    Text(String(format: "体脂 %.1f%%", fat))
                                        .font(.caption)
                                        .foregroundStyle(.teal)
                                }
                            }
                            Text(record.healthStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(dateFormatter.string(from: record.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if record.id != visibleHistory.last?.id {
                        Divider()
                    }
                }
                if bluetooth.history.count > recentHistory.count {
                    Button {
                        withAnimation {
                            showingAllHistory.toggle()
                        }
                    } label: {
                        HStack {
                            Text(showingAllHistory
                                 ? "收起，只看最近 7 天"
                                 : "查看更早记录 · 还有 \(bluetooth.history.count - recentHistory.count) 条")
                            Spacer()
                            Image(systemName: showingAllHistory ? "chevron.up" : "chevron.down")
                        }
                        .font(.subheadline)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - Logs

    private var logCard: some View {
        glassCard {
            DisclosureGroup("原始报文日志", isExpanded: $showingLogs) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("复制全部日志") {
                            UIPasteboard.general.string = bluetooth.allLogsText
                        }
                        Spacer()
                        Button("清空", role: .destructive) {
                            bluetooth.clearLogs()
                        }
                    }
                    .font(.subheadline)
                    if bluetooth.logs.isEmpty {
                        Text("连接秤并上秤后，这里会显示原始报文。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(bluetooth.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 8)
            }
            .font(.headline)
        }
    }
}

// MARK: - Profile editor

struct ProfileEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var heightCm: Double
    @State private var age: Int
    @State private var isMale: Bool
    let onSave: (UserProfile) -> Void

    init(profile: UserProfile, onSave: @escaping (UserProfile) -> Void) {
        _heightCm = State(initialValue: profile.heightCm)
        _age = State(initialValue: profile.age)
        _isMale = State(initialValue: profile.isMale)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("个人资料") {
                    HStack {
                        Text("身高")
                        Spacer()
                        TextField(
                            "身高",
                            value: $heightCm,
                            format: .number.precision(.fractionLength(0))
                        )
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        Text("cm")
                            .foregroundStyle(.secondary)
                    }
                    Stepper("年龄：\(age) 岁", value: $age, in: 5...100)
                    Picker("性别", selection: $isMale) {
                        Text("女").tag(false)
                        Text("男").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Text("资料只保存在本机，用于让秤测量阻抗并估算体脂、肌肉量等身体成分。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("个人资料")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(UserProfile(
                            heightCm: min(max(heightCm, 100), 230),
                            age: age,
                            isMale: isMale,
                            isConfigured: true
                        ))
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
