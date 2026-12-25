import Charts
import SwiftUI
import UIKit

// MARK: - Apple Health / iOS 26-27 Native Design Primitives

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

/// 苹果健康（Health）标准分组卡片：自动适配浅色白卡与深色 OLED 层级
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

/// 苹果健康卡片标准顶栏（彩色图标 + 分类标题 + 右侧时间/提示 + 可选右箭头）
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
                    .font(.caption)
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
                    Label("电池", systemImage: "battery.100")
                }
                .tag(2)
        }
    }
}

// MARK: - Tab 1: 摘要 (Apple Health Summary)

struct SummaryTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @Binding var selectedTab: Int

    @State private var showScannerSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusStrip

                    if let state = bleManager.multiState, let merged = state.mergedSnapshot {
                        heroPowerCard(state: state, merged: merged)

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
                                title: String(format: "双电池压差 %.2f V", spread),
                                message: "并联接入前建议将两块电池电压充至接近（压差 < 1.0V），避免瞬间环流。",
                                tint: .orange
                            )
                        }

                        highlightsSection(state: state, merged: merged)
                        rangeForecastSection(state: state, merged: merged)
                        rideSummaryShortcutCard(state: state)
                    } else {
                        if !bleManager.settings.boundDevices.isEmpty {
                            connectingBoundCard
                        }
                        onboardingCard
                    }

                    if !SharedBatteryStore.shared.hasAnySharedChannel {
                        calloutCard(
                            icon: "exclamationmark.circle.fill",
                            title: "小组件共享通道未就绪",
                            message: "当前签名未授予 App Group 或共享 Keychain。请前往「电池 → 小组件与共享容器」查看诊断。",
                            tint: .orange
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("摘要")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if !bleManager.settings.boundDevices.isEmpty {
                            Button {
                                bleManager.requestImmediateSync()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityLabel("立即同步")
                        }
                        Button {
                            showScannerSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("添加电池")
                    }
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
        }
    }

    // MARK: - Status Strip (Liquid Glass Pill)

    private var statusStrip: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(bleManager.connectionState.statusText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .adaptiveGlassCapsule(interactive: false)

            Spacer()

            if rideTelemetry.isTrackingGPS {
                Button {
                    selectedTab = 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "location.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Text(String(format: "%.1f km/h", rideTelemetry.currentSpeedKmh))
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .adaptiveGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
            } else if bleManager.multiState != nil {
                Button {
                    if liveActivity.isRunning {
                        bleManager.stopLiveActivityManually()
                    } else {
                        bleManager.startLiveActivityManually()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: liveActivity.isRunning ? "platter.filled.top.iphone" : "platter.top.iphone")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(liveActivity.isRunning ? Color.indigo : Color.secondary)
                        Text(liveActivity.isRunning ? "灵动岛运行中" : "开启灵动岛")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .adaptiveGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
            } else if let err = bleManager.lastErrorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: bleManager.connectionState)
    }

    private var statusDotColor: Color {
        switch bleManager.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .orange
        case .disconnected: return Color(.systemGray3)
        case .bluetoothUnavailable: return .red
        }
    }

    // MARK: - Hero Battery Summary Card

    private func heroPowerCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let preciseSOC = state.displayPreciseSOC
        let accent = merged.accentColor
        let fg = state.fuelGauge
        let rangeKm = state.autoEstimatedRangeKm
        let remWh = fg?.remainingWh ?? merged.estimatedRemainingWh
        let nomWh = fg?.nominalWh ?? merged.estimatedNominalWh

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 14) {
                AppleHealthCardHeader(
                    icon: merged.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100",
                    title: state.isMultiPack ? "\(state.packs.count) 块电池合并电量" : bleManager.settings.displayName,
                    tint: accent,
                    trailingText: merged.updatedAt.formatted(.dateTime.hour().minute())
                )

                HStack(alignment: .lastTextBaseline) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(format: "%.1f", preciseSOC))
                            .font(.system(size: 46, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                        Text("%")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("约")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(rangeKm)")
                                .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("km")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text("\(Int(remWh.rounded())) / \(Int(nomWh.rounded())) Wh")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                // 苹果原生电池条
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(.tertiarySystemFill))
                        Capsule()
                            .fill(accent.gradient)
                            .frame(width: max(12, geo.size.width * CGFloat(max(0, min(100, preciseSOC))) / 100.0))
                            .animation(.smooth(duration: 0.4), value: preciseSOC)
                    }
                }
                .frame(height: 12)

                // 状态与能耗角标行
                HStack(spacing: 8) {
                    Label(merged.chargeState.displayText, systemImage: merged.chargeState.symbolName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(accent.opacity(0.14), in: Capsule())

                    if let fg {
                        Text(String(format: "%.1f Wh/km", fg.effectiveWhPerKm))
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if merged.isDemoData {
                        Text("演示")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }

                    Spacer()

                    if let mins = fg?.estimatedRemainingMinutes, fg?.isRiding == true {
                        Text("可骑 ≈\(mins)分")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                // 多电池并排健康子卡
                if state.packs.count >= 2 {
                    Divider()
                    HStack(spacing: 10) {
                        ForEach(state.packs) { pack in
                            NavigationLink {
                                PackDetailView(packID: pack.id)
                            } label: {
                                packMiniTile(pack: pack)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func packMiniTile(pack: BatteryPackRecord) -> some View {
        let liveState = bleManager.connectionState(for: pack.id)
        let isOnline = pack.snapshot.isDemoData || liveState == .connected

        return HStack(spacing: 10) {
            MiniBatteryRing(
                soc: pack.snapshot.displayPreciseSOC,
                tint: pack.snapshot.accentColor,
                size: 40,
                lineWidth: 4.5
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isOnline ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(pack.compactLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text(String(format: "%.1fV · %+.1fA", pack.snapshot.voltage, pack.snapshot.current))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Highlights Section (Apple Health "要点")

    private func highlightsSection(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let spreadText = state.packVoltageSpread.map { String(format: "压差 %.2fV", $0) } ?? "\(merged.cellCount > 0 ? merged.cellCount : 24)串"

        return VStack(alignment: .leading, spacing: 10) {
            Text("要点")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            LazyVGrid(columns: columns, spacing: 12) {
                healthMetricCard(
                    icon: "bolt.circle.fill",
                    title: state.isMultiPack ? "合并功率" : "实时功率",
                    tint: .blue,
                    value: String(format: "%.0f", abs(merged.powerWatts)),
                    unit: "W",
                    footnote: String(format: "%+.2f A", merged.current)
                )
                healthMetricCard(
                    icon: "battery.100",
                    title: "剩余能量",
                    tint: .green,
                    value: String(format: "%.0f", remWh),
                    unit: "Wh",
                    footnote: String(format: "%.2f / %.0f Ah", merged.remainingAh, merged.nominalAh)
                )
                healthMetricCard(
                    icon: "waveform.path.ecg",
                    title: state.isMultiPack ? "平均电压" : "总电压",
                    tint: .orange,
                    value: String(format: "%.2f", merged.voltage),
                    unit: "V",
                    footnote: spreadText
                )
                healthMetricCard(
                    icon: "thermometer.medium",
                    title: state.isMultiPack ? "最高温度" : "电池温度",
                    tint: (merged.maxTemperature ?? 25) > 45 ? .red : .indigo,
                    value: merged.maxTemperature.map { String(format: "%.1f", $0) } ?? "--",
                    unit: "°C",
                    footnote: "循环 \(merged.cycleCount) 次"
                )
            }
        }
    }

    private func healthMetricCard(
        icon: String,
        title: String,
        tint: Color,
        value: String,
        unit: String,
        footnote: String
    ) -> some View {
        AppleHealthCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value)
                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                    Text(unit)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Text(footnote)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Range Forecast Section (Native SwiftUI Charts)

    private func rangeForecastSection(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let nomWh = state.fuelGauge?.nominalWh ?? merged.estimatedNominalWh
        let scenarios = rideTelemetry.efficiencyProfile.scenarioRanges(remainingWh: remWh)
        let fullKm = state.fuelGauge?.learnedFullRangeKm ?? rideTelemetry.efficiencyProfile.estimatedFullRangeKm(nominalWh: nomWh)

        return VStack(alignment: .leading, spacing: 10) {
            Text("续航预测")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            AppleHealthCard {
                VStack(alignment: .leading, spacing: 14) {
                    AppleHealthCardHeader(
                        icon: "road.lanes",
                        title: "按车速推算剩余续航",
                        tint: .blue,
                        trailingText: "满电 ≈ \(fullKm) km"
                    )

                    Chart(scenarios) { item in
                        BarMark(
                            x: .value("续航", item.rangeKm),
                            y: .value("工况", item.band.title)
                        )
                        .foregroundStyle(scenarioColor(item.band).gradient)
                        .cornerRadius(6)
                        .annotation(position: .trailing, alignment: .leading, spacing: 6) {
                            Text("\(item.rangeKm) km")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.primary)
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks { value in
                            AxisValueLabel {
                                if let title = value.as(String.self) {
                                    Text(title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                    .frame(height: 126)

                    HStack {
                        Text(state.fuelGauge?.calibrationLabel ?? rideTelemetry.efficiencyProfile.calibrationLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !rideTelemetry.hasLocationPermission {
                            Button("开启 GPS 自动校准") {
                                rideTelemetry.requestLocationPermission()
                            }
                            .font(.caption2.weight(.semibold))
                        }
                    }
                }
            }
        }
    }

    private func scenarioColor(_ band: SpeedBand) -> Color {
        switch band {
        case .low: return .green
        case .medium: return .blue
        case .high: return .orange
        default: return .indigo
        }
    }

    // MARK: - Ride Summary Shortcut Card

    private func rideSummaryShortcutCard(state: MultiBatteryState) -> some View {
        let trip = state.isDemoData ? state.fuelGauge?.activeTrip : (rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first)
        let isLive = state.isDemoData || (rideTelemetry.activeTrip != nil)

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 12) {
                    AppleHealthCardHeader(
                        icon: "figure.outdoor.cycle",
                        title: isLive ? "本次骑行能耗" : "最近一次骑行",
                        tint: .teal,
                        trailingText: trip != nil ? "查看分速图表" : "前往开启 GPS",
                        showChevron: true
                    )

                    if let trip {
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("里程")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(String(format: "%.2f km", trip.distanceKm))
                                    .font(.headline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                            }
                            Divider().frame(height: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("耗电")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(String(format: "%.1f Wh", trip.netConsumedWh))
                                    .font(.headline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                            }
                            Divider().frame(height: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("平均能耗")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(trip.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "--")
                                    .font(.headline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.teal)
                            }
                            Spacer(minLength: 0)
                        }
                    } else {
                        Text("骑行时自动按 1Hz 采集电流电压并结合 GPS 统计各速度区间耗时与真实续航。")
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
        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
                        Text("连接您的锂电池")
                            .font(.headline)
                        Text("支持双电池并发无感连接、1Hz 软件电量计与 GPS 自学习续航")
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
