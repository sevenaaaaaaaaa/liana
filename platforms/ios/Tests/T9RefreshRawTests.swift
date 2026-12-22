import Foundation
import SQLite3

// T9 刷新周期回归：数字输入绝不能被会话状态清掉。
//
// 0.37.0 给 t9 模式接入了 pinyin 会话（LM 候选），但 refresh() 开头无条件读取
// `liana_composition_json(session)` 并用会话的 raw 覆盖本地输入缓冲——T9 的按键
// 只累积数字、不喂会话，于是每次刷新空会话都把 raw 覆盖成 ""，候选栏全空
// （全键盘正常，因为那边的会话本来就是输入权威）。设备上表现为「T9 按键点击
// 之后没有单词显示」。修复：t9 模式下不读会话的 raw。
//
// 本测试用真实 FFI 会话 + 真实词库跑完整 refresh 链路：
// - 优先用仓库里的 base.ifd（LIANA_BASE_IFD 可覆盖）与随包 mobile.sqlite；
// - CI 上没有构建产物时，退到程序生成的最小夹具库 + xtask 现建的 base.ifd。
// 没有会话时直接失败——没有会话就复现不了这个 bug，测试必须红。
@main
struct T9RefreshRawTests {
    static func main() {
        let binDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()

        // 1) base.ifd：会话加载失败就无法复现本 bug，直接红。
        let ifdSource = ProcessInfo.processInfo.environment["LIANA_BASE_IFD"]
            .map { URL(fileURLWithPath: $0) }
            ?? repoRoot().appendingPathComponent("platforms/ios/Resources/base.ifd")
        precondition(FileManager.default.fileExists(atPath: ifdSource.path),
                     "缺 base.ifd（\(ifdSource.path)）；test-logic.sh 会用 xtask 现建一份")
        try? FileManager.default.copyItem(at: ifdSource, to: binDir.appendingPathComponent("base.ifd"))

        // 2) 词库：优先随包真库；CI 上现场建夹具。
        let real = repoRoot().appendingPathComponent("platforms/ios/Resources/mobile.sqlite")
        let sqliteURL: URL
        if FileManager.default.fileExists(atPath: real.path) {
            sqliteURL = real
        } else {
            sqliteURL = makeFixture()
        }
        try? FileManager.default.removeItem(at: binDir.appendingPathComponent("mobile.sqlite"))
        try! FileManager.default.copyItem(at: sqliteURL, to: binDir.appendingPathComponent("mobile.sqlite"))

        // 3) 真实引擎 + 真实会话，模拟九宫格按键。
        engine = MobileEngine()
        engine.onUpdate = {
            Self.latest = $0.snapshot
            if !$0.committed.isEmpty { Self.lastCommitted = $0.committed }
            Self.lastDeletes = $0.deletes
        }
        engine.start(bundle: .main, mode: "t9")
        drain("start", until: { Self.latest != nil })

        feed(engine, "94")
        drain("94", until: { Self.latest?.raw == "94" })
        let short = Self.latest
        precondition(short?.raw == "94",
                     "数字缓冲被会话覆盖（正是 0.37.0 的回归）：raw=\(short?.raw ?? "<nil>")")
        precondition(!(short?.candidates.isEmpty ?? true),
                     "T9 按键后候选栏全空（正是用户报告的现象）：\(short?.candidates ?? [])")
        precondition(short?.candidates.contains("一") == true,
                     "夹具词条「一」应在候选里：\(short?.candidates ?? [])")

        feed(engine, "264")
        drain("94264", until: { Self.latest?.raw == "94264" })
        let long = Self.latest
        precondition(long?.raw == "94264", "长数字串同样被清：raw=\(long?.raw ?? "<nil>")")
        precondition(!(long?.candidates.isEmpty ?? true),
                     "94264 候选全空：\(long?.candidates ?? [])")
        precondition(long?.candidates.contains("想") == true,
                     "94264 应能选出「想」：\(long?.candidates.prefix(8) ?? [])")
        precondition(!(long?.t9Syllables.isEmpty ?? true),
                     "T9 左栏选音轨不应为空")

        // 3a) T9 选音筛选 + 分层退格（第一次退格先取消筛选，第二次才删末位数字）
        let firstSyl = long!.t9Syllables[0]
        engine.submit(.filterT9Syllable(firstSyl), document: nil)
        drain("t9-filter", until: { Self.latest?.t9LockedSyllables == [firstSyl] })
        engine.submit(.backspace, document: nil)
        drain("t9-bs-unfilter", until: { Self.latest?.t9LockedSyllables.isEmpty == true && Self.latest?.raw == "94264" })

        // 3b) T9 退格回归（不能因辅助 session 非空而吞掉退格）
        engine.submit(.backspace, document: nil)
        drain("t9-bs-digit", until: { Self.latest?.raw == "9426" })
        precondition(Self.latest?.raw == "9426", "T9 退格应删掉末位数字：raw=\(Self.latest?.raw ?? "<nil>")")

        // 3c) T9 并发前缀选词竞态回归（点旧候选的同时已有新键进入，不能把数字串喂进拼音 session）
        Self.lastCommitted = ""
        engine.submit(.select(0, raw: "94", text: "一"), document: nil)
        drain("t9-stale-select", until: { Self.latest?.raw == "26" && Self.lastCommitted == "一" })
        precondition(Self.lastCommitted == "一" && Self.latest?.raw == "26",
                     "T9 并发选词应保留剩余数字后缀：committed=\(Self.lastCommitted) raw=\(Self.latest?.raw ?? "<nil>")")
        engine.submit(.clear, document: nil)
        drain("t9-clear", until: { Self.latest?.raw == "" })

        // 3d) T9 单音节多读音切音（726: san / ran / pan）+ 候选去 ASCII 噪声（绝不出 san/santa/sa）
        feed(engine, "726")
        drain("t9-726", until: { Self.latest?.raw == "726" })
        let s726 = Self.latest!
        precondition(s726.t9Syllables.contains("san") && s726.t9Syllables.contains("ran") && s726.t9Syllables.contains("pan"),
                     "726 选音轨应包含 san/ran/pan：\(s726.t9Syllables)")
        precondition(s726.candidates.allSatisfy { !$0.unicodeScalars.allSatisfy(\.isASCII) },
                     "中文 T9 候选不得混入纯 ASCII 噪声（如 san/santa/sa）：\(s726.candidates.prefix(10))")

        // 点 ran：绝不上屏，候选切到然/染/燃，preedit 切为 ran
        Self.lastCommitted = ""
        engine.submit(.filterT9Syllable("ran"), document: nil)
        drain("t9-726-ran", until: { Self.latest?.selectedT9Syllable == "ran" && Self.latest?.preedit == "ran" })
        precondition(Self.lastCommitted.isEmpty, "点 ran 绝不能触发误上屏：committed=\(Self.lastCommitted)")
        precondition(Self.latest?.candidates.contains("然") == true,
                     "锁定 ran 后候选应包含「然」：\(Self.latest?.candidates.prefix(8) ?? [])")
        precondition(Self.latest?.candidates.contains("三") == false,
                     "锁定 ran 后候选不应混入 san 的「三」：\(Self.latest?.candidates.prefix(8) ?? [])")

        // 从 ran 直接原地切换到 pan，再点 pan 解锁
        engine.submit(.filterT9Syllable("pan"), document: nil)
        drain("t9-726-pan", until: { Self.latest?.selectedT9Syllable == "pan" && Self.latest?.preedit == "pan" })
        precondition(Self.latest?.candidates.contains("盘") == true,
                     "切到 pan 后候选应包含「盘」：\(Self.latest?.candidates.prefix(8) ?? [])")
        engine.submit(.filterT9Syllable("pan"), document: nil)
        drain("t9-726-unlock", until: { Self.latest?.t9LockedSyllables.isEmpty == true && Self.latest?.selectedT9Syllable == nil })

        // 3e) T9 多字词组连续锁音（726468: ran + hou → 然后）+ 逐级退格解锁 + 部分选字留尾不吞数字
        feed(engine, "468")
        drain("t9-726468", until: { Self.latest?.raw == "726468" })
        engine.submit(.filterT9Syllable("ran"), document: nil)
        drain("t9-726468-lock-ran", until: { Self.latest?.t9LockedSyllables == ["ran"] })
        precondition(Self.latest?.t9Syllables.contains("hou") == true,
                     "锁完首音节 ran 后，左栏应自动推进展示剩余 468 的可选音节 hou：\(Self.latest?.t9Syllables ?? [])")
        precondition(Self.latest?.candidates.contains("然后") == true,
                     "锁 ran 后 726468 候选应包含「然后」：\(Self.latest?.candidates.prefix(10) ?? [])")

        // 继续锁第二音节 hou
        engine.submit(.filterT9Syllable("hou"), document: nil)
        drain("t9-726468-lock-hou", until: { Self.latest?.t9LockedSyllables == ["ran", "hou"] && Self.latest?.preedit == "ran hou" })
        precondition(Self.latest?.candidates.first == "然后",
                     "锁定 ran + hou 后首选应为「然后」：\(Self.latest?.candidates.prefix(6) ?? [])")

        // 选单字「然」：应只消耗前 3 位数字 726，保留剩余 468 继续选「后」！
        if let ranIdx = Self.latest?.candidates.firstIndex(of: "然") {
            Self.lastCommitted = ""
            engine.submit(.select(ranIdx, raw: "726468", text: "然"), document: nil)
            drain("t9-partial-char", until: { Self.lastCommitted == "然" && Self.latest?.raw == "468" })
            precondition(Self.latest?.t9LockedSyllables == ["hou"],
                         "消耗 ran 后音节栈应同步推进保留 hou：\(Self.latest?.t9LockedSyllables ?? [])")
            precondition(Self.latest?.candidates.contains("后") == true,
                         "剩余 468 应继续给出「后」候选：\(Self.latest?.candidates.prefix(8) ?? [])")
            // 退格先解锁 hou，再退格才删数字 8
            engine.submit(.backspace, document: nil)
            drain("t9-pop-hou", until: { Self.latest?.t9LockedSyllables.isEmpty == true && Self.latest?.raw == "468" })
            engine.submit(.backspace, document: nil)
            drain("t9-del-8", until: { Self.latest?.raw == "46" })
        }
        engine.submit(.clear, document: nil)
        drain("t9-phrase-clear", until: { Self.latest?.raw == "" })

        // 4) 全拼 3+ 字母连打 + 并发查询/内存回收稳定性回归（防 3 字母 OOM / SQLite 跨线程竞争）
        engine.submit(.mode("pinyin"), document: nil)
        drain("mode-pinyin", until: { Self.latest?.raw == "" })
        feed(engine, "nihao")
        var queriedWords = false
        var queriedCount = false
        engine.learnedWords(preview: true) { _ in queriedWords = true }
        engine.learnedCount(for: "你好") { _ in queriedCount = true }
        drain("nihao", until: { Self.latest?.raw == "nihao" && queriedWords && queriedCount })
        let pinyinSnap = Self.latest
        precondition(pinyinSnap?.candidates.contains("你好") == true,
                     "全拼 nihao 应出「你好」：\(pinyinSnap?.candidates.prefix(8) ?? [])")
        engine.trimMemory()
        engine.submit(.clear, document: nil)
        feed(engine, "woxihuan")
        drain("after-trim", until: { Self.latest?.raw == "woxihuan" })
        precondition(!(Self.latest?.candidates.isEmpty ?? true), "trimMemory 后继续连打应正常出词")

        // 5) P2：相邻换位（1-swap）纠错（nihoa → 你好）
        engine.submit(.clear, document: nil)
        drain("pre-swap-clear", until: { Self.latest?.raw == "" })
        feed(engine, "nihoa")
        drain("nihoa", until: { Self.latest?.raw == "nihoa" })
        precondition(Self.latest?.candidates.contains("你好") == true,
                     "1-swap nihoa 应纠错出「你好」：\(Self.latest?.candidates.prefix(6) ?? [])")
        precondition(CandidateNoiseFilter.digitTranspositions("64246").contains("64426"),
                     "T9 1-swap 应生成 64426")

        // 6) 上屏后按退格 = 普通删除 1 个字，绝不撤回成旧组合态/旧候选（用户明确要求）。
        engine.submit(.clear, document: nil)
        drain("pre-delete-clear", until: { Self.latest?.raw == "" })
        feed(engine, "nihao")
        drain("delete-nihao", until: { Self.latest?.raw == "nihao" && Self.latest?.candidates.first == "你好" })
        Self.lastCommitted = ""
        engine.submit(.space, document: nil)
        drain("delete-commit", until: { Self.latest?.raw == "" && Self.lastCommitted == "你好" })
        Self.lastDeletes = 0
        engine.submit(.backspace, document: nil)
        drain("post-commit-backspace", until: { Self.lastDeletes == 1 && Self.latest?.raw == "" })
        precondition(Self.latest?.raw == "",
                     "上屏后按退格不应恢复拼音组合态：raw=\(Self.latest?.raw ?? "<nil>")")
        precondition(Self.latest?.candidates.isEmpty == true,
                     "上屏后按退格不应恢复旧候选：\(Self.latest?.candidates.prefix(6) ?? [])")
        Self.lastDeletes = 0
        engine.submit(.backspace, document: nil)
        drain("post-commit-backspace-again", until: { Self.lastDeletes == 1 && Self.latest?.raw == "" })

        // 6b) 九宫格上屏后按退格同样只删 1 个字
        engine.submit(.mode("t9"), document: nil)
        drain("mode-t9-delete", until: { Self.latest?.raw == "" })
        feed(engine, "94")
        drain("t9-delete-94", until: { Self.latest?.raw == "94" })
        Self.lastCommitted = ""
        engine.submit(.select(0, raw: "94", text: "一"), document: nil)
        drain("t9-delete-commit", until: { Self.lastCommitted == "一" && Self.latest?.raw == "" })
        Self.lastDeletes = 0
        engine.submit(.backspace, document: nil)
        drain("t9-delete-backspace", until: { Self.lastDeletes == 1 && Self.latest?.raw == "" })
        precondition(Self.latest?.raw == "", "T9 上屏后退格不应恢复数字串：\(Self.latest?.raw ?? "<nil>")")

        // 6c) 会话缓冲丢失兜底：拼音与候选绝不能一起变空白（rawIntent 重喂/本地兜底）
        engine.submit(.mode("pinyin"), document: nil)
        drain("pre-loss-mode", until: { Self.latest?.raw == "" })
        feed(engine, "nihao")
        drain("pre-loss-nihao", until: { Self.latest?.raw == "nihao" && Self.latest?.candidates.contains("你好") == true })
        engine.resetSessionBufferForTesting()
        engine.submit(.save, document: nil)
        drain("loss-refresh", until: { Self.latest?.raw == "nihao" && Self.latest?.candidates.contains("你好") == true })
        precondition(Self.latest?.raw == "nihao",
                     "会话缓冲丢失后 raw 不应被清空：raw=\(Self.latest?.raw ?? "<nil>")")
        precondition(Self.latest?.candidates.contains("你好") == true,
                     "会话缓冲丢失后候选不应变空白：\(Self.latest?.candidates.prefix(6) ?? [])")
        precondition(Self.latest?.preedit.contains("ni") == true,
                     "会话缓冲丢失后拼音 preedit 不应变空白：\(Self.latest?.preedit ?? "")")
        // 丢缓冲后继续按键：不能只剩新键，必须按完整 rawIntent 重喂。
        engine.resetSessionBufferForTesting()
        engine.submit(.feed("a"), document: nil)
        drain("loss-feed", until: { Self.latest?.raw == "nihaoa" })
        precondition(Self.latest?.raw == "nihaoa",
                     "会话丢前缀后继续输入不应丢掉旧串：raw=\(Self.latest?.raw ?? "<nil>")")
        precondition(!(Self.latest?.candidates.isEmpty ?? true), "丢缓冲后继续输入候选不应空白")

        // 7) 表情拼音搜索：候选可见（不能被 60 条截断挤掉），选中只上屏表情、不学习进词库
        engine.submit(.mode("pinyin"), document: nil)
        drain("mode-pinyin-emoji", until: { Self.latest?.raw == "" })
        feed(engine, "daxiao")
        drain("emoji-daxiao", until: { Self.latest?.raw == "daxiao" && Self.latest?.candidates.contains("😄") == true })
        let emojiCandidates = Self.latest?.candidates.prefix(10).map { $0 } ?? []
        precondition(emojiCandidates.contains("😄"),
                     "daxiao 的表情候选「😄」应出现在首屏前 10 条：\(emojiCandidates)")
        if let index = Self.latest?.candidates.firstIndex(of: "😄") {
            Self.lastCommitted = ""
            engine.submit(.select(index, raw: "daxiao", text: "😄"), document: nil)
            drain("emoji-select", until: { Self.lastCommitted == "😄" && Self.latest?.raw == "" })
            precondition(Self.lastCommitted == "😄", "选中表情应上屏：\(Self.lastCommitted)")
        } else {
            preconditionFailure("表情候选索引缺失")
        }

        // 7b) 精确全拼不混入错拼音纠错词：ci 只留 ci 同音字，不再带出模糊 di 的「地/第」
        engine.submit(.clear, document: nil)
        drain("pre-ci-clear", until: { Self.latest?.raw == "" })
        feed(engine, "ci")
        drain("ci-clean", until: { Self.latest?.raw == "ci" && !(Self.latest?.candidates.isEmpty ?? true) })
        let ciCandidates = Self.latest?.candidates ?? []
        precondition(ciCandidates.first == "此", "ci 首选应为「此」：\(ciCandidates.prefix(6))")
        precondition(!ciCandidates.contains("地") && !ciCandidates.contains("第"),
                     "ci 不应混入错拼音字「地/第」：\(ciCandidates.prefix(10))")
        engine.submit(.clear, document: nil)

        // 8) 常用符号直通：完整拼音词名优先展示对应符号（不被本地学习词/精确词库挤掉）
        let directSymbols: [(String, String)] = [
            ("douhao", "，"), ("juhao", "。"), ("pozhehao", "——"), ("dunhao", "、"),
            ("wenhao", "？"), ("tanhao", "！"), ("maohao", "："), ("fenhao", "；"),
            ("shengluehao", "……"),
            ("xiangshang", "↑"), ("xiangxia", "↓"), ("xiangzuo", "←"), ("xiangyou", "→"),
            ("zuobian", "←"), ("youbian", "→"), ("shangbian", "↑"), ("xiabian", "↓"),
            ("jia", "+"), ("jiahao", "+"), ("jiafa", "+"),
            ("jian", "-"), ("jianhao", "-"), ("jianfa", "-"),
            ("cheng", "×"), ("chenghao", "×"), ("chengfa", "×"),
            ("chu", "÷"), ("chuhao", "÷"), ("chufa", "÷"),
            ("baifen", "%"), ("baifenhao", "%"),
        ]
        for (input, expected) in directSymbols {
            engine.submit(.clear, document: nil)
            drain("symbol-clear-\(input)", until: { Self.latest?.raw == "" })
            feed(engine, input)
            drain("symbol-\(input)", until: { Self.latest?.raw == input && !(Self.latest?.candidates.isEmpty ?? true) })
            precondition(Self.latest?.candidates.first == expected,
                         "\(input) 首选应为「\(expected)」，实际：\(Self.latest?.candidates.prefix(6) ?? [])")
            precondition(Self.latest?.candidates.contains(expected) == true,
                         "\(input) 候选应包含「\(expected)」")
            if let index = Self.latest?.candidates.firstIndex(of: expected) {
                Self.lastCommitted = ""
                engine.submit(.select(index, raw: input, text: expected), document: nil)
                drain("symbol-select-\(input)", until: { Self.lastCommitted == expected && Self.latest?.raw == "" })
                precondition(Self.lastCommitted == expected,
                             "\(input) 选中应上屏「\(expected)」：\(Self.lastCommitted)")
            } else {
                preconditionFailure("\(input) 缺少符号候选 \(expected)")
            }
        }
        // 半角候选也应保留在逗号/句号候选列表中（次选可切换）。
        engine.submit(.clear, document: nil)
        feed(engine, "douhao")
        drain("symbol-comma-ascii", until: { Self.latest?.raw == "douhao" })
        precondition(Self.latest?.candidates.contains(",") == true,
                     "douhao 候选应提供半角逗号：\(Self.latest?.candidates.prefix(6) ?? [])")

        // 双拼（小鹤）：dzhc → preedit dou hao → 同样直通「，」
        engine.submit(.mode("flypy"), document: nil)
        drain("symbol-mode-flypy", until: { Self.latest?.raw == "" })
        feed(engine, "dzhc")
        drain("symbol-flypy-douhao", until: { Self.latest?.raw == "dzhc" && !(Self.latest?.candidates.isEmpty ?? true) })
        precondition(Self.latest?.candidates.first == "，",
                     "双拼 dzhc 首选应为「，」，实际：\(Self.latest?.candidates.prefix(6) ?? [])")
        engine.submit(.clear, document: nil)

        print("✓ t9-refresh-raw：T9 raw=\(long?.raw ?? "")（\(long?.candidates.count ?? 0) 条）+ 上屏退格 & 表情搜索 & 符号直通全部通过")
    }

