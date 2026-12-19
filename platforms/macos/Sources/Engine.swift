import Foundation

struct Candidate: Codable {
    let text: String
    let consumed: Int
    let kind: String
    let comment: String?
    /// comment 为拼音读音时的匹配情况："exact"（与输入拼写一致）/ "corrected"（纠错、模糊音、简拼、补全）；
    /// nil 表示 comment 是标签（短语、表情名等），始终显示。
    var reading: String? = nil
}

struct Composition: Codable {
    let mode: String
    let raw: String
    let preedit: String
    /// 英文串（网址/邮箱/英文词）：无任何含汉字候选。空格原样上屏、数字不选候选。
    let englishLike: Bool?
    let candidates: [Candidate]

    static let empty = Composition(mode: "pinyin", raw: "", preedit: "", englishLike: nil, candidates: [])
}

/// 术语提炼结果（喂食层，纯统计）。
struct FeedTerm: Codable {
    let term: String
    let count: Int
}

/// 营养库条目。
struct NutritionItem: Codable {
    let term: String
    let keys: String
    let source: String
    let strength: Int
    let addedAt: UInt64
}

/// 一次选词的评估（E3 反事实对比）：实际首选命中 vs 基线（无学习）首选命中。
struct SelectionEvalData: Codable {
    let actualTop1: Bool
    let baseTop1: Bool
    let reselect: Bool
    let altRank: Bool
}

/// 当前会话已加载词典的实时统计。
struct DictStats: Codable {
    let keys: Int
    let entries: Int
    let hasLm: Bool
    let lmEntries: Int
}

/// 外部词库导入报告（.scel / .dict.yaml / .tsv / .txt / .ifd）。
struct DictImportReport: Codable {
    let total: Int
    let imported: Int
    let skipped: Int
    let errors: [String]
}

/// 内核 C ABI 的 Swift 封装。会话只在本进程内存中，不做任何网络访问。
final class LianaEngine {
    private var handle: OpaquePointer?
    /// 组合态缓存：内核的 JSON 编解码 + Swift JSONDecoder 每次约 90µs，
    /// 而每个按键会问 3~5 次（hasComposition / mode / 候选 / 英文串判定），
    /// 缓存后只在真正变更内核状态后失效。
    private var cachedComposition: Composition?

    /// 可选的外部主词典：~/Library/Application Support/Liana/base.ifd（动态探测，热重载时可生效）
    static func externalDictPath() -> String? {
        let path = NSHomeDirectory() + "/Library/Application Support/Liana/base.ifd"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    init(mode: String = "pinyin") {
        // 基础词库 + 词包目录（本机应用名、官方领域词包、用户导入词库等）；进程内共享同一份
        handle = mode.withCString { m in
            AppNameLexicon.directory.withCString { layers in
                if let dict = Self.externalDictPath() {
                    return dict.withCString { path in liana_new_with_layers(m, path, layers) }
                }
                return liana_new_with_layers(m, nil, layers)
            }
        }
        if handle == nil {
            handle = mode.withCString { liana_new($0) }
        }
        applyTargetLanguage()
    }

    /// 目标语言候选（「打中文，候选里直接出英文」）。
    ///
    /// 默认关闭 `off`：日常保持纯中文候选不干扰选词；用户可在设置开启或快速连按三下 `l` 切换。
    func applyTargetLanguage() {
        guard let handle else { return }
        let code = UserDefaults.standard.string(forKey: "liana.targetLanguage") ?? "off"
        code.withCString { _ = liana_set_target_language(handle, $0) }
        invalidateComposition()
    }

    /// 上屏后的离线联想词（用户二元组 + 词典扩展词 + LMC2 搭配模型）。
    func predictions(limit: Int = 9) -> [Candidate] {
        guard let h = handle,
              let json = takeString(liana_predictions_json(h, UInt32(max(1, limit)))),
              let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([Candidate].self, from: data)
        else { return [] }
        return list
    }

    /// 热重载共享词库（启停/导入词库后立即生效，无需重启输入法）。返回重载后总词条数。
    @discardableResult
    func reloadDictionary() -> Int {
        guard let h = handle else { return -1 }
        let count: Int32 = AppNameLexicon.directory.withCString { layers in
            if let dict = Self.externalDictPath() {
                return dict.withCString { path in liana_reload_dict(h, path, layers) }
            }
            return liana_reload_dict(h, nil, layers)
        }
        invalidateComposition()
        return Int(count)
    }

    /// 当前会话真实词典统计（词条数、索引键数、搭配模型条数）。
    func dictStats() -> DictStats? {
        guard let h = handle,
              let json = takeString(liana_dict_stats_json(h)),
              let data = json.data(using: .utf8),
              let stats = try? JSONDecoder().decode(DictStats.self, from: data)
        else { return nil }
        return stats
    }

    /// 导入或校验外部词库（支持搜狗 .scel、Rime .dict.yaml/.yaml、.tsv、.txt、.ifd）。
    static func importDictFile(srcPath: String, destTsvPath: String?) -> DictImportReport {
        let json: String? = srcPath.withCString { src in
            let invoke: (UnsafePointer<CChar>?) -> String? = { base in
                if let dest = destTsvPath {
                    return dest.withCString { d in takeStatic(liana_import_dict_file(src, d, base)) }
                }
                return takeStatic(liana_import_dict_file(src, nil, base))
            }
            if let base = externalDictPath() {
                return base.withCString { invoke($0) }
            }
            return invoke(nil)
        }
        guard let json,
              let data = json.data(using: .utf8),
              let report = try? JSONDecoder().decode(DictImportReport.self, from: data)
        else {
            return DictImportReport(total: 0, imported: 0, skipped: 1, errors: ["解析导入报告失败"])
        }
        return report
    }

    deinit {
        if let h = handle {
            liana_free(h)
        }
    }

    private func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { liana_free_string(ptr) }
        return String(cString: ptr)
    }

