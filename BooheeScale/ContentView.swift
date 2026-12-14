import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var bluetooth: BluetoothManager
    @EnvironmentObject private var health: HealthKitManager

    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            List {
                weightSection
                scanSection
                deviceSection
                historySection
                logSection
            }
            .navigationTitle("薄荷体脂秤")
        }
        .onAppear {
            bluetooth.health = health
            health.requestAuthorization()
        }
    }

    // MARK: - Sections

    private var weightSection: some View {
        Section("体重") {
            VStack(alignment: .leading, spacing: 6) {
                if let locked = bluetooth.lockedKilograms {
                    Text(String(format: "%.2f kg", locked))
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                    Text("已锁定")
                        .foregroundStyle(.green)
                } else if let current = bluetooth.currentKilograms {
                    Text(String(format: "%.2f kg", current))
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                    Text("测量中…站稳别动（\(bluetooth.currentSource)）")
                        .foregroundStyle(.secondary)
                } else {
                    Text("-- kg")
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                Text(bluetooth.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("健康授权：\(health.authorizationStatus)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

            Button("请求健康授权") {
                health.requestAuthorization()
            }
            Button("重置本次称重") {
                bluetooth.resetSession()
            }
        }
    }

    private var scanSection: some View {
        Section("蓝牙") {
            Text(bluetooth.bluetoothState)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if bluetooth.connectedName != nil {
                Button("断开连接", role: .destructive) {
                    bluetooth.disconnect()
                }
            } else if bluetooth.isScanning {
                Button("停止扫描") {
                    bluetooth.stopScan()
                }
            } else {
                Button("开始扫描") {
                    bluetooth.startScan()
                }
            }
        }
    }

    private var deviceSection: some View {
        Section("附近设备（AFU / BH-TZ / WL-TZ 优先）") {
            if bluetooth.devices.isEmpty {
                Text("暂无设备。先踩上秤唤醒它，再开始扫描；同时关掉阿福 App，避免它抢占蓝牙连接。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(bluetooth.devices) { device in
                Button {
                    bluetooth.connect(to: device)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(device.name)
                                .fontWeight(device.isLikelyScale ? .semibold : .regular)
                            if device.isLikelyScale {
                                Text("疑似体脂秤")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !device.serviceUUIDs.isEmpty {
                            Text("服务：\(device.serviceUUIDs.joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(bluetooth.connectedName != nil)
            }
        }
    }

    private var historySection: some View {
        Section("本地历史") {
            if bluetooth.history.isEmpty {
                Text("还没有记录")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(bluetooth.history) { record in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "%.2f kg", record.kilograms))
                            .fontWeight(.medium)
                        Text(record.healthStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(dateFormatter.string(from: record.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                bluetooth.deleteHistory(at: offsets)
            }
        }
    }

    private var logSection: some View {
        Section("原始报文日志") {
            HStack {
                Button("复制全部日志") {
                    UIPasteboard.general.string = bluetooth.allLogsText
                }
                Spacer()
                Button("清空", role: .destructive) {
                    bluetooth.clearLogs()
                }
            }
            if bluetooth.logs.isEmpty {
                Text("连接秤并上秤后，这里会显示原始报文。把日志发回给 Muse 可以校准 AF45 帧的字节偏移。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(bluetooth.logs.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }
}
