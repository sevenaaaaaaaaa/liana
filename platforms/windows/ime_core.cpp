// Liana Windows IME 核心逻辑实现
#include "ime_core.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>

namespace liana {

namespace {

std::string TakeLianaString(char* ptr) {
    if (!ptr) return {};
    std::string s(ptr);
    liana_free_string(ptr);
    return s;
}

// ---- 最小零依赖 JSON 递归下降解析器（完整支持 UTF-8 与 \uXXXX 代理对） ----

struct JsonValue {
    enum class Type { kNull, kBool, kInt, kString, kArray, kObject };
    Type type = Type::kNull;
    bool bool_val = false;
    int64_t int_val = 0;
    std::string str_val;
    std::vector<JsonValue> arr_val;
    std::vector<std::pair<std::string, JsonValue>> obj_val;

    const JsonValue* Find(const char* key) const {
        if (type != Type::kObject) return nullptr;
        for (const auto& kv : obj_val) {
            if (kv.first == key) return &kv.second;
        }
        return nullptr;
    }

    std::string AsString(const std::string& def = "") const {
        return type == Type::kString ? str_val : def;
    }

    int AsInt(int def = 0) const {
        return type == Type::kInt ? static_cast<int>(int_val) : def;
    }

    bool AsBool(bool def = false) const {
        return type == Type::kBool ? bool_val : def;
    }
};

void AppendUtf8(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
        out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
        out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

class JsonParser {
public:
    explicit JsonParser(const std::string& src) : s_(src) {}

    bool Parse(JsonValue* out) {
        SkipWs();
        if (!ParseValue(out)) return false;
        SkipWs();
        return pos_ == s_.size();
    }

private:
    void SkipWs() {
        while (pos_ < s_.size() &&
               (s_[pos_] == ' ' || s_[pos_] == '\t' || s_[pos_] == '\n' || s_[pos_] == '\r')) {
            ++pos_;
        }
    }

    bool ParseHex4(uint32_t* out) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t val = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = s_[pos_++];
            val <<= 4;
            if (c >= '0' && c <= '9') val |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') val |= static_cast<uint32_t>(10 + c - 'a');
            else if (c >= 'A' && c <= 'F') val |= static_cast<uint32_t>(10 + c - 'A');
            else return false;
        }
        *out = val;
        return true;
    }

    bool ParseString(std::string* out) {
        if (pos_ >= s_.size() || s_[pos_] != '"') return false;
        ++pos_;
        out->clear();
        while (pos_ < s_.size()) {
            const char c = s_[pos_++];
            if (c == '"') return true;
            if (c == '\\') {
                if (pos_ >= s_.size()) return false;
                const char esc = s_[pos_++];
                switch (esc) {
                    case '"': out->push_back('"'); break;
                    case '\\': out->push_back('\\'); break;
                    case '/': out->push_back('/'); break;
                    case 'b': out->push_back('\b'); break;
                    case 'f': out->push_back('\f'); break;
                    case 'n': out->push_back('\n'); break;
                    case 'r': out->push_back('\r'); break;
                    case 't': out->push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!ParseHex4(&cp)) return false;
                        // 处理 UTF-16 代理对（Emoji 等非 BMP 码点）
                        if (cp >= 0xD800 && cp <= 0xDBFF &&
                            pos_ + 6 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                            const size_t save = pos_;
                            pos_ += 2;
                            uint32_t low = 0;
                            if (ParseHex4(&low) && low >= 0xDC00 && low <= 0xDFFF) {
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                            } else {
                                pos_ = save;
                            }
                        }
                        AppendUtf8(*out, cp);
                        break;
                    }
                    default:
                        out->push_back(esc);
                        break;
                }
            } else {
                out->push_back(c);
            }
        }
        return false;
    }

    bool ParseNumber(JsonValue* out) {
        const size_t start = pos_;
        if (pos_ < s_.size() && s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) return false;
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        const std::string token = s_.substr(start, pos_ - start);
        out->type = JsonValue::Type::kInt;
        out->int_val = static_cast<int64_t>(std::strtoll(token.c_str(), nullptr, 10));
        return true;
    }

    bool ParseArray(JsonValue* out) {
        if (pos_ >= s_.size() || s_[pos_] != '[') return false;
        ++pos_;
        out->type = JsonValue::Type::kArray;
        out->arr_val.clear();
        SkipWs();
        if (pos_ < s_.size() && s_[pos_] == ']') {
            ++pos_;
            return true;
        }
        while (pos_ < s_.size()) {
            SkipWs();
            JsonValue elem;
            if (!ParseValue(&elem)) return false;
            out->arr_val.push_back(std::move(elem));
            SkipWs();
            if (pos_ < s_.size() && s_[pos_] == ',') {
                ++pos_;
                continue;
            }
            if (pos_ < s_.size() && s_[pos_] == ']') {
                ++pos_;
                return true;
            }
            return false;
        }
        return false;
    }

    bool ParseObject(JsonValue* out) {
        if (pos_ >= s_.size() || s_[pos_] != '{') return false;
        ++pos_;
        out->type = JsonValue::Type::kObject;
        out->obj_val.clear();
        SkipWs();
        if (pos_ < s_.size() && s_[pos_] == '}') {
            ++pos_;
            return true;
        }
        while (pos_ < s_.size()) {
            SkipWs();
            std::string key;
            if (!ParseString(&key)) return false;
            SkipWs();
            if (pos_ >= s_.size() || s_[pos_] != ':') return false;
            ++pos_;
            SkipWs();
            JsonValue val;
            if (!ParseValue(&val)) return false;
            out->obj_val.emplace_back(std::move(key), std::move(val));
            SkipWs();
            if (pos_ < s_.size() && s_[pos_] == ',') {
                ++pos_;
                continue;
            }
            if (pos_ < s_.size() && s_[pos_] == '}') {
                ++pos_;
                return true;
            }
            return false;
        }
        return false;
    }

    bool ParseValue(JsonValue* out) {
        SkipWs();
        if (pos_ >= s_.size()) return false;
        const char c = s_[pos_];
        if (c == '"') {
            out->type = JsonValue::Type::kString;
            return ParseString(&out->str_val);
        }
        if (c == '[') return ParseArray(out);
        if (c == '{') return ParseObject(out);
        if (c == 't' && s_.compare(pos_, 4, "true") == 0) {
            pos_ += 4;
            out->type = JsonValue::Type::kBool;
            out->bool_val = true;
            return true;
        }
        if (c == 'f' && s_.compare(pos_, 5, "false") == 0) {
            pos_ += 5;
            out->type = JsonValue::Type::kBool;
            out->bool_val = false;
            return true;
        }
        if (c == 'n' && s_.compare(pos_, 4, "null") == 0) {
            pos_ += 4;
            out->type = JsonValue::Type::kNull;
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            return ParseNumber(out);
        }
        return false;
    }

    const std::string& s_;
    size_t pos_ = 0;
};

CandidateItem ParseCandidateObj(const JsonValue& v) {
    CandidateItem item;
    if (const auto* f = v.Find("text")) item.text = f->AsString();
    if (const auto* f = v.Find("consumed")) item.consumed = f->AsInt();
    if (const auto* f = v.Find("kind")) item.kind = f->AsString();
    if (const auto* f = v.Find("comment")) item.comment = f->AsString();
    if (const auto* f = v.Find("reading")) item.reading = f->AsString();
    return item;
}

