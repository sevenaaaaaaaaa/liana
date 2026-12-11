#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import Foundation
import CryptoKit
import CommonCrypto

/// 本地密码管理器兼容的核心纯逻辑（不依赖 UIKit，直接进 scripts/test-logic.sh 回归）。
///
/// 安全边界（对齐 docs/threat-model.md T10）：
/// - 绝不把密码存入 UserDefaults；落盘文件采用随机盐 PBKDF2-HMAC-SHA256 + AES-GCM-256 加密。
/// - 键盘扩展不直接持有长期主密钥，只接收宿主在 Face ID / 主密码验证后授予的 120 秒时窗令牌；
///   到期后 `VaultGrant.isValid(now:)` 返回 false，调用方必须立刻清零内存条目。
struct VaultEntry: Codable, Equatable {
    var id: String
    var title: String
    var domain: String
    var username: String
    var password: String
    var notes: String = ""
}

/// 加密落盘信封：版本号 + 16 字节随机盐 + 迭代次数 + AES-GCM combined（nonce + ciphertext + tag）。
struct VaultEnvelope: Codable, Equatable {
    var version: Int = 1
    var iterations: Int = 100_000
    var salt: Data
    var sealed: Data
}

/// 宿主授予键盘的短时窗访问令牌（默认 120 秒，过期失效）。
struct VaultGrant: Codable, Equatable {
    static let defaultTTL: TimeInterval = 120
    var issuedAt: TimeInterval
    var expiresAt: TimeInterval
    var entries: [VaultEntry]

    init(entries: [VaultEntry], now: TimeInterval = Date().timeIntervalSince1970, ttl: TimeInterval = VaultGrant.defaultTTL) {
        let clampedTTL = max(15, min(300, ttl))
        self.issuedAt = now
        self.expiresAt = now + clampedTTL
        self.entries = entries
    }

    func isValid(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        now >= issuedAt - 5 && now < expiresAt
    }

    func remainingSeconds(now: TimeInterval = Date().timeIntervalSince1970) -> Int {
        max(0, Int((expiresAt - now).rounded(.down)))
    }
}

enum VaultError: LocalizedError, Equatable {
    case emptyPassphrase
    case keyDerivationFailed
    case wrongPassphraseOrCorrupted
    case unsupportedFormat
    case emptyImport

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase: return "主密码不能为空。"
        case .keyDerivationFailed: return "密钥派生失败。"
        case .wrongPassphraseOrCorrupted: return "主密码不正确，或密码库文件已损坏。"
        case .unsupportedFormat: return "未识别的导出格式，支持 Bitwarden / 1Password / KeePass 的 CSV 或 JSON。"
        case .emptyImport: return "文件里没有找到有效的账号与密码条目。"
        }
    }
}

/// PBKDF2-HMAC-SHA256 + AES-GCM-256 加密/解密。
enum VaultCrypto {
    static let defaultIterations = 100_000
    static let minIterations = 10_000
    static let maxIterations = 2_000_000

    static func deriveKey(passphrase: String, salt: Data, iterations: Int = defaultIterations) throws -> SymmetricKey {
        let trimmed = passphrase.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { throw VaultError.emptyPassphrase }
        guard iterations >= minIterations, iterations <= maxIterations else {
            throw VaultError.wrongPassphraseOrCorrupted
        }
        let passwordData = Data(trimmed.utf8)
        var derived = Data(count: 32)
        let status: Int32 = derived.withUnsafeMutableBytes { outBuf in
            salt.withUnsafeBytes { saltBuf in
                passwordData.withUnsafeBytes { passBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw VaultError.keyDerivationFailed }
        return SymmetricKey(data: derived)
    }

    static func seal(_ entries: [VaultEntry], passphrase: String, iterations: Int = defaultIterations) throws -> Data {
        var saltBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else {
            throw VaultError.keyDerivationFailed
        }
        let salt = Data(saltBytes)
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let plain = try JSONEncoder().encode(entries)
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else { throw VaultError.keyDerivationFailed }
        let envelope = VaultEnvelope(version: 1, iterations: iterations, salt: salt, sealed: combined)
        return try JSONEncoder().encode(envelope)
    }

    static func open(_ data: Data, passphrase: String) throws -> [VaultEntry] {
        guard let envelope = try? JSONDecoder().decode(VaultEnvelope.self, from: data),
              envelope.version == 1, envelope.salt.count >= 16 else {
            throw VaultError.wrongPassphraseOrCorrupted
        }
        let key = try deriveKey(passphrase: passphrase, salt: envelope.salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.sealed)
            let plain = try AES.GCM.open(box, using: key)
            return try JSONDecoder().decode([VaultEntry].self, from: plain)
        } catch {
            throw VaultError.wrongPassphraseOrCorrupted
        }
    }
}

/// Bitwarden JSON / CSV、1Password CSV、KeePass CSV 列映射导入器。
enum VaultImporter {
    static let maxEntries = 2_000

