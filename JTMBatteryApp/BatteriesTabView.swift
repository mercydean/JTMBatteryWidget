import Charts
import SwiftUI
import UIKit

/// Tab 3: 电池管理、24串电芯图表与系统诊断（Apple Health 浏览 + iOS 设置风格）
struct BatteriesTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    @State private var showScannerSheet = false

    var body: some View {
        NavigationStack {
            List {
                // 1. 已绑定电池列表
                Section {
                    if bleManager.settings.boundDevices.isEmpty {
                        Button {
                            showScannerSheet = true
                        } label: {
                            Label("扫描添加蓝牙电池", systemImage: "plus.circle.fill")
                        }
                    } else {
                        ForEach(bleManager.settings.boundDevices) { bound in
                            NavigationLink {
                                PackDetailView(packID: bound.id)
                            } label: {
                                batteryListRow(bound: bound)
                            }
                        }

                        Button {
                            bleManager.connectAllBoundDevices(reason: "电池页一键重连")
                        } label: {
                            Label("一键同步 / 重连全部电池", systemImage: "arrow.clockwise")
                        }
                    }
                } header: {
                    Text("已绑定电池（\(bleManager.settings.boundDevices.count)）")
                } footer: {
                    Text("支持同时绑定两块或多块嘉佰达 / YD 保护板（如 YD580608A8、YD57291C53），系统后台自动保持连接并合并计算总电量。")
                }

                // 2. 演示电池（当处于演示预览模式且尚未绑定真机时可点入查看 24 串电芯图）
                if let state = bleManager.multiState, state.isDemoData {
                    Section("当前演示电池预览") {
                        ForEach(state.packs) { pack in
                            NavigationLink {
                                PackDetailView(packID: pack.id)
                            } label: {
                                demoPackRow(pack: pack)
                            }
                        }
                    }
                }

                // 3. 系统设置与专业诊断（原生 iOS Settings 风格）
                Section("电量计与系统诊断") {
                    NavigationLink {
                        AppDisplayNameSettingsView()
                    } label: {
                        LabeledContent {
                            Text(bleManager.settings.displayName)
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("电池组名称", systemImage: "tag.fill")
                        }
                    }

                    NavigationLink {
                        EfficiencyModelSettingsView()
                    } label: {
                        LabeledContent {
                            Text(String(format: "%.1f Wh/km", rideTelemetry.efficiencyProfile.ewmaWhPerKm))
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("GPS 自学习续航模型", systemImage: "location.north.circle.fill")
                        }
                    }

                    NavigationLink {
                        WidgetDiagnosticsView()
                    } label: {
                        LabeledContent {
                            Text(SharedBatteryStore.shared.hasAnySharedChannel ? "正常" : "异常")
                                .foregroundStyle(SharedBatteryStore.shared.hasAnySharedChannel ? Color.green : Color.orange)
                        } label: {
                            Label("小组件与共享容器", systemImage: "apps.iphone")
                        }
                    }

                    NavigationLink {
                        BLEDebugLogsView()
                    } label: {
                        LabeledContent {
                            Text("\(bleManager.debugLogs.count) 条")
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("蓝牙协议与电量计日志", systemImage: "terminal.fill")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("电池")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("扫描添加电池")
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
        }
    }

    private func batteryListRow(bound: BoundBatteryDevice) -> some View {
        let pack = bleManager.multiState?.packs.first(where: { $0.id == bound.id })
        let liveState = bleManager.connectionState(for: bound.id)
        let rssi = bleManager.rssi(for: bound.id)

        return HStack(spacing: 12) {
            if let snap = pack?.snapshot {
                MiniBatteryRing(soc: snap.displayPreciseSOC, tint: snap.accentColor, size: 42, lineWidth: 4.5)
            } else {
                Image(systemName: "battery.100")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 42, height: 42)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(bound.displayLabel)
                        .font(.body.weight(.semibold))
                    Circle()
                        .fill(liveState == .connected ? Color.green : (liveState == .disconnected ? Color(.systemGray3) : Color.orange))
                        .frame(width: 7, height: 7)
                }

                if let snap = pack?.snapshot {
                    Text(String(format: "%.1f%% · %.2fV · %+.1fA · %.1f/%.0fAh", snap.displayPreciseSOC, snap.voltage, snap.current, snap.remainingAh, snap.nominalAh))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(liveState.displayText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let rssi, liveState == .connected {
                    Text("蓝牙信号 \(rssi) dBm · \(liveState.displayText)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func demoPackRow(pack: BatteryPackRecord) -> some View {
        let snap = pack.snapshot
        return HStack(spacing: 12) {
            MiniBatteryRing(soc: snap.displayPreciseSOC, tint: snap.accentColor, size: 42, lineWidth: 4.5)
            VStack(alignment: .leading, spacing: 3) {
                Text(pack.displayName)
                    .font(.body.weight(.semibold))
                Text(String(format: "%.1f%% · %.2fV · %.1f/%.0fAh · %d串", snap.displayPreciseSOC, snap.voltage, snap.remainingAh, snap.nominalAh, snap.cellVoltages.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Single Pack Detail View (with 24S Cell Voltage SwiftUI Chart)

struct PackDetailView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss

    let packID: String

    @State private var showRenameAlert = false
    @State private var aliasDraft = ""
    @State private var showAllCellsGrid = false

    private var boundDevice: BoundBatteryDevice? {
        bleManager.settings.boundDevices.first(where: { $0.id == packID })
    }

    private var packRecord: BatteryPackRecord? {
        bleManager.multiState?.packs.first(where: { $0.id == packID })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let pack = packRecord {
                    let snap = pack.snapshot
                    let liveState = bleManager.connectionState(for: packID)

                    // 顶部单电总览卡
                    AppleHealthCard {
                        VStack(alignment: .leading, spacing: 14) {
                            AppleHealthCardHeader(
                                icon: "battery.100",
                                title: pack.displayName,
                                tint: snap.accentColor,
                                trailingText: snap.isDemoData ? "演示数据" : liveState.displayText
                            )

                            HStack(alignment: .lastTextBaseline) {
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text(String(format: "%.1f", snap.displayPreciseSOC))
                                        .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                                    Text("%")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(String(format: "%.2f V", snap.voltage))
                                        .font(.title3.weight(.bold).monospacedDigit())
                                    Text(String(format: "%+.2f A · %.0f W", snap.current, abs(snap.powerWatts)))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Divider()

                            let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                            LazyVGrid(columns: cols, alignment: .leading, spacing: 10) {
                                miniKV("剩余容量", String(format: "%.2f/%.0fAh", snap.remainingAh, snap.nominalAh))
                                miniKV("最高温度", snap.maxTemperature.map { String(format: "%.1f°C", $0) } ?? "--")
                                miniKV("循环次数", "\(snap.cycleCount) 次")
                                miniKV("充电 MOS", snap.chargeMosOn ? "开启" : "关闭")
                                miniKV("放电 MOS", snap.dischargeMosOn ? "开启" : "关闭")
                                miniKV("蓝牙信号", bleManager.rssi(for: packID).map { "\($0) dBm" } ?? "--")
                            }
                        }
                    }

                    // 24 串单体电芯电压分布图（Apple Health 原生 Charts）
                    if !snap.cellVoltages.isEmpty {
                        cellVoltageChartCard(snap: snap)
                    }
                } else {
                    AppleHealthCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(boundDevice?.displayLabel ?? "电池")
                                .font(.headline)
                            Text("当前状态：\(bleManager.connectionState(for: packID).displayText)，靠近电池后会自动同步完整电芯数据。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // 设备操作卡
                if let bound = boundDevice {
                    AppleHealthCard {
                        VStack(spacing: 10) {
                            HStack(spacing: 10) {
                                Button {
                                    aliasDraft = bound.alias ?? bound.name
                                    showRenameAlert = true
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)

                                let isOnline = bleManager.connectionState(for: packID) == .connected
                                Button {
                                    if isOnline {
                                        bleManager.disconnectDevice(idString: packID)
                                    } else {
                                        bleManager.reconnectDevice(idString: packID)
                                    }
                                } label: {
                                    Label(isOnline ? "断开" : "立即重连", systemImage: isOnline ? "bolt.slash" : "arrow.clockwise")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                            }

                            Button(role: .destructive) {
                                bleManager.unbindDevice(idString: packID)
                                dismiss()
                            } label: {
                                Label("解除绑定该电池", systemImage: "trash")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(boundDevice?.displayLabel ?? packRecord?.displayName ?? "电池详情")
        .navigationBarTitleDisplayMode(.inline)
        .alert("重命名电池", isPresented: $showRenameAlert) {
            TextField("例如：电池1 / 主电", text: $aliasDraft)
            Button("保存") {
                bleManager.renameDevice(idString: packID, alias: aliasDraft)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("设置简短别名后，会在首页和小组件中直接显示。")
        }
    }

    private func cellVoltageChartCard(snap: BatterySnapshot) -> some View {
        let minV = snap.minCellVoltage ?? 3.0
        let maxV = snap.maxCellVoltage ?? 3.6
        let avgV = snap.cellVoltages.reduce(0, +) / Double(max(1, snap.cellVoltages.count))
        let diffMv = snap.cellDiffMillivolts ?? 0
        let yMin = max(2.0, (minV - 0.04))
        let yMax = min(4.3, (maxV + 0.04))

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "chart.bar.xaxis",
                    title: "单体电芯电压（\(snap.cellVoltages.count) 串）",
                    tint: .blue,
                    trailingText: "压差 \(diffMv) mV"
                )

                HStack(spacing: 16) {
                    miniKV("最高单体", String(format: "%.3f V", maxV))
                    miniKV("平均单体", String(format: "%.3f V", avgV))
                    miniKV("最低单体", String(format: "%.3f V", minV))
                }

                Chart {
                    ForEach(Array(snap.cellVoltages.enumerated()), id: \.offset) { idx, voltage in
                        let isMax = abs(voltage - maxV) < 0.0005 && diffMv > 2
                        let isMin = abs(voltage - minV) < 0.0005 && diffMv > 2
                        BarMark(
                            x: .value("串号", idx + 1),
                            yStart: .value("基准", yMin),
                            yEnd: .value("电压", voltage)
                        )
                        .foregroundStyle(isMax ? Color.orange : (isMin ? Color.blue : Color.green))
                        .cornerRadius(3)
                    }
                    RuleMark(y: .value("均值", avgV))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary)
                }
                .chartYScale(domain: yMin...yMax)
                .chartXAxis {
                    AxisMarks(values: [1, 6, 12, 18, snap.cellVoltages.count]) { val in
                        AxisValueLabel {
                            if let n = val.as(Int.self) {
                                Text("#\(n)").font(.caption2)
                            }
                        }
                    }
                }
                .frame(height: 164)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showAllCellsGrid.toggle()
                    }
                } label: {
                    HStack {
                        Text(showAllCellsGrid ? "收起各串精确数值" : "展开全部 \(snap.cellVoltages.count) 串数值")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: showAllCellsGrid ? "chevron.up" : "chevron.down")
                            .font(.caption)
                    }
                }

                if showAllCellsGrid {
                    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(Array(snap.cellVoltages.enumerated()), id: \.offset) { idx, voltage in
                            let isMax = abs(voltage - maxV) < 0.0005 && diffMv > 2
                            let isMin = abs(voltage - minV) < 0.0005 && diffMv > 2
                            HStack {
                                Text("#\(idx + 1)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(String(format: "%.3fV", voltage))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(isMax ? Color.orange : (isMin ? Color.blue : Color.primary))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private func miniKV(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(v)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

// MARK: - BLE Scanner Sheet (Multi-Battery Binding)

struct BLEScannerSheet: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss
    @State private var onlyLikelyBMS = false

    private var filteredDevices: [DiscoveredBMSDevice] {
        onlyLikelyBMS
            ? bleManager.discoveredDevices.filter { $0.isLikelyJBD || bleManager.isDeviceBound($0.id) }
            : bleManager.discoveredDevices
    }

    var body: some View {
        NavigationStack {
            List {
                if !bleManager.settings.boundDevices.isEmpty {
                    Section("已绑定电池（\(bleManager.settings.boundDevices.count) 块，自动保持连接）") {
                        ForEach(bleManager.settings.boundDevices) { bound in
                            let state = bleManager.connectionState(for: bound.id)
                            HStack {
                                Circle()
                                    .fill(state == .connected ? Color.green : (state == .disconnected ? Color(.systemGray3) : Color.orange))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bound.displayLabel)
                                        .font(.body.weight(.medium))
                                    Text(state.displayText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("移除", role: .destructive) {
                                    bleManager.unbindDevice(idString: bound.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section {
                    Toggle("仅显示疑似嘉佰达 / YD / JTM 电池", isOn: $onlyLikelyBMS)
                } footer: {
                    Text("可连续点选添加多块电池（例如 YD580608A8 和 YD57291C53），添加后点左上角「完成」。")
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
                            let bound = bleManager.isDeviceBound(device.id)
                            let state = bleManager.connectionState(for: device.id.uuidString)
                            Button {
                                bleManager.bindAndConnect(device: device)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(device.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if bound {
                                                Text(state == .connected ? "已连接" : "已绑定")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(state == .connected ? Color.green : Color.blue, in: Capsule())
                                            } else if device.isLikelyJBD {
                                                Text("推荐")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green, in: Capsule())
                                            }
                                        }
                                        Text("\(device.id.uuidString.prefix(18))...")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(device.rssi) dBm")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(device.rssi > -70 ? Color.green : Color.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("添加蓝牙电池")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") {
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
            .onAppear { bleManager.startScanning() }
            .onDisappear { bleManager.stopScanning() }
        }
    }
}

// MARK: - Settings Subviews (iOS Native InsetGrouped Forms)

struct AppDisplayNameSettingsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @State private var displayName: String = ""

    var body: some View {
        Form {
            Section("显示名称（用于主界面与小组件标题）") {
                TextField("例如：JTM黄金锂电", text: $displayName)
                Button("保存并刷新小组件") {
                    bleManager.updateSettings(displayName: displayName)
                }
            }
        }
        .navigationTitle("电池组名称")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { displayName = bleManager.settings.displayName }
    }
}

struct EfficiencyModelSettingsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    var body: some View {
        let profile = rideTelemetry.efficiencyProfile
        Form {
            Section {
                LabeledContent("校准状态", value: profile.calibrationLabel)
                LabeledContent("综合能耗", value: String(format: "%.1f Wh/km", profile.ewmaWhPerKm))
                LabeledContent("累计有效采样", value: String(format: "%.2f km", profile.totalTrackedKm))
                if let nomWh = bleManager.multiState?.fuelGauge?.nominalWh ?? bleManager.multiState?.mergedSnapshot?.estimatedNominalWh {
                    LabeledContent("推算满电续航", value: "≈ \(profile.estimatedFullRangeKm(nominalWh: nomWh)) km")
                }
            } header: {
                Text("自学习参数（无需手动输入）")
            } footer: {
                Text("仅在所有已绑定电池在线且处于真实放电骑行状态时吸收样本，自动过滤汽车/地铁等被动位移。")
            }

            Section("操作") {
                if !rideTelemetry.hasLocationPermission {
                    Button("授权 GPS 定位") {
                        rideTelemetry.requestLocationPermission()
                    }
                }
                Button("重置自学习能耗数据", role: .destructive) {
                    rideTelemetry.resetLearnedProfile()
                }
            }
        }
        .navigationTitle("自学习续航模型")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct WidgetDiagnosticsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager

    var body: some View {
        let store = SharedBatteryStore.shared
        Form {
            Section("跨进程共享通道状态") {
                LabeledContent("总状态", value: store.sharedChannelSummary)
                LabeledContent("App Group", value: store.isUsingSharedContainer ? "正常" : "不可用")
                Text("Group ID: \(store.activeAppGroupID)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                LabeledContent("Keychain 共享", value: store.isUsingSharedKeychain ? "正常" : "不可用 (\(store.keychainProbeStatus))")
                if let kc = store.activeKeychainGroup {
                    Text("KC Group: \(kc)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text("Bundle ID: \(Bundle.main.bundleIdentifier ?? "unknown")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                if !store.discoveredProvisionAppGroups.isEmpty {
                    Text("Profile Groups: \(store.discoveredProvisionAppGroups.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if !store.discoveredProvisionKeychainGroups.isEmpty {
                    Text("Profile KC: \(store.discoveredProvisionKeychainGroups.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("小组件预览测试（无需靠近电池）") {
                Button("写入双电池合并演示（88% + 84%）") {
                    bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                }
                Button("写入双电池充电演示（45% + 41%）") {
                    bleManager.applyDemoDualSnapshot(soc1: 45, soc2: 41, charging: true)
                }
                Button("写入单电池低电预警（15%）") {
                    bleManager.applyDemoSnapshot(soc: 15, charging: false)
                }
            }
        }
        .navigationTitle("小组件与共享容器")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BLEDebugLogsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @State private var copiedToast = false

    var body: some View {
        List {
            Section {
                HStack {
                    Button(copiedToast ? "已复制全部日志" : "复制全部日志") {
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
                    .buttonStyle(.borderless)
                }
            }

            Section("实时记录（最新 \(bleManager.debugLogs.count) 条）") {
                ForEach(Array(bleManager.debugLogs.prefix(80).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("蓝牙通信日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}