    var composition: Composition {
        if let cached = cachedComposition { return cached }
        guard let h = handle,
              let json = takeString(liana_composition_json(h)),
              let data = json.data(using: .utf8),
              let comp = try? JSONDecoder().decode(Composition.self, from: data)
        else { return .empty }
        cachedComposition = comp
        return comp
    }

    /// 内核状态变了：下一次读组合态重新解码。
    private func invalidateComposition() {
        cachedComposition = nil
    }

    /// 只问「有没有组合」：走 C ABI 的位判断，不产生 JSON。
    var hasComposition: Bool {
        guard let h = handle else { return false }
        return liana_has_composition(h) == 1
    }

    /// 当前模式 id：同样不走组合态 JSON。
    var mode: String {
        guard let h = handle, let s = takeString(liana_mode(h)) else { return "pinyin" }
        return s
    }

    @discardableResult
    func feed(_ ch: Character) -> Bool {
        guard let h = handle else { return false }
        let ok = String(ch).withCString { liana_feed(h, $0) == 1 }
        invalidateComposition()
        return ok
    }

    @discardableResult
    func backspace() -> Bool {
        guard let h = handle else { return false }
        let ok = liana_backspace(h) == 1
        invalidateComposition()
        return ok
    }

    func clear() {
        if let h = handle { liana_clear(h) }
        invalidateComposition()
    }

    /// 重置预测与个人二元组上下文（切应用、回车、标点、光标移动等句界处调用）。
    func resetContext() {
        if let h = handle { liana_reset_context(h) }
    }

    /// 候选是否以繁体呈现（学习与重排仍以简体为准）。
    var isTraditional: Bool {
        guard let h = handle else { return false }
        return liana_traditional(h) == 1
    }

    func setTraditional(_ on: Bool) {
        if let h = handle { _ = liana_set_traditional(h, on ? 1 : 0) }
        invalidateComposition()
    }

    func setMode(_ id: String) {
        if let h = handle { _ = id.withCString { liana_set_mode(h, $0) } }
        invalidateComposition()
    }

    func select(_ index: Int) -> String? {
        guard let h = handle else { return nil }
        let text = takeString(liana_select(h, UInt32(index)))
        invalidateComposition()
        return text
    }

    /// 把第 index 个候选提到第一位（同层内换位，不改学习记录）。
    @discardableResult
    func promote(_ index: Int) -> Bool {
        guard let h = handle else { return false }
        let ok = liana_promote(h, UInt32(index)) == 1
        invalidateComposition()
        return ok
    }

    /// 钉选候选（微信式「固定到首位」）：同层内置顶并持久化。
    @discardableResult
    func pinCandidate(_ text: String) -> Bool {
        guard let h = handle else { return false }
        let ok = text.withCString { liana_pin_candidate(h, $0) } == 1
        invalidateComposition()
        return ok
    }

