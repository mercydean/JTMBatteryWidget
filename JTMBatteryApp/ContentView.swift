import Charts
import SwiftUI
import UIKit

// MARK: - Apple Health iOS 26/27 Native Design Primitives

/// iOS 26/27 原生 Liquid Glass 交互胶囊（低版本自动降级为系统 .ultraThinMaterial）
struct AdaptiveGlassCapsuleModifier: ViewModifier {
    var interactive: Bool = true

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                content.glassEffect(.regular, in: .capsule)
            }
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
        #else
        content.background(.ultraThinMaterial, in: Capsule())
        #endif
    }
}

extension View {
    func adaptiveGlassCapsule(interactive: Bool = true) -> some View {
        modifier(AdaptiveGlassCapsuleModifier(interactive: interactive))
    }
}

/// 苹果健康（Health）顶部柔和氛围光晕背景（完美复刻 iOS 26/27 健康「摘要」顶部渐变）
struct AppleHealthAuroraBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            LinearGradient(
                stops: colorScheme == .dark
                    ? [
                        .init(color: Color(red: 0.06, green: 0.25, blue: 0.24).opacity(0.85), location: 0.0),
                        .init(color: Color(red: 0.11, green: 0.14, blue: 0.34).opacity(0.60), location: 0.16),
                        .init(color: Color.black.opacity(0.0), location: 0.42)
                    ]
                    : [
                        .init(color: Color(red: 0.72, green: 0.93, blue: 0.90).opacity(0.55), location: 0.0),
                        .init(color: Color(red: 0.80, green: 0.86, blue: 0.98).opacity(0.35), location: 0.16),
                        .init(color: Color(.systemGroupedBackground).opacity(0.0), location: 0.40)
                    ],
                startPoint: .topLeading,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

/// 苹果健康标准全宽分组卡片
struct AppleHealthCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .shadow(
                color: colorScheme == .light ? Color.black.opacity(0.04) : .clear,
                radius: 8,
                x: 0,
                y: 2
            )
    }
}

/// 苹果健康卡片顶栏（彩色图标 + 分类标题 + 右侧时间 + 箭头）
struct AppleHealthCardHeader: View {
    let icon: String
    let title: String
    let tint: Color
    var trailingText: String? = nil
    var showChevron: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Spacer()
            if let trailingText {
                Text(trailingText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// 苹果电池风格微型环形进度环
struct MiniBatteryRing: View {
    let soc: Double
    let tint: Color
    var size: CGFloat = 44
    var lineWidth: CGFloat = 5

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(100, soc))) / 100.0)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(soc.rounded()))")
                .font(.system(size: size * 0.30, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .frame(width: size, height: size)
    }
}

/// 苹果健身风格同心电量环（用于「摘要」总电量主卡右侧，视觉对齐苹果健康「健身记录」）
struct ConcentricBatteryRings: View {
    let outerProgress: Double
    let outerColor: Color
    let innerProgress: Double
    let innerColor: Color
    let centerProgress: Double?
    let centerColor: Color

    var body: some View {
        ZStack {
            ringLayer(progress: outerProgress, color: outerColor, diameter: 74, lineWidth: 9)
            ringLayer(progress: innerProgress, color: innerColor, diameter: 52, lineWidth: 9)
            if let centerProgress {
                ringLayer(progress: centerProgress, color: centerColor, diameter: 30, lineWidth: 8)
            }
        }
        .frame(width: 78, height: 78)
    }

    private func ringLayer(progress: Double, color: Color, diameter: CGFloat, lineWidth: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.20), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(max(0.03, min(1.0, progress / 100.0))))
                .stroke(color.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.smooth(duration: 0.45), value: progress)
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Root TabView (iOS 26/27 Floating Liquid Glass Tab Bar)

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            SummaryTabView(selectedTab: $selectedTab)
                .tabItem {
                    Label("摘要", systemImage: "bolt.batteryblock.fill")
                }
                .tag(0)

            RideTabView()
                .tabItem {
                    Label("骑行", systemImage: "figure.outdoor.cycle")
                }
                .tag(1)

            BatteriesTabView()
                .tabItem {
                    Label("浏览", systemImage: "square.grid.2x2.fill")
                }
                .tag(2)
        }
    }
}

// MARK: - Tab 1: 摘要 (1:1 Apple Health iOS 26/27 Summary)

