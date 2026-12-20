// Liana Windows 跨端与生态联动中心（liana-link.exe）
//
// 完整承载第 4 轮三大联动能力：
//   --agent     「复制即动作」剪贴板意图 Agent（命令执行+高危二次确认 / 链接净化与本机 AI 摘要 / 文本一键排卡片 HTML）
//   --openflow  OpenFlow 只读知识库同步（严格单向 openflow_to_liana_readonly，ETag 增量，热重载进词库）
//   --petlink   双向局域网 PetLink 收件箱与配对（256-bit PSK、双向文字剪贴板、文件收发、Rust CRDT 词频同步）
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>
#include <commctrl.h>
#include <commdlg.h>
#include <shellapi.h>
#include <winhttp.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <mutex>
#include <thread>
#include <vector>

#include "ai_core.h"
#include "config.h"
#include "liana.h"
#include "linkage_core.h"

namespace {

using namespace liana;

constexpr wchar_t kLinkWindowClass[] = L"LianaLinkageCenterClass";
constexpr UINT kWmPetLinkNotify = WM_APP + 0x71;
constexpr uint16_t kDefaultPetLinkPort = 47832;

std::wstring Utf8ToW(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &out[0], n);
    return out;
}

std::string WToUtf8(const std::wstring& s) {
    if (s.empty()) return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                                      nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string out(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                        &out[0], n, nullptr, nullptr);
    return out;
}

// PowerShell -EncodedCommand：Base64(UTF-16LE)，命令里的引号/反引号不会破坏参数边界
std::wstring PowerShellEncodedCommand(const std::string& cmd_utf8) {
    const std::wstring w = Utf8ToW(cmd_utf8);
    std::string bytes;
    bytes.reserve(w.size() * 2);
    for (wchar_t ch : w) {
        bytes.push_back(static_cast<char>(ch & 0xFF));
        bytes.push_back(static_cast<char>((ch >> 8) & 0xFF));
    }
    static const char kB64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::wstring out;
    size_t i = 0;
    for (; i + 2 < bytes.size(); i += 3) {
        const uint32_t v = (static_cast<uint8_t>(bytes[i]) << 16) | (static_cast<uint8_t>(bytes[i + 1]) << 8) |
                           static_cast<uint8_t>(bytes[i + 2]);
        out.push_back(kB64[(v >> 18) & 63]);
        out.push_back(kB64[(v >> 12) & 63]);
        out.push_back(kB64[(v >> 6) & 63]);
        out.push_back(kB64[v & 63]);
    }
    if (i < bytes.size()) {
        uint32_t v = static_cast<uint8_t>(bytes[i]) << 16;
        if (i + 1 < bytes.size()) v |= static_cast<uint8_t>(bytes[i + 1]) << 8;
        out.push_back(kB64[(v >> 18) & 63]);
        out.push_back(kB64[(v >> 12) & 63]);
        out.push_back(i + 1 < bytes.size() ? kB64[(v >> 6) & 63] : L'=');
        out.push_back(L'=');
    }
    return out;
}

std::string TakeStr(char* p) {
    if (!p) return {};
    std::string s(p);
    liana_free_string(p);
    return s;
}

std::string ReadClipboardUtf8(HWND owner) {
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return {};
    if (!OpenClipboard(owner)) return {};
    std::string out;
    HANDLE hdata = GetClipboardData(CF_UNICODETEXT);
    if (hdata) {
        const wchar_t* wstr = static_cast<const wchar_t*>(GlobalLock(hdata));
        if (wstr) {
            out = WToUtf8(wstr);
            GlobalUnlock(hdata);
        }
    }
    CloseClipboard();
    return out;
}

bool CopyUtf8ToClipboard(HWND owner, const std::string& text) {
    const std::wstring w = Utf8ToW(text);
    if (!OpenClipboard(owner)) return false;
    EmptyClipboard();
    HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, (w.size() + 1) * sizeof(wchar_t));
    if (!hmem) {
        CloseClipboard();
        return false;
    }
    void* dst = GlobalLock(hmem);
    if (dst) {
        std::memcpy(dst, w.c_str(), (w.size() + 1) * sizeof(wchar_t));
        GlobalUnlock(hmem);
    }
    SetClipboardData(CF_UNICODETEXT, hmem);
    CloseClipboard();
    return true;
}

bool RandomBytes(void* buf, size_t n) {
    return BCRYPT_SUCCESS(BCryptGenRandom(nullptr, static_cast<PUCHAR>(buf), static_cast<ULONG>(n),
                                          BCRYPT_USE_SYSTEM_PREFERRED_RNG));
}

// 系统 CSPRNG 失败时返回空串（调用方拒绝开启服务），绝不退化为可预测密钥
std::string GenerateRandomPskHex() {
    std::string raw(32, '\0');
    if (!RandomBytes(&raw[0], raw.size())) return {};
    return HexEncode(raw);
}

std::string GetLocalHostnameUtf8() {
    wchar_t name[MAX_COMPUTERNAME_LENGTH + 1]{};
    DWORD sz = MAX_COMPUTERNAME_LENGTH + 1;
    if (GetComputerNameW(name, &sz)) return WToUtf8(name);
    return "Windows-PC";
}

std::string DetectLanIpv4() {
    char host[256]{};
    if (gethostname(host, sizeof(host)) != 0) return "127.0.0.1";
    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* res = nullptr;
    std::string best = "127.0.0.1";
    if (getaddrinfo(host, nullptr, &hints, &res) == 0 && res) {
        for (addrinfo* p = res; p != nullptr; p = p->ai_next) {
            auto* sin = reinterpret_cast<sockaddr_in*>(p->ai_addr);
            char ip[64]{};
            if (inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) {
                std::string s(ip);
                if (s.rfind("127.", 0) != 0 && s.rfind("169.254.", 0) != 0) {
                    best = s;
                    break;
                }
            }
        }
        freeaddrinfo(res);
    }
    return best;
}

// ---- WinHTTP 通用 GET（用于 OpenFlow 只读同步 / 本机链接摘要抓取） ----

