// Liana Windows 本地 AI 增强纯 C++17 核心实现（零 Win32 依赖）
#include "ai_core.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <map>
#include <sstream>

namespace liana {

namespace {

std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
    size_t b = s.size();
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
    return s.substr(a, b - a);
}

std::string ToLowerAscii(const std::string& s) {
    std::string out = s;
    for (char& c : out) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return out;
}

std::string ToUpperAscii(const std::string& s) {
    std::string out = s;
    for (char& c : out) {
        if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
    }
    return out;
}

size_t CountUtf8Chars(const std::string& s) {
    size_t n = 0;
    for (unsigned char c : s) {
        if ((c & 0xC0u) != 0x80u) ++n;
    }
    return n;
}

bool ExtractJsonString(const std::string& obj, const std::string& key, std::string* out) {
    if (!out) return false;
    const std::string pat = "\"" + key + "\"";
    size_t pos = obj.find(pat);
    while (pos != std::string::npos) {
        size_t cur = pos + pat.size();
        while (cur < obj.size() && (obj[cur] == ' ' || obj[cur] == '\t' || obj[cur] == '\n' || obj[cur] == '\r')) ++cur;
        if (cur >= obj.size() || obj[cur] != ':') {
            pos = obj.find(pat, cur);
            continue;
        }
        ++cur;
        while (cur < obj.size() && (obj[cur] == ' ' || obj[cur] == '\t' || obj[cur] == '\n' || obj[cur] == '\r')) ++cur;
        if (cur >= obj.size() || obj[cur] != '"') return false;
        ++cur;
        std::string val;
        while (cur < obj.size()) {
            char c = obj[cur++];
            if (c == '\\' && cur < obj.size()) {
                char e = obj[cur++];
                if (e == '"') val.push_back('"');
                else if (e == '\\') val.push_back('\\');
                else if (e == '/') val.push_back('/');
                else if (e == 'n') val.push_back('\n');
                else if (e == 'r') val.push_back('\r');
                else if (e == 't') val.push_back('\t');
                else val.push_back(e);
            } else if (c == '"') {
                *out = std::move(val);
                return true;
            } else {
                val.push_back(c);
            }
        }
        return false;
    }
    return false;
}

bool ExtractJsonUint64(const std::string& obj, const std::string& key, uint64_t* out) {
    if (!out) return false;
    const std::string pat = "\"" + key + "\"";
    const size_t pos = obj.find(pat);
    if (pos == std::string::npos) return false;
    size_t cur = pos + pat.size();
    while (cur < obj.size() && obj[cur] != ':') ++cur;
    if (cur >= obj.size()) return false;
    ++cur;
    while (cur < obj.size() && (obj[cur] == ' ' || obj[cur] == '\t')) ++cur;
    unsigned long long v = 0;
    if (std::sscanf(obj.c_str() + cur, "%llu", &v) == 1) {
        *out = static_cast<uint64_t>(v);
        return true;
    }
    return false;
}

std::vector<std::string> ExtractJsonStringArray(const std::string& obj, const std::string& key) {
    std::vector<std::string> res;
    const std::string pat = "\"" + key + "\"";
    const size_t pos = obj.find(pat);
    if (pos == std::string::npos) return res;
    size_t cur = obj.find('[', pos + pat.size());
    if (cur == std::string::npos) return res;
    ++cur;
    while (cur < obj.size() && obj[cur] != ']') {
        if (obj[cur] == '"') {
            ++cur;
            std::string val;
            while (cur < obj.size() && obj[cur] != '"') {
                if (obj[cur] == '\\' && cur + 1 < obj.size()) ++cur;
                val.push_back(obj[cur++]);
            }
            if (cur < obj.size() && obj[cur] == '"') ++cur;
            res.push_back(std::move(val));
        } else {
            ++cur;
        }
    }
    return res;
}

// 拆出 JSON 数组中的每个顶层 `{...}` 对象
std::vector<std::string> SplitJsonObjectsInArray(const std::string& json, size_t start_pos = 0) {
    std::vector<std::string> objs;
    bool in_str = false;
    int depth = 0;
    size_t obj_start = std::string::npos;
    for (size_t i = start_pos; i < json.size(); ++i) {
        char c = json[i];
        if (in_str) {
            if (c == '\\') { ++i; continue; }
            if (c == '"') in_str = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '{') {
            if (depth == 0) obj_start = i;
            ++depth;
        } else if (c == '}') {
            if (depth > 0) --depth;
            if (depth == 0 && obj_start != std::string::npos) {
                objs.push_back(json.substr(obj_start, i - obj_start + 1));
                obj_start = std::string::npos;
            }
        }
    }
    return objs;
}

bool IsAsciiAlphaWord(const std::string& t) {
    if (t.empty()) return false;
    for (unsigned char c : t) {
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))) return false;
    }
    return true;
}