bool EndsWith(const std::string& s, const std::string& suffix) {
    return s.size() >= suffix.size() &&
           s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

bool IsFeedableCharForMode(const std::string& mode, char ch) {
    if (mode == "en") return false;
    if (ch >= 'a' && ch <= 'z') return true;
    if (ch >= 'A' && ch <= 'Z') return true;
    if (ch == '\'' && IsChineseMode(mode)) return true;
    // 日语罗马音 / 西语允许连字符或常见符号时由内核进一步判断
    if ((mode == "ja" || mode == "es") && ch == '-') return true;
    return false;
}

bool IsAsciiPunctuation(char ch) {
    switch (ch) {
        case ',': case '.': case '?': case '!': case ':': case ';':
        case '(': case ')': case '[': case ']': case '<': case '>':
        case '\\': case '^': case '_': case '~': case '$': case '\'': case '"':
            return true;
        default:
            return false;
    }
}

}  // namespace

// ---- 内核语言注册表与官方词包 ----

std::vector<LanguageItem> FallbackLanguages() {
    return {
        {"pinyin", "\xE6\x8B\xBC\xE9\x9F\xB3", "ascii"},
        {"flypy",  "\xE5\xB0\x8F\xE9\xB9\xA4\xE5\x8F\x8C\xE6\x8B\xBC", "ascii"},
        {"mspy",   "\xE5\xBE\xAE\xE8\xBD\xAF\xE5\x8F\x8C\xE6\x8B\xBC", "ascii"},
        {"zrm",    "\xE8\x87\xAA\xE7\x84\xB6\xE7\xA0\x81\xE5\x8F\x8C\xE6\x8B\xBC", "ascii"},
        {"emoji",  "\xE8\xA1\xA8\xE6\x83\x85", "ascii"},
        {"en",     "English", "ascii"},
        {"es",     "Espa\xC3\xB1ol", "unicode"},
        {"ja",     "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E", "ascii"},
        {"ko",     "\xED\x95\x9C\xEA\xB5\xAD\xEC\x96\xB4", "ascii"},
    };
}

std::vector<LanguageItem> ParseLanguagesJson(const std::string& json) {
    JsonValue root;
    JsonParser parser(json);
    if (!parser.Parse(&root) || root.type != JsonValue::Type::kArray) {
        return {};
    }
    std::vector<LanguageItem> items;
    for (const auto& elem : root.arr_val) {
        if (elem.type != JsonValue::Type::kObject) continue;
        LanguageItem item;
        if (const auto* f = elem.Find("id")) item.id = f->AsString();
        if (const auto* f = elem.Find("label")) item.label = f->AsString();
        if (const auto* f = elem.Find("policy")) item.policy = f->AsString("ascii");
        if (!item.id.empty()) {
            if (item.label.empty()) item.label = item.id;
            items.push_back(std::move(item));
        }
    }
    return items;
}

std::vector<LanguageItem> LoadKernelLanguages() {
    const std::string json = TakeLianaString(liana_languages());
    auto parsed = ParseLanguagesJson(json);
    if (!parsed.empty()) return parsed;
    return FallbackLanguages();
}

bool IsChineseMode(const std::string& mode) {
    return mode == "pinyin" || mode == "flypy" || mode == "mspy" || mode == "zrm";
}

std::string ModeShortLabel(const std::string& mode, bool traditional) {
    if (IsChineseMode(mode)) {
        if (traditional) return "\xE7\xB9\x81";  // 繁
        if (mode == "flypy" || mode == "mspy" || mode == "zrm") {
            return "\xE5\x8F\x8C";  // 双
        }
        return "\xE4\xB8\xAD";  // 中
    }
    if (mode == "en") return "\xE8\x8B\xB1";  // 英
    if (mode == "ja") return "\xE6\x97\xA5";  // 日
    if (mode == "ko") return "\xE9\x9F\xA9";  // 韩
    if (mode == "es") return "ES";
    if (mode == "emoji") return "\xE8\xA1\xA8";  // 表
    return mode;
}

const std::vector<OfficialDictPack>& OfficialDictPacks() {
    static const std::vector<OfficialDictPack> kPacks = {
        {"medical", "\xE5\x8C\xBB\xE5\xAD\xA6\xE4\xB8\xB4\xE5\xBA\x8A\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE5\xB8\xB8\xE8\xA7\x81\xE7\x97\x85\xE7\x97\x87\xE3\x80\x81\xE8\xA7\xA3\xE5\x89\x96\xE6\x9C\xAF\xE8\xAF\xAD\xE3\x80\x81\xE8\x8D\xAF\xE7\x89\xA9\xE4\xB8\x8E\xE4\xB8\xB4\xE5\xBA\x8A\xE8\xAF\x8D\xE6\xB1\x87 (THUOCL)",
         "medical.tsv"},
        {"law", "\xE6\xB3\x95\xE5\xBE\x8B\xE6\x9D\xA1\xE6\x96\x87\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE6\xB3\x95\xE5\xAD\xA6\xE6\xA6\x82\xE5\xBF\xB5\xE3\x80\x81\xE5\x90\x88\xE5\x90\x8C\xE6\x9D\xA1\xE6\xAC\xBE\xE3\x80\x81\xE7\xBD\xAA\xE5\x90\x8D\xE4\xB8\x8E\xE8\xAF\x89\xE8\xAE\xBC\xE7\x94\xA8\xE8\xAF\xAD (THUOCL)",
         "law.tsv"},
        {"people", "\xE5\x8E\x86\xE5\x8F\xB2\xE4\xB8\x8E\xE5\x90\x8D\xE4\xBA\xBA\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE5\x8E\x86\xE5\x8F\xB2\xE4\xBA\xBA\xE7\x89\xA9\xE3\x80\x81\xE4\xBD\x9C\xE5\xAE\xB6\xE3\x80\x81\xE7\xA7\x91\xE5\xAD\xA6\xE5\xAE\xB6\xE4\xB8\x8E\xE7\x9F\xA5\xE5\x90\x8D\xE4\xBA\xBA\xE7\x89\xA9",
         "people.tsv"},
        {"poem", "\xE5\x8F\xA4\xE8\xAF\x97\xE8\xAF\x8D\xE5\x90\x8D\xE5\x8F\xA5\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE5\x94\x90\xE8\xAF\x97\xE5\xAE\x8B\xE8\xAF\x8D\xE3\x80\x81\xE5\x8F\xA4\xE7\xB1\x8D\xE9\x9B\x85\xE8\xAF\x8D\xE4\xB8\x8E\xE5\xB8\xB8\xE8\xA7\x81\xE5\x85\xB8\xE6\x95\x85",
         "poem.tsv"},
        {"animal", "\xE5\x8A\xA8\xE7\x89\xA9\xE7\x99\xBE\xE7\xA7\x91\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE5\xB8\xB8\xE8\xA7\x81\xE4\xB8\x8E\xE7\x8F\x8D\xE7\xA8\x80\xE5\x8A\xA8\xE7\x89\xA9\xE5\x90\x8D\xE7\xA7\xB0",
         "animal.tsv"},
        {"colloquial", "\xE6\x97\xA5\xE5\xB8\xB8\xE5\x8F\xA3\xE8\xAF\xAD\xE8\xAF\x8D\xE5\xBA\x93",
         "\xE9\xAB\x98\xE9\xA2\x91\xE5\x8F\xA3\xE8\xAF\xAD\xE8\xBF\x9E\xE8\xAF\x8D\xE4\xB8\x8E\xE8\x81\x8A\xE5\xA4\xA9\xE7\x9F\xAD\xE5\x8F\xA5",
         "colloquial.tsv"},
    };
    return kPacks;
}

