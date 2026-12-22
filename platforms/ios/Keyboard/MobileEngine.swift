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
        case selectPrediction(String)
        case clearPredictions
        case predictionsEnabled(Bool)
        case reloadDictionaries(URL?)
        case filterT9Syllable(String?)
        case popT9Syllable(Int)
        case mode(String), traditional(Bool), save, importWords([MobileWord])
        case forget(String), resetLearning
        case glide([CGPoint], [String: CGPoint], Bool)
        case handwriting([[[Double]]])
    }
    struct Snapshot {
        var raw = ""
        var preedit = ""
        var candidates: [String] = []
        var predictions: [String] = []
        var learnedWords: Set<String> = []
        var t9Syllables: [String] = []
        var t9LockedSyllables: [String] = []
        var selectedT9Syllable: String? = nil
        var message: String?
    }
    struct Update {
        let sequence: Int
        let document: UUID?
        let snapshot: Snapshot
        let committed: String
        let deletes: Int
    }
    /// 合并后的候选：来源不同但统一带「学习次数」与「消耗原始字符/数字数（用于部分上屏留尾）」。
    private struct MergedCandidate {
        let text: String
        let core: Int?
        let learned: Int
        let consumed: Int
        var isSymbol: Bool = false
    }
    private struct Choice {
        let text: String
        let core: Int?
        let consumed: Int
        var isSymbol: Bool = false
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
    /// 九宫格多音节连续锁定栈（例如输入 `726468` 可先锁 `ran`，再锁 `hou`）。
    private var t9LockedSyllables: [String] = []
    private var externalComposition = false
    private var choices: [Choice] = []
    private var decoded = Snapshot()
    private var handwriting: HandwritingRecognizer?
    /// 会话模式下「用户实际敲入的原始串」镜像。Rust 会话返回的 raw 为空时用它兜底/重喂，
    /// 避免任何一次会话状态丢失就把候选和拼音一起清空。
    private var rawIntent = ""
    private var layers: URL?
    private var composerCache: MobilePhraseComposer?
    private var syllableTableCache: Set<String>?
    private var singleCharacterCache: [String: String] = [:]
    /// 最近上屏内容尾部（最多 4 个字），用于「去/在/叫/老师…」的上下文重排。
    private var lastCommittedTail = ""
    private var predictionsEnabled = true
    private var activePredictions: [String] = []

    /// 候选深度：候选条支持横向滑动 + 一键展开多行网格，放宽到 60 条以便同音字和长句充分展开。
    private static let candidateLimit = 60
    private static let predictionLimit: UInt32 = 16
    /// 常用符号直通候选：不参与本地学习/上下文记录（优先走内核的 kind 标记，这里作兜底）。
    private static let directSymbolGlyphs: Set<String> = [
        "，", ",", "。", ".", "、", "——", "—", "……", "…",
        "？", "?", "！", "!", "：", ":", "；", ";",
        "↑", "↓", "←", "→", "+", "-", "×", "÷", "%", "‰", "‱", "=",
    ]
    private static func isNonLearnableText(_ text: String) -> Bool {
        EmojiCatalog.isEmojiGlyph(text) || directSymbolGlyphs.contains(text)
    }

    func configureLayersDirectory(_ url: URL) {
        queue.async { [self] in self.layers = url }
    }

    private static let placeContexts = ["出差到", "住在", "飞往", "去", "到", "在", "回", "从", "往", "来", "驻"]
    private static let personContexts = ["老师", "同学", "同事", "叫", "是", "找"]

    func start(bundle: Bundle, mode: String) -> Int {
        queue.async { [self] in self.bundle = bundle }
        return submit(.mode(mode), document: nil)
    }
    /// 收到系统内存警告时在串行队列上回收非关键缓存（手写 JS 引擎、短语缓存、Rust 全局词典缓存）。
    func trimMemory() {
        queue.async { [self] in
            handwriting = nil
            learnedCache = nil
            composerCache?.invalidateCache()
            composerCache = nil
            syllableTableCache = nil
            singleCharacterCache.removeAll(keepingCapacity: false)
            liana_clear_caches()
        }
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
                    activePredictions = []
                    committed = commitAll()
                    save()
                    if let session { liana_free(session) }; session = nil
                    mode = value; raw = ""; rawIntent = ""; t9LockedSyllables = []; choices = []; handwriting = nil
                    if !["wubi", "handwriting"].contains(mode) { createSession(sessionMode: mode == "t9" ? "pinyin" : mode) }
                case .feed(let text):
                    activePredictions = []
                    if externalComposition { committed = commitAll() }
                    if ["t9", "wubi"].contains(mode) {
                        if mode == "wubi", raw.count >= 4 { committed = commitAll() }
                        raw += text.lowercased()
                        rawIntent = raw
                    } else if let session {
                        for character in text where liana_feed(session, String(character)) != 0 {
                            rawIntent.append(character)
                        }
                    } else {
                        // 会话没建起来（设备上随包词典加载失败）时也要留得住输入，
                        // 交给本地词库的回退路径组合候选，不能整串丢掉。
                        raw += text.lowercased()
                        rawIntent = raw
                    }
                case .backspace:
                    activePredictions = []
                    if externalComposition { raw = ""; choices = []; externalComposition = false; rawIntent = "" }
                    else if mode == "t9", !t9LockedSyllables.isEmpty { t9LockedSyllables.removeLast() }
                    else if raw.isEmpty {
                        // 已上屏的文字就是输入框里的普通文本：退格只删一个字，
                        // 绝不撤回成组合态（用户明确要求：确认后按删除不能退回原来的字）。
                        deletes = 1
                    }
                    else if ["t9", "wubi"].contains(mode) { raw.removeLast(); choices = []; rawIntent = raw }
                    else if let session {
                        _ = liana_backspace(session)
                        if !rawIntent.isEmpty { rawIntent.removeLast() }
                    }
                    else { raw.removeLast(); choices = []; rawIntent = raw }
                case .space:
                    if !choices.isEmpty { committed = select(0) }
                    else if !raw.isEmpty { committed = commitAll() }
                    else { committed = " "; if let session { liana_reset_context(session) } }
                    if raw.isEmpty { rawIntent = "" }
                case .enter:
                    committed = raw.isEmpty && choices.isEmpty ? "\n" : commitAll()
                    if let session { liana_reset_context(session) }
                    if raw.isEmpty { rawIntent = "" }
                case .literal(let text):
                    activePredictions = []
                    committed = commitAll() + text
                    rawIntent = raw
                    if let session { liana_reset_context(session) }
                case .clear:
                    activePredictions = []
                    raw = ""; rawIntent = ""; t9LockedSyllables = []; choices = []; externalComposition = false; lastCommittedTail = ""
                    if let session { liana_clear(session); liana_reset_context(session) }
                case .selectPrediction(let text):
                    if !text.isEmpty {
                        committed = text
                        if let session {
                            _ = liana_record_commit(session, text)
                        }
                    }
                case .clearPredictions:
                    activePredictions = []
                case .predictionsEnabled(let enabled):
                    predictionsEnabled = enabled
                    if !enabled { activePredictions = [] }
                case .reloadDictionaries(let directory):
                    if let directory { layers = directory }
                    let folder = layers ?? MobileLexicon.directory.appendingPathComponent("dicts")
                    let base = bundle.url(forResource: "base", withExtension: "ifd")?.path
                    if let session {
                        _ = liana_reload_dict(session, base, folder.path)
                    } else if !["wubi", "handwriting"].contains(mode) {
                        createSession(sessionMode: mode == "t9" ? "pinyin" : mode)
                    }
                case .filterT9Syllable(let syllable):
                    if mode == "t9", let syllable, !syllable.isEmpty {
                        let normalized = syllable.lowercased()
                        pruneT9LockedSyllables()
                        let lockedDigits = t9LockedDigits()
                        let remDigits = String(raw.dropFirst(lockedDigits.count))
                        if remDigits.isEmpty, let lastLocked = t9LockedSyllables.last {
                            // 全串已被锁定时：再点同一个音节解锁，点同数字的其他音节（如 ran → pan）原地切换
                            if lastLocked == normalized {
                                t9LockedSyllables.removeLast()
                            } else {
                                let lastDigits = PinyinSyllables.t9Digits(of: lastLocked)
                                let newDigits = PinyinSyllables.t9Digits(of: normalized)
                                if !newDigits.isEmpty, newDigits == lastDigits {
                                    t9LockedSyllables[t9LockedSyllables.count - 1] = normalized
                                }
                            }
                        } else {
                            let digits = PinyinSyllables.t9Digits(of: normalized)
                            if !digits.isEmpty, remDigits.hasPrefix(digits) {
                                t9LockedSyllables.append(normalized)
                            }
                        }
                    } else if !t9LockedSyllables.isEmpty {
                        t9LockedSyllables.removeLast()
                    }
                case .popT9Syllable(let index):
                    if mode == "t9", index >= 0, index < t9LockedSyllables.count {
                        t9LockedSyllables = Array(t9LockedSyllables.prefix(index))
                    }
                case .select(let index, let expected, let text):
                    let isNonLearnable = Self.isNonLearnableText(text)
                    if externalComposition, raw == expected {
                        if !isNonLearnable { database().learn(text, raw: raw); learnedCache = nil }
                        committed = text
                        raw = ""; rawIntent = ""; t9LockedSyllables = []; choices = []; externalComposition = false
                        if let session { if !isNonLearnable { _ = liana_record_commit(session, text) }; liana_clear(session) }
                    } else if raw == expected, choices.indices.contains(index), choices[index].text == text { committed = select(index) }
                    else if raw.hasPrefix(expected), !expected.isEmpty {
                        // A new key may have reached the worker while an older candidate
                        // was still visible. Consume only that candidate's displayed prefix.
                        let suffix = String(raw.dropFirst(expected.count))
                        if ["t9", "wubi"].contains(mode) {
                            committed = text
                            if !isNonLearnable { database().learn(text, raw: expected); learnedCache = nil; composerCache?.invalidateCache() }
                            if let session { if !isNonLearnable { _ = liana_record_commit(session, text) }; liana_clear(session) }
                            raw = suffix
                            rawIntent = suffix
                            t9LockedSyllables = []
                            choices = []
                        } else if let session {
                            liana_clear(session)
                            for c in expected where liana_feed(session, String(c)) != 0 { rawIntent.append(c) }
                            rawIntent = expected
                            refresh()
                            if let match = choices.firstIndex(where: { $0.text == text }) { committed = select(match) }
                            else {
                                committed = text
                                if !isNonLearnable { _ = liana_record_commit(session, text) }
                                liana_clear(session)
                                rawIntent = ""
                            }
                            for c in suffix where liana_feed(session, String(c)) != 0 { rawIntent.append(c) }
                        } else { committed = text; raw = suffix; rawIntent = suffix; choices = [] }
                    }
                case .traditional(let enabled): traditional = enabled; if let session { _ = liana_set_traditional(session, enabled ? 1 : 0) }
                case .save: save()
                case .forget(let word):
                    database().forget(word)
                    learnedCache = nil
                    composerCache?.invalidateCache()
                case .resetLearning:
                    database().resetLearning()
                    learnedCache = nil
                    composerCache?.invalidateCache()
                case .importWords(let words):
                    committed = commitAll()
                    rawIntent = raw
                    let count = database().importWords(words)
                    composerCache?.invalidateCache()
                    syllableTableCache = nil
                    singleCharacterCache.removeAll()
                    layers = database().exportPinyinLayer()
                    if let session { save(); liana_free(session); self.session = nil; createSession() }
                    message = "已导入 \(count) 条词语"
                case .glide(let points, let centers, let english):
                    committed = commitAll()
                    rawIntent = ""
                    let matches = GlideDecoder.decode(points: points, centers: centers, lexicon: database(), english: english)
                    raw = "滑动"
                    externalComposition = true
                    choices = matches.map { Choice(text: $0.word, core: nil, consumed: 0, isSymbol: false) }
                case .handwriting(let strokes):
                    rawIntent = ""
                    if strokes.isEmpty { raw = ""; choices = [] }
                    else {
                        if handwriting == nil { handwriting = HandwritingRecognizer(bundle: bundle) }
                        choices = (handwriting?.recognize(strokes) ?? []).map { Choice(text: $0, core: nil, consumed: 0, isSymbol: false) }
                        raw = "手写"
                        if choices.isEmpty { message = "未识别出文字，请重新书写" }
                    }
                }
                if !committed.isEmpty { noteCommitted(committed) }
                if deletes > 0 { dropCommitted(deletes) }
                if case .glide = action {
                    activePredictions = []
                    decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text), predictions: [], learnedWords: learnedCandidates(for: choices.map(\.text)))
                } else if mode == "handwriting" {
                    if !committed.isEmpty, raw.isEmpty {
                        activePredictions = fetchPredictions(after: committed)
                    } else if !raw.isEmpty {
                        activePredictions = []
                    }
                    decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text), predictions: activePredictions, learnedWords: learnedCandidates(for: choices.map(\.text)))
                } else {
                    refresh()
                    // 当本次操作产生了实际词条上屏，且当前缓冲已清空，自动拉取离线多源链式联想词。
                    if raw.isEmpty, choices.isEmpty {
                        switch action {
                        case .select, .selectPrediction, .space:
                            if shouldPredict(after: committed) {
                                activePredictions = fetchPredictions(after: committed)
                            } else {
                                activePredictions = []
                            }
                        case .clearPredictions, .clear, .backspace, .enter, .literal, .mode, .resetLearning:
                            activePredictions = []
                        default:
                            break
                        }
                    } else {
                        activePredictions = []
                    }
                    decoded.predictions = activePredictions
                }
                if let message { decoded.message = message }
                let update = Update(sequence: number, document: document, snapshot: decoded, committed: committed, deletes: deletes)
                DispatchQueue.main.async { [weak self] in self?.onUpdate?(update) }
            }
        }
        return number
    }
    func whenIdle(_ completion: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: completion) } }
    /// 仅回归测试使用：模拟设备会话缓冲意外丢失，验证 rawIntent 能兜底恢复拼音与候选。
    func resetSessionBufferForTesting() {
        queue.sync {
            if let session { _ = liana_clear(session) }
        }
    }
    deinit {
        if let session { liana_free(session) }
    }
    /// 学会的词（输入教练面板用）。严格在串行队列访问 SQLite，回调切回主线程。
    func learnedWords(preview: Bool = false, completion: @escaping ([(word: String, count: Int)]) -> Void) {
        queue.async { [weak self] in
            let list = self?.database().allLearned(limit: preview ? 12 : 40) ?? []
            DispatchQueue.main.async { completion(list) }
        }
    }

    /// 这个词学过几次（候选解释用）。严格在串行队列访问 SQLite，回调切回主线程。
    func learnedCount(for word: String, completion: @escaping (Int) -> Void) {
        queue.async { [weak self] in
            let count = self?.database().learnedCount(for: word) ?? 0
            DispatchQueue.main.async { completion(count) }
        }
    }

    /// 学过的词缓存：仅在 `queue` 上读写，绝不跨线程访问。
    private var learnedCache: Set<String>?

    private func learnedSetLocked() -> Set<String> {
        if let cached = learnedCache { return cached }
        let set = Set(database().allLearned(limit: 500).map(\.word))
        learnedCache = set
        return set
    }

    private func learnedCandidates(for candidates: [String]) -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        let learned = learnedSetLocked()
        guard !learned.isEmpty else { return [] }
        return Set(candidates.filter { learned.contains($0) })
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
    private struct SessionComposition {
        let raw: String
        let preedit: String
        let choices: [(text: String, core: Int?, isSymbol: Bool)]
    }

    /// 读取 Rust 会话的组合态 JSON；返回 nil 表示指针/JSON 不可用（需要按 rawIntent 兜底）。
    private func sessionComposition(_ session: OpaquePointer) -> SessionComposition? {
        guard let pointer = liana_composition_json(session) else { return nil }
        let data = Data(String(cString: pointer).utf8)
        liana_free_string(pointer)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let sessionRaw = object["raw"] as? String ?? ""
        let sessionPreedit = object["preedit"] as? String ?? sessionRaw
        let candidates = object["candidates"] as? [[String: Any]] ?? []
        let parsed = candidates.prefix(Self.candidateLimit).enumerated().compactMap { index, item -> (text: String, core: Int?, isSymbol: Bool)? in
            guard let text = item["text"] as? String else { return nil }
            let kind = item["kind"] as? String ?? ""
            return (text, index, kind == "symbol")
        }
        return SessionComposition(raw: sessionRaw, preedit: sessionPreedit, choices: parsed)
    }

    /// 候选分层合并：本地整串精确命中 → Rust 会话 → 分段组合 → 音节兜底。
    /// 去重后截断 9 个；会话候选保留原始索引，选择/学习仍走原有逻辑。
    private func refresh() {
        if externalComposition { decoded = Snapshot(raw: raw, preedit: raw, candidates: choices.map(\.text)); return }
        choices = []
        var preedit = raw
        var sessionChoices: [(text: String, core: Int?, isSymbol: Bool)] = []
        var t9ReadingHints: String?
        var t9Syllables: [String] = []
        var activeSelectedT9Syllable: String? = nil
        if mode == "t9" {
            pruneT9LockedSyllables()
        } else {
            t9LockedSyllables = []
        }
        // t9 的 Rust 会话只是 LM 查询的临时工（下面 T9 分支手动喂码、用完即清），
        // 输入权威始终是本地 raw（数字串）。不能让空会话返回的 raw="" 覆盖它——
        // 0.37.0 给 t9 建会话后，每次刷新都把刚按的数字清掉，候选栏全空。
        // 其他模式也同样保护：Swift 侧 rawIntent 记录用户实际敲入的串；会话 JSON 丢失
        // 或 buffer 为空时按 rawIntent 重喂/兜底，绝不让拼音和候选同时变空白。
        if mode != "t9" {
            if let session {
                let expected = rawIntent
                var composition = sessionComposition(session)
                // 会话既可能整段丢失（raw 为空），也可能丢了前缀后又吃进新键（raw 是 expected 的短后缀/前缀）。
                let lostState: Bool
                if let composition {
                    // 正常时会话 raw 与 rawIntent 完全一致；若只剩新键（后缀）或丢尾（前缀），
                    // 说明会话缓冲曾丢失过，按完整 rawIntent 重喂。
                    let shorter = composition.raw.count < expected.count
                    let mismatchedPrefix = shorter && (expected.hasPrefix(composition.raw) || expected.hasSuffix(composition.raw))
                    lostState = composition.raw.isEmpty || mismatchedPrefix
                } else {
                    lostState = true
                }
                if expected.isEmpty == false, lostState {
                    _ = liana_clear(session)
                    var accepted = ""
                    for character in expected where liana_feed(session, String(character)) != 0 {
                        accepted.append(character)
                    }
                    rawIntent = accepted
                    composition = sessionComposition(session)
                }
                if var composition {
                    if composition.raw.isEmpty, !rawIntent.isEmpty {
                        composition = SessionComposition(raw: rawIntent, preedit: rawIntent, choices: [])
                    }
                    raw = composition.raw
                    preedit = composition.preedit.isEmpty ? composition.raw : composition.preedit
                    sessionChoices = composition.choices
                    if !composition.raw.isEmpty { rawIntent = composition.raw }
                } else {
                    raw = rawIntent
                    preedit = raw
                    sessionChoices = []
                }
            } else {
                raw = rawIntent
                preedit = raw
                sessionChoices = []
            }
        }
        // 全拼直接可用；双拼用会话 preedit 里的全拼（如 nihc → "ni hao"）去查库。
        let pinyin = fullPinyin(for: raw, preedit: preedit)
        var merged: [MergedCandidate] = []
        var seen = Set<String>()
        func add(_ text: String, _ core: Int?, learned: Int = 0, consumed: Int = 0, isSymbol: Bool = false) {
            // 中英混排的拼接候选（「看1080P」「2K一」）来自英数词条的前缀补全，
            // 不是用户要打的句子，不展示。
            guard !text.isEmpty, !seen.contains(text), !CandidateNoiseFilter.isMixedScript(text) else { return }
            // 中文九宫格绝不让纯 ASCII 英文词（如 santa / sa / san）或日韩假名/谚文噪声污染中文候选首屏。
            if mode == "t9", Self.isT9ChineseNoise(text) { return }
            seen.insert(text)
            let effectiveConsumed = consumed > 0 ? min(consumed, raw.count) : raw.count
            merged.append(MergedCandidate(text: text, core: core, learned: learned, consumed: effectiveConsumed, isSymbol: isSymbol))
        }
        // 1) 用户教过的：快捷词 + 学习过的整串（最高优先——「越用越好用」的主体）。
        if !raw.isEmpty {
            switch mode {
            case "pinyin", "flypy", "mspy", "zrm":
                if pinyin.allSatisfy({ $0.isASCII && $0.isLetter }), mode == "pinyin" {
                    for word in database().shortcuts(pinyin) { add(word.word, nil, learned: 1) }
                }
                let validateReading = mode == "pinyin"
                    && PinyinSyllables.split(raw, extra: syllableTable()) != nil
                for word in database().learnedWords(code: raw, limit: 12, validateReading: validateReading) {
                    add(word, nil, learned: 1)
                }
            default: break
            }
        }
        // 2) 相邻双键换位（1-swap，如 nihoa → nihao）与空间邻键纠错（如 nihap → nihao、womrn → women）：
        //    仅在全拼整串无法合法切音节时启用，1-swap 优先于邻键替换，避免污染正常输入。
        if mode == "pinyin", raw.count >= 3, raw.allSatisfy({ $0.isASCII && $0.isLetter }),
           PinyinSyllables.split(raw, extra: syllableTable()) == nil {
            var corrections = PinyinSyllables.transpositionCandidates(for: raw, extra: syllableTable(), limit: 2)
            if corrections.isEmpty {
                corrections = PinyinSyllables.spatialNeighborCandidates(for: raw, extra: syllableTable(), limit: 2)
            }
            for corrected in corrections {
                for word in database().exactRanked(corrected, kind: "pinyin", limit: 6) {
                    add(word.word, nil, learned: word.learned)
                }
                for text in composer().candidates(corrected, kind: "pinyin", limit: 4) {
                    add(text, nil)
                }
            }
        }
        // 3) Rust 会话候选（上下文 + 语言模型排序的主引擎；桌面端准确率就来自它。
        //    普通词库词不再抢在会话前面——那会让字典义硬塞掉 LM 排好的整句。）
        for candidate in sessionChoices { add(candidate.text, candidate.core, isSymbol: candidate.isSymbol) }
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
                let t9Words = database().exactRankedWithCode(raw, kind: "t9", limit: 64).map {
                    T9Disambiguator.Word(text: $0.word, reading: $0.code, frequency: $0.frequency, learned: $0.learned)
                }
                let t9TopPaths = composer().compositionsTopK(raw, kind: "t9", k: 3)
                let lockedPrefix = t9LockedSyllables.joined()
                let lockedDigits = t9LockedDigits()
                let remDigits = String(raw.dropFirst(lockedDigits.count))

                func preferredPrefixSyllables(for digits: String, words: [T9Disambiguator.Word], paths: [[MobilePhraseComposer.Segment]]) -> [String] {
                    var preferredFirsts: [String] = []
                    for group in T9Disambiguator.groups(of: words).prefix(6) {
                        if let first = PinyinSyllables.split(group.reading, extra: syllableTable())?.first {
                            preferredFirsts.append(first)
                        } else if PinyinSyllables.all.contains(group.reading) {
                            preferredFirsts.append(group.reading)
                        }
                    }
                    for path in paths {
                        if let firstCode = path.first?.bestCode {
                            if let first = PinyinSyllables.split(firstCode, extra: syllableTable())?.first {
                                preferredFirsts.append(first)
                            } else if PinyinSyllables.all.contains(firstCode) {
                                preferredFirsts.append(firstCode)
                            }
                        }
                    }
                    return PinyinSyllables.t9PrefixSyllables(for: digits, preferred: preferredFirsts, limit: 8)
                }

                if t9LockedSyllables.isEmpty {
                    // 未锁音节：展示首音节全部可选拼音，并做多读音轮询交错
                    t9Syllables = preferredPrefixSyllables(for: raw, words: t9Words, paths: t9TopPaths)
                    if let session {
                        var lmCandidates: [(text: String, consumed: Int)] = []
                        for path in t9TopPaths.prefix(2) {
                            let code = path.map(\.bestCode).joined()
                            guard !code.isEmpty else { continue }
                            _ = liana_clear(session)
                            for character in code { _ = liana_feed(session, String(character)) }
                            if let pointer = liana_composition_json(session) {
                                let data = Data(String(cString: pointer).utf8)
                                liana_free_string(pointer)
                                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                   let items = object["candidates"] as? [[String: Any]] {
                                    for item in items.prefix(12) {
                                        if let text = item["text"] as? String {
                                            let consumedLetters = item["consumed"] as? Int ?? code.count
                                            let consumedDigits = max(1, min(raw.count, PinyinSyllables.t9Digits(of: String(code.prefix(consumedLetters))).count))
                                            lmCandidates.append((text, consumedDigits))
                                        }
                                    }
                                }
                            }
                            if lmCandidates.count >= 24 { break }
                        }
                        _ = liana_clear(session)
                        for item in lmCandidates { add(item.text, nil, consumed: item.consumed) }
                    }
                    for word in T9Disambiguator.interleaved(words: t9Words) {
                        add(word.text, nil, learned: word.learned, consumed: raw.count)
                    }
                    t9ReadingHints = T9Disambiguator.readingHints(of: t9Words)
                    for word in database().learnedWords(code: raw, limit: Self.candidateLimit) {
                        add(word, nil, learned: 1, consumed: raw.count)
                    }
                    if merged.isEmpty {
                        var fuzzy: [(word: String, frequency: Int, learned: Int)] = []
                        var fuzzySeen = Set<String>()
                        for variant in CandidateNoiseFilter.digitTranspositions(raw) {
                            for word in database().exactRanked(variant, kind: "t9", limit: 4) {
                                guard fuzzySeen.insert(word.word).inserted else { continue }
                                fuzzy.append(word)
                            }
                        }
                        if fuzzy.isEmpty { fuzzy = fuzzyT9Candidates(raw, includeDeletions: false) }
                        if fuzzy.isEmpty { fuzzy = fuzzyT9Candidates(raw, includeDeletions: true) }
                        let ranked = fuzzy.sorted {
                            $0.learned != $1.learned ? $0.learned > $1.learned : $0.frequency > $1.frequency
                        }
                        for word in ranked.prefix(6) { add(word.word, nil, learned: word.learned, consumed: raw.count) }
                    }
                } else if remDigits.isEmpty {
                    // 全串均已被音节栈锁定（例如 `726` 锁 `["ran"]`，或 `726468` 锁 `["ran","hou"]`）：
                    // 左栏展示最后一个音节的同码兄弟列表（高亮当前锁定项，支持 1 键切 ran → pan 或再点解锁）
                    let lastLocked = t9LockedSyllables.last!
                    let lastDigits = PinyinSyllables.t9Digits(of: lastLocked)
                    activeSelectedT9Syllable = lastLocked
                    let siblingWords = database().exactRankedWithCode(lastDigits, kind: "t9", limit: 32).map {
                        T9Disambiguator.Word(text: $0.word, reading: $0.code, frequency: $0.frequency, learned: $0.learned)
                    }
                    var sibs = preferredPrefixSyllables(for: lastDigits, words: siblingWords, paths: [])
                    if !sibs.contains(lastLocked) { sibs.insert(lastLocked, at: 0) }
                    t9Syllables = sibs

                    // 先查完整 23.6 万词库精确命中（含频率与个人学习），再由 Rust 会话补充长句搭配，避免跨语种噪声压过常用中文词
                    for word in database().exactRankedWithCode(lockedPrefix, kind: "pinyin", limit: Self.candidateLimit) {
                        add(word.word, nil, learned: word.learned, consumed: raw.count)
                    }
                    for word in t9Words where word.reading == lockedPrefix {
                        add(word.text, nil, learned: word.learned, consumed: raw.count)
                    }
                    if let session, t9LockedSyllables.count > 1 {
                        _ = liana_clear(session)
                        for character in lockedPrefix { _ = liana_feed(session, String(character)) }
                        if let pointer = liana_composition_json(session) {
                            let data = Data(String(cString: pointer).utf8)
                            liana_free_string(pointer)
                            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let items = object["candidates"] as? [[String: Any]] {
                                for item in items.prefix(16) {
                                    if let text = item["text"] as? String {
                                        let consumedLetters = item["consumed"] as? Int ?? lockedPrefix.count
                                        let consumedDigits = max(1, min(raw.count, PinyinSyllables.t9Digits(of: String(lockedPrefix.prefix(consumedLetters))).count))
                                        add(text, nil, consumed: consumedDigits)
                                    }
                                }
                            }
                        }
                        _ = liana_clear(session)
                    }
                    // 多音节锁定时补充首音节单字，允许按字分步上屏而不吞尾
                    if t9LockedSyllables.count > 1, let firstSyl = t9LockedSyllables.first {
                        let firstLen = PinyinSyllables.t9Digits(of: firstSyl).count
                        for word in database().exactRankedWithCode(firstSyl, kind: "pinyin", limit: 18) {
                            add(word.word, nil, learned: word.learned, consumed: firstLen)
                        }
                    }
                    t9ReadingHints = t9LockedSyllables.joined(separator: " ")
                } else {
                    // 部分音节已锁定，仍有剩余数字（例如 `726468` 已锁 `["ran"]`，剩余 `468`）：
                    // 左栏自动推进展示剩余数字的可选音节（`hou / gou ...`），支持词组逐音节连续锁定！
                    let remWords = database().exactRankedWithCode(remDigits, kind: "t9", limit: 32).map {
                        T9Disambiguator.Word(text: $0.word, reading: $0.code, frequency: $0.frequency, learned: $0.learned)
                    }
                    let remPaths = composer().compositionsTopK(remDigits, kind: "t9", k: 3)
                    t9Syllables = preferredPrefixSyllables(for: remDigits, words: remWords, paths: remPaths)

                    let filteredExact = t9Words.filter { $0.reading.hasPrefix(lockedPrefix) }
                    for word in T9Disambiguator.interleaved(words: filteredExact) {
                        add(word.text, nil, learned: word.learned, consumed: raw.count)
                    }
                    if let session {
                        var lmCandidates: [(text: String, consumed: Int)] = []
                        for path in remPaths.prefix(2) {
                            let code = lockedPrefix + path.map(\.bestCode).joined()
                            guard !code.isEmpty else { continue }
                            _ = liana_clear(session)
                            for character in code { _ = liana_feed(session, String(character)) }
                            if let pointer = liana_composition_json(session) {
                                let data = Data(String(cString: pointer).utf8)
                                liana_free_string(pointer)
                                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                   let items = object["candidates"] as? [[String: Any]] {
                                    for item in items.prefix(12) {
                                        if let text = item["text"] as? String {
                                            let consumedLetters = item["consumed"] as? Int ?? code.count
                                            let consumedDigits = max(1, min(raw.count, PinyinSyllables.t9Digits(of: String(code.prefix(consumedLetters))).count))
                                            lmCandidates.append((text, consumedDigits))
                                        }
                                    }
                                }
                            }
                            if lmCandidates.count >= 24 { break }
                        }
                        _ = liana_clear(session)
                        for item in lmCandidates { add(item.text, nil, consumed: item.consumed) }
                    }
                    // 已锁前缀的精确词/单字，只消费已锁位数（保留剩余数字继续组词！）
                    for word in database().exactRankedWithCode(lockedPrefix, kind: "pinyin", limit: 24) {
                        add(word.word, nil, learned: word.learned, consumed: lockedDigits.count)
                    }
                    let remReading = composer().reading(remDigits, kind: "t9") ?? ""
                    let prefixDisplay = t9LockedSyllables.joined(separator: " ")
                    t9ReadingHints = remReading.isEmpty ? prefixDisplay : "\(prefixDisplay) \(remReading)"
                }
            default:
                break
            }
        }
        // 4) 分段组合：优先级低于会话；限 8 条——留出位置给「首音节的字」，
        //    词组里没有想要的字时（libu → 没有李/理/里），先选首字再打下一个音节。
        if merged.count < Self.candidateLimit, !raw.isEmpty {
            if mode == "t9", t9LockedSyllables.isEmpty {
                for text in composer().candidates(raw, kind: "t9", limit: 8) { add(text, nil, consumed: raw.count) }
            } else if ["pinyin", "flypy", "mspy", "zrm"].contains(mode), !pinyin.isEmpty {
                for text in composer().candidates(pinyin, kind: "pinyin", limit: 8) { add(text, nil) }
            }
        }
        // 5) 兜底：任何合法拼音都要有候选（逐音节取单字）；并把首音节的字放进
        //    候选（libu → 李/理/里…），多音节输入永远可以按字选。
        if !raw.isEmpty, ["pinyin", "t9", "flypy", "mspy", "zrm"].contains(mode) {
            if merged.isEmpty, let fallback = syllableFallback(pinyin: pinyin, raw: raw) { add(fallback, nil, consumed: raw.count) }
            if merged.count < Self.candidateLimit {
                let firstSyllable: String?
                if mode == "t9" {
                    firstSyllable = t9LockedSyllables.first ?? composer().segments(raw, kind: "t9")?.first?.bestCode
                } else {
                    firstSyllable = PinyinSyllables.split(pinyin, extra: syllableTable())?.first
                }
                if let first = firstSyllable {
                    let firstConsumed = (mode == "t9") ? PinyinSyllables.t9Digits(of: first).count : raw.count
                    for word in database().exactRankedWithCode(first, kind: "pinyin", limit: 30) {
                        add(word.word, nil, consumed: firstConsumed)
                    }
                }
            }
        }
        // 五笔/英文保持原来的前缀补全行为。
        if merged.isEmpty, !raw.isEmpty, mode == "wubi" || (mode == "en" && session == nil) {
            for word in database().lookup(raw, kind: mode) { add(word.word, nil) }
        }
        // 任何非九宫格模式只要还有输入就必须有可见候选，不能出现「有拼音/编码但候选栏空白」。
        if merged.isEmpty, !raw.isEmpty, mode != "t9" {
            add(preedit.isEmpty ? raw : preedit, nil, consumed: raw.count)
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
        // 7) 表情拼音搜索：本地 EmojiCatalog 覆盖 12 类、300+ 表情，支持拼音全拼/前缀/
        //    英文别名与中文名。以前在内核 emoji 会话里取完直接追加到 60 个候选末尾，
        //    基本被 prefix(60) 截掉；现在插到候选前部（前两个中文候选之后），保证可见。
        if mode != "t9", raw.count >= 2, raw.allSatisfy({ $0.isASCII && $0.isLetter }),
           mode == "pinyin" || mode == "flypy" || mode == "mspy" || mode == "zrm" {
            let emojiMatches = EmojiCatalog.search(raw, limit: 12)
            if !emojiMatches.isEmpty {
                var insertAt = min(2, merged.count)
                var inserted = 0
                for glyph in emojiMatches where !seen.contains(glyph) {
                    seen.insert(glyph)
                    merged.insert(MergedCandidate(text: glyph, core: nil, learned: 0, consumed: raw.count, isSymbol: false), at: insertAt)
                    insertAt += 1
                    inserted += 1
                    if inserted >= 8 || insertAt >= 10 { break }
                }
            }
        }
        // 8) 常用符号直通：内核识别出的整串符号名（逗号/句号/方向/加减乘除/百分号）
        //    永远置顶，不因本地学习词、上下文标签或表情插入被挤到后面。
        if merged.contains(where: { $0.isSymbol }) {
            let symbolPart = merged.filter { $0.isSymbol }
            let rest = merged.filter { !$0.isSymbol }
            merged = symbolPart + rest
        }
        choices = Array(merged.prefix(Self.candidateLimit)).map { Choice(text: $0.text, core: $0.core, consumed: $0.consumed, isSymbol: $0.isSymbol) }
        if mode == "t9" {
            // 九宫格内部缓冲是数字串，顶栏展示可读拼音；多读音时列出全部候选读音
            // （xiang · zhang），明确告诉用户「这些读音都在候选里」。
            preedit = raw.isEmpty ? "" : (t9ReadingHints ?? (composer().reading(raw, kind: "t9") ?? "九宫格"))
        }
        let candidateTexts = choices.map(\.text)
        decoded = Snapshot(
            raw: raw,
            preedit: preedit,
            candidates: candidateTexts,
            learnedWords: learnedCandidates(for: candidateTexts),
            t9Syllables: t9Syllables,
            t9LockedSyllables: t9LockedSyllables,
            selectedT9Syllable: activeSelectedT9Syllable
        )
    }

    private func t9LockedDigits() -> String {
        t9LockedSyllables.map { PinyinSyllables.t9Digits(of: $0) }.joined()
    }

    private func pruneT9LockedSyllables() {
        while !t9LockedSyllables.isEmpty {
            let digits = t9LockedDigits()
            if !digits.isEmpty && raw.hasPrefix(digits) { break }
            t9LockedSyllables.removeLast()
        }
    }

    private func consumeT9LockedPrefix(digitsCount: Int) {
        var remaining = digitsCount
        while remaining > 0, let first = t9LockedSyllables.first {
            let len = PinyinSyllables.t9Digits(of: first).count
            if len <= remaining {
                t9LockedSyllables.removeFirst()
                remaining -= len
            } else {
                t9LockedSyllables.removeAll()
                break
            }
        }
    }

    /// 判断候选是否为中文九宫格噪声（纯 ASCII 英文/裸拼音，或日文假名/韩文谚文跨语种回退）。
    private static func isT9ChineseNoise(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        if text.unicodeScalars.allSatisfy({ $0.isASCII }) { return true }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                return true
            }
        }
        return false
    }

    /// 最近上屏内容的尾部（最多 4 个字）。
    private func noteCommitted(_ text: String) {
        guard !text.isEmpty else { return }
        lastCommittedTail = String((lastCommittedTail + text).suffix(4))
    }

    /// 仅对实际词条上屏（包含中文/假名/韩文）触发离线联想，纯空格/换行/标点/纯 ASCII 不触发。
    private func shouldPredict(after committed: String) -> Bool {
        guard predictionsEnabled, !committed.isEmpty else { return false }
        return committed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    /// 拉取离线多源联想词（用户二元组 + 词典扩展词 + LMC2 搭配模型）。
    private func fetchPredictions(after committed: String) -> [String] {
        guard predictionsEnabled, let session else { return [] }
        guard let pointer = liana_predictions_json(session, Self.predictionLimit) else { return [] }
        let data = Data(String(cString: pointer).utf8)
        liana_free_string(pointer)
        guard let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var result: [String] = []
        var seen = Set<String>()
        for item in items {
            guard let text = item["text"] as? String,
                  !text.isEmpty,
                  text != committed,
                  !CandidateNoiseFilter.isMixedScript(text),
                  seen.insert(text).inserted else { continue }
            result.append(text)
        }
        return result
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
        let isNonLearnable = choice.isSymbol || Self.isNonLearnableText(choice.text)
        if let core = choice.core, let session, let pointer = liana_select(session, UInt32(core)) {
            let text = String(cString: pointer); liana_free_string(pointer)
            // 会话候选也要写本地学习：下次整串精确层同样优先（core == nil 分支不再重复）。
            if !isNonLearnable {
                database().learn(text, raw: raw)
                learnedCache = nil
                composerCache?.invalidateCache()
            }
            // 同步会话消费后剩下的输入，避免 refresh 的 rawIntent 兜底误把旧串重喂回来。
            rawIntent = sessionComposition(session)?.raw ?? ""
            refresh()
            return text
        }
        let consumed = choice.consumed > 0 ? min(choice.consumed, raw.count) : raw.count
        let consumedRaw = String(raw.prefix(consumed))
        if !isNonLearnable {
            database().learn(choice.text, raw: consumedRaw.isEmpty ? raw : consumedRaw)
            learnedCache = nil
            composerCache?.invalidateCache()
        }
        if let session {
            if !isNonLearnable { _ = liana_record_commit(session, choice.text) }
            liana_clear(session)
        }
        if mode == "t9", consumed > 0, consumed < raw.count {
            // 部分选字/短词：只扣除消耗的前缀数字与对应已锁音节，保留剩余数字继续组词
            raw = String(raw.dropFirst(consumed))
            rawIntent = raw
            consumeT9LockedPrefix(digitsCount: consumed)
            choices = []
            externalComposition = false
            refresh()
            return choice.text
        }
        raw = ""; rawIntent = ""; t9LockedSyllables = []; choices = []; externalComposition = false
        return choice.text
    }
    private func commitAll() -> String {
        if choices.isEmpty && (mode == "handwriting" || externalComposition) {
            raw = ""; rawIntent = ""; t9LockedSyllables = []; externalComposition = false; return ""
        }
        var output = ""
        var attempts = 0
        while !raw.isEmpty && attempts < 64 {
            let before = raw
            if !choices.isEmpty { output += select(0) }
            else if let session, let pointer = liana_commit_raw(session) {
                output += String(cString: pointer); liana_free_string(pointer)
                rawIntent = ""
                refresh()
            } else { output += raw; raw = ""; rawIntent = "" }
            attempts += 1
            if before == raw {
                raw = ""; rawIntent = ""; t9LockedSyllables = []; choices = []
                if let session { liana_clear(session) }
                break
            }
        }
        t9LockedSyllables = []
        return output
    }
    private func save() {
        guard let session, let pointer = liana_user_export(session) else { return }
        let text = String(cString: pointer); liana_free_string(pointer)
        UserDefaults.standard.set(text, forKey: "user_dict_tsv")
    }
}
