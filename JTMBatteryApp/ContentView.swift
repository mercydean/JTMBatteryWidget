import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager

    @State private var showScannerSheet = false
    @State private var showSettingsSheet = false
    @State private var expandedCellPackIDs: Set<String> = []

    private let goldColor = Color(red: 0.90, green: 0.67, blue: 0.24)
    private let cardBG = Color(red: 0.11, green: 0.12, blue: 0.15)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    connectionBanner
                    heroBatteryCard

                    if let state = bleManager.multiState, let merged = state.mergedSnapshot {
                        let alerts = state.labeledProtectionAlerts
                        if !alerts.isEmpty {
                            protectionAlertCard(alerts: alerts)
                        }

                        if let spread = state.packVoltageSpread, spread >= 1.5 {
                            voltageSpreadWarningCard(spread: spread)
                        }

                        metricsGrid(snap: merged, state: state)

                        // 多电池分块明细卡片（支持 2 块或更多电池同时查看与独立管理）
                        if state.packs.count >= 2 || bleManager.settings.boundDevices.count >= 2 {
                            packsBreakdownSection(state: state)
                        } else {
                            mosStatusCard(snap: merged)
                            if !merged.cellVoltages.isEmpty {
                                cellVoltagesCard(
                                    packID: state.packs.first?.id ?? "single",
                                    title: "单体电芯电压（\(merged.cellVoltages.count)串）",
                                    snap: merged
                                )
                            }
                        }
                    } else {
                        if !bleManager.settings.boundDevices.isEmpty {
                            boundDevicesPendingCard
                        }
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
                        Label("电池", systemImage: "dot.radiowaves.left.and.right")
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

            if !bleManager.settings.boundDevices.isEmpty {
                Button {
                    bleManager.requestImmediateSync()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(goldColor)
                        .padding(8)
                        .background(goldColor.opacity(0.15), in: Circle())
                }
            }

            Button(bleManager.settings.boundDevices.isEmpty ? "添加电池" : "添加") {
                showScannerSheet = true
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(goldColor, in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(.easeInOut(duration: 0.25), value: bleManager.connectionState)
    }

    private var statusDotColor: Color {
        switch bleManager.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .yellow
        case .disconnected: return .gray
        case .bluetoothUnavailable: return .red
        }
    }

    // MARK: - Hero Battery Card (Merged SOC)

    private var heroBatteryCard: some View {
        let state = bleManager.multiState
        let snap = state?.mergedSnapshot
        let soc = snap?.soc ?? 0
        let accent = snap?.accentColor ?? goldColor
        let packCount = state?.packs.count ?? bleManager.settings.boundDevices.count

        let headerSpecText: String = {
            if let snap, packCount >= 2 {
                return "\(packCount)块电池合并 · 72V \(String(format: "%.0f", snap.nominalAh))Ah"
            } else if let snap {
                return "72V \(String(format: "%.0f", snap.nominalAh))Ah · 磷酸铁锂"
            } else {
                return "72V 磷酸铁锂 · 支持双电合并"
            }
        }()

        return VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(headerSpecText)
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
                    Text(snap?.deviceName ?? "等待连接 JTM / 嘉佰达电池")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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

            // 环形合并电量仪表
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
                    if packCount >= 2 {
                        Text("合并电量")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(snap != nil ? "\(soc)" : "--")
                            .font(.system(size: 52, weight: .bold, design: .rounded))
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
            .frame(width: 192, height: 192)
            .padding(.vertical, 4)

            // 多电池时在主卡片底部展示分块电量胶囊
            if let state, state.packs.count >= 2 {
                HStack(spacing: 8) {
                    ForEach(state.packs) { pack in
                        let liveState = bleManager.connectionState(for: pack.id)
                        let online = pack.snapshot.isDemoData ? true : liveState.isConnected
                        HStack(spacing: 5) {
                            Circle()
                                .fill(online ? Color.green : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(pack.compactLabel)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text("\(pack.snapshot.soc)%")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(pack.snapshot.accentColor)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }

            if let snap {
                HStack {
                    Label("上次同步：\(snap.updatedAt.formatted(.dateTime.hour().minute().second()))", systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text("\(snap.cellCount > 0 ? "\(snap.cellCount)串" : "24串") · 总 \(String(format: "%.1f", snap.nominalAh))Ah")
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

    private func metricsGrid(snap: BatterySnapshot, state: MultiBatteryState) -> some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        let voltageSub: String? = state.packVoltageSpread.map { String(format: "双电压差 %.2f V", $0) }

        return LazyVGrid(columns: columns, spacing: 12) {
            metricTile(
                title: state.isMultiPack ? "平均总电压" : "总电压",
                value: String(format: "%.2f V", snap.voltage),
                subtitle: voltageSub,
                icon: "bolt.circle.fill",
                tint: goldColor
            )
            metricTile(
                title: state.isMultiPack ? "合并电流 / 总功率" : "实时电流 / 功率",
                value: String(format: "%+.1f A", snap.current),
                subtitle: String(format: "%.0f W", abs(snap.powerWatts)),
                icon: "gauge.with.needle.fill",
                tint: snap.accentColor
            )
            metricTile(
                title: state.isMultiPack ? "合并剩余容量" : "剩余容量",
                value: String(format: "%.2f Ah", snap.remainingAh),
                subtitle: String(format: "总标称 %.1f Ah", snap.nominalAh),
                icon: "battery.100",
                tint: .green
            )
            metricTile(
                title: state.isMultiPack ? "最高电池温度" : "电池温度",
                value: snap.maxTemperature.map { String(format: "%.1f °C", $0) } ?? "--",
                subtitle: "最高循环 \(snap.cycleCount) 次",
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

    // MARK: - Multi-Pack Breakdown Section

    private func packsBreakdownSection(state: MultiBatteryState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("分电池实时明细")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    showScannerSheet = true
                } label: {
                    Label("管理/添加", systemImage: "plus.circle")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(goldColor)
                }
            }

            ForEach(state.packs) { pack in
                singlePackCard(pack: pack)
            }

            // 展示已绑定但尚未回传过数据的电池
            let reportedIDs = Set(state.packs.map { $0.id })
            let pendingBound = bleManager.settings.boundDevices.filter { !reportedIDs.contains($0.id) }
            ForEach(pendingBound) { bound in
                pendingPackRow(bound: bound)
            }
        }
    }

    private func singlePackCard(pack: BatteryPackRecord) -> some View {
        let snap = pack.snapshot
        let liveState = bleManager.connectionState(for: pack.id)
        let isDemo = snap.isDemoData
        let statusColor: Color = isDemo ? .green : (liveState == .connected ? .green : (liveState == .disconnected ? .gray : .yellow))
        let statusLabel = isDemo ? "演示在线" : liveState.displayText

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(pack.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(statusLabel)
                        .font(.caption2)
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.14), in: Capsule())
                    if !isDemo, liveState == .connected, let rssi = bleManager.rssi(for: pack.id) {
                        Text("\(rssi) dBm")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("\(snap.soc)%")
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(snap.accentColor)
            }

            // 单块电量进度条
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(snap.accentColor)
                        .frame(width: max(6, geo.size.width * CGFloat(max(0, min(100, snap.soc))) / 100.0))
                }
            }
            .frame(height: 6)

            HStack(spacing: 12) {
                packMiniStat(label: "电压", value: String(format: "%.2fV", snap.voltage))
                packMiniStat(label: "电流", value: String(format: "%+.1fA", snap.current))
                packMiniStat(label: "容量", value: String(format: "%.1f/%.0fAh", snap.remainingAh, snap.nominalAh))
                packMiniStat(label: "温度", value: snap.maxTemperature.map { String(format: "%.1f°C", $0) } ?? "--")
            }

            HStack {
                Text("充MOS:\(snap.chargeMosOn ? "开" : "关") · 放MOS:\(snap.dischargeMosOn ? "开" : "关")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("更新 \(snap.updatedAt.formatted(.dateTime.hour().minute().second()))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if !isDemo && liveState != .connected {
                    Button("重连") {
                        bleManager.reconnectDevice(idString: pack.id)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(goldColor)
                }
            }

            if !snap.cellVoltages.isEmpty {
                Divider().overlay(Color.white.opacity(0.08))
                cellVoltagesInline(packID: pack.id, snap: snap)
            }
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func pendingPackRow(bound: BoundBatteryDevice) -> some View {
        let state = bleManager.connectionState(for: bound.id)
        return HStack {
            Circle()
                .fill(state == .connected ? Color.green : Color.yellow)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(bound.displayLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Text("\(state.displayText) · 等待首包电量数据")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重连") {
                bleManager.reconnectDevice(idString: bound.id)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(goldColor)
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func packMiniStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Alerts & Warnings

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

    private func voltageSpreadWarningCard(spread: Double) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                .foregroundStyle(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("双电池压差较大（\(String(format: "%.2f", spread)) V）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("并联接入前建议将两块电池电压充至接近（压差 < 1.0V），避免瞬间环流。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
            }
            Spacer()
        }
        .padding(14)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - MOS Status Card (Single Pack)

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

    // MARK: - 24S Cell Voltages

    private func cellVoltagesCard(packID: String, title: String, snap: BatterySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            cellVoltagesInline(packID: packID, title: title, snap: snap)
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func cellVoltagesInline(packID: String, title: String? = nil, snap: BatterySnapshot) -> some View {
        let minV = snap.minCellVoltage ?? 0
        let maxV = snap.maxCellVoltage ?? 0
        let diffMv = snap.cellDiffMillivolts ?? 0
        let isExpanded = expandedCellPackIDs.contains(packID)

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isExpanded {
                        expandedCellPackIDs.remove(packID)
                    } else {
                        expandedCellPackIDs.insert(packID)
                    }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title ?? "单体电芯（\(snap.cellVoltages.count)串）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("最高 \(String(format: "%.3f", maxV))V · 最低 \(String(format: "%.3f", minV))V · 压差 \(diffMv)mV")
                            .font(.caption2)
                            .foregroundStyle(diffMv > 50 ? .orange : .secondary)
                    }
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if isExpanded {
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
    }

    // MARK: - Pending / Empty Guide & Widget Help

    private var boundDevicesPendingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已绑定电池（正在自动连接）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            ForEach(bleManager.settings.boundDevices) { bound in
                pendingPackRow(bound: bound)
            }
        }
    }

    private var emptyGuideCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("首次使用步骤（支持双电池合并）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)

            Text("1. 靠近电动车（约 5 米内），点下方「扫描添加电池」，依次点选您的两块电池（如 YD580608A8 和 YD57291C53）。\n2. 两块电池会同时保持连接并自动合并总电量、总容量与电流，断线后靠近会自动重连。\n3. 也可以先写入双电池演示数据，立刻检查桌面与锁屏小组件显示。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(4)

            HStack(spacing: 10) {
                Button {
                    showScannerSheet = true
                } label: {
                    Text("扫描添加电池")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.black)
                        .background(goldColor, in: RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                } label: {
                    Text("双电演示预览")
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
        let store = SharedBatteryStore.shared
        return HStack(spacing: 12) {
            Image(systemName: store.hasAnySharedChannel ? "apps.iphone" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(store.hasAnySharedChannel ? goldColor : .orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(store.hasAnySharedChannel ? "桌面 / 锁屏小组件同步就绪" : "小组件共享通道未就绪")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(store.hasAnySharedChannel
                     ? "当前通道：\(store.sharedChannelSummary)。长按主屏幕或锁屏添加「JTM黄金锂电」即可实时显示合并电量。"
                     : "当前签名未授予 App Group 或共享 Keychain，小组件无法读取数据。请点击右上角齿轮查看「共享通道诊断」，并建议使用 SideStore（保留扩展）重新安装。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                                    .fill(state == .connected ? Color.green : (state == .disconnected ? Color.gray : Color.yellow))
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
                    Text("支持连续点选添加多块电池（例如同时绑定 YD580608A8 和 YD57291C53），添加后点左上角「完成」即可查看合并电量。")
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
            .navigationTitle("绑定与管理蓝牙电池")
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
    @State private var editingAliasFor: BoundBatteryDevice?
    @State private var aliasDraft: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("电池组参数与小组件显示") {
                    TextField("显示名称", text: $displayName)
                    HStack {
                        Text("满电参考总续航 (km)")
                        Spacer()
                        TextField("120", text: $fullRangeText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                    Button("保存设置并刷新小组件") {
                        let range = Double(fullRangeText) ?? 65.0
                        bleManager.updateSettings(displayName: displayName, fullRangeKm: range)
                    }
                }

                Section("已绑定电池（\(bleManager.settings.boundDevices.count) 块）") {
                    if bleManager.settings.boundDevices.isEmpty {
                        Text("尚未绑定任何电池")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bleManager.settings.boundDevices) { bound in
                            let state = bleManager.connectionState(for: bound.id)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(bound.displayLabel)
                                        .font(.body.weight(.medium))
                                    Spacer()
                                    Text(state.displayText)
                                        .font(.caption)
                                        .foregroundStyle(state == .connected ? .green : .secondary)
                                }
                                if bound.alias != nil {
                                    Text("蓝牙原名：\(bound.name)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                HStack(spacing: 16) {
                                    Button("重命名") {
                                        editingAliasFor = bound
                                        aliasDraft = bound.alias ?? bound.name
                                    }
                                    .font(.caption)
                                    .buttonStyle(.borderless)

                                    if state == .connected {
                                        Button("断开") {
                                            bleManager.disconnectDevice(idString: bound.id)
                                        }
                                        .font(.caption)
                                        .buttonStyle(.borderless)
                                    } else {
                                        Button("立即重连") {
                                            bleManager.reconnectDevice(idString: bound.id)
                                        }
                                        .font(.caption)
                                        .buttonStyle(.borderless)
                                    }

                                    Spacer()

                                    Button("解绑", role: .destructive) {
                                        bleManager.unbindDevice(idString: bound.id)
                                    }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                                }
                            }
                            .padding(.vertical, 2)
                        }

                        Button("一键重连全部电池") {
                            bleManager.connectAllBoundDevices(reason: "设置页手动重连")
                        }
                        Button("断开全部连接", role: .destructive) {
                            bleManager.disconnectAll()
                        }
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

                Section("小组件共享通道诊断（侧载排查）") {
                    let store = SharedBatteryStore.shared
                    LabeledContent("总状态", value: store.sharedChannelSummary)
                    LabeledContent("App Group", value: store.isUsingSharedContainer ? "正常" : "不可用")
                    Text("Group ID: \(store.activeAppGroupID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    LabeledContent("Keychain 共享", value: store.isUsingSharedKeychain ? "正常" : "不可用 (\(store.keychainProbeStatus))")
                    if let kcGroup = store.activeKeychainGroup {
                        Text("KC Group: \(kcGroup)")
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

                    ForEach(Array(bleManager.debugLogs.prefix(40).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("嘉佰达协议 Hex 通信日志")
                } footer: {
                    Text("包含多电池连接状态、自动重连记录、蓝牙 Service/Characteristic UUID 与原始数据帧。")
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
            .alert("重命名电池", isPresented: Binding(
                get: { editingAliasFor != nil },
                set: { if !$0 { editingAliasFor = nil } }
            )) {
                TextField("例如：电池1 / 主电", text: $aliasDraft)
                Button("保存") {
                    if let target = editingAliasFor {
                        bleManager.renameDevice(idString: target.id, alias: aliasDraft)
                    }
                    editingAliasFor = nil
                }
                Button("取消", role: .cancel) {
                    editingAliasFor = nil
                }
            } message: {
                Text("为 \(editingAliasFor?.name ?? "") 设置简短别名，方便在桌面小组件区分两块电池。")
            }
        }
    }
}
