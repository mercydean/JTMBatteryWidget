import BackgroundTasks
import CoreBluetooth
import Foundation
import SwiftUI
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
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .reconnecting: return "自动重连中..."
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
        case .disconnected: return "未连接"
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

/// 单块电池独立的蓝牙会话上下文（允许双电池/多电池并发连接、独立重组分包与心跳监控）
private final class BatterySession {
    let id: UUID
    var displayName: String
    var peripheral: CBPeripheral?
    var notifyCharacteristic: CBCharacteristic?
    var writeCharacteristic: CBCharacteristic?
    let frameAssembler = JBDFrameAssembler()
    var lastBasicInfo: JBDProtocol.BasicInfo?
    var lastCellVoltages: [Double] = []
    var state: PackConnectionState = .disconnected
    var lastConnectedAt: Date?
    var lastTxAt: Date?
    var lastRxAt: Date?
    var pollStep: Int = 0
    var reconnectAttempt: Int = 0
    var initialSyncTriggered: Bool = false
    var pendingReconnectWork: DispatchWorkItem?
    var lastError: String?

    init(id: UUID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    func resetLinkState() {
        notifyCharacteristic = nil
        writeCharacteristic = nil
        frameAssembler.reset()
        initialSyncTriggered = false
        lastTxAt = nil
    }
}

/// CoreBluetooth 多电池并发中心管理器（支持双电池合并电量、断线自动重连、僵尸连接看门狗、后台状态恢复与小组件同步）
final class BLEBatteryManager: NSObject, ObservableObject {
    static let backgroundRefreshTaskID = "com.jtmbattery.app.refresh"

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBMSDevice] = []
    @Published var multiState: MultiBatteryState?
    @Published var packConnectionStates: [String: PackConnectionState] = [:]
    @Published var settings: BatteryUserSettings
    @Published var debugLogs: [String] = []
    @Published var lastErrorMessage: String?

    /// 兼容视图读取合并后的总快照
    var snapshot: BatterySnapshot? {
        multiState?.mergedSnapshot
    }

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var sessions: [UUID: BatterySession] = [:]
    private var manualDisconnectIDs: Set<UUID> = []

    private var pollTimer: Timer?
    private var autoScanStopWork: DispatchWorkItem?
    private var isUserScanning: Bool = false
    private var isAutoDiscoveryScanning: Bool = false
    private var lastAutoDiscoveryScanAt: Date = .distantPast

    private var lastWidgetReloadAt: Date = .distantPast
    private var lastWidgetSignature: String = ""
    private var isInForeground: Bool = true
    private var shouldAutoConnectWhenPoweredOn: Bool = true

    private let ignoredStandardServiceUUIDs: Set<String> = ["1800", "1801", "180A", "180F"]

