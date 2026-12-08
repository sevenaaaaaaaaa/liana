import Foundation

/// OpenFlow Platform v3 只读知识库同步客户端（connector-liana）
///
/// 隐私铁律（严格单向只读）：
///  - 仅接受 `kb.read` 只读权限，绝不上传击键、剪贴板或用户输入日志；
///  - 只从 `GET /api/plugin/connector-liana/kb-sync` 拉取 `schema == "liana.kb.v1"`
///    且 `direction == "openflow_to_liana_readonly"` 的增量包；
///  - 将品牌术语与知识标签写入 `~/Library/Application Support/Liana/dicts/openflow-kb.tsv`
///    供本地内核离线叠加注音（ETag 未变时不重写，避免词库缓存失效）。

struct OpenFlowKBTerm: Codable, Equatable {
    let word: String
    let alias: String
    let hint: String
}

struct OpenFlowKBSnippet: Codable, Equatable {
    let id: String
    let source: String
    let title: String
    let content: String
    let tags: [String]
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, source, title, content, tags
        case updatedAt = "updated_at"
    }
}

struct OpenFlowKBBundle: Codable, Equatable {
    let schema: String
    let direction: String
    let generatedAt: String
    let terms: [OpenFlowKBTerm]
    let snippets: [OpenFlowKBSnippet]
    let etag: String

    enum CodingKeys: String, CodingKey {
        case schema, direction, terms, snippets, etag
        case generatedAt = "generated_at"
    }
}

struct OpenFlowKBConfig: Codable, Equatable {
    let siteUrl: String
    let token: String
    let tokenId: String
    let scopes: [String]
    let device: String
    var lastEtag: String
    var lastSyncedAt: String
}

enum OpenFlowKBSyncError: Error, Equatable {
    case invalidDeepLink
    case invalidResponse(String)
    case privacyViolation(String)
    case unauthorized
    case network(String)
}

enum OpenFlowKBSync {
    static let supportDir = NSHomeDirectory() + "/Library/Application Support/Liana"
    static let defaultDictsDir = supportDir + "/dicts"
    static let defaultConfigPath = supportDir + "/openflow-kb-config.json"
    static let defaultFreq = 3500

