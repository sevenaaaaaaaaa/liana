import Foundation

/// 回复建议（多语言 P2）：剪贴面板里根据上下文文字生成 2-3 条不同语气的回复候选。
/// 复用 0.36 翻译管线（本地词表立即出 + 云端 LLM 异步润色），隐私边界不变：
/// 只在用户开启云端且有 Key 时才联网；本地回退用模板拼装，不联网也能出建议。
enum ReplySuggestions {

    /// 回复语气选项。
    enum Tone: String, CaseIterable {
        case friendly = "友好"
        case formal = "正式"
        case concise = "简洁"

        var systemHint: String {
            switch self {
            case .friendly: return "friendly and warm"
            case .formal: return "formal and professional"
            case .concise: return "short and to the point"
            }
        }
    }

    /// 本地模板回退：关键词命中常见场景时给出回复建议（零联网）。
    static func localSuggestions(for context: String) -> [(tone: String, text: String)] {
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out: [(String, String)] = []
        if trimmed.contains("谢谢") || trimmed.contains("感谢") {
            out.append(("友好", "不客气！"))
            out.append(("正式", "不用谢，这是我应该做的。"))
        } else if trimmed.contains("对不起") || trimmed.contains("抱歉") {
            out.append(("友好", "没关系～"))
            out.append(("正式", "可以理解，不必在意。"))
        } else if trimmed.contains("在吗") || trimmed.contains("有空") {
            out.append(("友好", "在的，怎么了？"))
            out.append(("简洁", "在，说吧。"))
        } else if trimmed.contains("周末") || trimmed.contains("下班") {
            out.append(("友好", "好呀，到时候见！"))
            out.append(("简洁", "好的。"))
        }
        return out
    }

    /// LLM 请求体：结合上下文生成多条回复。
    static func requestBody(context: String, tone: String, model: String) -> Data? {
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 500 else { return nil }
        let system = "You are helping someone reply to a message. Generate exactly 2-3 reply options in the same language as the original message. Label each with a tone tag. Output only the replies, one per line, no explanations."
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.7,
            "max_tokens": 200,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": "Message to reply to:\n\(trimmed)\n\nPreferred tone: \(tone)"],
            ],
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }
}