    override init() {
        self.settings = SharedBatteryStore.shared.loadSettings()
        self.multiState = SharedBatteryStore.shared.loadMultiState()
        super.init()

        // 预创建所有已绑定电池的会话记录
        for device in settings.boundDevices {
            if let uuid = UUID(uuidString: device.id) {
                sessions[uuid] = BatterySession(id: uuid, displayName: device.displayLabel)
                packConnectionStates[device.id] = .disconnected
            }
        }

        // 注册蓝牙状态恢复标识，配合 UIBackgroundModes=bluetooth-central 实现后台保持连接与唤醒
        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.jtmbattery.ble.central.v2",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )

        let store = SharedBatteryStore.shared
        log("初始化完成 | 已绑定 \(settings.boundDevices.count) 块电池 | 共享通道: \(store.sharedChannelSummary)")
        if !store.hasAnySharedChannel {
            log("警告: AppGroup(\(store.activeAppGroupID)) 与 Keychain(status=\(store.keychainProbeStatus)) 均未就绪")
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

        // 很多嘉佰达/YD 蓝牙模块广播包不含 FF00，必须不限制 service UUID 全量扫描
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

    /// 绑定并连接新电池（保留已绑定的其他电池连接，支持双电池/多电池同时在线）
    func bindAndConnect(device: DiscoveredBMSDevice) {
        let key = device.id.uuidString
        manualDisconnectIDs.remove(device.id)

        if !settings.boundDevices.contains(where: { $0.id == key }) {
            let newBound = BoundBatteryDevice(
                id: key,
                name: device.name,
                alias: nil,
                addedAt: Date()
            )
            settings.boundDevices.append(newBound)
            // 同步更新旧字段以保持向下兼容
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
    }

    /// 解除绑定单块电池并断开连接
    func unbindDevice(idString: String) {
        if let uuid = UUID(uuidString: idString) {
            manualDisconnectIDs.insert(uuid)
            if let session = sessions[uuid] {
                session.pendingReconnectWork?.cancel()
                session.pendingReconnectWork = nil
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

    /// 重命名单块电池的显示别名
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

    /// 自动连接所有已绑定的电池（三层策略：系统已连外设 -> 缓存 UUID 直连 -> 自动兜底扫描）
    func connectAllBoundDevices(reason: String = "自动连接") {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }
        guard !settings.boundDevices.isEmpty else {
            refreshAggregateConnectionState()
            return
        }

        // 第 1 层：尝试领回系统已经保持连接的嘉佰达外设
        let serviceUUIDs = JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        for p in systemConnected where isDeviceBound(p.identifier) {
            peripheralsByID[p.identifier] = p
        }

        var missingAnyPeripheral = false
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            manualDisconnectIDs.remove(uuid)
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            if let p = session.peripheral, p.state == .connected {
                session.state = .connected
                packConnectionStates[bound.id] = .connected
                if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                    sendReadSequence(for: session)
                } else {
                    p.delegate = self
                    p.discoverServices(nil)
                }
                continue
            }

            if !connectBoundDevice(id: uuid, reason: reason) {
                missingAnyPeripheral = true
            }
        }

        // 第 3 层：如果某些已绑定电池未被 iOS 缓存命中，自动执行一次短暂静默扫描来发现并连接
        if missingAnyPeripheral && isInForeground {
            startAutoDiscoveryScanIfNeeded(reason: "缓存未命中已绑定电池")
        }

        ensurePollingTimerRunning()
        refreshAggregateConnectionState()
    }

    func reconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.remove(uuid)
        if !connectBoundDevice(id: uuid, reason: "手动重连") && isInForeground {
            startAutoDiscoveryScanIfNeeded(reason: "重连扫描")
        }
    }

    func disconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.insert(uuid)
        if let session = sessions[uuid] {
            session.pendingReconnectWork?.cancel()
            session.pendingReconnectWork = nil
            if let p = session.peripheral {
                centralManager.cancelPeripheralConnection(p)
            }
            session.resetLinkState()
            session.state = .disconnected
            packConnectionStates[idString] = .disconnected
            markPackConnectionInMultiState(idString: idString, isConnected: false)
        }
        log("已手动断开电池: \(idString)")
        refreshAggregateConnectionState()
    }

    func disconnectAll() {
        for bound in settings.boundDevices {
            disconnectDevice(idString: bound.id)
        }
        stopPolling()
    }

    func requestImmediateSync() {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }

        var hasConnected = false
        var hasOffline = false

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  let session = sessions[uuid] else {
                hasOffline = true
                continue
            }
            if session.peripheral?.state == .connected,
               session.writeCharacteristic != nil {
                hasConnected = true
                sendReadSequence(for: session)
            } else {
                hasOffline = true
            }
        }