std::string InstalledPackFileName(const std::string& pack_id) {
    return "pack-" + pack_id + ".tsv";
}

std::string SanitizeImportedDictStem(const std::string& file_name) {
    std::string base = file_name;
    const size_t slash = base.find_last_of("/\\");
    if (slash != std::string::npos) base = base.substr(slash + 1);

    const std::string lower = ToLowerAscii(base);
    if (EndsWith(lower, ".dict.yaml")) {
        base.resize(base.size() - 10);
    } else {
        const size_t dot = base.find_last_of('.');
        if (dot != std::string::npos && dot > 0) base.resize(dot);
    }

    for (char& c : base) {
        if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
            c == '"' || c == '<' || c == '>' || c == '|') {
            c = '-';
        }
    }
    while (!base.empty() && std::isspace(static_cast<unsigned char>(base.front()))) base.erase(base.begin());
    while (!base.empty() && std::isspace(static_cast<unsigned char>(base.back()))) base.pop_back();
    if (base.empty()) base = "imported";

    const std::string low_stem = ToLowerAscii(base);
    if (low_stem == "apps" || low_stem.rfind("pack-", 0) == 0) {
        base = "user-" + base;
    }
    return base;
}

std::string FormatDictBadge(const std::string& file_name) {
    std::string lower = ToLowerAscii(file_name);
    if (EndsWith(lower, ".disabled")) lower.resize(lower.size() - 9);
    if (EndsWith(lower, ".dict.yaml") || EndsWith(lower, ".yaml") || EndsWith(lower, ".yml")) {
        return "Rime";
    }
    if (EndsWith(lower, ".scel")) return "\xE6\x90\x9C\xE7\x8B\x97\xE7\xBB\x86\xE8\x83\x9E";  // 搜狗细胞
    if (EndsWith(lower, ".ifd")) return "IFD";
    if (EndsWith(lower, ".txt")) return "\xE8\xAF\x8D\xE8\xA1\xA8";  // 词表
    return "TSV";
}

// ---- JSON 解析 ----

CompositionState ParseCompositionJson(const std::string& json) {
    CompositionState comp;
    JsonValue root;
    JsonParser parser(json);
    if (!parser.Parse(&root) || root.type != JsonValue::Type::kObject) return comp;

    if (const auto* f = root.Find("mode")) comp.mode = f->AsString("pinyin");
    if (const auto* f = root.Find("raw")) comp.raw = f->AsString();
    if (const auto* f = root.Find("preedit")) comp.preedit = f->AsString();
    if (const auto* f = root.Find("englishLike")) comp.english_like = f->AsBool(false);
    if (const auto* arr = root.Find("candidates"); arr && arr->type == JsonValue::Type::kArray) {
        comp.candidates.reserve(arr->arr_val.size());
        for (const auto& elem : arr->arr_val) {
            if (elem.type == JsonValue::Type::kObject) {
                comp.candidates.push_back(ParseCandidateObj(elem));
            }
        }
    }
    return comp;
}

std::vector<CandidateItem> ParseCandidatesJson(const std::string& json) {
    std::vector<CandidateItem> out;
    JsonValue root;
    JsonParser parser(json);
    if (!parser.Parse(&root) || root.type != JsonValue::Type::kArray) return out;
    out.reserve(root.arr_val.size());
    for (const auto& elem : root.arr_val) {
        if (elem.type == JsonValue::Type::kObject) {
            out.push_back(ParseCandidateObj(elem));
        }
    }
    return out;
}

DictStats ParseDictStatsJson(const std::string& json) {
    DictStats stats;
    JsonValue root;
    JsonParser parser(json);
    if (!parser.Parse(&root) || root.type != JsonValue::Type::kObject) return stats;
    if (const auto* f = root.Find("keys")) stats.keys = f->AsInt();
    if (const auto* f = root.Find("entries")) stats.entries = f->AsInt();
    if (const auto* f = root.Find("hasLm")) stats.has_lm = f->AsBool();
    if (const auto* f = root.Find("lmEntries")) stats.lm_entries = f->AsInt();
    return stats;
}

DictImportReport ParseImportReportJson(const std::string& json) {
    DictImportReport r;
    JsonValue root;
    JsonParser parser(json);
    if (!parser.Parse(&root) || root.type != JsonValue::Type::kObject) return r;
    if (const auto* f = root.Find("total")) r.total = f->AsInt();
    if (const auto* f = root.Find("imported")) r.imported = f->AsInt();
    if (const auto* f = root.Find("skipped")) r.skipped = f->AsInt();
    if (const auto* arr = root.Find("errors"); arr && arr->type == JsonValue::Type::kArray) {
        for (const auto& e : arr->arr_val) {
            if (e.type == JsonValue::Type::kString) r.errors.push_back(e.str_val);
        }
    }
    return r;
}

// ---- TripleTapDetector ----

TripleTapDetector::TripleTapDetector(char target_key, double max_interval_sec)
    : target_key_(target_key), max_interval_sec_(max_interval_sec) {}

void TripleTapDetector::Reset() {
    tap_count_ = 0;
    last_tap_sec_ = 0.0;
}

bool TripleTapDetector::Process(char key, bool is_repeat, const std::string& raw_buffer, double now_sec) {
    if (is_repeat || key != target_key_) {
        Reset();
        return false;
    }
    const std::string single(1, target_key_);
    const std::string dbl(2, target_key_);
    if (tap_count_ == 2 && raw_buffer == dbl && (now_sec - last_tap_sec_) <= max_interval_sec_) {
        Reset();
        return true;
    }
    if (tap_count_ == 1 && raw_buffer == single && (now_sec - last_tap_sec_) <= max_interval_sec_) {
        tap_count_ = 2;
        last_tap_sec_ = now_sec;
        return false;
    }
    if (raw_buffer.empty()) {
        tap_count_ = 1;
        last_tap_sec_ = now_sec;
    } else {
        Reset();
    }
    return false;
}

// ---- PunctuationMapper ----

void PunctuationMapper::Reset() {
    open_double_quote_ = true;
    open_single_quote_ = true;
}

std::string PunctuationMapper::Map(char ascii, bool after_ascii_digit) {
    if (after_ascii_digit && (ascii == '.' || ascii == ':')) {
        return std::string(1, ascii);
    }
    switch (ascii) {
        case ',': return "\xEF\xBC\x8C";          // ，
        case '.': return "\xE3\x80\x82";          // 。
        case '?': return "\xEF\xBC\x9F";          // ？
        case '!': return "\xEF\xBC\x81";          // ！
        case ':': return "\xEF\xBC\x9A";          // ：
        case ';': return "\xEF\xBC\x9B";          // ；
        case '(': return "\xEF\xBC\x88";          // （
        case ')': return "\xEF\xBC\x89";          // ）
        case '[': return "\xE3\x80\x90";          // 【
        case ']': return "\xE3\x80\x91";          // 】
        case '<': return "\xE3\x80\x8A";          // 《
        case '>': return "\xE3\x80\x8B";          // 》
        case '\\': return "\xE3\x80\x81";         // 、
        case '^': return "\xE2\x80\xA6\xE2\x80\xA6";  // ……
        case '_': return "\xE2\x80\x94\xE2\x80\x94";  // ——
        case '~': return "\xEF\xBD\x9E";          // ～
        case '$': return "\xEF\xBF\xA5";          // ￥
        case '"': {
            const bool open = open_double_quote_;
            open_double_quote_ = !open_double_quote_;
            return open ? "\xE2\x80\x9C" : "\xE2\x80\x9D";  // “ / ”
        }
        case '\'': {
            const bool open = open_single_quote_;
            open_single_quote_ = !open_single_quote_;
            return open ? "\xE2\x80\x98" : "\xE2\x80\x99";  // ‘ / ’
        }
        default:
            return {};
    }
}

