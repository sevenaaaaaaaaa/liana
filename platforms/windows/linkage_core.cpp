// Liana Windows 跨端与生态联动纯 C++17 核心实现（零 Win32 依赖）
#include "linkage_core.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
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

std::string UrlDecode(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    auto hex_val = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '%' && i + 2 < s.size()) {
            const int hi = hex_val(s[i + 1]);
            const int lo = hex_val(s[i + 2]);
            if (hi >= 0 && lo >= 0) {
                out.push_back(static_cast<char>((hi << 4) | lo));
                i += 2;
                continue;
            }
        } else if (s[i] == '+') {
            out.push_back(' ');
            continue;
        }
        out.push_back(s[i]);
    }
    return out;
}

std::string UrlEncodeComponent(const std::string& s) {
    static const char kHex[] = "0123456789ABCDEF";
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~') {
            out.push_back(static_cast<char>(c));
        } else {
            out.push_back('%');
            out.push_back(kHex[c >> 4]);
            out.push_back(kHex[c & 0x0Fu]);
        }
    }
    return out;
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

std::vector<std::string> SplitJsonObjectsInArray(const std::string& json, size_t start_pos) {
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
        } else if (c == ']' && depth == 0) {
            break;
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

bool IsTrackingQueryKey(const std::string& key_low) {
    if (key_low.rfind("utm_", 0) == 0) return true;
    static const char* kTrackers[] = {
        "fbclid", "gclid", "spm", "spm_id_from", "vd_source",
        "share_source", "from", "isappinstalled", "igshid", "mc_cid", "mc_eid",
    };
    for (const char* t : kTrackers) {
        if (key_low == t) return true;
    }
    return false;
}

}  // namespace

// ---- 1. ClipboardActionClassifier ----

std::string ClipboardActionClassifier::StripUrlTrackers(const std::string& url) {
    const size_t q = url.find('?');
    if (q == std::string::npos) return url;
    const size_t hash = url.find('#', q);
    const std::string base = url.substr(0, q);
    const std::string query = (hash == std::string::npos) ? url.substr(q + 1) : url.substr(q + 1, hash - q - 1);
    const std::string frag = (hash == std::string::npos) ? std::string() : url.substr(hash);

    std::vector<std::string> kept;
    size_t start = 0;
    while (start <= query.size()) {
        size_t amp = query.find('&', start);
        if (amp == std::string::npos) amp = query.size();
        const std::string pair = query.substr(start, amp - start);
        if (!pair.empty()) {
            const size_t eq = pair.find('=');
            const std::string key_low = ToLowerAscii(eq == std::string::npos ? pair : pair.substr(0, eq));
            if (!IsTrackingQueryKey(key_low)) {
                kept.push_back(pair);
            }
        }
        if (amp == query.size()) break;
        start = amp + 1;
    }

    if (kept.empty()) return base + frag;
    std::string out = base + "?";
    for (size_t i = 0; i < kept.size(); ++i) {
        if (i > 0) out.push_back('&');
        out += kept[i];
    }
    out += frag;
    return out;
}