std::string CapitalizeFirst(const std::string& w) {
    if (w.empty()) return w;
    std::string out = w;
    if (out[0] >= 'a' && out[0] <= 'z') out[0] = static_cast<char>(out[0] - 'a' + 'A');
    return out;
}

}  // namespace

// ---- 1. AI Catalog & Recommend ----

bool AiModelSpec::Supports(const std::string& kind) const {
    return std::find(kinds.begin(), kinds.end(), kind) != kinds.end();
}

std::vector<AiModelSpec> ParseAiCatalogJson(const std::string& json) {
    std::vector<AiModelSpec> out;
    for (const auto& obj : SplitJsonObjectsInArray(json, 0)) {
        AiModelSpec m;
        if (!ExtractJsonString(obj, "id", &m.id) || m.id.empty()) continue;
        ExtractJsonString(obj, "name", &m.name);
        m.kinds = ExtractJsonStringArray(obj, "kinds");
        ExtractJsonString(obj, "params", &m.params);
        ExtractJsonString(obj, "quant", &m.quant);
        ExtractJsonString(obj, "file", &m.file);
        ExtractJsonString(obj, "url", &m.url);
        ExtractJsonUint64(obj, "sizeBytes", &m.size_bytes);
        ExtractJsonString(obj, "sha256", &m.sha256);
        uint64_t ram = 0;
        if (ExtractJsonUint64(obj, "ramMb", &ram)) m.ram_mb = static_cast<uint32_t>(ram);
        ExtractJsonString(obj, "license", &m.license);
        ExtractJsonString(obj, "note", &m.note);
        out.push_back(std::move(m));
    }
    return out;
}

std::vector<AiRecommendation> ParseAiRecommendJson(const std::string& json) {
    std::vector<AiRecommendation> out;
    const size_t arr = json.find("\"recommendations\"");
    if (arr == std::string::npos) return out;
    const size_t lb = json.find('[', arr);
    if (lb == std::string::npos) return out;
    for (const auto& obj : SplitJsonObjectsInArray(json, lb)) {
        AiRecommendation r;
        if (!ExtractJsonString(obj, "kind", &r.kind)) continue;
        ExtractJsonString(obj, "modelId", &r.model_id);
        uint64_t ram = 0;
        if (ExtractJsonUint64(obj, "ramMb", &ram)) r.ram_mb = static_cast<uint32_t>(ram);
        ExtractJsonString(obj, "level", &r.level);
        ExtractJsonString(obj, "levelLabel", &r.level_label);
        out.push_back(std::move(r));
    }
    return out;
}

// ---- 2. HTTP URL & Loopback Guard ----

ParsedHttpUrl ParseHttpUrl(const std::string& url) {
    ParsedHttpUrl res;
    std::string s = Trim(url);
    std::string low = ToLowerAscii(s);
    size_t pos = 0;
    if (low.rfind("http://", 0) == 0) {
        res.is_https = false;
        pos = 7;
        res.port = 80;
    } else if (low.rfind("https://", 0) == 0) {
        res.is_https = true;
        pos = 8;
        res.port = 443;
    } else {
        return res;
    }

    size_t slash = s.find('/', pos);
    std::string authority = (slash == std::string::npos) ? s.substr(pos) : s.substr(pos, slash - pos);
    res.path = (slash == std::string::npos) ? "/" : s.substr(slash);
    if (authority.empty()) return res;

    if (authority.front() == '[') {
        const size_t rb = authority.find(']');
        if (rb == std::string::npos) return res;
        res.host = ToLowerAscii(authority.substr(1, rb - 1));
        if (rb + 1 < authority.size() && authority[rb + 1] == ':') {
            int p = 0;
            if (std::sscanf(authority.c_str() + rb + 2, "%d", &p) != 1 || p <= 0 || p > 65535) return res;
            res.port = static_cast<uint16_t>(p);
        }
    } else {
        const size_t colon = authority.rfind(':');
        if (colon != std::string::npos) {
            res.host = ToLowerAscii(authority.substr(0, colon));
            int p = 0;
            if (std::sscanf(authority.c_str() + colon + 1, "%d", &p) != 1 || p <= 0 || p > 65535) return res;
            res.port = static_cast<uint16_t>(p);
        } else {
            res.host = ToLowerAscii(authority);
        }
    }
    if (res.host.empty()) return res;

    res.is_loopback = (res.host == "127.0.0.1" || res.host == "localhost" || res.host == "::1");
    res.valid = true;
    return res;
}