// ---- ImeControllerCore ----

ImeControllerCore::ImeControllerCore() : triple_l_tap_('l', 0.35) {}

ImeControllerCore::~ImeControllerCore() {
    Shutdown();
}

bool ImeControllerCore::Init(const LianaConfig& config,
                             const std::string& base_dict_path,
                             const std::string& layers_dir) {
    Shutdown();
    config_ = config;
    ClampConfig(config_);
    if (IsChineseMode(config_.mode)) {
        config_.last_chinese_mode = config_.mode;
    }

    const char* dict_c = base_dict_path.empty() ? nullptr : base_dict_path.c_str();
    const char* layers_c = layers_dir.empty() ? nullptr : layers_dir.c_str();
    session_ = liana_new_with_layers(config_.mode.c_str(), dict_c, layers_c);
    if (!session_ && dict_c) {
        session_ = liana_new_with_dict(config_.mode.c_str(), dict_c);
    }
    if (!session_) {
        session_ = liana_new(config_.mode.c_str());
    }
    if (!session_) return false;

    app_mode_ = liana_app_mode_new();
    liana_set_traditional(session_, config_.traditional ? 1 : 0);
    liana_set_target_language(session_, config_.target_language.c_str());
    RefreshCompositionFromEngine();
    return true;
}

void ImeControllerCore::Shutdown() {
    if (session_) {
        liana_free(session_);
        session_ = nullptr;
    }
    if (app_mode_) {
        liana_app_mode_free(app_mode_);
        app_mode_ = nullptr;
    }
    comp_ = CompositionState{};
    predictions_.clear();
    prediction_selected_index_ = -1;
    page_ = 0;
    selected_index_ = 0;
}

void ImeControllerCore::ApplyConfig(const LianaConfig& config) {
    config_ = config;
    ClampConfig(config_);
    if (IsChineseMode(config_.mode)) {
        config_.last_chinese_mode = config_.mode;
    }
    if (session_) {
        liana_set_mode(session_, config_.mode.c_str());
        liana_set_traditional(session_, config_.traditional ? 1 : 0);
        liana_set_target_language(session_, config_.target_language.c_str());
        liana_set_evolution_context(session_, current_app_id_.c_str(), current_hour_,
                                    config_.evolution_enabled ? 1 : 0, 0);
        RefreshCompositionFromEngine();
    }
    if (!config_.predictions_enabled) {
        ClearPredictions();
    }
    ClampSelectionAndPage();
}

int ImeControllerCore::ReloadDictionary(const std::string& base_dict_path,
                                        const std::string& layers_dir) {
    if (!session_) return -1;
    const char* dict_c = base_dict_path.empty() ? nullptr : base_dict_path.c_str();
    const char* layers_c = layers_dir.empty() ? nullptr : layers_dir.c_str();
    const int32_t count = liana_reload_dict(session_, dict_c, layers_c);
    RefreshCompositionFromEngine();
    ClampSelectionAndPage();
    return count;
}

DictStats ImeControllerCore::GetDictStats() const {
    if (!session_) return {};
    const std::string json = TakeLianaString(liana_dict_stats_json(session_));
    return ParseDictStatsJson(json);
}

void ImeControllerCore::ImportUserData(const std::string& user_tsv,
                                       const std::string& app_mode_tsv,
                                       const std::string& evolution_tsv,
                                       const std::string& nutrition_tsv) {
    if (session_) {
        if (!user_tsv.empty()) liana_user_import(session_, user_tsv.c_str());
        if (!evolution_tsv.empty()) liana_evolution_session_import(session_, evolution_tsv.c_str());
        if (!nutrition_tsv.empty()) liana_nutrition_import(session_, nutrition_tsv.c_str());
    }
    if (app_mode_ && !app_mode_tsv.empty()) {
        liana_app_mode_import(app_mode_, app_mode_tsv.c_str());
    }
}

std::string ImeControllerCore::ExportUserModel() const {
    return session_ ? TakeLianaString(liana_user_export(session_)) : "";
}

std::string ImeControllerCore::ExportAppMode() const {
    return app_mode_ ? TakeLianaString(liana_app_mode_export(app_mode_)) : "";
}

std::string ImeControllerCore::ExportEvolution() const {
    return session_ ? TakeLianaString(liana_evolution_session_export(session_)) : "";
}

std::string ImeControllerCore::ExportNutrition() const {
    return session_ ? TakeLianaString(liana_nutrition_export(session_)) : "";
}

bool ImeControllerCore::HasComposition() const {
    if (!session_) return false;
    return !comp_.raw.empty() || liana_has_composition(session_) != 0;
}

void ImeControllerCore::RefreshCompositionFromEngine() {
    if (!session_) {
        comp_ = CompositionState{};
        return;
    }
    if (liana_has_composition(session_) == 0) {
        comp_ = CompositionState{};
        comp_.mode = config_.mode;
        page_ = 0;
        selected_index_ = 0;
        pause_reranked_raw_.clear();
        return;
    }
    const std::string json = TakeLianaString(liana_composition_json(session_));
    comp_ = ParseCompositionJson(json);
    if (comp_.mode.empty()) comp_.mode = config_.mode;
}

void ImeControllerCore::ClearPredictions() {
    predictions_.clear();
    prediction_selected_index_ = -1;
}

void ImeControllerCore::LoadPredictionsAfterCommit() {
    ClearPredictions();
    if (!session_ || !config_.predictions_enabled || !IsChineseMode(config_.mode)) return;
    if (HasComposition()) return;
    const std::string json = TakeLianaString(
        liana_predictions_json(session_, static_cast<uint32_t>(config_.page_size)));
    predictions_ = ParseCandidatesJson(json);
    prediction_selected_index_ = -1;
}

void ImeControllerCore::ClampSelectionAndPage() {
    const int page_size = (std::max)(5, (std::min)(9, config_.page_size));
    const int count = static_cast<int>(comp_.candidates.size());
    if (count <= 0) {
        selected_index_ = 0;
        page_ = 0;
        return;
    }
    selected_index_ = (std::max)(0, (std::min)(count - 1, selected_index_));
    page_ = selected_index_ / page_size;
}

void ImeControllerCore::RecordCommitContext(const std::string& text, uint64_t unix_sec) {
    last_commit_ended_with_digit_ = !text.empty() &&
                                    text.back() >= '0' && text.back() <= '9';
    if (app_mode_ && config_.app_mode_memory && !current_app_id_.empty()) {
        const char* lang = IsChineseMode(config_.mode) ? "zh" : config_.mode.c_str();
        liana_app_mode_observe_lang(app_mode_, current_app_id_.c_str(), lang, 0, unix_sec);
    }
}

