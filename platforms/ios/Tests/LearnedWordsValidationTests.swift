import Foundation
import SQLite3

// 本地学习层历史污染回归：旧版本曾把 ci→的、douhao→多哈、diyi→的一 学进
// learned 表，若继续无条件按编码取回，它们会永远压在精确候选前面。
// learnedWords(validateReading:) 只允许 1–2 字短词与随包词库读音一致。
@main
struct LearnedWordsValidationTests {
    static func main() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("liana-learned-validation-\(UUID().uuidString)")
        let base = makeBase(in: root)
        let lexicon = MobileLexicon(bundle: .main, baseURL: base, directory: root)
        precondition(lexicon.hasBase, "夹具词库没挂上")

        // 旧版本可能留下的错误学习记录
        lexicon.learn("的", raw: "ci")
        lexicon.learn("多哈", raw: "douhao")
        lexicon.learn("的一", raw: "diyi")
        // 正常学习记录
        lexicon.learn("此", raw: "ci")
        lexicon.learn("你好", raw: "nihao")
        lexicon.learn("今天天气", raw: "jintiantianqi")
        lexicon.learn("一", raw: "94")

        let ci = lexicon.learnedWords(code: "ci", validateReading: true)
        precondition(ci == ["此"], "ci 应只保留读音一致的「此」，实际：\(ci)")
        precondition(lexicon.learnedWords(code: "douhao", validateReading: true).isEmpty,
                     "douhao→多哈 不应再被本地学习层置顶")
        precondition(lexicon.learnedWords(code: "diyi", validateReading: true).isEmpty,
                     "diyi→的一 不应再被本地学习层置顶")
        precondition(lexicon.learnedWords(code: "nihao", validateReading: true) == ["你好"],
                     "nihao→你好 应保留")
        precondition(lexicon.learnedWords(code: "jintiantianqi", validateReading: true) == ["今天天气"],
                     "3 字以上整句/短语应保留")
        precondition(lexicon.learnedWords(code: "94", validateReading: true) == ["一"],
                     "九宫格数字编码不做读音过滤")
        let legacy = lexicon.learnedWords(code: "ci", validateReading: false)
        precondition(legacy.contains("的") && legacy.contains("此"),
                     "关闭校验的模式（双拼/T9 等）保持旧行为：\(legacy)")

        print("✓ learned-words-validation：本地学习短词按读音校验，旧污染不再置顶")
    }

    private static func makeBase(in folder: URL) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("base.sqlite")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK, "夹具库打不开")
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE words(word TEXT, code TEXT, digits TEXT, freq INTEGER, kind TEXT, first TEXT, last TEXT, reading TEXT);
        INSERT INTO words VALUES('此','ci','24',104009,'pinyin','c','i','ci');
        INSERT INTO words VALUES('次','ci','24',67776,'pinyin','c','i','ci');
        INSERT INTO words VALUES('的','de','33',10342208,'pinyin','d','e','de');
        INSERT INTO words VALUES('的','di','34',9636,'pinyin','d','i','di');
        INSERT INTO words VALUES('多哈','duoha','38642',369,'pinyin','d','a','duo ha');
        INSERT INTO words VALUES('你好','nihao','64426',500000,'pinyin','n','o','ni hao');
        INSERT INTO words VALUES('第一','diyi','3494',43665,'pinyin','d','i','di yi');
        INSERT INTO words VALUES('一','yi','94',647414,'pinyin','y','i','yi');
        """
        precondition(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK, "夹具库建表失败")
        return url
    }
}
