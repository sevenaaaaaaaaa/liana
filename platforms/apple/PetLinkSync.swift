import Foundation

extension Notification.Name {
    /// 跨设备同步的词频合并结果（object = `word\tfreq` TSV），宿主会话据此导入。
    static let lianaSyncWordFreq = Notification.Name("LianaSyncWordFreq")
    /// 跨设备同步的配置快照合并结果（object = `[String: String]`）。
    static let lianaSyncSettings = Notification.Name("LianaSyncSettings")
}

/// 跨设备同步载荷的设备端封装。CRDT Store 在 Rust 内核（liana-sync），
/// Swift 只传原始值与 wire 文本——转义/解析规则单一留在 Rust，两端不会漂移。
///
/// 载荷内容（隐私边界与剪贴板同步同级：只含用户主动产生的数据）：
/// - 词频增量：用户学过的词（liana_user_export 的 word\tfreq）
/// - 配置快照：白名单 UserDefaults 键（布局/方案/触感/外观/主题/双语）
/// 不含剪贴板、不含输入历史、不含 API Key。
final class LianaSyncStore {
    private var handle: OpaquePointer?

    init() { handle = liana_sync_new() }
    deinit { if let handle { liana_sync_free(handle) } }

    var isValid: Bool { handle != nil }

    func pushWordFreq(key: String, word: String, delta: Int64, wallMs: UInt64, device: String) {
        guard let handle else { return }
        key.withCString { k in
            word.withCString { w in
                device.withCString { d in
                    _ = liana_sync_push_wordfreq(handle, k, w, delta, wallMs, d)
                }
            }
        }
    }

    func pushSetting(key: String, value: String, wallMs: UInt64, device: String) {
        guard let handle else { return }
        key.withCString { k in
            value.withCString { v in
                device.withCString { d in
                    _ = liana_sync_push_setting(handle, k, v, wallMs, d)
                }
            }
        }
    }

    func pushWordBook(key: String, word: String, freq: UInt32, wallMs: UInt64, device: String) {
        guard let handle else { return }
        key.withCString { k in
            word.withCString { w in
                device.withCString { d in
                    _ = liana_sync_push_wordbook(handle, k, w, freq, wallMs, d)
                }
            }
        }
    }

    /// 应用对端 wire；返回成功行数，-1 表示解析失败（内容不变）。
    @discardableResult
    func apply(wire: String) -> Int {
        guard let handle else { return -1 }
        return Int(wire.withCString { liana_sync_apply_wire(handle, $0) })
    }

    func exportWire() -> String {
        guard let handle else { return "" }
        return Self.take(liana_sync_export_wire(handle))
    }

    func wordfreqTSV() -> String {
        guard let handle else { return "" }
        return Self.take(liana_sync_wordfreq_tsv(handle))
    }

    func settingsSnapshot() -> [String: String] {
        guard let handle else { return [:] }
        let json = Self.take(liana_sync_settings_json(handle))
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }

    private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
        guard let pointer else { return "" }
        defer { liana_free_string(pointer) }
        return String(cString: pointer)
    }
}

/// 本端载荷构建 + 持久化。进程内单例 Store：合并结果跨会话存活。
enum SyncStoreHost {
    private static var store: LianaSyncStore?
    private static let queue = DispatchQueue(label: "dev.liana.syncstore")

    /// 宿主注入的本端数据源：（学习词 TSV, 设备 id）。
    /// Mac 端给 Engine 的用户词导出；iOS 键盘给 user_dict_tsv。
    static var localSource: (() -> (tsv: String, device: String))?

    /// 配置快照白名单：只同步手感与外观，不同步隐私开关以外的任何东西。
    static let settingsKeys = [
        "keyboard.layout.v1", "keyboard.method", "keyboard.haptics",
        "keyboard.appearance", "liana.theme", "liana.bilingual",
    ]
    private static let boolKeys: Set<String> = ["keyboard.haptics", "liana.bilingual"]
    private static let intKeys: Set<String> = ["keyboard.appearance"]
    private static let dataKeys: Set<String> = ["keyboard.layout.v1"]

    private static var fileURL: URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Keyboard", isDirectory: true)
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Liana", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("sync-store.wire")
    }

    private static func unlockedStore() -> LianaSyncStore {
        if let store { return store }
        let value = LianaSyncStore()
        if let wire = try? String(contentsOf: fileURL, encoding: .utf8) {
            value.apply(wire: wire)
        }
        store = value
        return value
    }

    /// 把本端状态灌进 Store：学习词频（user TSV）+ 白名单配置，然后导出线文本。
    static func stageAndExport(userTsv: String, device: String, defaults: UserDefaults = .standard) -> String {
        queue.sync {
            let s = unlockedStore()
            stageInto(s, userTsv: userTsv, device: device, defaults: defaults)
            persistLocked(s)
            return s.exportWire()
        }
    }

    /// 接收对端线文本：合并 → （可选）叠加本端最新状态 → 落盘 → 返回合并后的线文本/词频/配置。
    static func mergeIncoming(
        wire: String,
        local: (tsv: String, device: String)? = nil,
        defaults: UserDefaults = .standard
    ) -> (applied: Int, replyWire: String, wordfreqTsv: String, settings: [String: String]) {
        queue.sync {
            let s = unlockedStore()
            let applied = s.apply(wire: wire)
            guard applied >= 0 else { return (-1, "", "", [:]) }
            if let local {
                stageInto(s, userTsv: local.tsv, device: local.device, defaults: defaults)
            }
            persistLocked(s)
            return (applied, s.exportWire(), s.wordfreqTSV(), s.settingsSnapshot())
        }
    }

    /// 把白名单配置快照回写到 UserDefaults（忽略不在白名单中的键，防越权改设置）。
    @discardableResult
    static func applySettings(_ snapshot: [String: String], to defaults: UserDefaults = .standard) -> Int {
        var applied = 0
        for key in settingsKeys {
            guard let text = snapshot[key] else { continue }
            if boolKeys.contains(key) {
                defaults.set(text == "1" || text == "true", forKey: key)
            } else if intKeys.contains(key), let n = Int(text) {
                defaults.set(n, forKey: key)
            } else if dataKeys.contains(key), let data = text.data(using: .utf8) {
                defaults.set(data, forKey: key)
            } else {
                defaults.set(text, forKey: key)
            }
            applied += 1
        }
        return applied
    }

    private static func stageInto(_ store: LianaSyncStore, userTsv: String, device: String, defaults: UserDefaults) {
        let wall = UInt64(Date().timeIntervalSince1970 * 1000)
        for line in userTsv.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 2, !parts[0].hasPrefix("@"),
                  let freq = Int64(parts[1]), freq > 0, !parts[0].isEmpty else { continue }
            store.pushWordFreq(key: "lex", word: String(parts[0]), delta: freq, wallMs: wall, device: device)
        }
        for key in settingsKeys {
            guard let value = defaults.object(forKey: key) else { continue }
            let text: String
            if let bool = value as? Bool, boolKeys.contains(key) { text = bool ? "1" : "0" }
            else if let string = value as? String { text = string }
            else if let int = value as? Int { text = String(int) }
            else if let data = value as? Data, let string = String(data: data, encoding: .utf8) { text = string }
            else { continue }
            store.pushSetting(key: key, value: text, wallMs: wall, device: device)
        }
    }

    private static func persistLocked(_ store: LianaSyncStore) {
        try? store.exportWire().write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
