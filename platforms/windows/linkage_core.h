// Liana Windows 跨端与生态联动纯 C++17 核心逻辑（零 Win32 依赖，可跨平台单测）
//
// 完整对标 macOS 第 3 层生态联动：
// - ClipboardActionClassifier：「复制即动作」剪贴板意图 Agent（命令/危险命令拦截、链接净化与摘要、OpenFlow 深链、卡片排版）
// - OpenFlowKbClient：严格单向只读知识库同步（schema==liana.kb.v1 && direction==openflow_to_liana_readonly）
// - PetLinkPairingCodec：双向局域网配对码（256-bit PSK）、安全文件名净化与收件箱路径防穿越
#ifndef LIANA_WINDOWS_LINKAGE_CORE_H
#define LIANA_WINDOWS_LINKAGE_CORE_H

#include <cstdint>
#include <string>
#include <vector>

namespace liana {

// ---- 1. 剪贴板意图 Agent（对齐 macOS ClipboardActions.swift） ----

enum class ClipboardIntentKind {
    kPlainText,
    kShellCommand,
    kWebUrl,
    kOpenFlowDeepLink,
};

struct ClipboardIntent {
    ClipboardIntentKind kind = ClipboardIntentKind::kPlainText;
    bool dangerous = false;          // 高危命令标记：执行前必须强制二次确认
    std::string danger_reason;
    std::string normalized;          // 命令原文或去除追踪参数后的纯净 URL
    std::string summary_label;
};

class ClipboardActionClassifier {
public:
    static ClipboardIntent Classify(const std::string& raw_text);
    static std::string StripUrlTrackers(const std::string& url);
};

// ---- 2. OpenFlow 只读知识库同步（对齐 macOS OpenFlowKBSync.swift） ----

struct OpenFlowDeepLink {
    bool valid = false;
    std::string site_url;
    std::string code;
};

struct OpenFlowTerm {
    std::string word;
    std::string alias;
    std::string hint;
};

struct OpenFlowBundle {
    bool valid = false;
    bool privacy_violation = false;
    std::string error;
    std::string schema;
    std::string direction;
    std::string etag;
    std::vector<OpenFlowTerm> terms;
};

// 站点地址策略：https 任意主机；http 仅限本机回环与 RFC1918 私网（只读令牌不得明文出局域网）
bool IsAllowedOpenFlowSite(const std::string& site_url);
OpenFlowDeepLink ParseOpenFlowDeepLink(const std::string& uri);
OpenFlowBundle ParseOpenFlowBundleJson(const std::string& json);
std::string FormatOpenFlowDictTsv(const OpenFlowBundle& bundle, int default_freq = 3500);

// ---- 3. PetLink 双向局域网配对与安全传输协议 ----

struct PetLinkPairCode {
    bool valid = false;
    std::string host;
    uint16_t port = 0;
    std::string psk_hex;  // 64 位十六进制（256-bit PSK）
    std::string device_name;
};

constexpr size_t kPetLinkMaxClipboardBytes = 4096;
constexpr uint64_t kPetLinkMaxFileBytes = 200ULL * 1024ULL * 1024ULL;

std::string EncodePetLinkPairCode(const PetLinkPairCode& code);
PetLinkPairCode DecodePetLinkPairCode(const std::string& uri);
bool IsValidPskHex(const std::string& hex);

// 安全净化外部传入文件名（剥离路径前缀、禁止 ..、非法字符与过长文件名）
std::string SanitizeInboxFileName(const std::string& raw_name);

// 构造带序号防覆盖的收件箱文件名（如 001-report.pdf）
std::string MakeNumberedInboxFileName(int sequence, const std::string& raw_name);

// ---- 4. 用户词频跨端合并（保护 @pair/@phrase 等非词频行） ----

struct WordFreqEntry {
    std::string word;
    int64_t count = 0;
};

constexpr int64_t kMaxSyncedWordCount = 1000000;
constexpr size_t kMaxSyncedWordBytes = 96;

// 远端词条是否可安全写入用户模型（非空、不含制表/换行、不以 @ 或 # 开头、长度受限）
bool IsSafeSyncedWord(const std::string& word);

// 只取用户模型中「词\t次数」形式的本机词频行，忽略 @pair/@phrase/@pin/@ban 等扩展行
std::vector<WordFreqEntry> ParsePlainWordFreqs(const std::string& model_tsv);

// 以「同名取较大」把远端词频并入本机用户模型：幂等（重复同步不膨胀），保留全部扩展行
std::string MergeWordFreqMaxIntoUserModel(const std::string& local_model_tsv,
                                          const std::string& remote_wordfreq_tsv,
                                          int* changed = nullptr);

// ---- 5. PetLink v2 安全信道协议辅助（PSK 永不上线；双向 HMAC 认证 + 分方向 AES-256-GCM） ----

constexpr char kPetLinkHelloTag[] = "LIANA2";
constexpr size_t kPetLinkNonceBytes = 32;
constexpr size_t kPetLinkMaxFrameBytes = 2u * 1024u * 1024u + 4096u;
constexpr size_t kPetLinkFileChunkBytes = 64u * 1024u;

std::string HexEncode(const std::string& bytes);
bool HexDecode(const std::string& hex, std::string* out);

// 握手各步 HMAC 输入：label || nonce_client || nonce_server（label 区分方向与用途，杜绝反射）
std::string PetLinkTranscript(const std::string& label, const std::string& nonce_c, const std::string& nonce_s);

// 每方向独立密钥下的 96-bit GCM nonce：4 字节 0 + 8 字节大端计数器
std::string PetLinkFrameNonce(uint64_t counter);

// 4 字节大端帧长编码/解码
std::string EncodeFrameLength(uint32_t len);
uint32_t DecodeFrameLength(const unsigned char* p);

}  // namespace liana

#endif  // LIANA_WINDOWS_LINKAGE_CORE_H