    /// 解析 `liana://connect?site=<url>&code=<ofp_...>` 深链
    static func parseDeepLink(_ uri: String) -> (siteUrl: String, code: String)? {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "liana",
              comps.host?.lowercased() == "connect" else {
            return nil
        }
        var site = ""
        var code = ""
        for item in comps.queryItems ?? [] {
            if item.name == "site" { site = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            if item.name == "code" { code = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        while site.hasSuffix("/") { site.removeLast() }
        guard (site.hasPrefix("http://") || site.hasPrefix("https://")),
              code.hasPrefix("ofp_"),
              code.count >= 8 else {
            return nil
        }
        return (site, code)
    }

    /// 解包 OpenFlow `PluginApiResponse` (`{"ok":true,"data":{...}}`) 或原始 JSON 对象
    private static func unwrapEnvelope(_ data: Data) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenFlowKBSyncError.invalidResponse("响应不是合法 JSON 对象")
        }
        if let ok = obj["ok"] as? Bool, ok == false {
            let msg = (obj["error"] as? String) ?? "请求被 OpenFlow 拒绝"
            throw OpenFlowKBSyncError.invalidResponse(msg)
        }
        if let inner = obj["data"] as? [String: Any] {
            return inner
        }
        return obj
    }

    /// 严格校验单向只读契约并解析知识库增量包
    static func parseBundle(_ data: Data) throws -> OpenFlowKBBundle {
        let dict = try unwrapEnvelope(data)
        let schema = (dict["schema"] as? String) ?? ""
        let direction = (dict["direction"] as? String) ?? ""
        guard schema == "liana.kb.v1" else {
            throw OpenFlowKBSyncError.invalidResponse("不支持的知识包 schema: \(schema)")
        }
        guard direction == "openflow_to_liana_readonly" else {
            throw OpenFlowKBSyncError.privacyViolation("拒绝非单向只读包: \(direction)")
        }
        let normalized = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(OpenFlowKBBundle.self, from: normalized)
    }

    /// 提取可输入词条（品牌术语、中文别名、知识标签），过滤噪声与超长词
    static func extractLexiconWords(from bundle: OpenFlowKBBundle) -> [String] {
        var set = Set<String>()
        func accept(_ raw: String) {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.count >= 2, s.count <= 16 else { return }
            if s.contains("\t") || s.contains("\n") || s.contains("\r") { return }
            let hasCJK = s.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            let isBrandAscii = s.unicodeScalars.allSatisfy {
                (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
                    || (0x30...0x39).contains($0.value) || $0.value == 0x2D
            }
            if hasCJK || (isBrandAscii && s.count >= 3) {
                set.insert(s)
            }
        }
        for term in bundle.terms {
            accept(term.word)
            accept(term.alias)
        }
        for snip in bundle.snippets {
            for tag in snip.tags {
                accept(tag)
            }
        }
        return set.sorted()
    }

    /// 生成松萝内核可直接叠加加载的 TSV 词包（同 `AppNameLexicon` 格式）
    static func renderDictTSV(bundle: OpenFlowKBBundle, freq: Int = defaultFreq) -> String {
        let words = extractLexiconWords(from: bundle)
        var lines = [
            "# 松萝 · OpenFlow 知识库词包（单向只读同步，ETag=\(bundle.etag)，勿手改）"
        ]
        for w in words {
            lines.append("\(w)\t\t\(freq)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 将知识包落地到 dicts/openflow-kb.tsv 与 openflow-kb.json（ETag 未变时跳过重写）
    @discardableResult
    static func writeBundle(
        _ bundle: OpenFlowKBBundle,
        dictsDir: String = defaultDictsDir,
        cacheDir: String = supportDir,
        previousEtag: String = ""
    ) throws -> Bool {
        if !previousEtag.isEmpty && previousEtag == bundle.etag {
            return false
        }
        let fm = FileManager.default
        try fm.createDirectory(atPath: dictsDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)

        let tsvPath = dictsDir + "/openflow-kb.tsv"
        let tsvBody = renderDictTSV(bundle: bundle)
        if (try? String(contentsOfFile: tsvPath, encoding: .utf8)) != tsvBody {
            try tsvBody.write(toFile: tsvPath, atomically: true, encoding: .utf8)
        }

        let jsonPath = cacheDir + "/openflow-kb.json"
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try enc.encode(bundle)
        try jsonData.write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
        return true
    }

    /// 兑换 60 秒只读配对码（仅允许 kb.read 权限）
    static func redeemPairing(
        siteUrl: String,
        code: String,
        device: String = "Liana macOS",
        session: URLSession = .shared
    ) throws -> OpenFlowKBConfig {
        let base = siteUrl.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/plugin/connector-liana/pair/redeem") else {
            throw OpenFlowKBSyncError.invalidDeepLink
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "device": device])

        let (data, httpStatus) = try performSyncRequest(req, session: session)
        if httpStatus == 401 || httpStatus == 403 {
            throw OpenFlowKBSyncError.unauthorized
        }
        guard (200..<300).contains(httpStatus) else {
            throw OpenFlowKBSyncError.invalidResponse("HTTP \(httpStatus)")
        }
        let dict = try unwrapEnvelope(data)
        let token = ((dict["token"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("ofc_") else {
            throw OpenFlowKBSyncError.invalidResponse("缺少有效的 ofc_* 只读凭据")
        }
        let scopes = (dict["scopes"] as? [String]) ?? ["kb.read"]
        if scopes.contains(where: { $0 != "kb.read" }) {
            throw OpenFlowKBSyncError.privacyViolation("拒绝超出 kb.read 范围的权限: \(scopes)")
        }
        return OpenFlowKBConfig(
            siteUrl: base,
            token: token,
            tokenId: (dict["token_id"] as? String) ?? "",
            scopes: scopes,
            device: device,
            lastEtag: "",
            lastSyncedAt: ""
        )
    }

    /// 单向拉取 OpenFlow 知识库增量包并更新本地离线词包
    static func syncOnce(
        config: inout OpenFlowKBConfig,
        dictsDir: String = defaultDictsDir,
        cacheDir: String = supportDir,
        session: URLSession = .shared
    ) throws -> (updated: Bool, bundle: OpenFlowKBBundle) {
        let base = config.siteUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var urlStr = "\(base)/api/plugin/connector-liana/kb-sync"
        if !config.lastSyncedAt.isEmpty,
           let q = config.lastSyncedAt.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlStr += "?since=\(q)"
        }
        guard let url = URL(string: urlStr) else {
            throw OpenFlowKBSyncError.invalidResponse("同步地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")

        let (data, httpStatus) = try performSyncRequest(req, session: session)
        if httpStatus == 401 || httpStatus == 403 {
            throw OpenFlowKBSyncError.unauthorized
        }
        guard (200..<300).contains(httpStatus) else {
            throw OpenFlowKBSyncError.invalidResponse("HTTP \(httpStatus)")
        }
        let bundle = try parseBundle(data)
        let updated = try writeBundle(bundle, dictsDir: dictsDir, cacheDir: cacheDir, previousEtag: config.lastEtag)
        config.lastEtag = bundle.etag
        config.lastSyncedAt = bundle.generatedAt
        return (updated, bundle)
    }

    private static func performSyncRequest(_ req: URLRequest, session: URLSession) throws -> (Data, Int) {
        let sem = DispatchSemaphore(value: 0)
        var outData = Data()
        var outStatus = 0
        var outErr: Error?
        let task = session.dataTask(with: req) { data, resp, err in
            outData = data ?? Data()
            outStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            outErr = err
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let err = outErr {
            throw OpenFlowKBSyncError.network(err.localizedDescription)
        }
        return (outData, outStatus)
    }
}
