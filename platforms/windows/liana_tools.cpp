// Liana Windows 桌面效率工具集（liana-tools.exe）
//
// 统一承载 6 项对标 macOS 桌面效率层的独立原生 Win32 界面：
//   --quick     Ctrl+` 9 宫格快捷功能面板（1..9 直达，Esc 关闭）
//   --clipboard 剪贴板历史窗（WM_CLIPBOARDUPDATE 监听、敏感串自动过滤、搜索/置顶/一键复制）
//   --shelf     临时暂存架（7 天自动清理、剪贴板截图保存 PNG、一键打开暂存文件夹）
//   --feed      喂食学习窗（粘贴文本 / 导文档 / Windows 原生离线 OCR → 术语提炼 → 注入知你营养库）
//   --privacy   权限与知你隐私账本中心（逐条查看/忘记营养词、开关学习与剪贴板、本地离线自检）
//   --update    手动检查 GitHub Releases 新版本（WinHTTP 按需查询，绝不后台静默联网）
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <commctrl.h>
#include <commdlg.h>
#include <gdiplus.h>
#include <shellapi.h>
#include <winhttp.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <string>
#include <vector>

#include "config.h"
#include "liana.h"
#include "pet_core.h"
#include "productivity_core.h"

namespace {

using namespace liana;

constexpr wchar_t kQuickClass[] = L"LianaQuickPanelClass";
constexpr wchar_t kToolsClass[] = L"LianaToolsWindowClass";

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

int64_t NowUnix() {
    return static_cast<int64_t>(std::time(nullptr));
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

bool FindPngEncoderClsid(CLSID* out_clsid) {
    UINT num = 0, size = 0;
    Gdiplus::GetImageEncodersSize(&num, &size);
    if (size == 0) return false;
    std::vector<BYTE> buf(size);
    auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
    if (Gdiplus::GetImageEncoders(num, size, info) != Gdiplus::Ok) return false;
    for (UINT i = 0; i < num; ++i) {
        if (info[i].MimeType && wcscmp(info[i].MimeType, L"image/png") == 0) {
            *out_clsid = info[i].Clsid;
            return true;
        }
    }
    return false;
}

bool SaveClipboardBitmapToPng(HWND owner, const std::string& dst_utf8) {
    if (!IsClipboardFormatAvailable(CF_BITMAP)) return false;
    if (!OpenClipboard(owner)) return false;
    HBITMAP hbmp = static_cast<HBITMAP>(GetClipboardData(CF_BITMAP));
    if (!hbmp) {
        CloseClipboard();
        return false;
    }
    CLSID png_clsid{};
    bool ok = false;
    if (FindPngEncoderClsid(&png_clsid)) {
        Gdiplus::Bitmap bmp(hbmp, nullptr);
        if (bmp.GetLastStatus() == Gdiplus::Ok) {
            ok = (bmp.Save(Utf8ToW(dst_utf8).c_str(), &png_clsid, nullptr) == Gdiplus::Ok);
        }
    }
    CloseClipboard();
    return ok;
}

// ---- 暂存架扫描与 7 天自动清理 ----

int64_t FileTimeToUnix(const FILETIME& ft) {
    ULARGE_INTEGER ui{};
    ui.LowPart = ft.dwLowDateTime;
    ui.HighPart = ft.dwHighDateTime;
    if (ui.QuadPart < 116444736000000000ULL) return 0;
    return static_cast<int64_t>((ui.QuadPart - 116444736000000000ULL) / 10000000ULL);
}

std::vector<ShelfEntry> ScanAndCleanShelf(int* cleaned_count) {
    const std::string dir = GetStagingShelfDirUtf8();
    const std::wstring pattern = Utf8ToW(dir + "\\*");
    WIN32_FIND_DATAW fd{};
    HANDLE h = FindFirstFileW(pattern.c_str(), &fd);
    std::vector<ShelfEntry> all;
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
            ShelfEntry e;
            e.name = WToUtf8(fd.cFileName);
            e.modified_unix = FileTimeToUnix(fd.ftLastWriteTime);
            ULARGE_INTEGER sz{};
            sz.LowPart = fd.nFileSizeLow;
            sz.HighPart = fd.nFileSizeHigh;
            e.size_bytes = sz.QuadPart;
            all.push_back(std::move(e));
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }

    const auto expired = StagingShelfPolicy::FilterExpiredNames(all, NowUnix());
    int removed = 0;
    for (const auto& name : expired) {
        if (DeleteFileW(Utf8ToW(dir + "\\" + name).c_str())) ++removed;
    }
    if (cleaned_count) *cleaned_count = removed;

    std::vector<ShelfEntry> live;
    for (const auto& e : all) {
        if (std::find(expired.begin(), expired.end(), e.name) == expired.end()) {
            live.push_back(e);
        }
    }
    std::sort(live.begin(), live.end(), [](const ShelfEntry& a, const ShelfEntry& b) {
        return a.modified_unix > b.modified_unix;
    });
    return live;
}

// ---- Windows 原生 WinRT 离线 OCR（零联网，借 PowerShell 调用 Windows.Media.Ocr.OcrEngine） ----

std::string RunWindowsOfflineOcr(const std::string& png_path_utf8) {
    const std::string out_txt = GetAppDataDirUtf8() + "\\.ocr_out.txt";
    DeleteFileW(Utf8ToW(out_txt).c_str());

    const std::wstring ps_script =
        L"$ErrorActionPreference='Stop';"
        L"Add-Type -AssemblyName System.Runtime.WindowsRuntime;"
        L"[void][Windows.Storage.StorageFile,Windows.Storage,ContentType=WindowsRuntime];"
        L"[void][Windows.Graphics.Imaging.BitmapDecoder,Windows.Graphics.Imaging,ContentType=WindowsRuntime];"
        L"[void][Windows.Media.Ocr.OcrEngine,Windows.Media.Ocr,ContentType=WindowsRuntime];"
        L"function Await($op,$res){"
        L"  $m=([System.WindowsRuntimeSystemExtensions].GetMethods()|?{$_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'})[0].MakeGenericMethod($res);"
        L"  $t=$m.Invoke($null,@($op));$t.Wait();return $t.Result;"
        L"}"
        L"$f=Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync('" + Utf8ToW(png_path_utf8) + L"')) ([Windows.Storage.StorageFile]);"
        L"$s=Await ($f.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream]);"
        L"$d=Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($s)) ([Windows.Graphics.Imaging.BitmapDecoder]);"
        L"$b=Await ($d.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap]);"
        L"$e=[Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages();"
        L"$r=Await ($e.RecognizeAsync($b)) ([Windows.Media.Ocr.OcrResult]);"
        L"[IO.File]::WriteAllText('" + Utf8ToW(out_txt) + L"',$r.Text,[Text.Encoding]::UTF8);";

    std::wstring cmd = L"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \"" + ps_script + L"\"";
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> cmd_buf(cmd.begin(), cmd.end());
    cmd_buf.push_back(L'\0');
    if (CreateProcessW(nullptr, cmd_buf.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                       nullptr, nullptr, &si, &pi)) {
        WaitForSingleObject(pi.hProcess, 12000);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }

    std::string text;
    ReadTextFileUtf8(out_txt, &text);
    DeleteFileW(Utf8ToW(out_txt).c_str());
    return text;
}

// ---- 营养库会话读写（通过 liana-ffi） ----

struct NutritionItemView {
    std::string term;
    std::string source;
    int strength = 1;
};

LianaSession* CreateNutritionSession(HINSTANCE hinst) {
    const std::string base_dict = GetBundledBaseDictPathUtf8(hinst);
    const std::string user_dicts = GetUserDictsDirUtf8();
    LianaSession* s = liana_new_with_dict_layers(
        "pinyin",
        base_dict.empty() ? nullptr : base_dict.c_str(),
        user_dicts.empty() ? nullptr : user_dicts.c_str());
    if (!s) s = liana_new("pinyin");
    if (s) {
        std::string tsv;
        if (ReadTextFileUtf8(GetNutritionPathUtf8(), &tsv) && !tsv.empty()) {
            liana_nutrition_import(s, tsv.c_str());
        }
    }
    return s;
}

void PersistNutritionSession(LianaSession* s) {
    if (!s) return;
    const std::string tsv = TakeStr(liana_nutrition_export(s));
    WriteTextFileUtf8(GetNutritionPathUtf8(), tsv);
    NotifyLianaDictChanged();
}

std::vector<NutritionItemView> ParseNutritionTsvForDisplay(const std::string& tsv) {
    std::vector<NutritionItemView> out;
    size_t pos = 0;
    while (pos < tsv.size()) {
        size_t nl = tsv.find('\n', pos);
        if (nl == std::string::npos) nl = tsv.size();
        std::string line = tsv.substr(pos, nl - pos);
        pos = nl + 1;
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty() || line[0] == '#') continue;
        // term \t keys \t source \t strength \t addedAt
        std::vector<std::string> cols;
        size_t cstart = 0;
        while (true) {
            size_t tab = line.find('\t', cstart);
            if (tab == std::string::npos) {
                cols.push_back(line.substr(cstart));
                break;
            }
            cols.push_back(line.substr(cstart, tab - cstart));
            cstart = tab + 1;
        }
        if (cols.size() >= 4 && !cols[0].empty()) {
            NutritionItemView v;
            v.term = cols[0];
            v.source = cols[2];
            v.strength = std::atoi(cols[3].c_str());
            if (v.strength < 1) v.strength = 1;
            out.push_back(std::move(v));
        }
    }
    return out;
}

