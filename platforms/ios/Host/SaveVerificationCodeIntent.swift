import Foundation
import AppIntents

/// 快捷指令入口：自动化「收到验证码短信/邮件时」触发，
/// Shortcuts 提取到验证码文本后调此 Intent 存入共享存储。
/// 键盘扩展检测到有效验证码后浮出芯片，一键插入。
///
/// AppIntents 全套 API 都是 iOS 16+，宿主部署目标是 15.0——必须标注可用性才能编译；
/// 系统只在 16+ 上注册发现它，iOS 15 上宿主功能不受影响（键盘芯片走剪贴板授权通道）。
@available(iOS 16.0, *)
struct SaveVerificationCodeIntent: AppIntent {
    static let title: LocalizedStringResource = "保存验证码到松萝键盘"
    static let description = IntentDescription(
        "配合快捷指令自动化使用：收到含验证码的信息时自动提取并保存，松萝键盘会浮出一键插入芯片（120 秒内有效）。"
    )

    /// Shortcuts 传入的验证码或含验证码的原始文字。
    @Parameter(title: "验证码或含验证码的文字", default: "")
    var codeOrText: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        // 先尝试直接提取
        if let code = VerificationCodeStore.extract(from: codeOrText) {
            VerificationCodeStore.save(code: code, source: "快捷指令")
            return .result(value: code)
        }
        // 兜底：直接当作验证码存（用户可能手动截取了纯数字）
        let trimmed = codeOrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.count <= 8,
              trimmed.allSatisfy({ $0.isNumber }) else {
            throw VaultError.unsupportedFormat
        }
        VerificationCodeStore.save(code: trimmed, source: "快捷指令")
        return .result(value: trimmed)
    }
}

/// 宿主 App 内引导页数据：快捷指令自动化设置步骤。
enum VerificationCodeSetup {
    static let automationSteps: [(step: String, detail: String)] = [
        ("打开快捷指令 App", "自动化 → 新建个人自动化"),
        ("选择触发条件", "「信息」→ 收到包含「验证码」的信息时；或「App」→ 打开邮件 App"),
        ("添加操作", "获取文本 → 使用正则提取（[0-9]{4,8}）→ 调用「保存验证码到松萝键盘」"),
        ("启用自动化", "关闭「运行前询问」，设为在后台运行"),
    ]

    static let storageKey = "liana.otp.automation.setup"

    static var setupCompleted: Bool {
        get { UserDefaults.standard.bool(forKey: storageKey) }
        set { UserDefaults.standard.set(newValue, forKey: storageKey) }
    }
}
