import Foundation
import SwiftUI

enum TraceCategory: String, Codable, CaseIterable, Identifiable {
    case ble = "BLE"
    case proto = "协议"
    case fuelGauge = "电量计"
    case gps = "GPS"
    case liveActivity = "灵动岛"
    case alert = "告警"
    case widget = "小组件"
    case lifecycle = "生命周期"

    var id: String { rawValue }

    var badgeColor: Color {
        switch self {
        case .ble: return .blue
        case .proto: return .purple
        case .fuelGauge: return .green
        case .gps: return .teal
        case .liveActivity: return .indigo
        case .alert: return .red
        case .widget: return .orange
        case .lifecycle: return .gray
        }
    }
}

enum TraceLevel: String, Codable {
    case debug = "D"
    case info = "I"
    case warn = "W"
    case error = "E"
}

struct TraceEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let category: TraceCategory
    let level: TraceLevel
    let message: String

    private static let displayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var shortTimeString: String {
        Self.displayTimeFormatter.string(from: timestamp)
    }

    var formattedFileLine: String {
        "\(Self.isoFormatter.string(from: timestamp)) [\(level.rawValue)][\(category.rawValue)] \(message)"
    }

    var formattedDisplayLine: String {
        "[\(shortTimeString)] [\(category.rawValue)] \(message)"
    }
}

/// 调试选项与毫秒级结构化 Trace 持久化记录器（支持实时落盘 .log 文件与系统 ShareLink 导出）
final class DiagnosticTraceStore: ObservableObject {
    static let shared = DiagnosticTraceStore()

    private enum Keys {
        static let traceRecording = "jtm_debug_trace_recording_v1"
        static let rawHexLogging = "jtm_debug_raw_hex_v1"
        static let autoLiveActivity = "jtm_debug_auto_live_activity_v1"
        static let force1Hz = "jtm_debug_force_1hz_v1"
        static let lowBatteryThreshold = "jtm_alert_low_battery_threshold_v1"
    }

    @Published var entries: [TraceEntry] = []