struct SummaryTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @Binding var selectedTab: Int

    @State private var showScannerSheet = false

    var body: some View {
        NavigationStack {
            ZStack {
                AppleHealthAuroraBackdrop()

                ScrollView {
                    VStack(spacing: 16) {
                        quickActionsSection

                        if let state = bleManager.multiState, let merged = state.mergedSnapshot {
                            let alerts = state.labeledProtectionAlerts
                            if !alerts.isEmpty {
                                calloutCard(
                                    icon: "exclamationmark.triangle.fill",
                                    title: "保护板触发告警",
                                    message: alerts.joined(separator: "、"),
                                    tint: .red
                                )
                            }

                            if let spread = state.packVoltageSpread, spread >= 1.5 {
                                calloutCard(
                                    icon: "bolt.trianglebadge.exclamationmark.fill",
                                    title: String(format: "电池组压差 %.2f V", spread),
                                    message: "并联接入前建议将各电池电压充至接近（压差 < 1.0V），避免瞬间环流。",
                                    tint: .orange
                                )
                            }

                            pinnedHealthCardsSection(state: state, merged: merged)
                        } else {
                            if !bleManager.settings.boundDevices.isEmpty {
                                connectingBoundCard
                            }
                            onboardingCard
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("摘要")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("添加电池")
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
        }
    }

    // MARK: - 快速操作 (Apple Health "快速记录" Dual Pills)

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("快速操作")
                    .font(.title3.bold())
                Spacer()
                Button("同步") {
                    bleManager.requestImmediateSync()
                }
                .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 2)

            HStack(spacing: 12) {
                Button {
                    if bleManager.settings.boundDevices.isEmpty {
                        showScannerSheet = true
                    } else {
                        bleManager.requestImmediateSync()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: bleManager.connectionState.isConnected ? "antenna.radiowaves.left.and.right" : "dot.radiowaves.left.and.right")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(statusDotColor)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(bleManager.settings.boundDevices.isEmpty ? "添加电池" : "蓝牙连接")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(shortConnectionLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .background(
                        Color(.secondarySystemGroupedBackground).opacity(0.86),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    if bleManager.multiState != nil {
                        if liveActivity.isRunning {
                            bleManager.stopLiveActivityManually()
                        } else {
                            bleManager.startLiveActivityManually()
                        }
                    } else {
                        selectedTab = 1
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: liveActivity.isRunning ? "platter.filled.top.iphone" : "platter.top.iphone")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(liveActivity.isRunning ? Color.indigo : Color.teal)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("灵动岛")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(liveActivity.isRunning ? "实时运行中" : "点击开启")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .background(
                        Color(.secondarySystemGroupedBackground).opacity(0.86),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var shortConnectionLabel: String {
        switch bleManager.connectionState {
        case .connected(let t): return t
        case .connecting: return "靠近自动连"
        case .scanning: return "扫描中..."
        case .disconnected: return "未绑定"
        case .bluetoothUnavailable: return "蓝牙未就绪"
        }
    }

    private var statusDotColor: Color {
        switch bleManager.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .orange
        case .disconnected: return Color(.systemGray3)
        case .bluetoothUnavailable: return .red
        }
    }

    // MARK: - 置顶 (Full-Width Apple Health Cards with Right-Side Inline Visuals)

    private func pinnedHealthCardsSection(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("置顶")
                    .font(.title3.bold())
                Spacer()
                Button("管理") {
                    selectedTab = 2
                }
                .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 2)

            // 1. 总电量与双电池同心环（复刻苹果健康「健身记录」全宽三指标 + 同心环）
            batteryFitnessRingsCard(state: state, merged: merged)

            // 2. 预计续航 + 垂直胶囊柱状图（复刻苹果健康「心率变异性」右侧垂直胶囊图）
            rangeCapsulesCard(state: state, merged: merged)

            // 3. 功率与电压 + 极简圆点折线（复刻苹果健康「体重」右侧折线点图）
            powerAndVoltageCard(state: state, merged: merged)

            // 4. 电池健康与温度 + 底部微型电芯均衡柱（复刻苹果健康「步数」右侧柱状图）
            batteryHealthCard(state: state, merged: merged)

            // 5. 骑行能耗速览
            rideSummaryShortcutCard(state: state)
        }
    }

    private func batteryFitnessRingsCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let preciseSOC = state.displayPreciseSOC
        let rangeKm = state.autoEstimatedRangeKm
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let nomWh = state.fuelGauge?.nominalWh ?? merged.estimatedNominalWh
        let timeText = merged.updatedAt.formatted(.dateTime.hour().minute())

        let outerVal = state.packs.first?.snapshot.displayPreciseSOC ?? preciseSOC
        let innerVal = state.packs.count >= 2
            ? state.packs[1].snapshot.displayPreciseSOC
            : (nomWh > 0 ? (remWh / nomWh * 100.0) : preciseSOC)
        let centerVal: Double? = state.packs.count >= 2 ? preciseSOC : nil

        return Button {
            selectedTab = 2
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 14) {
                    AppleHealthCardHeader(
                        icon: merged.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100",
                        title: state.isMultiPack ? "\(bleManager.settings.displayName)（\(state.packs.count)块合并）" : bleManager.settings.displayName,
                        tint: merged.accentColor,
                        trailingText: timeText,
                        showChevron: true
                    )

                    HStack(alignment: .center, spacing: 12) {
                        HStack(alignment: .bottom, spacing: 14) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("总电量")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(merged.accentColor)
                                HStack(alignment: .firstTextBaseline, spacing: 1) {
                                    Text(String(format: "%.1f", preciseSOC))
                                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(.primary)
                                        .contentTransition(.numericText())
                                    Text("%")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("剩余能量")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.cyan)
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text("\(Int(remWh.rounded()))")
                                        .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Text("Wh")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("容量")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text(String(format: "%.1f", merged.remainingAh))
                                        .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Text("Ah")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        ConcentricBatteryRings(
                            outerProgress: outerVal,
                            outerColor: merged.accentColor,
                            innerProgress: innerVal,
                            innerColor: .cyan,
                            centerProgress: centerVal,
                            centerColor: .orange
                        )
                    }

                    if state.packs.count >= 2 {
                        Divider()
                        HStack(spacing: 10) {
                            ForEach(Array(state.packs.enumerated()), id: \.element.id) { idx, pack in
                                let online = pack.snapshot.isDemoData || bleManager.connectionState(for: pack.id) == .connected
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(online ? (idx == 0 ? Color.green : Color.cyan) : Color.orange)
                                        .frame(width: 7, height: 7)
                                    Text(pack.compactLabel)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(String(format: "%.1f%%", pack.snapshot.displayPreciseSOC))
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Text(String(format: "%.1fV", pack.snapshot.voltage))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                if idx == 0 && state.packs.count >= 2 {
                                    Spacer(minLength: 4)
                                }
                            }
                        }
                    } else if merged.isDemoData {
                        Text("当前展示演示数据 · 预计续航 \(rangeKm) km")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func rangeCapsulesCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let scenarios = rideTelemetry.efficiencyProfile.scenarioRanges(remainingWh: remWh)
        let rangeKm = state.autoEstimatedRangeKm
        let rate = state.fuelGauge?.effectiveWhPerKm ?? rideTelemetry.efficiencyProfile.ewmaWhPerKm
        let maxKm = max(1, scenarios.map { $0.rangeKm }.max() ?? rangeKm)

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "road.lanes",
                        title: "预计续航",
                        tint: .cyan,
                        trailingText: String(format: "%.1f Wh/km", rate),
                        showChevron: true
                    )

                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rideTelemetry.efficiencyProfile.isCalibrated ? "自学习估算" : "物理模型估算")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(rangeKm)")
                                    .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("公里")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        // 苹果健康「心率变异性」风格垂直胶囊迷你柱图（低/中/高速续航对比）
                        HStack(alignment: .bottom, spacing: 7) {
                            ForEach(Array(scenarios.enumerated()), id: \.element.id) { idx, item in
                                let ratio = CGFloat(item.rangeKm) / CGFloat(maxKm)
                                let barHeight = max(14, 44 * ratio)
                                VStack(spacing: 4) {
                                    ZStack(alignment: .top) {
                                        Capsule()
                                            .fill(idx == 1 ? Color.cyan.opacity(0.32) : Color(.tertiarySystemFill))
                                            .frame(width: 9, height: barHeight)
                                        Circle()
                                            .fill(idx == 1 ? Color.cyan : Color.secondary.opacity(0.65))
                                            .frame(width: 7, height: 7)
                                            .padding(.top, 1)
                                    }
                                    Text(idx == 0 ? "低" : (idx == 1 ? "中" : "高"))
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func powerAndVoltageCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let powerW = Int(abs(merged.powerWatts).rounded())
        let isCharging = merged.chargeState == .charging

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 10) {
                AppleHealthCardHeader(
                    icon: isCharging ? "bolt.fill" : "waveform.path.ecg",
                    title: isCharging ? "充电功率" : "实时功率与电压",
                    tint: .blue,
                    trailingText: String(format: "%.2f V", merged.voltage)
                )

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "电流 %+.2f A · %@", merged.current, merged.chargeState.displayText))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(powerW)")
                                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("瓦")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    // 苹果健康「体重」风格极简圆点连线指示器
                    HStack(spacing: 0) {
                        Circle()
                            .stroke(Color.secondary.opacity(0.45), lineWidth: 2)
                            .frame(width: 9, height: 9)
                        Rectangle()
                            .fill(Color.blue.opacity(0.55))
                            .frame(width: 42, height: 2)
                        Circle()
                            .fill(Color.blue)
                            .frame(width: 10, height: 10)
                    }
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private func batteryHealthCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let tempStr = merged.maxTemperature.map { String(format: "%.1f", $0) } ?? "--"
        let cellCount = merged.cellCount > 0 ? merged.cellCount : 24
        let sampleCells = state.packs.first?.snapshot.cellVoltages ?? []

        return Button {
            selectedTab = 2
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "thermometer.medium",
                        title: "温度与循环健康",
                        tint: (merged.maxTemperature ?? 25) > 45 ? .red : .orange,
                        trailingText: "循环 \(merged.cycleCount) 次",
                        showChevron: true
                    )

                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(cellCount) 串电池组 · 最高温度")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(tempStr)
                                    .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("°C")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        // 苹果健康「步数」风格底部微型电芯柱图
                        HStack(alignment: .bottom, spacing: 4) {
                            let heights: [CGFloat] = sampleCells.isEmpty
                                ? [22, 26, 24, 28, 25, 29, 27]
                                : sampleCells.prefix(7).map { v in
                                    let norm = max(0.2, min(1.0, (v - 2.8) / 0.85))
                                    return 12 + 24 * CGFloat(norm)
                                }
                            ForEach(Array(heights.enumerated()), id: \.offset) { idx, h in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(idx == heights.count - 1 ? Color.orange : Color(.tertiarySystemFill))
                                    .frame(width: 7, height: h)
                            }
                        }
                        .padding(.bottom, 4)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func rideSummaryShortcutCard(state: MultiBatteryState) -> some View {
        let trip = state.isDemoData ? state.fuelGauge?.activeTrip : (rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first)
        let isLive = state.isDemoData || (rideTelemetry.activeTrip != nil)

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "figure.outdoor.cycle",
                        title: isLive ? "本次骑行统计" : "最近骑行",
                        tint: .teal,
                        trailingText: trip != nil ? RideTripRecord.formatDuration(max(trip!.movingSeconds, trip!.totalSeconds)) : "点击开启 GPS",
                        showChevron: true
                    )

                    if let trip {
                        HStack(alignment: .lastTextBaseline, spacing: 16) {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(String(format: "%.2f", trip.distanceKm))
                                    .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("公里")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "耗电 %.1f Wh · %.1f Wh/km", trip.netConsumedWh, trip.whPerKm ?? 0))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("骑行自动以 1Hz 软件电量计叠加 GPS 统计各速度段耗时与真实续航。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Callout / Connecting / Onboarding Cards

    private func calloutCard(icon: String, title: String, message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var connectingBoundCard: some View {
        AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "antenna.radiowaves.left.and.right",
                    title: "已绑定电池自动连接中",
                    tint: .blue
                )
                ForEach(bleManager.settings.boundDevices) { bound in
                    let st = bleManager.connectionState(for: bound.id)
                    HStack {
                        Text(bound.displayLabel)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(st.displayText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var onboardingCard: some View {
        AppleHealthCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "bolt.batteryblock.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("连接您的智能电池")
                            .font(.headline)
                        Text("兼容嘉佰达 JBD、达锂 Daly、极空 JK 等多种锂电保护板，支持多电池合并电量与 GPS 自学习续航")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Text("扫描添加电池")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)

                    Button {
                        bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                    } label: {
                        Text("双电演示")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
            }
        }
    }
}