KeyAction ImeControllerCore::OnAppFocusChanged(const std::string& app_id,
                                               uint32_t hour,
                                               uint64_t unix_sec) {
    KeyAction act;
    current_app_id_ = app_id;
    current_hour_ = hour % 24;
    if (session_) {
        liana_set_evolution_context(session_, current_app_id_.c_str(), current_hour_,
                                    config_.evolution_enabled ? 1 : 0, unix_sec);
    }
    if (app_mode_ && config_.app_mode_memory && !current_app_id_.empty()) {
        const std::string decided = TakeLianaString(
            liana_app_mode_decide_lang(app_mode_, current_app_id_.c_str(), unix_sec));
        if (!decided.empty()) {
            const std::string target_mode = (decided == "zh") ? config_.last_chinese_mode : decided;
            if (target_mode != config_.mode && !HasComposition()) {
                return SwitchMode(target_mode, false, false, unix_sec);
            }
        }
    }
    return act;
}

KeyAction ImeControllerCore::OnFocusLost() {
    KeyAction act;
    shift_armed_ = false;
    shift_used_ = false;
    triple_l_tap_.Reset();
    if (HasComposition()) {
        const std::string raw = TakeLianaString(liana_commit_raw(session_));
        RefreshCompositionFromEngine();
        if (!raw.empty()) {
            act.has_commit = true;
            act.commit_text = raw;
        }
        act.clear_preedit = true;
        act.refresh_ui = true;
    }
    if (!predictions_.empty()) {
        ClearPredictions();
        act.refresh_ui = true;
    }
    return act;
}

KeyAction ImeControllerCore::OnCompositionTerminated() {
    KeyAction act;
    if (session_) {
        liana_clear(session_);
        liana_reset_context(session_);
        RefreshCompositionFromEngine();
    }
    ClearPredictions();
    triple_l_tap_.Reset();
    act.refresh_ui = true;
    return act;
}

KeyAction ImeControllerCore::SwitchMode(const std::string& mode_id,
                                        bool announce,
                                        bool learn,
                                        uint64_t unix_sec) {
    KeyAction act;
    if (!session_ || mode_id.empty()) return act;
    if (HasComposition()) {
        const std::string raw = TakeLianaString(liana_commit_raw(session_));
        if (!raw.empty()) {
            act.has_commit = true;
            act.commit_text = raw;
        }
        act.clear_preedit = true;
    }
    ClearPredictions();
    triple_l_tap_.Reset();

    if (liana_set_mode(session_, mode_id.c_str()) == 1) {
        config_.mode = mode_id;
        if (IsChineseMode(mode_id)) {
            config_.last_chinese_mode = mode_id;
        }
        RefreshCompositionFromEngine();
        if (learn && app_mode_ && config_.app_mode_memory && !current_app_id_.empty()) {
            const char* lang = IsChineseMode(mode_id) ? "zh" : mode_id.c_str();
            liana_app_mode_observe_lang(app_mode_, current_app_id_.c_str(), lang, 1, unix_sec);
            act.save_user_data = true;
        }
        act.save_config = true;
        act.refresh_ui = true;
        if (announce) {
            act.show_toast = true;
            act.toast_text = ModeShortLabel(config_.mode, config_.traditional);
        }
    }
    return act;
}

KeyAction ImeControllerCore::ToggleChineseEnglish(uint64_t unix_sec) {
    const std::string next = (config_.mode == "en") ? config_.last_chinese_mode : "en";
    return SwitchMode(next, true, true, unix_sec);
}

KeyAction ImeControllerCore::ToggleTraditional() {
    KeyAction act;
    if (!session_) return act;
    config_.traditional = !config_.traditional;
    liana_set_traditional(session_, config_.traditional ? 1 : 0);
    RefreshCompositionFromEngine();
    act.refresh_ui = true;
    act.save_config = true;
    act.show_toast = true;
    act.toast_text = config_.traditional
        ? "\xE7\xB9\x81\xE4\xBD\x93"  // 繁体
        : "\xE7\xAE\x80\xE4\xBD\x93"; // 简体
    return act;
}

KeyAction ImeControllerCore::ToggleTargetLanguageEnglish() {
    KeyAction act;
    if (!session_) return act;
    const bool enable = (config_.target_language != "en");
    config_.target_language = enable ? "en" : "off";
    liana_set_target_language(session_, config_.target_language.c_str());
    RefreshCompositionFromEngine();
    act.refresh_ui = true;
    act.save_config = true;
    act.show_toast = true;
    act.toast_text = enable
        ? "\xE5\xA4\x9A\xE8\xAF\xAD\xE8\xA8\x80\xE5\x80\x99\xE9\x80\x89\xEF\xBC\x9A\xE5\xBC\x80"  // 多语言候选：开
        : "\xE5\xA4\x9A\xE8\xAF\xAD\xE8\xA8\x80\xE5\x80\x99\xE9\x80\x89\xEF\xBC\x9A\xE5\x85\xB3"; // 多语言候选：关
    return act;
}

KeyAction ImeControllerCore::TogglePunctuation() {
    KeyAction act;
    config_.full_width_punctuation = !config_.full_width_punctuation;
    act.save_config = true;
    act.show_toast = true;
    act.toast_text = config_.full_width_punctuation
        ? "\xE5\x85\xA8\xE8\xA7\x92\xE6\xA0\x87\xE7\x82\xB9"  // 全角标点
        : "\xE5\x8D\x8A\xE8\xA7\x92\xE6\xA0\x87\xE7\x82\xB9"; // 半角标点
    return act;
}

KeyAction ImeControllerCore::CycleMode(uint64_t unix_sec) {
    const auto langs = LoadKernelLanguages();
    if (langs.empty()) return {};
    size_t idx = 0;
    for (size_t i = 0; i < langs.size(); ++i) {
        if (langs[i].id == config_.mode) {
            idx = (i + 1) % langs.size();
            break;
        }
    }
    return SwitchMode(langs[idx].id, true, true, unix_sec);
}

bool ImeControllerCore::ShouldEatKeyDown(const KeyEvent& ev) const {
    if (!session_) return false;

    // 快捷键：Ctrl+Shift+F 简繁、Ctrl+Shift+M 切方案、Ctrl+. 中英标点
    if (ev.ctrl && ev.shift && !ev.alt && (ev.vk == 'F' || ev.vk == 'M')) return true;
    if (ev.ctrl && !ev.alt && !ev.shift && ev.ch == '.') return true;

    // Ctrl+Shift+1..9 组合态下钉选候选
    if (ev.ctrl && ev.shift && !ev.alt && HasComposition() &&
        ev.ch >= '1' && ev.ch <= static_cast<char>('0' + config_.page_size)) {
        return true;
    }

    // 其它带 Ctrl/Alt 的组合键一律放行给应用（复制粘贴撤销等）
    if (ev.ctrl || ev.alt) return false;

    // 单独 Shift：不吃键，只跟踪按下/抬起用于单击切中英
    if (ev.code == KeyCode::kShift) return false;

    const bool composing = HasComposition();
    const bool predicting = HasPredictions();

    if (composing) {
        switch (ev.code) {
            case KeyCode::kSpace:
            case KeyCode::kBackspace:
            case KeyCode::kReturn:
            case KeyCode::kEscape:
            case KeyCode::kTab:
            case KeyCode::kUp:
            case KeyCode::kDown:
            case KeyCode::kLeft:
            case KeyCode::kRight:
            case KeyCode::kPageUp:
            case KeyCode::kPageDown:
                return true;
            case KeyCode::kChar:
                return true;
            default:
                return false;
        }
    }

    // 联想态：默认非侵入（prediction_selected_index_ < 0），仅 ↓ / Tab 激活，或 Esc 关闭；
    // 激活后 Space / Enter / Up / Down / Left / Right / Tab 消费；
    // 开启 prediction_digit_select 时 1..page_size 选联想。
    if (predicting) {
        if (ev.code == KeyCode::kDown || ev.code == KeyCode::kTab || ev.code == KeyCode::kEscape) {
            return true;
        }
        if (prediction_selected_index_ >= 0) {
            if (ev.code == KeyCode::kUp || ev.code == KeyCode::kLeft ||
                ev.code == KeyCode::kRight || ev.code == KeyCode::kSpace ||
                ev.code == KeyCode::kReturn) {
                return true;
            }
        }
        if (config_.prediction_digit_select && ev.code == KeyCode::kChar &&
            ev.ch >= '1' && ev.ch <= static_cast<char>('0' + config_.page_size)) {
            const int slot = ev.ch - '1';
            if (slot < static_cast<int>(predictions_.size())) return true;
        }
    }

    // 空闲态：CapsLock 或英文模式全部放行
    if (ev.caps_lock || config_.mode == "en") return false;

    if (ev.code == KeyCode::kChar) {
        // 中文态大写字母直接直出（方便输大小写混合词），仅小写字母和标点进入 IME
        if (IsChineseMode(config_.mode)) {
            if (ev.ch >= 'a' && ev.ch <= 'z') return true;
            if (config_.full_width_punctuation && IsAsciiPunctuation(ev.ch)) return true;
            return false;
        }
        return IsFeedableCharForMode(config_.mode, ev.ch);
    }

    return false;
}