    static func parse(_ data: Data) throws -> [VaultEntry] {
        guard data.count <= 10_000_000, let raw = String(data: data, encoding: .utf8) else {
            throw VaultError.unsupportedFormat
        }
        let stripped = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VaultError.emptyImport }
        let entries: [VaultEntry]
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            entries = try parseJSON(Data(trimmed.utf8))
        } else {
            entries = try parseCSV(trimmed)
        }
        let deduped = deduplicate(entries)
        guard !deduped.isEmpty else { throw VaultError.emptyImport }
        return Array(deduped.prefix(maxEntries))
    }

    /// 从任意 URI / 域名提取可读短域名（https://mail.google.com/a → mail.google.com）。
    static func extractDomain(from uri: String) -> String {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        if let host = URL(string: candidate)?.host, !host.isEmpty {
            return host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)).lowercased() : host.lowercased()
        }
        return trimmed.lowercased()
    }

    // MARK: - Bitwarden / 通用 JSON

    private static func parseJSON(_ data: Data) throws -> [VaultEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw VaultError.unsupportedFormat
        }
        var rawItems: [[String: Any]] = []
        if let dict = root as? [String: Any], let items = dict["items"] as? [[String: Any]] {
            rawItems = items
        } else if let arr = root as? [[String: Any]] {
            rawItems = arr
        } else {
            throw VaultError.unsupportedFormat
        }
        var out: [VaultEntry] = []
        for (idx, item) in rawItems.enumerated() {
            let title = (item["name"] as? String ?? item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = (item["notes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let login = item["login"] as? [String: Any]
            let username = ((login?["username"] as? String) ?? (item["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = ((login?["password"] as? String) ?? (item["password"] as? String) ?? "")
            var uri = (item["url"] as? String) ?? (item["uri"] as? String) ?? ""
            if uri.isEmpty, let uris = login?["uris"] as? [[String: Any]], let first = uris.first?["uri"] as? String {
                uri = first
            }
            guard !password.isEmpty || !username.isEmpty else { continue }
            let domain = extractDomain(from: uri)
            let display = title.isEmpty ? (domain.isEmpty ? username : domain) : title
            out.append(VaultEntry(id: (item["id"] as? String) ?? "j-\(idx)", title: display, domain: domain, username: username, password: password, notes: notes))
        }
        return out
    }

    // MARK: - Bitwarden / 1Password / KeePass CSV（RFC 4180）

    private static func parseCSV(_ text: String) throws -> [VaultEntry] {
        let rows = parseCSVRows(text)
        guard rows.count >= 2 else { throw VaultError.unsupportedFormat }
        let header = rows[0].map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "\u{FEFF}", with: "") }

        func col(_ names: [String]) -> Int? {
            for name in names {
                if let idx = header.firstIndex(of: name) { return idx }
            }
            return nil
        }

        let titleCol = col(["name", "title", "account"])
        let urlCol = col(["login_uri", "url", "website", "web site", "urls"])
        let userCol = col(["login_username", "username", "user name", "login name", "email"])
        let passCol = col(["login_password", "password"])
        let noteCol = col(["notes", "comments", "comment"])
        guard userCol != nil || passCol != nil else { throw VaultError.unsupportedFormat }

        var out: [VaultEntry] = []
        for (idx, row) in rows.dropFirst().enumerated() {
            func value(_ col: Int?) -> String {
                guard let col, col < row.count else { return "" }
                return row[col]
            }
            let title = value(titleCol).trimmingCharacters(in: .whitespacesAndNewlines)
            let uri = value(urlCol).trimmingCharacters(in: .whitespacesAndNewlines)
            let user = value(userCol).trimmingCharacters(in: .whitespacesAndNewlines)
            let pass = value(passCol)
            let notes = value(noteCol).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pass.isEmpty || !user.isEmpty else { continue }
            let domain = extractDomain(from: uri)
            let display = title.isEmpty ? (domain.isEmpty ? user : domain) : title
            out.append(VaultEntry(id: "c-\(idx)", title: display, domain: domain, username: user, password: pass, notes: notes))
        }
        return out
    }

    static func parseCSVRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(c)
                }
            } else {
                switch c {
                case "\"":
                    inQuotes = true
                case ",":
                    row.append(field); field = ""
                case "\r":
                    // CRLF：只吞掉 \r，让 \n 走换行分支，避免行内多出一个空字段
                    if i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                    row.append(field); field = ""
                    if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                    row = []
                case "\n":
                    row.append(field); field = ""
                    if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                    row = []
                default:
                    field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
        }
        return rows
    }

    private static func deduplicate(_ entries: [VaultEntry]) -> [VaultEntry] {
        var seen = Set<String>()
        var out: [VaultEntry] = []
        for entry in entries {
            let key = "\(entry.domain)|\(entry.title.lowercased())|\(entry.username.lowercased())"
            if seen.insert(key).inserted { out.append(entry) }
        }
        return out
    }
}

