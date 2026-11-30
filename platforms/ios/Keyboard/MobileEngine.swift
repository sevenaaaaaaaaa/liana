import Foundation

/// 键盘能切的方案。rawValue 就是交给内核的语言 id（见 `liana_languages()`），
/// ja/ko/es 与另外四门中文方案同构：内核注册了什么，这里就能切到什么。
enum MobileInputMethod: String, CaseIterable {
    case pinyin, t9, flypy, mspy, zrm, wubi, handwriting
    case ja, ko, es
    var title: String {
        switch self {
        case .pinyin: return "全拼"
        case .t9: return "九宫格"
        case .flypy: return "小鹤双拼"
        case .mspy: return "微软双拼"
        case .zrm: return "自然码双拼"
        case .wubi: return "五笔 86"
        case .handwriting: return "手写"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        }
    }
    /// 平台自有、内核注册表里没有的方案。菜单把它们接在内核清单后面。
    static let platformOnly: [MobileInputMethod] = [.t9, .wubi, .handwriting]
    /// 模式键上的一两个字：12pt 的键放不下全名。
    var badge: String {
        switch self {
        case .pinyin: return "中"
        case .t9: return "九"
        case .flypy: return "鹤"
        case .mspy: return "微"
        case .zrm: return "自"
        case .wubi: return "五"
        case .handwriting: return "手"
        case .ja: return "あ"
        case .ko: return "한"
        case .es: return "ES"
        }
    }
    /// 交给系统的首选语言（影响候选栏、系统预测与听写）。
    var textLanguage: String {
        switch self {
        case .ja: return "ja-JP"
        case .ko: return "ko-KR"
        case .es: return "es-ES"
        default: return "zh-Hans"
        }
    }
    static var saved: Self { Self(rawValue: UserDefaults.standard.string(forKey: "keyboard.method") ?? "") ?? .pinyin }
}

/// The C session, dictionary I/O and decoders are owned by one worker queue.
/// No decode, dictionary initialization or persistence runs on the touch thread.
final class MobileEngine {
    enum Action {
        case feed(String), backspace, space, enter, literal(String), clear
        case select(Int, raw: String, text: String)
        case mode(String), traditional(Bool), save, importWords([MobileWord])
        case glide([CGPoint], [String: CGPoint], Bool)
        case handwriting([[[Double]]])
    }
    struct Snapshot {
        var raw = ""
        var preedit = ""
        var candidates: [String] = []
        var message: String?
    }
    struct Update {
        let sequence: Int
        let document: UUID?
        let snapshot: Snapshot
        let committed: String
        let deletes: Int
    }
    /// 合并后的候选：来源不同但统一带「学习次数」用于分层排序。
    private struct MergedCandidate {
        let text: String
        let core: Int?
        let learned: Int
    }
    var onUpdate: ((Update) -> Void)?
    /// 会话工厂。测试注入空实现即可模拟「设备上随包词典加载失败」的受限环境，
    /// 用来验证本地词库回退路径；生产环境保持为 nil，走 Rust 会话。
    var sessionFactory: ((String, String?) -> OpaquePointer?)?
    private let queue = DispatchQueue(label: "dev.liana.ios.decode", qos: .userInteractive)
    private var sequence = 0
    private var session: OpaquePointer?
    private var bundle = Bundle.main
    private var lexicon: MobileLexicon?
    private var mode = "pinyin"
    private var traditional = false
    private var raw = ""
    private var externalComposition = false
    private var choices: [(text: String, core: Int?)] = []
    private var decoded = Snapshot()
    private var handwriting: HandwritingRecognizer?
    /// 表情拼音搜索的会话（内核 emoji 解码器：141 表情带拼音别名）。
    private var emojiSession: OpaquePointer?
    private var layers: URL?
    private var composerCache: MobilePhraseComposer?
    private var syllableTableCache: Set<String>?
    private var singleCharacterCache: [String: String] = [:]
    /// 最近上屏内容尾部（最多 4 个字），用于「去/在/叫/老师…」的上下文重排。
    private var lastCommittedTail = ""

    /// 候选深度：候选条可横向滚动；会话仍只保留 9 个原始索引。
    private static let candidateLimit = 24

    private static let placeContexts = ["出差到", "住在", "飞往", "去", "到", "在", "回", "从", "往", "来", "驻"]
    private static let personContexts = ["老师", "同学", "同事", "叫", "是", "找"]

