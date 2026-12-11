import Foundation

/// GIF 在线搜索：Tenor API v2（显式开关 + 完全访问声明）。
/// SSRF 防护：仅允许 HTTPS + 白名单主机（tenor.googleapis.com / media.tenor.com）。
enum TenorSearch {

    static let defaultSwitchKey = "liana.gif.online"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultSwitchKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultSwitchKey) }
    }

    static let apiHost = "tenor.googleapis.com"
    static let mediaHost = "media.tenor.com"

    /// SSRF 校验：仅允许 HTTPS + 白名单主机，拒绝 localhost/环回/私有/保留地址。
    static func validateURL(_ url: URL) -> Bool {
        guard url.scheme == "https" else { return false }
        guard let host = url.host?.lowercased() else { return false }
        let allowed = [apiHost, mediaHost, "media1.tenor.com", "media2.tenor.com", "c.tenor.com"]
        return allowed.contains(host)
    }

    struct GIFResult {
        let id: String
        let previewURL: String
        let gifURL: String
        let description: String
    }

    /// Tenor v2 search：返回 GIF 结果（按 relevance 排序）；回调统一在主线程触发。
    static func search(query: String, apiKey: String, completion: @escaping (Result<[GIFResult], Error>) -> Void) {
        let finish: (Result<[GIFResult], Error>) -> Void = { result in
            if Thread.isMainThread { completion(result) }
            else { DispatchQueue.main.async { completion(result) } }
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, var comps = URLComponents(string: "https://\(apiHost)/v2/search") else {
            finish(.failure(TenorError.badURL)); return
        }
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "key", value: trimmedKey),
            URLQueryItem(name: "limit", value: "12"),
            URLQueryItem(name: "media_filter", value: "gif,tinygif"),
            URLQueryItem(name: "client_key", value: "liana_ios_keyboard"),
        ]
        guard let url = comps.url, validateURL(url) else {
            finish(.failure(TenorError.badURL)); return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { finish(.failure(error)); return }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                finish(.failure(TenorError.http(http.statusCode))); return
            }
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]] else {
                finish(.failure(TenorError.badResponse)); return
            }
            let gifs: [GIFResult] = results.compactMap { item in
                guard let id = item["id"] as? String,
                      let media = item["media_formats"] as? [String: Any],
                      let tinygif = media["tinygif"] as? [String: Any],
                      let previewURL = tinygif["url"] as? String,
                      let previewParsed = URL(string: previewURL), validateURL(previewParsed),
                      let gif = media["gif"] as? [String: Any],
                      let gifURL = gif["url"] as? String,
                      let gifParsed = URL(string: gifURL), validateURL(gifParsed) else { return nil }
                let desc = (item["content_description"] as? String) ?? (item["itemurl"] as? String) ?? ""
                return GIFResult(id: id, previewURL: previewURL, gifURL: gifURL, description: desc)
            }
            finish(.success(gifs))
        }
        task.resume()
    }

    enum TenorError: LocalizedError {
        case badURL, http(Int), badResponse
        var errorDescription: String? {
            switch self {
            case .badURL: return "GIF 搜索地址无效。"
            case .http(let code): return "GIF 服务返回 \(code)。"
            case .badResponse: return "GIF 服务响应无法解析。"
            }
        }
    }
}

/// Tenor API Key 持久化（进 Keychain，同密码库授权路径）。
enum TenorKeyStore {
    static let service = "dev.liana.keyboard.tenor"
    static let account = "api-key"

    static func save(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8) else { return "" }
        return value
    }
}
