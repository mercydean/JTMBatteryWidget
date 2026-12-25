import Foundation
import Security

/// App Group + Team Keychain 双通道共享存储层。
///
/// 针对免 Mac 侧载（SideStore / AltStore / Sideloadly）环境：
/// 1. 优先尝试 App Group 共享容器（自动遍历 ALTAppGroups、embedded.mobileprovision、父 App Bundle、
///    以及 Sideloadly 重写后的 Bundle ID，逐一校验 containerURL 可用性）。
/// 2. 同时检测 Team Keychain 共享通道（`<TeamID>.com.jtmbattery.shared`）：即使免费 Apple ID
///    在 Sideloadly 下剥离了 `com.apple.security.application-groups`，Apple 个人免费描述文件仍默认授予
///    `keychain-access-groups = [<TeamID>.*]`，主 App 与桌面/锁屏小组件依然可以通过 Keychain 实时共享电量！
final class SharedBatteryStore {
    static let shared = SharedBatteryStore()

    static let fallbackAppGroupID = "group.com.jtmbattery.app"

    private let multiStateKey = "jtm_multi_battery_state_v2"
    private let legacySnapshotKey = "jtm_latest_battery_snapshot_v1"
    private let settingsKey = "jtm_battery_user_settings_v1"
    private let efficiencyProfileKey = "jtm_efficiency_profile_v1"

    private let keychainService = "com.jtmbattery.shared.store.v2"
    private let keychainStateAccount = "multi_battery_state"
    private let keychainSettingsAccount = "battery_user_settings"
    private let keychainEfficiencyAccount = "efficiency_profile"

    let activeAppGroupID: String
    let isUsingSharedContainer: Bool

    let activeKeychainGroup: String?
    let isUsingSharedKeychain: Bool
    let keychainProbeStatus: OSStatus

    let discoveredProvisionAppGroups: [String]
    let discoveredProvisionKeychainGroups: [String]

    /// 是否至少存在一个主 App ↔ 小组件跨进程共享通道
    var hasAnySharedChannel: Bool {
        isUsingSharedContainer || isUsingSharedKeychain
    }

    var sharedChannelSummary: String {
        switch (isUsingSharedContainer, isUsingSharedKeychain) {
        case (true, true):
            return L("App Group + Keychain 双通道正常")
        case (true, false):
            return L("App Group 共享正常")
        case (false, true):
            return L("Keychain 共享正常（免 App Group 降级通道）")
        case (false, false):
            return L("未检测到跨进程共享容器（仅本地沙盒）")
        }
    }

    private let defaults: UserDefaults
    private let containerURL: URL?

