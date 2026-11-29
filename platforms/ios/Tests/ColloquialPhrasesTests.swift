import Foundation

/// 口语整句表与错义覆盖的纯逻辑回归。三个真实翻车案例必须永远修死：
/// 你是谁（逐词拼出 You are who）、不是我（Is not I）、复盘（词表只有股市义）。
@main
struct ColloquialPhrasesTests {
    static func main() {
        // 整句命中：归一化后精确匹配，问句自带问号
        precondition(ColloquialPhrases.sentenceMatch("你是谁") == "Who are you?", "你是谁必须出 Who are you?")
        precondition(ColloquialPhrases.sentenceMatch("你是谁？") == "Who are you?", "句末问号要被归一化")
        precondition(ColloquialPhrases.sentenceMatch("不是我") == "Not me", "不是我必须出 Not me")
        precondition(ColloquialPhrases.sentenceMatch("在吗") == "You there?", "在吗要有地道的说法")
        precondition(ColloquialPhrases.sentenceMatch("我不知道") == "I don't know", "我不知道整句命中")
        precondition(ColloquialPhrases.sentenceMatch("加油") == "Go for it!", "加油不能直译成 come on baby 一类")

        // 未收录的句子不假装命中
        precondition(ColloquialPhrases.sentenceMatch("这是一句没收录的话") == nil, "未收录整句返回 nil")

        // 词级错义覆盖：词表里复盘只有「恢复交易」
        precondition(ColloquialPhrases.wordOverride("复盘") == "review", "复盘要覆盖成 review")
        precondition(ColloquialPhrases.wordOverride("点赞") == "like", "点赞要覆盖成 like")
        precondition(ColloquialPhrases.wordOverride("不存在的词") == nil, "没有覆盖的词返回 nil")

        // 归一化：句末多种标点、空白
        precondition(ColloquialPhrases.normalized("  在吗？！  ") == "在吗", "标点与空白都要剥掉")

        print("口语短语表：整句命中 / 未收录诚实返回 / 错义覆盖 / 归一化 全部通过")
    }
}
