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
        case .disconnected: return L("已断开")
        case .connecting: return L("连接中...")
        case .reconnecting: return L("靠近自动连")
        case .connected: return L("已连接")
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
        case .disconnected: return L("未绑定电池")
        case .scanning: return L("正在扫描周边电池...")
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
/// - GATT 发现防重入锁 + 单次通知订阅锁 + 同 Service 读写特征配对
/// - 支持嘉佰达 JBD / 达锂 Daly / 极空 JK 多协议自动探测与半双工回显过滤
/// - 独立半双工串行指令队列、超时补包与 5 秒无感断链防抖
private final class BatterySession {
    let id: UUID
    var displayName: String
    var peripheral: CBPeripheral?
    var activeServiceUUID: String?
    var notifyCharacteristic: CBCharacteristic?
    var writeCharacteristic: CBCharacteristic?

    let jbdAssembler = JBDFrameAssembler()
    let dalyAssembler = DalyFrameAssembler()
    let jkAssembler = JKFrameAssembler()

    var activeProtocol: BMSProtocolType = .jbd
    var protocolLocked: Bool = false
    var probeStep: Int = 0
    var preferWriteWithResponse: Bool = false
    var unparsedRxTraceCount: Int = 0

    // Daly 多帧临时缓存
    var dalyVoltage: Double = 0
    var dalyCurrent: Double = 0
    var dalySOC: Int = 0
    var dalyTemps: [Double] = []
    var dalyChargeMos: Bool = true
    var dalyDischargeMos: Bool = true
    var dalyRemAh: Double = 0
    var dalyCellCount: Int = 0
    var dalyCycleCount: Int = 0

    var lastBasicInfo: JBDProtocol.BasicInfo?
    var lastCellVoltages: [Double] = []

    var rawState: PackConnectionState = .disconnected
    var displayState: PackConnectionState = .disconnected

    var connectInitiatedAt: Date?
    var lastConnectedAt: Date?
    var lastRxAt: Date?
    var lastRSSIReadAt: Date = .distantPast
    var pollStep: Int = 0
    var reconnectAttempt: Int = 0
    var recentDisconnects: [Date] = []

    var isDiscoveringGATT: Bool = false
    var notifySubscriptionRequested: Bool = false
    var fallbackFullServiceScanTried: Bool = false
    var fallbackFullCharScanTried: Bool = false
    var startupSyncScheduled: Bool = false

    // 半双工串行指令队列状态
    var commandQueue: [JBDProtocol.Command] = []
    var inFlightCommand: JBDProtocol.Command?
    var inFlightSentAt: Date?
    var inFlightRetries: Int = 0
    var consecutiveTimeouts: Int = 0

    var commandTimeoutWork: DispatchWorkItem?
    var interCommandDelayWork: DispatchWorkItem?
    var startupFallbackWork: DispatchWorkItem?
    var pendingReconnectWork: DispatchWorkItem?
    var gracePeriodWork: DispatchWorkItem?
    /// 主动 cancelPeripheralConnection 后等待 didDisconnectPeripheral 再发起 connect，杜绝异步取消误杀新连接
    var awaitingCancelBeforeReconnect: Bool = false
    /// 是否是在后台挂起的连接（回到前台时 iOS bluetoothd 可能已降级到低占空比，需安全提权一次）
    var armedWhileBackground: Bool = false
    /// 上次前台安全提权重连时间（最少间隔 15s，杜绝死循环）
    var lastForegroundPromoteAt: Date = .distantPast
    /// 上次写入 Trace 的 RSSI 值（变化 >= 6dBm 或首次读取才记日志）
    var lastLoggedRSSI: Int? = nil

    init(id: UUID, displayName: String, preferredProtocol: BMSProtocolType?) {
        self.id = id
        self.displayName = displayName
        if let preferredProtocol {
            self.activeProtocol = preferredProtocol
            self.protocolLocked = true
        }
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
        jbdAssembler.reset()
        dalyAssembler.reset()
        jkAssembler.reset()
        startupSyncScheduled = false
    }

    func resetLinkState() {
        resetTransferState()
        activeServiceUUID = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        isDiscoveringGATT = false
        notifySubscriptionRequested = false
        fallbackFullServiceScanTried = false
        fallbackFullCharScanTried = false
        consecutiveTimeouts = 0
        unparsedRxTraceCount = 0
        if !protocolLocked {
            probeStep = 0
            preferWriteWithResponse = false
        }
    }
}

/// CoreBluetooth 多品牌锂电池无感并发中心管理器
final class BLEBatteryManager: NSObject, ObservableObject {
    static let backgroundRefreshTaskID = "com.jtmbattery.app.refresh"

