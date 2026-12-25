import Foundation

/// App Group 共享存储层。
/// 针对免 Mac 侧载（SideStore / AltStore / Sideloadly）会自动重写 App Group 后缀的情况，
/// 启动时自动解析当前签名的 `embedded.mobileprovision` 或 `ALTAppGroups`，确保主 App 与小组件使用完全一致的容器。
final class SharedBatteryStore {
    static let shared = SharedBatteryStore()

    static let fallbackAppGroupID = "group.com.jtmbattery.app"

    private let snapshotKey = "jtm_latest_battery_snapshot_v1"
    private let settingsKey = "jtm_battery_user_settings_v1"

    let activeAppGroupID: String
    let isUsingSharedContainer: Bool

    private let defaults: UserDefaults
    private let containerURL: URL?

    private init() {
        let discoveredID = Self.discoverEffectiveAppGroupID()
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: discoveredID),
           let groupDefaults = UserDefaults(suiteName: discoveredID) {
            self.activeAppGroupID = discoveredID
            self.containerURL = url
            self.defaults = groupDefaults
            self.isUsingSharedContainer = true
        } else if let fallbackURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.fallbackAppGroupID),
                  let fallbackDefaults = UserDefaults(suiteName: Self.fallbackAppGroupID) {
            self.activeAppGroupID = Self.fallbackAppGroupID
            self.containerURL = fallbackURL
            self.defaults = fallbackDefaults
            self.isUsingSharedContainer = true
        } else {
            self.activeAppGroupID = discoveredID
            self.containerURL = nil
            self.defaults = .standard
            self.isUsingSharedContainer = false
        }
    }

    // MARK: - Snapshot

    func saveSnapshot(_ snapshot: BatterySnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }

        defaults.set(data, forKey: snapshotKey)
        defaults.synchronize()

        if let fileURL = snapshotFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func loadSnapshot() -> BatterySnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = snapshotFileURL,
           let data = try? Data(contentsOf: fileURL),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        if let data = defaults.data(forKey: snapshotKey),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        return nil
    }

    func clearSnapshot() {
        defaults.removeObject(forKey: snapshotKey)
        if let fileURL = snapshotFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - Settings

    func saveSettings(_ settings: BatteryUserSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: settingsKey)
        defaults.synchronize()

        if let fileURL = settingsFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func loadSettings() -> BatteryUserSettings {
        if let fileURL = settingsFileURL,
           let data = try? Data(contentsOf: fileURL),
           let settings = try? JSONDecoder().decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        if let data = defaults.data(forKey: settingsKey),
           let settings = try? JSONDecoder().decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        return BatteryUserSettings()
    }

    // MARK: - File Paths

    private var snapshotFileURL: URL? {
        containerURL?.appendingPathComponent("battery_snapshot.json")
    }

    private var settingsFileURL: URL? {
        containerURL?.appendingPathComponent("battery_settings.json")
    }

    // MARK: - Dynamic App Group Discovery (Sideload-Safe)

    private static func discoverEffectiveAppGroupID() -> String {
        // 1. AltStore / SideStore 在重签名时会将重写后的 App Group 写入 Info.plist 的 ALTAppGroups
        if let altGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String],
           let first = altGroups.first, !first.isEmpty {
            return first
        }

        // 2. 直接解析签名包内的 embedded.mobileprovision，提取真实的 application-groups 权限
        if let provisionGroups = extractAppGroupsFromMobileProvision(),
           let first = provisionGroups.first, !first.isEmpty {
            return first
        }

        // 3. 根据当前 Bundle ID 推导（兼容 Sideloadly 末尾追加 TeamID 或改写前缀）
        if let bundleID = Bundle.main.bundleIdentifier {
            let baseID = bundleID.hasSuffix(".Widget")
                ? String(bundleID.dropLast(".Widget".count))
                : bundleID
            let candidate = "group.\(baseID)"
            if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) != nil {
                return candidate
            }
        }

        return fallbackAppGroupID
    }

    private static func extractAppGroupsFromMobileProvision() -> [String]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let rawData = try? Data(contentsOf: url),
              let rawString = String(data: rawData, encoding: .iso88591),
              let startRange = rawString.range(of: "<?xml"),
              let endRange = rawString.range(of: "</plist>") else {
            return nil
        }

        let xmlString = String(rawString[startRange.lowerBound..<endRange.upperBound])
        guard let xmlData = xmlString.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return nil
        }
        return groups
    }
}
