import Foundation

/// iOS 词库统计摘要（直接来自 Rust 内核 `liana_dict_stats_json`）。
struct MobileDictStats: Codable, Equatable {
    let keys: Int
    let entries: Int
    let hasLm: Bool
    let lmEntries: Int
}

/// 官方内置领域词包元数据（打包在 Bundle 的 `DictPacks/<id>.tsv`）。
struct MobileOfficialDictPack: Equatable, Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String

    var filename: String { "pack_\(id).tsv" }
    var bundleResourceName: String { id }

    static let all: [MobileOfficialDictPack] = [
        .init(id: "colloquial", title: "日常口语高频", subtitle: "网络常用短语、高频日常口语表达", symbol: "bubble.left.and.bubble.right"),
        .init(id: "medical", title: "医学与健康", subtitle: "常见病症、药品、诊疗与解剖词汇", symbol: "cross.case"),
        .init(id: "law", title: "法律与法务", subtitle: "法条术语、合同与诉讼常用表达", symbol: "building.columns"),
        .init(id: "names", title: "常见人名与姓氏", subtitle: "高频姓名与复姓组合", symbol: "person.2"),
        .init(id: "poetry", title: "古诗词与文言", subtitle: "唐诗宋词名句与古文常见词", symbol: "book.closed"),
        .init(id: "animals", title: "动物与自然", subtitle: "常见动植物、自然百科词汇", symbol: "pawprint"),
    ]
}

/// 用户导入的自定义词库文件项。
struct MobileCustomDictFile: Equatable, Identifiable {
    let filename: String
    let displayName: String
    let formatLabel: String
    let sizeBytes: Int64
    let enabled: Bool

    var id: String { filename }
}

/// 词库导入结果。
struct MobileDictImportResult: Equatable {
    let filename: String
    let displayName: String
    let entryCount: Int
}

enum MobileDictError: LocalizedError {
    case unsupportedFormat
    case importFailed(String)
    case fileNotFound

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "暂不支持该文件格式。支持搜狗 .scel、Rime .dict.yaml、.tsv、.txt、.ifd。"
        case .importFailed(let reason):
            return reason.isEmpty ? "词库解析失败，请确认文件编码或格式无误。" : reason
        case .fileNotFound:
            return "无法读取所选词库文件。"
        }
    }
}

/// iOS 宿主 App 与键盘扩展共享的词库管理器：
/// - 统一管理层叠词库目录（优先 App Group `group.dev.liana.shared/dicts`，降级本地沙盒 `Application Support/Liana/dicts`）；
/// - 官方领域词包一键启停（同步随包 `DictPacks/<id>.tsv` 到层叠目录）；
/// - 调用 Rust 内核 `liana_import_dict_file` 零依赖解析搜狗 `.scel` / Rime `.dict.yaml` / `.tsv` / `.txt` / `.ifd`；
/// - 实时查询 `liana_dict_stats_json` 真实词条统计；
/// - 在无 App Group 环境下支持通过专属剪贴板通道一键把已导入自定义词库打包送入键盘。
enum MobileDictManager {
    static let officialPrefix = "pack_"
    static let disabledSuffix = ".disabled"
    static let supportedExtensions: Set<String> = ["scel", "yaml", "yml", "tsv", "txt", "ifd"]
    static let customDictPasteboardType = "dev.liana.keyboard.customdict.v1"

