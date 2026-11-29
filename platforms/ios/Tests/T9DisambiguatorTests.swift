import Foundation

/// T9 多读音消歧回归。真实翻车案例：94264 = xiang / zhang，
/// 候选栏只出高频族（想/香/向…），张/章/涨整族缺席且无法换读音。
@main
struct T9DisambiguatorTests {
    static func main() {
        // 模拟 94264 的同码词：xiang 族高频，zhang 族次之，yang 族最低
        let words = [
            T9Disambiguator.Word(text: "想", reading: "xiang", frequency: 9000, learned: 0),
            T9Disambiguator.Word(text: "香", reading: "xiang", frequency: 8000, learned: 0),
            T9Disambiguator.Word(text: "向", reading: "xiang", frequency: 7000, learned: 0),
            T9Disambiguator.Word(text: "张", reading: "zhang", frequency: 8500, learned: 0),
            T9Disambiguator.Word(text: "章", reading: "zhang", frequency: 6000, learned: 0),
            T9Disambiguator.Word(text: "涨", reading: "zhang", frequency: 5000, learned: 0),
            T9Disambiguator.Word(text: "样", reading: "yang", frequency: 7500, learned: 0),
        ]

        // 分组：三个读音都在，按组内最高词频排序
        let groups = T9Disambiguator.groups(of: words)
        precondition(groups.count == 3, "应分出 3 个读音，实际 \(groups.count)")
        precondition(groups[0].reading == "xiang" && groups[1].reading == "zhang" && groups[2].reading == "yang", "读音按组内最高词频排序")

        // 交错排列：每个读音的候选都进第一屏，用户可以选 zhang 族的字
        let candidates = T9Disambiguator.interleaved(words: words).map(\.text)
        precondition(candidates[0] == "想" && candidates[1] == "张" && candidates[2] == "样", "轮询交错：三家读音的首位都要进前排，实际 \(candidates.prefix(3))")
        precondition(candidates.contains("章") && candidates.contains("涨"), "zhang 族的字必须出现在候选里")
        precondition(candidates.count == 7, "去重后全部进候选")

        // 学习提权：选过「涨」后，它在 zhang 组内浮到首位，整组升到第一读音，
        // 候选第一格就是它；交错保留第二格给其他读音。
        let learnedWords = [
            words[3], // 张
            T9Disambiguator.Word(text: "涨", reading: "zhang", frequency: 5000, learned: 3),
            words[0], words[1], words[2], words[4],
        ]
        let learnedCandidates = T9Disambiguator.interleaved(words: learnedWords).map(\.text)
        precondition(learnedCandidates[0] == "涨", "学过的 涨 要进候选第一格（实际 \(learnedCandidates[0])）")
        precondition(learnedCandidates[1] == "想", "交错保留：第二格是其他读音的首位（实际 \(learnedCandidates[1])）")

        // 学习过的词以组内最高词频参与读音排序（learned×10000 加权）
        let learnedGroups = T9Disambiguator.groups(of: learnedWords)
        precondition(learnedGroups[0].reading == "zhang", "学过的词让 zhang 组整体浮到第一读音")

        // preedit 读音提示
        precondition(T9Disambiguator.readingHints(of: words) == "xiang · zhang · yang", "读音提示列出全部候选读音")

        // 边界：空输入、单读音
        precondition(T9Disambiguator.interleaved(words: []).isEmpty, "空输入无候选")
        precondition(T9Disambiguator.readingHints(of: []) == "", "空输入无读音提示")

        print("T9 消歧：\(T9Disambiguator.groups(of: words).count) 读音交错排列 / 学习提权 / 读音提示 全部通过")
    }
}