    /// 屏蔽候选（「不再显示这个词」）：多字词才生效；同时清除其个人词频。
    @discardableResult
    func banCandidate(_ text: String) -> Bool {
        guard let h = handle else { return false }
        let ok = text.withCString { liana_ban_candidate(h, $0) } == 1
        invalidateComposition()
        return ok
    }

    /// 停顿档模型是否已挂载（决定长句重排走进程内档还是 llama 兜底）。
    var pauseRerankAvailable: Bool {
        guard let h = handle else { return false }
        return liana_pause_rerank_ready(h) == 1
    }

    /// 停顿接手：25M 高精度模型对当前组合态做一次层内融合重排。
    /// 返回 true 表示首选变了（调用方刷新候选窗）。
    @discardableResult
    func pauseRerank() -> Bool {
        guard let h = handle else { return false }
        let changed = liana_pause_rerank(h) == 1
        invalidateComposition()
        return changed
    }

    func commitRaw() -> String? {
        guard let h = handle else { return nil }
        let text = takeString(liana_commit_raw(h))
        invalidateComposition()
        return text
    }

    func exportUserModel() -> String {
        guard let h = handle, let s = takeString(liana_user_export(h)) else { return "" }
        return s
    }

    @discardableResult
    /// 把一句话翻成目标语言（en/ja/ko/fr/de/es/ru）：离线对照表 + 最长匹配，不联网。
    /// 与 iOS 共用同一套规则（内核 liana-gloss），差别只在调用方怎么展示。
    func translate(_ text: String, lang: String) -> String {
        text.withCString { textPointer in
            lang.withCString { langPointer in
                takeString(liana_translate(textPointer, langPointer)) ?? ""
            }
        }
    }

    func importUserModel(_ tsv: String) -> Int {
        guard let h = handle else { return -1 }
        let n = Int(tsv.withCString { liana_user_import(h, $0) })
        invalidateComposition()
        return n
    }

    /// 外部上屏（语音识别结果）的学习：记词 + 二元组上下文，与打字共享一套学习。
    func recordCommit(_ text: String) {
        guard let h = handle, !text.isEmpty else { return }
        _ = text.withCString { liana_record_commit(h, $0) }
        invalidateComposition()
    }

    // MARK: - 知你教学层（ADR-0008 E1）：选词/删除序列 → 共享账本，排序接 adjust

    /// 会话激活时同步决策上下文与开关（app/hour/now 由前端供给）。
    func setEvolutionContext(app: String?, hour: UInt32, enabled: Bool) {
        guard let h = handle else { return }
        let now = UInt64(Date().timeIntervalSince1970)
        let cApp = app ?? ""
        _ = cApp.withCString { liana_set_evolution_context(h, $0, hour, enabled ? 1 : 0, now) }
        invalidateComposition()
    }

    /// 选词上屏后确认一次：数字键选了第 2+ 候选时 altRank = true。
    func noteEvolutionSelection(altRank: Bool) {
        guard let h = handle else { return }
        _ = liana_evolution_note_selection(h, altRank ? 1 : 0, UInt64(Date().timeIntervalSince1970))
        invalidateComposition()
    }

    /// 无组合态的删除键：交给内核判定是否「选了又删」。
    func noteEvolutionDelete() {
        guard let h = handle else { return }
        _ = liana_evolution_note_delete(h, UInt64(Date().timeIntervalSince1970))
        invalidateComposition()
    }

    /// 取走最近一次选词的评估（note_selection 之后调用；取走即清）。
    func takeEvolutionEval() -> SelectionEvalData? {
        guard let h = handle,
              let json = takeString(liana_evolution_eval_json(h)),
              let data = json.data(using: .utf8),
              let eval = try? JSONDecoder().decode(SelectionEvalData.self, from: data)
        else { return nil }
        return eval
    }

    func exportEvolution() -> String {
        guard let h = handle, let s = takeString(liana_evolution_session_export(h)) else { return "" }
        return s
    }

    @discardableResult
    func importEvolution(_ tsv: String) -> Int {
        guard let h = handle else { return -1 }
        let n = Int(tsv.withCString { liana_evolution_session_import(h, $0) })
        invalidateComposition()
        return n
    }

    func forgetEvolution() {
        if let h = handle { liana_evolution_session_forget(h) }
        invalidateComposition()
    }

    // MARK: - 知你喂食层（ADR-0008 E2）：术语提炼 + 营养库