// ---- WinHTTP 手动检查最新 GitHub Release ----

std::string FetchLatestReleaseJsonHttp() {
    HINTERNET hSession = WinHttpOpen(L"Liana-Windows/0.43", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                                     WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!hSession) return {};
    HINTERNET hConnect = WinHttpConnect(hSession, L"api.github.com", INTERNET_DEFAULT_HTTPS_PORT, 0);
    if (!hConnect) {
        WinHttpCloseHandle(hSession);
        return {};
    }
    HINTERNET hReq = WinHttpOpenRequest(
        hConnect, L"GET", L"/repos/sevenaaaaaaaaa/liana/releases/latest",
        nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE);
    std::string body;
    if (hReq) {
        const wchar_t* hdr = L"Accept: application/vnd.github+json\r\n";
        if (WinHttpSendRequest(hReq, hdr, static_cast<DWORD>(wcslen(hdr)),
                               WINHTTP_NO_REQUEST_DATA, 0, 0, 0) &&
            WinHttpReceiveResponse(hReq, nullptr)) {
            DWORD avail = 0;
            while (WinHttpQueryDataAvailable(hReq, &avail) && avail > 0) {
                std::string chunk(avail, '\0');
                DWORD read = 0;
                if (!WinHttpReadData(hReq, &chunk[0], avail, &read) || read == 0) break;
                chunk.resize(read);
                body += chunk;
                if (body.size() > 512 * 1024) break;
            }
        }
        WinHttpCloseHandle(hReq);
    }
    WinHttpCloseHandle(hConnect);
    WinHttpCloseHandle(hSession);
    return body;
}

// ---- 全局工具应用状态 ----