ClipboardIntent ClipboardActionClassifier::Classify(const std::string& raw_text) {
    ClipboardIntent out;
    const std::string t = Trim(raw_text);
    out.normalized = t;
    if (t.empty()) return out;

    // 1. OpenFlow 深链
    if (ParseOpenFlowDeepLink(t).valid) {
        out.kind = ClipboardIntentKind::kOpenFlowDeepLink;
        out.summary_label = "OpenFlow 只读知识库连接深链";
        return out;
    }

    // 2. 单行 HTTP/HTTPS 链接
    const std::string low = ToLowerAscii(t);
    if (t.find('\n') == std::string::npos && t.find(' ') == std::string::npos &&
        (low.rfind("http://", 0) == 0 || low.rfind("https://", 0) == 0) && t.size() > 10) {
        out.kind = ClipboardIntentKind::kWebUrl;
        out.normalized = StripUrlTrackers(t);
        out.summary_label = "网页链接（可净化追踪参数 / 本机 AI 摘要 / 浏览器打开）";
        return out;
    }

    // 3. 单行终端命令识别 + 高危命令分级拦截
    if (t.find('\n') == std::string::npos && t.size() <= 512) {
        std::string cmd = t;
        if (cmd.rfind("$ ", 0) == 0 || cmd.rfind("> ", 0) == 0) {
            cmd = Trim(cmd.substr(2));
        }
        const std::string cmd_low = ToLowerAscii(cmd);
        static const char* kCmdPrefixes[] = {
            "git ", "cargo ", "rustc ", "npm ", "pnpm ", "yarn ", "npx ",
            "python ", "python3 ", "pip ", "uv ", "docker ", "kubectl ",
            "winget ", "choco ", "scoop ", "curl ", "wget ", "ssh ",
            "powershell ", "pwsh ", "cd ", "ls ", "dir ", "rm ", "del ",
            "remove-item ", "sudo ", "reg ", "taskkill ", "ipconfig", "ping ",
        };
        bool matched = false;
        for (const char* p : kCmdPrefixes) {
            if (cmd_low.rfind(p, 0) == 0 || cmd_low == Trim(p)) {
                matched = true;
                break;
            }
        }
        if (matched) {
            out.kind = ClipboardIntentKind::kShellCommand;
            out.normalized = cmd;
            out.summary_label = "终端命令（需你确认后才在 PowerShell 执行）";

            struct DangerRule {
                const char* needle;
                const char* reason;
            };
            static const DangerRule kDangers[] = {
                {"rm -rf", "包含强制递归删除（rm -rf）"},
                {"rm -fr", "包含强制递归删除（rm -fr）"},
                {"del /s", "包含递归删除文件（del /s）"},
                {"rmdir /s", "包含递归删除目录（rmdir /s）"},
                {"remove-item", "包含文件删除命令（Remove-Item）"},
                {"format ", "包含磁盘格式化命令（format）"},
                {"diskpart", "包含磁盘分区工具（diskpart）"},
                {"reg delete", "包含注册表删除操作（reg delete）"},
                {"sudo ", "包含提权命令（sudo）"},
                {"| sh", "包含管道远程脚本执行（| sh）"},
                {"| bash", "包含管道远程脚本执行（| bash）"},
                {"| iex", "包含 PowerShell 管道远程执行（| iex）"},
                {"shutdown", "包含关机/重启指令（shutdown）"},
            };
            for (const auto& rule : kDangers) {
                if (cmd_low.find(rule.needle) != std::string::npos) {
                    out.dangerous = true;
                    out.danger_reason = rule.reason;
                    break;
                }
            }
            return out;
        }
    }

    out.kind = ClipboardIntentKind::kPlainText;
    out.summary_label = "普通文本（可一键排成自包含卡片 HTML / Markdown）";
    return out;
}

// ---- 2. OpenFlow 只读知识库同步 ----

bool IsAllowedOpenFlowSite(const std::string& site_url) {
    const std::string low = ToLowerAscii(Trim(site_url));
    size_t host_start = 0;
    bool https = false;
    if (low.rfind("https://", 0) == 0) {
        https = true;
        host_start = 8;
    } else if (low.rfind("http://", 0) == 0) {
        host_start = 7;
    } else {
        return false;
    }
    size_t host_end = low.find_first_of(":/?#", host_start);
    if (host_end == std::string::npos) host_end = low.size();
    const std::string host = low.substr(host_start, host_end - host_start);
    if (host.empty() || host.find('@') != std::string::npos) return false;
    if (https) return true;
    if (host == "localhost" || host.rfind("127.", 0) == 0) return true;
    if (host.rfind("10.", 0) == 0 || host.rfind("192.168.", 0) == 0) return true;
    if (host.rfind("172.", 0) == 0) {
        const int second = std::atoi(host.c_str() + 4);
        return second >= 16 && second <= 31;
    }
    return false;
}