    private static var engine: MobileEngine!
    private static var latest: MobileEngine.Snapshot?
    private static var lastCommitted = ""
    private static var lastDeletes = 0

    // MARK: - 驱动

    private static func feed(_ engine: MobileEngine, _ digits: String) {
        for d in digits { engine.submit(.feed(String(d)), document: nil) }
    }

    /// 引擎经 DispatchQueue.main.async 投递更新；CLI 里手动转主循环等待。
    private static func drain(_ stage: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        precondition(condition(),
                     "[\(stage)] 30 秒内没有等到期望的引擎更新；latest=\(String(describing: latest))")
    }

    private static func repoRoot() -> URL {
        // 可执行文件在 build 输出目录里，仓库根从可执行目录向上找 Cargo.toml。
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Cargo.toml").path) {
                return dir
            }
            dir.deleteLastPathComponent()
        }
        // CI 直接给绝对路径也行
        return URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIANA_REPO_ROOT"] ?? dir.path)
    }

    /// 与 T9MissingDigitLookupTests.makeFixture 同构：表结构与随包 mobile.sqlite 一致。
    private static func makeFixture() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("liana-t9-refresh-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK, "夹具库打不开")
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE words(word TEXT, code TEXT, digits TEXT, freq INTEGER, kind TEXT, first TEXT, last TEXT, reading TEXT);
        INSERT INTO words VALUES('一','yi','94',647414,'pinyin','y','i','yi');
        INSERT INTO words VALUES('以','yi','94',500662,'pinyin','y','i','yi');
        INSERT INTO words VALUES('已','yi','94',173213,'pinyin','y','i','yi');
        INSERT INTO words VALUES('西','xi','94',98765,'pinyin','x','i','xi');
        INSERT INTO words VALUES('想','xiang','94264',612000,'pinyin','x','g','xiang');
        INSERT INTO words VALUES('向','xiang','94264',98000,'pinyin','x','g','xiang');
        INSERT INTO words VALUES('三','san','726',520000,'pinyin','s','n','san');
        INSERT INTO words VALUES('散','san','726',120000,'pinyin','s','n','san');
        INSERT INTO words VALUES('然','ran','726',310000,'pinyin','r','n','ran');
        INSERT INTO words VALUES('染','ran','726',90000,'pinyin','r','n','ran');
        INSERT INTO words VALUES('盘','pan','726',180000,'pinyin','p','n','pan');
        INSERT INTO words VALUES('后','hou','468',410000,'pinyin','h','u','hou');
        INSERT INTO words VALUES('然后','ranhou','726468',500000,'pinyin','r','u','ranhou');
        """
        precondition(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK, "夹具库建表失败")
        return url
    }
}
