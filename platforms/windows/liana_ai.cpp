// Liana Windows 本地 AI 模型管理与离线语音/同传/代码口述中心（liana-ai.exe）
//
// 严格遵循 ADR-0004：
// - 零云端 API：全部推理走本机 127.0.0.1 llama-server / whisper-cli / Windows 离线语音
// - 模型仅在用户点击后从 HuggingFace 公开权重下载，并经 BCrypt SHA-256 完整校验
// - 支持 --models / --voice / --interpret-en / --interpret-ja
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#include <commctrl.h>
#include <mmsystem.h>
#include <shellapi.h>
#include <winhttp.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "ai_core.h"
#include "config.h"
#include "liana.h"

namespace {

using namespace liana;

constexpr wchar_t kAiWindowClass[] = L"LianaAiStudioClass";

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

std::string TakeStr(char* p) {
    if (!p) return {};
    std::string s(p);
    liana_free_string(p);
    return s;
}

bool FileExistsUtf8(const std::string& path) {
    const DWORD attr = GetFileAttributesW(Utf8ToW(path).c_str());
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

uint64_t GetSystemRamMb() {
    MEMORYSTATUSEX ms{};
    ms.dwLength = sizeof(ms);
    if (GlobalMemoryStatusEx(&ms)) {
        return static_cast<uint64_t>(ms.ullTotalPhys / (1024ULL * 1024ULL));
    }
    return 16384;
}

std::string FindLocalBinary(HINSTANCE hinst, const wchar_t* exe_name) {
    const std::string dir = GetModuleDirUtf8(hinst);
    if (!dir.empty()) {
        const std::string local = dir + "\\" + WToUtf8(exe_name);
        if (FileExistsUtf8(local)) return local;
    }
    wchar_t found[MAX_PATH]{};
    if (SearchPathW(nullptr, exe_name, nullptr, MAX_PATH, found, nullptr) > 0) {
        return WToUtf8(found);
    }
    return {};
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

// ---- BCrypt SHA-256 校验 ----

std::string ComputeFileSha256Hex(const std::string& path_utf8) {
    HANDLE f = CreateFileW(Utf8ToW(path_utf8).c_str(), GENERIC_READ, FILE_SHARE_READ,
                           nullptr, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    if (f == INVALID_HANDLE_VALUE) return {};

    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    std::string hex;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) == 0) {
        DWORD obj_len = 0, cb = 0, hash_len = 0;
        BCryptGetProperty(alg, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&obj_len), sizeof(obj_len), &cb, 0);
        BCryptGetProperty(alg, BCRYPT_HASH_LENGTH, reinterpret_cast<PUCHAR>(&hash_len), sizeof(hash_len), &cb, 0);
        std::vector<UCHAR> obj(obj_len);
        std::vector<UCHAR> digest(hash_len);
        if (BCryptCreateHash(alg, &hash, obj.data(), obj_len, nullptr, 0, 0) == 0) {
            std::vector<UCHAR> buf(65536);
            DWORD read = 0;
            bool ok = true;
            while (ReadFile(f, buf.data(), static_cast<DWORD>(buf.size()), &read, nullptr) && read > 0) {
                if (BCryptHashData(hash, buf.data(), read, 0) != 0) {
                    ok = false;
                    break;
                }
            }
            if (ok && BCryptFinishHash(hash, digest.data(), hash_len, 0) == 0) {
                static const char kHex[] = "0123456789abcdef";
                hex.reserve(digest.size() * 2);
                for (UCHAR b : digest) {
                    hex.push_back(kHex[b >> 4]);
                    hex.push_back(kHex[b & 0x0F]);
                }
            }
            BCryptDestroyHash(hash);
        }
        BCryptCloseAlgorithmProvider(alg, 0);
    }
    CloseHandle(f);
    return hex;
}

// ---- WinHTTP 本机环回 POST（严格校验 127.0.0.1 / localhost） ----

std::string PostLocalLlmJson(const std::string& base_url,
                             const std::string& path_suffix,
                             const std::string& body_json) {
    if (!IsLocalLoopbackUrl(base_url)) return {};
    const ParsedHttpUrl parsed = ParseHttpUrl(base_url);
    if (!parsed.valid) return {};

    HINTERNET hSession = WinHttpOpen(L"Liana-LocalAI/0.43", WINHTTP_ACCESS_TYPE_NO_PROXY,
                                     WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!hSession) return {};
    WinHttpSetTimeouts(hSession, 1500, 1500, 4000, 12000);
    HINTERNET hConnect = WinHttpConnect(hSession, Utf8ToW(parsed.host).c_str(), parsed.port, 0);
    std::string resp;
    if (hConnect) {
        std::string full_path = parsed.path;
        if (!full_path.empty() && full_path.back() == '/') full_path.pop_back();
        full_path += path_suffix;
        HINTERNET hReq = WinHttpOpenRequest(
            hConnect, L"POST", Utf8ToW(full_path).c_str(),
            nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES,
            parsed.is_https ? WINHTTP_FLAG_SECURE : 0);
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

// ---- WinHTTP 下载开源模型并校验 SHA-256 ----

bool DownloadUrlToFile(const std::string& url, const std::string& dst_path, std::string* err_out) {
    const ParsedHttpUrl u = ParseHttpUrl(url);
    if (!u.valid || !u.is_https) {
        if (err_out) *err_out = "仅允许 HTTPS 下载官方开源模型";
        return false;
    }
    HINTERNET hSession = WinHttpOpen(L"Liana-ModelStore/0.43", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                                     WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!hSession) return false;
    HINTERNET hConnect = WinHttpConnect(hSession, Utf8ToW(u.host).c_str(), u.port, 0);
    bool ok = false;
    if (hConnect) {
        HINTERNET hReq = WinHttpOpenRequest(hConnect, L"GET", Utf8ToW(u.path).c_str(),
                                            nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES,
                                            WINHTTP_FLAG_SECURE);
        if (hReq) {
            DWORD redir = WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS;
            WinHttpSetOption(hReq, WINHTTP_OPTION_REDIRECT_POLICY, &redir, sizeof(redir));
            if (WinHttpSendRequest(hReq, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) &&
                WinHttpReceiveResponse(hReq, nullptr)) {
                DWORD status = 0, slen = sizeof(status);
                WinHttpQueryHeaders(hReq, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                    WINHTTP_HEADER_NAME_BY_INDEX, &status, &slen, WINHTTP_NO_HEADER_INDEX);
                if (status >= 200 && status < 300) {
                    const std::string tmp = dst_path + ".part";
                    HANDLE f = CreateFileW(Utf8ToW(tmp).c_str(), GENERIC_WRITE, 0, nullptr,
                                           CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
                    if (f != INVALID_HANDLE_VALUE) {
                        std::vector<char> buf(65536);
                        DWORD read = 0;
                        ok = true;
                        while (WinHttpReadData(hReq, buf.data(), static_cast<DWORD>(buf.size()), &read) && read > 0) {
                            DWORD written = 0;
                            if (!WriteFile(f, buf.data(), read, &written, nullptr) || written != read) {
                                ok = false;
                                break;
                            }
                        }
                        CloseHandle(f);
                        if (ok) {
                            MoveFileExW(Utf8ToW(tmp).c_str(), Utf8ToW(dst_path).c_str(), MOVEFILE_REPLACE_EXISTING);
                        } else {
                            DeleteFileW(Utf8ToW(tmp).c_str());
                        }
                    }
                } else if (err_out) {
                    *err_out = "HTTP 状态码 " + std::to_string(status);
                }
            } else if (err_out) {
                *err_out = "无法连接到模型下载源";
            }
            WinHttpCloseHandle(hReq);
        }
        WinHttpCloseHandle(hConnect);
    }
    WinHttpCloseHandle(hSession);
    return ok;
}

// ---- Win32 原生 16kHz PCM WAV 录音器 ----

class WaveRecorder {
public:
    bool Start() {
        if (recording_) return false;
        pcm_.clear();
        WAVEFORMATEX fmt{};
        fmt.wFormatTag = WAVE_FORMAT_PCM;
        fmt.nChannels = 1;
        fmt.nSamplesPerSec = 16000;
        fmt.wBitsPerSample = 16;
        fmt.nBlockAlign = 2;
        fmt.nAvgBytesPerSec = 32000;

        if (waveInOpen(&hwi_, WAVE_MAPPER, &fmt,
                       reinterpret_cast<DWORD_PTR>(&WaveRecorder::Callback),
                       reinterpret_cast<DWORD_PTR>(this), CALLBACK_FUNCTION) != MMSYSERR_NOERROR) {
            return false;
        }
        recording_ = true;
        for (int i = 0; i < 4; ++i) {
            bufs_[i].assign(8192, 0);
            std::memset(&hdrs_[i], 0, sizeof(WAVEHDR));
            hdrs_[i].lpData = bufs_[i].data();
            hdrs_[i].dwBufferLength = static_cast<DWORD>(bufs_[i].size());
            waveInPrepareHeader(hwi_, &hdrs_[i], sizeof(WAVEHDR));
            waveInAddBuffer(hwi_, &hdrs_[i], sizeof(WAVEHDR));
        }
        waveInStart(hwi_);
        return true;
    }

    bool StopAndWriteWav(const std::string& wav_path) {
        if (!recording_) return false;
        recording_ = false;
        waveInStop(hwi_);
        waveInReset(hwi_);
        for (int i = 0; i < 4; ++i) {
            waveInUnprepareHeader(hwi_, &hdrs_[i], sizeof(WAVEHDR));
        }
        waveInClose(hwi_);
        hwi_ = nullptr;
        if (pcm_.empty()) return false;

        // 写出标准 16kHz 16-bit mono PCM WAV 头
        const uint32_t data_bytes = static_cast<uint32_t>(pcm_.size());
        const uint32_t riff_size = 36u + data_bytes;
        std::vector<char> wav;
        wav.reserve(44 + pcm_.size());
        auto put4 = [&](const char* tag) { wav.insert(wav.end(), tag, tag + 4); };
        auto put_u32 = [&](uint32_t v) {
            for (int k = 0; k < 4; ++k) wav.push_back(static_cast<char>((v >> (k * 8)) & 0xFFu));
        };
        auto put_u16 = [&](uint16_t v) {
            wav.push_back(static_cast<char>(v & 0xFFu));
            wav.push_back(static_cast<char>((v >> 8) & 0xFFu));
        };
        put4("RIFF"); put_u32(riff_size); put4("WAVE");
        put4("fmt "); put_u32(16); put_u16(1); put_u16(1);
        put_u32(16000); put_u32(32000); put_u16(2); put_u16(16);
        put4("data"); put_u32(data_bytes);
        wav.insert(wav.end(), pcm_.begin(), pcm_.end());

        HANDLE f = CreateFileW(Utf8ToW(wav_path).c_str(), GENERIC_WRITE, 0, nullptr,
                               CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (f == INVALID_HANDLE_VALUE) return false;
        DWORD written = 0;
        const BOOL ok = WriteFile(f, wav.data(), static_cast<DWORD>(wav.size()), &written, nullptr);
        CloseHandle(f);
        return ok != FALSE && written == wav.size();
    }

    bool IsRecording() const { return recording_; }

private:
    static void CALLBACK Callback(HWAVEIN hwi, UINT uMsg, DWORD_PTR dwInstance, DWORD_PTR dwParam1, DWORD_PTR) {
        auto* self = reinterpret_cast<WaveRecorder*>(dwInstance);
        if (!self || uMsg != WIM_DATA) return;
        auto* hdr = reinterpret_cast<WAVEHDR*>(dwParam1);
        if (hdr && hdr->dwBytesRecorded > 0 && self->pcm_.size() < 4 * 1024 * 1024) {
            self->pcm_.insert(self->pcm_.end(), hdr->lpData, hdr->lpData + hdr->dwBytesRecorded);
        }
        if (self->recording_) {
            waveInAddBuffer(hwi, hdr, sizeof(WAVEHDR));
        }
    }

    HWAVEIN hwi_ = nullptr;
    bool recording_ = false;
    WAVEHDR hdrs_[4]{};
    std::vector<char> bufs_[4];
    std::vector<char> pcm_;
};

std::string RunOfflineSpeechRecognition(HINSTANCE hinst,
                                        const LianaConfig& cfg,
                                        const std::string& wav_path) {
    const std::string out_txt = GetAppDataDirUtf8() + "\\.voice_out.txt";
    DeleteFileW(Utf8ToW(out_txt).c_str());

    // 1. 优先本机 whisper-cli.exe + 已下载 Whisper 模型
    const std::string whisper = FindLocalBinary(hinst, L"whisper-cli.exe");
    const std::string model_path = cfg.ai_speech_model.empty()
                                       ? (GetAiModelsDirUtf8() + "\\ggml-base.bin")
                                       : (GetAiModelsDirUtf8() + "\\" + cfg.ai_speech_model);
    if (!whisper.empty() && FileExistsUtf8(model_path)) {
        const std::string prefix = GetAppDataDirUtf8() + "\\.voice_out";
        std::wstring cmd = L"\"" + Utf8ToW(whisper) + L"\" -m \"" + Utf8ToW(model_path) +
                           L"\" -f \"" + Utf8ToW(wav_path) + L"\" -l zh -nt -otxt -of \"" +
                           Utf8ToW(prefix) + L"\"";
        STARTUPINFOW si{};
        si.cb = sizeof(si);
        si.dwFlags = STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_HIDE;
        PROCESS_INFORMATION pi{};
        std::vector<wchar_t> buf(cmd.begin(), cmd.end());
        buf.push_back(L'\0');
        if (CreateProcessW(nullptr, buf.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                           nullptr, nullptr, &si, &pi)) {
            WaitForSingleObject(pi.hProcess, 15000);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
        }
        std::string txt;
        if (ReadTextFileUtf8(prefix + ".txt", &txt)) {
            DeleteFileW(Utf8ToW(prefix + ".txt").c_str());
            return txt;
        }
    }

    // 2. 兜底：Windows 内置纯离线 System.Speech.Recognition（不联网）
    const std::wstring ps =
        L"Add-Type -AssemblyName System.Speech;"
        L"$r = New-Object System.Speech.Recognition.SpeechRecognitionEngine;"
        L"$r.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar));"
        L"$r.SetInputToWaveFile('" + Utf8ToW(wav_path) + L"');"
        L"$res = $r.Recognize();"
        L"if ($res) { [IO.File]::WriteAllText('" + Utf8ToW(out_txt) + L"', $res.Text, [Text.Encoding]::UTF8) }";
    std::wstring cmd = L"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \"" + ps + L"\"";
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> buf(cmd.begin(), cmd.end());
    buf.push_back(L'\0');
    if (CreateProcessW(nullptr, buf.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                       nullptr, nullptr, &si, &pi)) {
        WaitForSingleObject(pi.hProcess, 12000);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    std::string txt;
    ReadTextFileUtf8(out_txt, &txt);
    DeleteFileW(Utf8ToW(out_txt).c_str());
    return txt;
}

// ---- 应用状态 ----

enum class AiMode {
    kModels,
    kVoice,
};

enum CtrlId : int {
    // Models tab/view
    kModRamLabel = 5101,
    kModList = 5102,
    kModDownloadBtn = 5103,
    kModActivateBtn = 5104,
    kModDeleteBtn = 5105,
    kModTestLlmBtn = 5106,
    kModRerankChk = 5107,
    kModUrlEdit = 5108,
    kModSaveBtn = 5109,
    kModStatusLabel = 5110,

    // Voice view
    kVoiceRecordBtn = 5201,
    kVoiceCodeChk = 5202,
    kVoiceLangCombo = 5203,
    kVoiceRawEdit = 5204,
    kVoiceOutEdit = 5205,
    kVoiceTransformBtn = 5206,
    kVoiceCopyBtn = 5207,
    kVoicePunctBase = 5210,  // 5 buttons
};

struct AiApp {
    HINSTANCE hinst = nullptr;
    HWND hwnd = nullptr;
    HFONT font = nullptr;
    AiMode mode = AiMode::kModels;

    LianaConfig cfg;
    std::vector<AiModelSpec> catalog;
    std::vector<AiRecommendation> recs;
    WaveRecorder recorder;
    DevDictationState dev_state;
};

AiApp g_ai;

HWND MakeCtrl(const wchar_t* cls, const wchar_t* text, DWORD style,
              int x, int y, int w, int h, int id, DWORD ex_style = 0) {
    HWND c = CreateWindowExW(ex_style, cls, text, WS_CHILD | WS_VISIBLE | style,
                             x, y, w, h, g_ai.hwnd,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                             g_ai.hinst, nullptr);
    if (c && g_ai.font) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(g_ai.font), TRUE);
    return c;
}

void RefreshModelsList() {
    const uint64_t ram_mb = GetSystemRamMb();
    const std::string llama_bin = FindLocalBinary(g_ai.hinst, L"llama-server.exe");
    const std::string whisper_bin = FindLocalBinary(g_ai.hinst, L"whisper-cli.exe");
    char hdr[320]{};
    std::snprintf(hdr, sizeof(hdr),
                  "本机内存：%.1f GB  |  llama-server：%s  |  whisper-cli：%s（零云 API）",
                  static_cast<double>(ram_mb) / 1024.0,
                  llama_bin.empty() ? "未检测到" : "已就绪",
                  whisper_bin.empty() ? "未检测到" : "已就绪");
    SetDlgItemTextW(g_ai.hwnd, kModRamLabel, Utf8ToW(hdr).c_str());

    HWND lb = GetDlgItem(g_ai.hwnd, kModList);
    if (!lb) return;
    SendMessageW(lb, LB_RESETCONTENT, 0, 0);
    const std::string dir = GetAiModelsDirUtf8();
    for (const auto& m : g_ai.catalog) {
        const bool downloaded = FileExistsUtf8(dir + "\\" + m.file);
        bool recommended = false;
        for (const auto& r : g_ai.recs) {
            if (r.model_id == m.id) { recommended = true; break; }
        }
        const bool active = (g_ai.cfg.ai_assist_model == m.file || g_ai.cfg.ai_speech_model == m.file);
        char row[320]{};
        std::snprintf(row, sizeof(row), "%s%s%s (%s %s · %llu MB · 需 %u MB RAM) — %s",
                      active ? "[使用中] " : (downloaded ? "[已下载] " : "[未下载] "),
                      recommended ? "★推荐 " : "",
                      m.name.c_str(), m.params.c_str(), m.quant.c_str(),
                      static_cast<unsigned long long>(m.size_bytes / (1024ULL * 1024ULL)),
                      m.ram_mb, m.note.c_str());
        SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(row).c_str()));
    }
}

void ApplyVoicePipelineToOutput() {
    HWND raw_ed = GetDlgItem(g_ai.hwnd, kVoiceRawEdit);
    if (!raw_ed) return;
    const int len = GetWindowTextLengthW(raw_ed);
    std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
    GetWindowTextW(raw_ed, &ws[0], len + 1);
    ws.resize(static_cast<size_t>(len));
    std::string text = WToUtf8(ws);

    const bool code_mode = (SendMessageW(GetDlgItem(g_ai.hwnd, kVoiceCodeChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
    if (code_mode) {
        g_ai.dev_state = DevDictationState{};
        text = DevDictation::Process(text, g_ai.dev_state);
    }

    const int lang_sel = static_cast<int>(SendMessageW(GetDlgItem(g_ai.hwnd, kVoiceLangCombo), CB_GETCURSEL, 0, 0));
    const std::string target = (lang_sel == 1) ? "en" : ((lang_sel == 2) ? "ja" : "off");
    if (target != "off" && !text.empty()) {
        const std::string req = BuildTranslateRequest(text, target, 160);
        const std::string resp = PostLocalLlmJson(g_ai.cfg.ai_server_url, "/v1/chat/completions", req);
        const std::string translated = ParseChatCompletionContent(resp);
        if (!translated.empty()) {
            text = translated;
        }
    }
    SetDlgItemTextW(g_ai.hwnd, kVoiceOutEdit, Utf8ToW(text).c_str());
}

LRESULT CALLBACK AiWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            g_ai.hwnd = hwnd;
            if (g_ai.mode == AiMode::kModels) {
                MakeCtrl(L"STATIC", L"", 0, 16, 12, 590, 22, kModRamLabel);
                MakeCtrl(L"LISTBOX", L"", WS_BORDER | WS_VSCROLL | WS_HSCROLL,
                         16, 40, 590, 190, kModList, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("下载并校验 SHA-256").c_str(), BS_DEFPUSHBUTTON, 16, 238, 155, 30, kModDownloadBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("设为当前模型").c_str(), BS_PUSHBUTTON, 180, 238, 115, 30, kModActivateBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("删除本地模型").c_str(), BS_PUSHBUTTON, 304, 238, 115, 30, kModDeleteBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("测试本机 LLM 连通性").c_str(), BS_PUSHBUTTON, 428, 238, 178, 30, kModTestLlmBtn);

                MakeCtrl(L"BUTTON", Utf8ToW("启用长句停顿本机 AI 重排（>=6 字且 margin>=3.0 才换首位）").c_str(),
                         BS_AUTOCHECKBOX, 16, 282, 560, 22, kModRerankChk);
                SendMessageW(GetDlgItem(hwnd, kModRerankChk), BM_SETCHECK,
                             g_ai.cfg.ai_rerank_enabled ? BST_CHECKED : BST_UNCHECKED, 0);

                MakeCtrl(L"STATIC", Utf8ToW("本机 llama-server 地址（仅限 127.0.0.1）：").c_str(), 0, 16, 316, 250, 22, 0);
                MakeCtrl(L"EDIT", Utf8ToW(g_ai.cfg.ai_server_url).c_str(), ES_AUTOHSCROLL,
                         270, 312, 220, 26, kModUrlEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("保存配置").c_str(), BS_PUSHBUTTON, 500, 312, 106, 26, kModSaveBtn);
                MakeCtrl(L"STATIC", Utf8ToW("提示：模型存放在 %APPDATA%\\Liana\\models\\，全部推理纯本机离线执行。").c_str(),
                         0, 16, 350, 590, 22, kModStatusLabel);

                g_ai.catalog = ParseAiCatalogJson(TakeStr(liana_ai_catalog_json()));
                g_ai.recs = ParseAiRecommendJson(TakeStr(liana_ai_recommend_json(GetSystemRamMb())));
                RefreshModelsList();
            } else {
                MakeCtrl(L"BUTTON", Utf8ToW("🎤 开始录音（本机离线）").c_str(), BS_DEFPUSHBUTTON, 16, 14, 175, 32, kVoiceRecordBtn);
                MakeCtrl(L"BUTTON", Utf8ToW("代码模式口述（驼峰/蛇形/符号词）").c_str(),
                         BS_AUTOCHECKBOX, 204, 18, 240, 24, kVoiceCodeChk);
                SendMessageW(GetDlgItem(hwnd, kVoiceCodeChk), BM_SETCHECK,
                             g_ai.cfg.voice_code_mode ? BST_CHECKED : BST_UNCHECKED, 0);

                HWND lang_cb = MakeCtrl(L"COMBOBOX", L"", CBS_DROPDOWNLIST, 452, 16, 130, 120, kVoiceLangCombo);
                SendMessageW(lang_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW("原文中文").c_str()));
                SendMessageW(lang_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW("同传 · 英文").c_str()));
                SendMessageW(lang_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW("同传 · 日文").c_str()));
                int sel = (g_ai.cfg.voice_interpret_lang == "en") ? 1 : ((g_ai.cfg.voice_interpret_lang == "ja") ? 2 : 0);
                SendMessageW(lang_cb, CB_SETCURSEL, sel, 0);

                MakeCtrl(L"STATIC", Utf8ToW("识别原文（也可直接输入测试代码口述或离线同传）：").c_str(), 0, 16, 56, 460, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_MULTILINE | WS_VSCROLL | ES_AUTOVSCROLL,
                         16, 78, 566, 92, kVoiceRawEdit, WS_EX_CLIENTEDGE);
                MakeCtrl(L"BUTTON", Utf8ToW("转换 / 翻译").c_str(), BS_PUSHBUTTON, 16, 178, 120, 28, kVoiceTransformBtn);

                MakeCtrl(L"STATIC", Utf8ToW("输出结果：").c_str(), 0, 16, 214, 120, 20, 0);
                MakeCtrl(L"EDIT", L"", ES_MULTILINE | WS_VSCROLL | ES_AUTOVSCROLL,
                         16, 236, 566, 92, kVoiceOutEdit, WS_EX_CLIENTEDGE);

                const auto& puncts = VoicePunctuationLabels();
                for (size_t i = 0; i < puncts.size(); ++i) {
                    MakeCtrl(L"BUTTON", Utf8ToW(puncts[i]).c_str(), BS_PUSHBUTTON,
                             16 + static_cast<int>(i) * 66, 338, 58, 28, kVoicePunctBase + static_cast<int>(i));
                }
                MakeCtrl(L"BUTTON", Utf8ToW("复制到剪贴板").c_str(), BS_PUSHBUTTON, 442, 338, 140, 28, kVoiceCopyBtn);
            }
            return 0;
        }

        case WM_COMMAND: {
            const int id = LOWORD(wp);
            if (g_ai.mode == AiMode::kModels) {
                if (id == kModDownloadBtn) {
                    const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kModList), LB_GETCURSEL, 0, 0));
                    if (sel < 0 || sel >= static_cast<int>(g_ai.catalog.size())) return 0;
                    const auto& m = g_ai.catalog[static_cast<size_t>(sel)];
                    const std::string dst = GetAiModelsDirUtf8() + "\\" + m.file;
                    SetDlgItemTextW(hwnd, kModStatusLabel, Utf8ToW("正在下载 " + m.name + "，请稍候...").c_str());
                    UpdateWindow(hwnd);
                    std::string err;
                    if (!DownloadUrlToFile(m.url, dst, &err)) {
                        SetDlgItemTextW(hwnd, kModStatusLabel, Utf8ToW("下载失败：" + err).c_str());
                        return 0;
                    }
                    const std::string actual = ComputeFileSha256Hex(dst);
                    if (!m.sha256.empty() && actual != m.sha256) {
                        DeleteFileW(Utf8ToW(dst).c_str());
                        SetDlgItemTextW(hwnd, kModStatusLabel, Utf8ToW("SHA-256 校验失败，已自动删除不完整文件！").c_str());
                        return 0;
                    }
                    SetDlgItemTextW(hwnd, kModStatusLabel, Utf8ToW("下载并校验 SHA-256 成功：" + m.file).c_str());
                    RefreshModelsList();
                    return 0;
                }
                if (id == kModActivateBtn) {
                    const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kModList), LB_GETCURSEL, 0, 0));
                    if (sel < 0 || sel >= static_cast<int>(g_ai.catalog.size())) return 0;
                    const auto& m = g_ai.catalog[static_cast<size_t>(sel)];
                    if (m.Supports("speech")) g_ai.cfg.ai_speech_model = m.file;
                    else g_ai.cfg.ai_assist_model = m.file;
                    SaveConfigToPath(GetConfigFilePathUtf8(), g_ai.cfg);
                    NotifyLianaConfigChanged();
                    RefreshModelsList();
                    return 0;
                }
                if (id == kModDeleteBtn) {
                    const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kModList), LB_GETCURSEL, 0, 0));
                    if (sel < 0 || sel >= static_cast<int>(g_ai.catalog.size())) return 0;
                    const auto& m = g_ai.catalog[static_cast<size_t>(sel)];
                    DeleteFileW(Utf8ToW(GetAiModelsDirUtf8() + "\\" + m.file).c_str());
                    RefreshModelsList();
                    return 0;
                }
                if (id == kModTestLlmBtn) {
                    const std::string req = BuildTranslateRequest("松萝输入法在本地离线运行。", "en", 64);
                    const std::string resp = PostLocalLlmJson(g_ai.cfg.ai_server_url, "/v1/chat/completions", req);
                    const std::string out = ParseChatCompletionContent(resp);
                    if (out.empty()) {
                        MessageBoxW(hwnd,
                                    Utf8ToW("未连接到本机 llama-server（" + g_ai.cfg.ai_server_url + "）。\n请启动本地 llama-server 后重试。").c_str(),
                                    Utf8ToW("本机 LLM 自检").c_str(), MB_OK | MB_ICONINFORMATION);
                    } else {
                        MessageBoxW(hwnd, Utf8ToW("本机推理连通成功！\n测试译文：" + out).c_str(),
                                    Utf8ToW("本机 LLM 自检").c_str(), MB_OK | MB_ICONINFORMATION);
                    }
                    return 0;
                }
                if (id == kModSaveBtn) {
                    HWND ed = GetDlgItem(hwnd, kModUrlEdit);
                    const int len = GetWindowTextLengthW(ed);
                    std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
                    GetWindowTextW(ed, &ws[0], len + 1);
                    ws.resize(static_cast<size_t>(len));
                    const std::string url = WToUtf8(ws);
                    if (!IsLocalLoopbackUrl(url)) {
                        MessageBoxW(hwnd, Utf8ToW("遵循本地隐私铁律（ADR-0004），仅允许填写 127.0.0.1 或 localhost 地址。").c_str(),
                                    Utf8ToW("松萝本地 AI").c_str(), MB_OK | MB_ICONWARNING);
                        return 0;
                    }
                    g_ai.cfg.ai_server_url = url;
                    g_ai.cfg.ai_rerank_enabled =
                        (SendMessageW(GetDlgItem(hwnd, kModRerankChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                    SaveConfigToPath(GetConfigFilePathUtf8(), g_ai.cfg);
                    NotifyLianaConfigChanged();
                    SetDlgItemTextW(hwnd, kModStatusLabel, Utf8ToW("本地 AI 配置已保存。").c_str());
                    return 0;
                }
            } else {
                if (id == kVoiceRecordBtn) {
                    if (!g_ai.recorder.IsRecording()) {
                        if (g_ai.recorder.Start()) {
                            SetDlgItemTextW(hwnd, kVoiceRecordBtn, Utf8ToW("⏹ 停止并离线识别").c_str());
                        } else {
                            MessageBoxW(hwnd, Utf8ToW("无法打开默认麦克风设备。").c_str(),
                                        Utf8ToW("松萝离线语音").c_str(), MB_OK | MB_ICONWARNING);
                        }
                    } else {
                        SetDlgItemTextW(hwnd, kVoiceRecordBtn, Utf8ToW("🎤 开始录音（本机离线）").c_str());
                        const std::string wav = GetAppDataDirUtf8() + "\\.voice_rec.wav";
                        if (g_ai.recorder.StopAndWriteWav(wav)) {
                            const std::string text = RunOfflineSpeechRecognition(g_ai.hinst, g_ai.cfg, wav);
                            DeleteFileW(Utf8ToW(wav).c_str());
                            SetDlgItemTextW(hwnd, kVoiceRawEdit, Utf8ToW(text).c_str());
                            ApplyVoicePipelineToOutput();
                        }
                    }
                    return 0;
                }
                if (id == kVoiceTransformBtn || id == kVoiceCodeChk) {
                    g_ai.cfg.voice_code_mode =
                        (SendMessageW(GetDlgItem(hwnd, kVoiceCodeChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                    ApplyVoicePipelineToOutput();
                    return 0;
                }
                if (id >= kVoicePunctBase && id < kVoicePunctBase + 5) {
                    HWND ed = GetDlgItem(hwnd, kVoiceOutEdit);
                    const int len = GetWindowTextLengthW(ed);
                    std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
                    GetWindowTextW(ed, &ws[0], len + 1);
                    ws.resize(static_cast<size_t>(len));
                    const std::string final_text = ApplyVoicePunctuation(WToUtf8(ws), id - kVoicePunctBase);
                    if (!final_text.empty()) {
                        CopyUtf8ToClipboard(hwnd, final_text);
                        SetDlgItemTextW(hwnd, kVoiceOutEdit, Utf8ToW(final_text).c_str());
                    }
                    return 0;
                }
                if (id == kVoiceCopyBtn) {
                    HWND ed = GetDlgItem(hwnd, kVoiceOutEdit);
                    const int len = GetWindowTextLengthW(ed);
                    std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
                    GetWindowTextW(ed, &ws[0], len + 1);
                    ws.resize(static_cast<size_t>(len));
                    CopyUtf8ToClipboard(hwnd, WToUtf8(ws));
                    return 0;
                }
            }
            break;
        }

        case WM_DESTROY:
            if (g_ai.recorder.IsRecording()) {
                const std::string wav = GetAppDataDirUtf8() + "\\.voice_rec.wav";
                g_ai.recorder.StopAndWriteWav(wav);
                DeleteFileW(Utf8ToW(wav).c_str());
            }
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
    INITCOMMONCONTROLSEX icc{sizeof(icc), ICC_STANDARD_CLASSES};
    InitCommonControlsEx(&icc);

    g_ai.hinst = hInstance;
    g_ai.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());

    const std::string arg = lpCmdLine ? WToUtf8(lpCmdLine) : std::string();
    if (arg.find("--voice") != std::string::npos) {
        g_ai.mode = AiMode::kVoice;
    } else if (arg.find("--interpret-en") != std::string::npos) {
        g_ai.mode = AiMode::kVoice;
        g_ai.cfg.voice_interpret_lang = "en";
    } else if (arg.find("--interpret-ja") != std::string::npos) {
        g_ai.mode = AiMode::kVoice;
        g_ai.cfg.voice_interpret_lang = "ja";
    } else {
        g_ai.mode = AiMode::kModels;
    }

    NONCLIENTMETRICSW ncm{};
    ncm.cbSize = sizeof(ncm);
    if (SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0)) {
        g_ai.font = CreateFontIndirectW(&ncm.lfMessageFont);
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = AiWndProc;
    wc.hInstance = hInstance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wc.lpszClassName = kAiWindowClass;
    RegisterClassExW(&wc);

    const std::string title = (g_ai.mode == AiMode::kModels)
                                  ? "松萝本地 AI 模型与长句重排中心（零云 API）"
                                  : "松萝本机离线语音 / 同声传译 / 代码口述";
    const int w = (g_ai.mode == AiMode::kModels) ? 634 : 610;
    const int h = (g_ai.mode == AiMode::kModels) ? 420 : 416;

    HWND hwnd = CreateWindowExW(0, kAiWindowClass, Utf8ToW(title).c_str(),
                                WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                                CW_USEDEFAULT, CW_USEDEFAULT, w, h,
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

    if (g_ai.font) DeleteObject(g_ai.font);
    return 0;
}
