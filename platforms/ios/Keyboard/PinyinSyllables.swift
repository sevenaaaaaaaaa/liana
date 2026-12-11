import Foundation

/// 内置合法拼音音节表（含 lv/lve/nv/nve 的 v 写法）。
///
/// 只用于「任何合法拼音输入至少给出一个候选」的音节 DP 兜底：词库扩容或
/// 会话不可用时，仍能把整串输入切成音节、逐音节取单字。正常输入不查这张表。
enum PinyinSyllables {
    /// 405 个普通话音节（不含声调）。
    private static let table = "a ai an ang ao ba bai ban bang bao bei ben beng bi bian biao bie bin bing bo bu ca cai can cang cao ce cen ceng cha chai chan chang chao che chen cheng chi chong chou chu chuai chuan chuang chui chun chuo ci cong cou cu cuan cui cun cuo da dai dan dang dao de dei deng di dia dian diao die ding diu dong dou du duan dui dun duo e ei en eng er fa fan fang fei fen feng fo fou fu ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun ka kai kan kang kao ke ken keng kong kou ku kua kuai kuan kuang kui kun kuo la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nu nuan nuo nv nve o ou pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun ran rang rao re ren reng ri rong rou ru ruan rui run ruo sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo si song sou su suan sui sun suo ta tai tan tang tao te teng ti tian tiao tie ting tong tou tu tuan tui tun tuo wa wai wan wang wei wen weng wo wu xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo"

    static let all: Set<String> = Set(table.split(separator: " ").map(String.init))

    /// 最长音节 6 个字母（zhuang / chuang / shuang）。
    static let maxLength = 6

    private static let digitToLetters: [Character: [String]] = [
        "2": ["a", "b", "c"],
        "3": ["d", "e", "f"],
        "4": ["g", "h", "i"],
        "5": ["j", "k", "l"],
        "6": ["m", "n", "o"],
        "7": ["p", "q", "r", "s"],
        "8": ["t", "u", "v"],
        "9": ["w", "x", "y", "z"],
    ]

    /// 预索引：T9 数字前缀 -> 对应合法拼音音节列表（用于九宫格左栏选音轨）。
    private static let syllablesByT9Digits: [String: [String]] = {
        var map: [String: [String]] = [:]
        for syl in all {
            let key = t9Digits(of: syl)
            if !key.isEmpty { map[key, default: []].append(syl) }
        }
        for key in map.keys { map[key]?.sort() }
        return map
    }()

    static func t9Digit(for character: Character) -> Character? {
        switch character {
        case "a", "b", "c": return "2"
        case "d", "e", "f": return "3"
        case "g", "h", "i": return "4"
        case "j", "k", "l": return "5"
        case "m", "n", "o": return "6"
        case "p", "q", "r", "s": return "7"
        case "t", "u", "v": return "8"
        case "w", "x", "y", "z": return "9"
        default: return nil
        }
    }

    static func t9Digits(of letters: String) -> String {
        String(letters.lowercased().compactMap(t9Digit(for:)))
    }

    /// 提取给定 T9 数字串前缀对应的可选首音节（优先词库高词频读音，其次长音节，末位补首键单字母）。
    static func t9PrefixSyllables(for digits: String, preferred: [String] = [], limit: Int = 8) -> [String] {
        guard !digits.isEmpty, limit > 0 else { return [] }
        let chars = Array(digits)
        let maxLen = min(maxLength, chars.count)
        var validSet = Set<String>()
        var byLength: [String] = []
        for length in stride(from: maxLen, through: 1, by: -1) {
            let prefix = String(chars[0..<length])
            if let matches = syllablesByT9Digits[prefix] {
                for syl in matches {
                    validSet.insert(syl)
                    byLength.append(syl)
                }
            }
        }
        var out: [String] = []
        var seen = Set<String>()
        func add(_ item: String) {
            guard !item.isEmpty, seen.insert(item).inserted else { return }
            out.append(item)
        }
        for item in preferred where validSet.contains(item) || (item.count == 1 && t9Digits(of: item) == String(chars[0])) {
            add(item)
            if out.count >= limit { return out }
        }
        for item in byLength {
            add(item)
            if out.count >= limit { return out }
        }
        if let first = chars.first, let letters = digitToLetters[first] {
            for letter in letters {
                add(letter)
                if out.count >= limit { return out }
            }
        }
        return out
    }

