// Liana Windows 桌面效率工具集纯 C++17 核心逻辑（零 Win32 依赖，可跨平台单测）
//
// 对标 macOS 桌面效率层：
// - ClipboardHistoryStore：剪贴板历史（敏感内容自动过滤、去重、置顶、关键词搜索、200 条上限、TSV 持久化）
// - StagingShelfPolicy：临时暂存架 7 天过期清理判定与安全文件名生成
// - TermExtractor：ADR-0008 E2 喂食层纯离线术语提炼（中文 2-6 字复现 n-gram + 停用词过滤 + 英文专词）
// - UpdateCheckerCore：SemVer 语义版本比较与 GitHub Releases JSON 解析
// - QuickPanelCatalog：Ctrl+` 9 宫格功能面板定义
#ifndef LIANA_WINDOWS_PRODUCTIVITY_CORE_H
#define LIANA_WINDOWS_PRODUCTIVITY_CORE_H

#include <cstdint>
#include <string>
#include <vector>

namespace liana {

// ---- 1. 剪贴板历史（隐私优先：敏感串自动拦截，默认可开关） ----

struct ClipboardItem {
    uint64_t id = 0;
    int64_t timestamp = 0;
    bool pinned = false;
    std::string text;
    std::string source_app;
};

class ClipboardHistoryStore {
public:
    static constexpr size_t kDefaultMaxItems = 200;

    // 敏感内容过滤器：拦截私钥、Bearer/API Token、高熵纯密钥、疑似银行卡号等
    static bool IsSensitiveText(const std::string& text);

    bool Push(const std::string& text,
              const std::string& source_app,
              int64_t unix_secs,
              size_t max_items = kDefaultMaxItems);

    bool TogglePin(uint64_t id);
    bool Remove(uint64_t id);
    void Clear(bool keep_pinned = false);

    std::vector<ClipboardItem> Query(const std::string& keyword_utf8) const;
    size_t Size() const { return items_.size(); }

    std::string SerializeTsv() const;
    void LoadTsv(const std::string& content);

private:
    void TrimToCapacity(size_t max_items);

    std::vector<ClipboardItem> items_;
    uint64_t next_id_ = 1;
};

// ---- 2. 临时暂存架（7 天过期策略，对齐 macOS StagingShelf） ----

struct ShelfEntry {
    std::string name;
    int64_t modified_unix = 0;
    uint64_t size_bytes = 0;
};

class StagingShelfPolicy {
public:
    static constexpr int64_t kMaxAgeSecs = 7 * 24 * 3600;

    static bool IsExpired(int64_t modified_unix, int64_t now_unix, int64_t max_age_secs = kMaxAgeSecs);
    static std::vector<std::string> FilterExpiredNames(const std::vector<ShelfEntry>& entries,
                                                       int64_t now_unix,
                                                       int64_t max_age_secs = kMaxAgeSecs);
    static std::string MakeTimestampedFilename(const std::string& prefix,
                                               const std::string& ext,
                                               int64_t unix_secs);
};

// ---- 3. 喂食层纯离线术语提炼（ADR-0008 E2，对齐 macOS FeedWindow） ----

struct ExtractedTerm {
    std::string term;
    int count = 0;
    uint32_t strength = 1;
};

class TermExtractor {
public:
    // 从任意 UTF-8 文本中提炼复现 >= min_count 次的 2..6 字中文术语及常见英文/驼峰专词
    static std::vector<ExtractedTerm> Extract(const std::string& text_utf8,
                                              int min_count = 2,
                                              size_t max_results = 40);
};

// ---- 4. 语义版本比较与 GitHub Release 解析（手动检查更新，遵循 ADR-0002） ----

struct SemVer {
    int major = 0;
    int minor = 0;
    int patch = 0;
    bool valid = false;
};

struct ReleaseInfo {
    bool valid = false;
    std::string tag;
    std::string version;
    std::string html_url;
    std::string windows_zip_url;
    std::string summary;
};

SemVer ParseSemVer(const std::string& raw);
// 返回 -1 (a < b), 0 (a == b), +1 (a > b)
int CompareSemVer(const SemVer& a, const SemVer& b);
bool IsNewerVersion(const std::string& current, const std::string& candidate);
ReleaseInfo ParseGitHubReleaseJson(const std::string& json);

// ---- 5. Ctrl+` 快捷功能面板条目定义 ----

struct QuickPanelTile {
    int key = 0;          // 1..9
    std::string id;
    std::string title;
    std::string subtitle;
};

const std::vector<QuickPanelTile>& AllQuickPanelTiles();

}  // namespace liana

#endif  // LIANA_WINDOWS_PRODUCTIVITY_CORE_H
