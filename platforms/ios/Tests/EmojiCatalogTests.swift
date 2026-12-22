import Foundation

/// 本地表情目录回归：分类/去重/搜索排序/最近使用。
@main
struct EmojiCatalogTests {
    static func main() {
        precondition(EmojiCatalog.categories.count >= 12, "至少 12 个表情分类")
        precondition(Set(EmojiCatalog.categories).count == EmojiCatalog.categories.count, "分类名不得重复")
        precondition(EmojiCatalog.entries.count >= 400, "表情总数应 >= 400，实际 \(EmojiCatalog.entries.count)")

        let glyphs = EmojiCatalog.entries.map(\.glyph)
        precondition(Set(glyphs).count == glyphs.count, "表情全表不得重复")
        for category in EmojiCatalog.categories {
            let list = EmojiCatalog.glyphs(in: category)
            precondition(list.count >= 18, "分类 \(category) 至少 18 个表情，实际 \(list.count)")
        }
        for entry in EmojiCatalog.entries {
            precondition(!entry.name.isEmpty, "表情 \(entry.glyph) 缺少中文名")
            precondition(!entry.aliases.isEmpty, "表情 \(entry.glyph) 缺少别名")
            precondition(EmojiCatalog.isEmojiGlyph(entry.glyph), "\(entry.glyph) 应被识别为表情")
        }

        // 拼音精确/前缀、英文、中文名搜索
        precondition(EmojiCatalog.search("daxiao").first == "😄", "daxiao 首选应为 😄，实际 \(EmojiCatalog.search("daxiao").prefix(5))")
        precondition(EmojiCatalog.search("xiaolian").first == "😀", "xiaolian 首选应为 😀")
        precondition(EmojiCatalog.search("aixin").first == "❤️", "aixin 首选应为 ❤️，实际 \(EmojiCatalog.search("aixin").prefix(5))")
        let cool = EmojiCatalog.search("ku")
        precondition(cool.prefix(3).contains("😎"), "ku 应搜到 😎，实际 \(cool.prefix(5))")
        precondition(EmojiCatalog.search("玫瑰").first == "🌹", "中文名「玫瑰」应搜到 🌹")
        let hearts = EmojiCatalog.search("heart", limit: 30)
        precondition(hearts.contains("❤️") && hearts.contains("💔"), "英文别名 heart 应搜到爱心类")
        precondition(EmojiCatalog.search("zzzzzz-not-found").isEmpty, "无匹配返回空")
        precondition(EmojiCatalog.search("   ").isEmpty, "空查询返回空")
        precondition(EmojiCatalog.search("xiao", limit: 5).count <= 5, "limit 应生效")
        let all = EmojiCatalog.search("xiao", limit: 500)
        precondition(Set(all).count == all.count, "搜索结果不得重复")

        // 最近使用：去重置顶、上限 40；无记录时回退到精选
        let suite = "EmojiCatalogTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(EmojiCatalog.recentGlyphs(defaults: defaults).isEmpty, "初始无最近使用")
        precondition(EmojiCatalog.recentsOrDefaults(defaults: defaults).first == "😀", "无最近使用回退到精选")
        EmojiCatalog.recordRecent("😀", defaults: defaults)
        EmojiCatalog.recordRecent("😂", defaults: defaults)
        EmojiCatalog.recordRecent("😀", defaults: defaults)
        precondition(EmojiCatalog.recentGlyphs(defaults: defaults) == ["😀", "😂"], "最近使用应去重置顶")
        EmojiCatalog.recordRecent("不是表情", defaults: defaults)
        precondition(EmojiCatalog.recentGlyphs(defaults: defaults) == ["😀", "😂"], "非法表情不记录")
        for glyph in glyphs.prefix(60) { EmojiCatalog.recordRecent(glyph, defaults: defaults) }
        precondition(EmojiCatalog.recentGlyphs(defaults: defaults).count == EmojiCatalog.maxRecents, "最近使用上限应为 40")

        // 表情判定：中文/英文/数字不能误判为表情
        precondition(EmojiCatalog.isEmojiGlyph("❤️"))
        precondition(EmojiCatalog.isEmojiGlyph("👨‍👩‍👧‍👦"))
        precondition(!EmojiCatalog.isEmojiGlyph("你好"))
        precondition(!EmojiCatalog.isEmojiGlyph("nihao"))
        precondition(!EmojiCatalog.isEmojiGlyph("123"))

        print("EmojiCatalog: \(EmojiCatalog.entries.count) 表情 / \(EmojiCatalog.categories.count) 分类，搜索与最近使用通过")
    }
}
