import Foundation
import UIKit

/// 宿主 App ↔ 键盘扩展 双通道静默配置同步快照。
///
/// 所有字段均为可选，支持：
/// - 宿主「完整设置页」发布全量配置快照；
/// - 宿主「配色画廊」等子页仅发布局部变更，不覆盖用户在键盘里刚调过的其它手感项。
struct KeyboardConfigSnapshot: Codable, Equatable {
    var version: Int = 1
    var updatedAt: TimeInterval = Date().timeIntervalSinceReferenceDate

    // 外观与动效
    var appearance: Int?
    var colorway: String?
    var keyEffect: String?

    // 手感与几何
    var keyHeight: Double?
    var width: Double?
    var alignment: Double?
    var candidateFont: Double?
    var bottomPadding: Double?
    var entryPosition: Double?
    var nineKeyLayout: String?
    var gestureHold: Double?
    var inlineMarkedText: Bool?
    var haptics: Bool?
    var soundEnabled: Bool?

    // 符号页与 L1 顶栏快捷入口
    var symbolRows: [String]?
    var toolbarEntries: [String]?

    // 候选、联想与词库
    var predictionsEnabled: Bool?
    var enabledDictPacks: [String]?
    var dictRevision: Int?

    // 双语与云端翻译
    var bilingualOn: Bool?
    var translationTarget: String?
    var cloudEnabled: Bool?
    var cloudBaseURL: String?
    var cloudModel: String?
    var cloudAPIKey: String?

    init(
        updatedAt: TimeInterval = Date().timeIntervalSinceReferenceDate,
        appearance: Int? = nil,
        colorway: String? = nil,
        keyEffect: String? = nil,
        keyHeight: Double? = nil,
        width: Double? = nil,
        alignment: Double? = nil,
        candidateFont: Double? = nil,
        bottomPadding: Double? = nil,
        entryPosition: Double? = nil,
        nineKeyLayout: String? = nil,
        gestureHold: Double? = nil,
        inlineMarkedText: Bool? = nil,
        haptics: Bool? = nil,
        soundEnabled: Bool? = nil,
        symbolRows: [String]? = nil,
        toolbarEntries: [String]? = nil,
        predictionsEnabled: Bool? = nil,
        enabledDictPacks: [String]? = nil,
        dictRevision: Int? = nil,
        bilingualOn: Bool? = nil,
        translationTarget: String? = nil,
        cloudEnabled: Bool? = nil,
        cloudBaseURL: String? = nil,
        cloudModel: String? = nil,
        cloudAPIKey: String? = nil
    ) {
        self.updatedAt = updatedAt
        self.appearance = appearance
        self.colorway = colorway
        self.keyEffect = keyEffect
        self.keyHeight = keyHeight
        self.width = width
        self.alignment = alignment
        self.candidateFont = candidateFont
        self.bottomPadding = bottomPadding
        self.entryPosition = entryPosition
        self.nineKeyLayout = nineKeyLayout
        self.gestureHold = gestureHold
        self.inlineMarkedText = inlineMarkedText
        self.haptics = haptics
        self.soundEnabled = soundEnabled
        self.symbolRows = symbolRows
        self.toolbarEntries = toolbarEntries
        self.predictionsEnabled = predictionsEnabled
        self.enabledDictPacks = enabledDictPacks
        self.dictRevision = dictRevision
        self.bilingualOn = bilingualOn
        self.translationTarget = translationTarget
        self.cloudEnabled = cloudEnabled
        self.cloudBaseURL = cloudBaseURL
        self.cloudModel = cloudModel
        self.cloudAPIKey = cloudAPIKey
    }
}