    func start(bundle: Bundle, mode: String) -> Int {
        self.bundle = bundle
        return submit(.mode(mode), document: nil)
    }
    @discardableResult
    func submit(_ action: Action, document: UUID?) -> Int {
        sequence += 1
        let number = sequence
        queue.async { [self] in
            autoreleasepool {
                var committed = ""
                var deletes = 0
                var message: String?
                switch action {
                case .mode(let value):
                    committed = commitAll()
                    save()
                    if let session { liana_free(session) }; session = nil
                    mode = value; raw = ""; choices = []; handwriting = nil
                    if !["wubi", "handwriting"].contains(mode) { createSession(sessionMode: mode == "t9" ? "pinyin" : mode) }
                case .feed(let text):
                    if externalComposition { committed = commitAll() }
                    if ["t9", "wubi"].contains(mode) {
                        if mode == "wubi", raw.count >= 4 { committed = commitAll() }
                        raw += text.lowercased()
                    } else if let session {
                        for character in text { _ = liana_feed(session, String(character)) }
                    } else {
                        // 会话没建起来（设备上随包词典加载失败）时也要留得住输入，
                        // 交给本地词库的回退路径组合候选，不能整串丢掉。
                        raw += text.lowercased()
                    }
                case .backspace:
                    if externalComposition { raw = ""; choices = []; externalComposition = false }
                    else if raw.isEmpty { deletes = 1 }
                    else if let session { _ = liana_backspace(session) }
                    else { raw.removeLast(); choices = [] }
                case .space:
                    if !choices.isEmpty { committed = select(0) }
                    else if !raw.isEmpty { committed = commitAll() }
                    else { committed = " " }
                case .enter: committed = raw.isEmpty && choices.isEmpty ? "\n" : commitAll()
                case .literal(let text): committed = commitAll() + text
                case .clear: raw = ""; choices = []; externalComposition = false; lastCommittedTail = ""; if let session { liana_clear(session) }
                case .select(let index, let expected, let text):
                    if externalComposition, raw == expected {
                        committed = text; database().learn(text, raw: raw); learnedCache = nil
                        raw = ""; choices = []; externalComposition = false
                        if let session { liana_clear(session) }
                    } else if raw == expected, choices.indices.contains(index), choices[index].text == text { committed = select(index) }
                    else if raw.hasPrefix(expected), !expected.isEmpty {
                        // A new key may have reached the worker while an older candidate
                        // was still visible. Consume only that candidate's displayed prefix.
                        let suffix = String(raw.dropFirst(expected.count))
                        if let session {
                            liana_clear(session)
                            for c in expected { _ = liana_feed(session, String(c)) }
                            refresh()
                            if let match = choices.firstIndex(where: { $0.text == text }) { committed = select(match) }
                            else { committed = text; liana_clear(session) }
                            for c in suffix { _ = liana_feed(session, String(c)) }
                        } else { committed = text; raw = suffix; choices = [] }
                    }
                case .traditional(let enabled): traditional = enabled; if let session { _ = liana_set_traditional(session, enabled ? 1 : 0) }
                case .save: save()
                case .importWords(let words):
                    committed = commitAll()
                    let count = database().importWords(words)
                    composerCache?.invalidateCache()
                    syllableTableCache = nil
                    singleCharacterCache.removeAll()
                    layers = database().exportPinyinLayer()
                    if let session { save(); liana_free(session); self.session = nil; createSession() }
                    message = "已导入 \(count) 条词语"
                case .glide(let points, let centers, let english):
                    committed = commitAll()
                    let matches = GlideDecoder.decode(points: points, centers: centers, lexicon: database(), english: english)
                    raw = "滑动"
                    externalComposition = true
                    choices = matches.map { ($0.word, nil) }
                case .handwriting(let strokes):
                    if strokes.isEmpty { raw = ""; choices = [] }
                    else {
                        if handwriting == nil { handwriting = HandwritingRecognizer(bundle: bundle) }
                        choices = (handwriting?.recognize(strokes) ?? []).map { ($0, nil) }
                        raw = "手写"
                        if choices.isEmpty { message = "未识别出文字，请重新书写" }
                    }
                }
                if !committed.isEmpty { noteCommitted(committed) }
                if deletes > 0 { dropCommitted(deletes) }
                if case .glide = action { decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text)) }
                else if mode == "handwriting" { decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text)) }
                else { refresh() }
                if let message { decoded.message = message }
                let update = Update(sequence: number, document: document, snapshot: decoded, committed: committed, deletes: deletes)
                DispatchQueue.main.async { [weak self] in self?.onUpdate?(update) }
            }
        }
        return number
    }
    func whenIdle(_ completion: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: completion) } }
    deinit {
        if let session { liana_free(session) }
        if let emojiSession { liana_free(emojiSession) }
    }
    /// 学会的词（输入教练面板用）。按学习次数从多到少。
    func learnedWords(preview: Bool = false) -> [(word: String, count: Int)] {
        database().allLearned(limit: preview ? 12 : 40)
    }

    /// 清空全部学习记录。
    func resetLearning() {
        database().resetLearning()
        learnedCache = nil
        refresh()
    }

    /// 这个词学过几次（候选解释用）。
    func learnedCount(for word: String) -> Int { database().learnedCount(for: word) }

    /// 学过的词缓存：候选每次重绘都要用，别逐词查库。
    private var learnedCache: Set<String>?

    /// 有学习记录的词（候选角标用）。一次查出来，别在渲染循环里逐词查库。
    func learnedSet() -> Set<String> {
        if let cached = learnedCache { return cached }
        let set = Set(database().allLearned(limit: 500).map(\.word))
        learnedCache = set
        return set
    }

    /// 删掉一个词的学习记录，候选立刻回到词库默认排序。
    func forget(_ word: String) {
        database().forget(word)
        learnedCache = nil
        refresh()
    }

    private func database() -> MobileLexicon {
        if let lexicon { return lexicon }
        let value = MobileLexicon(bundle: bundle); lexicon = value; return value
    }

    /// 九宫格漏键纠错的候选池：按变体查词库，跨变体去重。
    private func fuzzyT9Candidates(_ raw: String, includeDeletions: Bool) -> [(word: String, frequency: Int, learned: Int)] {
        var output: [(word: String, frequency: Int, learned: Int)] = []
        var seen = Set<String>()
        for variant in CandidateNoiseFilter.digitVariants(raw, includeDeletions: includeDeletions) {
            for word in database().exactRanked(variant, kind: "t9", limit: 3) {
                guard seen.insert(word.word).inserted else { continue }
                output.append(word)
            }
            if output.count >= 12 { break }
        }
        return output
    }
    private func createSession(sessionMode: String? = nil) {
        let base = bundle.url(forResource: "base", withExtension: "ifd")?.path
        let engineMode = sessionMode ?? mode
        if let sessionFactory {
            session = sessionFactory(engineMode, base)
        } else {
            let folder = layers ?? MobileLexicon.directory.appendingPathComponent("dicts")
            session = liana_new_with_layers(engineMode, base, folder.path)
        }
        if let saved = UserDefaults.standard.string(forKey: "user_dict_tsv"), let session { _ = liana_user_import(session, saved) }
        if let session { _ = liana_set_traditional(session, traditional ? 1 : 0) }
    }
    /// 候选分层合并：本地整串精确命中 → Rust 会话 → 分段组合 → 音节兜底。
    /// 去重后截断 9 个；会话候选保留原始索引，选择/学习仍走原有逻辑。
    private func refresh() {
        if externalComposition { decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text)); return }
        choices = []
        var preedit = raw
        var sessionChoices: [(text: String, core: Int?)] = []
        var t9ReadingHints: String?
        // t9 的 Rust 会话只是 LM 查询的临时工（下面 T9 分支手动喂码、用完即清），
        // 输入权威始终是本地 raw（数字串）。不能让空会话返回的 raw="" 覆盖它——
        // 0.37.0 给 t9 建会话后，每次刷新都把刚按的数字清掉，候选栏全空。
        if mode != "t9", let session, let pointer = liana_composition_json(session) {
            let data = Data(String(cString: pointer).utf8)
            liana_free_string(pointer)
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                raw = object["raw"] as? String ?? ""
                preedit = object["preedit"] as? String ?? raw
                let candidates = object["candidates"] as? [[String: Any]] ?? []
                sessionChoices = candidates.prefix(9).enumerated().compactMap { index, item in
                    (item["text"] as? String).map { ($0, index) }
                }
            }
        }
        // 全拼直接可用；双拼用会话 preedit 里的全拼（如 nihc → "ni hao"）去查库。
        let pinyin = fullPinyin(for: raw, preedit: preedit)
        var merged: [MergedCandidate] = []
        var seen = Set<String>()
        func add(_ text: String, _ core: Int?, learned: Int = 0) {
            // 中英混排的拼接候选（「看1080P」「2K一」）来自英数词条的前缀补全，
            // 不是用户要打的句子，不展示。
            guard !text.isEmpty, !seen.contains(text), !CandidateNoiseFilter.isMixedScript(text) else { return }
            seen.insert(text)
            merged.append(MergedCandidate(text: text, core: core, learned: learned))
        }
        // 1) 用户教过的：快捷词 + 学习过的整串（最高优先——「越用越好用」的主体）。
        if !raw.isEmpty {
            switch mode {
            case "pinyin", "flypy", "mspy", "zrm":
                if pinyin.allSatisfy({ $0.isASCII && $0.isLetter }), mode == "pinyin" {
                    for word in database().shortcuts(pinyin) { add(word.word, nil, learned: 1) }
                }
                for word in database().learnedWords(code: raw, limit: 12) {
                    add(word, nil, learned: 1)
                }
            default: break
            }
        }
        // 2) Rust 会话候选（上下文 + 语言模型排序的主引擎；桌面端准确率就来自它。
        //    普通词库词不再抢在会话前面——那会让字典义硬塞掉 LM 排好的整句。）
        for candidate in sessionChoices { add(candidate.text, candidate.core) }
        // 3) 本地词库整串精确命中（普通词，无学习记录的字典义排序）。
        if !raw.isEmpty {
            switch mode {
            case "pinyin", "flypy", "mspy", "zrm":
                if pinyin.allSatisfy({ $0.isASCII && $0.isLetter }) {
                    for word in database().exactRanked(pinyin, kind: "pinyin", limit: Self.candidateLimit) {
                        add(word.word, nil, learned: word.learned)
                    }
                }
            case "t9":
                // LM 增强：把前 2 个读音序列喂给 pinyin 会话（桌面同款搭配模型），
                // 会话排好的组合（含成语/俗语）置前——T9 不再是没有语言模型的二等公民。
                if let session {
                    var lmCandidates: [String] = []
                    for path in composer().compositionsTopK(raw, kind: "t9", k: 2) {
                        let code = path.map(\.bestCode).joined()
                        guard !code.isEmpty else { continue }
                        _ = liana_clear(session)
                        for character in code { _ = liana_feed(session, String(character)) }
                        if let pointer = liana_composition_json(session) {
                            let data = Data(String(cString: pointer).utf8)
                            liana_free_string(pointer)
                            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let items = object["candidates"] as? [[String: Any]] {
                                for item in items.prefix(6) {
                                    if let text = item["text"] as? String { lmCandidates.append(text) }
                                }
                            }
                        }
                        if lmCandidates.count >= 12 { break }
                    }
                    _ = liana_clear(session)
                    for text in lmCandidates { add(text, nil) }
                }
                // 多读音消歧：94264 = xiang / zhang，同码词按读音分组轮询交错，
                // 每个可能的读音都进候选第一屏——以前高频单族读音会把另一族挤下候选栏，
                // 用户完全没有换读音的办法。
                let t9Words = database().exactRankedWithCode(raw, kind: "t9", limit: 64).map {
                    T9Disambiguator.Word(text: $0.word, reading: $0.code, frequency: $0.frequency, learned: $0.learned)
                }
                for word in T9Disambiguator.interleaved(words: t9Words) {
                    add(word.text, nil, learned: word.learned)
                }
                t9ReadingHints = T9Disambiguator.readingHints(of: t9Words)
                for word in database().learnedWords(code: raw, limit: Self.candidateLimit) {
                    add(word, nil, learned: 1)
                }
                // 漏按一个数字的容错：k yi（5 9 4）漏了 e（3）时补一位查出「可以」。
                // 只在整串一个候选都没有时启用；先只补位，补位查不到再试删位——
                // 删位会切出 94→一/以 这类高频单字，不能和整词一起按词频排。
                if merged.isEmpty {
                    var fuzzy = fuzzyT9Candidates(raw, includeDeletions: false)
                    if fuzzy.isEmpty { fuzzy = fuzzyT9Candidates(raw, includeDeletions: true) }
                    let ranked = fuzzy.sorted {
                        $0.learned != $1.learned ? $0.learned > $1.learned : $0.frequency > $1.frequency
                    }
                    for word in ranked.prefix(6) { add(word.word, nil, learned: word.learned) }
                }
            default:
                break
            }
        }
        // 4) 分段组合：优先级低于会话；限 8 条——留出位置给「首音节的字」，
        //    词组里没有想要的字时（libu → 没有李/理/里），先选首字再打下一个音节。
        if merged.count < Self.candidateLimit, !raw.isEmpty {
            if mode == "t9" {
                for text in composer().candidates(raw, kind: "t9", limit: 8) { add(text, nil) }
            } else if ["pinyin", "flypy", "mspy", "zrm"].contains(mode), !pinyin.isEmpty {
                for text in composer().candidates(pinyin, kind: "pinyin", limit: 8) { add(text, nil) }
            }
        }
        // 5) 兜底：任何合法拼音都要有候选（逐音节取单字）；并把首音节的字放进
        //    候选（libu → 李/理/里…），多音节输入永远可以按字选。
        if !raw.isEmpty, ["pinyin", "t9", "flypy", "mspy", "zrm"].contains(mode) {
            if merged.isEmpty, let fallback = syllableFallback(pinyin: pinyin, raw: raw) { add(fallback, nil) }
            if merged.count < Self.candidateLimit {
                let firstSyllable: String?
                if mode == "t9" {
                    firstSyllable = composer().segments(raw, kind: "t9")?.first?.bestCode
                } else {
                    firstSyllable = PinyinSyllables.split(pinyin, extra: syllableTable())?.first
                }
                if let first = firstSyllable {
                    for word in database().exactRankedWithCode(first, kind: "pinyin", limit: 9) {
                        add(word.word, nil)
                    }
                }
            }
        }
        // 五笔/英文保持原来的前缀补全行为。
        if merged.isEmpty, !raw.isEmpty, mode == "wubi" || (mode == "en" && session == nil) {
            for word in database().lookup(raw, kind: mode) { add(word.word, nil) }
        }
        // 6) 排序重排：学习过的词**全局**提权（选过就往前排——以前只有地点/人物
        //    上下文标签命中时才生效，用户感觉「越用越不好用」）；标签组次之。
        //    学习词按学习次数分级：学得多的排更前，同次数保持词频序。
        if merged.count > 1 {
            let tag = contextTag()
            var learnedPart: [MergedCandidate] = []
            var tagPart: [MergedCandidate] = []
            var rest: [MergedCandidate] = []
            for candidate in merged {
                if candidate.learned > 0 {
                    learnedPart.append(candidate)
                } else if let tag, database().hasTag(candidate.text, tag: tag) {
                    tagPart.append(candidate)
                } else {
                    rest.append(candidate)
                }
            }
            merged = learnedPart.sorted { $0.learned > $1.learned } + tagPart + rest
        }
        // 7) 表情拼音搜索（表情 P2）：内核 emoji 解码器自带 141 表情的拼音别名
        //    （daxiao → 😄）。排在候选末尾，不挤压词条；二字以上的字母输入才触发。
        if raw.count >= 2 {
            if emojiSession == nil {
                let base = bundle.url(forResource: "base", withExtension: "ifd")?.path
                let folder = layers ?? MobileLexicon.directory.appendingPathComponent("dicts")
                emojiSession = liana_new_with_layers("emoji", base, folder.path)
            }
            if let emojiSession {
                _ = liana_clear(emojiSession)
                for character in raw { _ = liana_feed(emojiSession, String(character)) }
                if let pointer = liana_composition_json(emojiSession) {
                    let data = Data(String(cString: pointer).utf8)
                    liana_free_string(pointer)
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let items = object["candidates"] as? [[String: Any]] {
                        for item in items.prefix(4) {
                            if let text = item["text"] as? String { add(text, nil) }
                        }
                    }
                }
            }
        }
        choices = Array(merged.prefix(Self.candidateLimit)).map { ($0.text, $0.core) }
        if mode == "t9" {
            // 九宫格内部缓冲是数字串，顶栏展示可读拼音；多读音时列出全部候选读音
            // （xiang · zhang），明确告诉用户「这些读音都在候选里」。
            preedit = raw.isEmpty ? "" : (t9ReadingHints ?? (composer().reading(raw, kind: "t9") ?? "九宫格"))
        }
        decoded = Snapshot(raw: raw, preedit: preedit, candidates: choices.map(\.text))
    }

    /// 最近上屏内容的尾部（最多 4 个字）。
    private func noteCommitted(_ text: String) {
        guard !text.isEmpty else { return }
        lastCommittedTail = String((lastCommittedTail + text).suffix(4))
    }

    /// 删除已上屏文字后同步裁掉尾部，避免上下文错位。
    private func dropCommitted(_ count: Int) {
        guard count > 0, !lastCommittedTail.isEmpty else { return }
        lastCommittedTail = String(lastCommittedTail.dropLast(min(count, lastCommittedTail.count)))
    }

    /// 根据最近上屏内容判断上下文类别（place / person），无命中返回 nil。
    private func contextTag() -> String? {
        guard !lastCommittedTail.isEmpty else { return nil }
        var best: (tag: String, length: Int)?
        for trigger in Self.placeContexts where lastCommittedTail.hasSuffix(trigger) {
            if trigger.count > (best?.length ?? 0) { best = ("place", trigger.count) }
        }
        for trigger in Self.personContexts where lastCommittedTail.hasSuffix(trigger) {
            if trigger.count > (best?.length ?? 0) { best = ("person", trigger.count) }
        }
        return best?.tag
    }

    /// 双拼会话的 preedit 是全拼（Rust 侧保证）；全拼模式直接用 raw。
    private func fullPinyin(for raw: String, preedit: String) -> String {
        switch mode {
        case "pinyin", "t9", "wubi", "en", "handwriting":
            return raw.lowercased()
        default:
            let derived = preedit.lowercased().filter { $0.isASCII && $0.isLetter }
            if !derived.isEmpty, PinyinSyllables.split(derived, extra: syllableTable()) != nil { return derived }
            return raw.lowercased()
        }
    }

    /// 音节兜底：切音节 → 每个音节取单字最高频候选。
    private func syllableFallback(pinyin: String, raw: String) -> String? {
        if mode == "t9" {
            if let segments = composer().segments(raw, kind: "t9"), !segments.isEmpty,
               let characters = singleCharacters(for: segments.map(\.bestCode).joined()) {
                return characters
            }
            return raw
        }
        if let characters = singleCharacters(for: pinyin) { return characters }
        return pinyin.isEmpty ? raw : pinyin
    }

    private func singleCharacters(for pinyin: String) -> String? {
        guard let syllables = PinyinSyllables.split(pinyin, extra: syllableTable()), !syllables.isEmpty else { return nil }
        var output = ""
        for syllable in syllables {
            if let character = singleCharacter(for: syllable) { output += character }
        }
        return output.isEmpty ? nil : output
    }

    private func singleCharacter(for syllable: String) -> String? {
        if let cached = singleCharacterCache[syllable] { return cached.isEmpty ? nil : cached }
        let value = database().singleCharacter(for: syllable) ?? ""
        if singleCharacterCache.count < 512 { singleCharacterCache[syllable] = value }
        return value.isEmpty ? nil : value
    }

    private func syllableTable() -> Set<String> {
        if let syllableTableCache { return syllableTableCache }
        let value = Set(database().syllables())
        syllableTableCache = value
        return value
    }

    private func composer() -> MobilePhraseComposer {
        if let composerCache { return composerCache }
        let value = MobilePhraseComposer(lexicon: database()); composerCache = value; return value
    }
    private func select(_ index: Int) -> String {
        guard choices.indices.contains(index) else { return "" }
        let choice = choices[index]
        if let core = choice.core, let session, let pointer = liana_select(session, UInt32(core)) {
            let text = String(cString: pointer); liana_free_string(pointer)
            // 会话候选也要写本地学习：下次整串精确层同样优先（core == nil 分支不再重复）。
            database().learn(text, raw: raw)
            composerCache?.invalidateCache()
            refresh()
            return text
        }
        database().learn(choice.text, raw: raw)
        composerCache?.invalidateCache()
        if let session { _ = liana_record_commit(session, choice.text); liana_clear(session) }
        raw = ""; choices = []; externalComposition = false
        return choice.text
    }
    private func commitAll() -> String {
        if choices.isEmpty && (mode == "handwriting" || externalComposition) { raw = ""; externalComposition = false; return "" }
        var output = ""
        var attempts = 0
        while !raw.isEmpty && attempts < 64 {
            let before = raw
            if !choices.isEmpty { output += select(0) }
            else if let session, let pointer = liana_commit_raw(session) { output += String(cString: pointer); liana_free_string(pointer); refresh() }
            else { output += raw; raw = "" }
            attempts += 1
            if before == raw { raw = ""; choices = []; if let session { liana_clear(session) }; break }
        }
        return output
    }
    private func save() {
        guard let session, let pointer = liana_user_export(session) else { return }
        let text = String(cString: pointer); liana_free_string(pointer)
        UserDefaults.standard.set(text, forKey: "user_dict_tsv")
    }
}
