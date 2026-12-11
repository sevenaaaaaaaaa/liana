import Foundation
import Security

/// 云端翻译配置。
///
/// 隐私边界：只有开启云端、并且填了 API Key 时才会发请求；请求内容是当前首选候选
/// 那一小段文字，不发上下文、不发输入历史。关掉云端就只用本地词表。
struct TranslationConfig: Codable, Equatable {
    var baseURL: String = "https://api.openai.com/v1"
    var model: String = "gpt-4o-mini"
    var target: String = "en"
    var enabled: Bool = false
    /// "openai"：任意 OpenAI 兼容 chat 接口（把本地直译草稿润色成人话）；
    /// "deepl"：DeepL REST（正经 MT 引擎，base_url 用 https://api-free.deepl.com/v2 或 pro 域名）。
    var provider: String = "openai"

    static let storedKey = "keyboard.translation.config"

    private enum CodingKeys: String, CodingKey { case baseURL, model, target, enabled, provider }

    init() {}

    // 旧快照没有 provider 字段：decodeIfPresent，别让存量配置解码失败被整个丢掉。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? "https://api.openai.com/v1"
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? "gpt-4o-mini"
        target = try container.decodeIfPresent(String.self, forKey: .target) ?? "en"
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        provider = try container.decodeIfPresent(String.self, forKey: .provider) ?? "openai"
    }

    /// 目标语言选项，顺序即切换顺序。
    static let targets: [(code: String, title: String, name: String)] = [
        ("en", "EN", "English"),
        ("ja", "日", "Japanese"),
        ("ko", "한", "Korean"),
        ("fr", "FR", "French"),
        ("de", "DE", "German"),
        ("es", "ES", "Spanish"),
        ("ru", "RU", "Russian"),
    ]

    static func title(for code: String) -> String {
        targets.first { $0.code == code }?.title ?? code.uppercased()
    }
    static func languageName(for code: String) -> String {
        targets.first { $0.code == code }?.name ?? "English"
    }
    static func next(after code: String) -> String {
        let codes = targets.map(\.code)
        guard let index = codes.firstIndex(of: code) else { return codes[0] }
        return codes[(index + 1) % codes.count]
    }

    var isDeepl: Bool { provider == "deepl" }

    var trimmedBaseURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
    var endpoint: URL? { URL(string: trimmedBaseURL + (isDeepl ? "/translate" : "/chat/completions")) }

    /// DeepL 的 target_lang 用大写（EN/JA/KO…）。
    var deeplTarget: String { target.uppercased() }

    /// 能不能真的发请求；不能时给出人话原因。
    func unusableReason(hasKey: Bool) -> String? {
        if !enabled { return "云端翻译未开启" }
        if !hasKey { return "还没有 API Key：先在面板里从剪贴板导入配置" }
        guard let endpoint, let host = endpoint.host, !host.isEmpty else { return "服务地址不合法" }
        guard endpoint.scheme == "https" else { return "服务地址必须是 https" }
        if !isDeepl, model.trimmingCharacters(in: .whitespaces).isEmpty { return "模型名为空" }
        return nil
    }
}

/// 配置的持久化：非敏感字段进 UserDefaults，API Key 进 Keychain。
enum TranslationConfigStore {
    static let keychainService = "dev.liana.keyboard.translation"
    static let keychainAccount = "api-key"

    static func load(from defaults: UserDefaults = .standard) -> TranslationConfig {
        guard let data = defaults.data(forKey: TranslationConfig.storedKey),
              let config = try? JSONDecoder().decode(TranslationConfig.self, from: data) else {
            return TranslationConfig()
        }
        return config
    }

    static func save(_ config: TranslationConfig, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(config) { defaults.set(data, forKey: TranslationConfig.storedKey) }
    }

    static func apiKey() -> String {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return "" }
        query.removeAll()
        return value
    }

    @discardableResult
    static func saveAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        if trimmed.isEmpty {
            SecItemDelete(query as CFDictionary)
            return true
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        var insert = query
        insert.merge(attributes) { _, new in new }
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    /// 从剪贴板导入的 JSON：{ "base_url": "...", "model": "...", "api_key": "...", "target": "en", "provider": "openai" }
    struct ImportedConfig: Decodable {
        var base_url: String?
        var baseURL: String?
        var model: String?
        var api_key: String?
        var apiKey: String?
        var target: String?
        var enabled: Bool?
        var provider: String?
    }

    /// 返回 nil 表示 JSON 不合法。
    static func importJSON(_ data: Data) -> (config: TranslationConfig, key: String)? {
        guard let imported = try? JSONDecoder().decode(ImportedConfig.self, from: data) else { return nil }
        var config = TranslationConfig()
        if let url = imported.base_url ?? imported.baseURL { config.baseURL = url }
        if let model = imported.model { config.model = model }
        if let target = imported.target, TranslationConfig.targets.contains(where: { $0.code == target }) { config.target = target }
        if let provider = imported.provider, ["openai", "deepl"].contains(provider) { config.provider = provider }
        config.enabled = imported.enabled ?? true
        return (config, imported.api_key ?? imported.apiKey ?? "")
    }
}

/// 请求体与响应的纯逻辑，单独可测。
enum TranslationWire {
    static func requestBody(text: String, target: String, model: String) -> Data? {
        requestBody(text: text, target: target, model: model, draft: nil, provider: "openai")
    }

