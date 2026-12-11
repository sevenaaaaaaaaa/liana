import Foundation

/// 验证码提取的纯逻辑回归：关键词邻接、G- 前缀、手机号/订单号不误报。
@main
struct VerificationCodeTests {
    static func main() {
        // 关键词在前/在后
        precondition(VerificationCodeExtractor.extract(from: "您的验证码是483920，5分钟内有效") == "483920", "关键词在前应命中")
        precondition(VerificationCodeExtractor.extract(from: "483920 是您的验证码") == "483920", "关键词在后应命中")
        precondition(VerificationCodeExtractor.extract(from: "code: 998877") == "998877", "英文 code 关键词应命中")
        precondition(VerificationCodeExtractor.extract(from: "您的动态码为 771234，请勿泄露") == "771234", "动态码关键词应命中")

        // Google 风格
        precondition(VerificationCodeExtractor.extract(from: "G-123456 is your Google verification code") == "123456", "G- 前缀应命中")

        // 兜底：独立 4-6 位数字组
        precondition(VerificationCodeExtractor.extract(from: "Use 1234 to login") == "1234", "独立数字组应命中")

        // 不可信输入不误报
        precondition(VerificationCodeExtractor.extract(from: "订单号1234567890已发货") == nil, "长订单号不应命中")
        precondition(VerificationCodeExtractor.extract(from: "13812345678") == nil, "手机号不应命中")
        precondition(VerificationCodeExtractor.extract(from: "验证码 000000") == nil, "全重复数字不可信")
        precondition(VerificationCodeExtractor.extract(from: "尾号 0000，本次动态码 592814") == "592814", "前段全重复数字不应遮挡后段真实验证码")
        precondition(VerificationCodeExtractor.extract(from: "") == nil, "空文本不命中")

        print("验证码提取：关键词邻接 / G- 前缀 / 独立数字组 / 手机号订单号不误报 全部通过")
    }
}
