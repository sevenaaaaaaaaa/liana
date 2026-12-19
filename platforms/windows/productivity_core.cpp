// Liana Windows 桌面效率工具集纯 C++17 核心实现（零 Win32 依赖）
#include "productivity_core.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <ctime>
#include <map>
#include <set>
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

std::string EscapeTsvField(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '\\') out += "\\\\";
        else if (c == '\t') out += "\\t";
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else out.push_back(c);
    }
    return out;
}

std::string UnescapeTsvField(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '\\' && i + 1 < s.size()) {
            const char nxt = s[i + 1];
            if (nxt == 't') { out.push_back('\t'); ++i; continue; }
            if (nxt == 'n') { out.push_back('\n'); ++i; continue; }
            if (nxt == 'r') { out.push_back('\r'); ++i; continue; }
            if (nxt == '\\') { out.push_back('\\'); ++i; continue; }
        }
        out.push_back(s[i]);
    }
    return out;
}

bool DecodeUtf8Char(const std::string& s, size_t& pos, uint32_t& cp) {
    if (pos >= s.size()) return false;
    const unsigned char c0 = static_cast<unsigned char>(s[pos]);
    if (c0 < 0x80u) {
        cp = c0;
        pos += 1;
        return true;
    }
    if ((c0 & 0xE0u) == 0xC0u && pos + 1 < s.size()) {
        cp = ((c0 & 0x1Fu) << 6) | (static_cast<unsigned char>(s[pos + 1]) & 0x3Fu);
        pos += 2;
        return true;
    }
    if ((c0 & 0xF0u) == 0xE0u && pos + 2 < s.size()) {
        cp = ((c0 & 0x0Fu) << 12) |
             ((static_cast<unsigned char>(s[pos + 1]) & 0x3Fu) << 6) |
             (static_cast<unsigned char>(s[pos + 2]) & 0x3Fu);
        pos += 3;
        return true;
    }
    if ((c0 & 0xF8u) == 0xF0u && pos + 3 < s.size()) {
        cp = ((c0 & 0x07u) << 18) |
             ((static_cast<unsigned char>(s[pos + 1]) & 0x3Fu) << 12) |
             ((static_cast<unsigned char>(s[pos + 2]) & 0x3Fu) << 6) |
             (static_cast<unsigned char>(s[pos + 3]) & 0x3Fu);
        pos += 4;
        return true;
    }
    cp = c0;
    pos += 1;
    return true;
}

bool IsCjkUnified(uint32_t cp) {
    return (cp >= 0x4E00u && cp <= 0x9FFFu) || (cp >= 0x3400u && cp <= 0x4DBFu);
}

bool IsStopChar(uint32_t cp) {
    static const uint32_t kStops[] = {
        0x7684u, // 的
        0x4E86u, // 了
        0x5728u, // 在
        0x662Fu, // 是
        0x6211u, // 我
        0x6709u, // 有
        0x548Cu, // 和
        0x5C31u, // 就
        0x4E0Du, // 不
        0x4EBAu, // 人
        0x90FDu, // 都
        0x4E00u, // 一
        0x4E0Au, // 上
        0x4E5Fu, // 也
        0x5F88u, // 很
        0x5230u, // 到
        0x8BF4u, // 说
        0x8981u, // 要
        0x53BBu, // 去
        0x4F60u, // 你
        0x4F1Au, // 会
        0x7740u, // 着
        0x6CA1u, // 没
        0x770Bu, // 看
        0x597Du, // 好
        0x81EAu, // 自
        0x8FD9u, // 这
        0x90A3u, // 那
        0x4E2Au, // 个
        0x4E3Au, // 为
        0x4E0Eu, // 与
        0x6216u, // 或
        0x53CAu, // 及
        0x7B49u, // 等
        0x4EE5u, // 以
        0x5BF9u, // 对
        0x4ECEu, // 从
        0x628Au, // 把
        0x88ABu, // 被
        0x8BA9u, // 让
        0x7ED9u, // 给
        0x4F46u, // 但
        0x800Cu, // 而
        0x5E76u, // 并
    };
    for (uint32_t s : kStops) {
        if (cp == s) return true;
    }
    return false;
}