bool HttpGetUtf8(const std::string& url,
                 const std::string& bearer_token,
                 const std::string& etag,
                 int* out_status,
                 std::string* out_body) {
    const ParsedHttpUrl u = ParseHttpUrl(url);
    if (!u.valid) return false;
    HINTERNET hSession = WinHttpOpen(L"Liana-Linkage/0.43", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                                     WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!hSession) return false;
    WinHttpSetTimeouts(hSession, 3000, 3000, 5000, 10000);
    HINTERNET hConnect = WinHttpConnect(hSession, Utf8ToW(u.host).c_str(), u.port, 0);
    bool ok = false;
    if (hConnect) {
        HINTERNET hReq = WinHttpOpenRequest(
            hConnect, L"GET", Utf8ToW(u.path).c_str(),
            nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES,
            u.is_https ? WINHTTP_FLAG_SECURE : 0);
        if (hReq) {
            std::wstring hdrs = L"Accept: application/json, text/plain, text/html\r\n";
            if (!bearer_token.empty()) {
                hdrs += L"Authorization: Bearer " + Utf8ToW(bearer_token) + L"\r\n";
            }
            if (!etag.empty()) {
                hdrs += L"If-None-Match: " + Utf8ToW(etag) + L"\r\n";
            }
            if (WinHttpSendRequest(hReq, hdrs.c_str(), static_cast<DWORD>(hdrs.size()),
                                   WINHTTP_NO_REQUEST_DATA, 0, 0, 0) &&
                WinHttpReceiveResponse(hReq, nullptr)) {
                DWORD status = 0, slen = sizeof(status);
                WinHttpQueryHeaders(hReq, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                    WINHTTP_HEADER_NAME_BY_INDEX, &status, &slen, WINHTTP_NO_HEADER_INDEX);
                if (out_status) *out_status = static_cast<int>(status);
                std::string body;
                DWORD avail = 0;
                while (WinHttpQueryDataAvailable(hReq, &avail) && avail > 0) {
                    std::string chunk(avail, '\0');
                    DWORD read = 0;
                    if (!WinHttpReadData(hReq, &chunk[0], avail, &read) || read == 0) break;
                    chunk.resize(read);
                    body += chunk;
                    if (body.size() > 512 * 1024) break;
                }
                if (out_body) *out_body = std::move(body);
                ok = true;
            }
            WinHttpCloseHandle(hReq);
        }
        WinHttpCloseHandle(hConnect);
    }
    WinHttpCloseHandle(hSession);
    return ok;
}

std::string PostLocalLlm(const std::string& base_url, const std::string& body_json) {
    if (!IsLocalLoopbackUrl(base_url)) return {};
    const ParsedHttpUrl u = ParseHttpUrl(base_url);
    if (!u.valid) return {};
    HINTERNET hSession = WinHttpOpen(L"Liana-Agent/0.43", WINHTTP_ACCESS_TYPE_NO_PROXY,
                                     WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!hSession) return {};
    WinHttpSetTimeouts(hSession, 1500, 1500, 4000, 12000);
    HINTERNET hConnect = WinHttpConnect(hSession, Utf8ToW(u.host).c_str(), u.port, 0);
    std::string resp;
    if (hConnect) {
        HINTERNET hReq = WinHttpOpenRequest(hConnect, L"POST", L"/v1/chat/completions",
                                            nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
        if (hReq) {
            const wchar_t* hdr = L"Content-Type: application/json\r\n";
            if (WinHttpSendRequest(hReq, hdr, static_cast<DWORD>(wcslen(hdr)),
                                   const_cast<char*>(body_json.data()),
                                   static_cast<DWORD>(body_json.size()),
                                   static_cast<DWORD>(body_json.size()), 0) &&
                WinHttpReceiveResponse(hReq, nullptr)) {
                DWORD avail = 0;
                while (WinHttpQueryDataAvailable(hReq, &avail) && avail > 0) {
                    std::string chunk(avail, '\0');
                    DWORD read = 0;
                    if (!WinHttpReadData(hReq, &chunk[0], avail, &read) || read == 0) break;
                    chunk.resize(read);
                    resp += chunk;
                    if (resp.size() > 256 * 1024) break;
                }
            }
            WinHttpCloseHandle(hReq);
        }
        WinHttpCloseHandle(hConnect);
    }
    WinHttpCloseHandle(hSession);
    return resp;
}

// ---- Rust CRDT 词频双向合并辅助 ----

std::mutex g_user_model_mutex;

// 只发布本机用户模型里的「词\t次数」行；接收端按「同名取较大」合并，重复同步不会膨胀
std::string BuildLocalCrdtWire() {
    LianaSyncStore* store = liana_sync_new();
    if (!store) return {};
    std::string tsv;
    {
        std::lock_guard<std::mutex> lock(g_user_model_mutex);
        ReadTextFileUtf8(GetUserModelPathUtf8(), &tsv);
    }
    const uint64_t now_ms = static_cast<uint64_t>(std::time(nullptr)) * 1000ULL;
    const std::string dev = GetLocalHostnameUtf8();
    for (const auto& e : ParsePlainWordFreqs(tsv)) {
        liana_sync_push_wordfreq(store, e.word.c_str(), e.word.c_str(), e.count, now_ms, dev.c_str());
    }
    const std::string wire = TakeStr(liana_sync_export_wire(store));
    liana_sync_free(store);
    return wire;
}

// 返回实际更新的词条数；@pair/@phrase 等扩展行原样保留
int MergeRemoteCrdtWireIntoUserModel(const std::string& remote_wire) {
    LianaSyncStore* store = liana_sync_new();
    if (!store) return -1;
    const int applied = liana_sync_apply_wire(store, remote_wire.c_str());
    const std::string remote_tsv = applied > 0 ? TakeStr(liana_sync_wordfreq_tsv(store)) : std::string();
    liana_sync_free(store);
    if (applied <= 0 || remote_tsv.empty()) return applied < 0 ? -1 : 0;

    int changed = 0;
    {
        std::lock_guard<std::mutex> lock(g_user_model_mutex);
        std::string local;
        ReadTextFileUtf8(GetUserModelPathUtf8(), &local);
        const std::string merged = MergeWordFreqMaxIntoUserModel(local, remote_tsv, &changed);
        if (changed > 0) WriteTextFileUtf8(GetUserModelPathUtf8(), merged);
    }
    if (changed > 0) NotifyLianaDictChanged();
    return changed;
}

// ---- PetLink v2 局域网安全信道 ----
// 握手（明文行，PSK 永不上线）：
//   C->S  LIANA2 <hex nonce_c>
//   S->C  LIANA2 <hex nonce_s> <hex HMAC(psk, server-proof|nc|ns)>
//   C->S  <hex HMAC(psk, client-proof|nc|ns)>
//   S->C  OK
// 之后每帧：4 字节大端长度 + AES-256-GCM(密文||16 字节 tag)；两个方向各用独立派生密钥与递增计数器 nonce。
// 请求帧 "CMD 参数\n正文"，应答帧 "OK\n正文" / "DENIED" / "ERR"；FILE_SEND 之后跟若干 ≤64KiB 数据帧。

bool SendAll(SOCKET s, const char* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        const int n = send(s, data + sent, static_cast<int>((std::min)(len - sent, static_cast<size_t>(65536))), 0);
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

bool SendLine(SOCKET s, const std::string& line) {
    const std::string buf = line + "\n";
    return SendAll(s, buf.data(), buf.size());
}

bool RecvLine(SOCKET s, std::string* out, size_t max_len = 512) {
    out->clear();
    char c = 0;
    while (out->size() < max_len) {
        const int n = recv(s, &c, 1, 0);
        if (n <= 0) return false;
        if (c == '\n') return true;
        if (c != '\r') out->push_back(c);
    }
    return false;
}

bool RecvExact(SOCKET s, std::string* out, size_t len) {
    out->assign(len, '\0');
    size_t got = 0;
    while (got < len) {
        const int n = recv(s, &(*out)[got], static_cast<int>((std::min)(len - got, static_cast<size_t>(65536))), 0);
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

// 恒定时间比对，防时序侧信道
bool ConstantTimeEqual(const std::string& a, const std::string& b) {
    if (a.size() != b.size()) return false;
    unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        diff |= static_cast<unsigned char>(a[i] ^ b[i]);
    }
    return diff == 0;
}

PUCHAR Bytes(std::string& s) { return reinterpret_cast<PUCHAR>(&s[0]); }

bool HmacSha256(std::string key, std::string data, std::string* out) {
    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    bool ok = false;
    if (BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr,
                                                   BCRYPT_ALG_HANDLE_HMAC_FLAG))) {
        if (BCRYPT_SUCCESS(BCryptCreateHash(alg, &hash, nullptr, 0, Bytes(key),
                                            static_cast<ULONG>(key.size()), 0))) {
            std::string digest(32, '\0');
            ok = BCRYPT_SUCCESS(BCryptHashData(hash, Bytes(data), static_cast<ULONG>(data.size()), 0)) &&
                 BCRYPT_SUCCESS(BCryptFinishHash(hash, Bytes(digest), 32, 0));
            if (ok) *out = std::move(digest);
            BCryptDestroyHash(hash);
        }
        BCryptCloseAlgorithmProvider(alg, 0);
    }
    SecureZeroMemory(&key[0], key.size());
    return ok;
}

class GcmKey {
public:
    GcmKey() = default;
    GcmKey(const GcmKey&) = delete;
    GcmKey& operator=(const GcmKey&) = delete;
    ~GcmKey() { Reset(); }

    bool Init(std::string key32) {
        Reset();
        bool ok = key32.size() == 32 &&
                  BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&alg_, BCRYPT_AES_ALGORITHM, nullptr, 0)) &&
                  BCRYPT_SUCCESS(BCryptSetProperty(
                      alg_, BCRYPT_CHAINING_MODE,
                      reinterpret_cast<PUCHAR>(const_cast<wchar_t*>(BCRYPT_CHAIN_MODE_GCM)),
                      static_cast<ULONG>(sizeof(BCRYPT_CHAIN_MODE_GCM)), 0)) &&
                  BCRYPT_SUCCESS(BCryptGenerateSymmetricKey(alg_, &key_, nullptr, 0, Bytes(key32), 32, 0));
        SecureZeroMemory(&key32[0], key32.size());
        if (!ok) Reset();
        return ok;
    }

    bool Seal(uint64_t counter, const std::string& pt, std::string* out) {
        if (!key_) return false;
        std::string nonce = PetLinkFrameNonce(counter);
        std::string tag(16, '\0');
        std::string in = pt.empty() ? std::string(1, '\0') : pt;
        std::string ct(in.size(), '\0');
        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
        BCRYPT_INIT_AUTH_MODE_INFO(info);
        info.pbNonce = Bytes(nonce);
        info.cbNonce = static_cast<ULONG>(nonce.size());
        info.pbTag = Bytes(tag);
        info.cbTag = static_cast<ULONG>(tag.size());
        ULONG written = 0;
        if (!BCRYPT_SUCCESS(BCryptEncrypt(key_, Bytes(in), static_cast<ULONG>(pt.size()), &info, nullptr, 0,
                                          Bytes(ct), static_cast<ULONG>(ct.size()), &written, 0))) {
            return false;
        }
        ct.resize(written);
        *out = ct + tag;
        return true;
    }

    bool Open(uint64_t counter, const std::string& ct_tag, std::string* out) {
        if (!key_ || ct_tag.size() < 16) return false;
        std::string nonce = PetLinkFrameNonce(counter);
        std::string tag = ct_tag.substr(ct_tag.size() - 16);
        const size_t ct_len = ct_tag.size() - 16;
        std::string ct = ct_len == 0 ? std::string(1, '\0') : ct_tag.substr(0, ct_len);
        std::string pt(ct.size(), '\0');
        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
        BCRYPT_INIT_AUTH_MODE_INFO(info);
        info.pbNonce = Bytes(nonce);
        info.cbNonce = static_cast<ULONG>(nonce.size());
        info.pbTag = Bytes(tag);
        info.cbTag = static_cast<ULONG>(tag.size());
        ULONG written = 0;
        if (!BCRYPT_SUCCESS(BCryptDecrypt(key_, Bytes(ct), static_cast<ULONG>(ct_len), &info, nullptr, 0,
                                          Bytes(pt), static_cast<ULONG>(pt.size()), &written, 0))) {
            return false;
        }
        pt.resize(written);
        *out = std::move(pt);
        return true;
    }