        if hasOffline || !hasConnected {
            connectAllBoundDevices(reason: "触发立即同步")
        }
    }

    func updateSettings(displayName: String, fullRangeKm: Double) {
        settings.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JTM黄金锂电"
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.fullRangeKm = max(10, min(500, fullRangeKm))
        SharedBatteryStore.shared.saveSettings(settings)
        forceReloadWidgets(reason: "更新设置")
        log("已保存设置并通知小组件刷新")
    }

    /// 写入单电池或双电池演示数据，立即验证主 App 与桌面/锁屏小组件显示效果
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
        log("已写入单电演示数据 (SOC \(soc)%, 充电:\(charging)) 并触发小组件刷新")
    }

    func applyDemoDualSnapshot(soc1: Int = 88, soc2: Int = 84, charging: Bool = false) {
        let state = MultiBatteryState.demoDualSample(soc1: soc1, soc2: soc2, charging: charging)
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "写入双电演示数据")
        log("已写入双电池合并演示数据 (\(soc1)% + \(soc2)% -> 合并 \(state.mergedSnapshot?.soc ?? 0)%) 并刷新小组件")
    }

    func handleScenePhaseChange(isActive: Bool) {
        isInForeground = isActive
        if isActive {
            connectAllBoundDevices(reason: "回到前台")
            ensurePollingTimerRunning()
        } else {
            stopAutoDiscoveryScan()
            if let current = multiState {
                SharedBatteryStore.shared.saveMultiState(current)
                forceReloadWidgets(reason: "进入后台")
            }
            // 保持所有已绑定电池的蓝牙连接或挂起自动重连，并安排后台刷新任务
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
            // 模拟器或后台刷新关闭时忽略报错，不打断主流程
            log("调度后台刷新提示: \(error.localizedDescription)")
        }
    }

    func clearDebugLogs() {
        debugLogs.removeAll()
    }

    // MARK: - Private Connection & Watchdog Helpers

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
            session.state = .reconnecting
            packConnectionStates[id.uuidString] = .reconnecting
            log("[\(label)] \(reason): 系统缓存未命中，等待扫描发现")
            refreshAggregateConnectionState()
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

        session.state = isReconnect ? .reconnecting : .connecting
        packConnectionStates[session.id.uuidString] = session.state
        refreshAggregateConnectionState()

        // CoreBluetooth connect 无超时限制，挂起后靠近电动车时系统会自动建立连接并唤醒 App
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: false,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: false
        ])
        log("[\(session.displayName)] 发起\(isReconnect ? "自动重连" : "连接")...")
    }

    private func armPendingConnectionsForOfflineBoundDevices() {
        guard centralManager.state == .poweredOn else { return }
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)
            if let p = session.peripheral ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                if p.state == .disconnected {
                    initiateConnect(peripheral: p, session: session, isReconnect: true)
                }
            }
        }
    }

    private func scheduleReconnect(for session: BatterySession, delay: TimeInterval) {
        guard isDeviceBound(session.id), !manualDisconnectIDs.contains(session.id) else { return }
        session.pendingReconnectWork?.cancel()
        session.state = .reconnecting
        packConnectionStates[session.id.uuidString] = .reconnecting
        refreshAggregateConnectionState()

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.centralManager.state == .poweredOn,
                  self.isDeviceBound(session.id),
                  !self.manualDisconnectIDs.contains(session.id) else { return }

            if let p = session.peripheral ?? self.centralManager.retrievePeripherals(withIdentifiers: [session.id]).first {
                self.initiateConnect(peripheral: p, session: session, isReconnect: true)
            } else if self.isInForeground {
                self.startAutoDiscoveryScanIfNeeded(reason: "重连未命中缓存")
            }
        }
        session.pendingReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startAutoDiscoveryScanIfNeeded(reason: String) {
        guard centralManager.state == .poweredOn,
              isInForeground,
              !isUserScanning,
              !isAutoDiscoveryScanning else { return }
        guard Date().timeIntervalSince(lastAutoDiscoveryScanAt) >= 12.0 else { return }

        lastAutoDiscoveryScanAt = Date()
        isAutoDiscoveryScanning = true
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("自动后台寻找已绑定电池（\(reason)）...")

        autoScanStopWork?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            self?.stopAutoDiscoveryScan()
        }
        autoScanStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: stopWork)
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

    private func ensurePollingTimerRunning() {
        if isInForeground {
            startForegroundPolling()
        } else {
            restartPollingForBackground()
        }
    }

    private func startForegroundPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.performPollingTick(isBackground: false)
        }
    }

    private func restartPollingForBackground() {
        pollTimer?.invalidate()
        guard !settings.boundDevices.isEmpty else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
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
        var needsDiscoveryScan = false

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            guard let peripheral = session.peripheral else {
                needsDiscoveryScan = true
                continue
            }

            if peripheral.state == .connected {
                guard session.writeCharacteristic != nil else { continue }

                // 心跳看门狗：如果已发指令但长时间无回包，先重试订阅，仍无响应则重建连接
                if !isBackground, let txAt = session.lastTxAt {
                    let lastAlive = session.lastRxAt ?? session.lastConnectedAt ?? txAt
                    let silence = now.timeIntervalSince(lastAlive)
                    if silence > 32.0 {
                        log("[\(session.displayName)] 超过 32 秒无数据回应，正在重置连接...")
                        session.lastTxAt = nil
                        centralManager.cancelPeripheralConnection(peripheral)
                        continue
                    } else if silence > 18.0, let notifyChar = session.notifyCharacteristic {
                        log("[\(session.displayName)] 18 秒无回包，重新订阅通知并重试读取...")
                        peripheral.setNotifyValue(true, for: notifyChar)
                    }
                }

                session.pollStep += 1
                if !isBackground && session.pollStep % 4 == 0 {
                    sendCommand(.cellVoltages, for: session)
                } else {
                    sendCommand(.basicInfo, for: session)
                }
            } else if peripheral.state == .disconnected && session.pendingReconnectWork == nil {
                initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }

        if needsDiscoveryScan && !isBackground && Date().timeIntervalSince(lastAutoDiscoveryScanAt) >= 25.0 {
            startAutoDiscoveryScanIfNeeded(reason: "定期搜索离线已绑定电池")
        }
    }

    private func sendReadSequence(for session: BatterySession) {
        sendCommand(.basicInfo, for: session)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.sendCommand(.cellVoltages, for: session)
        }
    }

    private func sendCommand(_ command: JBDProtocol.Command, for session: BatterySession) {
        guard let peripheral = session.peripheral,
              peripheral.state == .connected,
              let writeChar = session.writeCharacteristic else { return }

        let packet = JBDProtocol.buildReadCommand(command)
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(packet, for: writeChar, type: writeType)
        session.lastTxAt = Date()
        log("[\(session.displayName)] TX [0x\(String(format: "%02X", command.rawValue))]: \(JBDProtocol.hexString(from: packet))")
    }

    private func handleParsedFrame(_ frame: JBDProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        log("[\(session.displayName)] RX [0x\(String(format: "%02X", frame.command))] (\(frame.payload.count)B)")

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
                log("[\(session.displayName)] 0x03 基本信息长度异常: \(frame.payload.count) 字节")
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

        let packSnapshot = BatterySnapshot(
            soc: info.soc,
            voltage: info.voltage,
            current: info.current,
            remainingAh: info.remainingAh,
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

        // 若此前是演示数据，收到真实蓝牙数据时清空演示条目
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

        // 按用户绑定顺序排列多块电池
        let orderMap = Dictionary(uniqueKeysWithValues: settings.boundDevices.enumerated().map { ($1.id, $0) })
        existingPacks.sort { lhs, rhs in
            (orderMap[lhs.id] ?? Int.max) < (orderMap[rhs.id] ?? Int.max)
        }

        let newState = MultiBatteryState(packs: existingPacks, updatedAt: now)
        self.multiState = newState
        SharedBatteryStore.shared.saveMultiState(newState)

        // 节流刷新 WidgetKit（合并 SOC、任意单块 SOC、电池数量变化，或达到时间间隔时触发）
        let mergedSOC = newState.mergedSnapshot?.soc ?? -1
        let packSOCSignature = existingPacks.map { "\($0.id):\($0.snapshot.soc)" }.joined(separator: ",")
        let signature = "\(mergedSOC)|\(existingPacks.count)|\(packSOCSignature)"
        let signatureChanged = (signature != lastWidgetSignature)
        let intervalElapsed = now.timeIntervalSince(lastWidgetReloadAt) >= (isInForeground ? 30.0 : 180.0)

        if signatureChanged || intervalElapsed {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = now
            lastWidgetSignature = signature
            log("已同步小组件: 合并 \(mergedSOC)% (\(existingPacks.count)块电池) | 通道: \(SharedBatteryStore.shared.sharedChannelSummary)")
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
            break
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

        let states = settings.boundDevices.map { packConnectionStates[$0.id] ?? .disconnected }
        let connectedCount = states.filter { $0 == .connected }.count
        let connectingCount = states.filter { $0 == .connecting || $0 == .reconnecting }.count

        if connectedCount == total {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connected("已连接 · \(only.displayLabel)")
            } else {
                connectionState = .connected("已连接 \(connectedCount)/\(total) 块电池（合并在线）")
            }
        } else if connectedCount > 0 {
            let suffix = connectingCount > 0 ? " · \(connectingCount) 块自动重连中" : " · \(total - connectedCount) 块离线"
            connectionState = .connected("已连接 \(connectedCount)/\(total) 块\(suffix)")
        } else if connectingCount > 0 {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connecting("正在自动连接 \(only.displayLabel)...")
            } else {
                connectionState = .connecting("正在自动连接 \(total) 块电池...")
            }
        } else {
            connectionState = .disconnected
        }
    }

    private func handleConnectedPeripheral(_ peripheral: CBPeripheral, session: BatterySession) {
        session.peripheral = peripheral
        peripheral.delegate = self
        session.reconnectAttempt = 0
        session.lastConnectedAt = Date()
        session.lastRxAt = nil
        session.lastError = nil
        session.resetLinkState()
        session.state = .connected
        packConnectionStates[session.id.uuidString] = .connected
        markPackConnectionInMultiState(idString: session.id.uuidString, isConnected: true)
        lastErrorMessage = nil
        refreshAggregateConnectionState()

        // 如果所有已绑定电池都连上了，停止自动兜底扫描
        let allConnected = settings.boundDevices.allSatisfy { packConnectionStates[$0.id] == .connected }
        if allConnected {
            stopAutoDiscoveryScan()
        }

        log("[\(session.displayName)] 蓝牙已连接，开始发现服务...")
        peripheral.discoverServices(nil)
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
        if debugLogs.count > 160 {
            debugLogs.removeLast(debugLogs.count - 160)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBatteryManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log("系统后台唤醒并恢复蓝牙状态")
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for restored in peripherals {
                peripheralsByID[restored.identifier] = restored
                let label = boundDevice(for: restored.identifier)?.displayLabel ?? restored.name ?? "JTM电池"
                let session = ensureSession(for: restored.identifier, displayName: label)
                session.peripheral = restored
                restored.delegate = self

                switch restored.state {
                case .connected:
                    session.state = .connected
                    session.lastConnectedAt = Date()
                    packConnectionStates[restored.identifier.uuidString] = .connected
                    log("[\(label)] 恢复已连接状态，重新发现服务与特征")
                    restored.discoverServices(nil)
                case .connecting:
                    session.state = .reconnecting
                    packConnectionStates[restored.identifier.uuidString] = .reconnecting
                    log("[\(label)] 恢复自动重连挂起状态")
                default:
                    session.state = .disconnected
                    packConnectionStates[restored.identifier.uuidString] = .disconnected
                }
            }
        }
        refreshAggregateConnectionState()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("系统蓝牙已就绪")
            if shouldAutoConnectWhenPoweredOn {
                shouldAutoConnectWhenPoweredOn = false
                connectAllBoundDevices(reason: "蓝牙启动自动连接")
            } else {
                refreshAggregateConnectionState()
            }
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

        // 如果是已绑定电池（通过 UUID 或名称匹配），且当前未连接、非手动断开，立刻自动连接！
        if let matchedBound = settings.boundDevices.first(where: {
            $0.id == peripheral.identifier.uuidString || (!name.isEmpty && $0.name.caseInsensitiveCompare(name) == .orderedSame)
        }), let boundUUID = UUID(uuidString: matchedBound.id), !manualDisconnectIDs.contains(boundUUID) {
            // 若 UUID 发生变化（极少见），保持按当前扫描到的外设发起连接
            let session = ensureSession(for: peripheral.identifier, displayName: matchedBound.displayLabel)
            if peripheral.state == .disconnected && session.state != .connecting {
                log("[\(matchedBound.displayLabel)] 扫描发现已绑定电池，立即自动连接")
                initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }

        // 手动扫描列表展示所有带名称的周边设备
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

        // 排序：已绑定优先 -> 疑似 JBD/YD 电池优先 -> 信号强度从强到弱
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
        let msg = error?.localizedDescription ?? "未知连接错误"
        session.lastError = msg
        session.state = .disconnected
        packConnectionStates[peripheral.identifier.uuidString] = .disconnected
        lastErrorMessage = "\(label) 连接失败：\(msg)"
        log("[\(label)] 连接失败: \(msg)")

        if isDeviceBound(peripheral.identifier) && !manualDisconnectIDs.contains(peripheral.identifier) {
            session.reconnectAttempt += 1
            let delay = min(15.0, pow(2.0, Double(min(session.reconnectAttempt, 4))))
            log("[\(label)] \(Int(delay)) 秒后自动重试连接...")
            scheduleReconnect(for: session, delay: delay)
        } else {
            refreshAggregateConnectionState()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let idString = id.uuidString
        let label = boundDevice(for: id)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: id, displayName: label)

        let justConnected = session.lastConnectedAt.map { Date().timeIntervalSince($0) < 3.0 } ?? false
        session.resetLinkState()
        session.state = .disconnected
        packConnectionStates[idString] = .disconnected
        markPackConnectionInMultiState(idString: idString, isConnected: false)

        log("[\(label)] 蓝牙已断开: \(error?.localizedDescription ?? "设备主动断开")")

        // 只要不是用户手动断开，无论 error 是否为 nil（保护板休眠/主动断连），都必须自动重连！
        if isDeviceBound(id) && !manualDisconnectIDs.contains(id) {
            let delay: TimeInterval = justConnected ? 2.0 : 0.4
            log("[\(label)] 挂起自动重连（\(String(format: "%.1f", delay))s）...")
            scheduleReconnect(for: session, delay: delay)
        } else {
            refreshAggregateConnectionState()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBatteryManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        if let error {
            log("[\(label)] 发现服务失败: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            log("[\(label)] 未发现任何蓝牙服务")
            return
        }

        let uuidList = services.map { $0.uuid.uuidString }.joined(separator: ", ")
        log("[\(label)] 发现服务: \(uuidList)")

        // 优先发现标准嘉佰达 FF00 服务，其次 FFE0/FFF0，避开 1800/1801/180A/180F 通用服务
        if let primary = services.first(where: { $0.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) }) {
            peripheral.discoverCharacteristics(nil, for: primary)
        } else {
            let preferred = services.filter { svc in
                let up = svc.uuid.uuidString.uppercased()
                return JBDProtocol.fallbackServiceUUIDs.contains(where: { up.contains($0) })
            }
            let nonStandard = services.filter { svc in
                !ignoredStandardServiceUUIDs.contains(svc.uuid.uuidString.uppercased())
            }
            let targets = !preferred.isEmpty ? preferred : (!nonStandard.isEmpty ? nonStandard : services)
            for service in targets {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 发现特征值失败: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }

        for char in chars {
            let uuid = char.uuid.uuidString.uppercased()
            log("[\(label)]   特征 \(uuid) 属性: \(char.properties.rawValue)")

            // 独立匹配通知与写入特征，优先锁定标准 FF01 / FF02，同时兼容单特征双工（如 FFE1）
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

        if let notifyChar = session.notifyCharacteristic, !notifyChar.isNotifying {
            peripheral.setNotifyValue(true, for: notifyChar)
            log("[\(label)] 已订阅通知特征: \(notifyChar.uuid.uuidString)")
        }

        if session.notifyCharacteristic != nil && session.writeCharacteristic != nil && !session.initialSyncTriggered {
            session.initialSyncTriggered = true
            log("[\(label)] 嘉佰达读写通道就绪，开始读取电量...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, session.peripheral?.state == .connected else { return }
                self.sendReadSequence(for: session)
                self.ensurePollingTimerRunning()
            }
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
            sendCommand(.basicInfo, for: session)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "JTM电池"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] 读取通知数据出错: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let frames = session.frameAssembler.append(data)
        for frame in frames {
            handleParsedFrame(frame, for: session)
        }
    }
}
