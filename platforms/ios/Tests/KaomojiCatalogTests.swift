import Foundation

/// 颜文字目录回归：分类非空、全表无重复——表情入口扩容后不让脏数据进面板。
@main
struct KaomojiCatalogTests {
    static func main() {
        precondition(KaomojiCatalog.categories.count >= 8, "至少 8 个分类")
        for category in KaomojiCatalog.categories {
            precondition(!category.name.isEmpty, "分类名非空")
            precondition(category.faces.count >= 6, "分类 \(category.name) 至少 6 条")
        }
        let all = KaomojiCatalog.allFaces
        precondition(all.count == Set(all).count, "全表不得有重复颜文字：\(all.count - Set(all).count) 条重复")
        precondition(KaomojiCatalog.faces(in: 0).count == KaomojiCatalog.categories[0].faces.count, "faces(in:) 按分类返回")
        precondition(KaomojiCatalog.faces(in: 99).isEmpty, "越界分类返回空")

        print("颜文字目录：\(KaomojiCatalog.categories.count) 个分类 / \(all.count) 条，分类非空且全表无重复")
    }
}
