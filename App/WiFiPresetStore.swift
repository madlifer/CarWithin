import Foundation

struct WiFiPreset: Codable, Equatable {
    let ssid: String
    var channel: UInt8
    var isOpen: Bool
}

enum WiFiPresetStore {
    private static let presetsKey = "wifiPresets.v1"
    private static let selectedKey = "selectedWiFiPreset"

    /// 现场那台 Android 车机的固定热点。重装 App 后钥匙串里的密码读不出来
    /// （-34018），每装一次就得手输 SSID 和 8 位密码；这里做成内置预设，
    /// 首次启动就把它填好，用户不需要再敲一遍。
    static let builtinSSID = "AP2043"
    static let builtinPassword = "88888888"

    /// 只在「一条配置都没有」时铺内置预设，不覆盖用户自己改过的任何东西。
    private static func bootstrapIfNeeded() {
        guard UserDefaults.standard.data(forKey: presetsKey) == nil,
              UserDefaults.standard.string(forKey: "wifiSSID") == nil else { return }
        let seed = [WiFiPreset(ssid: builtinSSID, channel: 36, isOpen: false)]
        persist(seed)
        UserDefaults.standard.set(builtinSSID, forKey: "wifiSSID")
        UserDefaults.standard.set(36, forKey: "wifiChannel")
        UserDefaults.standard.set(builtinSSID, forKey: selectedKey)
    }

    /// 内置热点的密码。钥匙串拿不到时用它兜底，保证重装后仍能直接连。
    static func builtinPassword(for ssid: String) -> String? {
        ssid.caseInsensitiveCompare(builtinSSID) == .orderedSame ? builtinPassword : nil
    }

    static func presets() -> [WiFiPreset] {
        bootstrapIfNeeded()
        var values: [WiFiPreset] = []
        if let data = UserDefaults.standard.data(forKey: presetsKey),
           let decoded = try? JSONDecoder().decode([WiFiPreset].self, from: data) {
            values = decoded
        }
        if UserDefaults.standard.data(forKey: presetsKey) == nil, let legacy = UserDefaults.standard.string(forKey: "wifiSSID"), !legacy.isEmpty {
            let channel = UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)
            values = [WiFiPreset(ssid: legacy, channel: channel, isOpen: false)]
            persist(values)
            UserDefaults.standard.set(legacy, forKey: selectedKey)
        }
        return values.sorted { $0.ssid.localizedStandardCompare($1.ssid) == .orderedAscending }
    }

    static func selected() -> WiFiPreset? {
        let values = presets()
        guard !values.isEmpty else { return nil }
        let selected = UserDefaults.standard.string(forKey: selectedKey)
        return values.first { $0.ssid == selected } ?? values.first
    }

    static func upsert(ssid: String, channel: UInt8, isOpen: Bool) {
        var values = presets()
        if let index = values.firstIndex(where: { $0.ssid == ssid }) {
            values[index].channel = channel; values[index].isOpen = isOpen
        } else {
            values.append(WiFiPreset(ssid: ssid, channel: channel, isOpen: isOpen))
        }
        persist(values)
        UserDefaults.standard.set(ssid, forKey: "wifiSSID")
        UserDefaults.standard.set(Int(channel), forKey: "wifiChannel")
        UserDefaults.standard.set(ssid, forKey: selectedKey)
    }

    static func select(_ ssid: String) {
        guard presets().contains(where: { $0.ssid == ssid }) else { return }
        UserDefaults.standard.set(ssid, forKey: selectedKey)
    }

    static func remove(_ ssid: String) {
        let values = presets().filter { $0.ssid != ssid }
        persist(values)
        if UserDefaults.standard.string(forKey: "wifiSSID") == ssid {
            UserDefaults.standard.removeObject(forKey: "wifiSSID")
            UserDefaults.standard.removeObject(forKey: "wifiChannel")
        }
        if UserDefaults.standard.string(forKey: selectedKey) == ssid {
            UserDefaults.standard.set(values.first?.ssid, forKey: selectedKey)
        }
    }

    private static func persist(_ values: [WiFiPreset]) {
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: presetsKey)
        }
    }
}