    /// 把整串拼音切成音节；有任何一段切不动就返回 nil。
    /// extra 用于并入词库派生音节（例如数据里出现的方言/边缘读音）。
    static func split(_ raw: String, extra: Set<String> = []) -> [String]? {
        let characters = Array(raw.lowercased())
        guard !characters.isEmpty, characters.count <= 64 else { return nil }
        let count = characters.count
        var reachable = Array(repeating: false, count: count + 1)
        var pieces = Array(repeating: [String](), count: count + 1)
        reachable[count] = true
        // 从后往前：每一段都取「最长且后缀可切」的音节，O(n × 6)。
        for offset in stride(from: count - 1, through: 0, by: -1) {
            let reach = min(maxLength, count - offset)
            for length in stride(from: reach, through: 1, by: -1) {
                let candidate = String(characters[offset..<(offset + length)])
                guard all.contains(candidate) || extra.contains(candidate) else { continue }
                guard reachable[offset + length] else { continue }
                reachable[offset] = true
                pieces[offset] = [candidate] + pieces[offset + length]
                break
            }
        }
        return reachable[0] ? pieces[0] : nil
    }

    /// 相邻双键换位（1-swap）纠错：如 nihoa → nihao、womne → women、zhognwen → zhongwen。
    /// 仅保留换位后可被完整切分为合法拼音音节的变体，按音节段数最少排序，避免噪声污染。
    static func transpositionCandidates(for raw: String, extra: Set<String> = [], limit: Int = 2) -> [String] {
        let lower = raw.lowercased()
        let chars = Array(lower)
        guard chars.count >= 3, chars.count <= 24, chars.allSatisfy({ $0.isASCII && $0.isLetter }) else { return [] }
        var valid: [(code: String, count: Int)] = []
        var seen = Set<String>([lower])
        for i in 0..<(chars.count - 1) where chars[i] != chars[i + 1] {
            var swapped = chars
            swapped.swapAt(i, i + 1)
            let code = String(swapped)
            guard seen.insert(code).inserted,
                  let pieces = split(code, extra: extra) else { continue }
            valid.append((code, pieces.count))
        }
        return valid.sorted { $0.count < $1.count }.prefix(limit).map(\.code)
    }

    /// QWERTY 物理相邻键表（横向与斜向紧邻），用于快打偏移 1 键时的空间邻键纠错（如 nihap → nihao、womrn → women）。
    private static let qwertyNeighbors: [Character: [Character]] = [
        "q": ["w", "a"], "w": ["q", "e", "a", "s"], "e": ["w", "r", "s", "d"], "r": ["e", "t", "d", "f"],
        "t": ["r", "y", "f", "g"], "y": ["t", "u", "g", "h"], "u": ["y", "i", "h", "j"], "i": ["u", "o", "j", "k"],
        "o": ["i", "p", "k", "l"], "p": ["o", "l"],
        "a": ["q", "w", "s", "z"], "s": ["a", "w", "e", "d", "z", "x"], "d": ["s", "e", "r", "f", "x", "c"],
        "f": ["d", "r", "t", "g", "c", "v"], "g": ["f", "t", "y", "h", "v", "b"], "h": ["g", "y", "u", "j", "b", "n"],
        "j": ["h", "u", "i", "k", "n", "m"], "k": ["j", "i", "o", "l", "m"], "l": ["k", "o", "p"],
        "z": ["a", "s", "x"], "x": ["z", "s", "d", "c"], "c": ["x", "d", "f", "v"],
        "v": ["c", "f", "g", "b"], "b": ["v", "g", "h", "n"], "n": ["b", "h", "j", "m"], "m": ["n", "j", "k"],
    ]

    /// 单键空间邻键替换纠错：仅在原始串无法合法切音节且 1-swap 未命中时触发，
    /// 严格要求替换后能被完整切分为合法拼音音节，优先段数最少者。
    static func spatialNeighborCandidates(for raw: String, extra: Set<String> = [], limit: Int = 2) -> [String] {
        let lower = raw.lowercased()
        let chars = Array(lower)
        guard chars.count >= 3, chars.count <= 20, chars.allSatisfy({ $0.isASCII && $0.isLetter }) else { return [] }
        var valid: [(code: String, count: Int)] = []
        var seen = Set<String>([lower])
        for i in chars.indices {
            guard let neighbors = qwertyNeighbors[chars[i]] else { continue }
            for nb in neighbors {
                var copy = chars
                copy[i] = nb
                let code = String(copy)
                guard seen.insert(code).inserted,
                      let pieces = split(code, extra: extra) else { continue }
                valid.append((code, pieces.count))
            }
        }
        return valid.sorted { $0.count < $1.count }.prefix(limit).map(\.code)
    }
}
