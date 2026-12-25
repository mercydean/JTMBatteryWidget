import BackgroundTasks
import CoreBluetooth
import Foundation
import SwiftUI
import UIKit
import WidgetKit

/// 扫描到的蓝牙外设信息
struct DiscoveredBMSDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isLikelyJBD: Bool
    let advertisedServices: [String]
}

/// 单块已绑定电池的实时连接状态
enum PackConnectionState: Equatable {
    case disconnected
    case connecting
    case reconnecting
    case connected

    var displayText: String {
        switch self {
        case .disconnected: return "已断开"
        case .connecting: return "连接中..."
        case .reconnecting: return "靠近自动连"
        case .connected: return "已连接"
        }
    }

    var isConnected: Bool {
        self == .connected
    }
}

/// 顶部总览连接状态
enum BLEConnectionState: Equatable {
    case bluetoothUnavailable(String)
    case disconnected
    case scanning
    case connecting(String)
    case connected(String)

    var statusText: String {
        switch self {
        case .bluetoothUnavailable(let reason): return reason
        case .disconnected: return "未绑定电池"
        case .scanning: return "正在扫描周边电池..."
        case .connecting(let text): return text
        case .connected(let text): return text
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 单块电池独立的蓝牙会话上下文：
/// - 独立半双工串行指令队列（杜绝嘉佰达串口发包重叠与丢帧）
/// - 独立分包重组器、超时自动重试与链路自愈看门狗
/// - 独立无感断链宽限期（瞬断 5 秒内自动秒连，UI 零抖动）
private final class BatterySession {
    let id: UUID
    var displayName: String
    var peripheral: CBPeripheral?
    var notifyCharacteristic: CBCharacteristic?
    var writeCharacteristic: CBCharacteristic?
    let frameAssembler = JBDFrameAssembler()

    var lastBasicInfo: JBDProtocol.BasicInfo?
    var lastCellVoltages: [Double] = []

    /// 底层真实连接态
    var rawState: PackConnectionState = .disconnected
    /// 面向 UI 的防抖无感连接态（瞬断宽限期内保持 .connected）
    var displayState: PackConnectionState = .disconnected

    var lastConnectedAt: Date?
    var lastRxAt: Date?
    var lastRSSIReadAt: Date = .distantPast
    var pollStep: Int = 0
    var reconnectAttempt: Int = 0
    var recentDisconnects: [Date] = []
    var fallbackFullServiceScanTried: Bool = false
    var fallbackFullCharScanTried: Bool = false
    var startupSyncScheduled: Bool = false

    // 半双工串行指令队列状态
    var commandQueue: [JBDProtocol.Command] = []
    var inFlightCommand: JBDProtocol.Command?
    var inFlightSentAt: Date?
    var inFlightRetries: Int = 0
    var consecutiveTimeouts: Int = 0

    // 定时器与任务句柄
    var commandTimeoutWork: DispatchWorkItem?
    var interCommandDelayWork: DispatchWorkItem?
    var startupFallbackWork: DispatchWorkItem?
    var pendingReconnectWork: DispatchWorkItem?
    var gracePeriodWork: DispatchWorkItem?

    init(id: UUID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    func resetTransferState() {
        commandTimeoutWork?.cancel()
        commandTimeoutWork = nil
        interCommandDelayWork?.cancel()
        interCommandDelayWork = nil
        startupFallbackWork?.cancel()
        startupFallbackWork = nil
        inFlightCommand = nil
        inFlightSentAt = nil
        inFlightRetries = 0
        commandQueue.removeAll()
        frameAssembler.reset()
        startupSyncScheduled = false
    }

    func resetLinkState() {
        resetTransferState()
        notifyCharacteristic = nil
        writeCharacteristic = nil
        fallbackFullServiceScanTried = false
        fallbackFullCharScanTried = false
        consecutiveTimeouts = 0
    }
}

/// CoreBluetooth 无感多电池并发中心管理器：
/// 1. iOS 17+ `CBConnectPeripheralOptionEnableAutoReconnect` 内核级自动重连 + 断链同步零延迟重挂
/// 2. GATT 服务/特征缓存复用 + 定向服务发现（毫秒级重连出数）
/// 3. 严格半双工串行指令队列 + 单包超时自动重试（消除 BMS 串口冲突）
/// 4. 5 秒无感防抖缓冲层（瞬断重连期间 UI 丝滑无感知）
/// 5. 后台状态恢复 + `beginBackgroundTask` 保护同步窗口 + `BGAppRefreshTask` 周期保活
final class BLEBatteryManager: NSObject, ObservableObject {
    static let backgroundRefreshTaskID = "com.jtmbattery.app.refresh"

    /// 瞬断无感缓冲期：5 秒内连回则 UI 保持“稳定在线”，不闪断、不灰显
    private let seamlessGracePeriod: TimeInterval = 5.0
    /// 单条 JBD 读写指令超时（秒）
    private let commandTimeoutSeconds: TimeInterval = 2.2
    /// 帧间串口周转保护间隔（秒），防止廉价蓝牙串口芯片丢包
    private let interCommandGapSeconds: TimeInterval = 0.12

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBMSDevice] = []
    @Published var multiState: MultiBatteryState?
    @Published var packConnectionStates: [String: PackConnectionState] = [:]
    @Published var packRSSIs: [String: Int] = [:]
    @Published var settings: BatteryUserSettings
    @Published var debugLogs: [String] = []
    @Published var lastErrorMessage: String?

    /// 高精度软件电量计（梯形积分 + 硬件库仑计融合）
    let fuelGauge = SoftwareFuelGauge()
    /// GPS 骑行记录、速度段能耗分析与自学习续航引擎
    let rideTelemetry = RideTelemetryManager()
    /// 灵动岛与锁屏实时活动管理器
    let liveActivity = LiveActivityManager()
    /// 15% 低电量紧急报警通知管理器
    let alertManager = BatteryAlertManager()
    /// 调试选项与毫秒级 Trace 存储
    let traceStore = DiagnosticTraceStore.shared

    /// 兼容视图读取合并后的总快照
    var snapshot: BatterySnapshot? {
        multiState?.mergedSnapshot
    }

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var sessions: [UUID: BatterySession] = [:]
    private var manualDisconnectIDs: Set<UUID> = []

    private var pollTimer: Timer?
    private var currentForegroundPollInterval: TimeInterval = 2.5
    private var assistScanDelayWork: DispatchWorkItem?
    private var autoScanStopWork: DispatchWorkItem?
    private var isUserScanning: Bool = false
    private var isAutoDiscoveryScanning: Bool = false
    private var lastAutoDiscoveryScanAt: Date = .distantPast

    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTaskEndWork: DispatchWorkItem?

    private var lastWidgetReloadAt: Date = .distantPast
    private var lastWidgetSignature: String = ""
    private var isInForeground: Bool = true
    private var shouldAutoConnectWhenPoweredOn: Bool = true

    private let ignoredStandardServiceUUIDs: Set<String> = ["1800", "1801", "180A", "180F"]

    override init() {
        self.settings = SharedBatteryStore.shared.loadSettings()
        self.multiState = SharedBatteryStore.shared.loadMultiState()
        super.init()

        for device in settings.boundDevices {
            if let uuid = UUID(uuidString: device.id) {
                sessions[uuid] = BatterySession(id: uuid, displayName: device.displayLabel)
                packConnectionStates[device.id] = .reconnecting
            }
        }

        // 注册蓝牙状态恢复标识，配合 UIBackgroundModes=bluetooth-central 实现后台持续守护
        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.jtmbattery.ble.central.v2",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )

        let store = SharedBatteryStore.shared
        log("无感蓝牙引擎初始化 | 已绑定 \(settings.boundDevices.count) 块电池 | 共享通道: \(store.sharedChannelSummary)")
        rideTelemetry.onTelemetryUpdated = { [weak self] in
            self?.refreshFuelGaugeProjectionFromTelemetry()
        }
        refreshAggregateConnectionState()
    }

    // MARK: - Bound Device Helpers

    func isDeviceBound(_ id: UUID) -> Bool {
        let key = id.uuidString
        return settings.boundDevices.contains(where: { $0.id == key })
    }

    func boundDevice(for id: UUID) -> BoundBatteryDevice? {
        let key = id.uuidString
        return settings.boundDevices.first(where: { $0.id == key })
    }

    func connectionState(for deviceID: String) -> PackConnectionState {
        packConnectionStates[deviceID] ?? .disconnected
    }

    func rssi(for deviceID: String) -> Int? {
        packRSSIs[deviceID]
    }

    // MARK: - Public Actions (Scanning & Multi-Battery Binding)

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            lastErrorMessage = "请先在系统设置中开启手机蓝牙"
            return
        }
        stopAutoDiscoveryScan()
        isUserScanning = true
        discoveredDevices.removeAll()
        lastErrorMessage = nil
        refreshAggregateConnectionState()

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("开始手动扫描周边蓝牙设备...")
    }

    func stopScanning() {
        isUserScanning = false
        if !isAutoDiscoveryScanning && centralManager.isScanning {
            centralManager.stopScan()
            log("停止扫描")
        }
        refreshAggregateConnectionState()
    }

    /// 绑定并连接新电池（保留其他电池在线，支持双电池/多电池并发无感连接）
    func bindAndConnect(device: DiscoveredBMSDevice) {
        let key = device.id.uuidString
        manualDisconnectIDs.remove(device.id)

        if !settings.boundDevices.contains(where: { $0.id == key }) {
            let newBound = BoundBatteryDevice(
                id: key,
                name: device.name,
                alias: nil,
                preferredServiceUUID: nil,
                addedAt: Date()
            )
            settings.boundDevices.append(newBound)
            if settings.savedPeripheralUUID == nil {
                settings.savedPeripheralUUID = key
                settings.savedPeripheralName = device.name
            }
            SharedBatteryStore.shared.saveSettings(settings)
            log("已新增绑定电池: \(device.name) (共 \(settings.boundDevices.count) 块)")
        }

        let session = ensureSession(for: device.id, displayName: boundDevice(for: device.id)?.displayLabel ?? device.name)
        if let peripheral = peripheralsByID[device.id] ?? session.peripheral {
            initiateConnect(peripheral: peripheral, session: session, isReconnect: false)
        } else {
            connectBoundDevice(id: device.id, reason: "手动绑定")
        }
        ensurePollingTimerRunning()
    }

    func unbindDevice(idString: String) {
        if let uuid = UUID(uuidString: idString) {
            manualDisconnectIDs.insert(uuid)
            if let session = sessions[uuid] {
                session.pendingReconnectWork?.cancel()
                session.pendingReconnectWork = nil
                session.gracePeriodWork?.cancel()
                session.gracePeriodWork = nil
                if let p = session.peripheral {
                    centralManager.cancelPeripheralConnection(p)
                }
                session.resetLinkState()
                sessions.removeValue(forKey: uuid)
            }
        }

        settings.boundDevices.removeAll(where: { $0.id == idString })
        settings.savedPeripheralUUID = settings.boundDevices.first?.id
        settings.savedPeripheralName = settings.boundDevices.first?.name
        SharedBatteryStore.shared.saveSettings(settings)

        packConnectionStates.removeValue(forKey: idString)
        packRSSIs.removeValue(forKey: idString)
        fuelGauge.removePack(packID: idString)

        if var current = multiState {
            current.packs.removeAll(where: { $0.id == idString })
            current.updatedAt = Date()
            if current.packs.isEmpty {
                multiState = nil
                SharedBatteryStore.shared.clearMultiState()
            } else {
                multiState = current
                SharedBatteryStore.shared.saveMultiState(current)
            }
            forceReloadWidgets(reason: "解绑电池")
        }

        log("已解除绑定电池: \(idString)")
        refreshAggregateConnectionState()
    }

    func renameDevice(idString: String, alias: String) {
        let cleaned = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idString }) else { return }
        settings.boundDevices[idx].alias = cleaned.isEmpty ? nil : cleaned
        let newLabel = settings.boundDevices[idx].displayLabel
        SharedBatteryStore.shared.saveSettings(settings)

