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
        var now: TimeInterval = 1000
        engine.clock = { now }
        engine.onUpdate = {
            Self.latest = $0.snapshot
            if !$0.committed.isEmpty { Self.lastCommitted = $0.committed }
            Self.lastDeletes = $0.deletes
            Self.lastUndone = $0.undoneCommit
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
        drain("t9-filter", until: { Self.latest?.selectedT9Syllable == firstSyl })
        engine.submit(.backspace, document: nil)
        drain("t9-bs-unfilter", until: { Self.latest?.selectedT9Syllable == nil && Self.latest?.raw == "94264" })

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

        // 6) P2：上屏后 1.5s 内退格反悔撤销回组合态，超时后恢复普通单字删除
        engine.submit(.clear, document: nil)
        drain("pre-undo-clear", until: { Self.latest?.raw == "" })
        feed(engine, "nihao")
        drain("undo-nihao", until: { Self.latest?.raw == "nihao" && Self.latest?.candidates.first == "你好" })
        now = 2000.0
        Self.lastCommitted = ""
        engine.submit(.space, document: nil)
        drain("undo-commit", until: { Self.latest?.raw == "" && Self.lastCommitted == "你好" })
        // 0.6s 内（≤ 1.5s）退格：撤回「你好」（deletes=2）并恢复 raw="nihao"
        now = 2000.6
        Self.lastDeletes = 0
        Self.lastUndone = nil
        engine.submit(.backspace, document: nil)
        drain("undo-within-window", until: { Self.latest?.raw == "nihao" && Self.lastDeletes == 2 && Self.lastUndone == "你好" })
        // 再次上屏后超过 1.5s（2.0s）：只删 1 字，不恢复组合态
        now = 2010.0
        Self.lastCommitted = ""
        engine.submit(.space, document: nil)
        drain("undo-commit-2", until: { Self.latest?.raw == "" && Self.lastCommitted == "你好" })
        now = 2012.0
        Self.lastDeletes = 0
        Self.lastUndone = nil
        engine.submit(.backspace, document: nil)
        drain("undo-expired", until: { Self.lastDeletes == 1 && Self.latest?.raw == "" && Self.lastUndone == nil })

        print("✓ t9-refresh-raw：T9 raw=\(long?.raw ?? "")（\(long?.candidates.count ?? 0) 条）+ 1-swap 纠错 & 1.5s 上屏撤回全部通过")
    }

    private static var engine: MobileEngine!
    private static var latest: MobileEngine.Snapshot?
    private static var lastCommitted = ""
    private static var lastDeletes = 0
    private static var lastUndone: String?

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
        """
        precondition(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK, "夹具库建表失败")
        return url
    }
}