    @Published var isTraceRecordingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isTraceRecordingEnabled, forKey: Keys.traceRecording)
            if isTraceRecordingEnabled {
                ensureActiveTraceFile()
                record(.lifecycle, level: .info, "已开启 Trace 文件录制")
            } else {
                record(.lifecycle, level: .info, "已关闭 Trace 文件录制")
                activeFileURL = nil
            }
        }
    }

    @Published var logRawHexFrames: Bool {
        didSet {
            UserDefaults.standard.set(logRawHexFrames, forKey: Keys.rawHexLogging)
            record(.proto, level: .info, "原始蓝牙 Hex 帧记录：\(logRawHexFrames ? "开启" : "关闭")")
        }
    }

    @Published var autoStartLiveActivity: Bool {
        didSet {
            UserDefaults.standard.set(autoStartLiveActivity, forKey: Keys.autoLiveActivity)
            record(.liveActivity, level: .info, "连接自动开启灵动岛：\(autoStartLiveActivity ? "开启" : "关闭")")
        }
    }

    @Published var forceHighRateSampling: Bool {
        didSet {
            UserDefaults.standard.set(forceHighRateSampling, forKey: Keys.force1Hz)
            record(.fuelGauge, level: .info, "强制 1Hz 采样模式：\(forceHighRateSampling ? "开启" : "关闭")")
        }
    }

    /// 低电紧急报警阈值（%，0 表示关闭，默认 15%）
    @Published var lowBatteryAlertThreshold: Int {
        didSet {
            UserDefaults.standard.set(lowBatteryAlertThreshold, forKey: Keys.lowBatteryThreshold)
            record(.alert, level: .info, "低电紧急报警阈值设为：\(lowBatteryAlertThreshold == 0 ? "关闭" : "\(lowBatteryAlertThreshold)%")")
        }
    }

    @Published private(set) var currentTraceFileName: String? = nil

    private let maxInMemoryEntries = 600
    private let maxFileBytes: UInt64 = 4 * 1024 * 1024
    private let fileQueue = DispatchQueue(label: "com.jtmbattery.trace.io", qos: .utility)
    private var activeFileURL: URL?

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.traceRecording) == nil {
            defaults.set(true, forKey: Keys.traceRecording)
        }
        if defaults.object(forKey: Keys.autoLiveActivity) == nil {
            defaults.set(true, forKey: Keys.autoLiveActivity)
        }
        if defaults.object(forKey: Keys.lowBatteryThreshold) == nil {
            defaults.set(15, forKey: Keys.lowBatteryThreshold)
        }

        self.isTraceRecordingEnabled = defaults.bool(forKey: Keys.traceRecording)
        self.logRawHexFrames = defaults.bool(forKey: Keys.rawHexLogging)
        self.autoStartLiveActivity = defaults.bool(forKey: Keys.autoLiveActivity)
        self.forceHighRateSampling = defaults.bool(forKey: Keys.force1Hz)
        self.lowBatteryAlertThreshold = defaults.integer(forKey: Keys.lowBatteryThreshold)

        if isTraceRecordingEnabled {
            ensureActiveTraceFile()
        }
    }

    // MARK: - Recording API

    func record(_ category: TraceCategory, level: TraceLevel = .info, _ message: String) {
        let entry = TraceEntry(timestamp: Date(), category: category, level: level, message: message)

        let appendUI = {
            self.entries.insert(entry, at: 0)
            if self.entries.count > self.maxInMemoryEntries {
                self.entries.removeLast(self.entries.count - self.maxInMemoryEntries)
            }
        }
        if Thread.isMainThread {
            appendUI()
        } else {
            DispatchQueue.main.async(execute: appendUI)
        }

        if isTraceRecordingEnabled {
            appendLineToFile(entry.formattedFileLine)
        }
    }

    func clearMemoryEntries() {
        entries.removeAll()
    }

    // MARK: - File Management & Export

    private var tracesDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("Traces", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func ensureActiveTraceFile() {
        let dir = tracesDirectoryURL
        if let current = activeFileURL, FileManager.default.fileExists(atPath: current.path) {
            return
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "jtm_trace_\(formatter.string(from: Date())).log"
        let url = dir.appendingPathComponent(fileName)
        activeFileURL = url
        DispatchQueue.main.async {
            self.currentTraceFileName = fileName
        }

        let header = buildDiagnosticHeader()
        fileQueue.async {
            try? header.data(using: .utf8)?.write(to: url, options: .atomic)
            self.pruneOldTraceFiles(in: dir)
        }
    }

    private func appendLineToFile(_ line: String) {
        if activeFileURL == nil {
            ensureActiveTraceFile()
        }
        guard let url = activeFileURL else { return }
        let payload = line + "\n"
        fileQueue.async {
            guard let data = payload.data(using: .utf8) else { return }
            if !FileManager.default.fileExists(atPath: url.path) {
                try? (self.buildDiagnosticHeader() + payload).data(using: .utf8)?.write(to: url, options: .atomic)
                return
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size >= self.maxFileBytes {
                // 单文件达到上限时自动轮转新文件
                self.activeFileURL = nil
                self.ensureActiveTraceFile()
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    private func pruneOldTraceFiles(in dir: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = files
            .filter { $0.pathExtension == "log" }
            .sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return d1 > d2
            }

        if sorted.count > 10 {
            for old in sorted.dropFirst(10) {
                try? FileManager.default.removeItem(at: old)
            }
        }
    }

    func listTraceFiles() -> [URL] {
        let dir = tracesDirectoryURL
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return files
            .filter { $0.pathExtension == "log" }
            .sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return d1 > d2
            }
    }

    /// 导出包含环境诊断头与全部内存/文件 Trace 的完整 .log 文件供 ShareLink 分享
    func prepareExportFileURL() -> URL {
        if let active = activeFileURL, FileManager.default.fileExists(atPath: active.path) {
            // 同步等待文件队列落盘完成
            fileQueue.sync {}
            return active
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("jtm_battery_trace_export.log")
        var text = buildDiagnosticHeader()
        for entry in entries.reversed() {
            text += entry.formattedFileLine + "\n"
        }
        try? text.data(using: .utf8)?.write(to: url, options: .atomic)
        return url
    }

    func formattedClipboardDump(filter: TraceCategory? = nil) -> String {
        let filtered = filter == nil ? entries : entries.filter { $0.category == filter }
        var text = buildDiagnosticHeader()
        for entry in filtered.reversed() {
            text += entry.formattedFileLine + "\n"
        }
        return text
    }

    func deleteAllTraceFiles() {
        let dir = tracesDirectoryURL
        fileQueue.sync {
            if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            self.activeFileURL = nil
        }
        currentTraceFileName = nil
        if isTraceRecordingEnabled {
            ensureActiveTraceFile()
        }
    }

    private func buildDiagnosticHeader() -> String {
        let store = SharedBatteryStore.shared
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        return """
        ===== JTMBattery Diagnostic Trace =====
        App: \(version) (\(build)) | BundleID: \(bundleID)
        SharedChannel: \(store.sharedChannelSummary)
        AppGroup: \(store.activeAppGroupID) (ok=\(store.isUsingSharedContainer))
        KeychainGroup: \(store.activeKeychainGroup ?? "none") (ok=\(store.isUsingSharedKeychain), status=\(store.keychainProbeStatus))
        Options: trace=\(isTraceRecordingEnabled), rawHex=\(logRawHexFrames), autoLA=\(autoStartLiveActivity), force1Hz=\(forceHighRateSampling), lowAlert=\(lowBatteryAlertThreshold)%
        =======================================

        """
    }
}