enum class ToolMode {
    kQuickPanel,
    kClipboard,
    kShelf,
    kFeed,
    kPrivacy,
    kUpdate,
};

struct ToolsApp {
    HINSTANCE hinst = nullptr;
    HWND hwnd = nullptr;
    HFONT font = nullptr;
    HFONT font_bold = nullptr;
    ToolMode mode = ToolMode::kQuickPanel;

    LianaConfig cfg;
    ClipboardHistoryStore clip_store;
    std::vector<ClipboardItem> clip_view;
    std::vector<ShelfEntry> shelf_view;
    std::vector<ExtractedTerm> feed_terms;
    std::vector<NutritionItemView> nutrition_view;
    ReleaseInfo last_release;
    bool ignore_next_clip_event = false;
};

ToolsApp g_tools;

enum CtrlId : int {
    kQuickBtnBase = 4100,

    // Clipboard
    kClipEnableChk = 4201,
    kClipSearchEdit = 4202,
    kClipList = 4203,
    kClipCopyBtn = 4204,
    kClipPinBtn = 4205,
    kClipDelBtn = 4206,
    kClipClearBtn = 4207,

    // Shelf
    kShelfInfoLabel = 4301,
    kShelfList = 4302,
    kShelfSavePngBtn = 4303,
    kShelfOpenDirBtn = 4304,
    kShelfCleanBtn = 4305,

    // Feed
    kFeedSourceEdit = 4401,
    kFeedLoadFileBtn = 4402,
    kFeedOcrBtn = 4403,
    kFeedExtractBtn = 4404,
    kFeedTermList = 4405,
    kFeedCommitBtn = 4406,

    // Privacy
    kPrivEvoChk = 4501,
    kPrivClipChk = 4502,
    kPrivNutList = 4503,
    kPrivForgetOneBtn = 4504,
    kPrivForgetAllBtn = 4505,
    kPrivClearClipBtn = 4506,
    kPrivSummaryEdit = 4507,

    // Update
    kUpdStatusEdit = 4601,
    kUpdCheckBtn = 4602,
    kUpdDownloadBtn = 4603,
};

HWND MakeCtrl(const wchar_t* cls, const wchar_t* text, DWORD style,
              int x, int y, int w, int h, int id, DWORD ex_style = 0, bool bold = false) {
    HWND c = CreateWindowExW(ex_style, cls, text, WS_CHILD | WS_VISIBLE | style,
                             x, y, w, h, g_tools.hwnd,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                             g_tools.hinst, nullptr);
    HFONT f = bold ? g_tools.font_bold : g_tools.font;
    if (c && f) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(f), TRUE);
    return c;
}

void LaunchSelfMode(const wchar_t* arg) {
    wchar_t path[MAX_PATH]{};
    GetModuleFileNameW(g_tools.hinst, path, MAX_PATH);
    ShellExecuteW(nullptr, L"open", path, arg, nullptr, SW_SHOWNORMAL);
}

void LaunchSiblingExe(const wchar_t* name, const wchar_t* args = nullptr) {
    const std::string dir = GetModuleDirUtf8(g_tools.hinst);
    const std::wstring exe = Utf8ToW(dir + "\\") + name;
    ShellExecuteW(nullptr, L"open", exe.c_str(), args, Utf8ToW(dir).c_str(), SW_SHOWNORMAL);
}

void ExecuteQuickTile(int key_1_to_9) {
    switch (key_1_to_9) {
        case 1: LaunchSelfMode(L"--clipboard"); break;
        case 2: LaunchSelfMode(L"--shelf"); break;
        case 3: LaunchSelfMode(L"--feed"); break;
        case 4: LaunchSelfMode(L"--privacy"); break;
        case 5: LaunchSiblingExe(L"liana-pet.exe", L"--chat"); break;
        case 6: {
            g_tools.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());
            g_tools.cfg.traditional = !g_tools.cfg.traditional;
            SaveConfigToPath(GetConfigFilePathUtf8(), g_tools.cfg);
            NotifyLianaConfigChanged();
            break;
        }
        case 7: {
            g_tools.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());
            g_tools.cfg.target_language = (g_tools.cfg.target_language == "en") ? "off" : "en";
            SaveConfigToPath(GetConfigFilePathUtf8(), g_tools.cfg);
            NotifyLianaConfigChanged();
            break;
        }
        case 8: LaunchSiblingExe(L"liana-settings.exe"); break;
        case 9: LaunchSelfMode(L"--update"); break;
        default: return;
    }
    DestroyWindow(g_tools.hwnd);
}

// ---- 各工具页刷新 ----

void RefreshClipboardList() {
    HWND search = GetDlgItem(g_tools.hwnd, kClipSearchEdit);
    std::string kw;
    if (search) {
        const int len = GetWindowTextLengthW(search);
        std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
        GetWindowTextW(search, &ws[0], len + 1);
        ws.resize(static_cast<size_t>(len));
        kw = WToUtf8(ws);
    }
    g_tools.clip_view = g_tools.clip_store.Query(kw);
    HWND lb = GetDlgItem(g_tools.hwnd, kClipList);
    if (!lb) return;
    SendMessageW(lb, LB_RESETCONTENT, 0, 0);
    for (const auto& item : g_tools.clip_view) {
        std::string preview = item.text;
        for (char& c : preview) {
            if (c == '\r' || c == '\n' || c == '\t') c = ' ';
        }
        if (preview.size() > 84) preview = preview.substr(0, 84) + "...";
        std::string row = (item.pinned ? "[置顶] " : "") + preview;
        SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(row).c_str()));
    }
}

