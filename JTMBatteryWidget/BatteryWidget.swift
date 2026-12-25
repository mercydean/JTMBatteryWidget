import SwiftUI
import WidgetKit

struct BatteryWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot?
    let settings: BatteryUserSettings
}

struct BatteryWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryWidgetEntry {
        BatteryWidgetEntry(
            date: Date(),
            snapshot: BatterySnapshot.demoSample(soc: 86, charging: false),
            settings: BatteryUserSettings()
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryWidgetEntry) -> Void) {
        let store = SharedBatteryStore.shared
        let snap = store.loadSnapshot() ?? (context.isPreview ? BatterySnapshot.demoSample(soc: 86, charging: false) : nil)
        completion(BatteryWidgetEntry(date: Date(), snapshot: snap, settings: store.loadSettings()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryWidgetEntry>) -> Void) {
        let store = SharedBatteryStore.shared
        let now = Date()
        let entry = BatteryWidgetEntry(
            date: now,
            snapshot: store.loadSnapshot(),
            settings: store.loadSettings()
        )
        // 每 30 分钟自动兜底刷新时间显示，实际电量变化由主 App 蓝牙同步后主动触发 reloadAllTimelines()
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
        .configurationDisplayName("JTM 黄金锂电电量")
        .description("在主屏幕或锁屏界面查看 72V20Ah 锂电池剩余电量、电压与预估续航。")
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

// MARK: - Home Screen Small Widget

private struct SmallHomeBatteryView: View {
    let entry: BatteryWidgetEntry
    private let gold = Color(red: 0.90, green: 0.67, blue: 0.24)

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(snap.accentColor)
                        Text(entry.settings.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text("\(snap.soc)")
                            .font(.system(size: 40, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .minimumScaleFactor(0.75)
                        Text("%")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(snap.accentColor)
                    }

                    // 电量进度条
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(snap.accentColor)
                                .frame(width: max(6, geo.size.width * CGFloat(max(0, min(100, snap.soc))) / 100.0))
                        }
                    }
                    .frame(height: 7)

                    HStack {
                        Text(String(format: "%.1fV", snap.voltage))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(gold)
                        Spacer()
                        Text("≈\(snap.estimatedRangeKm(fullRangeKm: entry.settings.fullRangeKm))km")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                    }

                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 10).monospacedDigit())
                        if snap.chargeState == .charging {
                            Spacer()
                            Text("充电中")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(snap.accentColor)
                        }
                    }
                    .foregroundStyle(.white.opacity(0.55))
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "bolt.batteryblock")
                        .font(.title2)
                        .foregroundStyle(gold)
                    Spacer()
                    Text(entry.settings.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("点击打开 App 蓝牙同步电量")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.13, blue: 0.16), Color(red: 0.06, green: 0.07, blue: 0.09)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

// MARK: - Home Screen Medium Widget

private struct MediumHomeBatteryView: View {
    let entry: BatteryWidgetEntry
    private let gold = Color(red: 0.90, green: 0.67, blue: 0.24)

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                HStack(spacing: 16) {
                    // 左侧环形电量
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.12), lineWidth: 10)
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0, min(100, snap.soc))) / 100.0)
                            .stroke(snap.accentColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))

                        VStack(spacing: 2) {
                            if snap.chargeState == .charging {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(snap.accentColor)
                            }
                            Text("\(snap.soc)%")
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            Text("≈\(snap.estimatedRangeKm(fullRangeKm: entry.settings.fullRangeKm))km")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(gold)
                        }
                    }
                    .frame(width: 104, height: 104)

                    // 右侧关键指标
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(entry.settings.displayName)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer()
                            Text(snap.chargeState.displayText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(snap.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(snap.accentColor.opacity(0.18), in: Capsule())
                        }

                        HStack(spacing: 12) {
                            miniMetric(label: "总电压", value: String(format: "%.2fV", snap.voltage))
                            miniMetric(label: "实时电流", value: String(format: "%+.1fA", snap.current))
                        }

                        HStack(spacing: 12) {
                            miniMetric(label: "剩余容量", value: String(format: "%.1fAh", snap.remainingAh))
                            miniMetric(
                                label: "电池温度",
                                value: snap.maxTemperature.map { String(format: "%.1f°C", $0) } ?? "--"
                            )
                        }

                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 9))
                            Text("同步于 \(snap.updatedAt.formatted(.dateTime.hour().minute()))")
                        }
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                    }
                }
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "bolt.batteryblock.fill")
                        .font(.largeTitle)
                        .foregroundStyle(gold)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.settings.displayName)
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("72V 20Ah 磷酸铁锂 · 嘉佰达 BMS")
                            .font(.caption)
                            .foregroundStyle(gold)
                        Text("点击打开 App 蓝牙扫描并同步电量")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.13, blue: 0.16), Color(red: 0.06, green: 0.07, blue: 0.09)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func miniMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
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
                Gauge(value: Double(max(0, min(100, snap.soc))), in: 0...100) {
                    Image(systemName: snap.chargeState == .charging ? "bolt.fill" : "battery.100")
                } currentValueLabel: {
                    Text("\(snap.soc)")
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
                        Text(entry.settings.displayName)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Text("\(snap.soc)%")
                            .font(.caption.weight(.bold).monospacedDigit())
                    }

                    Gauge(value: Double(max(0, min(100, snap.soc))), in: 0...100) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryLinear)

                    HStack {
                        Text(String(format: "%.1fV · ≈%dkm", snap.voltage, snap.estimatedRangeKm(fullRangeKm: entry.settings.fullRangeKm)))
                            .font(.caption2.monospacedDigit())
                        Spacer()
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 10).monospacedDigit())
                            .opacity(0.75)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.settings.displayName)
                        .font(.caption.weight(.semibold))
                    Text("点击同步蓝牙电量")
                        .font(.caption2)
                        .opacity(0.8)
                }
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Lock Screen Inline Widget (Above Clock)

private struct LockScreenInlineView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                let icon = snap.chargeState == .charging ? "bolt.fill" : "battery.100"
                Label("JTM \(snap.soc)% · \(String(format: "%.1fV", snap.voltage))", systemImage: icon)
            } else {
                Label("JTM 未同步", systemImage: "bolt.batteryblock")
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}
