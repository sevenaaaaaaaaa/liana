import Foundation

/// 快速连按三次指定按键（如 `l l l`）的手势状态机。
///
/// 零 AppKit 依赖，可独立单测。
/// 设计约束：
/// - 必须从空缓冲开始连按 3 次同一字符（`""` → `"l"` → `"ll"` → 触发），避免日常拼写如 `hello` / `lili` / `liaoliao` 误触；
/// - 相邻两次击键间隔须 ≤ `maxInterval`（默认 0.35 秒），慢速打三字简拼 `lll` 照常输入；
/// - 键盘长按重复事件（`isRepeat == true`）不计入连按，并立即复位。
struct TripleTapKeyDetector {
    let targetKey: String
    let maxInterval: TimeInterval

    private(set) var tapCount: Int = 0
    private var lastTapAt: TimeInterval = 0

    init(targetKey: String = "l", maxInterval: TimeInterval = 0.35) {
        self.targetKey = targetKey
        self.maxInterval = maxInterval
    }

    mutating func reset() {
        tapCount = 0
        lastTapAt = 0
    }

    /// 在按键尚未喂入引擎前调用。
    /// - Parameters:
    ///   - key: 当前按下的字符（小写）。
    ///   - isRepeat: 是否为系统长按重复按键。
    ///   - rawBuffer: 喂入本键之前引擎当前的原始组合串。
    ///   - now: 当前单调时间（秒）。
    /// - Returns: `true` 表示完成快速三连按，调用方应清空已入缓冲的前两键并执行开关动作。
    mutating func process(key: String, isRepeat: Bool, rawBuffer: String, now: TimeInterval) -> Bool {
        guard !isRepeat, key == targetKey else {
            reset()
            return false
        }
        let doubleRaw = targetKey + targetKey
        if tapCount == 2, rawBuffer == doubleRaw, now - lastTapAt <= maxInterval {
            reset()
            return true
        }
        if tapCount == 1, rawBuffer == targetKey, now - lastTapAt <= maxInterval {
            tapCount = 2
            lastTapAt = now
            return false
        }
        if rawBuffer.isEmpty {
            tapCount = 1
            lastTapAt = now
        } else {
            reset()
        }
        return false
    }
}