    private let seamlessGracePeriod: TimeInterval = 5.0
    private let commandTimeoutSeconds: TimeInterval = 3.0
    private let interCommandGapSeconds: TimeInterval = 0.14

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBMSDevice] = []
    @Published var multiState: MultiBatteryState?
    @Published var packConnectionStates: [String: PackConnectionState] = [:]
    @Published var packRSSIs: [String: Int] = [:]
    @Published var settings: BatteryUserSettings
    @Published var debugLogs: [String] = []
    @Published var lastErrorMessage: String?

    let fuelGauge = SoftwareFuelGauge()
    let rideTelemetry = RideTelemetryManager()
    let liveActivity = LiveActivityManager()
    let alertManager = BatteryAlertManager()
    let traceStore = DiagnosticTraceStore.shared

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
                sessions[uuid] = BatterySession(
                    id: uuid,
                    displayName: device.displayLabel,
                    preferredProtocol: device.preferredProtocol
                )
                packConnectionStates[device.id] = .reconnecting
            }
        }

        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.jtmbattery.ble.central.v2",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )

        let store = SharedBatteryStore.shared
        log("多协议无感蓝牙引擎初始化 | 已绑定 \(settings.boundDevices.count) 块电池 | 共享通道: \(store.sharedChannelSummary)")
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

    // MARK: - Public Actions

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            lastErrorMessage = L("请先在系统设置中开启手机蓝牙")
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

    func bindAndConnect(device: DiscoveredBMSDevice) {
        let key = device.id.uuidString
        manualDisconnectIDs.remove(device.id)

        if !settings.boundDevices.contains(where: { $0.id == key }) {
            let newBound = BoundBatteryDevice(
                id: key,
                name: device.name,
                alias: nil,
                preferredServiceUUID: nil,
                preferredProtocol: nil,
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
        var connectOrderIndex = 0

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            manualDisconnectIDs.remove(uuid)
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            if let p = session.peripheral ?? peripheralsByID[uuid], p.state == .connected {
                session.peripheral = p
                p.delegate = self
                markSessionConnected(session)
                liveActivity.cancelDisconnectAutoEnd()
                if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                    enqueueCommand(.basicInfo, for: session, urgent: true)
                } else if !session.isDiscoveringGATT {
                    attachCachedCharacteristicsOrDiscover(for: p, session: session)
                }
                continue
            }

            anyNotYetConnected = true
            // 若该电池此前是在后台挂起（或已卡在 .connecting 超 6 秒），回到前台时安全提权一次：
            // 先 cancel 等待 didDisconnectPeripheral 回调，再发起全新前台高优先级 connect，彻底消除 32 秒低占空比沉睡！
            if isInForeground,
               let existingP = session.peripheral ?? peripheralsByID[uuid],
               existingP.state == .connecting,
               !session.awaitingCancelBeforeReconnect {
                let elapsed = session.connectInitiatedAt.map { Date().timeIntervalSince($0) } ?? 99
                let cooldownOK = Date().timeIntervalSince(session.lastForegroundPromoteAt) >= 15.0
                if (session.armedWhileBackground || elapsed > 6.0) && cooldownOK {
                    promoteStaleConnectingPeripheral(existingP, session: session, reason: "前台唤醒提权")
                    continue
                }
            }

            let delay = Double(connectOrderIndex) * 0.12
            connectOrderIndex += 1
            if delay <= 0.01 {
                if !connectBoundDevice(id: uuid, reason: reason) {
                    missingImmediately = true
                }
            } else {
                // 双电池错峰 120ms 发起连接，避免同一毫秒竞争 iOS 蓝牙 HCI Create Connection 队列
                if peripheralsByID[uuid] == nil && session.peripheral == nil {
                    missingImmediately = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.manualDisconnectIDs.contains(uuid) else { return }
                    _ = self.connectBoundDevice(id: uuid, reason: reason)
                }
            }
        }

        if isInForeground && (missingImmediately || anyNotYetConnected) {
            // 拉起 3.5 秒硬件 UUID 过滤短扫：只唤醒 iOS 蓝牙控制器高频前台扫描窗口，连齐即停、绝不取消正在握手的连接
            startAutoDiscoveryScanIfNeeded(
                reason: missingImmediately ? "缓存未命中定向扫描" : "前台射频高频唤醒",
                force: true,
                targetedServicesOnly: !missingImmediately
            )
        }

        ensurePollingTimerRunning()
        refreshAggregateConnectionState()
    }

    func reconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.remove(uuid)
        if let session = sessions[uuid], let p = session.peripheral, p.state == .connecting || p.state == .connected {
            // 安全异步重置：先标记等待 cancel 完成，由 didDisconnectPeripheral（或 0.35s 兜底）再重新发起 connect
            session.awaitingCancelBeforeReconnect = true
            centralManager.cancelPeripheralConnection(p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, session.awaitingCancelBeforeReconnect else { return }
                session.awaitingCancelBeforeReconnect = false
                if !self.connectBoundDevice(id: uuid, reason: "手动重连") && self.isInForeground {
                    self.startAutoDiscoveryScanIfNeeded(reason: "手动重连扫描", force: true)
                }
            }
            return
        }
        if !connectBoundDevice(id: uuid, reason: "手动重连") && isInForeground {
            startAutoDiscoveryScanIfNeeded(reason: "手动重连扫描", force: true)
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
        checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: true)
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
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.displayName = trimmed.isEmpty ? "" : trimmed
        SharedBatteryStore.shared.saveSettings(settings)
        forceReloadWidgets(reason: "更新设置")
        log("已保存设置并通知小组件刷新")
    }

    func startLiveActivityManually() {
        let anyOnline = settings.boundDevices.contains { packConnectionStates[$0.id] == .connected }
        liveActivity.sync(
            multiState: multiState,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: anyOnline,
            isInForeground: true,
            forceStart: true
        )
    }

    func stopLiveActivityManually() {
        liveActivity.stopAll(reason: "用户在调试或首页手动关闭")
    }

    func forceReconnectAllForDebug() {
        traceStore.record(.ble, level: .warn, "调试触发：强制重置全部已绑定电池连接与协议探测")
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            if let session = sessions[uuid] {
                session.protocolLocked = false
                session.probeStep = 0
                if let p = session.peripheral, p.state != .disconnected {
                    centralManager.cancelPeripheralConnection(p)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.connectAllBoundDevices(reason: "调试强制重连")
        }
    }

    func applyDemoSnapshot(soc: Int = 86, charging: Bool = false) {
        let single = BatterySnapshot.demoSample(soc: soc, charging: charging)
        let record = BatteryPackRecord(
            id: "demo-pack-1",
            displayName: "锂电池 #1 (演示)",
            snapshot: single,
            isConnected: true
        )
        let state = MultiBatteryState(packs: [record], updatedAt: Date())
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "写入单电演示数据")
        liveActivity.sync(
            multiState: state,
            displayName: settings.localizedDisplayName,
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
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: true,
            isInForeground: isInForeground
        )
        log("已写入双电池合并演示数据 (\(soc1)% + \(soc2)% -> 合并 \(state.mergedSnapshot?.soc ?? 0)%) 并刷新小组件与灵动岛")
    }

    func handleScenePhaseChange(isActive: Bool) {
        isInForeground = isActive
        traceStore.record(.lifecycle, level: .info, "App 切换至\(isActive ? "前台" : "后台")")
        let anyOnline = settings.boundDevices.contains { bound in
            guard let u = UUID(uuidString: bound.id) else { return false }
            return sessions[u]?.rawState == .connected
        }
        if isActive {
            endBackgroundExecutionIfNeeded()
            connectAllBoundDevices(reason: "切回前台")
            ensurePollingTimerRunning()
            alertManager.clearBackgroundConnectNotification(resetLatch: true)
            liveActivity.handleReturnToForeground(
                multiState: multiState,
                displayName: settings.localizedDisplayName,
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
                    displayName: settings.localizedDisplayName,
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
            options[CBConnectPeripheralOptionEnableAutoReconnect] = true
        }
        return options
    }

    private func extendBackgroundExecution(reason: String, duration: TimeInterval = 18.0) {
        guard !isInForeground else { return }
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "BatteryBLESync") { [weak self] in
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

    // MARK: - Seamless State Management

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
        let created = BatterySession(
            id: id,
            displayName: displayName,
            preferredProtocol: boundDevice(for: id)?.preferredProtocol
        )
        sessions[id] = created
        return created
    }

    @discardableResult
    private func connectBoundDevice(id: UUID, reason: String) -> Bool {
        guard centralManager.state == .poweredOn else { return false }
        let label = boundDevice(for: id)?.displayLabel ?? "锂电池"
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

        // 防止对已经连接且正在发现 GATT 或已就绪的外设重复调用 handleConnectedPeripheral！
        if peripheral.state == .connected {
            markSessionConnected(session)
        liveActivity.cancelDisconnectAutoEnd()
        alertManager.cancelScheduledBackgroundConnectClear()
            if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                enqueueCommand(.basicInfo, for: session, urgent: true)
            } else if !session.isDiscoveringGATT {
                attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
            }
            return
        }

        if peripheral.state == .connecting {
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
            return
        }

        session.connectInitiatedAt = Date()
        session.armedWhileBackground = !isInForeground
        enterSeamlessReconnectGrace(for: session, targetDisplayState: isReconnect ? .reconnecting : .connecting)
        centralManager.connect(peripheral, options: autoReconnectConnectOptions())
        log("[\(session.displayName)] 已挂起\(isReconnect ? "无感自动重连" : "快速连接")")
    }

    /// 异步安全提权：把沉睡在 iOS 后台低占空比队列里的 .connecting 外设重新提权到前台最高优先级
    private func promoteStaleConnectingPeripheral(_ peripheral: CBPeripheral, session: BatterySession, reason: String) {
        guard !session.awaitingCancelBeforeReconnect else { return }
        session.lastForegroundPromoteAt = Date()
        session.awaitingCancelBeforeReconnect = true
        session.armedWhileBackground = false
        log("[\(session.displayName)] \(reason)：安全重置后台低速排队，切回前台秒连")
        centralManager.cancelPeripheralConnection(peripheral)
        // 兜底：若 0.35s 未收到 didDisconnectPeripheral，自动恢复连接
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, session.awaitingCancelBeforeReconnect else { return }
            session.awaitingCancelBeforeReconnect = false
            if !self.manualDisconnectIDs.contains(session.id) {
                self.initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }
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

    private func scheduleForegroundAssistScan() {
        guard isInForeground else { return }
        assistScanDelayWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isInForeground else { return }
            let hasUnarmedOffline = self.settings.boundDevices.contains { bound in
                guard let uuid = UUID(uuidString: bound.id),
                      !self.manualDisconnectIDs.contains(uuid) else { return false }
                let session = self.sessions[uuid]
                let state = session?.peripheral?.state
                // 仅当设备不在 .connected 且不是正在 .connecting（例如系统缓存丢失或回退到 .disconnected）时才扫，绝不打断弱信号握手
                return state != .connected && state != .connecting
            }
            if hasUnarmedOffline {
                self.startAutoDiscoveryScanIfNeeded(reason: "补找离线电池", force: false)
            }
        }
        assistScanDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: work)
    }

    private func startAutoDiscoveryScanIfNeeded(reason: String, force: Bool, targetedServicesOnly: Bool = true) {
        guard centralManager.state == .poweredOn,
              isInForeground,
              !isUserScanning,
              !isAutoDiscoveryScanning else { return }
        if !force && Date().timeIntervalSince(lastAutoDiscoveryScanAt) < 18.0 { return }

        lastAutoDiscoveryScanAt = Date()
        isAutoDiscoveryScanning = true
        let serviceFilter: [CBUUID]? = targetedServicesOnly
            ? JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
            : nil
        // 3.5 秒轻量短扫：硬件 UUID 过滤下把 iOS 蓝牙射频拉至前台高占空比，连齐瞬间即停扫
        centralManager.scanForPeripherals(
            withServices: serviceFilter,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("短时高频辅助扫描（\(reason)）...")

        autoScanStopWork?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            self?.stopAutoDiscoveryScan()
        }
        autoScanStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: stopWork)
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

    // MARK: - Fast GATT Caching & Same-Service Targeted Discovery

    private func handleConnectedPeripheral(_ peripheral: CBPeripheral, session: BatterySession) {
        session.peripheral = peripheral
        peripheral.delegate = self
        session.lastConnectedAt = Date()
        session.lastRxAt = nil
        session.resetLinkState()
        markSessionConnected(session)
        liveActivity.cancelDisconnectAutoEnd()
        alertManager.cancelScheduledBackgroundConnectClear()

        if alertManager.authorizationStatus == .notDetermined {
            alertManager.requestPermissionIfNeeded()
        }

        let allConnected = settings.boundDevices.allSatisfy { bound in
            guard let uuid = UUID(uuidString: bound.id) else { return true }
            return sessions[uuid]?.rawState == .connected
        }
        if allConnected {
            assistScanDelayWork?.cancel()
            assistScanDelayWork = nil
            stopAutoDiscoveryScan()
        } else {
            // 确保其余尚未挂起的离线电池处于 pending connect 状态
            armPendingConnectionsForOfflineBoundDevices()
            // 若另一块电池在 3.5 秒后仍未连上（例如被 iOS 降级到低占空比槽位），执行一次异步安全提权 + 短扫
            if isInForeground {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                    self?.promoteLaggingSecondPackIfNeeded()
                }
            }
        }

        if isInForeground {
            peripheral.readRSSI()
            session.lastRSSIReadAt = Date()
        } else {
            extendBackgroundExecution(reason: "后台蓝牙连上同步")
        }

        attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
    }

    private func promoteLaggingSecondPackIfNeeded() {
        guard centralManager.state == .poweredOn, isInForeground else { return }
        let now = Date()
        var promotedAny = false
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)
            guard session.rawState != .connected, !session.awaitingCancelBeforeReconnect else { continue }
            guard now.timeIntervalSince(session.lastForegroundPromoteAt) >= 15.0 else { continue }
            if let p = session.peripheral ?? peripheralsByID[uuid] ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                peripheralsByID[uuid] = p
                if p.state == .connecting,
                   let initAt = session.connectInitiatedAt,
                   now.timeIntervalSince(initAt) >= 4.0 {
                    promoteStaleConnectingPeripheral(p, session: session, reason: "加速第二块电池同步上线")
                    promotedAny = true
                } else if p.state == .disconnected {
                    initiateConnect(peripheral: p, session: session, isReconnect: true)
                    promotedAny = true
                }
            }
        }
        if promotedAny {
            startAutoDiscoveryScanIfNeeded(reason: "加速第二块电池", force: true, targetedServicesOnly: true)
        }
    }

    private func attachCachedCharacteristicsOrDiscover(for peripheral: CBPeripheral, session: BatterySession) {
        guard !session.isDiscoveringGATT else { return }

        // 1. 快速路径：优先从已有缓存服务中找同一服务下成对的读写特征
        if let cachedServices = peripheral.services, !cachedServices.isEmpty {
            if let matched = findBestCharacteristicPair(in: cachedServices) {
                session.activeServiceUUID = matched.service.uuid.uuidString
                session.notifyCharacteristic = matched.notify
                session.writeCharacteristic = matched.write
                log("[\(session.displayName)] 命中 GATT 缓存（\(matched.service.uuid.uuidString)），毫秒级恢复通信")
                activateNotificationAndStartSync(peripheral: peripheral, session: session)
                return
            }
        }

        // 2. 极速单服务发现：若已记住该电池的主服务（如 FF00），仅查这 1 个 UUID，减少 75% 弱信号空口交互！
        var targetUUIDs: [CBUUID] = []
        if let savedService = boundDevice(for: session.id)?.preferredServiceUUID, !savedService.isEmpty {
            targetUUIDs = [CBUUID(string: savedService)]
        } else {
            targetUUIDs = JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
        }

        session.isDiscoveringGATT = true
        session.fallbackFullServiceScanTried = false
        log("[\(session.displayName)] 蓝牙已连接，定向发现 BMS 服务...")
        peripheral.discoverServices(targetUUIDs)
    }

    private func findBestCharacteristicPair(in services: [CBService]) -> (service: CBService, notify: CBCharacteristic, write: CBCharacteristic)? {
        let ordered = prioritizeServices(services)
        for service in ordered {
            guard let chars = service.characteristics, !chars.isEmpty else { continue }
            if let pair = extractPairedCharacteristics(from: chars) {
                return (service, pair.notify, pair.write)
            }
        }
        return nil
    }

    private func prioritizeServices(_ services: [CBService]) -> [CBService] {
        func score(_ svc: CBService) -> Int {
            let u = svc.uuid.uuidString.uppercased()
            if u.contains(JBDProtocol.primaryServiceUUID) { return 0 }
            if u.contains("6E400001") { return 1 }
            if u.contains("FFE0") { return 2 }
            if u.contains("FFF0") { return 3 }
            if ignoredStandardServiceUUIDs.contains(u) { return 99 }
            return 10
        }
        return services.sorted { score($0) < score($1) }
    }

    private func extractPairedCharacteristics(from chars: [CBCharacteristic]) -> (notify: CBCharacteristic, write: CBCharacteristic)? {
        var notifyChar: CBCharacteristic?
        var writeChar: CBCharacteristic?

        for char in chars {
            let uuid = char.uuid.uuidString.uppercased()
            if uuid.contains(JBDProtocol.notifyCharacteristicUUID) || uuid.contains("6E400003") {
                notifyChar = char
            } else if notifyChar == nil && (char.properties.contains(.notify) || char.properties.contains(.indicate)) {
                notifyChar = char
            }

            if uuid.contains(JBDProtocol.writeCharacteristicUUID) || uuid.contains("6E400002") {
                writeChar = char
            } else if writeChar == nil && (char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write)) {
                writeChar = char
            }
        }

        if let n = notifyChar, let w = writeChar {
            return (n, w)
        }
        return nil
    }

    private func savePreferredServiceUUID(_ uuidString: String, for deviceID: UUID) {
        let idStr = deviceID.uuidString
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idStr }) else { return }
        if settings.boundDevices[idx].preferredServiceUUID != uuidString {
            settings.boundDevices[idx].preferredServiceUUID = uuidString
            SharedBatteryStore.shared.saveSettings(settings)
        }
    }

    private func savePreferredProtocol(_ proto: BMSProtocolType, for deviceID: UUID) {
        let idStr = deviceID.uuidString
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idStr }) else { return }
        if settings.boundDevices[idx].preferredProtocol != proto {
            settings.boundDevices[idx].preferredProtocol = proto
            SharedBatteryStore.shared.saveSettings(settings)
        }
    }

    private func activateNotificationAndStartSync(peripheral: CBPeripheral, session: BatterySession) {
        guard let notifyChar = session.notifyCharacteristic,
              session.writeCharacteristic != nil else { return }

        session.isDiscoveringGATT = false

        if notifyChar.isNotifying {
            if !session.startupSyncScheduled {
                session.startupSyncScheduled = true
                enqueueCommand(.basicInfo, for: session, urgent: true)
                if isInForeground && session.protocolLocked {
                    enqueueCommand(.cellVoltages, for: session, urgent: false)
                }
                ensurePollingTimerRunning()
            }
            return
        }

        // 单次订阅防重入：绝不在多服务回调时重复轰炸 setNotifyValue
        if !session.notifySubscriptionRequested {
            session.notifySubscriptionRequested = true
            peripheral.setNotifyValue(true, for: notifyChar)
            log("[\(session.displayName)] 订阅通知特征: \(notifyChar.uuid.uuidString) (协议:\(session.activeProtocol.displayName))")
        }

        if !session.startupSyncScheduled {
            session.startupSyncScheduled = true
            session.startupFallbackWork?.cancel()
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, session.peripheral?.state == .connected else { return }
                self.enqueueCommand(.basicInfo, for: session, urgent: true)
                if self.isInForeground && session.protocolLocked {
                    self.enqueueCommand(.cellVoltages, for: session, urgent: false)
                }
                self.ensurePollingTimerRunning()
            }
            session.startupFallbackWork = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: fallback)
        }
    }

    // MARK: - Serialized Multi-Protocol Command Queue

    private func enqueueCommand(_ command: JBDProtocol.Command, for session: BatterySession, urgent: Bool) {
        guard session.peripheral?.state == .connected,
              session.writeCharacteristic != nil else { return }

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

    private func buildPackets(for command: JBDProtocol.Command, protocolType: BMSProtocolType) -> [Data] {
        switch protocolType {
        case .jbd:
            return [JBDProtocol.buildReadCommand(command)]
        case .daly:
            if command == .basicInfo {
                return [DalyProtocol.buildReadCommand(.socVoltageCurrent)]
            } else {
                return [DalyProtocol.buildReadCommand(.mosAndCapacity)]
            }
        case .jk:
            return [JKProtocol.buildCellInfoCommand()]
        }
    }

    private func resolvedWriteType(for writeChar: CBCharacteristic, session: BatterySession) -> CBCharacteristicWriteType {
        let supportsWithout = writeChar.properties.contains(.writeWithoutResponse)
        let supportsWith = writeChar.properties.contains(.write)
        if session.preferWriteWithResponse && supportsWith {
            return .withResponse
        }
        if supportsWithout {
            return .withoutResponse
        }
        return .withResponse
    }

    private func transmit(_ command: JBDProtocol.Command, peripheral: CBPeripheral, writeChar: CBCharacteristic, session: BatterySession) {
        let packets = buildPackets(for: command, protocolType: session.activeProtocol)
        let writeType = resolvedWriteType(for: writeChar, session: session)
        for packet in packets {
            peripheral.writeValue(packet, for: writeChar, type: writeType)
            if traceStore.logRawHexFrames || !session.protocolLocked {
                traceStore.record(.proto, level: .debug, "[\(session.displayName)] TX(\(session.activeProtocol.rawValue),\(writeType == .withResponse ? "WR" : "WNR")): \(JBDProtocol.hexString(from: packet))")
            }
        }

        session.commandTimeoutWork?.cancel()
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.handleCommandTimeout(command, for: session)
        }
        session.commandTimeoutWork = timeoutWork
        let rssi = packRSSIs[session.id.uuidString] ?? -60
        let effectiveTimeout: TimeInterval = (rssi < -85 || !isInForeground) ? 3.8 : commandTimeoutSeconds
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutWork)
    }

    private func handleCommandTimeout(_ command: JBDProtocol.Command, for session: BatterySession) {
        guard session.inFlightCommand == command,
              let peripheral = session.peripheral,
              peripheral.state == .connected else { return }

        session.jbdAssembler.reset()
        session.dalyAssembler.reset()
        session.jkAssembler.reset()
        session.consecutiveTimeouts += 1

        // 若尚未锁定协议（例如接入了达锂 / 极空 / Nordic UART 特殊模块），自动轮询探测协议与写入模式！
        if !session.protocolLocked, let writeChar = session.writeCharacteristic {
            session.probeStep += 1
            let supportsBothWriteModes = writeChar.properties.contains(.write) && writeChar.properties.contains(.writeWithoutResponse)

            switch session.probeStep % 5 {
            case 1 where supportsBothWriteModes:
                session.activeProtocol = .jbd
                session.preferWriteWithResponse = !session.preferWriteWithResponse
                traceStore.record(.proto, level: .info, "[\(session.displayName)] 自动探测：切换 JBD 写入模式为 \(session.preferWriteWithResponse ? "withResponse" : "withoutResponse")")
            case 2:
                session.activeProtocol = .daly
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] 自动探测：尝试达锂 Daly BMS 协议 (0xA5 40 90)")
            case 3:
                session.activeProtocol = .jk
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] 自动探测：尝试极空 JK-BMS 协议 (AA 55 90 EB)")
            case 4:
                session.activeProtocol = .daly
                session.preferWriteWithResponse = true
                traceStore.record(.proto, level: .info, "[\(session.displayName)] 自动探测：尝试达锂 Daly (withResponse)")
            default:
                session.activeProtocol = .jbd
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] 自动探测：回到嘉佰达 JBD 协议")
            }

            session.inFlightCommand = nil
            session.inFlightSentAt = nil
            session.inFlightRetries = 0
            enqueueCommand(.basicInfo, for: session, urgent: true)
            return
        }

        // 已锁定协议的单包超时：补发 1 次
        if session.inFlightRetries < 1, let writeChar = session.writeCharacteristic {
            session.inFlightRetries += 1
            log("[\(session.displayName)] 0x\(String(format: "%02X", command.rawValue)) 响应超时，无缝补发...")
            transmit(command, peripheral: peripheral, writeChar: writeChar, session: session)
            return
        }

        session.inFlightCommand = nil
        session.inFlightSentAt = nil
        session.inFlightRetries = 0

        if session.consecutiveTimeouts == 3, let notifyChar = session.notifyCharacteristic {
            log("[\(session.displayName)] 连续 3 次无回包，重新订阅通知通道自愈...")
            peripheral.setNotifyValue(false, for: notifyChar)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if peripheral.state == .connected {
                    peripheral.setNotifyValue(true, for: notifyChar)
                }
            }
        } else if session.consecutiveTimeouts >= 6 {
            log("[\(session.displayName)] 链路假死自愈：触发无缝重建连接...")
            session.consecutiveTimeouts = 0
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }

        scheduleNextQueuePump(for: session)
    }

    private func completeInFlightCommand(for session: BatterySession) {
        session.consecutiveTimeouts = 0
        session.commandTimeoutWork?.cancel()
        session.commandTimeoutWork = nil
        session.inFlightCommand = nil
        session.inFlightSentAt = nil
        session.inFlightRetries = 0
        scheduleNextQueuePump(for: session)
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

        for (packIndex, bound) in settings.boundDevices.enumerated() {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            guard let peripheral = session.peripheral ?? peripheralsByID[uuid] else {
                continue
            }

            if peripheral.state == .connected {
                if session.writeCharacteristic == nil {
                    if !session.isDiscoveringGATT {
                        attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
                    }
                    continue
                }

                if !isBackground && session.protocolLocked,
                   let connectedAt = session.lastConnectedAt,
                   now.timeIntervalSince(session.lastRxAt ?? connectedAt) > 20.0 {
                    log("[\(session.displayName)] 20 秒未收到数据，触发无缝链路刷新...")
                    centralManager.cancelPeripheralConnection(peripheral)
                    continue
                }

                session.pollStep += 1
                let staggerDelay = Double(packIndex) * 0.25
                let weakSignal = (packRSSIs[bound.id] ?? -60) < -85
                let cellModulo = (currentForegroundPollInterval <= 1.2 || weakSignal) ? 12 : 5
                let shouldPollCells = !isBackground && session.protocolLocked && session.pollStep % cellModulo == 0

                if staggerDelay <= 0.01 {
                    enqueueCommand(.basicInfo, for: session, urgent: false)
                    if shouldPollCells {
                        enqueueCommand(.cellVoltages, for: session, urgent: false)
                    }
                } else {
                    // 多电池错峰 250ms 发包，避免同时争抢蓝牙连接时隙导致其中一块响应变慢
                    DispatchQueue.main.asyncAfter(deadline: .now() + staggerDelay) { [weak self] in
                        guard let self, session.peripheral?.state == .connected else { return }
                        self.enqueueCommand(.basicInfo, for: session, urgent: false)
                        if shouldPollCells {
                            self.enqueueCommand(.cellVoltages, for: session, urgent: false)
                        }
                    }
                }

                if !isBackground && now.timeIntervalSince(session.lastRSSIReadAt) >= 15.0 {
                    peripheral.readRSSI()
                    session.lastRSSIReadAt = now
                }
            } else {
                if peripheral.state == .disconnected && session.pendingReconnectWork == nil && !session.awaitingCancelBeforeReconnect {
                    initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
                }
            }
        }

        let anyMissingPeripheral = settings.boundDevices.contains { bound in
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { return false }
            let p = sessions[uuid]?.peripheral ?? peripheralsByID[uuid]
            return p == nil || p?.state == .disconnected
        }
        if anyMissingPeripheral && !isBackground && Date().timeIntervalSince(lastAutoDiscoveryScanAt) >= 25.0 {
            startAutoDiscoveryScanIfNeeded(reason: "补连离线电池", force: false)
        }
    }

    // MARK: - Multi-Protocol Frame Handling & Snapshot Publishing

    private func handleIncomingData(_ data: Data, for session: BatterySession) {
        if traceStore.logRawHexFrames {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] RAW RX (\(data.count)B): \(JBDProtocol.hexString(from: data))")
        }

        var decodedAny = false

        // 1. 尝试嘉佰达 JBD 解析（自动静默过滤 DD A5 ... 77 半双工回显）
        let jbdResult = session.jbdAssembler.append(data)
        if jbdResult.droppedEchoes > 0 {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] 过滤半双工 TX 回显 (\(jbdResult.droppedEchoes) 帧)")
        }
        for frame in jbdResult.frames {
            decodedAny = true
            lockProtocol(.jbd, for: session)
            handleParsedJBDFrame(frame, for: session)
        }

        // 2. 尝试达锂 Daly 解析
        let dalyFrames = session.dalyAssembler.append(data)
        for frame in dalyFrames {
            decodedAny = true
            lockProtocol(.daly, for: session)
            handleParsedDalyFrame(frame, for: session)
        }

        // 3. 尝试极空 JK 解析
        let jkFrames = session.jkAssembler.append(data)
        for parsed in jkFrames {
            decodedAny = true
            lockProtocol(.jk, for: session)
            session.lastRxAt = Date()
            completeInFlightCommand(for: session)
            session.lastBasicInfo = parsed.basicInfo
            session.lastCellVoltages = parsed.cellVoltages
            publishUpdatedSnapshot(from: parsed.basicInfo, cellVoltages: parsed.cellVoltages, for: session)
        }

        // 未锁定协议前，始终把前 6 包未识别的原始 RX Hex 记录进 Trace，方便一键排查未知协议
        if !decodedAny && !session.protocolLocked && jbdResult.droppedEchoes == 0 && session.unparsedRxTraceCount < 6 {
            session.unparsedRxTraceCount += 1
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] 未识别原始 RX (\(data.count)B): \(JBDProtocol.hexString(from: data))")
        }
    }

    private func lockProtocol(_ proto: BMSProtocolType, for session: BatterySession) {
        if !session.protocolLocked || session.activeProtocol != proto {
            session.activeProtocol = proto
            session.protocolLocked = true
            savePreferredProtocol(proto, for: session.id)
            log("[\(session.displayName)] 已识别并锁定协议: \(proto.displayName)")
        }
    }

    private func handleParsedJBDFrame(_ frame: JBDProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        if session.inFlightCommand?.rawValue == frame.command {
            completeInFlightCommand(for: session)
        }

        guard frame.status == 0x00 else {
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] JBD 状态码非 0: cmd=0x\(String(format: "%02X", frame.command)) status=0x\(String(format: "%02X", frame.status))")
            return
        }

        switch frame.command {
        case JBDProtocol.Command.basicInfo.rawValue:
            if let info = JBDProtocol.parseBasicInfo(payload: frame.payload) {
                session.lastBasicInfo = info
                publishUpdatedSnapshot(from: info, cellVoltages: session.lastCellVoltages, for: session)
            } else {
                traceStore.record(.proto, level: .warn, "[\(session.displayName)] JBD 0x03 长度异常: \(frame.payload.count)B")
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

    private func handleParsedDalyFrame(_ frame: DalyProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        completeInFlightCommand(for: session)

        let p = frame.payload
        guard p.count >= 8 else { return }

        switch frame.command {
        case DalyProtocol.Command.socVoltageCurrent.rawValue:
            session.dalyVoltage = Double(JBDProtocol.readUInt16(p, at: 0)) / 10.0
            let rawCurrent = Int(JBDProtocol.readUInt16(p, at: 4))
            session.dalyCurrent = Double(rawCurrent - 30000) / 10.0
            let socTenths = Double(JBDProtocol.readUInt16(p, at: 6)) / 10.0
            session.dalySOC = max(0, min(100, Int(socTenths.rounded())))

            let estNomAh = session.dalyRemAh > 0 && session.dalySOC > 5
                ? (session.dalyRemAh / (Double(session.dalySOC) / 100.0))
                : 20.0
            let remAh = session.dalyRemAh > 0 ? session.dalyRemAh : (estNomAh * Double(session.dalySOC) / 100.0)
            let info = JBDProtocol.BasicInfo(
                voltage: session.dalyVoltage,
                current: session.dalyCurrent,
                remainingAh: (remAh * 100).rounded() / 100.0,
                nominalAh: (estNomAh * 100).rounded() / 100.0,
                cycleCount: session.dalyCycleCount,
                protectionMask: 0,
                softwareVersion: 0,
                soc: session.dalySOC,
                chargeMosOn: session.dalyChargeMos,
                dischargeMosOn: session.dalyDischargeMos,
                cellCount: session.dalyCellCount,
                temperatures: session.dalyTemps
            )
            session.lastBasicInfo = info
            publishUpdatedSnapshot(from: info, cellVoltages: session.lastCellVoltages, for: session)

        case DalyProtocol.Command.minMaxTemp.rawValue:
            let maxT = Double(Int(p[p.startIndex]) - 40)
            let minT = Double(Int(p[p.startIndex + 2]) - 40)
            session.dalyTemps = [maxT, minT].filter { $0 > -50 && $0 < 130 }

        case DalyProtocol.Command.mosAndCapacity.rawValue:
            session.dalyChargeMos = p[p.startIndex + 1] != 0
            session.dalyDischargeMos = p[p.startIndex + 2] != 0
            let b4 = UInt32(p[p.startIndex + 4])
            let b5 = UInt32(p[p.startIndex + 5])
            let b6 = UInt32(p[p.startIndex + 6])
            let b7 = UInt32(p[p.startIndex + 7])
            let remMah = (b4 << 24) | (b5 << 16) | (b6 << 8) | b7
            session.dalyRemAh = Double(remMah) / 1000.0

        case DalyProtocol.Command.statusInfo.rawValue:
            session.dalyCellCount = Int(p[p.startIndex])
            session.dalyCycleCount = Int(JBDProtocol.readUInt16(p, at: 5))

        default:
            break
        }
    }

    private func publishUpdatedSnapshot(from info: JBDProtocol.BasicInfo, cellVoltages: [Double], for session: BatterySession) {
        let idString = session.id.uuidString
        let label = boundDevice(for: session.id)?.displayLabel ?? session.displayName
        let now = Date()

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

        liveActivity.sync(
            multiState: newState,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: anyOnline,
            isInForeground: isInForeground
        )

        if let merged = newState.mergedSnapshot {
            alertManager.evaluate(
                preciseSOC: totals.preciseSOC,
                estimatedRangeKm: fgSnapshot.estimatedRangeKm,
                voltage: merged.voltage,
                isCharging: merged.chargeState == .charging,
                isDemoData: false
            )

            // 后台自动连上且灵动岛尚未开启时，发一条静音轻提示通知，点一下进前台 0ms 秒开灵动岛
            if !isInForeground && anyOnline && !liveActivity.isRunning && traceStore.autoStartLiveActivity {
                alertManager.notifyBackgroundConnectedIfNeeded(
                    preciseSOC: totals.preciseSOC,
                    estimatedRangeKm: fgSnapshot.estimatedRangeKm,
                    voltage: merged.voltage,
                    isCharging: merged.chargeState == .charging
                )
            }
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
            displayName: settings.localizedDisplayName,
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
        traceStore.record(.widget, level: .info, "触发小组件刷新（\(reason)）")
    }

    private func refreshAggregateConnectionState() {
        switch centralManager.state {
        case .poweredOff:
            connectionState = .bluetoothUnavailable(L("手机蓝牙已关闭"))
            return
        case .unauthorized:
            connectionState = .bluetoothUnavailable(L("未授予蓝牙权限，请在系统设置开启"))
            return
        case .unsupported:
            connectionState = .bluetoothUnavailable(L("当前设备不支持低功耗蓝牙"))
            return
        case .unknown, .resetting:
            connectionState = .bluetoothUnavailable(L("蓝牙初始化中..."))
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
                connectionState = .connected(LF("已连接 · %@", only.displayLabel))
            } else {
                connectionState = .connected(LF("已连接 %lld/%lld 块电池", connectedCount, total))
            }
        } else if connectedCount > 0 {
            let suffix = reconnectingCount > 0
                ? LF(" · %lld 块自动连中", reconnectingCount)
                : LF(" · %lld 块离线", total - connectedCount)
            connectionState = .connected(LF("在线 %lld/%lld%@", connectedCount, total, suffix))
        } else if reconnectingCount > 0 {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connecting(LF("靠近自动连 · %@", only.displayLabel))
            } else {
                connectionState = .connecting(LF("靠近自动连 · %lld 块待命", total))
            }
        } else {
            connectionState = .disconnected
        }
    }

    private func handlePeripheralDisconnected(_ peripheral: CBPeripheral, isSystemReconnecting: Bool, error: Error?) {
        let id = peripheral.identifier
        let idString = id.uuidString
        let label = boundDevice(for: id)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: id, displayName: label)

        session.resetLinkState()
        packRSSIs.removeValue(forKey: idString)

        if !isInForeground {
            // 留足 24 秒后台保活窗口：确保 18 秒断连确认 + 结束灵动岛 XPC 调用可靠完成
            extendBackgroundExecution(reason: "后台断链重挂与灵动岛清理", duration: 24.0)
        }

        // 若是我们主动触发的“先 cancel 后 reconnect”，此时 cancel 已彻底完成，安全发起全新连接！
        if session.awaitingCancelBeforeReconnect {
            session.awaitingCancelBeforeReconnect = false
            log("[\(label)] 旧连接已清理，发起全新直连")
            initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            return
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
            checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: manual)
            return
        }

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

        checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: false)
    }

    private func checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: Bool) {
        guard multiState?.isDemoData != true else { return }
        let anyRawConnected = settings.boundDevices.contains { bound in
            guard let u = UUID(uuidString: bound.id) else { return false }
            return sessions[u]?.rawState == .connected
        }
        if !anyRawConnected {
            let grace: TimeInterval = immediate ? 0.0 : 18.0
            liveActivity.scheduleDisconnectAutoEnd(
                graceSeconds: grace,
                reason: immediate ? "已断开蓝牙，立即关闭灵动岛" : "离开车辆蓝牙断开超 18 秒，自动关闭灵动岛"
            )
            alertManager.scheduleClearBackgroundConnectNotification(after: grace)
        }
    }

    private func isLikelyJBDName(_ name: String, services: [String]) -> Bool {
        if services.contains(where: {
            let up = $0.uppercased()
            return up.contains("FF00") || up.contains("FFE0") || up.contains("FFF0") || up.contains("6E400001")
        }) {
            return true
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if lower.hasPrefix("yd") && trimmed.count >= 6 {
            let suffix = lower.dropFirst(2)
            if suffix.allSatisfy({ $0.isHexDigit }) {
                return true
            }
        }

        let keywords = ["jbd", "xiaoxiang", "daly", "dl-", "jk-", "jk_", "ant-", "bms", "sp24", "sp20", "dp24", "lithium", "battery", "lifepo4"]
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
                let label = boundDevice(for: restored.identifier)?.displayLabel ?? restored.name ?? "锂电池"
                let session = ensureSession(for: restored.identifier, displayName: label)
                session.peripheral = restored
                restored.delegate = self

                switch restored.state {
                case .connected:
                    session.lastConnectedAt = Date()
                    markSessionConnected(session)
        liveActivity.cancelDisconnectAutoEnd()
        alertManager.cancelScheduledBackgroundConnectClear()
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
        case .poweredOff:
            for bound in settings.boundDevices {
                if let u = UUID(uuidString: bound.id) {
                    sessions[u]?.rawState = .disconnected
                    sessions[u]?.displayState = .disconnected
                    packConnectionStates[bound.id] = .disconnected
                }
            }
            if multiState?.isDemoData != true {
                liveActivity.stopAll(reason: "手机蓝牙已关闭，自动关闭灵动岛")
                alertManager.clearBackgroundConnectNotification(resetLatch: true)
            }
            refreshAggregateConnectionState()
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

        // 命中已绑定电池：仅当状态为 .disconnected 时才发起直连；
        // 绝不对已经 .connecting 的外设调用 cancelPeripheralConnection + connect（否则异步 cancel 会在 1ms 后误杀刚发起的新连接，导致弱信号下反复断连死循环！）
        if let matchedBound = settings.boundDevices.first(where: {
            $0.id == peripheral.identifier.uuidString || (!name.isEmpty && $0.name.caseInsensitiveCompare(name) == .orderedSame)
        }), let boundUUID = UUID(uuidString: matchedBound.id), !manualDisconnectIDs.contains(boundUUID) {
            let session = ensureSession(for: peripheral.identifier, displayName: matchedBound.displayLabel)
            if peripheral.state == .disconnected && !session.awaitingCancelBeforeReconnect {
                log("[\(matchedBound.displayLabel)] 捕捉到广播（\(RSSI.intValue) dBm），立即直连")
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
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        handleConnectedPeripheral(peripheral, session: session)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        let msg = error?.localizedDescription ?? "连接超时"
        log("[\(label)] 本次尝试未连上: \(msg)")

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
            if let session = sessions[peripheral.identifier] {
                if session.lastLoggedRSSI == nil || abs((session.lastLoggedRSSI ?? val) - val) >= 6 {
                    session.lastLoggedRSSI = val
                    log("[\(session.displayName)] 蓝牙信号 RSSI = \(val) dBm")
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            session.isDiscoveringGATT = false
            log("[\(label)] 发现服务失败: \(error.localizedDescription)")
            return
        }

        guard let services = peripheral.services, !services.isEmpty else {
            if !session.fallbackFullServiceScanTried {
                session.fallbackFullServiceScanTried = true
                log("[\(label)] 定向服务未命中，自动切换全量发现...")
                peripheral.discoverServices(nil)
            } else {
                session.isDiscoveringGATT = false
                log("[\(label)] 全量扫描未发现任何可用服务")
            }
            return
        }

        let ordered = prioritizeServices(services)
        let uuidList = ordered.map { $0.uuid.uuidString }.joined(separator: ", ")
        log("[\(label)] 发现服务列表: \(uuidList)")

        // 优先锁定已知 BMS 服务（FF00 > Nordic UART 6E400001 > FFE0 > FFF0），避免多服务混乱
        if let primary = ordered.first(where: { $0.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) }) {
            savePreferredServiceUUID(primary.uuid.uuidString, for: peripheral.identifier)
            peripheral.discoverCharacteristics(
                [CBUUID(string: JBDProtocol.notifyCharacteristicUUID), CBUUID(string: JBDProtocol.writeCharacteristicUUID)],
                for: primary
            )
            return
        }

        if let nus = ordered.first(where: { $0.uuid.uuidString.uppercased().contains("6E400001") }) {
            savePreferredServiceUUID(nus.uuid.uuidString, for: peripheral.identifier)
            peripheral.discoverCharacteristics(
                [CBUUID(string: JBDProtocol.nordicUARTWriteUUID), CBUUID(string: JBDProtocol.nordicUARTNotifyUUID)],
                for: nus
            )
            return
        }

        let nonStandard = ordered.filter { !ignoredStandardServiceUUIDs.contains($0.uuid.uuidString.uppercased()) }
        let targets = nonStandard.isEmpty ? ordered : nonStandard
        for service in targets {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 发现特征失败 (\(service.uuid.uuidString)): \(error.localizedDescription)")
            return
        }

        // 若已经锁定了可用读写通道，忽略其他无关服务的特征回调（杜绝重复订阅轰炸）
        if session.notifyCharacteristic != nil && session.writeCharacteristic != nil {
            return
        }

        guard let chars = service.characteristics, !chars.isEmpty else {
            if !session.fallbackFullCharScanTried {
                session.fallbackFullCharScanTried = true
                peripheral.discoverCharacteristics(nil, for: service)
            }
            return
        }

        let charDesc = chars.map { "\($0.uuid.uuidString)(p=\($0.properties.rawValue))" }.joined(separator: ", ")
        log("[\(label)] 服务 \(service.uuid.uuidString) 特征: \(charDesc)")

        if let pair = extractPairedCharacteristics(from: chars) {
            session.activeServiceUUID = service.uuid.uuidString
            session.notifyCharacteristic = pair.notify
            session.writeCharacteristic = pair.write
            savePreferredServiceUUID(service.uuid.uuidString, for: peripheral.identifier)
            activateNotificationAndStartSync(peripheral: peripheral, session: session)
        } else if !session.fallbackFullCharScanTried {
            session.fallbackFullCharScanTried = true
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        if let error {
            log("[\(label)] 订阅通知失败: \(error.localizedDescription)")
            return
        }
        if characteristic.isNotifying && session.writeCharacteristic != nil {
            session.startupFallbackWork?.cancel()
            session.startupFallbackWork = nil
            enqueueCommand(.basicInfo, for: session, urgent: true)
            // 后台仅拉取 43B 核心状态帧 (0x03)，省掉 55B 电芯表减少弱信号超时；前台再补拉 24 串电芯电压
            if isInForeground && session.protocolLocked {
                enqueueCommand(.cellVoltages, for: session, urgent: false)
            }
            ensurePollingTimerRunning()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "锂电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 通知数据出错: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        handleIncomingData(data, for: session)
    }
}