    /// OpenAI 兼容 chat 请求。draft 是本地词表的直译草稿：模型拿它当提示改写成
    /// 人话，而不是从零发挥——这是「agent 修正」层：本地结果先上屏，云端只负责润色。
    static func requestBody(text: String, target: String, model: String,
                            draft: String?, provider: String = "openai") -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { return nil }
        guard provider != "deepl" else { return nil }
        let language = TranslationConfig.languageName(for: target)
        let system = "Translate the user's Chinese text into \(language). "
            + "If a literal draft is provided, treat it only as a hint and rewrite it into natural, idiomatic \(language) — the phrasing a native speaker would actually type. "
            + "Reply with the translation only: no quotes, no explanations, no pinyin."
        var user = trimmed
        if let draft, !draft.isEmpty {
            user = "直译草稿：\(draft)\n原文：\(trimmed)"
        }
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.2,
            "max_tokens": 200,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// DeepL 的 target_lang 用大写；请求体照官方 /v2/translate 的 JSON 形状。
    static func deeplRequestBody(text: String, target: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { return nil }
        let payload: [String: Any] = [
            "text": [trimmed],
            "target_lang": target.uppercased(),
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// 解析响应（按 provider）；返回 nil 表示没有可用译文。
    static func parse(provider: String, data: Data) -> String? {
        provider == "deepl" ? parseDeeplResponse(data) : parseResponse(data)
    }

    /// 解析 OpenAI 兼容响应；返回 nil 表示没有可用译文。
    static func parseResponse(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { return nil }
        return cleaned(content)
    }

    /// 解析 DeepL 响应：{"translations":[{"text":"Hello","detected_source_language":"ZH"}]}
    static func parseDeeplResponse(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translations = object["translations"] as? [[String: Any]],
              let content = translations.first?["text"] as? String else { return nil }
        return cleaned(content)
    }

    private static func cleaned(_ content: String) -> String? {
        var value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count > 1 { value = String(value.dropFirst().dropLast()) }
        guard !value.isEmpty, value.count <= 300 else { return nil }
        return value
    }
}

/// 云端翻译客户端：一次请求一条候选，失败交给调用方回退本地词表。
/// 同一 (provider, target, 原文) 的结果进缓存——候选重渲染不该重复烧 API。
final class CloudTranslator {
    private var task: URLSessionDataTask?
    private var generation = 0
    private let session: URLSession
    private var cache: [String: String] = [:]
    private let cacheLimit = 128
    /// 最近一次云端错误（人话）；长按译文芯片可查，不再静默吞掉。
    private(set) var lastErrorText: String?

    init(session: URLSession = .shared) { self.session = session }
    deinit { task?.cancel() }

    func cancel() { task?.cancel(); task = nil; generation += 1 }

    private func cacheKey(text: String, config: TranslationConfig) -> String {
        "\(config.provider)|\(config.trimmedBaseURL)|\(config.model)|\(config.target)|\(text)"
    }

    func cachedText(text: String, config: TranslationConfig) -> String? {
        cache[cacheKey(text: text, config: config)]
    }

    func translate(text: String, config: TranslationConfig, apiKey: String,
                   completion: @escaping (Result<String, Error>) -> Void) {
        translate(text: text, config: config, apiKey: apiKey, draft: nil, completion: completion)
    }

    func translate(text: String, config: TranslationConfig, apiKey: String, draft: String?,
                   completion: @escaping (Result<String, Error>) -> Void) {
        cancel()
        let key = cacheKey(text: text, config: config)
        if let hit = cache[key] {
            lastErrorText = nil
            DispatchQueue.main.async { completion(.success(hit)) }
            return
        }
        generation += 1
        let current = generation
        let body: Data?
        if config.isDeepl { body = TranslationWire.deeplRequestBody(text: text, target: config.target) }
        else { body = TranslationWire.requestBody(text: text, target: config.target, model: config.model, draft: draft, provider: config.provider) }
        guard let endpoint = config.endpoint, let host = endpoint.host, !host.isEmpty, let body else {
            let err = NSError(domain: "liana.translation", code: 1, userInfo: [NSLocalizedDescriptionKey: "配置或文本不可用"])
            lastErrorText = err.localizedDescription
            DispatchQueue.main.async { completion(.failure(err)) }
            return
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if config.isDeepl { request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization") }
        else { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        let provider = config.provider
        task = session.dataTask(with: request) { [weak self] data, response, error in
            let result: Result<String, Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                result = .failure(NSError(domain: "liana.translation", code: http.statusCode,
                                          userInfo: [NSLocalizedDescriptionKey: "服务返回 \(http.statusCode)"]))
            } else if let data, let text = TranslationWire.parse(provider: provider, data: data) {
                result = .success(text)
            } else {
                result = .failure(NSError(domain: "liana.translation", code: 2, userInfo: [NSLocalizedDescriptionKey: "译文为空"]))
            }
            DispatchQueue.main.async {
                guard let self, current == self.generation else { return }
                switch result {
                case .success(let value):
                    self.lastErrorText = nil
                    if self.cache.count >= self.cacheLimit { self.cache.removeAll(keepingCapacity: true) }
                    self.cache[key] = value
                case .failure(let error):
                    self.lastErrorText = error.localizedDescription
                }
                completion(result)
            }
        }
        task?.resume()
    }
}
