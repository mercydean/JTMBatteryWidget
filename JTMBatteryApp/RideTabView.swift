import Charts
import SwiftUI

/// Tab 2: 骑行与能耗分析（Apple Health / Fitness 风格 + 原生 SwiftUI Charts）
struct RideTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    enum BandChartMetric: String, CaseIterable, Identifiable {
        case duration = "耗时"
        case energy = "耗电"
        case distance = "里程"
        var id: String { rawValue }
    }

    @State private var selectedMetric: BandChartMetric = .duration

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    liveRideCard
                    speedBandChartSection
                    calibrationSummaryCard
                    recentTripsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("骑行")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !rideTelemetry.hasLocationPermission {
                        Button("开启 GPS") {
                            rideTelemetry.requestLocationPermission()
                        }
                    } else if rideTelemetry.activeTrip != nil {
                        Button("结束行程") {
                            rideTelemetry.endCurrentTrip()
                        }
                        .tint(.orange)
                    } else {
                        Button("开始记录") {
                            rideTelemetry.startTripManually()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Current / Last Ride Live Card

    private var displayedTrip: RideTripRecord? {
        if bleManager.multiState?.isDemoData == true {
            return bleManager.multiState?.fuelGauge?.activeTrip
        }
        return rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first
    }

    private var isShowingLiveTrip: Bool {
        bleManager.multiState?.isDemoData == true || rideTelemetry.activeTrip != nil
    }

    private var liveRideCard: some View {
        let fg = bleManager.multiState?.fuelGauge
        let speed = (bleManager.multiState?.isDemoData == true) ? (fg?.currentSpeedKmh ?? 0) : rideTelemetry.currentSpeedKmh

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 14) {
                AppleHealthCardHeader(
                    icon: "speedometer",
                    title: isShowingLiveTrip ? "实时骑行仪表" : "骑行待命",
                    tint: .teal,
                    trailingText: rideTelemetry.isTrackingGPS
                        ? (rideTelemetry.gpsAccuracyMeters.map { String(format: "GPS ±%.0fm", $0) } ?? "GPS 追踪中")
                        : (rideTelemetry.hasLocationPermission ? "骑行自动启动" : "未授权定位")
                )

                HStack(alignment: .lastTextBaseline) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(String(format: "%.1f", speed))
                            .font(.system(size: 46, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                        Text("km/h")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let mins = fg?.estimatedRemainingMinutes, isShowingLiveTrip {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("按当前功率可骑")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("约 \(mins) 分钟")
                                .font(.headline.weight(.bold).monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                    } else if !rideTelemetry.hasLocationPermission {
                        Button("授权 GPS") {
                            rideTelemetry.requestLocationPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                }

                if let trip = displayedTrip {
                    Divider()

                    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                        tripStat(label: "行驶里程", value: String(format: "%.2f km", trip.distanceKm))
                        tripStat(label: "骑行时长", value: RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))
                        tripStat(label: "均速 / 极速", value: String(format: "%.1f / %.0f", trip.avgSpeedKmh, trip.maxSpeedKmh))
                        tripStat(label: "实耗能量", value: String(format: "%.1f Wh", trip.netConsumedWh))
                        tripStat(label: "耗电 Ah / %", value: String(format: "%.2fAh · %.1f%%", trip.consumedAh, trip.socUsed))
                        tripStat(label: "平均能耗", value: trip.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "--")
                    }
                } else {
                    Text("拧电门开始骑行后，将自动以 1Hz 软件电量计叠加 GPS 车速统计里程与能耗；停车 2 分钟后自动休眠 GPS 省电。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func tripStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: - Speed Band Interactive Chart (Apple Health Style)

    private var speedBandChartSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("速度区间分析")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            AppleHealthCard {
                VStack(alignment: .leading, spacing: 14) {
                    AppleHealthCardHeader(
                        icon: "chart.bar.fill",
                        title: "各速度段耗时与耗电",
                        tint: .blue,
                        trailingText: displayedTrip != nil ? (isShowingLiveTrip ? "本次行程" : "上次行程") : nil
                    )

                    Picker("图表维度", selection: $selectedMetric) {
                        ForEach(BandChartMetric.allCases) { metric in
                            Text(metric.rawValue).tag(metric)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let trip = displayedTrip {
                        SpeedBandBarChartView(trip: trip, metric: selectedMetric)
                        Divider()
                        SpeedBandBreakdownRows(trip: trip)
                    } else {
                        Text("暂无速度区间数据。骑行一段距离后，这里会展示 0-5 / 5-25 / 25-45 / 45-65 / 65+ km/h 各跑了多久、用了多少 Wh。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                }
            }
        }
    }

    // MARK: - Self-Learning Calibration Card

    private var calibrationSummaryCard: some View {
        let profile = rideTelemetry.efficiencyProfile
        let nomWh = bleManager.multiState?.fuelGauge?.nominalWh ?? bleManager.multiState?.mergedSnapshot?.estimatedNominalWh ?? 3072.0

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "brain.head.profile",
                    title: "自学习续航模型",
                    tint: .indigo,
                    trailingText: profile.isCalibrated ? "已校准" : "待采样"
                )

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("综合实测能耗")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(String(format: "%.1f", profile.ewmaWhPerKm))
                                .font(.title2.weight(.bold).monospacedDigit())
                            Text("Wh/km")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider().frame(height: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动推算满电续航")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(profile.estimatedFullRangeKm(nominalWh: nomWh))")
                                .font(.title2.weight(.bold).monospacedDigit())
                            Text("km")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                Text("已采集有效骑行 \(String(format: "%.2f", profile.totalTrackedKm)) km · 仅在全部已绑定电池在线且真实放电时更新，坐汽车或地铁自动过滤。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Recent Trips History

    private var recentTripsSection: some View {
        let trips = rideTelemetry.efficiencyProfile.recentTrips
        return VStack(alignment: .leading, spacing: 10) {
            Text("近期行程")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            if trips.isEmpty {
                AppleHealthCard {
                    Text("停车超过 5 分钟或开始充电时，已完成的骑行记录会自动归档到这里（最多保留 20 条）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                AppleHealthCard {
                    VStack(spacing: 0) {
                        ForEach(Array(trips.enumerated()), id: \.element.id) { idx, trip in
                            NavigationLink {
                                TripDetailView(trip: trip)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "figure.outdoor.cycle")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.teal)
                                        .frame(width: 34, height: 34)
                                        .background(Color.teal.opacity(0.14), in: Circle())

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(String(format: "%.2f km", trip.distanceKm))
                                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(.primary)
                                            Text("· \(RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text("\(trip.startedAt.formatted(.dateTime.month().day().hour().minute())) · 耗电 \(String(format: "%.1f", trip.netConsumedWh)) Wh")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if let rate = trip.whPerKm {
                                        Text(String(format: "%.1f\nWh/km", rate))
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .multilineTextAlignment(.trailing)
                                            .foregroundStyle(.teal)
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)

                            if idx < trips.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Reusable Speed Band Chart & Rows

struct SpeedBandBarChartView: View {
    let trip: RideTripRecord
    let metric: RideTabView.BandChartMetric

    var body: some View {
        Chart(SpeedBand.allCases) { band in
            let st = trip.stats(for: band)
            let yValue: Double = {
                switch metric {
                case .duration: return st.durationSeconds / 60.0
                case .energy: return st.energyWh
                case .distance: return st.distanceKm
                }
            }()
            BarMark(
                x: .value("速度段", shortBandLabel(band)),
                y: .value(metric.rawValue, yValue)
            )
            .foregroundStyle(bandTint(band).gradient)
            .cornerRadius(6)
        }
        .chartYAxisLabel(position: .trailing) {
            Text(unitLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(height: 168)
    }

    private var unitLabel: String {
        switch metric {
        case .duration: return "分钟"
        case .energy: return "Wh"
        case .distance: return "km"
        }
    }

    private func shortBandLabel(_ band: SpeedBand) -> String {
        switch band {
        case .idle: return "0-5"
        case .low: return "5-25"
        case .medium: return "25-45"
        case .high: return "45-65"
        case .sprint: return "65+"
        }
    }

    private func bandTint(_ band: SpeedBand) -> Color {
        switch band {
        case .idle: return .gray
        case .low: return .green
        case .medium: return .blue
        case .high: return .orange
        case .sprint: return .red
        }
    }
}

struct SpeedBandBreakdownRows: View {
    let trip: RideTripRecord

    var body: some View {
        VStack(spacing: 10) {
            ForEach(SpeedBand.allCases) { band in
                let st = trip.stats(for: band)
                if st.durationSeconds >= 1 || st.distanceKm >= 0.01 || st.energyWh >= 0.2 {
                    HStack {
                        Circle()
                            .fill(bandTint(band))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(band.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(band.rangeText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("\(RideTripRecord.formatDuration(st.durationSeconds)) · \(String(format: "%.2f km", st.distanceKm))")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.primary)
                            let rateStr = st.whPerKm.map { String(format: " · %.1f Wh/km", $0) } ?? ""
                            Text(String(format: "%.1f Wh%@", st.energyWh, rateStr))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func bandTint(_ band: SpeedBand) -> Color {
        switch band {
        case .idle: return .gray
        case .low: return .green
        case .medium: return .blue
        case .high: return .orange
        case .sprint: return .red
        }
    }
}

// MARK: - Trip Detail View

struct TripDetailView: View {
    let trip: RideTripRecord
    @State private var selectedMetric: RideTabView.BandChartMetric = .energy

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                AppleHealthCard {
                    VStack(alignment: .leading, spacing: 12) {
                        AppleHealthCardHeader(
                            icon: "figure.outdoor.cycle",
                            title: trip.startedAt.formatted(.dateTime.year().month().day().hour().minute()),
                            tint: .teal
                        )
                        let cols = [GridItem(.flexible()), GridItem(.flexible())]
                        LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                            detailPair("行驶里程", String(format: "%.2f km", trip.distanceKm))
                            detailPair("骑行时长", RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))
                            detailPair("平均 / 极速", String(format: "%.1f / %.1f km/h", trip.avgSpeedKmh, trip.maxSpeedKmh))
                            detailPair("平均能耗", trip.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "--")
                            detailPair("消耗能量", String(format: "%.1f Wh", trip.netConsumedWh))
                            detailPair("消耗电量", String(format: "%.2f Ah (%.1f%%)", trip.consumedAh, trip.socUsed))
                        }
                    }
                }

                AppleHealthCard {
                    VStack(alignment: .leading, spacing: 14) {
                        AppleHealthCardHeader(icon: "chart.bar.fill", title: "分速度段明细", tint: .blue)
                        Picker("图表维度", selection: $selectedMetric) {
                            ForEach(RideTabView.BandChartMetric.allCases) { metric in
                                Text(metric.rawValue).tag(metric)
                            }
                        }
                        .pickerStyle(.segmented)
                        SpeedBandBarChartView(trip: trip, metric: selectedMetric)
                        Divider()
                        SpeedBandBreakdownRows(trip: trip)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("行程详情")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detailPair(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.bold).monospacedDigit())
        }
    }
}