    /// 术语提炼（纯函数，不经会话）：反复出现的 n-gram，次数降序。
    static func feedExtract(_ text: String) -> [FeedTerm] {
        guard !text.isEmpty,
              let json = text.withCString({ takeStatic(liana_feed_extract_json($0)) }),
              let data = json.data(using: .utf8),
              let terms = try? JSONDecoder().decode([FeedTerm].self, from: data)
        else { return [] }
        return terms
    }

    /// 喂入营养词；按键串由内核按词典读音派生。
    @discardableResult
    func nutritionAdd(term: String, source: String, strength: UInt32) -> Bool {
        guard let h = handle else { return false }
        let ok = term.withCString { t in
            source.withCString { s in
                liana_nutrition_add(h, t, s, strength, UInt64(Date().timeIntervalSince1970)) == 1
            }
        }
        invalidateComposition()
        return ok
    }

    func nutritionList() -> [NutritionItem] {
        guard let h = handle,
              let json = takeString(liana_nutrition_list_json(h)),
              let data = json.data(using: .utf8),
              let items = try? JSONDecoder().decode([NutritionItem].self, from: data)
        else { return [] }
        return items
    }

    @discardableResult
    func nutritionForget(_ term: String) -> Bool {
        guard let h = handle else { return false }
        let ok = term.withCString { liana_nutrition_forget(h, $0) == 1 }
        invalidateComposition()
        return ok
    }

    func nutritionForgetAll() {
        if let h = handle { liana_nutrition_forget_all(h) }
        invalidateComposition()
    }

    func nutritionExport() -> String {
        guard let h = handle, let s = takeString(liana_nutrition_export(h)) else { return "" }
        return s
    }

    @discardableResult
    func nutritionImport(_ tsv: String) -> Int {
        guard let h = handle else { return -1 }
        let n = Int(tsv.withCString { liana_nutrition_import(h, $0) })
        invalidateComposition()
        return n
    }

    /// 导出备份包（明文 TSV + 版本头 + CRC32）；加密由 `BackupManager` 负责。
    func exportBackup() -> String {
        guard let h = handle, let s = takeString(liana_backup_export(h)) else { return "" }
        return s
    }

    /// 导入备份包，返回条目数；格式或校验失败返回 -1（不会改动现有数据）。
    @discardableResult
    func importBackup(_ text: String, merge: Bool) -> Int {
        guard let h = handle else { return -1 }
        let n = Int(text.withCString { liana_backup_import(h, $0, merge ? 1 : 0) })
        invalidateComposition()
        return n
    }

    // MARK: - 本地 AI 增强（目录与推荐；下载由 AIModelStore 负责）

    private static func takeStatic(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { liana_free_string(ptr) }
        return String(cString: ptr)
    }

    static func aiCatalog() -> [AIModelInfo] {
        guard let json = takeStatic(liana_ai_catalog_json()),
              let data = json.data(using: .utf8),
              let models = try? JSONDecoder().decode([AIModelInfo].self, from: data)
        else { return [] }
        return models
    }

    static func aiRecommend(totalRamMb: Int) -> AIRecommendationSet {
        guard let json = takeStatic(liana_ai_recommend_json(UInt64(totalRamMb))),
              let data = json.data(using: .utf8),
              let set = try? JSONDecoder().decode(AIRecommendationSet.self, from: data)
        else {
            return AIRecommendationSet(totalRamMb: totalRamMb, recommendations: [])
        }
        return set
    }
}

/// 知你学习开关（默认开）。关闭即停止记账与重排；账本清空走「忘记」。
enum EvolutionLearning {
    static let enabledKey = "LianaEvolutionEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: enabledKey)
    }

    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: enabledKey)
    }
}

enum LianaMode: String, CaseIterable {
    case pinyin
    case flypy
    case mspy
    case zrm
    case en
    case ja
    case ko
    case es

    var title: String {
        switch self {
        case .pinyin: return "拼音"
        case .flypy: return "小鹤双拼"
        case .mspy: return "微软双拼"
        case .zrm: return "自然码"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        }
    }

    /// 中英切换时记住上一个中文模式。
    /// 日文不算中文：中英切换不该把日语当回退目标（此前 `self != .en` 把 ja 也算成了中文）。
    var isChinese: Bool {
        switch self {
        case .pinyin, .flypy, .mspy, .zrm: return true
        case .en, .ja, .ko, .es: return false
        }
    }

    /// 使用中文全角标点的模式（日语标点后续单独处理）。
    var usesChinesePunctuation: Bool {
        switch self {
        case .pinyin, .flypy, .mspy, .zrm: return true
        case .en, .ja, .ko, .es: return false
        }
    }
}
