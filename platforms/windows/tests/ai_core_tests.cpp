// Liana Windows 本地 AI 核心逻辑 + 真实 Rust liana-ai FFI 跨平台单元测试
#include <iostream>
#include <string>
#include <vector>

#include "ai_core.h"
#include "config.h"
#include "liana.h"

namespace {

int g_passed = 0;
int g_failed = 0;

#define EXPECT(cond)                                                                         \
    do {                                                                                     \
        if (cond) {                                                                          \
            ++g_passed;                                                                      \
        } else {                                                                             \
            ++g_failed;                                                                      \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " -> " << #cond << "\n"; \
        }                                                                                    \
    } while (0)

std::string TakeStr(char* p) {
    if (!p) return {};
    std::string s(p);
    liana_free_string(p);
    return s;
}

void TestRustAiCatalogAndRecommendations() {
    const std::string cat_json = TakeStr(liana_ai_catalog_json());
    EXPECT(!cat_json.empty());
    const auto models = liana::ParseAiCatalogJson(cat_json);
    EXPECT(models.size() >= 6);

    bool has_assist = false;
    bool has_speech = false;
    bool has_translate = false;
    for (const auto& m : models) {
        EXPECT(!m.id.empty() && !m.file.empty() && !m.url.empty() && m.sha256.size() == 64);
        if (m.Supports("assist")) has_assist = true;
        if (m.Supports("speech")) has_speech = true;
        if (m.Supports("translate")) has_translate = true;
    }
    EXPECT(has_assist && has_speech && has_translate);

    const std::string rec_json = TakeStr(liana_ai_recommend_json(16384));
    const auto recs = liana::ParseAiRecommendJson(rec_json);
    EXPECT(recs.size() == 3);
    for (const auto& r : recs) {
        EXPECT(!r.kind.empty() && !r.model_id.empty());
    }
}

void TestLoopbackSecurityGuard() {
    EXPECT(liana::IsLocalLoopbackUrl("http://127.0.0.1:18731"));
    EXPECT(liana::IsLocalLoopbackUrl("http://localhost:8080/v1"));
    EXPECT(liana::IsLocalLoopbackUrl("http://[::1]:18731"));
    // ADR-0004：绝不允许云端地址通过本机推理守卫
    EXPECT(!liana::IsLocalLoopbackUrl("https://api.openai.com/v1"));
    EXPECT(!liana::IsLocalLoopbackUrl("http://192.168.1.10:8080"));
    EXPECT(!liana::IsLocalLoopbackUrl("ftp://127.0.0.1:21"));
}

void TestLlmJsonBuildAndParse() {
    const std::string req = liana::BuildTranslateRequest("你好\"世界\"\n测试", "en", 96);
    EXPECT(req.find("\\\"世界\\\"") != std::string::npos);
    EXPECT(req.find("English") != std::string::npos);

    const std::string resp = R"({"id":"cmpl-1","choices":[{"index":0,"message":{"role":"assistant","content":"  Hello \"World\"!\n"}}]})";
    EXPECT(liana::ParseChatCompletionContent(resp) == "Hello \"World\"!");
}

void TestSentenceRerankPolicy() {
    // 少于 6 字或少于 2 条候选不触发
    EXPECT(!liana::SentenceRerankPolicy::ShouldTrigger({"今天天气", "今天天起"}));
    EXPECT(!liana::SentenceRerankPolicy::ShouldTrigger({"今天天气真的非常好"}));
    EXPECT(liana::SentenceRerankPolicy::ShouldTrigger({"今天天气真的非常好", "今天天起真的非常好"}));

    // margin 不足 3.0 不换（宁少勿错）
    const auto d1 = liana::SentenceRerankPolicy::Decide({-15.0, -13.0});
    EXPECT(!d1.should_swap && d1.best_index == 1);

    // 明显更通顺（gain >= 3.0）才换首位
    const auto d2 = liana::SentenceRerankPolicy::Decide({-18.5, -14.2, -16.0});
    EXPECT(d2.should_swap && d2.best_index == 1 && d2.gain >= 4.0);
}

void TestDevDictationExactMacParity() {
    liana::DevDictationState st;
    // 驼峰命名 + 符号词
    EXPECT(liana::DevDictation::Process("驼峰 get user name 左括号 右括号 分号", st) == "getUserName();");
    // 状态跨句保持
    EXPECT(liana::DevDictation::Process("set active flag", st) == "setActiveFlag");
    // 下划线与常量模式
    EXPECT(liana::DevDictation::Process("下划线模式 max retry count 等于 3", st) == "max_retry_count=3");
    EXPECT(liana::DevDictation::Process("常量模式 api base url 箭头 string", st) == "API_BASE_URL->STRING");
    // 还原普通模式 + 首字母大写
    EXPECT(liana::DevDictation::Process("普通模式 大写 liana 点 井号", st) == "Liana.#");
    // 中文正文里的「点」不是独立 token，不被误替换
    EXPECT(liana::DevDictation::Process("有一点问题 问号", st) == "有一点问题?");
}

void TestVoicePunctuationAndAiConfig() {
    EXPECT(liana::ApplyVoicePunctuation("今天很开心", 0) == "今天很开心");
    EXPECT(liana::ApplyVoicePunctuation("今天很开心", 1) == "今天很开心。");
    EXPECT(liana::ApplyVoicePunctuation("真的吗", 4) == "真的吗？");

    liana::LianaConfig cfg;
    cfg.ai_rerank_enabled = false;
    cfg.ai_server_url = "http://127.0.0.1:19999";
    cfg.ai_assist_model = "qwen2.5-0.5b-instruct-q8_0.gguf";
    cfg.ai_speech_model = "ggml-base.bin";
    cfg.voice_code_mode = true;
    cfg.voice_interpret_lang = "ja";
    const auto parsed = liana::ParseConfigIni(liana::SerializeConfigIni(cfg));
    EXPECT(!parsed.ai_rerank_enabled);
    EXPECT(parsed.ai_server_url == "http://127.0.0.1:19999");
    EXPECT(parsed.ai_assist_model == "qwen2.5-0.5b-instruct-q8_0.gguf");
    EXPECT(parsed.ai_speech_model == "ggml-base.bin");
    EXPECT(parsed.voice_code_mode);
    EXPECT(parsed.voice_interpret_lang == "ja");
}

}  // namespace

int main() {
    TestRustAiCatalogAndRecommendations();
    TestLoopbackSecurityGuard();
    TestLlmJsonBuildAndParse();
    TestSentenceRerankPolicy();
    TestDevDictationExactMacParity();
    TestVoicePunctuationAndAiConfig();

    std::cout << "Windows AI Core tests: passed=" << g_passed << " failed=" << g_failed << "\n";
    return g_failed == 0 ? 0 : 1;
}