    /// 优先使用 App Group 共享目录（宿主与键盘直接互通）；无 App Group 时回退本进程沙盒。
    static func dictsDirectory() -> URL {
        let fm = FileManager.default
        let base: URL
        if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: KeyboardConfigSync.appGroupID) {
            base = groupURL.appendingPathComponent("dicts", isDirectory: true)
        } else {
            let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
            base = support.appendingPathComponent("Liana/dicts", isDirectory: true)
        }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// 是否具备 App Group 直通（有则主 App 导入词库后键盘自动热重载，无需复制）。
    static var hasSharedContainer: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardConfigSync.appGroupID) != nil
    }

    /// 查找随包打包的官方领域词包文件路径。
    static func bundlePackURL(id: String, bundle: Bundle = .main) -> URL? {
        if let url = bundle.url(forResource: id, withExtension: "tsv", subdirectory: "DictPacks") {
            return url
        }
        return bundle.url(forResource: id, withExtension: "tsv")
    }

    /// 按启用的官方词包 ID 列表同步层叠目录里的 `pack_*.tsv` 文件。
    /// 只触碰 `pack_` 前缀文件，绝不覆盖或删除用户自定义词库。
    @discardableResult
    static func syncOfficialPacks(_ enabledIDs: [String], bundle: Bundle = .main) -> Bool {
        let dir = dictsDirectory()
        let fm = FileManager.default
        let enabledSet = Set(enabledIDs)
        var changed = false

        for pack in MobileOfficialDictPack.all {
            let dst = dir.appendingPathComponent(pack.filename)
            if enabledSet.contains(pack.id) {
                guard let src = bundlePackURL(id: pack.id, bundle: bundle) else { continue }
                if !fm.fileExists(atPath: dst.path) {
                    if (try? fm.copyItem(at: src, to: dst)) != nil {
                        changed = true
                    }
                }
            } else {
                if fm.fileExists(atPath: dst.path) {
                    try? fm.removeItem(at: dst)
                    changed = true
                }
            }
        }
        return changed
    }

    /// 当前层叠目录里实际启用的官方词包 ID。
    static func activeOfficialPackIDs() -> [String] {
        let dir = dictsDirectory()
        let fm = FileManager.default
        return MobileOfficialDictPack.all.compactMap { pack in
            fm.fileExists(atPath: dir.appendingPathComponent(pack.filename).path) ? pack.id : nil
        }
    }

    private struct NativeImportReport: Codable {
        let total: Int
        let imported: Int
        let skipped: Int
        let errors: [String]
    }

    /// 通过 Rust 内核 `liana_import_dict_file` 解析并导入外部词库（支持 `.scel` / `.dict.yaml` / `.tsv` / `.txt` / `.ifd`）。
    static func importDictFile(from sourceURL: URL, preferredName: String? = nil, bundle: Bundle = .main) -> Result<MobileDictImportResult, MobileDictError> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { return .failure(.fileNotFound) }
        let ext = sourceURL.pathExtension.lowercased()
        let lowerName = sourceURL.lastPathComponent.lowercased()
        let isSupported = supportedExtensions.contains(ext) || lowerName.hasSuffix(".dict.yaml")
        guard isSupported else { return .failure(.unsupportedFormat) }

        let rawBase = preferredName ?? stripExtensions(sourceURL.lastPathComponent)
        let safeStem = sanitizeStem(rawBase.isEmpty ? "自定义词库" : rawBase)
        let isIfd = ext == "ifd"
        let dstExt = isIfd ? "ifd" : "tsv"
        let filename = "\(safeStem).\(dstExt)"
        let dstURL = dictsDirectory().appendingPathComponent(filename)

        // 若之前存在同名停用文件，先清理掉避免重复。
        let disabledURL = dictsDirectory().appendingPathComponent(filename + disabledSuffix)
        try? fm.removeItem(at: disabledURL)

        let basePath = bundle.url(forResource: "base", withExtension: "ifd")?.path
        let destArg: String? = isIfd ? nil : dstURL.path
        guard let ptr = liana_import_dict_file(sourceURL.path, destArg, basePath) else {
            return .failure(.importFailed("内核词库导入返回空结果"))
        }
        let json = String(cString: ptr)
        liana_free_string(ptr)
        guard let data = json.data(using: .utf8),
              let report = try? JSONDecoder().decode(NativeImportReport.self, from: data) else {
            return .failure(.importFailed("无法解析词库导入结果"))
        }
        guard report.imported > 0 else {
            try? fm.removeItem(at: dstURL)
            let reason = report.errors.first ?? "未能从文件中解析出有效中文词条，请检查文件格式。"
            return .failure(.importFailed(reason))
        }
        if isIfd {
            try? fm.removeItem(at: dstURL)
            do {
                try fm.copyItem(at: sourceURL, to: dstURL)
            } catch {
                return .failure(.importFailed("写入 IFD 词库失败：\(error.localizedDescription)"))
            }
        }
        return .success(MobileDictImportResult(filename: filename, displayName: safeStem, entryCount: report.imported))
    }

    /// 列出所有用户导入的自定义词库（不含官方 `pack_*.tsv`）。
    static func listCustomDicts() -> [MobileCustomDictFile] {
        let dir = dictsDirectory()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var items: [MobileCustomDictFile] = []
        for name in names.sorted() {
            if name.hasPrefix(".") || name.hasPrefix(officialPrefix) || name == "imported.tsv" { continue }
            let enabled = !name.hasSuffix(disabledSuffix)
            let baseName = enabled ? name : String(name.dropLast(disabledSuffix.count))
            let ext = (baseName as NSString).pathExtension.lowercased()
            guard ["tsv", "ifd", "yaml", "yml", "txt", "scel"].contains(ext) else { continue }
            let url = dir.appendingPathComponent(name)
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let display = stripExtensions(baseName)
            let format = ext == "ifd" ? "IFD 二进制" : "TSV 词库"
            items.append(MobileCustomDictFile(
                filename: name,
                displayName: display,
                formatLabel: format,
                sizeBytes: size,
                enabled: enabled
            ))
        }
        return items
    }

    /// 切换自定义词库启停状态（通过 `.disabled` 后缀无损开关）。
    @discardableResult
    static func setCustomDictEnabled(filename: String, enabled: Bool) -> Bool {
        let dir = dictsDirectory()
        let fm = FileManager.default
        let currentURL = dir.appendingPathComponent(filename)
        guard fm.fileExists(atPath: currentURL.path) else { return false }
        let currentlyEnabled = !filename.hasSuffix(disabledSuffix)
        guard currentlyEnabled != enabled else { return true }
        let targetName = enabled
            ? String(filename.dropLast(disabledSuffix.count))
            : filename + disabledSuffix
        let targetURL = dir.appendingPathComponent(targetName)
        try? fm.removeItem(at: targetURL)
        return (try? fm.moveItem(at: currentURL, to: targetURL)) != nil
    }

    /// 删除指定自定义词库。
    @discardableResult
    static func deleteCustomDict(filename: String) -> Bool {
        let url = dictsDirectory().appendingPathComponent(filename)
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// 读取词库真实统计（通过 Rust 内核 `liana_dict_stats_json`）。
    static func queryStats(bundle: Bundle = .main) -> MobileDictStats? {
        let base = bundle.url(forResource: "base", withExtension: "ifd")?.path
        let folder = dictsDirectory().path
        guard let session = liana_new_with_layers("pinyin", base, folder) else { return nil }
        defer { liana_free(session) }
        guard let ptr = liana_dict_stats_json(session) else { return nil }
        let json = String(cString: ptr)
        liana_free_string(ptr)
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MobileDictStats.self, from: data)
    }

    /// 无 App Group 环境下，把所有已启用的自定义 `.tsv` 词库打包成一个 JSON 载荷，便于一键送入键盘层叠目录。
    struct TransferredDictPayload: Codable {
        struct Entry: Codable {
            let filename: String
            let tsvText: String
        }
        let entries: [Entry]
    }

    static func buildCustomDictTransferData() -> Data? {
        let dir = dictsDirectory()
        let items = listCustomDicts().filter { $0.enabled && $0.filename.hasSuffix(".tsv") }
        guard !items.isEmpty else { return nil }
        var entries: [TransferredDictPayload.Entry] = []
        var totalBytes = 0
        for item in items {
            let url = dir.appendingPathComponent(item.filename)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            totalBytes += text.utf8.count
            if totalBytes > 8_000_000 { break }
            entries.append(.init(filename: item.filename, tsvText: text))
        }
        guard !entries.isEmpty else { return nil }
        return try? JSONEncoder().encode(TransferredDictPayload(entries: entries))
    }

    /// 键盘侧吸收宿主打包的自定义词库（写入本沙盒 `dicts/` 目录并返回写入文件数）。
    @discardableResult
    static func installTransferredCustomDicts(from data: Data) -> Int {
        guard let payload = try? JSONDecoder().decode(TransferredDictPayload.self, from: data) else { return 0 }
        let dir = dictsDirectory()
        var installed = 0
        for entry in payload.entries {
            let safeName = sanitizeStem(stripExtensions(entry.filename)) + ".tsv"
            let dst = dir.appendingPathComponent(safeName)
            if (try? entry.tsvText.write(to: dst, atomically: true, encoding: .utf8)) != nil {
                installed += 1
            }
        }
        return installed
    }

    private static func stripExtensions(_ name: String) -> String {
        var out = name
        if out.lowercased().hasSuffix(".dict.yaml") {
            out = String(out.dropLast(".dict.yaml".count))
        } else {
            out = (out as NSString).deletingPathExtension
        }
        return out
    }

    private static func sanitizeStem(_ raw: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = raw.components(separatedBy: disallowed).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixSafe = cleaned.hasPrefix(officialPrefix) ? "user_" + cleaned : cleaned
        return String(prefixSafe.prefix(48))
    }
}