/// 键盘密码面板的本地匹配：域名前缀 > 标题前缀 > 子串命中。
enum VaultSearch {
    static func filter(_ entries: [VaultEntry], query: String, limit: Int = 20) -> [VaultEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return Array(entries.prefix(limit)) }
        var ranked: [(score: Int, entry: VaultEntry)] = []
        for entry in entries {
            let d = entry.domain.lowercased()
            let t = entry.title.lowercased()
            let u = entry.username.lowercased()
            let score: Int
            if d.hasPrefix(q) { score = 4 }
            else if t.hasPrefix(q) { score = 3 }
            else if d.contains(q) || t.contains(q) { score = 2 }
            else if u.contains(q) { score = 1 }
            else { continue }
            ranked.append((score, entry))
        }
        ranked.sort { $0.score != $1.score ? $0.score > $1.score : $0.entry.title < $1.entry.title }
        return Array(ranked.prefix(limit).map(\.entry))
    }
}

/// 宿主 → 键盘的授权信封：经系统剪贴板明文传递（用户点按钮触发，物理就近信道），
/// TTL 上限 300 秒；键盘侧解析前先校验 TTL 与有效期，防止陈旧授权被复用。
struct VaultGrantEnvelope: Codable {
    static let kind = "vault-grant"
    static let maxTTL: TimeInterval = 300
    var kind: String
    var entries: [VaultEntry]
    var issuedAt: TimeInterval
    var expiresAt: TimeInterval

    init(entries: [VaultEntry], now: TimeInterval = Date().timeIntervalSince1970, ttl: TimeInterval = VaultGrant.defaultTTL) {
        self.kind = VaultGrantEnvelope.kind
        self.entries = entries
        self.issuedAt = now
        self.expiresAt = now + max(15, min(VaultGrantEnvelope.maxTTL, ttl))
    }

    func validate(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        expiresAt > now && issuedAt <= expiresAt
    }
}

/// 宿主 → 键盘的授权读写：走系统剪贴板明文（用户点按钮触发，物理就近信道），
/// TTL 上限 300 秒；键盘侧解析前先校验 TTL 与有效期，防止陈旧授权被复用。
/// 仅 iOS 目标编译（macOS 的 canImport(UIKit) 也为真，必须显式按平台排除——
/// test-logic 纯逻辑回归在 macOS SDK 下编译，不需要剪贴板）。
#if os(iOS)
enum VaultGrantBox {
    static func copyGrant(_ envelope: VaultGrantEnvelope) throws {
        guard let data = try? JSONEncoder().encode(envelope) else {
            throw VaultError.keyDerivationFailed
        }
        let expiry = Date(timeIntervalSince1970: max(Date().timeIntervalSince1970 + 15, envelope.expiresAt))
        UIPasteboard.general.setItems(
            [[Self.pasteboardType: data]],
            options: [.localOnly: true, .expirationDate: expiry]
        )
    }

    static func readGrant(now: TimeInterval = Date().timeIntervalSince1970) -> Result<VaultGrant, VaultError> {
        guard let data = UIPasteboard.general.data(forPasteboardType: pasteboardType) else {
            return .failure(.emptyImport)
        }
        guard let envelope = try? JSONDecoder().decode(VaultGrantEnvelope.self, from: data),
              envelope.kind == VaultGrantEnvelope.kind, envelope.validate(now: now) else {
            return .failure(.wrongPassphraseOrCorrupted)
        }
        let remaining = envelope.expiresAt - now
        guard remaining > 0 else { return .failure(.wrongPassphraseOrCorrupted) }
        // 读取后立刻清空剪贴板里的授权载荷，防止二次泄露。
        UIPasteboard.general.items = []
        var grant = VaultGrant(entries: envelope.entries, now: now, ttl: remaining)
        grant.expiresAt = envelope.expiresAt
        return .success(grant)
    }

    static let pasteboardType = "dev.liana.keyboard.vaultgrant"
}
#endif