bool IsLocalLoopbackUrl(const std::string& url) {
    const auto p = ParseHttpUrl(url);
    return p.valid && p.is_loopback;
}

// ---- 3. llama-server JSON 编解码 ----

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20u) {
                    char buf[8]{};
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

std::string BuildChatCompletionRequest(const std::string& system_prompt,
                                       const std::string& user_prompt,
                                       int max_tokens,
                                       double temperature) {
    std::ostringstream oss;
    oss << "{\"messages\":["
        << "{\"role\":\"system\",\"content\":\"" << JsonEscape(system_prompt) << "\"},"
        << "{\"role\":\"user\",\"content\":\"" << JsonEscape(user_prompt) << "\"}"
        << "],\"max_tokens\":" << (std::max)(16, max_tokens)
        << ",\"temperature\":" << temperature << ",\"stream\":false}";
    return oss.str();
}

std::string BuildTranslateRequest(const std::string& source_text,
                                  const std::string& target_lang,
                                  int max_tokens) {
    std::string lang_label = "English";
    if (target_lang == "ja") lang_label = "Japanese";
    else if (target_lang == "ko") lang_label = "Korean";
    else if (target_lang == "fr") lang_label = "French";
    else if (target_lang == "de") lang_label = "German";
    else if (target_lang == "es") lang_label = "Spanish";
    else if (target_lang == "ru") lang_label = "Russian";

    const std::string sys =
        "You are a concise offline translator. Translate the user text into natural " +
        lang_label + ". Output ONLY the translation without explanations or quotes.";
    return BuildChatCompletionRequest(sys, source_text, max_tokens, 0.1);
}

std::string ParseChatCompletionContent(const std::string& response_json) {
    const size_t choices = response_json.find("\"choices\"");
    const std::string slice = (choices != std::string::npos) ? response_json.substr(choices) : response_json;
    std::string content;
    if (ExtractJsonString(slice, "content", &content)) {
        return Trim(content);
    }
    return {};
}

// ---- 4. SentenceRerankPolicy ----

bool SentenceRerankPolicy::ShouldTrigger(const std::vector<std::string>& candidates) {
    if (candidates.size() < 2) return false;
    return CountUtf8Chars(candidates[0]) >= kMinChars;
}

RerankDecision SentenceRerankPolicy::Decide(const std::vector<double>& log_probs, double margin) {
    RerankDecision d;
    if (log_probs.size() < 2) return d;
    int best = 0;
    for (size_t i = 1; i < log_probs.size(); ++i) {
        if (log_probs[i] > log_probs[static_cast<size_t>(best)]) {
            best = static_cast<int>(i);
        }
    }
    d.best_index = best;
    d.gain = log_probs[static_cast<size_t>(best)] - log_probs[0];
    d.should_swap = (best != 0 && d.gain >= margin);
    return d;
}

// ---- 5. DevDictation（代码模式口述） ----

std::string DevDictation::Process(const std::string& text_utf8, DevDictationState& state) {
    static const std::map<std::string, std::string> kSymbols = {
        {"点", "."}, {"句号", "."}, {"点号", "."},
        {"逗号", ","}, {"顿号", ","},
        {"冒号", ":"}, {"分号", ";"},
        {"等于", "="}, {"等于等于", "=="}, {"三等于", "==="},
        {"大于", ">"}, {"小于", "<"}, {"大于等于", ">="}, {"小于等于", "<="}, {"不等于", "!="},
        {"箭头", "->"}, {"下划线", "_"}, {"连字符", "-"}, {"横杠", "-"},
        {"斜杠", "/"}, {"反斜杠", "\\"}, {"井号", "#"}, {"星号", "*"},
        {"加号", "+"}, {"百分号", "%"}, {"美元", "$"}, {"艾特", "@"},
        {"感叹号", "!"}, {"问号", "?"},
        {"左括号", "("}, {"开括号", "("}, {"右括号", ")"}, {"闭括号", ")"},
        {"左花括号", "{"}, {"右花括号", "}"}, {"大括号", "{}"},
        {"左方括号", "["}, {"右方括号", "]"}, {"中括号", "[]"},
        {"双引号", "\""}, {"单引号", "'"}, {"空格", " "},
    };

    std::vector<std::string> out;
    std::vector<std::string> latin_run;
    bool capitalize_next = false;

    auto apply_case = [&](const std::string& w) -> std::string {
        if (capitalize_next) {
            capitalize_next = false;
            return CapitalizeFirst(w);
        }
        return w;
    };

    auto flush_run = [&]() {
        if (latin_run.empty()) return;
        std::string joined;
        switch (state.naming) {
            case DevNamingMode::kCamel:
                for (size_t i = 0; i < latin_run.size(); ++i) {
                    const std::string low = ToLowerAscii(latin_run[i]);
                    joined += (i == 0) ? apply_case(low) : CapitalizeFirst(low);
                }
                break;
            case DevNamingMode::kSnake:
                for (size_t i = 0; i < latin_run.size(); ++i) {
                    if (i > 0) joined.push_back('_');
                    joined += apply_case(ToLowerAscii(latin_run[i]));
                }
                break;
            case DevNamingMode::kConstant:
                for (size_t i = 0; i < latin_run.size(); ++i) {
                    if (i > 0) joined.push_back('_');
                    joined += ToUpperAscii(latin_run[i]);
                }
                break;
            case DevNamingMode::kNone:
                for (size_t i = 0; i < latin_run.size(); ++i) {
                    if (i > 0) joined.push_back(' ');
                    joined += apply_case(latin_run[i]);
                }
                break;
        }
        latin_run.clear();
        out.push_back(std::move(joined));
    };

    // 按空格或换行切分 token（精确对齐 Swift split(whereSeparator: space | newline)）
    size_t pos = 0;
    while (pos < text_utf8.size()) {
        while (pos < text_utf8.size() && (text_utf8[pos] == ' ' || text_utf8[pos] == '\n' || text_utf8[pos] == '\r')) ++pos;
        if (pos >= text_utf8.size()) break;
        const size_t start = pos;
        while (pos < text_utf8.size() && text_utf8[pos] != ' ' && text_utf8[pos] != '\n' && text_utf8[pos] != '\r') ++pos;
        const std::string token = text_utf8.substr(start, pos - start);

        auto sym = kSymbols.find(token);
        if (sym != kSymbols.end()) {
            flush_run();
            out.push_back(sym->second);
            continue;
        }
        if (token == "驼峰" || token == "驼峰模式") {
            flush_run();
            state.naming = DevNamingMode::kCamel;
            continue;
        }
        if (token == "下划线模式" || token == "蛇形") {
            flush_run();
            state.naming = DevNamingMode::kSnake;
            continue;
        }
        if (token == "常量模式" || token == "全大写模式") {
            flush_run();
            state.naming = DevNamingMode::kConstant;
            continue;
        }
        if (token == "普通模式" || token == "取消命名") {
            flush_run();
            state.naming = DevNamingMode::kNone;
            continue;
        }
        if (token == "大写") {
            capitalize_next = true;
            continue;
        }
        if (IsAsciiAlphaWord(token)) {
            latin_run.push_back(apply_case(token));
            continue;
        }
        flush_run();
        out.push_back(token);
    }
    flush_run();

    std::string result;
    for (const auto& piece : out) result += piece;
    return result;
}

// ---- 6. 语音标点二次确认 ----

const std::vector<std::string>& VoicePunctuationLabels() {
    static const std::vector<std::string> kLabels = {"原样", "。", "，", "！", "？"};
    return kLabels;
}

std::string ApplyVoicePunctuation(const std::string& raw_text, int option_index) {
    const std::string t = Trim(raw_text);
    if (t.empty()) return {};
    const auto& labels = VoicePunctuationLabels();
    if (option_index <= 0 || option_index >= static_cast<int>(labels.size())) {
        return t;
    }
    return t + labels[static_cast<size_t>(option_index)];
}

}  // namespace liana
