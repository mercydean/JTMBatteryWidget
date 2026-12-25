import SwiftUI
import WidgetKit

struct BatteryWidgetEntry: TimelineEntry {
    let date: Date
    let multiState: MultiBatteryState?
    let settings: BatteryUserSettings
    let hasSharedChannel: Bool

    var snapshot: BatterySnapshot? {
        multiState?.mergedSnapshot
    }

    var packs: [BatteryPackRecord] {
        multiState?.packs ?? []
    }

    var autoRangeKm: Int {
        multiState?.autoEstimatedRangeKm ?? 0
    }

    var preciseSOC: Double {
        multiState?.displayPreciseSOC ?? 0
    }
}

struct BatteryWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryWidgetEntry {
        BatteryWidgetEntry(
            date: Date(),
            multiState: MultiBatteryState.demoDualSample(soc1: 88, soc2: 84, charging: false),
            settings: BatteryUserSettings(),
            hasSharedChannel: true
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryWidgetEntry) -> Void) {
        let store = SharedBatteryStore.shared
        let state = store.loadMultiState() ?? (context.isPreview ? MultiBatteryState.demoDualSample(soc1: 88, soc2: 84, charging: false) : nil)
        completion(
            BatteryWidgetEntry(
                date: Date(),
                multiState: state,
                settings: store.loadSettings(),
                hasSharedChannel: store.hasAnySharedChannel
            )
        )
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryWidgetEntry>) -> Void) {
        let store = SharedBatteryStore.shared
        let now = Date()
        let entry = BatteryWidgetEntry(
            date: now,
            multiState: store.loadMultiState(),
            settings: store.loadSettings(),
            hasSharedChannel: store.hasAnySharedChannel
        )
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 30, to: now) ?? now.addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }
}

struct JTMBatteryWidget: Widget {
    let kind: String = "JTMBatteryWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BatteryWidgetProvider()) { entry in
            BatteryWidgetEntryView(entry: entry)
                .widgetURL(URL(string: "jtmbattery://refresh"))
        }
        .configurationDisplayName("电车锂电")
        .description("实时显示电动车双电池合并电量与 GPS 自学习续航。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}

// MARK: - Root Widget View Dispatcher

struct BatteryWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BatteryWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            SmallHomeBatteryView(entry: entry)
        case .systemMedium:
            MediumHomeBatteryView(entry: entry)
        case .accessoryCircular:
            LockScreenCircularView(entry: entry)
        case .accessoryRectangular:
            LockScreenRectangularView(entry: entry)
        case .accessoryInline:
            LockScreenInlineView(entry: entry)
        default:
            SmallHomeBatteryView(entry: entry)
        }
    }
}

// MARK: - Home Screen Small Widget (Apple Native Batteries Style)

