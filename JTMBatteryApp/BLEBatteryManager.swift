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
        case .connecting(let name): return "正在连接 \(name)..."
        case .connected(let name): return "已连接 · \(name)"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// CoreBluetooth 蓝牙中心管理器（支持嘉佰达 JBD BMS 通信、后台状态恢复与小组件同步）
final class BLEBatteryManager: NSObject, ObservableObject {
    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBMSDevice] = []
    @Published var snapshot: BatterySnapshot?
    @Published var settings: BatteryUserSettings
    @Published var debugLogs: [String] = []
    @Published var lastErrorMessage: String?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var notifyCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?

    private let frameAssembler = JBDFrameAssembler()
    private var pollTimer: Timer?
    private var pollStep: Int = 0
    private var lastBasicInfo: JBDProtocol.BasicInfo?
    private var lastCellVoltages: [Double] = []

    private var lastWidgetReloadAt: Date = .distantPast
    private var lastWidgetSOC: Int?
    private var isInForeground: Bool = true
    private var shouldAutoConnectWhenPoweredOn: Bool = true

    override init() {
        self.settings = SharedBatteryStore.shared.loadSettings()
        self.snapshot = SharedBatteryStore.shared.loadSnapshot()
        super.init()

        // 注册蓝牙状态恢复标识，配合 UIBackgroundModes=bluetooth-central 实现后台唤醒
        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.jtmbattery.ble.central.v1",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )
        log("初始化完成 | AppGroup: \(SharedBatteryStore.shared.activeAppGroupID) (\(SharedBatteryStore.shared.isUsingSharedContainer ? "共享正常" : "降级本地"))")
    }

    // MARK: - Public Actions

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            lastErrorMessage = "请先在系统设置中开启手机蓝牙"
            return
        }
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        lastErrorMessage = nil
        connectionState = .scanning

        // 注意：很多嘉佰达蓝牙模块广播包里不包含 FF00，因此必须不限制 service UUID 全量扫描
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("开始扫描周边蓝牙设备...")
    }

    func stopScanning() {
        if centralManager.isScanning {
            centralManager.stopScan()
            log("停止扫描")
        }
        if case .scanning = connectionState {
            connectionState = .disconnected
        }
    }

    func connect(to device: DiscoveredBMSDevice) {
        stopScanning()
        guard let peripheral = peripheralsByID[device.id] else {
            lastErrorMessage = "未找到该蓝牙设备，请重新扫描"
            return
        }
        settings.savedPeripheralUUID = device.id.uuidString
        settings.savedPeripheralName = device.name
        SharedBatteryStore.shared.saveSettings(settings)
        connect(peripheral: peripheral, displayName: device.name)
    }

    func reconnectSavedDeviceIfPossible() {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }
        if let active = activePeripheral, active.state == .connected {
            requestImmediateSync()
            return
        }
        guard let uuidString = settings.savedPeripheralUUID,
              let uuid = UUID(uuidString: uuidString) else {
            return
        }
        let known = centralManager.retrievePeripherals(withIdentifiers: [uuid])
        if let peripheral = known.first {
            let name = peripheral.name ?? settings.savedPeripheralName ?? "JTM电池"
            log("尝试自动重连已绑定设备: \(name)")
            connect(peripheral: peripheral, displayName: name)
        } else {
            log("系统缓存未命中已绑定设备，请点击扫描重新连接")
        }
    }

    func disconnect() {
        stopPolling()
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        frameAssembler.reset()
        connectionState = .disconnected
        log("已手动断开连接")
    }

    func forgetSavedDevice() {
        disconnect()
        settings.savedPeripheralUUID = nil
        settings.savedPeripheralName = nil
        SharedBatteryStore.shared.saveSettings(settings)
        log("已清除绑定设备记录")
    }

    func requestImmediateSync() {
        guard activePeripheral?.state == .connected, writeCharacteristic != nil else {
            reconnectSavedDeviceIfPossible()
            return
        }
        sendCommand(.basicInfo)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.sendCommand(.cellVoltages)
        }
    }

    func updateSettings(displayName: String, fullRangeKm: Double) {
        settings.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JTM黄金锂电"
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.fullRangeKm = max(10, min(300, fullRangeKm))
        SharedBatteryStore.shared.saveSettings(settings)
        WidgetCenter.shared.reloadAllTimelines()
        log("已保存设置并通知小组件刷新")
    }

    /// 写入演示模拟数据，方便在未靠近电动车时直接验证桌面与锁屏小组件效果
    func applyDemoSnapshot(soc: Int = 86, charging: Bool = false) {
        let demo = BatterySnapshot.demoSample(soc: soc, charging: charging)
        self.snapshot = demo
        SharedBatteryStore.shared.saveSnapshot(demo)
        WidgetCenter.shared.reloadAllTimelines()
        log("已写入演示数据 (SOC \(soc)%, 充电:\(charging)) 并触发小组件刷新")
    }

    func handleScenePhaseChange(isActive: Bool) {
        isInForeground = isActive
        if isActive {
            if activePeripheral?.state == .connected {
                startPolling()
                requestImmediateSync()
            } else {
                reconnectSavedDeviceIfPossible()
            }
        } else {
            // 进入后台后降低轮询频率，并确保最后一次数据已刷新至小组件
            if let current = snapshot {
                SharedBatteryStore.shared.saveSnapshot(current)
                WidgetCenter.shared.reloadAllTimelines()
            }
            restartPollingForBackground()
        }
    }

    func clearDebugLogs() {
        debugLogs.removeAll()
    }

    // MARK: - Private Helpers

    private func connect(peripheral: CBPeripheral, displayName: String) {
        lastErrorMessage = nil
        activePeripheral = peripheral
        peripheral.delegate = self
        frameAssembler.reset()
        connectionState = .connecting(displayName)
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: false
        ])
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.activePeripheral?.state == .connected else { return }
            self.pollStep += 1
            if self.pollStep % 3 == 0 {
                self.sendCommand(.cellVoltages)
            } else {
                self.sendCommand(.basicInfo)
            }
        }
    }

    private func restartPollingForBackground() {
        pollTimer?.invalidate()
        guard activePeripheral?.state == .connected else { return }
        // 后台保持低频读取，节省手机电量并尽量在状态变化时同步小组件
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self, self.activePeripheral?.state == .connected else { return }
            self.sendCommand(.basicInfo)
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func sendCommand(_ command: JBDProtocol.Command) {
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let writeChar = writeCharacteristic else { return }

        let packet = JBDProtocol.buildReadCommand(command)
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(packet, for: writeChar, type: writeType)
        log("TX [0x\(String(format: "%02X", command.rawValue))]: \(JBDProtocol.hexString(from: packet))")
    }

    private func handleParsedFrame(_ frame: JBDProtocol.Frame) {
        log("RX [0x\(String(format: "%02X", frame.command))] (\(frame.payload.count)B): \(JBDProtocol.hexString(from: frame.rawData))")

        guard frame.status == 0x00 else {
            log("BMS 返回错误状态码: 0x\(String(format: "%02X", frame.status))")
            return
        }

        switch frame.command {
        case JBDProtocol.Command.basicInfo.rawValue:
            if let info = JBDProtocol.parseBasicInfo(payload: frame.payload) {
                lastBasicInfo = info
                publishUpdatedSnapshot(from: info, cellVoltages: lastCellVoltages)
            } else {
                log("0x03 基本信息长度异常: \(frame.payload.count) 字节")
            }

        case JBDProtocol.Command.cellVoltages.rawValue:
            let cells = JBDProtocol.parseCellVoltages(payload: frame.payload)
            if !cells.isEmpty {
                lastCellVoltages = cells
                if let info = lastBasicInfo {
                    publishUpdatedSnapshot(from: info, cellVoltages: cells)
                }
            }

        default:
            break
        }
    }

    private func publishUpdatedSnapshot(from info: JBDProtocol.BasicInfo, cellVoltages: [Double]) {
        let deviceName = activePeripheral?.name ?? settings.savedPeripheralName ?? settings.displayName
        let newSnapshot = BatterySnapshot(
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
            deviceName: deviceName,
            updatedAt: Date(),
            isDemoData: false
        )

        self.snapshot = newSnapshot
        SharedBatteryStore.shared.saveSnapshot(newSnapshot)

        // 节流刷新 WidgetKit，避免消耗完 iOS 每日小组件刷新配额（约 40~70 次/天）
        let now = Date()
        let socChanged = (lastWidgetSOC == nil) || (lastWidgetSOC != newSnapshot.soc)
        let intervalElapsed = now.timeIntervalSince(lastWidgetReloadAt) >= (isInForeground ? 30.0 : 300.0)

        if socChanged || intervalElapsed {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = now
            lastWidgetSOC = newSnapshot.soc
            log("已同步小组件: SOC \(newSnapshot.soc)%, \(String(format: "%.2f", newSnapshot.voltage))V")
        }
    }

    private func isLikelyJBDName(_ name: String, services: [String]) -> Bool {
        if services.contains(where: { $0.uppercased().contains("FF00") }) {
            return true
        }
        let lower = name.lowercased()
        let keywords = ["jbd", "xiaoxiang", "jtm", "gotion", "bms", "sp24", "sp20", "dp24", "ble", "lithium", "battery"]
        return keywords.contains(where: { lower.contains($0) })
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        debugLogs.insert(line, at: 0)
        if debugLogs.count > 120 {
            debugLogs.removeLast(debugLogs.count - 120)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBatteryManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log("系统后台唤醒并恢复蓝牙状态")
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restored = peripherals.first {
            activePeripheral = restored
            restored.delegate = self
            if restored.state == .connected {
                let name = restored.name ?? settings.savedPeripheralName ?? "JTM电池"
                connectionState = .connected(name)
                restored.discoverServices(nil)
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("系统蓝牙已就绪")
            if case .bluetoothUnavailable = connectionState {
                connectionState = .disconnected
            }
            if shouldAutoConnectWhenPoweredOn {
                shouldAutoConnectWhenPoweredOn = false
                reconnectSavedDeviceIfPossible()
            }
        case .poweredOff:
            connectionState = .bluetoothUnavailable("手机蓝牙已关闭")
        case .unauthorized:
            connectionState = .bluetoothUnavailable("未授予蓝牙权限，请在系统设置开启")
        case .unsupported:
            connectionState = .bluetoothUnavailable("当前设备不支持低功耗蓝牙")
        default:
            connectionState = .bluetoothUnavailable("蓝牙初始化中...")
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advName ?? peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }
        let likelyJBD = isLikelyJBDName(name, services: serviceUUIDs)

        peripheralsByID[peripheral.identifier] = peripheral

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

        // 优先将疑似嘉佰达/JTM设备排在前面，其次按信号强度排序
        discoveredDevices.sort { lhs, rhs in
            if lhs.isLikelyJBD != rhs.isLikelyJBD {
                return lhs.isLikelyJBD
            }
            return lhs.rssi > rhs.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? settings.savedPeripheralName ?? "JTM电池"
        connectionState = .connected(name)
        lastErrorMessage = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        frameAssembler.reset()
        log("蓝牙已连接: \(name)，开始发现服务...")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "未知连接错误"
        lastErrorMessage = "连接失败：\(msg)"
        connectionState = .disconnected
        log("连接失败: \(msg)")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        stopPolling()
        notifyCharacteristic = nil
        writeCharacteristic = nil
        frameAssembler.reset()
        connectionState = .disconnected
        log("蓝牙已断开: \(error?.localizedDescription ?? "正常断开")")

        // 若是意外断开且已绑定设备，尝试自动重连（系统在靠近电动车时会自动拉起）
        if error != nil, settings.savedPeripheralUUID == peripheral.identifier.uuidString {
            log("已挂起自动重连等待...")
            centralManager.connect(peripheral, options: nil)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBatteryManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            log("发现服务失败: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            log("未发现任何蓝牙服务")
            return
        }

        let uuidList = services.map { $0.uuid.uuidString }.joined(separator: ", ")
        log("发现服务: \(uuidList)")

        // 优先发现标准嘉佰达 FF00 服务，若无则扫描 FFE0/FFF0 或所有服务
        if let primary = services.first(where: { $0.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) }) {
            peripheral.discoverCharacteristics(nil, for: primary)
        } else {
            let candidates = services.filter { svc in
                JBDProtocol.fallbackServiceUUIDs.contains(where: { svc.uuid.uuidString.uppercased().contains($0) })
            }
            for service in (candidates.isEmpty ? services : candidates) {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            log("发现特征值失败: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }

        for char in chars {
            let uuid = char.uuid.uuidString.uppercased()
            log("  特征 \(uuid) 属性: \(char.properties.rawValue)")

            if uuid.contains(JBDProtocol.notifyCharacteristicUUID) {
                notifyCharacteristic = char
            } else if uuid.contains(JBDProtocol.writeCharacteristicUUID) {
                writeCharacteristic = char
            } else {
                // 兼容使用 FFE1 / FFF1 / FFF2 的变体模块
                if notifyCharacteristic == nil && char.properties.contains(.notify) {
                    notifyCharacteristic = char
                }
                if writeCharacteristic == nil && (char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write)) {
                    writeCharacteristic = char
                }
            }
        }

        if let notifyChar = notifyCharacteristic {
            peripheral.setNotifyValue(true, for: notifyChar)
            log("已订阅通知特征: \(notifyChar.uuid.uuidString)")
        }

        if notifyCharacteristic != nil && writeCharacteristic != nil {
            log("嘉佰达读写通道就绪，开始读取电量数据...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.requestImmediateSync()
                if self?.isInForeground == true {
                    self?.startPolling()
                } else {
                    self?.restartPollingForBackground()
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("读取通知数据出错: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let frames = frameAssembler.append(data)
        for frame in frames {
            handleParsedFrame(frame)
        }
    }
}
