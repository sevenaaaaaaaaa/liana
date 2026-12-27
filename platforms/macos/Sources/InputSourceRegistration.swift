import Foundation

/// 一次安装对应一个容器及其声明的模式，统一持久化到第三方表。
/// 容器不能仅凭 TIS 的 selectable=false 被忽略：旧版曾将它同时写进两张表。
struct InputSourceRegistration {
    typealias Entry = [String: Any]
    let bundleID: String
    let modeIDs: [String]

    static let historicalBundleIDs: Set<String> = [
        "dev.inputflow.ime", "dev.inputflow.inputmethod", "dev.inputflow.inputmethod.dev",
        "dev.liana.ime", "dev.liana.inputmethod.ime",
    ]

    var managedBundleIDs: Set<String> { Self.historicalBundleIDs.union([bundleID]) }
    func owns(_ entry: Entry) -> Bool {
        guard let id = entry["Bundle ID"] as? String else { return false }
        return managedBundleIDs.contains(id)
    }

    var canonicalEntries: [Entry] {
        [["Bundle ID": bundleID, "InputSourceKind": "Keyboard Input Method"]]
            + modeIDs.map { ["Bundle ID": bundleID, "InputSourceKind": "Input Mode", "Input Mode": $0] }
    }

    /// 容器的默认 enabled 标志不是用户已添加的证据；必须有持久化模式。
    func hasModeRegistration(hitoolbox: [Entry], thirdParty: [Entry]) -> Bool {
        (hitoolbox + thirdParty).contains { entry in
            guard owns(entry) else { return false }
            if modeIDs.isEmpty { return entry["InputSourceKind"] as? String == "Keyboard Input Method" }
            guard entry["InputSourceKind"] as? String == "Input Mode",
                  let mode = entry["Input Mode"] as? String,
                  let parent = entry["Bundle ID"] as? String else { return false }
            return mode.hasPrefix(parent + ".")
        }
    }

    struct Result {
        let hitoolbox: [Entry]
        let thirdParty: [Entry]
        let changed: Bool
    }

    /// 纯函数：移除自己的旧注册，保留其他输入法及其顺序/附加字段，追加唯一声明。
    /// enabled=false 用于卸载；清理不会依赖某一瞬间的 TIS 缓存枚举。
    func normalize(hitoolbox: [Entry], thirdParty: [Entry], enabled: Bool) -> Result {
        let hb = hitoolbox.filter { !owns($0) }
        let tp = thirdParty.filter { !owns($0) } + (enabled ? canonicalEntries : [])
        return Result(hitoolbox: hb, thirdParty: tp,
            changed: !Self.equal(hitoolbox, hb) || !Self.equal(thirdParty, tp))
    }

    func isCanonical(hitoolbox: [Entry], thirdParty: [Entry]) -> Bool {
        // 只要求「没有重复、没有旧 ID、没有跨表」；不要求每个声明模式都被系统持久化。
        // macOS 只保留用户实际启用的模式（默认通常只有主模式），把「全部声明模式都在」
        // 当成唯一性条件会在多语言包里永远误报。
        !hitoolbox.contains(where: owns) && canonicalSubset(thirdParty.filter(owns))
    }

    /// 系统菜单里实际可选的模式：允许系统只保留声明的子集，但不得重复或出现未声明 ID。
    func acceptsVisibleSourceIDs(_ ids: [String]) -> Bool {
        guard !ids.isEmpty, Set(ids).count == ids.count else { return false }
        if modeIDs.isEmpty { return ids == [bundleID] }
        let allowed = Set(modeIDs)
        return ids.allSatisfy { allowed.contains($0) }
    }

    /// 容器恰好一条；模式 ID 必须来自 Info.plist 声明、不得重复；至少一条模式。
    private func canonicalSubset(_ entries: [Entry]) -> Bool {
        let containers = entries.filter { $0["InputSourceKind"] as? String == "Keyboard Input Method" }
        guard containers.count == 1 else { return false }
        let allowed = Set(modeIDs)
        var seen = Set<String>()
        var modes = 0
        for entry in entries where entry["InputSourceKind"] as? String == "Input Mode" {
            guard let id = entry["Input Mode"] as? String, allowed.contains(id) else { return false }
            guard seen.insert(id).inserted else { return false }
            modes += 1
        }
        return modes > 0
    }

    static func equal(_ left: [Entry], _ right: [Entry]) -> Bool {
        NSArray(array: left).isEqual(to: right)
    }

    /// 系统会按自己的顺序持久化第三方表（实测把模式行写在容器行之前），
    /// 所以"内容是否一致"不能依赖数组顺序，否则自检与写入回读核对会永远失败。
    static func equalIgnoringOrder(_ left: [Entry], _ right: [Entry]) -> Bool {
        left.map(stableKey).sorted() == right.map(stableKey).sorted()
    }

    private static func stableKey(_ entry: Entry) -> String {
        entry.keys.sorted().map { $0 + "=" + stableValue(entry[$0]) }.joined(separator: "\u{1F}")
    }

    private static func stableValue(_ value: Any?) -> String {
        switch value {
        case .none: return "n"
        case let v as String: return "s:" + v
        case let v as Bool: return "b:" + (v ? "1" : "0")
        case let v as Int: return "i:" + String(v)
        case let v as Double: return "d:" + String(v)
        case let v as [Any]: return "a:[" + v.map { stableValue($0) }.joined(separator: ",") + "]"
        case let v as [String: Any]:
            return "o:{" + v.keys.sorted().map { $0 + "=" + stableValue(v[$0]) }.joined(separator: ",") + "}"
        case let v?: return "x:" + String(describing: v)
        }
    }

    /// 只接受 Info.plist 声明且可见的模式，防止把历史或临时构建模式再次启用。
    static func declaredModes(in info: [String: Any], bundleID: String) -> [String] {
        guard let component = info["ComponentInputModeDict"] as? [String: Any],
              let modes = component["tsInputModeListKey"] as? [String: [String: Any]] else { return [] }
        let ordered = component["tsVisibleInputModeOrderedArrayKey"] as? [String] ?? modes.keys.sorted()
        var seen = Set<String>()
        return ordered.filter { id in
            guard id.hasPrefix(bundleID + "."), let mode = modes[id],
                  mode["TISInputSourceID"] as? String == id,
                  mode["tsInputModeIsVisibleKey"] as? Bool != false else { return false }
            return seen.insert(id).inserted
        }
    }
}