        if let uuid = UUID(uuidString: idString) {
            sessions[uuid]?.displayName = newLabel
        }
        if var current = multiState,
           let pIdx = current.packs.firstIndex(where: { $0.id == idString }) {
            current.packs[pIdx].displayName = newLabel
            current.packs[pIdx].snapshot.deviceName = newLabel
            current.updatedAt = Date()
            multiState = current
            SharedBatteryStore.shared.saveMultiState(current)
        }
        forceReloadWidgets(reason: "重命名电池")
        log("已将电池重命名为: \(newLabel)")
    }

    /// 极速自动连接全部已绑定电池：
    /// 1) 优先认领系统已连接外设；
    /// 2) 批量 retrievePeripherals 并发发起系统级 AutoReconnect 连接；
    /// 3) 前台若 2.5 秒内仍有电池未连上，静默辅助扫描补连，连齐即停。
    func connectAllBoundDevices(reason: String = "自动连接") {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }
        guard !settings.boundDevices.isEmpty else {
            refreshAggregateConnectionState()
            return
        }

        let serviceUUIDs = JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        for p in systemConnected where isDeviceBound(p.identifier) {
            peripheralsByID[p.identifier] = p
        }

        let boundUUIDs = settings.boundDevices.compactMap { UUID(uuidString: $0.id) }
        let cachedPeripherals = centralManager.retrievePeripherals(withIdentifiers: boundUUIDs)
        for p in cachedPeripherals {
            peripheralsByID[p.identifier] = p
        }

        var missingImmediately = false
        var anyNotYetConnected = false

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            manualDisconnectIDs.remove(uuid)
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            if let p = session.peripheral ?? peripheralsByID[uuid], p.state == .connected {
                session.peripheral = p
                p.delegate = self
                markSessionConnected(session)
                if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                    enqueueCommand(.basicInfo, for: session, urgent: true)
                } else {
                    attachCachedCharacteristicsOrDiscover(for: p, session: session)
                }
                continue
            }

            anyNotYetConnected = true
            if !connectBoundDevice(id: uuid, reason: reason) {
                missingImmediately = true
            }
        }

        if isInForeground {
            if missingImmediately {
                startAutoDiscoveryScanIfNeeded(reason: "缓存未命中已绑定电池", force: true)
            } else if anyNotYetConnected {
                scheduleForegroundAssistScan()
            }
        }

        ensurePollingTimerRunning()
        refreshAggregateConnectionState()
    }

    func reconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.remove(uuid)
        if !connectBoundDevice(id: uuid, reason: "手动重连") && isInForeground {
            startAutoDiscoveryScanIfNeeded(reason: "手动重连扫描", force: true)
        } else if isInForeground {
            scheduleForegroundAssistScan()
        }
    }

    func disconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.insert(uuid)
        if let session = sessions[uuid] {
            session.pendingReconnectWork?.cancel()
            session.pendingReconnectWork = nil
            session.gracePeriodWork?.cancel()
            session.gracePeriodWork = nil
            if let p = session.peripheral {
                centralManager.cancelPeripheralConnection(p)
            }
            session.resetLinkState()
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[idString] = .disconnected
            packRSSIs.removeValue(forKey: idString)
            markPackConnectionInMultiState(idString: idString, isConnected: false)
        }
        log("已手动断开电池: \(idString)")
        refreshAggregateConnectionState()
    }

    func disconnectAll() {
        for bound in settings.boundDevices {
            disconnectDevice(idString: bound.id)
        }
        stopAutoDiscoveryScan()
        stopPolling()
    }

    func requestImmediateSync() {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }

        var anyOffline = false
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  let session = sessions[uuid] else {
                anyOffline = true
                continue
            }
            if session.peripheral?.state == .connected && session.writeCharacteristic != nil {
                enqueueCommand(.basicInfo, for: session, urgent: true)
                enqueueCommand(.cellVoltages, for: session, urgent: false)
            } else {
                anyOffline = true
            }
        }

        if anyOffline {
            connectAllBoundDevices(reason: "即时同步补连")
        }
    }

    func updateSettings(displayName: String) {
        settings.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JTM黄金锂电"
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        SharedBatteryStore.shared.saveSettings(settings)
        forceReloadWidgets(reason: "更新设置")
        log("已保存设置并通知小组件刷新")
    }

    /// 调试动作：手动开启或关闭灵动岛实时活动
    func startLiveActivityManually() {
        let anyOnline = settings.boundDevices.contains { packConnectionStates[$0.id] == .connected }
        liveActivity.sync(
            multiState: multiState,
            displayName: settings.displayName,
            isAnyPackConnected: anyOnline,
            isInForeground: true,
            forceStart: true
        )
    }

    func stopLiveActivityManually() {
        liveActivity.stopAll(reason: "用户在调试或首页手动关闭")
    }

    func forceReconnectAllForDebug() {
        traceStore.record(.ble, level: .warn, "调试触发：强制重置全部已绑定电池连接")
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            if let p = sessions[uuid]?.peripheral, p.state == .connected {
                centralManager.cancelPeripheralConnection(p)
            }
        }
        connectAllBoundDevices(reason: "调试强制重连")
    }

    func applyDemoSnapshot(soc: Int = 86, charging: Bool = false) {
        let single = BatterySnapshot.demoSample(soc: soc, charging: charging)
        let record = BatteryPackRecord(
            id: "demo-pack-1",
            displayName: "JTM-72V20Ah (演示)",
            snapshot: single,
            isConnected: true
        )
        let state = MultiBatteryState(packs: [record], updatedAt: Date())
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "写入单电演示数据")
        liveActivity.sync(
            multiState: state,
            displayName: settings.displayName,
            isAnyPackConnected: true,
            isInForeground: isInForeground
        )
        log("已写入单电演示数据 (SOC \(soc)%, 充电:\(charging)) 并刷新小组件与灵动岛")
    }

    func applyDemoDualSnapshot(soc1: Int = 88, soc2: Int = 84, charging: Bool = false) {
        let state = MultiBatteryState.demoDualSample(soc1: soc1, soc2: soc2, charging: charging)
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "写入双电演示数据")
        liveActivity.sync(
            multiState: state,
            displayName: settings.displayName,
            isAnyPackConnected: true,
            isInForeground: isInForeground
        )
        log("已写入双电池合并演示数据 (\(soc1)% + \(soc2)% -> 合并 \(state.mergedSnapshot?.soc ?? 0)%) 并刷新小组件与灵动岛")
    }

    func handleScenePhaseChange(isActive: Bool) {
        isInForeground = isActive
        traceStore.record(.lifecycle, level: .info, "App 切换至\(isActive ? "前台" : "后台")")
        let anyOnline = settings.boundDevices.contains { packConnectionStates[$0.id] == .connected }
        if isActive {
            endBackgroundExecutionIfNeeded()
            connectAllBoundDevices(reason: "切回前台")
            ensurePollingTimerRunning()
            liveActivity.handleReturnToForeground(
                multiState: multiState,
                displayName: settings.displayName,
                isAnyPackConnected: anyOnline
            )
        } else {
            assistScanDelayWork?.cancel()
            assistScanDelayWork = nil
            stopAutoDiscoveryScan()
            if let current = multiState {
                SharedBatteryStore.shared.saveMultiState(current)
                forceReloadWidgets(reason: "切入后台")
                liveActivity.sync(
                    multiState: current,
                    displayName: settings.displayName,
                    isAnyPackConnected: anyOnline,
                    isInForeground: false
                )
            }
            armPendingConnectionsForOfflineBoundDevices()
            restartPollingForBackground()
            scheduleBackgroundRefresh()
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundRefreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log("调度后台刷新提示: \(error.localizedDescription)")
        }
    }

    func clearDebugLogs() {
        debugLogs.removeAll()
    }

    // MARK: - CoreBluetooth Options & Background Protection

    private func autoReconnectConnectOptions() -> [String: Any] {
        var options: [String: Any] = [
            CBConnectPeripheralOptionNotifyOnConnectionKey: false,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: false
        ]
        if #available(iOS 17.0, *) {
            // iOS 17+ 系统内核态自动重连：即使 App 被挂起，靠近电池时 bluetoothd 也会第一时间自动拉起链路
            options[CBConnectPeripheralOptionEnableAutoReconnect] = true
        }
        return options
    }

    /// 后台蓝牙唤醒时向系统申请短暂执行窗口，确保两块电池都完成读数与小组件写入再休眠
    private func extendBackgroundExecution(reason: String, duration: TimeInterval = 18.0) {
        guard !isInForeground else { return }
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "JTMBatteryBLESync") { [weak self] in
                self?.endBackgroundExecutionIfNeeded()
            }
            log("后台唤醒保活窗口已开启（\(reason)）")
        }
        backgroundTaskEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.endBackgroundExecutionIfNeeded()
        }
        backgroundTaskEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func endBackgroundExecutionIfNeeded() {
        backgroundTaskEndWork?.cancel()
        backgroundTaskEndWork = nil
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    // MARK: - Seamless State Management (Zero-Flicker Grace Period)

    private func markSessionConnected(_ session: BatterySession) {
        session.gracePeriodWork?.cancel()
        session.gracePeriodWork = nil
        session.pendingReconnectWork?.cancel()
        session.pendingReconnectWork = nil
        session.rawState = .connected
        session.displayState = .connected
        session.reconnectAttempt = 0
        session.consecutiveTimeouts = 0
        packConnectionStates[session.id.uuidString] = .connected
        markPackConnectionInMultiState(idString: session.id.uuidString, isConnected: true)
        refreshAggregateConnectionState()
    }

    /// 瞬断无感缓冲：底层立即重连，UI 在 5 秒内保持已连接显示，绝大多数微断重连完全无感知
    private func enterSeamlessReconnectGrace(for session: BatterySession, targetDisplayState: PackConnectionState) {
        session.rawState = targetDisplayState

        let wasConnected = (session.displayState == .connected)
        if wasConnected {
            session.gracePeriodWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, session.rawState != .connected else { return }
                session.displayState = session.rawState
                self.packConnectionStates[session.id.uuidString] = session.displayState
                self.markPackConnectionInMultiState(idString: session.id.uuidString, isConnected: false)
                self.refreshAggregateConnectionState()
            }
            session.gracePeriodWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seamlessGracePeriod, execute: work)
        } else {
            session.displayState = targetDisplayState
            packConnectionStates[session.id.uuidString] = targetDisplayState
            refreshAggregateConnectionState()
        }
    }

    // MARK: - Connection & Fast Discovery Engine

    private func ensureSession(for id: UUID, displayName: String) -> BatterySession {
        if let existing = sessions[id] {
            existing.displayName = displayName
            return existing
        }
        let created = BatterySession(id: id, displayName: displayName)
        sessions[id] = created
        return created
    }

    @discardableResult
    private func connectBoundDevice(id: UUID, reason: String) -> Bool {
        guard centralManager.state == .poweredOn else { return false }
        let label = boundDevice(for: id)?.displayLabel ?? "JTM电池"
        let session = ensureSession(for: id, displayName: label)

        let peripheral: CBPeripheral? =
            session.peripheral
            ?? peripheralsByID[id]
            ?? centralManager.retrievePeripherals(withIdentifiers: [id]).first

        guard let target = peripheral else {
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
            log("[\(label)] \(reason): 系统缓存未命中，启动自动搜索")
            return false
        }

        peripheralsByID[id] = target
        initiateConnect(peripheral: target, session: session, isReconnect: session.reconnectAttempt > 0)
        return true
    }

    private func initiateConnect(peripheral: CBPeripheral, session: BatterySession, isReconnect: Bool) {
        session.pendingReconnectWork?.cancel()
        session.pendingReconnectWork = nil
        session.peripheral = peripheral
        peripheral.delegate = self

        if peripheral.state == .connected {
            handleConnectedPeripheral(peripheral, session: session)
            return
        }

        // 若已经处于 .connecting（系统 AutoReconnect 已挂起），无需重复打断
        if peripheral.state == .connecting {
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
            return
        }

        enterSeamlessReconnectGrace(for: session, targetDisplayState: isReconnect ? .reconnecting : .connecting)
        centralManager.connect(peripheral, options: autoReconnectConnectOptions())
        log("[\(session.displayName)] 已挂起\(isReconnect ? "无感自动重连" : "快速连接")")
    }

    private func armPendingConnectionsForOfflineBoundDevices() {
        guard centralManager.state == .poweredOn else { return }
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)
            if let p = session.peripheral ?? peripheralsByID[uuid] ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                if p.state == .disconnected {
                    initiateConnect(peripheral: p, session: session, isReconnect: true)
                }
            }
        }
    }

    private func scheduleReconnect(for session: BatterySession, delay: TimeInterval) {
        guard isDeviceBound(session.id), !manualDisconnectIDs.contains(session.id) else { return }
        session.pendingReconnectWork?.cancel()
        enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)

        if delay <= 0.05 {
            // 零延迟同步挂起：确保在后台断链回调返回前，系统内核就已接管重连！
            if centralManager.state == .poweredOn,
               let p = session.peripheral ?? peripheralsByID[session.id] ?? centralManager.retrievePeripherals(withIdentifiers: [session.id]).first {
                initiateConnect(peripheral: p, session: session, isReconnect: true)
            } else if isInForeground {
                startAutoDiscoveryScanIfNeeded(reason: "零延迟重连缓存未命中", force: true)
            }
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.centralManager.state == .poweredOn,
                  self.isDeviceBound(session.id),
                  !self.manualDisconnectIDs.contains(session.id) else { return }

            if let p = session.peripheral ?? self.peripheralsByID[session.id] ?? self.centralManager.retrievePeripherals(withIdentifiers: [session.id]).first {
                self.initiateConnect(peripheral: p, session: session, isReconnect: true)
            } else if self.isInForeground {
                self.startAutoDiscoveryScanIfNeeded(reason: "重连缓存未命中", force: true)
            }
        }
        session.pendingReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 前台快速辅助扫描：若 2.5 秒内仍有已绑定电池未连上，立即静默补扫发现广播包并直连
    private func scheduleForegroundAssistScan() {
        guard isInForeground else { return }
        assistScanDelayWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isInForeground else { return }
            let hasOffline = self.settings.boundDevices.contains { bound in
                guard let uuid = UUID(uuidString: bound.id),
                      !self.manualDisconnectIDs.contains(uuid) else { return false }
                return self.sessions[uuid]?.rawState != .connected
            }
            if hasOffline {
                self.startAutoDiscoveryScanIfNeeded(reason: "快速辅助补连", force: false)
            }
        }
        assistScanDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func startAutoDiscoveryScanIfNeeded(reason: String, force: Bool) {
        guard centralManager.state == .poweredOn,
              isInForeground,
              !isUserScanning,
              !isAutoDiscoveryScanning else { return }
        if !force && Date().timeIntervalSince(lastAutoDiscoveryScanAt) < 12.0 { return }

        lastAutoDiscoveryScanAt = Date()
        isAutoDiscoveryScanning = true
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("静默辅助扫描已绑定电池（\(reason)）...")

        autoScanStopWork?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            self?.stopAutoDiscoveryScan()
        }
        autoScanStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: stopWork)
    }

    private func stopAutoDiscoveryScan() {
        autoScanStopWork?.cancel()
        autoScanStopWork = nil
        guard isAutoDiscoveryScanning else { return }
        isAutoDiscoveryScanning = false
        if !isUserScanning && centralManager.isScanning {
            centralManager.stopScan()
        }
    }

    // MARK: - Fast GATT Caching & Targeted Discovery

    private func handleConnectedPeripheral(_ peripheral: CBPeripheral, session: BatterySession) {
        session.peripheral = peripheral
        peripheral.delegate = self
        session.lastConnectedAt = Date()
        session.lastRxAt = nil
        session.resetLinkState()
        markSessionConnected(session)

        // 首次连接电池时自动请求一次通知权限，保障 15% 低电紧急报警可用
        if alertManager.authorizationStatus == .notDetermined {
            alertManager.requestPermissionIfNeeded()
        }

        // 如果所有已绑定电池都连上了，立刻停扫省电
        let allConnected = settings.boundDevices.allSatisfy { bound in
            guard let uuid = UUID(uuidString: bound.id) else { return true }
            return sessions[uuid]?.rawState == .connected
        }
        if allConnected {
            assistScanDelayWork?.cancel()
            assistScanDelayWork = nil
            stopAutoDiscoveryScan()
        }

        if isInForeground {
            peripheral.readRSSI()
            session.lastRSSIReadAt = Date()
        } else {
            extendBackgroundExecution(reason: "后台蓝牙连上同步")
        }

        attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
    }

    /// 优先复用 iOS 已缓存的 GATT 服务与特征值；无缓存则定向发现目标服务（比全表扫描快 3~5 倍）
    private func attachCachedCharacteristicsOrDiscover(for peripheral: CBPeripheral, session: BatterySession) {
        // 1. 快速路径：检查 peripheral.services 是否已经缓存了读写特征
        if let cachedServices = peripheral.services, !cachedServices.isEmpty {
            for svc in cachedServices {
                guard let chars = svc.characteristics, !chars.isEmpty else { continue }
                extractJBDCharacteristics(from: chars, into: session)
                if session.notifyCharacteristic != nil && session.writeCharacteristic != nil {
                    log("[\(session.displayName)] 命中 GATT 缓存（\(svc.uuid.uuidString)），毫秒级恢复通信")
                    activateNotificationAndStartSync(peripheral: peripheral, session: session)
                    return
                }
            }
        }

        // 2. 定向服务发现：优先查上次记录的 Service UUID，否则查 [FF00, FFE0, FFF0]
        var targetUUIDs: [CBUUID] = []
        if let savedService = boundDevice(for: session.id)?.preferredServiceUUID, !savedService.isEmpty {
            targetUUIDs.append(CBUUID(string: savedService))
        }
        for uuidStr in JBDProtocol.fallbackServiceUUIDs {
            let cbuuid = CBUUID(string: uuidStr)
            if !targetUUIDs.contains(cbuuid) {
                targetUUIDs.append(cbuuid)
            }
        }

        session.fallbackFullServiceScanTried = false
        log("[\(session.displayName)] 蓝牙已连接，定向发现嘉佰达服务...")
        peripheral.discoverServices(targetUUIDs)
    }

    private func extractJBDCharacteristics(from chars: [CBCharacteristic], into session: BatterySession) {
        for char in chars {
            let uuid = char.uuid.uuidString.uppercased()
            if uuid.contains(JBDProtocol.notifyCharacteristicUUID) {
                session.notifyCharacteristic = char
            } else if session.notifyCharacteristic == nil && (char.properties.contains(.notify) || char.properties.contains(.indicate)) {
                session.notifyCharacteristic = char
            }

            if uuid.contains(JBDProtocol.writeCharacteristicUUID) {
                session.writeCharacteristic = char
            } else if session.writeCharacteristic == nil && (char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write)) {
                session.writeCharacteristic = char
            }
        }
    }

    private func savePreferredServiceUUID(_ uuidString: String, for deviceID: UUID) {
        let idStr = deviceID.uuidString
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idStr }) else { return }
        if settings.boundDevices[idx].preferredServiceUUID != uuidString {
            settings.boundDevices[idx].preferredServiceUUID = uuidString
            SharedBatteryStore.shared.saveSettings(settings)
        }
    }

    private func activateNotificationAndStartSync(peripheral: CBPeripheral, session: BatterySession) {
        guard let notifyChar = session.notifyCharacteristic,
              session.writeCharacteristic != nil else { return }

        if notifyChar.isNotifying {
            // 通知早已开启（例如后台状态恢复），立刻入队读取电量！
            if !session.startupSyncScheduled {
                session.startupSyncScheduled = true
                enqueueCommand(.basicInfo, for: session, urgent: true)
                enqueueCommand(.cellVoltages, for: session, urgent: false)
                ensurePollingTimerRunning()
            }
            return
        }

        peripheral.setNotifyValue(true, for: notifyChar)
        log("[\(session.displayName)] 订阅通知特征: \(notifyChar.uuid.uuidString)")

        // 兜底触发：正常会由 didUpdateNotificationStateFor 立刻取消并启动，防止个别模块不回调
        if !session.startupSyncScheduled {
            session.startupSyncScheduled = true
            session.startupFallbackWork?.cancel()
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, session.peripheral?.state == .connected else { return }
                self.enqueueCommand(.basicInfo, for: session, urgent: true)
                self.enqueueCommand(.cellVoltages, for: session, urgent: false)
                self.ensurePollingTimerRunning()
            }
            session.startupFallbackWork = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: fallback)
        }
    }

    // MARK: - Serialized Half-Duplex Command Queue (Zero UART Collisions)

    private func enqueueCommand(_ command: JBDProtocol.Command, for session: BatterySession, urgent: Bool) {
        guard session.peripheral?.state == .connected,
              session.writeCharacteristic != nil else { return }

        // 去重：相同指令已在途或已在队列中，不重复堆积
        if session.inFlightCommand == command || session.commandQueue.contains(command) {
            return
        }

        if urgent {
            session.commandQueue.insert(command, at: 0)
        } else {
            session.commandQueue.append(command)
        }

        pumpCommandQueue(for: session)
    }

    private func pumpCommandQueue(for session: BatterySession) {
        guard session.inFlightCommand == nil,
              session.interCommandDelayWork == nil,
              !session.commandQueue.isEmpty,
              let peripheral = session.peripheral,
              peripheral.state == .connected,
              let writeChar = session.writeCharacteristic else { return }

        let command = session.commandQueue.removeFirst()
        session.inFlightCommand = command
        session.inFlightSentAt = Date()
        session.inFlightRetries = 0

        transmit(command, peripheral: peripheral, writeChar: writeChar, session: session)
    }

    private func transmit(_ command: JBDProtocol.Command, peripheral: CBPeripheral, writeChar: CBCharacteristic, session: BatterySession) {
        let packet = JBDProtocol.buildReadCommand(command)
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(packet, for: writeChar, type: writeType)
        if traceStore.logRawHexFrames {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] TX 0x\(String(format: "%02X", command.rawValue)): \(JBDProtocol.hexString(from: packet))")
        }

        session.commandTimeoutWork?.cancel()
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.handleCommandTimeout(command, for: session)
        }
        session.commandTimeoutWork = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + commandTimeoutSeconds, execute: timeoutWork)
    }

    private func handleCommandTimeout(_ command: JBDProtocol.Command, for session: BatterySession) {
        guard session.inFlightCommand == command,
              let peripheral = session.peripheral,
              peripheral.state == .connected else { return }

        // 清理残帧，避免坏字节阻塞后续解析
        session.frameAssembler.reset()
        session.consecutiveTimeouts += 1

        // 单包丢包：立即重试最多 1 次，实现无缝补包
        if session.inFlightRetries < 1, let writeChar = session.writeCharacteristic {
            session.inFlightRetries += 1
            log("[\(session.displayName)] 0x\(String(format: "%02X", command.rawValue)) 响应超时，无缝补发...")
            transmit(command, peripheral: peripheral, writeChar: writeChar, session: session)
            return
        }

        // 放弃当前帧，释放队列锁
        session.inFlightCommand = nil
        session.inFlightSentAt = nil
        session.inFlightRetries = 0

        // 链路自愈看门狗：
        // 连续 3 次超时 -> 先无感重订阅通知特征；连续 5 次超时 -> 主动刷新 BLE 链路并零延迟秒连
        if session.consecutiveTimeouts == 3, let notifyChar = session.notifyCharacteristic {
            log("[\(session.displayName)] 连续 3 次无回包，重新订阅通知通道自愈...")
            peripheral.setNotifyValue(false, for: notifyChar)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if peripheral.state == .connected {
                    peripheral.setNotifyValue(true, for: notifyChar)
                }
            }
        } else if session.consecutiveTimeouts >= 5 {
            log("[\(session.displayName)] 链路假死自愈：触发无缝重建连接...")
            session.consecutiveTimeouts = 0
            // 注意不加入 manualDisconnectIDs，因此 didDisconnectPeripheral 会零延迟立刻重连！
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }

        scheduleNextQueuePump(for: session)
    }

    private func completeInFlightCommand(expectedCommand: UInt8, for session: BatterySession) {
        session.consecutiveTimeouts = 0
        if session.inFlightCommand?.rawValue == expectedCommand {
            session.commandTimeoutWork?.cancel()
            session.commandTimeoutWork = nil
            session.inFlightCommand = nil
            session.inFlightSentAt = nil
            session.inFlightRetries = 0
            scheduleNextQueuePump(for: session)
        }
    }

    private func scheduleNextQueuePump(for session: BatterySession) {
        guard !session.commandQueue.isEmpty else { return }
        session.interCommandDelayWork?.cancel()
        let delayWork = DispatchWorkItem { [weak self] in
            session.interCommandDelayWork = nil
            self?.pumpCommandQueue(for: session)
        }
        session.interCommandDelayWork = delayWork
        DispatchQueue.main.asyncAfter(deadline: .now() + interCommandGapSeconds, execute: delayWork)
    }

    // MARK: - Polling & Keep-Alive

    private func ensurePollingTimerRunning() {
        if isInForeground {
            startForegroundPolling()
        } else {
            restartPollingForBackground()
        }
    }

    private func startForegroundPolling() {
        let desiredInterval: TimeInterval = isHighRateSamplingNeeded ? 1.0 : 2.5
        currentForegroundPollInterval = desiredInterval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: desiredInterval, repeats: true) { [weak self] _ in
            self?.performPollingTick(isBackground: false)
        }
    }

    /// 骑行或充放电（或调试开启强制 1Hz）时自动提速至 1Hz（每秒采样），驻车空闲时降回 2.5s 省电
    private var isHighRateSamplingNeeded: Bool {
        if traceStore.forceHighRateSampling { return true }
        if rideTelemetry.isActivelyRiding { return true }
        let totalI = abs(multiState?.mergedSnapshot?.current ?? 0)
        return totalI >= 0.5
    }

    private func adjustForegroundPollingRateIfNeeded() {
        guard isInForeground, pollTimer != nil else { return }
        let desired: TimeInterval = isHighRateSamplingNeeded ? 1.0 : 2.5
        if abs(desired - currentForegroundPollInterval) > 0.1 {
            log("采样率自动切换至 \(desired == 1.0 ? "1Hz 高精度模式" : "0.4Hz 待机省电模式")")
            startForegroundPolling()
        }
    }

    private func restartPollingForBackground() {
        pollTimer?.invalidate()
        guard !settings.boundDevices.isEmpty else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: true) { [weak self] _ in
            self?.performPollingTick(isBackground: true)
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func performPollingTick(isBackground: Bool) {
        guard centralManager.state == .poweredOn else { return }
        let now = Date()
        var anyOfflineBound = false

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            guard let peripheral = session.peripheral ?? peripheralsByID[uuid] else {
                anyOfflineBound = true
                continue
            }

            if peripheral.state == .connected {
                if session.writeCharacteristic == nil {
                    attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
                    continue
                }

                // 静默看门狗兜底（防止既无超时也无回包的极端状态）
                if !isBackground,
                   let connectedAt = session.lastConnectedAt,
                   now.timeIntervalSince(session.lastRxAt ?? connectedAt) > 18.0 {
                    log("[\(session.displayName)] 18 秒未收到数据，触发无缝链路刷新...")
                    centralManager.cancelPeripheralConnection(peripheral)
                    continue
                }

                session.pollStep += 1
                enqueueCommand(.basicInfo, for: session, urgent: false)
                let cellModulo = currentForegroundPollInterval <= 1.2 ? 12 : 5
                if !isBackground && session.pollStep % cellModulo == 0 {
                    enqueueCommand(.cellVoltages, for: session, urgent: false)
                }

                // 每 15 秒刷新一次信号强度 RSSI
                if !isBackground && now.timeIntervalSince(session.lastRSSIReadAt) >= 15.0 {
                    peripheral.readRSSI()
                    session.lastRSSIReadAt = now
                }
            } else {
                anyOfflineBound = true
                if peripheral.state == .disconnected && session.pendingReconnectWork == nil {
                    initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
                }
            }
        }

        // 前台若有已绑定电池暂时离线，每 20 秒静默补扫 8 秒，人一靠近即可秒连
        if anyOfflineBound && !isBackground && Date().timeIntervalSince(lastAutoDiscoveryScanAt) >= 20.0 {
            startAutoDiscoveryScanIfNeeded(reason: "定期静默补连离线电池", force: false)
        }
    }

    // MARK: - Frame Parsing & Snapshot Publishing

    private func handleParsedFrame(_ frame: JBDProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        completeInFlightCommand(expectedCommand: frame.command, for: session)
        if traceStore.logRawHexFrames {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] RX 0x\(String(format: "%02X", frame.command)) (\(frame.payload.count)B): \(JBDProtocol.hexString(from: frame.rawData))")
        }

        guard frame.status == 0x00 else {
            log("[\(session.displayName)] BMS 返回错误状态码: 0x\(String(format: "%02X", frame.status))")
            return
        }

        switch frame.command {
        case JBDProtocol.Command.basicInfo.rawValue:
            if let info = JBDProtocol.parseBasicInfo(payload: frame.payload) {
                session.lastBasicInfo = info
                publishUpdatedSnapshot(from: info, cellVoltages: session.lastCellVoltages, for: session)
            } else {
                log("[\(session.displayName)] 0x03 基本信息长度异常: \(frame.payload.count)B")
            }

        case JBDProtocol.Command.cellVoltages.rawValue:
            let cells = JBDProtocol.parseCellVoltages(payload: frame.payload)
            if !cells.isEmpty {
                session.lastCellVoltages = cells
                if let info = session.lastBasicInfo {
                    publishUpdatedSnapshot(from: info, cellVoltages: cells, for: session)
                }
            }

        default:
            break
        }
    }

    private func publishUpdatedSnapshot(from info: JBDProtocol.BasicInfo, cellVoltages: [Double], for session: BatterySession) {
        let idString = session.id.uuidString
        let label = boundDevice(for: session.id)?.displayLabel ?? session.displayName
        let now = Date()

        // 1. 送入高精度软件库仑/能量电量计进行梯形积分与 0.1% 电量融合
        let delta = fuelGauge.ingest(
            packID: idString,
            info: info,
            fallbackCellCount: cellVoltages.count,
            timestamp: now
        )

        let packSnapshot = BatterySnapshot(
            soc: Int(delta.packPreciseSOC.rounded()),
            preciseSOC: (delta.packPreciseSOC * 10.0).rounded() / 10.0,
            voltage: info.voltage,
            current: info.current,
            remainingAh: (delta.packPreciseRemainingAh * 100.0).rounded() / 100.0,
            nominalAh: info.nominalAh > 0 ? info.nominalAh : 20.0,
            cycleCount: info.cycleCount,
            temperatures: info.temperatures,
            cellCount: info.cellCount > 0 ? info.cellCount : cellVoltages.count,
            cellVoltages: cellVoltages,
            chargeMosOn: info.chargeMosOn,
            dischargeMosOn: info.dischargeMosOn,
            protectionMask: info.protectionMask,
            deviceName: label,
            updatedAt: now,
            isDemoData: false,
            peripheralUUID: idString
        )

        var existingPacks = (multiState?.isDemoData == true) ? [] : (multiState?.packs ?? [])
        let record = BatteryPackRecord(
            id: idString,
            displayName: label,
            snapshot: packSnapshot,
            isConnected: true
        )

        if let idx = existingPacks.firstIndex(where: { $0.id == idString }) {
            existingPacks[idx] = record
        } else {
            existingPacks.append(record)
        }

        let orderMap = Dictionary(uniqueKeysWithValues: settings.boundDevices.enumerated().map { ($1.id, $0) })
        existingPacks.sort { lhs, rhs in
            (orderMap[lhs.id] ?? Int.max) < (orderMap[rhs.id] ?? Int.max)
        }

        // 2. 汇总多电池精准总电量、总 Wh 与实时功率，喂给 GPS 自学习续航引擎
        let totals = fuelGauge.combinedTotals(packs: existingPacks)
        let livePacks = existingPacks.filter { $0.isConnected || now.timeIntervalSince($0.snapshot.updatedAt) <= 90 }
        let activePacks = livePacks.isEmpty ? existingPacks : livePacks
        let totalCurrent = activePacks.reduce(0.0) { $0 + $1.snapshot.current }
        let totalPower = activePacks.reduce(0.0) { $0 + $1.snapshot.powerWatts }

        let anyOnline = existingPacks.contains(where: { $0.isConnected })
        let allBoundOnline: Bool = {
            guard !settings.boundDevices.isEmpty else { return anyOnline }
            return settings.boundDevices.allSatisfy { bound in
                guard let uuid = UUID(uuidString: bound.id) else { return false }
                return sessions[uuid]?.rawState == .connected
            }
        }()

        rideTelemetry.ingestBatterySample(
            dischargedWh: delta.dischargedWh,
            dischargedAh: delta.dischargedAh,
            chargedWh: delta.chargedWh,
            dtSeconds: delta.dtSeconds,
            totalCurrent: totalCurrent,
            totalPowerWatts: totalPower,
            mergedPreciseSOC: totals.preciseSOC,
            anyPackOnline: anyOnline,
            allBoundOnline: allBoundOnline
        )

        let fgSnapshot = rideTelemetry.buildFuelGaugeSnapshot(
            gauge: fuelGauge,
            mergedPreciseSOC: totals.preciseSOC,
            totalRemainingWh: totals.remainingWh,
            totalNominalWh: totals.nominalWh
        )

        let newState = MultiBatteryState(packs: existingPacks, updatedAt: now, fuelGauge: fgSnapshot)
        self.multiState = newState
        SharedBatteryStore.shared.saveMultiState(newState)
        adjustForegroundPollingRateIfNeeded()

        // 实时刷新灵动岛（前台自动启动，后台持续更新）
        liveActivity.sync(
            multiState: newState,
            displayName: settings.displayName,
            isAnyPackConnected: anyOnline,
            isInForeground: isInForeground
        )

        // 评估低电量紧急报警通知（默认 <= 15% 触发时效性紧急预警）
        if let merged = newState.mergedSnapshot {
            alertManager.evaluate(
                preciseSOC: totals.preciseSOC,
                estimatedRangeKm: fgSnapshot.estimatedRangeKm,
                voltage: merged.voltage,
                isCharging: merged.chargeState == .charging,
                isDemoData: false
            )
        }

        if delta.dischargedWh > 0.01 || delta.chargedWh > 0.01 {
            traceStore.record(.fuelGauge, level: .debug, "[\(label)] SOC=\(String(format: "%.1f", delta.packPreciseSOC))% V=\(String(format: "%.2f", info.voltage))V I=\(String(format: "%+.2f", info.current))A ΔWh=\(String(format: "%.3f", delta.dischargedWh)) 合并=\(String(format: "%.1f", totals.preciseSOC))% 续航=\(fgSnapshot.estimatedRangeKm)km")
        }

        let mergedSOC = Int(totals.preciseSOC.rounded())
        let packSOCSignature = existingPacks.map { "\($0.id):\($0.snapshot.soc)" }.joined(separator: ",")
        let signature = "\(mergedSOC)|\(fgSnapshot.estimatedRangeKm)|\(existingPacks.count)|\(packSOCSignature)"
        let signatureChanged = (signature != lastWidgetSignature)
        let intervalElapsed = now.timeIntervalSince(lastWidgetReloadAt) >= (isInForeground ? 30.0 : 180.0)

        if signatureChanged || intervalElapsed {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = now
            lastWidgetSignature = signature
            traceStore.record(.widget, level: .info, "刷新小组件: 合并 \(String(format: "%.1f", totals.preciseSOC))% / 续航 \(fgSnapshot.estimatedRangeKm)km (\(String(format: "%.1f", fgSnapshot.effectiveWhPerKm))Wh/km)")
        }
    }

    private func refreshFuelGaugeProjectionFromTelemetry() {
        guard var current = multiState, !current.packs.isEmpty, !current.isDemoData else { return }
        let totals = fuelGauge.combinedTotals(packs: current.packs)
        let fgSnapshot = rideTelemetry.buildFuelGaugeSnapshot(
            gauge: fuelGauge,
            mergedPreciseSOC: totals.preciseSOC,
            totalRemainingWh: totals.remainingWh,
            totalNominalWh: totals.nominalWh
        )
        let oldRange = current.fuelGauge?.estimatedRangeKm
        current.fuelGauge = fgSnapshot
        current.updatedAt = Date()
        self.multiState = current
        SharedBatteryStore.shared.saveMultiState(current)
        adjustForegroundPollingRateIfNeeded()

        let anyOnline = current.packs.contains(where: { $0.isConnected })
        liveActivity.sync(
            multiState: current,
            displayName: settings.displayName,
            isAnyPackConnected: anyOnline,
            isInForeground: isInForeground
        )

        if oldRange != fgSnapshot.estimatedRangeKm, Date().timeIntervalSince(lastWidgetReloadAt) >= 20.0 {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = Date()
        }
    }

    private func markPackConnectionInMultiState(idString: String, isConnected: Bool) {
        guard var current = multiState,
              let idx = current.packs.firstIndex(where: { $0.id == idString }) else { return }
        if current.packs[idx].isConnected != isConnected {
            current.packs[idx].isConnected = isConnected
            multiState = current
            SharedBatteryStore.shared.saveMultiState(current)
        }
    }

    private func forceReloadWidgets(reason: String) {
        WidgetCenter.shared.reloadAllTimelines()
        lastWidgetReloadAt = Date()
        log("触发小组件刷新（\(reason)）")
    }

    private func refreshAggregateConnectionState() {
        switch centralManager.state {
        case .poweredOff:
            connectionState = .bluetoothUnavailable("手机蓝牙已关闭")
            return
        case .unauthorized:
            connectionState = .bluetoothUnavailable("未授予蓝牙权限，请在系统设置开启")
            return
        case .unsupported:
            connectionState = .bluetoothUnavailable("当前设备不支持低功耗蓝牙")
            return
        case .unknown, .resetting:
            connectionState = .bluetoothUnavailable("蓝牙初始化中...")
            return
        case .poweredOn:
            lastErrorMessage = nil
        @unknown default:
            break
        }

        if isUserScanning {
            connectionState = .scanning
            return
        }

        let total = settings.boundDevices.count
        guard total > 0 else {
            connectionState = .disconnected
            return
        }

        let states = settings.boundDevices.map { packConnectionStates[$0.id] ?? .reconnecting }
        let connectedCount = states.filter { $0 == .connected }.count
        let reconnectingCount = states.filter { $0 == .connecting || $0 == .reconnecting }.count

        if connectedCount == total {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connected("已连接 · \(only.displayLabel)")
            } else {
                connectionState = .connected("已连接 \(connectedCount)/\(total) 块电池（稳定在线）")
            }
        } else if connectedCount > 0 {
            let suffix = reconnectingCount > 0 ? " · \(reconnectingCount) 块靠近自动连" : " · \(total - connectedCount) 块已断开"
            connectionState = .connected("已连接 \(connectedCount)/\(total) 块\(suffix)")
        } else if reconnectingCount > 0 {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connecting("靠近自动连 · \(only.displayLabel)")
            } else {
                connectionState = .connecting("靠近自动连 · \(total) 块电池待命")
            }
        } else {
            connectionState = .disconnected
        }
    }

    private func handlePeripheralDisconnected(_ peripheral: CBPeripheral, isSystemReconnecting: Bool, error: Error?) {
        let id = peripheral.identifier
        let idString = id.uuidString
        let label = boundDevice(for: id)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: id, displayName: label)

        session.resetLinkState()
        packRSSIs.removeValue(forKey: idString)

        if !isInForeground {
            extendBackgroundExecution(reason: "后台断链重挂", duration: 8.0)
        }

        let bound = isDeviceBound(id)
        let manual = manualDisconnectIDs.contains(id)

        if !bound || manual {
            session.gracePeriodWork?.cancel()
            session.gracePeriodWork = nil
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[idString] = .disconnected
            markPackConnectionInMultiState(idString: idString, isConnected: false)
            refreshAggregateConnectionState()
            return
        }

        // 记录近期断链频率（仅在前台极端高频抖动时才加 1.2s 节流，后台永远 0 延迟同步重挂！）
        let now = Date()
        session.recentDisconnects.append(now)
        session.recentDisconnects.removeAll(where: { now.timeIntervalSince($0) > 6.0 })
        let isFlapping = isInForeground && session.recentDisconnects.count >= 3

        if isSystemReconnecting {
            log("[\(label)] 链路微断，iOS 内核态自动重连已接管")
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
        } else {
            let delay: TimeInterval = isFlapping ? 1.2 : 0.0
            log("[\(label)] 链路断开（\(error?.localizedDescription ?? "保护板主动断开")），\(delay == 0 ? "0ms 同步重连" : "1.2s 防抖重连")")
            scheduleReconnect(for: session, delay: delay)
        }
    }

    private func isLikelyJBDName(_ name: String, services: [String]) -> Bool {
        if services.contains(where: {
            let up = $0.uppercased()
            return up.contains("FF00") || up.contains("FFE0")
        }) {
            return true
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 识别常见国轩/雅迪/嘉佰达 OEM 蓝牙命名，例如 YD580608A8、YD57291C53
        if lower.hasPrefix("yd") && trimmed.count >= 6 {
            let suffix = lower.dropFirst(2)
            if suffix.allSatisfy({ $0.isHexDigit }) {
                return true
            }
        }

        let keywords = ["jbd", "xiaoxiang", "jtm", "gotion", "bms", "sp24", "sp20", "dp24", "ble", "lithium", "battery"]
        return keywords.contains(where: { lower.contains($0) })
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        debugLogs.insert(line, at: 0)
        if debugLogs.count > 180 {
            debugLogs.removeLast(debugLogs.count - 180)
        }
        traceStore.record(.ble, level: .info, message)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBatteryManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log("系统后台唤醒并恢复多电池状态")
        shouldAutoConnectWhenPoweredOn = true
        if !isInForeground {
            extendBackgroundExecution(reason: "蓝牙状态恢复同步")
        }

        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for restored in peripherals {
                peripheralsByID[restored.identifier] = restored
                let label = boundDevice(for: restored.identifier)?.displayLabel ?? restored.name ?? "JTM电池"
                let session = ensureSession(for: restored.identifier, displayName: label)
                session.peripheral = restored
                restored.delegate = self

                switch restored.state {
                case .connected:
                    session.lastConnectedAt = Date()
                    markSessionConnected(session)
                    log("[\(label)] 恢复在线状态，快速恢复读写通道")
                    attachCachedCharacteristicsOrDiscover(for: restored, session: session)
                case .connecting:
                    enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
                    log("[\(label)] 恢复系统挂起自动重连状态")
                default:
                    enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
                }
            }
        }
        refreshAggregateConnectionState()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("系统蓝牙就绪，自动恢复全部已绑定电池连接")
            shouldAutoConnectWhenPoweredOn = false
            connectAllBoundDevices(reason: "蓝牙就绪自动连接")
        default:
            refreshAggregateConnectionState()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        peripheralsByID[peripheral.identifier] = peripheral

        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advName ?? peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // 命中已绑定电池（UUID 或名称匹配）：立刻秒连！
        if let matchedBound = settings.boundDevices.first(where: {
            $0.id == peripheral.identifier.uuidString || (!name.isEmpty && $0.name.caseInsensitiveCompare(name) == .orderedSame)
        }), let boundUUID = UUID(uuidString: matchedBound.id), !manualDisconnectIDs.contains(boundUUID) {
            let session = ensureSession(for: peripheral.identifier, displayName: matchedBound.displayLabel)
            if peripheral.state == .disconnected {
                log("[\(matchedBound.displayLabel)] 捕捉到广播包（\(RSSI.intValue) dBm），立即直连")
                initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }

        guard isUserScanning, !name.isEmpty else { return }

        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }
        let likelyJBD = isLikelyJBDName(name, services: serviceUUIDs)

        let item = DiscoveredBMSDevice(
            id: peripheral.identifier,
            name: name,
            rssi: RSSI.intValue,
            isLikelyJBD: likelyJBD,
            advertisedServices: serviceUUIDs
        )

        if let index = discoveredDevices.firstIndex(where: { $0.id == item.id }) {
            discoveredDevices[index] = item
        } else {
            discoveredDevices.append(item)
        }

        discoveredDevices.sort { lhs, rhs in
            let lBound = isDeviceBound(lhs.id)
            let rBound = isDeviceBound(rhs.id)
            if lBound != rBound { return lBound }
            if lhs.isLikelyJBD != rhs.isLikelyJBD { return lhs.isLikelyJBD }
            return lhs.rssi > rhs.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        handleConnectedPeripheral(peripheral, session: session)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        let msg = error?.localizedDescription ?? "连接超时"
        log("[\(label)] 本次尝试未连上: \(msg)")

        // 自动重试期间不弹出令人焦虑的错误红条，静默退避重挂
        if isDeviceBound(peripheral.identifier) && !manualDisconnectIDs.contains(peripheral.identifier) {
            session.reconnectAttempt += 1
            let delay = min(8.0, Double(min(session.reconnectAttempt, 4)) * 1.5)
            scheduleReconnect(for: session, delay: delay)
        } else {
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[peripheral.identifier.uuidString] = .disconnected
            lastErrorMessage = "\(label) 连接失败：\(msg)"
            refreshAggregateConnectionState()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        handlePeripheralDisconnected(peripheral, isSystemReconnecting: isReconnecting, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        handlePeripheralDisconnected(peripheral, isSystemReconnecting: false, error: error)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBatteryManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let val = RSSI.intValue
        if val < 0 && val > -120 {
            packRSSIs[peripheral.identifier.uuidString] = val
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 发现服务失败: \(error.localizedDescription)")
            return
        }

        guard let services = peripheral.services, !services.isEmpty else {
            // 若定向发现未命中（极少数非标 OEM 保护板），自动退回一次全表发现
            if !session.fallbackFullServiceScanTried {
                session.fallbackFullServiceScanTried = true
                log("[\(label)] 定向服务未命中，自动切换全量发现...")
                peripheral.discoverServices(nil)
            }
            return
        }

        if let primary = services.first(where: { $0.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) }) {
            savePreferredServiceUUID(primary.uuid.uuidString, for: peripheral.identifier)
            // 对标准 FF00 服务优先定向拉取 FF01/FF02，加速建链
            peripheral.discoverCharacteristics(
                [CBUUID(string: JBDProtocol.notifyCharacteristicUUID), CBUUID(string: JBDProtocol.writeCharacteristicUUID)],
                for: primary
            )
            return
        }

        let preferred = services.filter { svc in
            let up = svc.uuid.uuidString.uppercased()
            return JBDProtocol.fallbackServiceUUIDs.contains(where: { up.contains($0) })
        }
        let nonStandard = services.filter { svc in
            !ignoredStandardServiceUUIDs.contains(svc.uuid.uuidString.uppercased())
        }
        let targets = !preferred.isEmpty ? preferred : (!nonStandard.isEmpty ? nonStandard : services)
        if let firstPreferred = preferred.first {
            savePreferredServiceUUID(firstPreferred.uuid.uuidString, for: peripheral.identifier)
        }
        for service in targets {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 发现特征值失败: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics, !chars.isEmpty else {
            // 若定向查 FF01/FF02 为空，最多回退一次全特征扫描
            if !session.fallbackFullCharScanTried && service.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) {
                session.fallbackFullCharScanTried = true
                peripheral.discoverCharacteristics(nil, for: service)
            }
            return
        }

        extractJBDCharacteristics(from: chars, into: session)

        if session.notifyCharacteristic != nil && session.writeCharacteristic != nil {
            activateNotificationAndStartSync(peripheral: peripheral, session: session)
        } else if !session.fallbackFullCharScanTried && service.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) {
            // 若只命中其中一个，最多补扫一次该服务全部特征
            session.fallbackFullCharScanTried = true
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        if let error {
            log("[\(label)] 订阅通知失败: \(error.localizedDescription)")
            return
        }
        if characteristic.isNotifying && session.writeCharacteristic != nil {
            session.startupFallbackWork?.cancel()
            session.startupFallbackWork = nil
            enqueueCommand(.basicInfo, for: session, urgent: true)
            enqueueCommand(.cellVoltages, for: session, urgent: false)
            ensurePollingTimerRunning()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 通知数据出错: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let frames = session.frameAssembler.append(data)
        for frame in frames {
            handleParsedFrame(frame, for: session)
        }
    }
}
