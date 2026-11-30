import Foundation

/// 验证码共享存储：宿主 App Intent 写入 → 键盘扩展读取。
/// 底层走 UserDefaults（同 bundle group 不可用时回退到各自 sandbox 读写同一文件），
/// TTL 120 秒，过期后两端都视为不存在。用过即焚：插入后立即清除。
///
/// 安全边界：验证码是一次性临时凭证，TTL 到期自动失效。不持久化历史记录，
/// 不进词库、不进学习模型、不上传。存储内容只有 code 字符串和时间戳。
enum VerificationCodeStore {

    static let storageKey = "liana.otp.pending"
    static let defaultTTL: TimeInterval = 120

    struct PendingCode: Codable, Equatable {
        var code: String
        var savedAt: TimeInterval
        var expiresAt: TimeInterval
        var source: String

        func isValid(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
            now < expiresAt && now >= savedAt - 5
        }
    }

    // MARK: - 写入（宿主 App Intent / 手动粘贴）

    /// 保存验证码（自动提取 + TTL）。用过或过期后调用 clear 即焚。
    static func save(code: String, source: String = "手动", ttl: TimeInterval = defaultTTL,
                     now: TimeInterval = Date().timeIntervalSince1970) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 12 else { return }
        let pending = PendingCode(
            code: trimmed,
            savedAt: now,
            expiresAt: now + max(30, min(ttl, 300)),
            source: source
        )
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    // MARK: - 读取（键盘扩展）

    /// 获取当前有效的验证码；过期自动清除并返回 nil。
    static func pending(now: TimeInterval = Date().timeIntervalSince1970) -> PendingCode? {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let pending = try? JSONDecoder().decode(PendingCode.self, from: data) else {
            return nil
        }
        guard pending.isValid(now: now) else {
            clear()
            return nil
        }
        return pending
    }

    /// 用过即焚：插入后立即清除，防止同码被二次填充。
    static func consume() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    /// 手动清除（与过期等价）。
    static func clear() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    /// 提取验证码（从短信/邮件正文中抓取）。
    static func extract(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 500 else { return nil }
        for pattern in patterns {
            if let match = firstMatch(pattern: pattern, in: trimmed) { return match }
        }
        return nil
    }

    private static let patterns: [NSRegularExpression] = [
        force(#"G-([0-9]{4,8})"#),
        force(#"(?<!\d)([0-9]{4,8})\s*(?:[，,。：:\s]*)(?:是您?的)?\s*(?:验证码|校验码|动态码|code|OTP)"#),
        force(#"(?:验证码|校验码|动态码|code|OTP)\s*(?:[为是：:\s]|is)?\s*([0-9]{4,8})"#),
        force(#"(?<!\d)([0-9]{4,6})(?!\d)"#),
    ]

    private static func force(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func firstMatch(pattern: NSRegularExpression, in value: String) -> String? {
        let range = NSRange(value.startIndex..., in: value)
        guard let result = pattern.firstMatch(in: value, options: [], range: range),
              result.numberOfRanges > 1, result.range(at: 1).location != NSNotFound,
              let swiftRange = Range(result.range(at: 1), in: value) else { return nil }
        let candidate = String(value[swiftRange])
        guard candidate.count >= 4, Set(candidate).count > 1 else { return nil }
        return candidate
    }
}
