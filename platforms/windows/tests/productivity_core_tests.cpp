// Liana Windows 桌面效率核心逻辑跨平台单元测试（零 Win32 依赖）
#include <iostream>
#include <string>
#include <vector>

#include "config.h"
#include "productivity_core.h"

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

void TestClipboardHistoryAndPrivacyFilter() {
    // 敏感内容必须全部拦截
    EXPECT(liana::ClipboardHistoryStore::IsSensitiveText("sk-1234567890abcdefghijklmnop"));
    EXPECT(liana::ClipboardHistoryStore::IsSensitiveText("ghp_abcdef1234567890abcdef1234"));
    EXPECT(liana::ClipboardHistoryStore::IsSensitiveText("Bearer eyJhbGciOiJIUzI1NiJ9.aaa.bbb"));
    EXPECT(liana::ClipboardHistoryStore::IsSensitiveText("-----BEGIN RSA PRIVATE KEY-----\nabc"));
    EXPECT(liana::ClipboardHistoryStore::IsSensitiveText("6222 0210 0112 3456 789"));
    EXPECT(!liana::ClipboardHistoryStore::IsSensitiveText("松萝输入法桌面效率工具"));

    liana::ClipboardHistoryStore st;
    EXPECT(!st.Push("sk-1234567890abcdefghijklmnop", "notepad", 100));
    EXPECT(st.Size() == 0);

    EXPECT(st.Push("第一条笔记", "notepad", 101));
    EXPECT(st.Push("第二条多行\n内容\t带制表符", "code", 102));
    EXPECT(st.Push("第三条 OpenFlow 文档", "edge", 103));
    EXPECT(st.Size() == 3);

    // 置顶第一条后，查询时排最前
    auto all = st.Query("");
    EXPECT(all.size() == 3);
    const uint64_t first_id = all[2].id;
    EXPECT(st.TogglePin(first_id));
    all = st.Query("");
    EXPECT(all[0].pinned && all[0].text == "第一条笔记");

    // 去重并保留置顶状态
    EXPECT(st.Push("第一条笔记", "wechat", 200));
    EXPECT(st.Size() == 3);
    all = st.Query("");
    EXPECT(all[0].pinned && all[0].timestamp == 200);

    // 搜索大小写不敏感
    auto hits = st.Query("openflow");
    EXPECT(hits.size() == 1 && hits[0].text.find("OpenFlow") != std::string::npos);

    // 清空非置顶保留置顶
    st.Clear(true);
    EXPECT(st.Size() == 1 && st.Query("")[0].text == "第一条笔记");

    // TSV 持久化回读（含换行与制表符转义）
    EXPECT(st.Push("行一\n行二\t列二\\反斜杠", "code", 210));
    const std::string tsv = st.SerializeTsv();
    liana::ClipboardHistoryStore reloaded;
    reloaded.LoadTsv(tsv);
    EXPECT(reloaded.Size() == 2);
    auto r = reloaded.Query("行二");
    EXPECT(r.size() == 1 && r[0].text == "行一\n行二\t列二\\反斜杠");
}

void TestStagingShelfPolicy() {
    const int64_t now = 1766000000;
    const int64_t day = 24 * 3600;
    EXPECT(!liana::StagingShelfPolicy::IsExpired(now - 3 * day, now));
    EXPECT(liana::StagingShelfPolicy::IsExpired(now - 8 * day, now));

    std::vector<liana::ShelfEntry> entries = {
        {"fresh.png", now - 2 * day, 1024},
        {"old.png", now - 9 * day, 2048},
        {"ancient.txt", now - 30 * day, 512},
    };
    const auto expired = liana::StagingShelfPolicy::FilterExpiredNames(entries, now);
    EXPECT(expired.size() == 2);
    EXPECT(expired[0] == "old.png");
    EXPECT(expired[1] == "ancient.txt");

    const std::string fname = liana::StagingShelfPolicy::MakeTimestampedFilename("clip", "png", now);
    EXPECT(fname.rfind("clip-", 0) == 0);
    EXPECT(fname.size() > 16 && fname.substr(fname.size() - 4) == ".png");
}

void TestTermExtractor() {
    const std::string doc =
        "松萝输入法采用了知你自进化。松萝输入法在本地离线运行，"
        "不需要云端服务。我们正在接入 OpenFlow 平台，OpenFlow 知识库提供只读同步。"
        "此外，知你自进化支持营养库与代谢衰减。";
    const auto terms = liana::TermExtractor::Extract(doc, 2, 20);
    bool has_liana = false;
    bool has_knowyou = false;
    bool has_openflow = false;
    for (const auto& t : terms) {
        if (t.term == "松萝输入法") has_liana = true;
        if (t.term == "知你自进化") has_knowyou = true;
        if (t.term == "OpenFlow") has_openflow = true;
        // 子残片不应与完整父术语以相同次数并存
        EXPECT(t.term != "萝输入法");
    }
    EXPECT(has_liana);
    EXPECT(has_knowyou);
    EXPECT(has_openflow);
}

void TestSemVerAndGitHubReleaseParser() {
    EXPECT(liana::IsNewerVersion("0.43.0", "0.44.0"));
    EXPECT(liana::IsNewerVersion("v0.43.0", "v0.43.1"));
    EXPECT(!liana::IsNewerVersion("0.43.0", "0.43.0"));
    EXPECT(!liana::IsNewerVersion("0.44.0", "0.43.9"));

    const std::string sample = R"({
        "tag_name": "v0.44.0",
        "name": "v0.44.0 Windows Desktop Parity",
        "html_url": "https://github.com/sevenaaaaaaaaa/liana/releases/tag/v0.44.0",
        "assets": [
            {"browser_download_url": "https://github.com/sevenaaaaaaaaa/liana/releases/download/v0.44.0/Liana-macOS.dmg"},
            {"browser_download_url": "https://github.com/sevenaaaaaaaaa/liana/releases/download/v0.44.0/liana-0.44.0-windows-x64.zip"}
        ]
    })";
    const auto rel = liana::ParseGitHubReleaseJson(sample);
    EXPECT(rel.valid);
    EXPECT(rel.tag == "v0.44.0");
    EXPECT(rel.version == "0.44.0");
    EXPECT(rel.windows_zip_url.find("windows-x64.zip") != std::string::npos);
    EXPECT(liana::IsNewerVersion("0.43.0", rel.version));
}

void TestQuickPanelAndConfigClipboardFlag() {
    const auto& tiles = liana::AllQuickPanelTiles();
    EXPECT(tiles.size() == 9);
    for (size_t i = 0; i < tiles.size(); ++i) {
        EXPECT(tiles[i].key == static_cast<int>(i + 1));
        EXPECT(!tiles[i].title.empty());
    }

    liana::LianaConfig def;
    EXPECT(!def.clipboard_history_enabled);  // 默认关闭，遵循隐私基线
    def.clipboard_history_enabled = true;
    const auto parsed = liana::ParseConfigIni(liana::SerializeConfigIni(def));
    EXPECT(parsed.clipboard_history_enabled);
}

}  // namespace

int main() {
    TestClipboardHistoryAndPrivacyFilter();
    TestStagingShelfPolicy();
    TestTermExtractor();
    TestSemVerAndGitHubReleaseParser();
    TestQuickPanelAndConfigClipboardFlag();

    std::cout << "Windows Productivity Core tests: passed=" << g_passed << " failed=" << g_failed << "\n";
    return g_failed == 0 ? 0 : 1;
}
