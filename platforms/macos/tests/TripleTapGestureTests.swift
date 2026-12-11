import Foundation

// TripleTapKeyDetector 纯逻辑回归：验证快速连按三次 l 开关多语言候选的触发与防误触边界。

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TripleTapGestureTests {
    static func main() {
        // 1. 正常空缓冲快速三连按 l（间隔 < 0.35s）→ 第 3 下触发
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "", now: 10.00), "第 1 下不应触发")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "l", now: 10.15), "第 2 下不应触发")
            expect(d.process(key: "l", isRepeat: false, rawBuffer: "ll", now: 10.30), "第 3 下快速连按应触发")
            expect(d.tapCount == 0, "触发后应自动复位")
        }

        // 2. 慢速三按 l（超过 0.35s）→ 不触发，允许正常打简拼 lll
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "", now: 20.00), "慢速第 1 下")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "l", now: 20.50), "慢速第 2 下超阈值")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "ll", now: 20.60), "慢速第 3 下不应误触发")
        }

        // 3. 拼写中含连续 l（如 hello + l）→ 缓冲非空起手，绝不误触
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "he", now: 30.00), "hello 第 1 个 l")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "hel", now: 30.08), "hello 第 2 个 l")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "hell", now: 30.16), "helll 不应触发")
        }

        // 4. 中间夹杂其他字母（如 l i l l）→ 状态复位，不误触
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "", now: 40.00), "l")
            expect(!d.process(key: "i", isRepeat: false, rawBuffer: "l", now: 40.10), "i 应复位")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "li", now: 40.20), "l")
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "lil", now: 40.30), "l 不应触发")
        }

        // 5. 长按键盘自动重复（isRepeat = true）→ 不误触
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            expect(!d.process(key: "l", isRepeat: false, rawBuffer: "", now: 50.00), "按下 l")
            expect(!d.process(key: "l", isRepeat: true, rawBuffer: "l", now: 50.10), "重复事件不计数")
            expect(!d.process(key: "l", isRepeat: true, rawBuffer: "ll", now: 50.20), "重复事件不触发")
        }

        // 6. 触发后再连按三次 → 可来回开关
        do {
            var d = TripleTapKeyDetector(targetKey: "l", maxInterval: 0.35)
            _ = d.process(key: "l", isRepeat: false, rawBuffer: "", now: 60.00)
            _ = d.process(key: "l", isRepeat: false, rawBuffer: "l", now: 60.12)
            expect(d.process(key: "l", isRepeat: false, rawBuffer: "ll", now: 60.24), "第一次开关触发")
            _ = d.process(key: "l", isRepeat: false, rawBuffer: "", now: 61.00)
            _ = d.process(key: "l", isRepeat: false, rawBuffer: "l", now: 61.10)
            expect(d.process(key: "l", isRepeat: false, rawBuffer: "ll", now: 61.20), "第二次开关触发")
        }

        print("TripleTapGestureTests: all 6 cases passed")
    }
}