private:
    void Reset() {
        if (key_) BCryptDestroyKey(key_);
        if (alg_) BCryptCloseAlgorithmProvider(alg_, 0);
        key_ = nullptr;
        alg_ = nullptr;
    }

    BCRYPT_ALG_HANDLE alg_ = nullptr;
    BCRYPT_KEY_HANDLE key_ = nullptr;
};

class SecureChannel {
public:
    explicit SecureChannel(SOCKET s) : s_(s) {}

    bool HandshakeAsClient(const std::string& psk_hex) {
        std::string psk;
        if (!HexDecode(psk_hex, &psk) || psk.size() != 32) return false;
        std::string nc(kPetLinkNonceBytes, '\0');
        if (!RandomBytes(&nc[0], nc.size())) return false;
        if (!SendLine(s_, std::string(kPetLinkHelloTag) + " " + HexEncode(nc))) return false;

        std::string line;
        if (!RecvLine(s_, &line)) return false;
        const std::string prefix = std::string(kPetLinkHelloTag) + " ";
        if (line.rfind(prefix, 0) != 0) return false;
        const std::string rest = line.substr(prefix.size());
        const size_t sp = rest.find(' ');
        std::string ns, server_proof, expected;
        if (sp == std::string::npos || !HexDecode(rest.substr(0, sp), &ns) || ns.size() != kPetLinkNonceBytes ||
            !HexDecode(rest.substr(sp + 1), &server_proof) ||
            !HmacSha256(psk, PetLinkTranscript("server-proof", nc, ns), &expected) ||
            !ConstantTimeEqual(server_proof, expected)) {
            return false;
        }
        std::string client_proof;
        if (!HmacSha256(psk, PetLinkTranscript("client-proof", nc, ns), &client_proof) ||
            !SendLine(s_, HexEncode(client_proof)) || !RecvLine(s_, &line) || line != "OK") {
            return false;
        }
        return DeriveKeys(psk, nc, ns, false);
    }

    bool HandshakeAsServer(const std::string& psk_hex) {
        std::string psk;
        if (!HexDecode(psk_hex, &psk) || psk.size() != 32) return false;
        std::string line, nc;
        const std::string prefix = std::string(kPetLinkHelloTag) + " ";
        if (!RecvLine(s_, &line) || line.rfind(prefix, 0) != 0 || !HexDecode(line.substr(prefix.size()), &nc) ||
            nc.size() != kPetLinkNonceBytes) {
            return false;
        }
        std::string ns(kPetLinkNonceBytes, '\0');
        std::string server_proof, expected, client_proof;
        if (!RandomBytes(&ns[0], ns.size()) ||
            !HmacSha256(psk, PetLinkTranscript("server-proof", nc, ns), &server_proof) ||
            !SendLine(s_, prefix + HexEncode(ns) + " " + HexEncode(server_proof)) || !RecvLine(s_, &line) ||
            !HexDecode(line, &client_proof) ||
            !HmacSha256(psk, PetLinkTranscript("client-proof", nc, ns), &expected) ||
            !ConstantTimeEqual(client_proof, expected)) {
            SendLine(s_, "AUTH_FAIL");
            return false;
        }
        return SendLine(s_, "OK") && DeriveKeys(psk, nc, ns, true);
    }