private struct SmallHomeBatteryView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(snap.accentColor)
                        Text(entry.settings.localizedDisplayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if entry.packs.count >= 2 {
                            Text(LF("%lld电", entry.packs.count))
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(.quaternary, in: Capsule())
                        }
                    }

                    Spacer(minLength: 0)

                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(String(format: "%.1f", entry.preciseSOC))
                            .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .minimumScaleFactor(0.75)
                            .widgetAccentable()
                        Text("%")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    // 苹果原生电量条
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.quaternary)
                            Capsule()
                                .fill(snap.accentColor.gradient)
                                .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0))
                                .widgetAccentable()
                        }
                    }
                    .frame(height: 7)

                    if entry.packs.count >= 2 {
                        let split = entry.packs.prefix(2).enumerated().map { idx, p in
                            "#\(idx + 1) \(Int(p.snapshot.displayPreciseSOC.rounded()))%"
                        }.joined(separator: " · ")
                        Text(split)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    HStack {
                        Text("≈\(entry.autoRangeKm) km")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(String(format: "%.1fV", snap.voltage))
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 3) {
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 10).monospacedDigit())
                        Spacer()
                        if snap.chargeState == .charging {
                            Text("充电中")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(snap.accentColor)
                        } else if let rate = entry.multiState?.fuelGauge?.effectiveWhPerKm {
                            Text(String(format: "%.0fWh/km", rate))
                                .font(.system(size: 10).monospacedDigit())
                        }
                    }
                    .foregroundStyle(.tertiary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock.fill" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(entry.hasSharedChannel ? Color.green : Color.orange)
                    Spacer()
                    Text(entry.settings.localizedDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(entry.hasSharedChannel
                         ? L("轻点打开 App 同步电量")
                         : L("共享容器未就绪，请查看诊断"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Home Screen Medium Widget (Apple Native Health + Batteries Style)

private struct MediumHomeBatteryView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                let fg = entry.multiState?.fuelGauge
                let remWh = fg?.remainingWh ?? snap.estimatedRemainingWh

                HStack(spacing: 16) {
                    // 左侧 Apple Batteries 风格大电量环
                    ZStack {
                        Circle()
                            .stroke(.quaternary, lineWidth: 10)
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0)
                            .stroke(snap.accentColor.gradient, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .widgetAccentable()

                        VStack(spacing: 1) {
                            if snap.chargeState == .charging {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(snap.accentColor)
                            }
                            Text(String(format: "%.1f%%", entry.preciseSOC))
                                .font(.system(size: 19, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                                .minimumScaleFactor(0.8)
                            Text("≈\(entry.autoRangeKm)km")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 104, height: 104)

                    // 右侧清晰数据层级
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(entry.settings.localizedDisplayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Text(snap.chargeState.displayText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(snap.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(snap.accentColor.opacity(0.15), in: Capsule())
                        }

                        if entry.packs.count >= 2 {
                            HStack(spacing: 6) {
                                ForEach(Array(entry.packs.prefix(2).enumerated()), id: \.element.id) { idx, pack in
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(pack.snapshot.accentColor)
                                            .frame(width: 6, height: 6)
                                        Text("#\(idx + 1)")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text("\(Int(pack.snapshot.displayPreciseSOC.rounded()))%")
                                            .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                                            .foregroundStyle(.primary)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.quaternary, in: Capsule())
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            widgetMetric(label: L("电压"), value: String(format: "%.1fV", snap.voltage))
                            widgetMetric(label: L("电流"), value: String(format: "%+.1fA", snap.current))
                        }

                        HStack(spacing: 12) {
                            widgetMetric(label: L("剩余能量"), value: String(format: "%.0fWh", remWh))
                            widgetMetric(
                                label: L("实测能耗"),
                                value: fg.map { String(format: "%.1fWh/km", $0.effectiveWhPerKm) } ?? String(format: "%.1fAh", snap.remainingAh)
                            )
                        }

                        HStack(spacing: 4) {
                            Text(LF("同步于 %@", snap.updatedAt.formatted(.dateTime.hour().minute())))
                            if let trip = fg?.activeTrip, trip.distanceKm >= 0.1 {
                                Text(LF("· 本次 %.1fkm", trip.distanceKm))
                            }
                        }
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock.fill" : "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(entry.hasSharedChannel ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.settings.localizedDisplayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(entry.hasSharedChannel
                             ? L("双电池合并电量 · GPS 自学习续航")
                             : L("未检测到 App Group / Keychain 共享容器"))
                            .font(.caption)
                            .foregroundStyle(entry.hasSharedChannel ? Color.secondary : Color.orange)
                        Text(entry.hasSharedChannel
                             ? L("轻点打开 App 同步蓝牙电量")
                             : L("请前往 App「电池 → 小组件与共享容器」排查"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func widgetMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Lock Screen Circular Widget

private struct LockScreenCircularView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                Gauge(value: max(0, min(100, entry.preciseSOC)), in: 0...100) {
                    Image(systemName: snap.chargeState == .charging ? "bolt.fill" : "battery.100")
                } currentValueLabel: {
                    Text("\(Int(entry.preciseSOC.rounded()))")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                Gauge(value: 0, in: 0...100) {
                    Image(systemName: "bolt.batteryblock")
                } currentValueLabel: {
                    Text("--")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Lock Screen Rectangular Widget

private struct LockScreenRectangularView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.fill" : "battery.100")
                            .font(.caption2.weight(.bold))
                        Text(entry.settings.localizedDisplayName)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.1f%%", entry.preciseSOC))
                            .font(.caption.weight(.bold).monospacedDigit())
                    }

                    Gauge(value: max(0, min(100, entry.preciseSOC)), in: 0...100) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryLinear)

                    HStack {
                        Text(String(format: "%.1fV · ≈%dkm", snap.voltage, entry.autoRangeKm))
                            .font(.caption2.monospacedDigit())
                        Spacer()
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 10).monospacedDigit())
                            .opacity(0.75)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.settings.localizedDisplayName)
                        .font(.caption.weight(.semibold))
                    Text(entry.hasSharedChannel ? L("轻点同步蓝牙电量") : L("共享容器未就绪"))
                        .font(.caption2)
                        .opacity(0.8)
                }
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Lock Screen Inline Widget

private struct LockScreenInlineView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                let icon = snap.chargeState == .charging ? "bolt.fill" : "battery.100"
                let prefix = entry.packs.count >= 2 ? L("双电") : L("电池")
                Label("\(prefix) \(Int(entry.preciseSOC.rounded()))% · ≈\(entry.autoRangeKm)km", systemImage: icon)
            } else {
                Label("电池未同步", systemImage: "bolt.batteryblock")
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}