bool ExtractJsonStringField(const std::string& json, const std::string& key, std::string* out, size_t start_pos = 0) {
    if (!out) return false;
    const std::string pattern = "\"" + key + "\"";
    size_t pos = json.find(pattern, start_pos);
    while (pos != std::string::npos) {
        size_t cur = pos + pattern.size();
        while (cur < json.size() && (json[cur] == ' ' || json[cur] == '\t' || json[cur] == '\r' || json[cur] == '\n')) ++cur;
        if (cur >= json.size() || json[cur] != ':') {
            pos = json.find(pattern, cur);
            continue;
        }
        ++cur;
        while (cur < json.size() && (json[cur] == ' ' || json[cur] == '\t' || json[cur] == '\r' || json[cur] == '\n')) ++cur;
        if (cur >= json.size() || json[cur] != '"') {
            pos = json.find(pattern, cur);
            continue;
        }
        ++cur;
        std::string val;
        while (cur < json.size()) {
            char c = json[cur++];
            if (c == '\\' && cur < json.size()) {
                char esc = json[cur++];
                if (esc == '"') val.push_back('"');
                else if (esc == '\\') val.push_back('\\');
                else if (esc == '/') val.push_back('/');
                else if (esc == 'n') val.push_back('\n');
                else if (esc == 'r') val.push_back('\r');
                else if (esc == 't') val.push_back('\t');
                else val.push_back(esc);
            } else if (c == '"') {
                *out = std::move(val);
                return true;
            } else {
                val.push_back(c);
            }
        }
        break;
    }
    return false;
}

}  // namespace

// ---- 1. ClipboardHistoryStore ----

bool ClipboardHistoryStore::IsSensitiveText(const std::string& text) {
    const std::string t = Trim(text);
    if (t.empty()) return true;
    if (t.find("-----BEGIN ") != std::string::npos && t.find("PRIVATE KEY") != std::string::npos) {
        return true;
    }
    const std::string low = ToLowerAscii(t);
    if (low.rfind("sk-", 0) == 0 && t.size() >= 24 && t.find(' ') == std::string::npos) return true;
    if (low.rfind("ghp_", 0) == 0 && t.size() >= 20 && t.find(' ') == std::string::npos) return true;
    if (low.rfind("gho_", 0) == 0 && t.size() >= 20 && t.find(' ') == std::string::npos) return true;
    if (low.rfind("bearer ", 0) == 0 && t.size() >= 24) return true;
    if (low.rfind("akia", 0) == 0 && t.size() == 20 && t.find(' ') == std::string::npos) return true;
    if (low.rfind("eyj", 0) == 0 && std::count(t.begin(), t.end(), '.') == 2 && t.size() >= 40) return true;

    // 疑似 16-19 位纯数字银行卡号（支持空格或短横线）
    int digits = 0;
    bool only_card_chars = true;
    for (char c : t) {
        if (c >= '0' && c <= '9') ++digits;
        else if (c != ' ' && c != '-') { only_card_chars = false; break; }
    }
    if (only_card_chars && digits >= 16 && digits <= 19) return true;

    return false;
}

bool ClipboardHistoryStore::Push(const std::string& text,
                                 const std::string& source_app,
                                 int64_t unix_secs,
                                 size_t max_items) {
    const std::string trimmed = Trim(text);
    if (trimmed.empty() || trimmed.size() > 65536 || IsSensitiveText(trimmed)) {
        return false;
    }

    // 去重：保留置顶状态，更新时间戳并提到最新位
    bool was_pinned = false;
    for (auto it = items_.begin(); it != items_.end(); ++it) {
        if (it->text == trimmed) {
            was_pinned = it->pinned;
            items_.erase(it);
            break;
        }
    }

    ClipboardItem item;
    item.id = next_id_++;
    item.timestamp = unix_secs;
    item.pinned = was_pinned;
    item.text = trimmed;
    item.source_app = source_app;
    items_.insert(items_.begin(), std::move(item));
    TrimToCapacity(max_items);
    return true;
}

bool ClipboardHistoryStore::TogglePin(uint64_t id) {
    for (auto& item : items_) {
        if (item.id == id) {
            item.pinned = !item.pinned;
            return true;
        }
    }
    return false;
}

bool ClipboardHistoryStore::Remove(uint64_t id) {
    for (auto it = items_.begin(); it != items_.end(); ++it) {
        if (it->id == id) {
            items_.erase(it);
            return true;
        }
    }
    return false;
}