void RefreshShelfList() {
    int cleaned = 0;
    g_tools.shelf_view = ScanAndCleanShelf(&cleaned);
    char hdr[256]{};
    std::snprintf(hdr, sizeof(hdr),
                  "暂存目录：%s（共 %zu 个文件，7 天过期自动清理%s）",
                  GetStagingShelfDirUtf8().c_str(), g_tools.shelf_view.size(),
                  cleaned > 0 ? " · 已清理过期文件" : "");
    SetDlgItemTextW(g_tools.hwnd, kShelfInfoLabel, Utf8ToW(hdr).c_str());

    HWND lb = GetDlgItem(g_tools.hwnd, kShelfList);
    if (!lb) return;
    SendMessageW(lb, LB_RESETCONTENT, 0, 0);
    for (const auto& e : g_tools.shelf_view) {
        char row[256]{};
        std::snprintf(row, sizeof(row), "%s  (%.1f KB)",
                      e.name.c_str(), static_cast<double>(e.size_bytes) / 1024.0);
        SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(row).c_str()));
    }
}

void RefreshPrivacyLedger() {
    std::string tsv;
    ReadTextFileUtf8(GetNutritionPathUtf8(), &tsv);
    g_tools.nutrition_view = ParseNutritionTsvForDisplay(tsv);

    HWND lb = GetDlgItem(g_tools.hwnd, kPrivNutList);
    if (lb) {
        SendMessageW(lb, LB_RESETCONTENT, 0, 0);
        for (const auto& it : g_tools.nutrition_view) {
            char row[256]{};
            std::snprintf(row, sizeof(row), "%s  (强度 %d · 出处：%s)",
                          it.term.c_str(), it.strength, it.source.empty() ? "喂食" : it.source.c_str());
            SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(row).c_str()));
        }
    }

    std::string summary =
        "本地离线隐私承诺：\r\n"
        "• 所有输入、联想词、知你自进化与营养库 100% 留在本机 %APPDATA%\\Liana\\，零云端上报。\r\n"
        "• 桌宠 IPC 仅发送按键类别与计数，绝不传输任何输入正文。\r\n"
        "• 剪贴板历史默认关闭；开启后自动拦截私钥、API Key、JWT 与银行卡号。\r\n"
        "• 当前营养库词条数：" + std::to_string(g_tools.nutrition_view.size()) + " 条。";
    SetDlgItemTextW(g_tools.hwnd, kPrivSummaryEdit, Utf8ToW(summary).c_str());
}

void RunUpdateCheckIntoUi() {
    const std::string cur_ver = liana_version() ? liana_version() : "0.43.0";
    SetDlgItemTextW(g_tools.hwnd, kUpdStatusEdit,
                    Utf8ToW("正在向 GitHub Releases 查询最新版本（当前版本 v" + cur_ver + "）...").c_str());
    UpdateWindow(g_tools.hwnd);

    const std::string json = FetchLatestReleaseJsonHttp();
    g_tools.last_release = ParseGitHubReleaseJson(json);
    if (!g_tools.last_release.valid) {
        SetDlgItemTextW(g_tools.hwnd, kUpdStatusEdit,
                        Utf8ToW("当前版本：v" + cur_ver + "\r\n无法连接 GitHub Releases API，请稍后重试或手动访问：\r\nhttps://github.com/sevenaaaaaaaaa/liana/releases").c_str());
        EnableWindow(GetDlgItem(g_tools.hwnd, kUpdDownloadBtn), TRUE);
        return;
    }

    const bool has_new = IsNewerVersion(cur_ver, g_tools.last_release.version);
    std::string msg = "当前版本：v" + cur_ver + "\r\n最新版本：" + g_tools.last_release.tag;
    if (!g_tools.last_release.summary.empty()) {
        msg += "\r\n标题：" + g_tools.last_release.summary;
    }
    msg += has_new
               ? "\r\n\r\n发现新版本！点击下方按钮打开下载链接。"
               : "\r\n\r\n你已经在使用最新版本。";
    SetDlgItemTextW(g_tools.hwnd, kUpdStatusEdit, Utf8ToW(msg).c_str());
    EnableWindow(GetDlgItem(g_tools.hwnd, kUpdDownloadBtn), TRUE);
}

// ---- QuickPanel 窗口过程 ----

LRESULT CALLBACK QuickWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            g_tools.hwnd = hwnd;
            MakeCtrl(L"STATIC", Utf8ToW("松萝快捷功能面板（按数字键 1–9 直达，Esc 关闭）").c_str(),
                     0, 16, 12, 540, 22, 0, 0, true);
            const auto& tiles = AllQuickPanelTiles();
            for (size_t i = 0; i < tiles.size(); ++i) {
                const int col = static_cast<int>(i % 3);
                const int row = static_cast<int>(i / 3);
                const std::string label = "[" + std::to_string(tiles[i].key) + "] " + tiles[i].title + "\n" + tiles[i].subtitle;
                MakeCtrl(L"BUTTON", Utf8ToW(label).c_str(), BS_PUSHBUTTON | BS_MULTILINE,
                         16 + col * 184, 44 + row * 78, 174, 68,
                         kQuickBtnBase + tiles[i].key);
            }
            return 0;
        }
        case WM_KEYDOWN:
            if (wp == VK_ESCAPE) {
                DestroyWindow(hwnd);
                return 0;
            }
            if (wp >= '1' && wp <= '9') {
                ExecuteQuickTile(static_cast<int>(wp - '0'));
                return 0;
            }
            break;
        case WM_COMMAND: {
            const int id = LOWORD(wp);
            if (id >= kQuickBtnBase + 1 && id <= kQuickBtnBase + 9) {
                ExecuteQuickTile(id - kQuickBtnBase);
                return 0;
            }
            break;
        }
        case WM_ACTIVATE:
            if (LOWORD(wp) == WA_INACTIVE) {
                DestroyWindow(hwnd);
                return 0;
            }
            break;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