OpenFlowDeepLink ParseOpenFlowDeepLink(const std::string& uri) {
    OpenFlowDeepLink out;
    const std::string t = Trim(uri);
    const std::string low = ToLowerAscii(t);
    if (low.rfind("liana://connect?", 0) != 0) return out;
    const std::string query = t.substr(16);

    size_t start = 0;
    while (start <= query.size()) {
        size_t amp = query.find('&', start);
        if (amp == std::string::npos) amp = query.size();
        const std::string pair = query.substr(start, amp - start);
        const size_t eq = pair.find('=');
        if (eq != std::string::npos) {
            const std::string k = ToLowerAscii(pair.substr(0, eq));
            const std::string v = Trim(UrlDecode(pair.substr(eq + 1)));
            if (k == "site") out.site_url = v;
            else if (k == "code") out.code = v;
        }
        if (amp == query.size()) break;
        start = amp + 1;
    }

    while (!out.site_url.empty() && out.site_url.back() == '/') out.site_url.pop_back();
    if (IsAllowedOpenFlowSite(out.site_url) && out.code.rfind("ofp_", 0) == 0 && out.code.size() >= 8 &&
        out.code.find_first_of(" \t\r\n") == std::string::npos) {
        out.valid = true;
    }
    return out;
}

OpenFlowBundle ParseOpenFlowBundleJson(const std::string& json) {
    OpenFlowBundle b;
    if (json.empty()) {
        b.error = "空响应";
        return b;
    }

    // 解包 {"ok":true,"data":{...}} 或直接对象
    std::string scope = json;
    const size_t data_key = json.find("\"data\"");
    if (data_key != std::string::npos) {
        const size_t brace = json.find('{', data_key + 6);
        if (brace != std::string::npos) scope = json.substr(brace);
    }

    ExtractJsonString(scope, "schema", &b.schema);
    ExtractJsonString(scope, "direction", &b.direction);
    ExtractJsonString(scope, "etag", &b.etag);

    if (b.schema != "liana.kb.v1") {
        b.error = "不支持的知识包 schema: " + b.schema;
        return b;
    }
    if (b.direction != "openflow_to_liana_readonly") {
        b.privacy_violation = true;
        b.error = "拒绝非单向只读包: " + b.direction;
        return b;
    }

    const size_t terms_pos = scope.find("\"terms\"");
    if (terms_pos != std::string::npos) {
        const size_t lb = scope.find('[', terms_pos + 7);
        if (lb != std::string::npos) {
            for (const auto& obj : SplitJsonObjectsInArray(scope, lb + 1)) {
                OpenFlowTerm t;
                if (!ExtractJsonString(obj, "word", &t.word) || t.word.empty()) continue;
                ExtractJsonString(obj, "alias", &t.alias);
                ExtractJsonString(obj, "hint", &t.hint);
                b.terms.push_back(std::move(t));
            }
        }
    }
    b.valid = true;
    return b;
}

std::string FormatOpenFlowDictTsv(const OpenFlowBundle& bundle, int default_freq) {
    std::ostringstream oss;
    oss << "# OpenFlow Readonly KB Sync (schema=" << bundle.schema << ", etag=" << bundle.etag << ")\n";
    auto has_ctrl = [](const std::string& s) {
        for (unsigned char ch : s) {
            if (ch < 0x20u) return true;
        }
        return false;
    };
    for (const auto& t : bundle.terms) {
        if (t.word.empty() || t.word[0] == '#' || has_ctrl(t.word) || has_ctrl(t.alias)) continue;
        // 若提供拼音/别名则输出 词\t读音\t词频；否则输出 词\t\t词频 交由内核派生注音
        oss << t.word << "\t" << t.alias << "\t" << default_freq << "\n";
    }
    return oss.str();
}

// ---- 3. PetLink 双向局域网配对与安全文件名 ----

bool IsValidPskHex(const std::string& hex) {
    if (hex.size() != 64) return false;
    for (unsigned char c : hex) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) {
            return false;
        }
    }
    return true;
}

std::string EncodePetLinkPairCode(const PetLinkPairCode& code) {
    if (code.host.empty() || code.port == 0 || !IsValidPskHex(code.psk_hex)) return {};
    std::ostringstream oss;
    oss << "liana-pair://v1?host=" << UrlEncodeComponent(code.host)
        << "&port=" << code.port
        << "&psk=" << ToLowerAscii(code.psk_hex);
    if (!code.device_name.empty()) {
        oss << "&name=" << UrlEncodeComponent(code.device_name);
    }
    return oss.str();
}