void ClipboardHistoryStore::Clear(bool keep_pinned) {
    if (!keep_pinned) {
        items_.clear();
        return;
    }
    items_.erase(
        std::remove_if(items_.begin(), items_.end(), [](const ClipboardItem& it) { return !it.pinned; }),
        items_.end());
}

void ClipboardHistoryStore::TrimToCapacity(size_t max_items) {
    if (max_items == 0) {
        items_.clear();
        return;
    }
    while (items_.size() > max_items) {
        // 优先淘汰最旧的非置顶项
        auto victim = items_.end();
        for (auto it = items_.end(); it != items_.begin();) {
            --it;
            if (!it->pinned) {
                victim = it;
                break;
            }
        }
        if (victim == items_.end()) {
            items_.pop_back();
        } else {
            items_.erase(victim);
        }
    }
}

std::vector<ClipboardItem> ClipboardHistoryStore::Query(const std::string& keyword_utf8) const {
    const std::string kw = ToLowerAscii(Trim(keyword_utf8));
    std::vector<ClipboardItem> pinned;
    std::vector<ClipboardItem> normal;
    for (const auto& item : items_) {
        if (!kw.empty()) {
            const std::string low_text = ToLowerAscii(item.text);
            const std::string low_app = ToLowerAscii(item.source_app);
            if (low_text.find(kw) == std::string::npos && low_app.find(kw) == std::string::npos) {
                continue;
            }
        }
        if (item.pinned) pinned.push_back(item);
        else normal.push_back(item);
    }
    pinned.insert(pinned.end(), normal.begin(), normal.end());
    return pinned;
}

std::string ClipboardHistoryStore::SerializeTsv() const {
    std::ostringstream oss;
    oss << "# Liana Clipboard History v1\n";
    for (const auto& item : items_) {
        oss << item.id << "\t"
            << item.timestamp << "\t"
            << (item.pinned ? "1" : "0") << "\t"
            << EscapeTsvField(item.source_app) << "\t"
            << EscapeTsvField(item.text) << "\n";
    }
    return oss.str();
}

void ClipboardHistoryStore::LoadTsv(const std::string& content) {
    items_.clear();
    next_id_ = 1;
    std::istringstream iss(content);
    std::string line;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty() || line[0] == '#') continue;

        std::vector<std::string> cols;
        size_t start = 0;
        for (int i = 0; i < 4; ++i) {
            const size_t tab = line.find('\t', start);
            if (tab == std::string::npos) break;
            cols.push_back(line.substr(start, tab - start));
            start = tab + 1;
        }
        cols.push_back(line.substr(start));
        if (cols.size() != 5) continue;

        ClipboardItem item;
        unsigned long long id_val = 0;
        long long ts_val = 0;
        int pin_val = 0;
        if (std::sscanf(cols[0].c_str(), "%llu", &id_val) != 1) continue;
        if (std::sscanf(cols[1].c_str(), "%lld", &ts_val) != 1) continue;
        (void)std::sscanf(cols[2].c_str(), "%d", &pin_val);
        item.id = static_cast<uint64_t>(id_val);
        item.timestamp = static_cast<int64_t>(ts_val);
        item.pinned = (pin_val != 0);
        item.source_app = UnescapeTsvField(cols[3]);
        item.text = UnescapeTsvField(cols[4]);
        if (item.text.empty() || IsSensitiveText(item.text)) continue;
        if (item.id >= next_id_) next_id_ = item.id + 1;
        items_.push_back(std::move(item));
    }
    TrimToCapacity(kDefaultMaxItems);
}

// ---- 2. StagingShelfPolicy ----

bool StagingShelfPolicy::IsExpired(int64_t modified_unix, int64_t now_unix, int64_t max_age_secs) {
    if (modified_unix <= 0 || now_unix <= modified_unix) return false;
    return (now_unix - modified_unix) > max_age_secs;
}

std::vector<std::string> StagingShelfPolicy::FilterExpiredNames(const std::vector<ShelfEntry>& entries,
                                                                int64_t now_unix,
                                                                int64_t max_age_secs) {
    std::vector<std::string> expired;
    for (const auto& e : entries) {
        if (!e.name.empty() && IsExpired(e.modified_unix, now_unix, max_age_secs)) {
            expired.push_back(e.name);
        }
    }
    return expired;
}