    bool Send(const std::string& pt) {
        std::string ct;
        if (!ready_ || !tx_.Seal(tx_ctr_++, pt, &ct)) return false;
        const std::string frame = EncodeFrameLength(static_cast<uint32_t>(ct.size())) + ct;
        return SendAll(s_, frame.data(), frame.size());
    }

    bool Recv(std::string* pt, size_t max_plain) {
        std::string hdr, body;
        if (!ready_ || !RecvExact(s_, &hdr, 4)) return false;
        const uint32_t len = DecodeFrameLength(reinterpret_cast<const unsigned char*>(hdr.data()));
        if (len < 16 || len > (std::min)(max_plain, kPetLinkMaxFrameBytes) + 16) return false;
        return RecvExact(s_, &body, len) && rx_.Open(rx_ctr_++, body, pt);
    }

private:
    bool DeriveKeys(const std::string& psk, const std::string& nc, const std::string& ns, bool is_server) {
        std::string c2s, s2c;
        if (!HmacSha256(psk, PetLinkTranscript("key-c2s", nc, ns), &c2s) ||
            !HmacSha256(psk, PetLinkTranscript("key-s2c", nc, ns), &s2c)) {
            return false;
        }
        ready_ = is_server ? (tx_.Init(s2c) && rx_.Init(c2s)) : (tx_.Init(c2s) && rx_.Init(s2c));
        return ready_;
    }

    SOCKET s_;
    GcmKey tx_, rx_;
    uint64_t tx_ctr_ = 0;
    uint64_t rx_ctr_ = 0;
    bool ready_ = false;
};

std::pair<std::string, std::string> SplitHeadBody(const std::string& frame) {
    const size_t nl = frame.find('\n');
    if (nl == std::string::npos) return {frame, {}};
    return {frame.substr(0, nl), frame.substr(nl + 1)};
}

// ---- 全局状态 ----

enum class LinkMode {
    kAgent,
    kOpenFlow,
    kPetLink,
};

enum CtrlId : int {
    // Agent
    kAgClipEdit = 6101,
    kAgIntentLabel = 6102,
    kAgRunCmdBtn = 6103,
    kAgCleanUrlBtn = 6104,
    kAgSummarizeBtn = 6105,
    kAgCardBtn = 6106,
    kAgRefreshBtn = 6107,
    kAgOutputEdit = 6108,

    // OpenFlow
    kOfDeepLinkEdit = 6201,
    kOfParseBtn = 6202,
    kOfSiteEdit = 6203,
    kOfTokenEdit = 6204,
    kOfSyncBtn = 6205,
    kOfLogEdit = 6206,

    // PetLink
    kPlMyCodeEdit = 6301,
    kPlCopyCodeBtn = 6302,
    kPlRotateBtn = 6303,
    kPlListenChk = 6304,
    kPlAllowClipChk = 6305,
    kPlPeerCodeEdit = 6306,
    kPlSendClipBtn = 6307,
    kPlPullClipBtn = 6308,
    kPlSendFileBtn = 6309,
    kPlSyncCrdtBtn = 6310,
    kPlOpenInboxBtn = 6311,
    kPlStatusEdit = 6312,
};

struct LinkApp {
    HINSTANCE hinst = nullptr;
    HWND hwnd = nullptr;
    HFONT font = nullptr;
    LinkMode mode = LinkMode::kAgent;

    LianaConfig cfg;
    ClipboardIntent cur_intent;

    // PetLink 服务状态
    std::string my_psk;
    uint16_t my_port = kDefaultPetLinkPort;
    std::atomic<bool> server_running{false};
    std::atomic<bool> allow_clipboard{false};
    std::atomic<int> inbox_seq{1};
    SOCKET listen_sock = INVALID_SOCKET;
    std::thread server_thread;
    std::mutex client_mutex;
    SOCKET active_client = INVALID_SOCKET;
};

LinkApp g_link;

HWND MakeCtrl(const wchar_t* cls, const wchar_t* text, DWORD style,
              int x, int y, int w, int h, int id, DWORD ex_style = 0) {
    HWND c = CreateWindowExW(ex_style, cls, text, WS_CHILD | WS_VISIBLE | style,
                             x, y, w, h, g_link.hwnd,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                             g_link.hinst, nullptr);
    if (c && g_link.font) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(g_link.font), TRUE);
    return c;
}

std::string GetEditTextUtf8(HWND hwnd, int id) {
    HWND ed = GetDlgItem(hwnd, id);
    if (!ed) return {};
    const int len = GetWindowTextLengthW(ed);
    std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
    GetWindowTextW(ed, &ws[0], len + 1);
    ws.resize(static_cast<size_t>(len));
    return WToUtf8(ws);
}

void AppendLog(HWND hwnd, int edit_id, const std::string& line) {
    std::string cur = GetEditTextUtf8(hwnd, edit_id);
    if (!cur.empty()) cur += "\r\n";
    cur += line;
    SetDlgItemTextW(hwnd, edit_id, Utf8ToW(cur).c_str());
}

void RefreshAgentFromClipboard() {
    const std::string text = ReadClipboardUtf8(g_link.hwnd);
    SetDlgItemTextW(g_link.hwnd, kAgClipEdit, Utf8ToW(text).c_str());
    g_link.cur_intent = ClipboardActionClassifier::Classify(text);
    std::string label = "识别结果：" + g_link.cur_intent.summary_label;
    if (g_link.cur_intent.dangerous) {
        label += "  [⚠️ 高危：" + g_link.cur_intent.danger_reason + "]";
    }
    SetDlgItemTextW(g_link.hwnd, kAgIntentLabel, Utf8ToW(label).c_str());
}

void SetActiveClient(SOCKET s) {
    std::lock_guard<std::mutex> lock(g_link.client_mutex);
    g_link.active_client = s;
}

void StopPetLinkServer() {
    g_link.server_running = false;
    if (g_link.listen_sock != INVALID_SOCKET) {
        closesocket(g_link.listen_sock);
        g_link.listen_sock = INVALID_SOCKET;
    }
    {
        // 正在传输的连接也立即打断，避免关窗/换码时 UI 线程卡在 join 上
        std::lock_guard<std::mutex> lock(g_link.client_mutex);
        if (g_link.active_client != INVALID_SOCKET) shutdown(g_link.active_client, SD_BOTH);
    }
    if (g_link.server_thread.joinable()) {
        g_link.server_thread.join();
    }
}

void PostLinkNotify(WPARAM kind, const std::string& text) {
    auto* copy = new std::string(text);
    if (!PostMessageW(g_link.hwnd, kWmPetLinkNotify, kind, reinterpret_cast<LPARAM>(copy))) delete copy;
}