bool ImeControllerCore::ShouldEatKeyUp(const KeyEvent&) const {
    return false;
}

KeyAction ImeControllerCore::OnKeyUp(const KeyEvent& ev) {
    KeyAction act;
    if (ev.code == KeyCode::kShift) {
        if (shift_armed_ && !shift_used_ && config_.shift_toggle_en) {
            shift_armed_ = false;
            shift_used_ = false;
            return ToggleChineseEnglish(ev.unix_sec);
        }
        shift_armed_ = false;
        shift_used_ = false;
    }
    return act;
}

KeyAction ImeControllerCore::CommitCandidateAtGlobalIndex(int global_index, uint64_t unix_sec) {
    KeyAction act;
    act.eaten = true;
    if (!session_ || global_index < 0 ||
        global_index >= static_cast<int>(comp_.candidates.size())) {
        return act;
    }
    const std::string committed = TakeLianaString(
        liana_select(session_, static_cast<uint32_t>(global_index)));
    if (!committed.empty()) {
        liana_evolution_note_selection(session_, global_index > 0 ? 1 : 0, unix_sec);
        act.has_commit = true;
        act.commit_text = committed;
        act.save_user_data = true;
        RecordCommitContext(committed, unix_sec);
    }
    RefreshCompositionFromEngine();
    selected_index_ = 0;
    page_ = 0;
    if (HasComposition()) {
        act.update_preedit = true;
        act.preedit = comp_.preedit;
        ClearPredictions();
    } else {
        act.clear_preedit = true;
        LoadPredictionsAfterCommit();
    }
    act.refresh_ui = true;
    return act;
}

KeyAction ImeControllerCore::CommitPredictionAtGlobalIndex(int global_index, uint64_t unix_sec) {
    KeyAction act;
    act.eaten = true;
    if (!session_ || global_index < 0 ||
        global_index >= static_cast<int>(predictions_.size())) {
        ClearPredictions();
        act.refresh_ui = true;
        return act;
    }
    const std::string text = predictions_[static_cast<size_t>(global_index)].text;
    if (!text.empty()) {
        liana_record_commit(session_, text.c_str());
        act.has_commit = true;
        act.commit_text = text;
        act.save_user_data = true;
        RecordCommitContext(text, unix_sec);
    }
    // 链式刷新下一轮离线联想
    LoadPredictionsAfterCommit();
    act.refresh_ui = true;
    return act;
}