std::string StagingShelfPolicy::MakeTimestampedFilename(const std::string& prefix,
                                                        const std::string& ext,
                                                        int64_t unix_secs) {
    const std::time_t tt = static_cast<std::time_t>(unix_secs);
    std::tm tm_val{};
#ifdef _WIN32
    localtime_s(&tm_val, &tt);
#else
    localtime_r(&tt, &tm_val);
#endif
    char buf[96]{};
    std::snprintf(buf, sizeof(buf), "%s-%04d%02d%02d-%02d%02d%02d.%s",
                  prefix.empty() ? "liana" : prefix.c_str(),
                  tm_val.tm_year + 1900, tm_val.tm_mon + 1, tm_val.tm_mday,
                  tm_val.tm_hour, tm_val.tm_min, tm_val.tm_sec,
                  ext.empty() ? "bin" : ext.c_str());
    return buf;
}

// ---- 3. TermExtractor ----

std::vector<ExtractedTerm> TermExtractor::Extract(const std::string& text_utf8,
                                                  int min_count,
                                                  size_t max_results) {
    if (text_utf8.empty() || min_count < 1 || max_results == 0) return {};

    // 将文本按连续中文段拆开并统计 2..6 字 n-gram
    struct Utf8Char {
        uint32_t cp = 0;
        size_t start = 0;
        size_t end = 0;
    };
    std::vector<std::vector<Utf8Char>> cjk_runs;
    std::vector<Utf8Char> cur_run;

    std::map<std::string, int> counts;
    std::string cur_ascii;

    auto flush_ascii = [&]() {
        if (cur_ascii.size() >= 3 && cur_ascii.size() <= 24) {
            bool has_upper = false;
            bool has_alpha = false;
            for (char c : cur_ascii) {
                if (c >= 'A' && c <= 'Z') has_upper = true;
                if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) has_alpha = true;
            }
            // 仅收录含大写字母的专有名词/驼峰/缩写（如 OpenFlow、TypeScript、Liana、TSF）
            if (has_upper && has_alpha) {
                counts[cur_ascii] += 1;
            }
        }
        cur_ascii.clear();
    };

    size_t pos = 0;
    while (pos < text_utf8.size()) {
        const size_t start = pos;
        uint32_t cp = 0;
        if (!DecodeUtf8Char(text_utf8, pos, cp)) break;
        if (IsCjkUnified(cp)) {
            flush_ascii();
            cur_run.push_back(Utf8Char{cp, start, pos});
        } else {
            if (cur_run.size() >= 2) {
                cjk_runs.push_back(std::move(cur_run));
            }
            cur_run.clear();
            if ((cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z') || (cp >= '0' && cp <= '9') || cp == '_' || cp == '-') {
                cur_ascii.push_back(static_cast<char>(cp));
            } else {
                flush_ascii();
            }
        }
    }
    if (cur_run.size() >= 2) cjk_runs.push_back(std::move(cur_run));
    flush_ascii();

    for (const auto& run : cjk_runs) {
        const size_t n = run.size();
        for (size_t i = 0; i < n; ++i) {
            if (IsStopChar(run[i].cp)) continue;
            const size_t max_len = (std::min)(static_cast<size_t>(6), n - i);
            for (size_t len = 2; len <= max_len; ++len) {
                if (IsStopChar(run[i + len - 1].cp)) continue;
                const std::string sub = text_utf8.substr(run[i].start, run[i + len - 1].end - run[i].start);
                counts[sub] += 1;
            }
        }
    }

    // 过滤未达 min_count 次的候选
    std::vector<ExtractedTerm> candidates;
    for (const auto& kv : counts) {
        if (kv.second < min_count) continue;
        ExtractedTerm t;
        t.term = kv.first;
        t.count = kv.second;
        t.strength = static_cast<uint32_t>((std::min)(10, (std::max)(1, kv.second)));
        candidates.push_back(std::move(t));
    }

    // 去除被更长且出现次数完全一致的父术语完全包含的子残片（例如「松萝输」「萝输入」让位于「松萝输入法」）
    std::sort(candidates.begin(), candidates.end(), [](const ExtractedTerm& a, const ExtractedTerm& b) {
        if (a.count != b.count) return a.count > b.count;
        if (a.term.size() != b.term.size()) return a.term.size() > b.term.size();
        return a.term < b.term;
    });

    std::vector<ExtractedTerm> filtered;
    for (const auto& c : candidates) {
        bool shadowed = false;
        for (const auto& kept : filtered) {
            if (kept.term.size() > c.term.size() &&
                kept.count >= c.count &&
                kept.term.find(c.term) != std::string::npos) {
                shadowed = true;
                break;
            }
        }
        if (!shadowed) {
            filtered.push_back(c);
            if (filtered.size() >= max_results) break;
        }
    }

    return filtered;
}