// 选一个收件箱里尚不存在的编号文件名：重启后序号从 1 开始也不会覆盖旧文件
std::string ReserveInboxPath(const std::string& raw_name) {
    const std::string dir = GetPetLinkInboxDirUtf8();
    for (int tries = 0; tries < 100000; ++tries) {
        const std::string dst = dir + "\\" + MakeNumberedInboxFileName(g_link.inbox_seq++, raw_name);
        if (GetFileAttributesW(Utf8ToW(dst).c_str()) == INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW(Utf8ToW(dst + ".part").c_str()) == INVALID_FILE_ATTRIBUTES) {
            return dst;
        }
    }
    return {};
}

void ServePetLinkRequest(SecureChannel& ch) {
    std::string frame;
    if (!ch.Recv(&frame, 2u * 1024u * 1024u + 512u)) return;
    const auto [head, body] = SplitHeadBody(frame);

    if (head == "CLIP_PUSH") {
        if (!g_link.allow_clipboard || body.empty() || body.size() > kPetLinkMaxClipboardBytes) {
            ch.Send("DENIED");
            return;
        }
        PostLinkNotify(1, body);
        ch.Send("OK");
    } else if (head == "CLIP_PULL") {
        if (!g_link.allow_clipboard) {
            ch.Send("DENIED");
            return;
        }
        std::string clip = ReadClipboardUtf8(nullptr);
        if (clip.size() > kPetLinkMaxClipboardBytes) {
            size_t cut = kPetLinkMaxClipboardBytes;
            while (cut > 0 && (static_cast<unsigned char>(clip[cut]) & 0xC0u) == 0x80u) --cut;
            clip.resize(cut);
        }
        ch.Send("OK\n" + clip);
    } else if (head.rfind("FILE_SEND ", 0) == 0) {
        const uint64_t fsz = std::strtoull(head.c_str() + 10, nullptr, 10);
        const std::string dst = (fsz > 0 && fsz <= kPetLinkMaxFileBytes) ? ReserveInboxPath(body) : std::string();
        if (dst.empty()) {
            ch.Send("DENIED");
            return;
        }
        const std::string part = dst + ".part";
        HANDLE f = CreateFileW(Utf8ToW(part).c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
                               FILE_ATTRIBUTE_NORMAL, nullptr);
        if (f == INVALID_HANDLE_VALUE || !ch.Send("READY")) {
            if (f != INVALID_HANDLE_VALUE) {
                CloseHandle(f);
                DeleteFileW(Utf8ToW(part).c_str());
            }
            return;
        }
        uint64_t remain = fsz;
        bool ok = true;
        std::string chunk;
        while (ok && remain > 0) {
            DWORD written = 0;
            ok = ch.Recv(&chunk, kPetLinkFileChunkBytes) && !chunk.empty() && chunk.size() <= remain &&
                 WriteFile(f, chunk.data(), static_cast<DWORD>(chunk.size()), &written, nullptr) &&
                 written == static_cast<DWORD>(chunk.size());
            if (ok) remain -= chunk.size();
        }
        CloseHandle(f);
        if (ok && MoveFileExW(Utf8ToW(part).c_str(), Utf8ToW(dst).c_str(), 0)) {
            ch.Send("OK");
            PostLinkNotify(2, "收到文件：" + dst.substr(dst.find_last_of('\\') + 1));
        } else {
            DeleteFileW(Utf8ToW(part).c_str());
            ch.Send("ERR");
        }
    } else if (head == "SYNC_CRDT") {
        const int merged = MergeRemoteCrdtWireIntoUserModel(body);
        ch.Send("OK\n" + BuildLocalCrdtWire());
        PostLinkNotify(2, "CRDT 词频双向同步完成（更新 " + std::to_string((std::max)(merged, 0)) + " 条）");
    } else {
        ch.Send("ERR");
    }
}

void StartPetLinkServer() {
    StopPetLinkServer();
    if (!IsValidPskHex(g_link.my_psk)) return;
    SOCKET ls = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (ls == INVALID_SOCKET) return;
    BOOL exclusive = TRUE;
    setsockopt(ls, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast<const char*>(&exclusive), sizeof(exclusive));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = INADDR_ANY;
    addr.sin_port = htons(g_link.my_port);
    if (bind(ls, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 || listen(ls, 4) != 0) {
        closesocket(ls);
        return;
    }
    g_link.listen_sock = ls;
    g_link.server_running = true;
    const std::string expected_psk = g_link.my_psk;

    g_link.server_thread = std::thread([ls, expected_psk]() {
        while (g_link.server_running) {
            sockaddr_in peer{};
            int plen = sizeof(peer);
            SOCKET cs = accept(ls, reinterpret_cast<sockaddr*>(&peer), &plen);
            if (cs == INVALID_SOCKET) break;
            SetActiveClient(cs);
            DWORD timeout_ms = 20000;
            setsockopt(cs, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeout_ms), sizeof(timeout_ms));
            setsockopt(cs, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&timeout_ms), sizeof(timeout_ms));
            {
                SecureChannel ch(cs);
                if (g_link.server_running && ch.HandshakeAsServer(expected_psk)) ServePetLinkRequest(ch);
            }
            SetActiveClient(INVALID_SOCKET);
            closesocket(cs);
        }
    });
}

SOCKET ConnectPetLinkPeer(const PetLinkPairCode& peer) {
    if (!peer.valid) return INVALID_SOCKET;
    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* res = nullptr;
    const std::string port_str = std::to_string(peer.port);
    if (getaddrinfo(peer.host.c_str(), port_str.c_str(), &hints, &res) != 0 || !res) return INVALID_SOCKET;
    SOCKET s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (s != INVALID_SOCKET) {
        DWORD timeout_ms = 8000;
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeout_ms), sizeof(timeout_ms));
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&timeout_ms), sizeof(timeout_ms));
        if (connect(s, res->ai_addr, static_cast<int>(res->ai_addrlen)) != 0) {
            closesocket(s);
            s = INVALID_SOCKET;
        }
    }
    freeaddrinfo(res);
    return s;
}

void RefreshMyPairCodeUi() {
    PetLinkPairCode code;
    code.host = DetectLanIpv4();
    code.port = g_link.my_port;
    code.psk_hex = g_link.my_psk;
    code.device_name = GetLocalHostnameUtf8();
    SetDlgItemTextW(g_link.hwnd, kPlMyCodeEdit, Utf8ToW(EncodePetLinkPairCode(code)).c_str());
}

