import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager

    @State private var showScannerSheet = false
    @State private var showSettingsSheet = false
    @State private var showCellsExpanded = false

    private let goldColor = Color(red: 0.90, green: 0.67, blue: 0.24)
    private let cardBG = Color(red: 0.11, green: 0.12, blue: 0.15)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    connectionBanner
                    heroBatteryCard

                    if let snap = bleManager.snapshot {
                        if !snap.protectionAlerts.isEmpty {
                            protectionAlertCard(alerts: snap.protectionAlerts)
                        }
                        metricsGrid(snap: snap)
                        mosStatusCard(snap: snap)
                        if !snap.cellVoltages.isEmpty {
                            cellVoltagesCard(snap: snap)
                        }
                    } else {
                        emptyGuideCard
                    }

                    widgetHelpCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(red: 0.05, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle(bleManager.settings.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Label("蓝牙", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundStyle(goldColor)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(goldColor)
                    }
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsAndDebugSheet()
                    .environmentObject(bleManager)
            }
        }
    }

    // MARK: - Connection Banner

    private var connectionBanner: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                Text(bleManager.connectionState.statusText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                if let err = bleManager.lastErrorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Spacer()

            if bleManager.connectionState.isConnected {
                Button {
                    bleManager.requestImmediateSync()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(goldColor)
                        .padding(8)
                        .background(goldColor.opacity(0.15), in: Circle())
                }
            } else {
                Button("连接电池") {
                    if bleManager.settings.savedPeripheralUUID != nil {
                        bleManager.reconnectSavedDeviceIfPossible()
                    } else {
                        showScannerSheet = true
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(goldColor, in: Capsule())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var statusDotColor: Color {
        switch bleManager.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .yellow
        case .disconnected: return .gray
        case .bluetoothUnavailable: return .red
        }
    }

    // MARK: - Hero Battery Card

    private var heroBatteryCard: some View {
        let snap = bleManager.snapshot
        let soc = snap?.soc ?? 0
        let accent = snap?.accentColor ?? goldColor

        return VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("72V 20Ah · 磷酸铁锂")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(goldColor)
                        if snap?.isDemoData == true {
                            Text("演示数据")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(goldColor, in: Capsule())
                        }
                    }
                    Text(snap?.deviceName ?? "等待连接 JTM 电池")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let snap {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState.symbolName)
                        Text(snap.chargeState.displayText)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(accent.opacity(0.16), in: Capsule())
                }
            }

            // 环形电量仪表
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 16)
                Circle()
                    .trim(from: 0, to: CGFloat(max(0, min(100, soc))) / 100.0)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [accent.opacity(0.65), accent]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 16, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.5), value: soc)

                VStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(snap != nil ? "\(soc)" : "--")
                            .font(.system(size: 54, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("%")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if let snap {
                        Text("预估续航 \(snap.estimatedRangeKm(fullRangeKm: bleManager.settings.fullRangeKm)) km")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(goldColor)
                    } else {
                        Text("点击左上角扫描绑定")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 186, height: 186)
            .padding(.vertical, 4)

            if let snap {
                HStack {
                    Label("上次同步：\(snap.updatedAt.formatted(.dateTime.hour().minute().second()))", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Spacer()

                    Text("\(snap.cellCount > 0 ? "\(snap.cellCount)串" : "24串") · \(String(format: "%.1f", snap.nominalAh))Ah")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(red: 0.14, green: 0.14, blue: 0.17), Color(red: 0.09, green: 0.10, blue: 0.13)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(goldColor.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Metrics Grid

    private func metricsGrid(snap: BatterySnapshot) -> some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

        return LazyVGrid(columns: columns, spacing: 12) {
            metricTile(
                title: "总电压",
                value: String(format: "%.2f V", snap.voltage),
                icon: "bolt.circle.fill",
                tint: goldColor
            )
            metricTile(
                title: "实时电流 / 功率",
                value: String(format: "%+.1f A", snap.current),
                subtitle: String(format: "%.0f W", abs(snap.powerWatts)),
                icon: "gauge.with.needle.fill",
                tint: snap.accentColor
            )
            metricTile(
                title: "剩余容量",
                value: String(format: "%.2f Ah", snap.remainingAh),
                subtitle: String(format: "标称 %.1f Ah", snap.nominalAh),
                icon: "battery.100",
                tint: .green
            )
            metricTile(
                title: "电池温度",
                value: snap.maxTemperature.map { String(format: "%.1f °C", $0) } ?? "--",
                subtitle: "循环 \(snap.cycleCount) 次",
                icon: "thermometer.medium",
                tint: (snap.maxTemperature ?? 25) > 45 ? .red : .cyan
            )
        }
    }

    private func metricTile(title: String, value: String, subtitle: String? = nil, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Protection Alerts

    private func protectionAlertCard(alerts: [String]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("保护板触发告警")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                Text(alerts.joined(separator: "、"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
            }
            Spacer()
        }
        .padding(14)
        .background(Color.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.red.opacity(0.4), lineWidth: 1)
        )
    }

    // MARK: - MOS Status Card

    private func mosStatusCard(snap: BatterySnapshot) -> some View {
        HStack {
            HStack(spacing: 8) {
                Circle()
                    .fill(snap.chargeMosOn ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text("充电 MOS：\(snap.chargeMosOn ? "开启" : "关闭")")
                    .font(.caption)
                    .foregroundStyle(.white)
            }
            Spacer()
            HStack(spacing: 8) {
                Circle()
                    .fill(snap.dischargeMosOn ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text("放电 MOS：\(snap.dischargeMosOn ? "开启" : "关闭")")
                    .font(.caption)
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 24S Cell Voltages Card

    private func cellVoltagesCard(snap: BatterySnapshot) -> some View {
        let minV = snap.minCellVoltage ?? 0
        let maxV = snap.maxCellVoltage ?? 0
        let diffMv = snap.cellDiffMillivolts ?? 0

        return VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showCellsExpanded.toggle()
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("单体电芯电压（\(snap.cellVoltages.count)串）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("最高 \(String(format: "%.3f", maxV))V · 最低 \(String(format: "%.3f", minV))V · 压差 \(diffMv)mV")
                            .font(.caption)
                            .foregroundStyle(diffMv > 50 ? .orange : .secondary)
                    }
                    Spacer()
                    Image(systemName: showCellsExpanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(.secondary)
                }
            }

            if showCellsExpanded {
                let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Array(snap.cellVoltages.enumerated()), id: \.offset) { idx, voltage in
                        let isMax = abs(voltage - maxV) < 0.0005 && diffMv > 2
                        let isMin = abs(voltage - minV) < 0.0005 && diffMv > 2
                        HStack {
                            Text("#\(idx + 1)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.3fV", voltage))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(isMax ? .orange : (isMin ? .cyan : .white))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Empty Guide & Widget Help

    private var emptyGuideCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("首次使用步骤")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)

            Text("1. 靠近装有 JTM 黄金锂电的电动车（约 5 米内），点击下方扫描并选择您的嘉佰达蓝牙保护板。\n2. 连接成功后，电量将自动写入共享容器并同步到桌面与锁屏小组件。\n3. 也可以先写入一条演示数据，立即预览桌面/锁屏插件效果。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(4)

            HStack(spacing: 10) {
                Button {
                    showScannerSheet = true
                } label: {
                    Text("扫描绑定电池")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.black)
                        .background(goldColor, in: RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    bleManager.applyDemoSnapshot(soc: 86, charging: false)
                } label: {
                    Text("写入演示电量")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(goldColor)
                        .background(goldColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(16)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var widgetHelpCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "apps.iphone")
                .font(.title2)
                .foregroundStyle(goldColor)
            VStack(alignment: .leading, spacing: 3) {
                Text("添加屏幕小组件")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("长按主屏幕或锁屏界面 → 点左上角「+」→ 搜索「JTM黄金锂电」添加小/中号桌面组件或锁屏电量组件。点击小组件即可一键拉起同步。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - BLE Scanner Sheet

struct BLEScannerSheet: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss
    @State private var onlyLikelyBMS = false

    private var filteredDevices: [DiscoveredBMSDevice] {
        onlyLikelyBMS ? bleManager.discoveredDevices.filter { $0.isLikelyJBD } : bleManager.discoveredDevices
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("仅显示疑似嘉佰达 / JTM 设备", isOn: $onlyLikelyBMS)
                } footer: {
                    Text("部分国轩 JTM 电池蓝牙名称可能是随机编号或厂商代号，如果开启过滤后找不到，请关闭此开关查看全部蓝牙设备。")
                }

                Section("周边蓝牙设备（\(filteredDevices.count)）") {
                    if filteredDevices.isEmpty {
                        HStack {
                            ProgressView()
                                .padding(.trailing, 8)
                            Text("正在搜索蓝牙信号，请确保电池未休眠且在 5 米范围内...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(filteredDevices) { device in
                            Button {
                                bleManager.connect(to: device)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(device.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if device.isLikelyJBD {
                                                Text("推荐")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.black)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.yellow, in: Capsule())
                                            }
                                        }
                                        Text("\(device.id.uuidString.prefix(18))...")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(device.rssi) dBm")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(device.rssi > -70 ? .green : .secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("扫描蓝牙保护板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        bleManager.stopScanning()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("重新扫描") {
                        bleManager.startScanning()
                    }
                }
            }
            .onAppear {
                bleManager.startScanning()
            }
            .onDisappear {
                bleManager.stopScanning()
            }
        }
    }
}

// MARK: - Settings & BLE Debug Sheet

struct SettingsAndDebugSheet: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss

    @State private var displayName: String = ""
    @State private var fullRangeText: String = ""
    @State private var copiedToast = false

    var body: some View {
        NavigationStack {
            Form {
                Section("电池参数与小组件显示") {
                    TextField("显示名称", text: $displayName)
                    HStack {
                        Text("满电参考续航 (km)")
                        Spacer()
                        TextField("65", text: $fullRangeText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                    Button("保存设置并刷新小组件") {
                        let range = Double(fullRangeText) ?? 65.0
                        bleManager.updateSettings(displayName: displayName, fullRangeKm: range)
                    }
                }

                Section("小组件预览测试（无需靠近电池）") {
                    Button("写入模拟电量 86%（待机）") {
                        bleManager.applyDemoSnapshot(soc: 86, charging: false)
                    }
                    Button("写入模拟电量 42%（充电中）") {
                        bleManager.applyDemoSnapshot(soc: 42, charging: true)
                    }
                    Button("写入模拟电量 15%（低电预警）") {
                        bleManager.applyDemoSnapshot(soc: 15, charging: false)
                    }
                }

                Section("已绑定设备") {
                    if let name = bleManager.settings.savedPeripheralName {
                        LabeledContent("当前绑定", value: name)
                        Button("断开当前连接") {
                            bleManager.disconnect()
                        }
                        Button("解除绑定", role: .destructive) {
                            bleManager.forgetSavedDevice()
                        }
                    } else {
                        Text("尚未绑定任何电池")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("App Group 共享状态（侧载排查）") {
                    LabeledContent("容器状态", value: SharedBatteryStore.shared.isUsingSharedContainer ? "正常" : "异常（未共享）")
                    Text(SharedBatteryStore.shared.activeAppGroupID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Section {
                    HStack {
                        Button(copiedToast ? "已复制全部日志" : "复制蓝牙调试日志") {
                            UIPasteboard.general.string = bleManager.debugLogs.joined(separator: "\n")
                            copiedToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedToast = false
                            }
                        }
                        Spacer()
                        Button("清空", role: .destructive) {
                            bleManager.clearDebugLogs()
                        }
                    }

                    ForEach(Array(bleManager.debugLogs.prefix(30).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("嘉佰达协议 Hex 通信日志")
                } footer: {
                    Text("如果连接后电量未显示，可复制此处日志反馈，里面包含蓝牙 Service/Characteristic UUID 与原始十六进制帧。")
                }
            }
            .navigationTitle("设置与诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                displayName = bleManager.settings.displayName
                fullRangeText = String(format: "%.0f", bleManager.settings.fullRangeKm)
            }
        }
    }
}
