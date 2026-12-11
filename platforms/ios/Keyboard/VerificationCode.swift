import Foundation

/// 验证码提取：从粘贴/接收的文字里抓出一次性验证码。
///
/// 场景：短信/邮件里的验证码复制到剪贴板，或经跨设备从 Mac 传过来——
/// 剪贴面板检测到验证码就置顶一键插入，省掉来回切换。
///
/// iOS 边界：键盘扩展读不到系统通知与短信收件箱（无 API），
/// 「收到即提取」要走宿主 App 的快捷指令自动化（见 ops/ 快捷入口能力规划）。
enum VerificationCodeExtractor {

    /// 提取一个验证码；没有可信匹配返回 nil。
    /// 优先级：G-123456（Google）> 关键词邻接（验证码/code/OTP）> 独立数字组。
    /// 手机号（11 位）、订单号（≥9 位长数字串）不会命中。
    static func extract(from text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 500 else { return nil }
        for pattern in patterns {
            if let match = firstMatch(pattern: pattern, in: value) { return match }
        }
        return nil
    }

    private static let patterns: [NSRegularExpression] = [
        // Google 风格：G-123456
        #"G-([0-9]{4,8})"#,
        // 关键词在后：483920 是您的验证码 / 123456, code
        #"(?<!\d)([0-9]{4,8})\s*(?:[，,。：:\s]*)(?:是您?的)?\s*(?:验证码|校验码|动态码|code|OTP)"#,
        // 关键词在前：验证码 483920 / code: 123456 / OTP：998877
        #"(?:验证码|校验码|动态码|code|OTP)\s*(?:[为是：:\s]|is)?\s*([0-9]{4,8})"#,
        // 兜底：独立 4-6 位数字组（前后不贴数字；7-8 位只认关键词邻接，避免撞订单号）
        #"(?<!\d)([0-9]{4,6})(?!\d)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static func firstMatch(pattern: NSRegularExpression, in value: String) -> String? {
        let range = NSRange(value.startIndex..., in: value)
        for result in pattern.matches(in: value, options: [], range: range) {
            guard result.numberOfRanges > 1, result.range(at: 1).location != NSNotFound,
                  let swiftRange = Range(result.range(at: 1), in: value) else { continue }
            let candidate = String(value[swiftRange])
            // 长数字串（手机号/订单号）与全重复串（0000/111111）不可信，跳过继续找后续匹配
            if candidate.count >= 4, Set(candidate).count > 1 { return candidate }
        }
        return nil
    }
}