LRESULT CALLBACK LinkWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            g_link.hwnd = hwnd;
            if (g_link.mode == LinkMode::kAgent) {
                MakeCtrl(L"STATIC", Utf8ToW("当前剪贴板内容（只在内存分析，不落盘不上传）：").c_str(), 0, 16, 12, 460, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_MULTILINE | WS_VSCROLL | ES_AUTOVSCROLL,
                         16, 36, 560, 86, kAgClipEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"STATIC", L"", 0, 16, 130, 560, 22, kAgIntentLabel);
                MakeCtrl(L"BUTTON", Utf8ToW("▶ 终端运行命令").c_str(), BS_PUSHBUTTON, 16, 160, 128, 30, kAgRunCmdBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("🔗 净化/打开链接").c_str(), BS_PUSHBUTTON, 152, 160, 130, 30, kAgCleanUrlBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("🤖 本机 AI 摘要").c_str(), BS_PUSHBUTTON, 290, 160, 126, 30, kAgSummarizeBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("🪪 排成卡片 HTML").c_str(), BS_PUSHBUTTON, 424, 160, 152, 30, kAgCardBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("刷新剪贴板").c_str(), BS_PUSHBUTTON, 16, 198, 108, 26, kAgRefreshBtn);
                MakeCtrl(L"EDIT", L"", ES_MULTILINE | ES_READONLY | WS_VSCROLL | WS_BORDER,
                         16, 232, 560, 150, kAgOutputEdit);
                AddClipboardFormatListener(hwnd);
                RefreshAgentFromClipboard();
            } else if (g_link.mode == LinkMode::kOpenFlow) {
                MakeCtrl(L"STATIC", Utf8ToW("OpenFlow 只读知识库同步（严格单向 openflow_to_liana_readonly，绝不回传输入）：").c_str(),
                         0, 16, 12, 560, 22, 0);
                MakeCtrl(L"STATIC", Utf8ToW("粘贴深链 (liana://connect?site=...&code=ofp_...)：").c_str(), 0, 16, 42, 360, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_AUTOHSCROLL, 16, 64, 444, 26, kOfDeepLinkEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("解析深链").c_str(), BS_PUSHBUTTON, 468, 64, 108, 26, kOfParseBtn);

                MakeCtrl(L"STATIC", Utf8ToW("站点地址：").c_str(), 0, 16, 102, 84, 22, 0);
                MakeCtrl(L"EDIT", L"", ES_AUTOHSCROLL, 104, 98, 472, 26, kOfSiteEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"STATIC", Utf8ToW("只读令牌：").c_str(), 0, 16, 136, 84, 22, 0);
                MakeCtrl(L"EDIT", L"", ES_AUTOHSCROLL, 104, 132, 356, 26, kOfTokenEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("立即只读同步").c_str(), BS_DEFPUSHBUTTON, 468, 132, 108, 26, kOfSyncBtn);
                MakeCtrl(L"EDIT", L"", ES_MULTILINE | ES_READONLY | WS_VSCROLL | WS_BORDER,
                         16, 170, 560, 190, kOfLogEdit);
            } else {
                MakeCtrl(L"STATIC", Utf8ToW("本机配对码（Windows / Mac / iPhone 通用，256-bit PSK，密钥不上网）：").c_str(),
                         0, 16, 12, 560, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_READONLY | ES_AUTOHSCROLL, 16, 36, 360, 26, kPlMyCodeEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("复制配对码").c_str(), BS_PUSHBUTTON, 384, 36, 92, 26, kPlCopyCodeBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("撤销换码").c_str(), BS_PUSHBUTTON, 484, 36, 92, 26, kPlRotateBtn);

                MakeCtrl(L"BUTTON", Utf8ToW("开启局域网接收服务（松萝收件箱）").c_str(), BS_AUTOCHECKBOX, 16, 72, 270, 22, kPlListenChk);
                MakeCtrl(L"BUTTON", Utf8ToW("允许已配对设备双向读写文字剪贴板").c_str(), BS_AUTOCHECKBOX, 296, 72, 280, 22, kPlAllowClipChk);

                MakeCtrl(L"STATIC", Utf8ToW("对端配对码（Windows 本机码，或 Mac 收件箱的 Windows 配对码）：").c_str(), 0, 16, 104, 560, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_AUTOHSCROLL, 16, 126, 560, 26, kPlPeerCodeEdit, WS_EX_CLIENTEDGE);

                MakeCtrl(L"BUTTON", Utf8ToW("推送剪贴板").c_str(), BS_PUSHBUTTON, 16, 162, 106, 30, kPlSendClipBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("拉取剪贴板").c_str(), BS_PUSHBUTTON, 130, 162, 106, 30, kPlPullClipBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("发送文件...").c_str(), BS_PUSHBUTTON, 244, 162, 106, 30, kPlSendFileBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("CRDT 词频同步").c_str(), BS_DEFPUSHBUTTON, 358, 162, 114, 30, kPlSyncCrdtBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("打开收件箱").c_str(), BS_PUSHBUTTON, 480, 162, 96, 30, kPlOpenInboxBtn);

                MakeCtrl(L"EDIT", L"", ES_MULTILINE | ES_READONLY | WS_VSCROLL | WS_BORDER,
                         16, 204, 560, 174, kPlStatusEdit);

                g_link.my_psk = GenerateRandomPskHex();
                RefreshMyPairCodeUi();
                AppendLog(hwnd, kPlStatusEdit, "收件箱目录：" + GetPetLinkInboxDirUtf8());
                AppendLog(hwnd, kPlStatusEdit, "协议 PetLink v2：配对密钥不上网，双向 HMAC 认证 + AES-256-GCM 加密；兼容 Windows 与 Mac 收件箱。");
                if (g_link.my_psk.empty()) AppendLog(hwnd, kPlStatusEdit, "系统随机数生成失败，无法开启接收服务。");
            }
            return 0;
        }

        case WM_CLIPBOARDUPDATE:
            if (g_link.mode == LinkMode::kAgent) RefreshAgentFromClipboard();
            return 0;

        case kWmPetLinkNotify: {
            auto* payload = reinterpret_cast<std::string*>(lp);
            if (payload) {
                if (wp == 1) {
                    CopyUtf8ToClipboard(hwnd, *payload);
                    AppendLog(hwnd, kPlStatusEdit, "已接收对端文字并写入本机剪贴板（" + std::to_string(payload->size()) + " 字节）");
                } else {
                    AppendLog(hwnd, kPlStatusEdit, *payload);
                }
                delete payload;
            }
            return 0;
        }

        case WM_COMMAND: {
            const int id = LOWORD(wp);
            if (g_link.mode == LinkMode::kAgent) {
                if (id == kAgRefreshBtn) {
                    RefreshAgentFromClipboard();
                    return 0;
                }
                if (id == kAgRunCmdBtn) {
                    const std::string txt = GetEditTextUtf8(hwnd, kAgClipEdit);
                    const auto intent = ClipboardActionClassifier::Classify(txt);
                    if (intent.kind != ClipboardIntentKind::kShellCommand) {
                        MessageBoxW(hwnd, Utf8ToW("当前内容未识别为终端命令。").c_str(),
                                    Utf8ToW("松萝剪贴板助手").c_str(), MB_OK | MB_ICONINFORMATION);
                        return 0;
                    }
                    if (intent.dangerous) {
                        const std::string warn =
                            "⚠️ 高危命令警告：" + intent.danger_reason + "\n\n命令：\n" + intent.normalized +
                            "\n\n确认要在 PowerShell 中运行吗？";
                        if (MessageBoxW(hwnd, Utf8ToW(warn).c_str(), Utf8ToW("高危命令二次确认").c_str(),
                                        MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2) != IDYES) {
                            return 0;
                        }
                    }
                    const std::wstring args = L"-NoLogo -NoExit -EncodedCommand " + PowerShellEncodedCommand(intent.normalized);
                    ShellExecuteW(hwnd, L"open", L"powershell.exe", args.c_str(), nullptr, SW_SHOWNORMAL);
                    return 0;
                }
                if (id == kAgCleanUrlBtn) {
                    const std::string txt = GetEditTextUtf8(hwnd, kAgClipEdit);
                    const auto intent = ClipboardActionClassifier::Classify(txt);
                    if (intent.kind == ClipboardIntentKind::kWebUrl) {
                        CopyUtf8ToClipboard(hwnd, intent.normalized);
                        SetDlgItemTextW(hwnd, kAgOutputEdit, Utf8ToW("已净化追踪参数并复制：\r\n" + intent.normalized).c_str());
                        ShellExecuteW(hwnd, L"open", Utf8ToW(intent.normalized).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                    }
                    return 0;
                }
                if (id == kAgSummarizeBtn) {
                    const std::string txt = GetEditTextUtf8(hwnd, kAgClipEdit);
                    const std::string req = BuildChatCompletionRequest(
                        "请用简洁中文 3 句话总结以下内容的核心要点，不废话。", txt, 180, 0.2);
                    const std::string resp = PostLocalLlm(g_link.cfg.ai_server_url, req);
                    const std::string out = ParseChatCompletionContent(resp);
                    SetDlgItemTextW(hwnd, kAgOutputEdit,
                                    Utf8ToW(out.empty() ? "本机 llama-server 未启动（" + g_link.cfg.ai_server_url + "）" : out).c_str());
                    return 0;
                }
                if (id == kAgCardBtn) {
                    const std::string txt = GetEditTextUtf8(hwnd, kAgClipEdit);
                    const std::string html = TakeStr(liana_card_html(txt.c_str(), "Liana Windows"));
                    if (!html.empty()) {
                        const std::string path = GetStagingShelfDirUtf8() + "\\liana-card.html";
                        WriteTextFileUtf8(path, html);
                        SetDlgItemTextW(hwnd, kAgOutputEdit, Utf8ToW("已生成自包含卡片 HTML 并打开：\r\n" + path).c_str());
                        ShellExecuteW(hwnd, L"open", Utf8ToW(path).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                    }
                    return 0;
                }
            } else if (g_link.mode == LinkMode::kOpenFlow) {
                if (id == kOfParseBtn) {
                    const auto dl = ParseOpenFlowDeepLink(GetEditTextUtf8(hwnd, kOfDeepLinkEdit));
                    if (!dl.valid) {
                        AppendLog(hwnd, kOfLogEdit, "深链格式无效（需为 liana://connect?site=https://...&code=ofp_...）");
                    } else {
                        SetDlgItemTextW(hwnd, kOfSiteEdit, Utf8ToW(dl.site_url).c_str());
                        SetDlgItemTextW(hwnd, kOfTokenEdit, Utf8ToW(dl.code).c_str());
                        AppendLog(hwnd, kOfLogEdit, "已解析 OpenFlow 只读连接：" + dl.site_url);
                    }
                    return 0;
                }
                if (id == kOfSyncBtn) {
                    std::string site = GetEditTextUtf8(hwnd, kOfSiteEdit);
                    while (!site.empty() && site.back() == '/') site.pop_back();
                    const std::string token = GetEditTextUtf8(hwnd, kOfTokenEdit);
                    if (!IsAllowedOpenFlowSite(site)) {
                        AppendLog(hwnd, kOfLogEdit, "站点地址需为 https://，或局域网/本机的 http://（只读令牌不得明文发往公网）。");
                        return 0;
                    }
                    const std::string url = site + "/api/plugin/connector-liana/kb-sync";
                    int status = 0;
                    std::string body;
                    if (!HttpGetUtf8(url, token, "", &status, &body)) {
                        AppendLog(hwnd, kOfLogEdit, "连接 OpenFlow 失败：" + url);
                        return 0;
                    }
                    if (status == 304) {
                        AppendLog(hwnd, kOfLogEdit, "知识库未变化（HTTP 304），跳过写入。");
                        return 0;
                    }
                    const auto bundle = ParseOpenFlowBundleJson(body);
                    if (!bundle.valid) {
                        AppendLog(hwnd, kOfLogEdit, "同步被拒绝：" + bundle.error);
                        return 0;
                    }
                    const std::string dst = GetUserDictsDirUtf8() + "\\openflow-kb.tsv";
                    WriteTextFileUtf8(dst, FormatOpenFlowDictTsv(bundle));
                    NotifyLianaDictChanged();
                    AppendLog(hwnd, kOfLogEdit,
                              "同步成功！写入 " + std::to_string(bundle.terms.size()) +
                              " 条术语到 openflow-kb.tsv 并触发词库热重载。");
                    return 0;
                }
            } else {
                if (id == kPlCopyCodeBtn) {
                    CopyUtf8ToClipboard(hwnd, GetEditTextUtf8(hwnd, kPlMyCodeEdit));
                    AppendLog(hwnd, kPlStatusEdit, "已复制本机配对码到剪贴板。");
                    return 0;
                }
                if (id == kPlRotateBtn) {
                    const bool was_running = g_link.server_running;
                    StopPetLinkServer();
                    g_link.my_psk = GenerateRandomPskHex();
                    RefreshMyPairCodeUi();
                    if (g_link.my_psk.empty()) {
                        AppendLog(hwnd, kPlStatusEdit, "系统随机数生成失败，已停止接收服务，请重试。");
                        return 0;
                    }
                    if (was_running) StartPetLinkServer();
                    AppendLog(hwnd, kPlStatusEdit, "已撤销旧配对并生成全新 256-bit PSK。");
                    return 0;
                }
                if (id == kPlListenChk) {
                    const bool on = (SendMessageW(GetDlgItem(hwnd, kPlListenChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                    if (on) {
                        StartPetLinkServer();
                        AppendLog(hwnd, kPlStatusEdit, g_link.server_running
                                                           ? ("局域网接收已启动，监听端口 " + std::to_string(g_link.my_port))
                                                           : "启动监听端口失败。");
                    } else {
                        StopPetLinkServer();
                        AppendLog(hwnd, kPlStatusEdit, "局域网接收已停止。");
                    }
                    return 0;
                }
                if (id == kPlAllowClipChk) {
                    g_link.allow_clipboard =
                        (SendMessageW(GetDlgItem(hwnd, kPlAllowClipChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                    return 0;
                }
                if (id == kPlOpenInboxBtn) {
                    ShellExecuteW(hwnd, L"open", Utf8ToW(GetPetLinkInboxDirUtf8()).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                    return 0;
                }
                if (id == kPlSendClipBtn || id == kPlPullClipBtn || id == kPlSendFileBtn || id == kPlSyncCrdtBtn) {
                    const auto peer = DecodePetLinkPairCode(GetEditTextUtf8(hwnd, kPlPeerCodeEdit));
                    if (!peer.valid) {
                        AppendLog(hwnd, kPlStatusEdit, "对端配对码格式无效。");
                        return 0;
                    }
                    std::wstring file_path;
                    if (id == kPlSendFileBtn) {
                        wchar_t fbuf[MAX_PATH]{};
                        OPENFILENAMEW ofn{};
                        ofn.lStructSize = sizeof(ofn);
                        ofn.hwndOwner = hwnd;
                        ofn.lpstrFilter = L"All Files (*.*)\0*.*\0";
                        ofn.lpstrFile = fbuf;
                        ofn.nMaxFile = MAX_PATH;
                        ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
                        if (!GetOpenFileNameW(&ofn)) return 0;
                        file_path = fbuf;
                    }
                    SOCKET s = ConnectPetLinkPeer(peer);
                    if (s == INVALID_SOCKET) {
                        AppendLog(hwnd, kPlStatusEdit, "无法连接到对端：" + peer.host + ":" + std::to_string(peer.port));
                        return 0;
                    }
                    SecureChannel ch(s);
                    if (!ch.HandshakeAsClient(peer.psk_hex)) {
                        AppendLog(hwnd, kPlStatusEdit, "配对认证失败：对端配对码已更换，或对端不是松萝 PetLink v2 设备。");
                        closesocket(s);
                        return 0;
                    }
                    std::string resp;
                    if (id == kPlSendClipBtn) {
                        std::string clip = ReadClipboardUtf8(hwnd);
                        if (clip.size() > kPetLinkMaxClipboardBytes) {
                            size_t cut = kPetLinkMaxClipboardBytes;
                            while (cut > 0 && (static_cast<unsigned char>(clip[cut]) & 0xC0u) == 0x80u) --cut;
                            clip.resize(cut);
                        }
                        const bool ok = ch.Send("CLIP_PUSH\n" + clip) && ch.Recv(&resp, 64);
                        AppendLog(hwnd, kPlStatusEdit, "推送剪贴板结果：" + (ok ? resp : std::string("连接中断")));
                    } else if (id == kPlPullClipBtn) {
                        if (ch.Send("CLIP_PULL") && ch.Recv(&resp, kPetLinkMaxClipboardBytes + 8) &&
                            resp.rfind("OK\n", 0) == 0) {
                            const std::string payload = resp.substr(3);
                            CopyUtf8ToClipboard(hwnd, payload);
                            AppendLog(hwnd, kPlStatusEdit, "已拉取对端剪贴板（" + std::to_string(payload.size()) + " 字节）");
                        } else {
                            AppendLog(hwnd, kPlStatusEdit, "拉取剪贴板失败或被对端拒绝（需对端勾选允许剪贴板）。");
                        }
                    } else if (id == kPlSendFileBtn) {
                        HANDLE f = CreateFileW(file_path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                               FILE_ATTRIBUTE_NORMAL, nullptr);
                        LARGE_INTEGER li{};
                        if (f == INVALID_HANDLE_VALUE || !GetFileSizeEx(f, &li) || li.QuadPart <= 0 ||
                            static_cast<uint64_t>(li.QuadPart) > kPetLinkMaxFileBytes) {
                            AppendLog(hwnd, kPlStatusEdit, "文件无法读取，或为空/超过 200MiB 上限。");
                        } else {
                            const uint64_t fsz = static_cast<uint64_t>(li.QuadPart);
                            const std::string safe = SanitizeInboxFileName(WToUtf8(file_path));
                            bool ok = ch.Send("FILE_SEND " + std::to_string(fsz) + "\n" + safe) && ch.Recv(&resp, 64) &&
                                      resp == "READY";
                            std::vector<char> chunk(kPetLinkFileChunkBytes);
                            uint64_t remain = fsz;
                            while (ok && remain > 0) {
                                DWORD read = 0;
                                ok = ReadFile(f, chunk.data(), static_cast<DWORD>(chunk.size()), &read, nullptr) && read > 0 &&
                                     read <= remain && ch.Send(std::string(chunk.data(), read));
                                if (ok) remain -= read;
                            }
                            ok = ok && ch.Recv(&resp, 64) && resp == "OK";
                            AppendLog(hwnd, kPlStatusEdit, "发送文件 " + safe + "：" + (ok ? "对端已保存" : "失败或被拒绝"));
                        }
                        if (f != INVALID_HANDLE_VALUE) CloseHandle(f);
                    } else {
                        if (ch.Send("SYNC_CRDT\n" + BuildLocalCrdtWire()) && ch.Recv(&resp, 2u * 1024u * 1024u + 8u) &&
                            resp.rfind("OK\n", 0) == 0) {
                            const int merged = MergeRemoteCrdtWireIntoUserModel(resp.substr(3));
                            AppendLog(hwnd, kPlStatusEdit,
                                      "双向 CRDT 词频同步成功，本机更新 " + std::to_string((std::max)(merged, 0)) + " 条。");
                        } else {
                            AppendLog(hwnd, kPlStatusEdit, "CRDT 同步失败。");
                        }
                    }
                    closesocket(s);
                    return 0;
                }
            }
            break;
        }

        case WM_DESTROY:
            if (g_link.mode == LinkMode::kAgent) RemoveClipboardFormatListener(hwnd);
            StopPetLinkServer();
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

}  // namespace

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR lpCmdLine, int nCmdShow) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WSADATA wsa{};
    WSAStartup(MAKEWORD(2, 2), &wsa);

    g_link.hinst = hInstance;
    g_link.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());

    const std::string arg = lpCmdLine ? WToUtf8(lpCmdLine) : std::string();
    if (arg.find("--openflow") != std::string::npos) g_link.mode = LinkMode::kOpenFlow;
    else if (arg.find("--petlink") != std::string::npos) g_link.mode = LinkMode::kPetLink;
    else g_link.mode = LinkMode::kAgent;

    NONCLIENTMETRICSW ncm{};
    ncm.cbSize = sizeof(ncm);
    if (SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0)) {
        g_link.font = CreateFontIndirectW(&ncm.lfMessageFont);
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = LinkWndProc;
    wc.hInstance = hInstance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wc.lpszClassName = kLinkWindowClass;
    RegisterClassExW(&wc);

    const std::string title =
        (g_link.mode == LinkMode::kOpenFlow)
            ? "松萝 · OpenFlow 只读知识库同步"
            : ((g_link.mode == LinkMode::kPetLink) ? "松萝 · 跨端双向收件箱与 CRDT 同步 (PetLink)"
                                                   : "松萝 · 剪贴板意图助手（复制即动作）");
    HWND hwnd = CreateWindowExW(0, kLinkWindowClass, Utf8ToW(title).c_str(),
                                WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                                CW_USEDEFAULT, CW_USEDEFAULT, 608, 434,
                                nullptr, nullptr, hInstance, nullptr);
    if (hwnd) {
        ShowWindow(hwnd, nCmdShow);
        UpdateWindow(hwnd);
        SetForegroundWindow(hwnd);
    }

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_link.font) DeleteObject(g_link.font);
    WSACleanup();
    return 0;
}