PetLinkPairCode DecodePetLinkPairCode(const std::string& uri) {
    PetLinkPairCode out;
    const std::string t = Trim(uri);
    const std::string low = ToLowerAscii(t);
    if (low.rfind("liana-pair://v1?", 0) != 0) return out;
    const std::string query = t.substr(16);

    size_t start = 0;
    while (start <= query.size()) {
        size_t amp = query.find('&', start);
        if (amp == std::string::npos) amp = query.size();
        const std::string pair = query.substr(start, amp - start);
        const size_t eq = pair.find('=');
        if (eq != std::string::npos) {
            const std::string k = ToLowerAscii(pair.substr(0, eq));
            const std::string v = Trim(UrlDecode(pair.substr(eq + 1)));
            if (k == "host") out.host = v;
            else if (k == "port") {
                int p = 0;
                if (std::sscanf(v.c_str(), "%d", &p) == 1 && p > 0 && p <= 65535) {
                    out.port = static_cast<uint16_t>(p);
                }
            } else if (k == "psk") {
                out.psk_hex = ToLowerAscii(v);
            } else if (k == "name") {
                out.device_name = v;
            }
        }
        if (amp == query.size()) break;
        start = amp + 1;
    }

    if (!out.host.empty() && out.port > 0 && IsValidPskHex(out.psk_hex)) {
        out.valid = true;
    }
    return out;
}

std::string SanitizeInboxFileName(const std::string& raw_name) {
    std::string base = raw_name;
    // 剥离任意 Unix / Windows 目录分隔符，防止路径穿越
    const size_t slash = base.find_last_of("/\\");
    if (slash != std::string::npos) base = base.substr(slash + 1);

    std::string clean;
    clean.reserve(base.size());
    for (unsigned char c : base) {
        if (c < 0x20u || c == ':' || c == '*' || c == '?' || c == '"' ||
            c == '<' || c == '>' || c == '|' || c == '/' || c == '\\') {
            clean.push_back('_');
        } else {
            clean.push_back(static_cast<char>(c));
        }
    }
    while (!clean.empty() && (clean.front() == '.' || clean.front() == ' ')) clean.erase(clean.begin());
    while (!clean.empty() && (clean.back() == '.' || clean.back() == ' ')) clean.pop_back();
    if (clean.empty() || clean == "." || clean == "..") clean = "received.bin";
    if (clean.size() > 120) {
        size_t cut = 120;
        while (cut > 0 && (static_cast<unsigned char>(clean[cut]) & 0xC0u) == 0x80u) --cut;
        clean.resize(cut);
        if (clean.empty()) clean = "received.bin";
    }
    return clean;
}

std::string MakeNumberedInboxFileName(int sequence, const std::string& raw_name) {
    const int seq = (std::max)(1, sequence);
    char prefix[24]{};
    std::snprintf(prefix, sizeof(prefix), "%03d-", seq);
    return std::string(prefix) + SanitizeInboxFileName(raw_name);
}

// ---- 4. 用户词频跨端合并 ----

bool IsSafeSyncedWord(const std::string& word) {
    if (word.empty() || word.size() > kMaxSyncedWordBytes) return false;
    if (word[0] == '@' || word[0] == '#') return false;
    for (unsigned char ch : word) {
        if (ch < 0x20u || ch == 0x7Fu) return false;
    }
    return Trim(word) == word;
}

namespace {

bool ParseWordFreqLine(const std::string& raw, WordFreqEntry* out) {
    std::string line = raw;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    const size_t tab = line.find('\t');
    if (tab == std::string::npos || tab == 0) return false;
    if (line.find('\t', tab + 1) != std::string::npos) return false;
    const std::string word = line.substr(0, tab);
    if (!IsSafeSyncedWord(word)) return false;
    const std::string num = Trim(line.substr(tab + 1));
    if (num.empty() || num.size() > 18) return false;
    for (char ch : num) {
        if (ch < '0' || ch > '9') return false;
    }
    const long long v = std::atoll(num.c_str());
    if (v <= 0) return false;
    out->word = word;
    out->count = (std::min)(static_cast<int64_t>(v), kMaxSyncedWordCount);
    return true;
}

template <typename Fn>
void ForEachLine(const std::string& text, Fn fn) {
    size_t pos = 0;
    while (pos < text.size()) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string::npos) nl = text.size();
        fn(text.substr(pos, nl - pos));
        pos = nl + 1;
    }
}

}  // namespace