KeyAction ImeControllerCore::OnKeyDown(const KeyEvent& ev) {
    KeyAction act;
    if (!session_) return act;

    // 跟踪 Shift 单击切中英
    if (ev.code == KeyCode::kShift) {
        if (!ev.is_repeat && !ev.ctrl && !ev.alt) {
            shift_armed_ = true;
            shift_used_ = false;
        }
        return act;
    } else if (shift_armed_) {
        shift_used_ = true;
    }

    // 快捷键处理
    if (ev.ctrl && ev.shift && !ev.alt && ev.vk == 'F') {
        auto r = ToggleTraditional();
        r.eaten = true;
        return r;
    }
    if (ev.ctrl && ev.shift && !ev.alt && ev.vk == 'M') {
        auto r = CycleMode(ev.unix_sec);
        r.eaten = true;
        return r;
    }
    if (ev.ctrl && !ev.alt && !ev.shift && ev.ch == '.') {
        auto r = TogglePunctuation();
        r.eaten = true;
        return r;
    }
    if (ev.ctrl && ev.shift && !ev.alt && HasComposition() &&
        ev.ch >= '1' && ev.ch <= static_cast<char>('0' + config_.page_size)) {
        auto r = PinVisibleCandidate(ev.ch - '1');
        r.eaten = true;
        return r;
    }
    if (ev.ctrl || ev.alt) {
        triple_l_tap_.Reset();
        return act;
    }

    const bool composing = HasComposition();
    const bool predicting = HasPredictions();

    // ---- 1. 组合态按键处理 ----
    if (composing) {
        const int page_size = config_.page_size;
        const int count = static_cast<int>(comp_.candidates.size());

        switch (ev.code) {
            case KeyCode::kSpace: {
                triple_l_tap_.Reset();
                if (comp_.english_like || comp_.candidates.empty()) {
                    const std::string raw = TakeLianaString(liana_commit_raw(session_));
                    RefreshCompositionFromEngine();
                    act.eaten = true;
                    act.clear_preedit = true;
                    if (!raw.empty()) {
                        act.has_commit = true;
                        act.commit_text = raw + " ";
                        RecordCommitContext(act.commit_text, ev.unix_sec);
                    }
                    act.refresh_ui = true;
                    return act;
                }
                return CommitCandidateAtGlobalIndex(selected_index_, ev.unix_sec);
            }
            case KeyCode::kReturn: {
                triple_l_tap_.Reset();
                const std::string raw = TakeLianaString(liana_commit_raw(session_));
                RefreshCompositionFromEngine();
                act.eaten = true;
                act.clear_preedit = true;
                if (!raw.empty()) {
                    act.has_commit = true;
                    act.commit_text = raw;
                    RecordCommitContext(raw, ev.unix_sec);
                }
                act.refresh_ui = true;
                return act;
            }
            case KeyCode::kEscape: {
                triple_l_tap_.Reset();
                liana_clear(session_);
                RefreshCompositionFromEngine();
                ClearPredictions();
                act.eaten = true;
                act.clear_preedit = true;
                act.refresh_ui = true;
                return act;
            }
            case KeyCode::kBackspace: {
                triple_l_tap_.Reset();
                liana_backspace(session_);
                RefreshCompositionFromEngine();
                selected_index_ = 0;
                page_ = 0;
                act.eaten = true;
                if (HasComposition()) {
                    act.update_preedit = true;
                    act.preedit = comp_.preedit;
                } else {
                    act.clear_preedit = true;
                }
                act.refresh_ui = true;
                return act;
            }
            case KeyCode::kDown:
            case KeyCode::kRight:
            case KeyCode::kTab: {
                triple_l_tap_.Reset();
                act.eaten = true;
                if (count > 0) {
                    if (ev.code == KeyCode::kTab && ev.shift) {
                        selected_index_ = (selected_index_ - 1 + count) % count;
                    } else {
                        selected_index_ = (selected_index_ + 1) % count;
                    }
                    ClampSelectionAndPage();
                    act.refresh_ui = true;
                }
                return act;
            }
            case KeyCode::kUp:
            case KeyCode::kLeft: {
                triple_l_tap_.Reset();
                act.eaten = true;
                if (count > 0) {
                    selected_index_ = (selected_index_ - 1 + count) % count;
                    ClampSelectionAndPage();
                    act.refresh_ui = true;
                }
                return act;
            }
            case KeyCode::kPageDown: {
                triple_l_tap_.Reset();
                return PageDelta(1);
            }
            case KeyCode::kPageUp: {
                triple_l_tap_.Reset();
                return PageDelta(-1);
            }
            case KeyCode::kChar: {
                // 快速连按三下 `l`：中文模式下开关多语言英文候选
                if (IsChineseMode(config_.mode) &&
                    triple_l_tap_.Process(ev.ch, ev.is_repeat, comp_.raw, ev.now_sec)) {
                    liana_clear(session_);
                    RefreshCompositionFromEngine();
                    auto r = ToggleTargetLanguageEnglish();
                    r.eaten = true;
                    r.clear_preedit = true;
                    return r;
                }

                // 翻页键：- / = 以及 , / .（当候选超过一页时）
                if (!comp_.english_like && (ev.ch == '=' || ev.ch == '.')) {
                    if (ev.ch == '=' || count > page_size) {
                        return PageDelta(1);
                    }
                }
                if (!comp_.english_like && (ev.ch == '-' || ev.ch == ',')) {
                    if (ev.ch == '-' || page_ > 0) {
                        return PageDelta(-1);
                    }
                }

                // 数字键 1..page_size 选词（英文串如 url/版本串不选词）
                if (!comp_.english_like &&
                    ev.ch >= '1' && ev.ch <= static_cast<char>('0' + page_size)) {
                    const int slot = ev.ch - '1';
                    const int global_idx = page_ * page_size + slot;
                    if (global_idx < count) {
                        return CommitCandidateAtGlobalIndex(global_idx, ev.unix_sec);
                    }
                    act.eaten = true;
                    return act;
                }

                // 继续喂入可拼字符（英文串支持数字/点/下划线/斜杠等）
                const bool feed_ok = IsFeedableCharForMode(config_.mode, ev.ch) ||
                    (comp_.english_like && ev.ch >= 0x21 && ev.ch <= 0x7E);
                if (feed_ok) {
                    char buf[2] = {ev.ch, '\0'};
                    if (liana_feed(session_, buf) == 1) {
                        RefreshCompositionFromEngine();
                        selected_index_ = 0;
                        page_ = 0;
                        act.eaten = true;
                        act.update_preedit = true;
                        act.preedit = comp_.preedit;
                        act.refresh_ui = true;
                        return act;
                    }
                }

                // 组合态按标点：自动上屏首选 + 追加标点
                if (IsChineseMode(config_.mode) && IsAsciiPunctuation(ev.ch)) {
                    std::string out;
                    if (!comp_.candidates.empty() && !comp_.english_like) {
                        out = TakeLianaString(liana_select(session_, static_cast<uint32_t>(selected_index_)));
                        if (!out.empty()) {
                            liana_evolution_note_selection(session_, selected_index_ > 0 ? 1 : 0, ev.unix_sec);
                            act.save_user_data = true;
                        }
                    } else {
                        out = TakeLianaString(liana_commit_raw(session_));
                    }
                    RefreshCompositionFromEngine();
                    const bool ended_digit = !out.empty() && out.back() >= '0' && out.back() <= '9';
                    const std::string p = config_.full_width_punctuation
                        ? punct_mapper_.Map(ev.ch, ended_digit)
                        : std::string(1, ev.ch);
                    out += p.empty() ? std::string(1, ev.ch) : p;
                    RecordCommitContext(out, ev.unix_sec);
                    ClearPredictions();
                    act.eaten = true;
                    act.clear_preedit = true;
                    act.has_commit = true;
                    act.commit_text = out;
                    act.refresh_ui = true;
                    return act;
                }

                act.eaten = true;
                return act;
            }
            default:
                return act;
        }
    }

    // ---- 2. 联想态按键处理（非侵入式：未按 ↓/Tab 前不劫持 Space/Enter/Backspace） ----
    if (predicting) {
        const int pcount = static_cast<int>(predictions_.size());
        if (ev.code == KeyCode::kEscape) {
            ClearPredictions();
            act.eaten = true;
            act.refresh_ui = true;
            return act;
        }
        if (ev.code == KeyCode::kDown || (ev.code == KeyCode::kTab && !ev.shift)) {
            prediction_selected_index_ = (prediction_selected_index_ < 0)
                ? 0
                : (prediction_selected_index_ + 1) % pcount;
            act.eaten = true;
            act.refresh_ui = true;
            return act;
        }
        if (prediction_selected_index_ >= 0) {
            if (ev.code == KeyCode::kUp || (ev.code == KeyCode::kTab && ev.shift) ||
                ev.code == KeyCode::kLeft) {
                prediction_selected_index_ = (prediction_selected_index_ - 1 + pcount) % pcount;
                act.eaten = true;
                act.refresh_ui = true;
                return act;
            }
            if (ev.code == KeyCode::kRight) {
                prediction_selected_index_ = (prediction_selected_index_ + 1) % pcount;
                act.eaten = true;
                act.refresh_ui = true;
                return act;
            }
            if (ev.code == KeyCode::kSpace || ev.code == KeyCode::kReturn) {
                return CommitPredictionAtGlobalIndex(prediction_selected_index_, ev.unix_sec);
            }
        }
        if (config_.prediction_digit_select && ev.code == KeyCode::kChar &&
            ev.ch >= '1' && ev.ch <= static_cast<char>('0' + config_.page_size)) {
            const int slot = ev.ch - '1';
            if (slot < pcount) {
                return CommitPredictionAtGlobalIndex(slot, ev.unix_sec);
            }
        }
        // 任意其他键自动收起联想条并继续正常路由
        ClearPredictions();
        act.refresh_ui = true;
    }

    // ---- 3. 空闲态：退格通知知你自进化「选了又删」 ----
    if (ev.code == KeyCode::kBackspace) {
        triple_l_tap_.Reset();
        liana_evolution_note_delete(session_, ev.unix_sec);
        last_commit_ended_with_digit_ = false;
        return act;  // eaten = false，让应用正常删字
    }

    if (ev.caps_lock || config_.mode == "en") {
        triple_l_tap_.Reset();
        if (ev.code == KeyCode::kChar) {
            last_commit_ended_with_digit_ = (ev.ch >= '0' && ev.ch <= '9');
        } else {
            last_commit_ended_with_digit_ = false;
        }
        return act;
    }

    // ---- 4. 空闲态字符输入 ----
    if (ev.code == KeyCode::kChar) {
        // 中文态三连按 `l` 起始检测
        if (IsChineseMode(config_.mode)) {
            triple_l_tap_.Process(ev.ch, ev.is_repeat, "", ev.now_sec);
        } else {
            triple_l_tap_.Reset();
        }

        // 中文态大写字母直出
        if (IsChineseMode(config_.mode) && ev.ch >= 'A' && ev.ch <= 'Z') {
            last_commit_ended_with_digit_ = false;
            return act;
        }

        // 中文全角标点
        if (IsChineseMode(config_.mode) && config_.full_width_punctuation &&
            IsAsciiPunctuation(ev.ch)) {
            const std::string mapped = punct_mapper_.Map(ev.ch, last_commit_ended_with_digit_);
            if (!mapped.empty()) {
                act.eaten = true;
                act.has_commit = true;
                act.commit_text = mapped;
                last_commit_ended_with_digit_ = false;
                return act;
            }
        }

        // 喂入内核开始组合
        if (IsFeedableCharForMode(config_.mode, ev.ch)) {
            char buf[2] = {ev.ch, '\0'};
            if (liana_feed(session_, buf) == 1) {
                RefreshCompositionFromEngine();
                selected_index_ = 0;
                page_ = 0;
                act.eaten = true;
                act.update_preedit = true;
                act.preedit = comp_.preedit;
                act.refresh_ui = true;
                return act;
            }
        }

        last_commit_ended_with_digit_ = (ev.ch >= '0' && ev.ch <= '9');
    } else {
        triple_l_tap_.Reset();
        last_commit_ended_with_digit_ = false;
    }

    return act;
}