// ---- 4. SemVer & GitHub Release Parser ----

SemVer ParseSemVer(const std::string& raw) {
    SemVer v;
    std::string s = Trim(raw);
    if (!s.empty() && (s[0] == 'v' || s[0] == 'V')) s.erase(s.begin());
    const size_t dash = s.find('-');
    if (dash != std::string::npos) s.resize(dash);
    int maj = 0, min = 0, pat = 0;
    const int n = std::sscanf(s.c_str(), "%d.%d.%d", &maj, &min, &pat);
    if (n >= 2 && maj >= 0 && min >= 0 && pat >= 0) {
        v.major = maj;
        v.minor = min;
        v.patch = (n == 3) ? pat : 0;
        v.valid = true;
    }
    return v;
}

int CompareSemVer(const SemVer& a, const SemVer& b) {
    if (a.major != b.major) return a.major < b.major ? -1 : 1;
    if (a.minor != b.minor) return a.minor < b.minor ? -1 : 1;
    if (a.patch != b.patch) return a.patch < b.patch ? -1 : 1;
    return 0;
}

bool IsNewerVersion(const std::string& current, const std::string& candidate) {
    const SemVer a = ParseSemVer(current);
    const SemVer b = ParseSemVer(candidate);
    if (!a.valid || !b.valid) return false;
    return CompareSemVer(a, b) < 0;
}

ReleaseInfo ParseGitHubReleaseJson(const std::string& json) {
    ReleaseInfo info;
    if (json.empty()) return info;
    std::string tag;
    if (!ExtractJsonStringField(json, "tag_name", &tag) || tag.empty()) return info;
    info.tag = tag;
    info.version = (!tag.empty() && (tag[0] == 'v' || tag[0] == 'V')) ? tag.substr(1) : tag;
    ExtractJsonStringField(json, "html_url", &info.html_url);
    ExtractJsonStringField(json, "name", &info.summary);

    // 扫描 assets 中的 browser_download_url，定位 windows-x64 zip
    size_t pos = 0;
    std::string dl;
    while (ExtractJsonStringField(json, "browser_download_url", &dl, pos)) {
        const size_t found = json.find(dl, pos);
        pos = (found != std::string::npos) ? (found + dl.size()) : (pos + 1);
        const std::string low = ToLowerAscii(dl);
        if (low.find("windows") != std::string::npos &&
            (low.find(".zip") != std::string::npos || low.find(".exe") != std::string::npos)) {
            info.windows_zip_url = dl;
            break;
        }
    }
    info.valid = ParseSemVer(info.version).valid;
    return info;
}

// ---- 5. Ctrl+` QuickPanel 目录 ----

const std::vector<QuickPanelTile>& AllQuickPanelTiles() {
    static const std::vector<QuickPanelTile> kTiles = {
        {1, "clipboard", "剪贴板历史", "搜索、置顶并一键复制最近剪贴板（自动屏蔽密钥）"},
        {2, "shelf", "临时暂存架", "打开 7 天自动清理暂存目录，支持保存剪贴板截图"},
        {3, "feed", "喂食学习", "粘贴文本 / 导文档 / 截图 OCR 提炼术语进营养库"},
        {4, "privacy", "知你账本与隐私", "逐条管理营养库、知你学习与本地离线隐私自检"},
        {5, "pet", "桌宠与对话", "唤出松萝桌宠，或自然语言实时调整输入法设置"},
        {6, "traditional", "简 / 繁切换", "立即切换简体 / 繁体候选输出并广播生效"},
        {7, "multilang", "多语言对照", "一键开关中文候选末尾英文词义（同 l l l）"},
        {8, "settings", "设置与词库中心", "打开完整外观、方案、6 大词包与 .scel 导入管理"},
        {9, "update", "检查新版本", "手动查询 GitHub Releases 最新 Windows 版本"},
    };
    return kTiles;
}

}  // namespace liana