std::vector<WordFreqEntry> ParsePlainWordFreqs(const std::string& model_tsv) {
    std::vector<WordFreqEntry> out;
    ForEachLine(model_tsv, [&](const std::string& line) {
        WordFreqEntry e;
        if (ParseWordFreqLine(line, &e)) out.push_back(std::move(e));
    });
    return out;
}

std::string MergeWordFreqMaxIntoUserModel(const std::string& local_model_tsv,
                                          const std::string& remote_wordfreq_tsv,
                                          int* changed) {
    std::vector<WordFreqEntry> remote = ParsePlainWordFreqs(remote_wordfreq_tsv);
    std::sort(remote.begin(), remote.end(),
              [](const WordFreqEntry& a, const WordFreqEntry& b) { return a.word < b.word; });
    auto find_remote = [&](const std::string& w) -> WordFreqEntry* {
        auto it = std::lower_bound(remote.begin(), remote.end(), w,
                                   [](const WordFreqEntry& e, const std::string& k) { return e.word < k; });
        return (it != remote.end() && it->word == w) ? &*it : nullptr;
    };

    int n_changed = 0;
    std::vector<bool> consumed(remote.size(), false);
    std::string words_out, ext_out;
    ForEachLine(local_model_tsv, [&](const std::string& raw) {
        std::string line = raw;
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) return;
        WordFreqEntry local;
        if (!ParseWordFreqLine(line, &local)) {
            ext_out += line;
            ext_out.push_back('\n');
            return;
        }
        if (WordFreqEntry* r = find_remote(local.word)) {
            consumed[static_cast<size_t>(r - remote.data())] = true;
            if (r->count > local.count) {
                local.count = r->count;
                ++n_changed;
            }
        }
        words_out += local.word + "\t" + std::to_string(local.count) + "\n";
    });
    for (size_t i = 0; i < remote.size(); ++i) {
        if (consumed[i]) continue;
        if (i > 0 && remote[i].word == remote[i - 1].word) continue;
        words_out += remote[i].word + "\t" + std::to_string(remote[i].count) + "\n";
        ++n_changed;
    }
    if (changed) *changed = n_changed;
    return words_out + ext_out;
}

// ---- 5. PetLink v2 安全信道协议辅助 ----

std::string HexEncode(const std::string& bytes) {
    static const char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (unsigned char b : bytes) {
        out.push_back(kHex[b >> 4]);
        out.push_back(kHex[b & 0x0Fu]);
    }
    return out;
}

bool HexDecode(const std::string& hex, std::string* out) {
    if (!out || hex.size() % 2 != 0) return false;
    auto val = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    std::string bytes;
    bytes.reserve(hex.size() / 2);
    for (size_t i = 0; i < hex.size(); i += 2) {
        const int hi = val(hex[i]);
        const int lo = val(hex[i + 1]);
        if (hi < 0 || lo < 0) return false;
        bytes.push_back(static_cast<char>((hi << 4) | lo));
    }
    *out = std::move(bytes);
    return true;
}

std::string PetLinkTranscript(const std::string& label, const std::string& nonce_c, const std::string& nonce_s) {
    return std::string("liana-petlink-v2|") + label + "|" + nonce_c + nonce_s;
}

std::string PetLinkFrameNonce(uint64_t counter) {
    std::string n(12, '\0');
    for (int i = 0; i < 8; ++i) {
        n[static_cast<size_t>(11 - i)] = static_cast<char>((counter >> (8 * i)) & 0xFFu);
    }
    return n;
}

std::string EncodeFrameLength(uint32_t len) {
    std::string out(4, '\0');
    out[0] = static_cast<char>((len >> 24) & 0xFFu);
    out[1] = static_cast<char>((len >> 16) & 0xFFu);
    out[2] = static_cast<char>((len >> 8) & 0xFFu);
    out[3] = static_cast<char>(len & 0xFFu);
    return out;
}

uint32_t DecodeFrameLength(const unsigned char* p) {
    return (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) | static_cast<uint32_t>(p[3]);
}

}  // namespace liana
