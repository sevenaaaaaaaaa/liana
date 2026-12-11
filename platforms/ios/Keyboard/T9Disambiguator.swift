import Foundation

/// T9 多读音消歧：九宫格的一串数字可以对应多个拼音读音（94264 = xiang / zhang），
/// 只展示其中一个读音的候选等于剥夺用户选择——这是移动端的老顽疾。
///
/// 做法：把同码词按读音分组，读音按「组内最高词频」排序取前 N 个，
/// 候选轮询交错排列（读音1第1、读音2第1、读音3第1、读音1第2…），
/// 让每个可能的读音都出现在候选栏第一屏。学习过的词在组内优先。
///
/// 纯逻辑、无 UIKit：进 test-logic 回归。
enum T9Disambiguator {

    struct Word {
        let text: String
        /// 完整拼音（xiang / zhangfa）；同码词以此分组。
        let reading: String
        let frequency: Int
        let learned: Int
    }

    /// 按读音分组。组序 = 组内最高词频降序；组内 = 学习次数降序 → 词频降序。
    static func groups(of words: [Word]) -> [(reading: String, words: [Word])] {
        var byReading: [String: [Word]] = [:]
        var order: [String] = []
        for word in words {
            if byReading[word.reading] == nil { order.append(word.reading) }
            byReading[word.reading, default: []].append(word)
        }
        return order
            .compactMap { reading -> (String, [Word])? in
                guard let list = byReading[reading] else { return nil }
                let members = list.sorted {
                    $0.learned != $1.learned ? $0.learned > $1.learned : $0.frequency > $1.frequency
                }
                return (reading, members)
            }
            .sorted {
                let a = $0.words.map { max($0.frequency, $0.learned * 10_000) }.max() ?? 0
                let b = $1.words.map { max($0.frequency, $0.learned * 10_000) }.max() ?? 0
                return a > b
            }
    }

    /// 消歧后的候选：前 maxReadings 个读音轮询交错，每读音最多 perReading 个。
    /// 返回 Word（带 learned）——学习过的词在组内已浮到首位，merged 层的全局
    /// 提权还要用它。
    static func interleaved(words: [Word], maxReadings: Int = 3, perReading: Int = 8) -> [Word] {
        let groups = groups(of: words).prefix(maxReadings)
        var output: [Word] = []
        var seen = Set<String>()
        var depth = 0
        outer: while depth < perReading {
            var hasMore = false
            for group in groups where depth < group.words.count {
                hasMore = true
                let word = group.words[depth]
                if seen.insert(word.text).inserted {
                    output.append(word)
                    if output.count >= maxReadings * perReading { break outer }
                }
            }
            guard hasMore else { break }
            depth += 1
        }
        return output
    }

    /// preedit 用：可读音列表（xiang · zhang），最多 maxReadings 个。
    static func readingHints(of words: [Word], maxReadings: Int = 3) -> String {
        groups(of: words).prefix(maxReadings).map(\.reading).joined(separator: " · ")
    }
}
