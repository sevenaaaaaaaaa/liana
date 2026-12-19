// Liana Windows 本地 AI 增强纯 C++17 核心逻辑（零 Win32 依赖，可跨平台单测）
//
// 严格遵循 ADR-0004：零云 API、仅本机环回推理（127.0.0.1）、模型由用户显式下载并做 SHA-256 校验。
// 对标 macOS：
// - AIModelStore：解析 Rust liana_ai_catalog_json() / liana_ai_recommend_json()
// - SentenceRerank：长句停顿候选重排护栏（>=6 字、margin >= 3.0 才换首位）
// - TranslateClient：构造与解析本机 llama-server 翻译/同传/聊天 OpenAI 兼容 JSON
// - DevDictation：精确移植 macOS 代码模式口述（42 个中文符号词 + 驼峰/下划线/常量/大写状态机）
#ifndef LIANA_WINDOWS_AI_CORE_H
#define LIANA_WINDOWS_AI_CORE_H

#include <cstdint>
#include <string>
#include <vector>

namespace liana {

// ---- 1. Rust AI 模型目录与内存推荐解析 ----

struct AiModelSpec {
    std::string id;
    std::string name;
    std::vector<std::string> kinds;  // assist / speech / translate
    std::string params;
    std::string quant;
    std::string file;
    std::string url;
    uint64_t size_bytes = 0;
    std::string sha256;
    uint32_t ram_mb = 0;
    std::string license;
    std::string note;

    bool Supports(const std::string& kind) const;
};

struct AiRecommendation {
    std::string kind;
    std::string model_id;
    uint32_t ram_mb = 0;
    std::string level;
    std::string level_label;
};

std::vector<AiModelSpec> ParseAiCatalogJson(const std::string& json);
std::vector<AiRecommendation> ParseAiRecommendJson(const std::string& json);

// ---- 2. 本机环回安全校验（ADR-0004：拒绝非 127.0.0.1 / localhost 端点） ----

struct ParsedHttpUrl {
    bool valid = false;
    bool is_https = false;
    bool is_loopback = false;
    std::string host;
    uint16_t port = 0;
    std::string path;
};

ParsedHttpUrl ParseHttpUrl(const std::string& url);
bool IsLocalLoopbackUrl(const std::string& url);

// ---- 3. 本机 llama-server 协议编解码 ----

std::string JsonEscape(const std::string& s);
std::string BuildChatCompletionRequest(const std::string& system_prompt,
                                       const std::string& user_prompt,
                                       int max_tokens = 128,
                                       double temperature = 0.2);
std::string BuildTranslateRequest(const std::string& source_text,
                                  const std::string& target_lang,
                                  int max_tokens = 160);
std::string ParseChatCompletionContent(const std::string& response_json);

// ---- 4. 长句停顿重排决策器（对齐 macOS SentenceRerank.swift） ----

struct RerankDecision {
    bool should_swap = false;
    int best_index = 0;
    double gain = 0.0;
};

class SentenceRerankPolicy {
public:
    static constexpr size_t kMinChars = 6;
    static constexpr double kDefaultMargin = 3.0;

    static bool ShouldTrigger(const std::vector<std::string>& candidates);
    static RerankDecision Decide(const std::vector<double>& log_probs,
                                 double margin = kDefaultMargin);
};

// ---- 5. 代码模式口述（精确对齐 macOS DevDictation.swift） ----

enum class DevNamingMode {
    kNone,
    kCamel,
    kSnake,
    kConstant,
};

struct DevDictationState {
    DevNamingMode naming = DevNamingMode::kNone;
};

class DevDictation {
public:
    static std::string Process(const std::string& text_utf8, DevDictationState& state);
};

// ---- 6. 语音后处理与标点二次确认选项 ----

const std::vector<std::string>& VoicePunctuationLabels();
std::string ApplyVoicePunctuation(const std::string& raw_text, int option_index);

}  // namespace liana

#endif  // LIANA_WINDOWS_AI_CORE_H