// ---- 通用工具窗口过程 ----

LRESULT CALLBACK ToolsWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            g_tools.hwnd = hwnd;
            switch (g_tools.mode) {
                case ToolMode::kClipboard: {
                    MakeCtrl(L"BUTTON", Utf8ToW("启用本地剪贴板历史记录（自动拦截私钥/Token/银行卡）").c_str(),
                             BS_AUTOCHECKBOX, 16, 12, 460, 22, kClipEnableChk);
                    SendMessageW(GetDlgItem(hwnd, kClipEnableChk), BM_SETCHECK,
                                 g_tools.cfg.clipboard_history_enabled ? BST_CHECKED : BST_UNCHECKED, 0);
                    MakeCtrl(L"STATIC", Utf8ToW("搜索：").c_str(), 0, 16, 44, 48, 22, 0);
                    MakeCtrl(L"EDIT", L"", ES_AUTOHSCROLL, 68, 40, 460, 26, kClipSearchEdit, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"LISTBOX", L"", WS_BORDER | WS_VSCROLL | LBS_NOTIFY,
                             16, 76, 512, 260, kClipList, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"BUTTON", Utf8ToW("复制选中项").c_str(), BS_DEFPUSHBUTTON, 16, 346, 110, 30, kClipCopyBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("置顶 / 取消").c_str(), BS_PUSHBUTTON, 136, 346, 110, 30, kClipPinBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("删除选中").c_str(), BS_PUSHBUTTON, 256, 346, 95, 30, kClipDelBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("清空非置顶").c_str(), BS_PUSHBUTTON, 361, 346, 110, 30, kClipClearBtn);

                    std::string tsv;
                    if (ReadTextFileUtf8(GetClipboardHistoryPathUtf8(), &tsv)) g_tools.clip_store.LoadTsv(tsv);
                    if (g_tools.cfg.clipboard_history_enabled) {
                        const std::string cur = ReadClipboardUtf8(hwnd);
                        if (g_tools.clip_store.Push(cur, "clipboard", NowUnix())) {
                            WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), g_tools.clip_store.SerializeTsv());
                        }
                    }
                    AddClipboardFormatListener(hwnd);
                    RefreshClipboardList();
                    break;
                }
                case ToolMode::kShelf: {
                    MakeCtrl(L"STATIC", L"", 0, 16, 14, 520, 22, kShelfInfoLabel);
                    MakeCtrl(L"LISTBOX", L"", WS_BORDER | WS_VSCROLL, 16, 44, 520, 270, kShelfList, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"BUTTON", Utf8ToW("保存剪贴板截图到暂存架").c_str(), BS_DEFPUSHBUTTON, 16, 326, 195, 32, kShelfSavePngBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("打开暂存架文件夹").c_str(), BS_PUSHBUTTON, 222, 326, 150, 32, kShelfOpenDirBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("立即清理过期文件").c_str(), BS_PUSHBUTTON, 382, 326, 150, 32, kShelfCleanBtn);
                    RefreshShelfList();
                    break;
                }
                case ToolMode::kFeed: {
                    MakeCtrl(L"STATIC", Utf8ToW("粘贴文档/专业材料，或导入文件 / 截图 OCR，离线提炼专有名词喂入「知你」营养库：").c_str(),
                             0, 16, 12, 540, 22, 0);
                    MakeCtrl(L"EDIT", L"", ES_MULTILINE | WS_VSCROLL | ES_AUTOVSCROLL,
                             16, 38, 540, 130, kFeedSourceEdit, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"BUTTON", Utf8ToW("导入 .txt/.md 文件").c_str(), BS_PUSHBUTTON, 16, 176, 140, 28, kFeedLoadFileBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("剪贴板截图 OCR").c_str(), BS_PUSHBUTTON, 166, 176, 140, 28, kFeedOcrBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("提炼术语").c_str(), BS_DEFPUSHBUTTON, 316, 176, 100, 28, kFeedExtractBtn);
                    MakeCtrl(L"LISTBOX", L"", WS_BORDER | WS_VSCROLL | LBS_MULTIPLESEL,
                             16, 214, 540, 140, kFeedTermList, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"BUTTON", Utf8ToW("喂入全部 / 选中术语到营养库").c_str(), BS_PUSHBUTTON, 16, 362, 230, 32, kFeedCommitBtn);
                    break;
                }
                case ToolMode::kPrivacy: {
                    MakeCtrl(L"BUTTON", Utf8ToW("启用「知你」自进化学习（纯本机上下文偏好优化）").c_str(),
                             BS_AUTOCHECKBOX, 16, 12, 460, 22, kPrivEvoChk);
                    MakeCtrl(L"BUTTON", Utf8ToW("启用本地剪贴板历史记录（默认关闭）").c_str(),
                             BS_AUTOCHECKBOX, 16, 38, 460, 22, kPrivClipChk);
                    SendMessageW(GetDlgItem(hwnd, kPrivEvoChk), BM_SETCHECK,
                                 g_tools.cfg.evolution_enabled ? BST_CHECKED : BST_UNCHECKED, 0);
                    SendMessageW(GetDlgItem(hwnd, kPrivClipChk), BM_SETCHECK,
                                 g_tools.cfg.clipboard_history_enabled ? BST_CHECKED : BST_UNCHECKED, 0);
                    MakeCtrl(L"STATIC", Utf8ToW("营养库账本（吃什么、忘什么，逐条可控）：").c_str(),
                             0, 16, 70, 420, 20, 0);
                    MakeCtrl(L"LISTBOX", L"", WS_BORDER | WS_VSCROLL,
                             16, 94, 520, 150, kPrivNutList, WS_EX_CLIENTEDGE);
                    MakeCtrl(L"BUTTON", Utf8ToW("忘记选中词条").c_str(), BS_PUSHBUTTON, 16, 252, 125, 28, kPrivForgetOneBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("清空营养库").c_str(), BS_PUSHBUTTON, 150, 252, 110, 28, kPrivForgetAllBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("清空剪贴板历史").c_str(), BS_PUSHBUTTON, 270, 252, 130, 28, kPrivClearClipBtn);
                    MakeCtrl(L"EDIT", L"", ES_MULTILINE | ES_READONLY | WS_BORDER,
                             16, 290, 520, 102, kPrivSummaryEdit);
                    RefreshPrivacyLedger();
                    break;
                }
                case ToolMode::kUpdate: {
                    MakeCtrl(L"EDIT", L"", ES_MULTILINE | ES_READONLY | WS_BORDER,
                             16, 16, 480, 160, kUpdStatusEdit);
                    MakeCtrl(L"BUTTON", Utf8ToW("重新检查更新").c_str(), BS_DEFPUSHBUTTON, 16, 188, 130, 30, kUpdCheckBtn);
                    MakeCtrl(L"BUTTON", Utf8ToW("打开下载页面").c_str(), BS_PUSHBUTTON, 158, 188, 130, 30, kUpdDownloadBtn);
                    PostMessageW(hwnd, WM_COMMAND, MAKEWPARAM(kUpdCheckBtn, BN_CLICKED), 0);
                    break;
                }
                default:
                    break;
            }
            return 0;
        }

        case WM_CLIPBOARDUPDATE: {
            if (g_tools.mode == ToolMode::kClipboard && g_tools.cfg.clipboard_history_enabled) {
                if (g_tools.ignore_next_clip_event) {
                    g_tools.ignore_next_clip_event = false;
                } else {
                    const std::string text = ReadClipboardUtf8(hwnd);
                    if (g_tools.clip_store.Push(text, "clipboard", NowUnix())) {
                        WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), g_tools.clip_store.SerializeTsv());
                        RefreshClipboardList();
                    }
                }
            }
            return 0;
        }

        case WM_COMMAND: {
            const int id = LOWORD(wp);
            const int code = HIWORD(wp);

            if (id == kClipSearchEdit && code == EN_CHANGE) {
                RefreshClipboardList();
                return 0;
            }
            if (id == kClipEnableChk) {
                g_tools.cfg.clipboard_history_enabled =
                    (SendMessageW(GetDlgItem(hwnd, kClipEnableChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                SaveConfigToPath(GetConfigFilePathUtf8(), g_tools.cfg);
                NotifyLianaConfigChanged();
                return 0;
            }
            if (id == kClipCopyBtn || (id == kClipList && code == LBN_DBLCLK)) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kClipList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_tools.clip_view.size())) {
                    g_tools.ignore_next_clip_event = true;
                    CopyUtf8ToClipboard(hwnd, g_tools.clip_view[static_cast<size_t>(sel)].text);
                    DestroyWindow(hwnd);
                }
                return 0;
            }
            if (id == kClipPinBtn) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kClipList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_tools.clip_view.size())) {
                    g_tools.clip_store.TogglePin(g_tools.clip_view[static_cast<size_t>(sel)].id);
                    WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), g_tools.clip_store.SerializeTsv());
                    RefreshClipboardList();
                }
                return 0;
            }
            if (id == kClipDelBtn) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kClipList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_tools.clip_view.size())) {
                    g_tools.clip_store.Remove(g_tools.clip_view[static_cast<size_t>(sel)].id);
                    WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), g_tools.clip_store.SerializeTsv());
                    RefreshClipboardList();
                }
                return 0;
            }
            if (id == kClipClearBtn) {
                g_tools.clip_store.Clear(true);
                WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), g_tools.clip_store.SerializeTsv());
                RefreshClipboardList();
                return 0;
            }

            if (id == kShelfSavePngBtn) {
                const std::string name = StagingShelfPolicy::MakeTimestampedFilename("clip", "png", NowUnix());
                const std::string dst = GetStagingShelfDirUtf8() + "\\" + name;
                if (SaveClipboardBitmapToPng(hwnd, dst)) {
                    RefreshShelfList();
                    MessageBoxW(hwnd, Utf8ToW("已保存截图到暂存架：" + name).c_str(),
                                Utf8ToW("松萝暂存架").c_str(), MB_OK | MB_ICONINFORMATION);
                } else {
                    MessageBoxW(hwnd, Utf8ToW("当前剪贴板里没有图片（可用 Win+Shift+S 截图后再点保存）。").c_str(),
                                Utf8ToW("松萝暂存架").c_str(), MB_OK | MB_ICONINFORMATION);
                }
                return 0;
            }
            if (id == kShelfOpenDirBtn) {
                ShellExecuteW(hwnd, L"open", Utf8ToW(GetStagingShelfDirUtf8()).c_str(),
                              nullptr, nullptr, SW_SHOWNORMAL);
                return 0;
            }
            if (id == kShelfCleanBtn) {
                RefreshShelfList();
                return 0;
            }

            if (id == kFeedLoadFileBtn) {
                wchar_t buf[MAX_PATH]{};
                OPENFILENAMEW ofn{};
                ofn.lStructSize = sizeof(ofn);
                ofn.hwndOwner = hwnd;
                ofn.lpstrFilter = L"Text/Markdown (*.txt;*.md)\0*.txt;*.md\0All Files (*.*)\0*.*\0";
                ofn.lpstrFile = buf;
                ofn.nMaxFile = MAX_PATH;
                ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
                if (GetOpenFileNameW(&ofn)) {
                    std::string content;
                    if (ReadTextFileUtf8(WToUtf8(buf), &content)) {
                        SetDlgItemTextW(hwnd, kFeedSourceEdit, Utf8ToW(content).c_str());
                    }
                }
                return 0;
            }
            if (id == kFeedOcrBtn) {
                const std::string tmp_png = GetStagingShelfDirUtf8() + "\\.ocr_clip.png";
                if (!SaveClipboardBitmapToPng(hwnd, tmp_png)) {
                    MessageBoxW(hwnd, Utf8ToW("剪贴板中没有图片，请先截图（Win+Shift+S）再点 OCR。").c_str(),
                                Utf8ToW("松萝喂食").c_str(), MB_OK | MB_ICONINFORMATION);
                    return 0;
                }
                const std::string recognized = RunWindowsOfflineOcr(tmp_png);
                DeleteFileW(Utf8ToW(tmp_png).c_str());
                if (recognized.empty()) {
                    MessageBoxW(hwnd, Utf8ToW("本机 Windows OCR 未识别到文字，可直接粘贴文本提炼。").c_str(),
                                Utf8ToW("松萝喂食").c_str(), MB_OK | MB_ICONINFORMATION);
                } else {
                    SetDlgItemTextW(hwnd, kFeedSourceEdit, Utf8ToW(recognized).c_str());
                }
                return 0;
            }
            if (id == kFeedExtractBtn) {
                HWND edit = GetDlgItem(hwnd, kFeedSourceEdit);
                const int len = GetWindowTextLengthW(edit);
                std::wstring ws(static_cast<size_t>(len) + 1, L'\0');
                GetWindowTextW(edit, &ws[0], len + 1);
                ws.resize(static_cast<size_t>(len));
                g_tools.feed_terms = TermExtractor::Extract(WToUtf8(ws), 2, 40);
                HWND lb = GetDlgItem(hwnd, kFeedTermList);
                SendMessageW(lb, LB_RESETCONTENT, 0, 0);
                for (const auto& t : g_tools.feed_terms) {
                    char row[192]{};
                    std::snprintf(row, sizeof(row), "%s  (出现 %d 次)", t.term.c_str(), t.count);
                    SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(row).c_str()));
                }
                if (g_tools.feed_terms.empty()) {
                    MessageBoxW(hwnd, Utf8ToW("未检测到复现 >= 2 次的专有名词（请粘贴多句专业文本）。").c_str(),
                                Utf8ToW("松萝喂食").c_str(), MB_OK | MB_ICONINFORMATION);
                }
                return 0;
            }
            if (id == kFeedCommitBtn) {
                if (g_tools.feed_terms.empty()) return 0;
                HWND lb = GetDlgItem(hwnd, kFeedTermList);
                const int sel_count = static_cast<int>(SendMessageW(lb, LB_GETSELCOUNT, 0, 0));
                std::vector<int> indices;
                if (sel_count > 0) {
                    indices.resize(static_cast<size_t>(sel_count));
                    SendMessageW(lb, LB_GETSELITEMS, static_cast<WPARAM>(sel_count),
                                 reinterpret_cast<LPARAM>(indices.data()));
                } else {
                    for (int i = 0; i < static_cast<int>(g_tools.feed_terms.size()); ++i) indices.push_back(i);
                }
                LianaSession* s = CreateNutritionSession(g_tools.hinst);
                int added = 0;
                const uint64_t now = static_cast<uint64_t>(NowUnix());
                if (s) {
                    for (int idx : indices) {
                        if (idx >= 0 && idx < static_cast<int>(g_tools.feed_terms.size())) {
                            const auto& t = g_tools.feed_terms[static_cast<size_t>(idx)];
                            if (liana_nutrition_add(s, t.term.c_str(), "windows-feed", t.strength, now) == 1) {
                                ++added;
                            }
                        }
                    }
                    PersistNutritionSession(s);
                    liana_free(s);
                }
                char msg_buf[128]{};
                std::snprintf(msg_buf, sizeof(msg_buf), "已喂入 %d 条专有名词到「知你」营养库并即时生效！", added);
                MessageBoxW(hwnd, Utf8ToW(msg_buf).c_str(), Utf8ToW("松萝喂食").c_str(), MB_OK | MB_ICONINFORMATION);
                return 0;
            }

            if (id == kPrivEvoChk || id == kPrivClipChk) {
                g_tools.cfg.evolution_enabled =
                    (SendMessageW(GetDlgItem(hwnd, kPrivEvoChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                g_tools.cfg.clipboard_history_enabled =
                    (SendMessageW(GetDlgItem(hwnd, kPrivClipChk), BM_GETCHECK, 0, 0) == BST_CHECKED);
                SaveConfigToPath(GetConfigFilePathUtf8(), g_tools.cfg);
                NotifyLianaConfigChanged();
                return 0;
            }
            if (id == kPrivForgetOneBtn) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kPrivNutList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_tools.nutrition_view.size())) {
                    LianaSession* s = CreateNutritionSession(g_tools.hinst);
                    if (s) {
                        liana_nutrition_forget(s, g_tools.nutrition_view[static_cast<size_t>(sel)].term.c_str());
                        PersistNutritionSession(s);
                        liana_free(s);
                    }
                    RefreshPrivacyLedger();
                }
                return 0;
            }
            if (id == kPrivForgetAllBtn) {
                LianaSession* s = CreateNutritionSession(g_tools.hinst);
                if (s) {
                    liana_nutrition_forget_all(s);
                    PersistNutritionSession(s);
                    liana_free(s);
                }
                RefreshPrivacyLedger();
                return 0;
            }
            if (id == kPrivClearClipBtn) {
                WriteTextFileUtf8(GetClipboardHistoryPathUtf8(), "# Liana Clipboard History v1\n");
                MessageBoxW(hwnd, Utf8ToW("已清空本地剪贴板历史。").c_str(),
                            Utf8ToW("松萝隐私账本").c_str(), MB_OK | MB_ICONINFORMATION);
                return 0;
            }

            if (id == kUpdCheckBtn) {
                RunUpdateCheckIntoUi();
                return 0;
            }
            if (id == kUpdDownloadBtn) {
                const std::string url = !g_tools.last_release.windows_zip_url.empty()
                                            ? g_tools.last_release.windows_zip_url
                                            : (!g_tools.last_release.html_url.empty()
                                                   ? g_tools.last_release.html_url
                                                   : "https://github.com/sevenaaaaaaaaa/liana/releases");
                ShellExecuteW(hwnd, L"open", Utf8ToW(url).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                return 0;
            }
            break;
        }

        case WM_DESTROY:
            if (g_tools.mode == ToolMode::kClipboard) {
                RemoveClipboardFormatListener(hwnd);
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

    Gdiplus::GdiplusStartupInput gdi_in;
    ULONG_PTR gdi_token = 0;
    Gdiplus::GdiplusStartup(&gdi_token, &gdi_in, nullptr);

    g_tools.hinst = hInstance;
    g_tools.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());

    const std::string arg = lpCmdLine ? WToUtf8(lpCmdLine) : std::string();
    if (arg.find("--clipboard") != std::string::npos) g_tools.mode = ToolMode::kClipboard;
    else if (arg.find("--shelf") != std::string::npos) g_tools.mode = ToolMode::kShelf;
    else if (arg.find("--feed") != std::string::npos) g_tools.mode = ToolMode::kFeed;
    else if (arg.find("--privacy") != std::string::npos) g_tools.mode = ToolMode::kPrivacy;
    else if (arg.find("--update") != std::string::npos) g_tools.mode = ToolMode::kUpdate;
    else g_tools.mode = ToolMode::kQuickPanel;

    NONCLIENTMETRICSW ncm{};
    ncm.cbSize = sizeof(ncm);
    if (SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0)) {
        g_tools.font = CreateFontIndirectW(&ncm.lfMessageFont);
        ncm.lfMessageFont.lfWeight = FW_SEMIBOLD;
        g_tools.font_bold = CreateFontIndirectW(&ncm.lfMessageFont);
    }

    WNDCLASSEXW qwc{};
    qwc.cbSize = sizeof(qwc);
    qwc.lpfnWndProc = QuickWndProc;
    qwc.hInstance = hInstance;
    qwc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    qwc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    qwc.lpszClassName = kQuickClass;
    RegisterClassExW(&qwc);

    WNDCLASSEXW twc{};
    twc.cbSize = sizeof(twc);
    twc.lpfnWndProc = ToolsWndProc;
    twc.hInstance = hInstance;
    twc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    twc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    twc.lpszClassName = kToolsClass;
    RegisterClassExW(&twc);

    HWND hwnd = nullptr;
    if (g_tools.mode == ToolMode::kQuickPanel) {
        const int w = 590, h = 326;
        POINT cur{};
        GetCursorPos(&cur);
        HMONITOR mon = MonitorFromPoint(cur, MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi{};
        mi.cbSize = sizeof(mi);
        GetMonitorInfoW(mon, &mi);
        const int x = (mi.rcWork.left + mi.rcWork.right - w) / 2;
        const int y = (mi.rcWork.top + mi.rcWork.bottom - h) / 2;
        hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, kQuickClass,
                               Utf8ToW("松萝快捷功能面板").c_str(),
                               WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU,
                               x, y, w, h, nullptr, nullptr, hInstance, nullptr);
    } else {
        int w = 564, h = 428;
        std::string title = "松萝工具";
        switch (g_tools.mode) {
            case ToolMode::kClipboard: title = "松萝剪贴板历史"; break;
            case ToolMode::kShelf: title = "松萝临时暂存架"; w = 568; h = 408; break;
            case ToolMode::kFeed: title = "松萝喂食学习 · 营养库"; w = 586; h = 444; break;
            case ToolMode::kPrivacy: title = "松萝权限与知你隐私账本"; w = 568; h = 442; break;
            case ToolMode::kUpdate: title = "松萝版本检查"; w = 528; h = 268; break;
            default: break;
        }
        hwnd = CreateWindowExW(0, kToolsClass, Utf8ToW(title).c_str(),
                               WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                               CW_USEDEFAULT, CW_USEDEFAULT, w, h,
                               nullptr, nullptr, hInstance, nullptr);
    }

    if (hwnd) {
        ShowWindow(hwnd, nCmdShow);
        UpdateWindow(hwnd);
        SetForegroundWindow(hwnd);
    }

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (g_tools.mode == ToolMode::kQuickPanel && msg.message == WM_KEYDOWN) {
            if (msg.wParam == VK_ESCAPE) {
                DestroyWindow(hwnd);
                continue;
            }
            if (msg.wParam >= '1' && msg.wParam <= '9') {
                ExecuteQuickTile(static_cast<int>(msg.wParam - '0'));
                continue;
            }
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_tools.font) DeleteObject(g_tools.font);
    if (g_tools.font_bold) DeleteObject(g_tools.font_bold);
    Gdiplus::GdiplusShutdown(gdi_token);
    return 0;
}