    private init() {
        let provisionInfo = Self.inspectMobileProvisions()
        self.discoveredProvisionAppGroups = provisionInfo.appGroups
        self.discoveredProvisionKeychainGroups = provisionInfo.keychainGroups

        // 1. 探测所有候选 App Group，选择第一个 containerURL 真实可用的容器
        let candidates = Self.candidateAppGroupIDs(provisionAppGroups: provisionInfo.appGroups)
        var resolvedGroupID: String?
        var resolvedURL: URL?
        var resolvedDefaults: UserDefaults?

        for candidate in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate),
               let groupDefaults = UserDefaults(suiteName: candidate) {
                resolvedGroupID = candidate
                resolvedURL = url
                resolvedDefaults = groupDefaults
                break
            }
        }

        if let groupID = resolvedGroupID, let url = resolvedURL, let groupDefaults = resolvedDefaults {
            self.activeAppGroupID = groupID
            self.containerURL = url
            self.defaults = groupDefaults
            self.isUsingSharedContainer = true
        } else {
            self.activeAppGroupID = candidates.first ?? Self.fallbackAppGroupID
            self.containerURL = nil
            self.defaults = .standard
            self.isUsingSharedContainer = false
        }

        // 2. 探测 Team Keychain 共享通道（解决免费 Apple ID / Sideloadly 剥离 App Group 导致小组件空白）
        let keychainCandidates = Self.candidateKeychainGroups(provisionInfo: provisionInfo)
        var resolvedKCGroup: String?
        var resolvedKCStatus: OSStatus = errSecMissingEntitlement

        for kcGroup in keychainCandidates {
            let status = Self.probeKeychainAccessGroup(kcGroup, service: keychainService)
            resolvedKCStatus = status
            if status == errSecSuccess || status == errSecItemNotFound {
                resolvedKCGroup = kcGroup
                break
            }
        }

        self.activeKeychainGroup = resolvedKCGroup
        self.isUsingSharedKeychain = (resolvedKCGroup != nil)
        self.keychainProbeStatus = resolvedKCStatus
    }

    // MARK: - Multi-Battery State (Primary V2 API)

    func saveMultiState(_ state: MultiBatteryState) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }

        // 写入 App Group（或本地 UserDefaults）
        defaults.set(data, forKey: multiStateKey)
        defaults.synchronize()

        if let fileURL = multiStateFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        // 同步写入旧版单快照（兼容旧读取路径）
        if let merged = state.mergedSnapshot,
           let snapData = try? encoder.encode(merged) {
            defaults.set(snapData, forKey: legacySnapshotKey)
            if let legacyURL = legacySnapshotFileURL {
                try? snapData.write(to: legacyURL, options: .atomic)
            }
        }

        // 同步镜像至 Team Keychain 共享通道
        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainStateAccount, accessGroup: kcGroup)
        }
    }

    func loadMultiState() -> MultiBatteryState? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var candidates: [MultiBatteryState] = []

        if let fileURL = multiStateFileURL,
           let data = try? Data(contentsOf: fileURL),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let data = defaults.data(forKey: multiStateKey),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainStateAccount, accessGroup: kcGroup),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let newest = candidates.max(by: { $0.updatedAt < $1.updatedAt }) {
            return newest
        }

        // 兜底迁移旧版单快照
        if let legacy = loadLegacySnapshot() {
            let record = BatteryPackRecord(
                id: legacy.peripheralUUID ?? "legacy-pack",
                displayName: legacy.deviceName,
                snapshot: legacy,
                isConnected: false
            )
            return MultiBatteryState(packs: [record], updatedAt: legacy.updatedAt)
        }

        return nil
    }

    func clearMultiState() {
        defaults.removeObject(forKey: multiStateKey)
        defaults.removeObject(forKey: legacySnapshotKey)
        if let fileURL = multiStateFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let legacyURL = legacySnapshotFileURL {
            try? FileManager.default.removeItem(at: legacyURL)
        }
        if let kcGroup = activeKeychainGroup {
            deleteKeychainData(account: keychainStateAccount, accessGroup: kcGroup)
        }
    }

    // MARK: - Legacy Single Snapshot Helpers

    func saveSnapshot(_ snapshot: BatterySnapshot) {
        let record = BatteryPackRecord(
            id: snapshot.peripheralUUID ?? "single-pack",
            displayName: snapshot.deviceName,
            snapshot: snapshot,
            isConnected: true
        )
        saveMultiState(MultiBatteryState(packs: [record], updatedAt: snapshot.updatedAt))
    }

    func loadSnapshot() -> BatterySnapshot? {
        loadMultiState()?.mergedSnapshot
    }

    private func loadLegacySnapshot() -> BatterySnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = legacySnapshotFileURL,
           let data = try? Data(contentsOf: fileURL),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        if let data = defaults.data(forKey: legacySnapshotKey),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        return nil
    }

    // MARK: - Settings

    func saveSettings(_ settings: BatteryUserSettings) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(settings) else { return }

        defaults.set(data, forKey: settingsKey)
        defaults.synchronize()

        if let fileURL = settingsFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainSettingsAccount, accessGroup: kcGroup)
        }
    }

    func loadSettings() -> BatteryUserSettings {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = settingsFileURL,
           let data = try? Data(contentsOf: fileURL),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        if let data = defaults.data(forKey: settingsKey),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainSettingsAccount, accessGroup: kcGroup),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        return BatteryUserSettings()
    }

    // MARK: - Learned Efficiency Profile (GPS Self-Learning Range)

    func saveEfficiencyProfile(_ profile: LearnedEfficiencyProfile) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(profile) else { return }

        defaults.set(data, forKey: efficiencyProfileKey)
        defaults.synchronize()

        if let fileURL = efficiencyProfileFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainEfficiencyAccount, accessGroup: kcGroup)
        }
    }

    func loadEfficiencyProfile() -> LearnedEfficiencyProfile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = efficiencyProfileFileURL,
           let data = try? Data(contentsOf: fileURL),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        if let data = defaults.data(forKey: efficiencyProfileKey),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainEfficiencyAccount, accessGroup: kcGroup),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        return LearnedEfficiencyProfile()
    }

    func clearEfficiencyProfile() {
        defaults.removeObject(forKey: efficiencyProfileKey)
        if let fileURL = efficiencyProfileFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let kcGroup = activeKeychainGroup {
            deleteKeychainData(account: keychainEfficiencyAccount, accessGroup: kcGroup)
        }
    }

    // MARK: - File Paths

    private var multiStateFileURL: URL? {
        containerURL?.appendingPathComponent("multi_battery_state_v2.json")
    }

    private var legacySnapshotFileURL: URL? {
        containerURL?.appendingPathComponent("battery_snapshot.json")
    }

    private var settingsFileURL: URL? {
        containerURL?.appendingPathComponent("battery_settings.json")
    }

    private var efficiencyProfileFileURL: URL? {
        containerURL?.appendingPathComponent("efficiency_profile_v1.json")
    }

    // MARK: - Keychain Helpers

    private static func probeKeychainAccessGroup(_ accessGroup: String, service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "probe_shared_access",
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private func writeKeychainData(_ data: Data, account: String, accessGroup: String) -> OSStatus {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    private func readKeychainData(account: String, accessGroup: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteKeychainData(account: String, accessGroup: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Dynamic App Group & Keychain Discovery (Sideload-Safe)

    private struct ProvisionInspection {
        var appGroups: [String] = []
        var keychainGroups: [String] = []
        var teamIDs: [String] = []
    }

    /// 如果当前进程是 Widget Extension (.appex)，返回其宿主 .app Bundle
    private static func parentAppBundle() -> Bundle? {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "appex" else { return nil }
        let appURL = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: appURL)
    }

    private static func candidateAppGroupIDs(provisionAppGroups: [String]) -> [String] {
        var candidates: [String] = []
        func add(_ id: String?) {
            guard let id, !id.isEmpty, !candidates.contains(id) else { return }
            candidates.append(id)
        }

        // 1. 当前 Bundle 和宿主 .app Bundle 的 ALTAppGroups（SideStore / AltStore 写入）
        if let altGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            altGroups.forEach { add($0) }
        }
        if let parentAltGroups = parentAppBundle()?.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            parentAltGroups.forEach { add($0) }
        }

        // 2. embedded.mobileprovision 提取到的全部 application-groups
        provisionAppGroups.forEach { add($0) }

        // 3. 根据当前与宿主 Bundle ID 推导（兼容 .Widget 结尾及 Sideloadly 的 .Widget.<TEAMID> 改写）
        let bundleIDs = [Bundle.main.bundleIdentifier, parentAppBundle()?.bundleIdentifier].compactMap { $0 }
        for bid in bundleIDs {
            var baseID = bid
            if baseID.hasSuffix(".Widget") {
                baseID = String(baseID.dropLast(".Widget".count))
            } else if baseID.contains(".Widget.") {
                baseID = baseID.replacingOccurrences(of: ".Widget.", with: ".")
            }
            add("group.\(baseID)")
            add("group.\(bid)")
        }

        // 4. 默认值兜底
        add(fallbackAppGroupID)
        return candidates
    }

    private static func candidateKeychainGroups(provisionInfo: ProvisionInspection) -> [String] {
        var candidates: [String] = []
        func add(_ group: String?) {
            guard let group, !group.isEmpty, !candidates.contains(group) else { return }
            candidates.append(group)
        }

        // 优先从 mobileprovision 的 keychain-access-groups 提取通配符前缀 (<TEAMID>.*)
        for entry in provisionInfo.keychainGroups {
            if entry.hasSuffix(".*") {
                let prefix = String(entry.dropLast(2))
                add("\(prefix).com.jtmbattery.shared")
                add("\(prefix).com.jtmbattery.app")
            } else {
                add(entry)
            }
        }

        // 从 Team ID / ApplicationIdentifierPrefix 推导
        for teamID in provisionInfo.teamIDs {
            add("\(teamID).com.jtmbattery.shared")
            add("\(teamID).com.jtmbattery.app")
            if let bid = Bundle.main.bundleIdentifier {
                var baseID = bid
                if baseID.hasSuffix(".Widget") {
                    baseID = String(baseID.dropLast(".Widget".count))
                } else if baseID.contains(".Widget.") {
                    baseID = baseID.replacingOccurrences(of: ".Widget.", with: ".")
                }
                add("\(teamID).\(baseID)")
            }
        }

        return candidates
    }

    private static func inspectMobileProvisions() -> ProvisionInspection {
        var info = ProvisionInspection()
        let bundles = [Bundle.main, parentAppBundle()].compactMap { $0 }

        for bundle in bundles {
            guard let plist = parseMobileProvisionPlist(in: bundle) else { continue }

            if let prefixes = plist["ApplicationIdentifierPrefix"] as? [String] {
                for p in prefixes where !p.isEmpty && !info.teamIDs.contains(p) {
                    info.teamIDs.append(p)
                }
            }
            if let teams = plist["TeamIdentifier"] as? [String] {
                for t in teams where !t.isEmpty && !info.teamIDs.contains(t) {
                    info.teamIDs.append(t)
                }
            }
            if let entitlements = plist["Entitlements"] as? [String: Any] {
                if let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                    for g in groups where !g.isEmpty && !info.appGroups.contains(g) {
                        info.appGroups.append(g)
                    }
                }
                if let kcGroups = entitlements["keychain-access-groups"] as? [String] {
                    for k in kcGroups where !k.isEmpty && !info.keychainGroups.contains(k) {
                        info.keychainGroups.append(k)
                    }
                }
                if let team = entitlements["com.apple.developer.team-identifier"] as? String,
                   !team.isEmpty, !info.teamIDs.contains(team) {
                    info.teamIDs.append(team)
                }
            }
        }
        return info
    }

    private static func parseMobileProvisionPlist(in bundle: Bundle) -> [String: Any]? {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let rawData = try? Data(contentsOf: url),
              let startRange = rawData.range(of: Data("<?xml".utf8)),
              let endRange = rawData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<rawData.endIndex) else {
            return nil
        }

        let xmlData = Data(rawData[startRange.lowerBound..<endRange.upperBound])
        return try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any]
    }
}