KeyAction ImeControllerCore::SelectVisibleCandidate(int slot_in_page, uint64_t unix_sec) {
    if (slot_in_page < 0 || slot_in_page >= config_.page_size) return {};
    if (HasComposition()) {
        const int global_idx = page_ * config_.page_size + slot_in_page;
        return CommitCandidateAtGlobalIndex(global_idx, unix_sec);
    }
    if (HasPredictions()) {
        return CommitPredictionAtGlobalIndex(slot_in_page, unix_sec);
    }
    return {};
}

KeyAction ImeControllerCore::PinVisibleCandidate(int slot_in_page) {
    KeyAction act;
    if (!session_ || !HasComposition() || slot_in_page < 0 || slot_in_page >= config_.page_size) {
        return act;
    }
    const int global_idx = page_ * config_.page_size + slot_in_page;
    if (global_idx < 0 || global_idx >= static_cast<int>(comp_.candidates.size())) return act;
    const std::string text = comp_.candidates[static_cast<size_t>(global_idx)].text;
    if (liana_pin_candidate(session_, text.c_str()) == 1) {
        RefreshCompositionFromEngine();
        selected_index_ = 0;
        page_ = 0;
        act.refresh_ui = true;
        act.save_user_data = true;
        act.show_toast = true;
        act.toast_text = "\xE5\xB7\xB2\xE9\x92\x89\xE9\x80\x89\xEF\xBC\x9A" + text;  // 已钉选：
    }
    return act;
}

KeyAction ImeControllerCore::BanVisibleCandidate(int slot_in_page) {
    KeyAction act;
    if (!session_) return act;
    std::string text;
    if (HasComposition()) {
        const int global_idx = page_ * config_.page_size + slot_in_page;
        if (global_idx < 0 || global_idx >= static_cast<int>(comp_.candidates.size())) return act;
        text = comp_.candidates[static_cast<size_t>(global_idx)].text;
    } else if (HasPredictions()) {
        if (slot_in_page < 0 || slot_in_page >= static_cast<int>(predictions_.size())) return act;
        text = predictions_[static_cast<size_t>(slot_in_page)].text;
    } else {
        return act;
    }

    if (liana_ban_candidate(session_, text.c_str()) == 1) {
        if (HasComposition()) {
            RefreshCompositionFromEngine();
            ClampSelectionAndPage();
        } else {
            LoadPredictionsAfterCommit();
        }
        act.refresh_ui = true;
        act.save_user_data = true;
        act.show_toast = true;
        act.toast_text = "\xE5\xB7\xB2\xE5\xB1\x8F\xE8\x94\xBD\xEF\xBC\x9A" + text;  // 已屏蔽：
    }
    return act;
}

KeyAction ImeControllerCore::PageDelta(int delta) {
    KeyAction act;
    act.eaten = true;
    if (!HasComposition() || comp_.candidates.empty()) return act;
    const int page_size = config_.page_size;
    const int count = static_cast<int>(comp_.candidates.size());
    const int total_pages = (count + page_size - 1) / page_size;
    if (total_pages <= 1) return act;

    int next_page = page_ + delta;
    if (next_page < 0) next_page = 0;
    if (next_page >= total_pages) next_page = total_pages - 1;
    if (next_page != page_) {
        page_ = next_page;
        selected_index_ = page_ * page_size;
        act.refresh_ui = true;
    }
    return act;
}

KeyAction ImeControllerCore::TriggerPauseRerank() {
    KeyAction act;
    if (!session_ || !HasComposition() || comp_.raw.size() < 4) return act;
    if (pause_reranked_raw_ == comp_.raw) return act;
    if (liana_pause_rerank_ready(session_) == 0) return act;
    pause_reranked_raw_ = comp_.raw;
    if (liana_pause_rerank(session_) == 1) {
        RefreshCompositionFromEngine();
        ClampSelectionAndPage();
        act.refresh_ui = true;
    }
    return act;
}

CandidateViewModel ImeControllerCore::BuildCandidateViewModel() const {
    CandidateViewModel vm;
    vm.mode_badge = ModeShortLabel(config_.mode, config_.traditional);
    vm.target_en_active = (config_.target_language == "en");

    const int page_size = (std::max)(5, (std::min)(9, config_.page_size));

    if (HasComposition()) {
        vm.visible = true;
        vm.is_prediction = false;
        vm.raw = comp_.raw;
        vm.preedit = comp_.preedit.empty() ? comp_.raw : comp_.preedit;
        const int count = static_cast<int>(comp_.candidates.size());
        vm.total_pages = (std::max)(1, (count + page_size - 1) / page_size);
        vm.page_index = (std::max)(0, (std::min)(vm.total_pages - 1, page_));
        const int start = vm.page_index * page_size;
        const int end = (std::min)(count, start + page_size);
        for (int i = start; i < end; ++i) {
            vm.page_items.push_back(comp_.candidates[static_cast<size_t>(i)]);
            vm.global_indices.push_back(i);
        }
        if (selected_index_ >= start && selected_index_ < end) {
            vm.highlight_in_page = selected_index_ - start;
        } else if (!vm.page_items.empty()) {
            vm.highlight_in_page = 0;
        }

        // 可选离线译文行（对当前高亮候选用内核 liana_translate 零延迟生成）
        if (config_.show_translation_line && !vm.page_items.empty() &&
            vm.highlight_in_page >= 0 &&
            vm.highlight_in_page < static_cast<int>(vm.page_items.size())) {
            const auto& focused = vm.page_items[static_cast<size_t>(vm.highlight_in_page)];
            vm.translation = TakeLianaString(
                liana_translate(focused.text.c_str(), config_.translation_lang.c_str()));
        }
        return vm;
    }

    if (!predictions_.empty()) {
        vm.visible = true;
        vm.is_prediction = true;
        vm.mode_badge = "\xE8\x81\x94\xE6\x83\xB3";  // 联想
        vm.total_pages = 1;
        vm.page_index = 0;
        const int end = (std::min)(static_cast<int>(predictions_.size()), page_size);
        for (int i = 0; i < end; ++i) {
            vm.page_items.push_back(predictions_[static_cast<size_t>(i)]);
            vm.global_indices.push_back(i);
        }
        vm.highlight_in_page = (prediction_selected_index_ >= 0 && prediction_selected_index_ < end)
            ? prediction_selected_index_
            : -1;
        return vm;
    }

    return vm;
}

}  // namespace liana