/// 双通道静默配置同步桥：
/// - 通道 1（优先）：App Group 共享 `UserDefaults(suiteName:)`（签有 App Group 权限时零剪贴板介入、无需完全访问）；
/// - 通道 2（自动降级）：仅含本机专属 UTI（`dev.liana.keyboard.config`）的 10 分钟过期 `localOnly` 剪贴板快照，
///   兼容个人重签无 App Group 的未签名 IPA；键盘每次 `viewWillAppear` 先查 `contains(pasteboardTypes:)`，
///   不存在专属 UTI 时零弹窗、零读取，存在时静默吸收并按 `updatedAt` 去重。
enum KeyboardConfigSync {
    static let appGroupID = "group.dev.liana.shared"
    static let defaultsKey = "liana.config.snapshot.v1"
    static let lastAppliedKey = "liana.config.lastAppliedAt.v1"
    static let pasteboardType = "dev.liana.keyboard.config"

    enum Channel: String, Equatable {
        case appGroup
        case pasteboard
    }

    /// 供单测注入的通道后端；生产默认走真实 App Group + UIPasteboard。
    static var sharedDefaultsProvider: () -> UserDefaults? = {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil else {
            return nil
        }
        return UserDefaults(suiteName: appGroupID)
    }

    static var pasteboardHasConfig: () -> Bool = {
        UIPasteboard.general.contains(pasteboardTypes: [pasteboardType])
    }

    static var pasteboardRead: () -> Data? = {
        UIPasteboard.general.data(forPasteboardType: pasteboardType)
    }

    static var pasteboardWrite: (Data) -> Void = { data in
        UIPasteboard.general.setItems(
            [[pasteboardType: data]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]
        )
    }

    /// 宿主侧发布配置快照：同时写入可用的 App Group（通道 1）与本地专属 UTI 降级通道（通道 2）。
    @discardableResult
    static func publish(_ snapshot: KeyboardConfigSnapshot) -> Channel? {
        guard let data = try? JSONEncoder().encode(snapshot) else { return nil }
        if let shared = sharedDefaultsProvider() {
            shared.set(data, forKey: defaultsKey)
            return .appGroup
        }
        pasteboardWrite(data)
        return .pasteboard
    }

    /// 键盘侧静默读取待应用的新快照（按 `updatedAt` 严格去重，不会重复覆盖本地微调）。
    static func consumePending(
        allowPasteboard: Bool,
        localDefaults: UserDefaults = .standard
    ) -> (snapshot: KeyboardConfigSnapshot, channel: Channel)? {
        let lastApplied = localDefaults.double(forKey: lastAppliedKey)
        // 通道 1：App Group
        if let shared = sharedDefaultsProvider(),
           let data = shared.data(forKey: defaultsKey),
           let snap = try? JSONDecoder().decode(KeyboardConfigSnapshot.self, from: data),
           snap.version == 1,
           snap.updatedAt > lastApplied + 0.0001 {
            localDefaults.set(snap.updatedAt, forKey: lastAppliedKey)
            return (snap, .appGroup)
        }
        // 通道 2：专属 UTI 剪贴板降级（先探针检查 UTI，不存在时不触碰剪贴板内容）
        guard allowPasteboard,
              pasteboardHasConfig(),
              let data = pasteboardRead(),
              let snap = try? JSONDecoder().decode(KeyboardConfigSnapshot.self, from: data),
              snap.version == 1,
              snap.updatedAt > lastApplied + 0.0001 else {
            return nil
        }
        localDefaults.set(snap.updatedAt, forKey: lastAppliedKey)
        return (snap, .pasteboard)
    }

    /// 读取宿主侧已保存的最近一份本地镜像，供宿主设置页回显。
    static func loadHostMirror(from defaults: UserDefaults = .standard) -> KeyboardConfigSnapshot {
        if let shared = sharedDefaultsProvider(),
           let data = shared.data(forKey: defaultsKey),
           let snap = try? JSONDecoder().decode(KeyboardConfigSnapshot.self, from: data) {
            return snap
        }
        if let data = defaults.data(forKey: defaultsKey),
           let snap = try? JSONDecoder().decode(KeyboardConfigSnapshot.self, from: data) {
            return snap
        }
        return KeyboardConfigSnapshot()
    }

    static func saveHostMirror(_ snapshot: KeyboardConfigSnapshot, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}
