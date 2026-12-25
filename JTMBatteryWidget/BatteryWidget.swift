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
        .configurationDisplayName("JTM 黄金锂电电量")
        .description("在主屏幕或锁屏查看单/双电池精准合并电量、总电压与 GPS 自学习真实续航。")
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
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(snap.accentColor)
                        Text(entry.settings.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                        if entry.packs.count >= 2 {
                            Spacer(minLength: 2)
                            Text("\(entry.packs.count)电")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(gold, in: Capsule())
                        }
                    }

                    Spacer(minLength: 0)

                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(String(format: "%.1f", entry.preciseSOC))
                            .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .minimumScaleFactor(0.75)
                        Text("%")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(snap.accentColor)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(snap.accentColor)
                                .frame(width: max(6, geo.size.width * CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0))
                        }
                    }
                    .frame(height: 6)

                    if entry.packs.count >= 2 {
                        let summary = entry.packs.prefix(2).enumerated().map { idx, p in
                            "#\(idx + 1) \(String(format: "%.0f%%", p.snapshot.displayPreciseSOC))"
                        }.joined(separator: " · ")
                        Text(summary)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }

                    HStack {
                        Text(String(format: "%.1fV", snap.voltage))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(gold)
                        Spacer()
                        Text("≈\(entry.autoRangeKm)km")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.88))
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
                        } else if let rate = entry.multiState?.fuelGauge?.effectiveWhPerKm {
                            Spacer()
                            Text(String(format: "%.0fWh/km", rate))
                                .font(.system(size: 9).monospacedDigit())
                        }
                    }
                    .foregroundStyle(.white.opacity(0.58))
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(entry.hasSharedChannel ? gold : .orange)
                    Spacer()
                    Text(entry.settings.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(entry.hasSharedChannel
                         ? "点击打开 App 蓝牙同步电量"
                         : "未检测到共享容器，请查看 App 设置→诊断")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.68))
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
                let fg = entry.multiState?.fuelGauge
                let remWh = fg?.remainingWh ?? snap.estimatedRemainingWh
                HStack(spacing: 14) {
                    // 左侧合并环形电量（0.1% + 自学习续航）
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.12), lineWidth: 10)
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0)
                            .stroke(snap.accentColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))

                        VStack(spacing: 2) {
                            if snap.chargeState == .charging {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(snap.accentColor)
                            } else if entry.packs.count >= 2 {
                                Text("\(entry.packs.count)电合并")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(gold)
                            }
                            Text(String(format: "%.1f%%", entry.preciseSOC))
                                .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                                .minimumScaleFactor(0.8)
                            Text("≈\(entry.autoRangeKm)km")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(gold)
                        }
                    }
                    .frame(width: 106, height: 106)

                    // 右侧合并指标 + 分电池胶囊 + 实测能耗
                    VStack(alignment: .leading, spacing: 6) {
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

                        if entry.packs.count >= 2 {
                            HStack(spacing: 6) {
                                ForEach(Array(entry.packs.prefix(2).enumerated()), id: \.element.id) { idx, pack in
                                    HStack(spacing: 3) {
                                        Text("#\(idx + 1)")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.6))
                                        Text(String(format: "%.0f%%", pack.snapshot.displayPreciseSOC))
                                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                                            .foregroundStyle(pack.snapshot.accentColor)
                                        Text(String(format: "%.1fV", pack.snapshot.voltage))
                                            .font(.system(size: 9).monospacedDigit())
                                            .foregroundStyle(.white.opacity(0.65))
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            miniMetric(label: entry.packs.count >= 2 ? "平均电压" : "总电压", value: String(format: "%.2fV", snap.voltage))
                            miniMetric(label: entry.packs.count >= 2 ? "合并电流" : "实时电流", value: String(format: "%+.1fA", snap.current))
                        }

                        HStack(spacing: 12) {
                            miniMetric(label: "剩余能量", value: String(format: "%.0fWh", remWh))
                            miniMetric(
                                label: "实测能耗",
                                value: fg.map { String(format: "%.1fWh/km", $0.effectiveWhPerKm) } ?? String(format: "%.1fAh", snap.remainingAh)
                            )
                        }

                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 9))
                            Text("同步于 \(snap.updatedAt.formatted(.dateTime.hour().minute()))")
                            if let trip = fg?.activeTrip, trip.distanceKm >= 0.1 {
                                Text("· 已跑\(String(format: "%.1fkm", trip.distanceKm))")
                            }
                        }
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(1)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock.fill" : "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(entry.hasSharedChannel ? gold : .orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.settings.displayName)
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(entry.hasSharedChannel
                             ? "72V 磷酸铁锂 · 软件电量计 + GPS续航"
                             : "未检测到 App Group / Keychain 共享容器")
                            .font(.caption)
                            .foregroundStyle(entry.hasSharedChannel ? gold : .orange)
                        Text(entry.hasSharedChannel
                             ? "点击打开 App 蓝牙扫描并同步电量"
                             : "请打开 App 设置→诊断查看签名容器状态")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.68))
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
                        Text(entry.settings.displayName)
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
                        if entry.packs.count >= 2 {
                            Text(String(format: "%.1fV · ≈%dkm", snap.voltage, entry.autoRangeKm))
                                .font(.caption2.monospacedDigit())
                                .lineLimit(1)
                        } else {
                            Text(String(format: "%.1fV · ≈%dkm", snap.voltage, entry.autoRangeKm))
                                .font(.caption2.monospacedDigit())
                        }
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
                    Text(entry.hasSharedChannel ? "点击同步蓝牙电量" : "共享容器未就绪")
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
                let prefix = entry.packs.count >= 2 ? "双电" : "JTM"
                Label("\(prefix) \(String(format: "%.0f", entry.preciseSOC))% · ≈\(entry.autoRangeKm)km", systemImage: icon)
            } else {
                Label("JTM 未同步", systemImage: "bolt.batteryblock")
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}
