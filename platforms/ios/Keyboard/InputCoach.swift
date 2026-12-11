import Foundation

/// 「输入教练」的账本：按天记键数、上屏字数、删除、选词与首选命中。
///
/// 为什么要在键盘里记：语音、翻译、学习都在键盘扩展的沙盒里，宿主 app
/// 读不到。这些数字只存在本机 UserDefaults，不上传、不跨设备。
final class InputCoach {
    static let shared = InputCoach()

    struct Day: Codable, Equatable {
        var keys = 0
        var chars = 0
        var deletes = 0
        var selections = 0
        var top1Hits = 0
        var voiceChars = 0
    }

    struct Report {
        var windowDays: Int
        var activeDays: Int
        var keys: Int
        var chars: Int
        var deletes: Int
        var selections: Int
        var top1Hits: Int

        /// 首选命中率（百分数）。没有选词时为 0。
        var top1Rate: Double {
            selections > 0 ? Double(top1Hits) / Double(selections) * 100 : 0
        }
        /// 省下的击键：上屏字数 − 按键数，只取正的部分。
        var savedKeys: Int { max(0, chars - keys) }
        /// 每字平均按键数：越接近 1 越省。
        var keysPerChar: Double {
            chars > 0 ? Double(keys) / Double(chars) : 0
        }
    }

    private let storageKey = "coach.days.v2"
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var days: [String: Day]
    private var lastPrunedKey = ""
    /// 合并落盘的定时任务；见 scheduleFlush。
    private var flushWork: DispatchWorkItem?

    private static let dayKey: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: Day].self, from: data) {
            days = decoded
        } else {
            days = [:]
        }
        pruneLocked()
    }

    deinit {
        flushWork?.cancel()
    }

    // MARK: - 记账

    func noteKey() { mutate { $0.keys += 1 } }
    func noteDelete() { mutate { $0.deletes += 1 } }

    func noteChars(_ count: Int) {
        guard count > 0 else { return }
        mutate { $0.chars += count }
    }

    func noteVoice(_ count: Int) {
        guard count > 0 else { return }
        mutate { $0.voiceChars += count }
    }

    /// 选词：index 0 就是首选命中。
    func noteSelection(index: Int) {
        mutate {
            $0.selections += 1
            if index == 0 { $0.top1Hits += 1 }
        }
    }

    private func mutate(_ change: (inout Day) -> Void) {
        lock.lock()
        let key = Self.dayKey.string(from: Date())
        if key != lastPrunedKey {
            pruneLocked()
            lastPrunedKey = key
        }
        var today = days[key] ?? Day()
        change(&today)
        days[key] = today
        scheduleFlushLocked()
        lock.unlock()
    }

    /// 落盘合并：打字期每个按键都全量 JSON 编码 + 写 plist 太重，
    /// 1 秒内的记账合成一次写。内存里的数字始终是准的，只是晚一点进磁盘。
    private func scheduleFlushLocked() {
        flushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// 立即落盘（键盘收起时调用；进程被杀最多丢 1 秒账）。
    func flush() {
        lock.lock()
        flushWork?.cancel()
        flushWork = nil
        let snapshot = days
        lock.unlock()
        persist(snapshot)
    }

    // MARK: - 读

    /// 最近 n 天（含今天）的汇总。只统计有记录的日期。
    func report(days window: Int = 7) -> Report {
        let clampedWindow = max(1, window)
        lock.lock()
        let snapshot = days
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var keysToRead: [String] = []
        keysToRead.reserveCapacity(clampedWindow)
        for offset in 0..<clampedWindow {
            if let date = calendar.date(byAdding: .day, value: -offset, to: today) {
                keysToRead.append(Self.dayKey.string(from: date))
            }
        }
        lock.unlock()
        var totals = Day()
        var active = 0
        for key in keysToRead {
            guard let day = snapshot[key] else { continue }
            if day.keys == 0 && day.chars == 0 && day.voiceChars == 0 { continue }
            active += 1
            totals.keys += day.keys
            totals.chars += day.chars + day.voiceChars
            totals.deletes += day.deletes
            totals.selections += day.selections
            totals.top1Hits += day.top1Hits
        }
        return Report(windowDays: clampedWindow, activeDays: active, keys: totals.keys,
                      chars: totals.chars, deletes: totals.deletes,
                      selections: totals.selections, top1Hits: totals.top1Hits)
    }

    func today() -> Day {
        lock.lock()
        defer { lock.unlock() }
        return days[Self.dayKey.string(from: Date())] ?? Day()
    }

    func reset() {
        lock.lock()
        flushWork?.cancel()
        flushWork = nil
        days = [:]
        lock.unlock()
        defaults.removeObject(forKey: storageKey)
    }

    // MARK: - 落盘

    private func save() {
        lock.lock()
        let snapshot = days
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: Day]) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// 只留最近 30 天，别让账本无限长。
    private func pruneLocked() {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let cutoff = calendar.date(byAdding: .day, value: -30, to: today) else { return }
        let limit = Self.dayKey.string(from: cutoff)
        days = days.filter { $0.key >= limit }
    }
}
