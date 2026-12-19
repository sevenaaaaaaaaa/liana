// Liana Windows TSF 文本服务实现
#include "textservice.h"

#include <oleauto.h>
#include <olectl.h>
#include <shellapi.h>
#include <algorithm>
#include <ctime>
#include <cstring>
#include <new>
#include <vector>

#include "edit_session.h"
#include "linkage_core.h"
#include "pet_core.h"

// ---- 全局句柄与唯一 GUID 实体（避免 INITGUID 与 msctf_i.obj 冲突） ----

HINSTANCE g_hInst = nullptr;
LONG g_cDllRef = 0;

const GUID CLSID_LianaTextService =
    {0xb8a9f9a0, 0x1c2d, 0x4e3f, {0x9a, 0x5b, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6}};

const GUID GUID_LianaProfile =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x01}};

const GUID GUID_LianaDisplayAttributeInput =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x02}};

const GUID GUID_LianaLangBarItemButton =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x03}};

const GUID GUID_LianaPreservedKeyPeerPull =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x04}};

const GUID GUID_LianaPreservedKeyQuickPanel =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x05}};

const GUID GUID_LianaPreservedKeyVoice =
    {0x6e44d9c1, 0x5f8a, 0x4b2c, {0x8c, 0x12, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0x06}};

// 标准微软 TSF COM/Category/Property GUID（固定不变，避免跨 SDK 版本的 LNK2001/LNK2005）
const GUID GUID_LianaClsidInputProcessorProfiles =
    {0x33c53a50, 0xf456, 0x4884, {0xb0, 0x49, 0x85, 0xfd, 0x64, 0x3e, 0xcf, 0xed}};

const GUID GUID_LianaClsidCategoryMgr =
    {0xa4b544a1, 0x438d, 0x4b41, {0x93, 0x25, 0x86, 0x95, 0x23, 0xe2, 0xd6, 0xc7}};

const GUID GUID_LianaPropAttribute =
    {0x34b45670, 0x7526, 0x11d2, {0xa1, 0x47, 0x00, 0x10, 0x5a, 0x27, 0x99, 0xb5}};

const GUID GUID_LianaCatTipKeyboard =
    {0x34745c63, 0xb2f0, 0x4784, {0x8b, 0x67, 0x5e, 0x12, 0xc8, 0x70, 0x1a, 0x31}};

const GUID GUID_LianaCatSecureMode =
    {0x49d2f9ce, 0x1f5e, 0x11d7, {0xa6, 0xd3, 0x00, 0x06, 0x5b, 0x84, 0x43, 0x5c}};

const GUID GUID_LianaCatUiElementEnabled =
    {0x49d2f9cf, 0x1f5e, 0x11d7, {0xa6, 0xd3, 0x00, 0x06, 0x5b, 0x84, 0x43, 0x5c}};

const GUID GUID_LianaCatInputModeCompartment =
    {0xccf05dd7, 0x4a87, 0x11d7, {0xa6, 0xe2, 0x00, 0x06, 0x5b, 0x84, 0x43, 0x5c}};

const GUID GUID_LianaCatComless =
    {0x364215d9, 0x75bc, 0x11d7, {0xa6, 0xef, 0x00, 0x06, 0x5b, 0x84, 0x43, 0x5c}};

const GUID GUID_LianaCatDisplayAttributeProvider =
    {0x046b8c80, 0x1647, 0x40f7, {0x9b, 0x21, 0xb9, 0x3b, 0x81, 0xaa, 0xbc, 0x1b}};

// GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT = {13A016DF-560B-46CD-947A-4C3AF1E0E35D}
const GUID GUID_LianaCatImmersiveSupport =
    {0x13a016df, 0x560b, 0x46cd, {0x94, 0x7a, 0x4c, 0x3a, 0xf1, 0xe0, 0xe3, 0x5d}};

// GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT = {25504FB4-7BAB-4BC1-9C69-CF81890F0EF5}
const GUID GUID_LianaCatSysTraySupport =
    {0x25504fb4, 0x7bab, 0x4bc1, {0x9c, 0x69, 0xcf, 0x81, 0x89, 0x0f, 0x0e, 0xf5}};

namespace {

constexpr UINT kMenuToggleCnEn = 1001;
constexpr UINT kMenuToggleTrad = 1002;
constexpr UINT kMenuTogglePunct = 1003;
constexpr UINT kMenuToggleMultiEn = 1004;
constexpr UINT kMenuOpenSettings = 1005;
constexpr UINT kMenuOpenPet = 1006;
constexpr UINT kMenuOpenPetChat = 1007;
constexpr UINT kMenuOpenQuickPanel = 1008;
constexpr UINT kMenuOpenVoice = 1009;
constexpr UINT kMenuOpenAiModels = 1010;
constexpr UINT kMenuOpenClipAgent = 1011;
constexpr UINT kMenuOpenPetLink = 1012;
constexpr UINT kMenuModeBase = 2000;

void PostPetEvent(liana::PetIpcEventType type, uint16_t arg1 = 0, uint32_t arg2 = 0) {
    HWND pet = FindWindowW(L"LianaPetWindowClass", nullptr);
    if (!pet) return;
    PostMessageW(pet, WM_APP + liana::kPetIpcMessageOffset,
                 static_cast<WPARAM>(liana::PackPetIpcWParam(type, arg1)),
                 static_cast<LPARAM>(liana::PackPetIpcLParam(arg2)));
}

uint16_t CountUtf8Codepoints(const std::string& s) {
    uint32_t count = 0;
    for (unsigned char c : s) {
        if ((c & 0xC0u) != 0x80u) ++count;
    }
    return static_cast<uint16_t>((std::min)(count, 65535u));
}

uint64_t CurrentUnixSeconds() {
    const std::time_t now = std::time(nullptr);
    return now > 0 ? static_cast<uint64_t>(now) : 0;
}

uint32_t CurrentLocalHour() {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    return static_cast<uint32_t>(st.wHour % 24);
}

double CurrentMonotonicSeconds() {
    return static_cast<double>(GetTickCount64()) / 1000.0;
}

std::string ForegroundAppBasename() {
    HWND fg = GetForegroundWindow();
    if (!fg) return {};
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    if (!pid) return {};
    HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!proc) return {};
    wchar_t path[MAX_PATH]{};
    DWORD len = MAX_PATH;
    std::string name;
    if (QueryFullProcessImageNameW(proc, 0, path, &len) && len > 0) {
        std::wstring ws(path, len);
        const size_t slash = ws.find_last_of(L"\\/");
        if (slash != std::wstring::npos) ws = ws.substr(slash + 1);
        name = liana::Utf16ToUtf8(ws);
        for (char& c : name) {
            if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        }
    }
    CloseHandle(proc);
    return name;
}

// 将 Win32 VK/LPARAM 翻译为平台无关 KeyEvent（含真实 ToUnicode 大小写与符号处理）
liana::KeyEvent TranslateWinKey(WPARAM wParam, LPARAM lParam) {
    liana::KeyEvent ev;
    ev.vk = static_cast<uint32_t>(wParam);
    ev.ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
    ev.alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
    ev.shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
    ev.caps_lock = (GetKeyState(VK_CAPITAL) & 0x0001) != 0;
    ev.is_repeat = ((lParam & (1LL << 30)) != 0);
    ev.now_sec = CurrentMonotonicSeconds();
    ev.unix_sec = CurrentUnixSeconds();

    switch (wParam) {
        case VK_SHIFT:
        case VK_LSHIFT:
        case VK_RSHIFT:
            ev.code = liana::KeyCode::kShift;
            return ev;
        case VK_SPACE:
            ev.code = liana::KeyCode::kSpace;
            return ev;
        case VK_BACK:
            ev.code = liana::KeyCode::kBackspace;
            return ev;
        case VK_RETURN:
            ev.code = liana::KeyCode::kReturn;
            return ev;
        case VK_ESCAPE:
            ev.code = liana::KeyCode::kEscape;
            return ev;
        case VK_TAB:
            ev.code = liana::KeyCode::kTab;
            return ev;
        case VK_LEFT:
            ev.code = liana::KeyCode::kLeft;
            return ev;
        case VK_RIGHT:
            ev.code = liana::KeyCode::kRight;
            return ev;
        case VK_UP:
            ev.code = liana::KeyCode::kUp;
            return ev;
        case VK_DOWN:
            ev.code = liana::KeyCode::kDown;
            return ev;
        case VK_PRIOR:
            ev.code = liana::KeyCode::kPageUp;
            return ev;
        case VK_NEXT:
            ev.code = liana::KeyCode::kPageDown;
            return ev;
        default:
            break;
    }

    // Ctrl+Shift+1..9 或 Ctrl+. 等组合键：ToUnicode 在按住 Ctrl 时不会返回普通字符，单独映射
    if (ev.ctrl) {
        if (wParam >= '1' && wParam <= '9') {
            ev.code = liana::KeyCode::kChar;
            ev.ch = static_cast<char>(wParam);
            return ev;
        }
        if (wParam == VK_OEM_PERIOD) {
            ev.code = liana::KeyCode::kChar;
            ev.ch = '.';
            return ev;
        }
        ev.code = liana::KeyCode::kOther;
        return ev;
    }

    BYTE kb[256]{};
    if (!GetKeyboardState(kb)) {
        ev.code = liana::KeyCode::kOther;
        return ev;
    }
    // 清除 Ctrl/Alt 状态避免死键干扰字符探测
    kb[VK_CONTROL] = 0;
    kb[VK_LCONTROL] = 0;
    kb[VK_RCONTROL] = 0;
    kb[VK_MENU] = 0;
    kb[VK_LMENU] = 0;
    kb[VK_RMENU] = 0;

    const UINT scan = static_cast<UINT>((lParam >> 16) & 0xFF);
    wchar_t out[4]{};
    const int n = ToUnicode(static_cast<UINT>(wParam), scan, kb, out, 4, 0);
    if (n == 1 && out[0] >= 0x21 && out[0] <= 0x7E) {
        ev.code = liana::KeyCode::kChar;
        ev.ch = static_cast<char>(out[0]);
        return ev;
    }

    ev.code = liana::KeyCode::kOther;
    return ev;
}

// 查找同目录可执行工具（liana-peer.exe / liana-settings.exe）
std::wstring FindSiblingExe(const wchar_t* exe_name) {
    wchar_t module[MAX_PATH]{};
    if (GetModuleFileNameW(g_hInst, module, MAX_PATH)) {
        std::wstring dir(module);
        const size_t slash = dir.find_last_of(L"\\/");
        if (slash != std::wstring::npos) {
            dir.resize(slash + 1);
            std::wstring candidate = dir + exe_name;
            if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
                return candidate;
            }
        }
    }
    return exe_name;
}

// 调用 liana-peer pull 拉取局域网 Mac 剪贴板
std::string RunPeerPull() {
    const std::wstring exe = FindSiblingExe(L"liana-peer.exe");
    SECURITY_ATTRIBUTES sa{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
    HANDLE read_end = nullptr;
    HANDLE write_end = nullptr;
    if (!CreatePipe(&read_end, &write_end, &sa, 0)) return {};
    SetHandleInformation(read_end, HANDLE_FLAG_INHERIT, 0);

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdOutput = write_end;
    si.hStdError = write_end;
    PROCESS_INFORMATION pi{};

    std::wstring cmd = L"\"" + exe + L"\" pull";
    std::vector<wchar_t> mutable_cmd(cmd.begin(), cmd.end());
    mutable_cmd.push_back(L'\0');

    const BOOL started = CreateProcessW(nullptr, mutable_cmd.data(), nullptr, nullptr, TRUE,
                                        CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi);
    CloseHandle(write_end);
    if (!started) {
        CloseHandle(read_end);
        return {};
    }

    std::string output;
    char buf[512];
    DWORD bytes = 0;
    while (ReadFile(read_end, buf, sizeof(buf), &bytes, nullptr) && bytes > 0) {
        output.append(buf, bytes);
        if (output.size() > 64 * 1024) break;
    }
    WaitForSingleObject(pi.hProcess, 15000);
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    CloseHandle(read_end);
    while (!output.empty() && (output.back() == '\n' || output.back() == '\r')) output.pop_back();
    return output;
}

void CopyUtf8ToClipboard(const std::string& utf8) {
    if (utf8.empty()) return;
    const std::wstring wide = liana::Utf8ToUtf16(utf8);
    if (wide.empty() || !OpenClipboard(nullptr)) return;
    EmptyClipboard();
    const size_t bytes = (wide.size() + 1) * sizeof(wchar_t);
    if (HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, bytes)) {
        if (void* dst = GlobalLock(mem)) {
            std::memcpy(dst, wide.c_str(), bytes);
            GlobalUnlock(mem);
            SetClipboardData(CF_UNICODETEXT, mem);
        }
    }
    CloseClipboard();
}

}  // namespace

// ---- 任务栏语言栏按钮（中/英指示器 + 右键快捷菜单） ----

class CLangBarItemButton final : public ITfLangBarItemButton, public ITfSource {
public:
    explicit CLangBarItemButton(CTextService* owner) : owner_(owner) {
        info_.clsidService = CLSID_LianaTextService;
        info_.guidItem = GUID_LianaLangBarItemButton;
        info_.dwStyle = TF_LBI_STYLE_BTN_BUTTON | TF_LBI_STYLE_BTN_MENU | TF_LBI_STYLE_SHOWNINTRAY;
        info_.ulSort = 0;
        wcscpy_s(info_.szDescription, L"Liana Mode");
    }

    ~CLangBarItemButton() {
        if (sink_) sink_->Release();
    }

    void DetachOwner() { owner_ = nullptr; }

    void NotifyUpdate() {
        if (sink_) {
            sink_->OnUpdate(TF_LBI_TEXT | TF_LBI_TOOLTIP | TF_LBI_STATUS);
        }
    }

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_INVALIDARG;
        *ppv = nullptr;
        if (riid == IID_IUnknown || riid == IID_ITfLangBarItem || riid == IID_ITfLangBarItemButton) {
            *ppv = static_cast<ITfLangBarItemButton*>(this);
        } else if (riid == IID_ITfSource) {
            *ppv = static_cast<ITfSource*>(this);
        }
        if (*ppv) {
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    STDMETHODIMP_(ULONG) AddRef() override { return static_cast<ULONG>(InterlockedIncrement(&ref_)); }
    STDMETHODIMP_(ULONG) Release() override {
        const ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_));
        if (c == 0) delete this;
        return c;
    }

    // ITfLangBarItem
    STDMETHODIMP GetInfo(TF_LANGBARITEMINFO* pInfo) override {
        if (!pInfo) return E_INVALIDARG;
        *pInfo = info_;
        return S_OK;
    }

    STDMETHODIMP GetStatus(DWORD* pdwStatus) override {
        if (!pdwStatus) return E_INVALIDARG;
        *pdwStatus = 0;
        return S_OK;
    }

    STDMETHODIMP Show(BOOL fShow) override {
        return sink_ ? sink_->OnUpdate(TF_LBI_STATUS) : (fShow ? S_OK : S_OK);
    }

    STDMETHODIMP GetTooltipString(BSTR* pbstrToolTip) override {
        if (!pbstrToolTip) return E_INVALIDARG;
        std::wstring tip = L"\x677E\x841D\x8F93\x5165\x6CD5 (Liana)";  // 松萝输入法 (Liana)
        if (owner_) {
            const auto& cfg = owner_->Config();
            tip += L" - " + liana::Utf8ToUtf16(liana::ModeShortLabel(cfg.mode, cfg.traditional));
        }
        *pbstrToolTip = SysAllocString(tip.c_str());
        return *pbstrToolTip ? S_OK : E_OUTOFMEMORY;
    }

    // ITfLangBarItemButton
    STDMETHODIMP OnClick(TfLBIClick click, POINT pt, const RECT*) override {
        if (!owner_) return S_OK;
        if (click == TF_LBI_CLK_LEFT) {
            owner_->ToggleChineseEnglishFromUi();
        } else if (click == TF_LBI_CLK_RIGHT) {
            ShowPopupMenu(pt);
        }
        return S_OK;
    }

    STDMETHODIMP InitMenu(ITfMenu* pMenu) override {
        if (!pMenu || !owner_) return S_OK;
        const auto& cfg = owner_->Config();
        const auto langs = liana::LoadKernelLanguages();
        menu_modes_.clear();
        for (size_t i = 0; i < langs.size(); ++i) {
            menu_modes_.push_back(langs[i].id);
            const std::wstring label = liana::Utf8ToUtf16(langs[i].label);
            const DWORD flags = (langs[i].id == cfg.mode) ? TF_LBMENUF_RADIOCHECKED : 0;
            pMenu->AddMenuItem(kMenuModeBase + static_cast<UINT>(i), flags, nullptr, nullptr,
                               label.c_str(), static_cast<ULONG>(label.size()), nullptr);
        }
        pMenu->AddMenuItem(0, TF_LBMENUF_SEPARATOR, nullptr, nullptr, nullptr, 0, nullptr);

        const wchar_t* kTrad = L"\x7E41\x4F53\x8F93\x51FA (Ctrl+Shift+F)";      // 繁体输出
        const wchar_t* kPunct = L"\x4E2D\x6587\x5168\x89D2\x6807\x70B9 (Ctrl+.)"; // 中文全角标点
        const wchar_t* kMulti = L"\x591A\x8BED\x8A00\x82F1\x6587\x5019\x9009 (lll)"; // 多语言英文候选
        const wchar_t* kPetShow = L"\x5524\x51FA\x677E\x841D\x684C\x5BA0";            // 唤出松萝桌宠
        const wchar_t* kPetChat = L"\x548C\x684C\x5BA0\x804A\x5929 (\x6539\x8BBE\x7F6E)..."; // 和桌宠聊天 (改设置)...
        const wchar_t* kQuick = L"\x5FEB\x6377\x529F\x80FD\x9762\x677F (Ctrl+`)";      // 快捷功能面板 (Ctrl+`)
        const wchar_t* kVoice = L"\x79BB\x7EBF\x8BED\x97F3 / \x540C\x4F20 (Ctrl+Alt+S)"; // 离线语音 / 同传 (Ctrl+Alt+S)
        const wchar_t* kAiModels = L"\x672C\x5730 AI \x6A21\x578B\x4E2D\x5FC3...";      // 本地 AI 模型中心...
        const wchar_t* kClipAgent = L"\x526A\x8D34\x677F\x610F\x56FE\x52A9\x624B...";   // 剪贴板意图助手...
        const wchar_t* kPetLink = L"PetLink \x8DE8\x7AEF\x6536\x4EF6\x7BB1...";           // PetLink 跨端收件箱...
        const wchar_t* kSettings = L"\x6253\x5F00\x677E\x841D\x8BBE\x7F6E\x4E0E\x8BCD\x5E93\x7BA1\x7406..."; // 打开松萝设置与词库管理...

        pMenu->AddMenuItem(kMenuToggleTrad, cfg.traditional ? TF_LBMENUF_CHECKED : 0,
                           nullptr, nullptr, kTrad, static_cast<ULONG>(wcslen(kTrad)), nullptr);
        pMenu->AddMenuItem(kMenuTogglePunct, cfg.full_width_punctuation ? TF_LBMENUF_CHECKED : 0,
                           nullptr, nullptr, kPunct, static_cast<ULONG>(wcslen(kPunct)), nullptr);
        pMenu->AddMenuItem(kMenuToggleMultiEn, cfg.target_language == "en" ? TF_LBMENUF_CHECKED : 0,
                           nullptr, nullptr, kMulti, static_cast<ULONG>(wcslen(kMulti)), nullptr);
        pMenu->AddMenuItem(0, TF_LBMENUF_SEPARATOR, nullptr, nullptr, nullptr, 0, nullptr);
        pMenu->AddMenuItem(kMenuOpenQuickPanel, 0, nullptr, nullptr, kQuick,
                           static_cast<ULONG>(wcslen(kQuick)), nullptr);
        pMenu->AddMenuItem(kMenuOpenVoice, 0, nullptr, nullptr, kVoice,
                           static_cast<ULONG>(wcslen(kVoice)), nullptr);
        pMenu->AddMenuItem(kMenuOpenAiModels, 0, nullptr, nullptr, kAiModels,
                           static_cast<ULONG>(wcslen(kAiModels)), nullptr);
        pMenu->AddMenuItem(kMenuOpenClipAgent, 0, nullptr, nullptr, kClipAgent,
                           static_cast<ULONG>(wcslen(kClipAgent)), nullptr);
        pMenu->AddMenuItem(kMenuOpenPetLink, 0, nullptr, nullptr, kPetLink,
                           static_cast<ULONG>(wcslen(kPetLink)), nullptr);
        pMenu->AddMenuItem(kMenuOpenPet, 0, nullptr, nullptr, kPetShow,
                           static_cast<ULONG>(wcslen(kPetShow)), nullptr);
        pMenu->AddMenuItem(kMenuOpenPetChat, 0, nullptr, nullptr, kPetChat,
                           static_cast<ULONG>(wcslen(kPetChat)), nullptr);
        pMenu->AddMenuItem(kMenuOpenSettings, 0, nullptr, nullptr, kSettings,
                           static_cast<ULONG>(wcslen(kSettings)), nullptr);
        return S_OK;
    }

    STDMETHODIMP OnMenuSelect(UINT wID) override {
        if (!owner_) return S_OK;
        if (wID >= kMenuModeBase && wID < kMenuModeBase + menu_modes_.size()) {
            owner_->SwitchModeFromUi(menu_modes_[wID - kMenuModeBase]);
            return S_OK;
        }
        switch (wID) {
            case kMenuToggleCnEn: owner_->ToggleChineseEnglishFromUi(); break;
            case kMenuToggleTrad: owner_->ToggleTraditionalFromUi(); break;
            case kMenuTogglePunct: owner_->TogglePunctuationFromUi(); break;
            case kMenuToggleMultiEn: owner_->ToggleTargetEnglishFromUi(); break;
            case kMenuOpenQuickPanel: owner_->OpenToolsApp(L"--quick"); break;
            case kMenuOpenVoice: owner_->OpenAiApp(L"--voice"); break;
            case kMenuOpenAiModels: owner_->OpenAiApp(L"--models"); break;
            case kMenuOpenClipAgent: owner_->OpenLinkApp(L"--agent"); break;
            case kMenuOpenPetLink: owner_->OpenLinkApp(L"--petlink"); break;
            case kMenuOpenPet: owner_->OpenPetApp(false); break;
            case kMenuOpenPetChat: owner_->OpenPetApp(true); break;
            case kMenuOpenSettings: owner_->OpenSettingsApp(); break;
            default: break;
        }
        return S_OK;
    }

    STDMETHODIMP GetIcon(HICON* phIcon) override {
        if (!phIcon) return E_INVALIDARG;
        *phIcon = nullptr;
        return S_OK;
    }

    STDMETHODIMP GetText(BSTR* pbstrText) override {
        if (!pbstrText) return E_INVALIDARG;
        std::wstring label = L"\x4E2D";  // 中
        if (owner_) {
            const auto& cfg = owner_->Config();
            label = liana::Utf8ToUtf16(liana::ModeShortLabel(cfg.mode, cfg.traditional));
        }
        *pbstrText = SysAllocString(label.c_str());
        return *pbstrText ? S_OK : E_OUTOFMEMORY;
    }

    // ITfSource
    STDMETHODIMP AdviseSink(REFIID riid, IUnknown* punk, DWORD* pdwCookie) override {
        if (!pdwCookie) return E_INVALIDARG;
        if (riid != IID_ITfLangBarItemSink) return CONNECT_E_CANNOTCONNECT;
        if (sink_) return CONNECT_E_ADVISELIMIT;
        if (FAILED(punk->QueryInterface(IID_ITfLangBarItemSink, reinterpret_cast<void**>(&sink_)))) {
            return E_NOINTERFACE;
        }
        *pdwCookie = 1;
        return S_OK;
    }

    STDMETHODIMP UnadviseSink(DWORD dwCookie) override {
        if (dwCookie != 1 || !sink_) return CONNECT_E_NOCONNECTION;
        sink_->Release();
        sink_ = nullptr;
        return S_OK;
    }

private:
    void ShowPopupMenu(POINT pt) {
        if (!owner_) return;
        HMENU menu = CreatePopupMenu();
        if (!menu) return;
        const auto& cfg = owner_->Config();
        const auto langs = liana::LoadKernelLanguages();
        menu_modes_.clear();
        for (size_t i = 0; i < langs.size(); ++i) {
            menu_modes_.push_back(langs[i].id);
            const std::wstring label = liana::Utf8ToUtf16(langs[i].label);
            AppendMenuW(menu, MF_STRING | (langs[i].id == cfg.mode ? MF_CHECKED : 0),
                        kMenuModeBase + static_cast<UINT>(i), label.c_str());
        }
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING | (cfg.traditional ? MF_CHECKED : 0),
                    kMenuToggleTrad, L"\x7E41\x4F53\x8F93\x51FA (Ctrl+Shift+F)");
        AppendMenuW(menu, MF_STRING | (cfg.full_width_punctuation ? MF_CHECKED : 0),
                    kMenuTogglePunct, L"\x4E2D\x6587\x5168\x89D2\x6807\x70B9 (Ctrl+.)");
        AppendMenuW(menu, MF_STRING | (cfg.target_language == "en" ? MF_CHECKED : 0),
                    kMenuToggleMultiEn, L"\x591A\x8BED\x8A00\x82F1\x6587\x5019\x9009 (lll)");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, kMenuOpenQuickPanel,
                    L"\x5FEB\x6377\x529F\x80FD\x9762\x677F (Ctrl+`)");
        AppendMenuW(menu, MF_STRING, kMenuOpenVoice,
                    L"\x79BB\x7EBF\x8BED\x97F3 / \x540C\x4F20 (Ctrl+Alt+S)");
        AppendMenuW(menu, MF_STRING, kMenuOpenAiModels,
                    L"\x672C\x5730 AI \x6A21\x578B\x4E2D\x5FC3...");
        AppendMenuW(menu, MF_STRING, kMenuOpenClipAgent,
                    L"\x526A\x8D34\x677F\x610F\x56FE\x52A9\x624B...");
        AppendMenuW(menu, MF_STRING, kMenuOpenPetLink,
                    L"PetLink \x8DE8\x7AEF\x6536\x4EF6\x7BB1...");
        AppendMenuW(menu, MF_STRING, kMenuOpenPet,
                    L"\x5524\x51FA\x677E\x841D\x684C\x5BA0");
        AppendMenuW(menu, MF_STRING, kMenuOpenPetChat,
                    L"\x548C\x684C\x5BA0\x804A\x5929 (\x6539\x8BBE\x7F6E)...");
        AppendMenuW(menu, MF_STRING, kMenuOpenSettings,
                    L"\x6253\x5F00\x677E\x841D\x8BBE\x7F6E\x4E0E\x8BCD\x5E93\x7BA1\x7406...");

        HWND fg = GetForegroundWindow();
        const UINT cmd = static_cast<UINT>(
            TrackPopupMenuEx(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, fg, nullptr));
        DestroyMenu(menu);
        if (cmd != 0) OnMenuSelect(cmd);
    }

    LONG ref_ = 1;
    CTextService* owner_ = nullptr;
    ITfLangBarItemSink* sink_ = nullptr;
    TF_LANGBARITEMINFO info_{};
    std::vector<std::string> menu_modes_;
};

// ---- CTextService 生命周期 ----

CTextService::CTextService() {
    InterlockedIncrement(&g_cDllRef);
}

CTextService::~CTextService() {
    Deactivate();
    InterlockedDecrement(&g_cDllRef);
}

STDMETHODIMP CTextService::QueryInterface(REFIID riid, void** ppv) {
    if (!ppv) return E_INVALIDARG;
    *ppv = nullptr;
    if (riid == IID_IUnknown || riid == IID_ITfTextInputProcessor || riid == IID_ITfTextInputProcessorEx) {
        *ppv = static_cast<ITfTextInputProcessorEx*>(this);
    } else if (riid == IID_ITfKeyEventSink) {
        *ppv = static_cast<ITfKeyEventSink*>(this);
    } else if (riid == IID_ITfThreadMgrEventSink) {
        *ppv = static_cast<ITfThreadMgrEventSink*>(this);
    } else if (riid == IID_ITfCompositionSink) {
        *ppv = static_cast<ITfCompositionSink*>(this);
    } else if (riid == IID_ITfDisplayAttributeProvider) {
        *ppv = static_cast<ITfDisplayAttributeProvider*>(this);
    }
    if (*ppv) {
        AddRef();
        return S_OK;
    }
    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) CTextService::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&ref_));
}

STDMETHODIMP_(ULONG) CTextService::Release() {
    const ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_));
    if (c == 0) delete this;
    return c;
}

// ---- Activate / ActivateEx / Deactivate ----

STDMETHODIMP CTextService::Activate(ITfThreadMgr* ptim, TfClientId tid) {
    return ActivateEx(ptim, tid, 0);
}

STDMETHODIMP CTextService::ActivateEx(ITfThreadMgr* ptim, TfClientId tid, DWORD dwFlags) {
    if (!ptim) return E_INVALIDARG;
    thread_mgr_ = ptim;
    thread_mgr_->AddRef();
    client_id_ = tid;
    activate_flags_ = dwFlags;

    base_dict_path_ = liana::GetBundledBaseDictPathUtf8(g_hInst);
    user_dicts_dir_ = liana::GetUserDictsDirUtf8();
    const std::string cfg_path = liana::GetConfigFilePathUtf8();
    const liana::LianaConfig cfg = liana::LoadConfigFromPath(cfg_path);
    config_mtime_ = liana::GetFileWriteTimeTicksUtf8(cfg_path);
    dict_stamp_mtime_ = liana::GetFileWriteTimeTicksUtf8(liana::GetDictVersionStampPathUtf8());

    if (!core_.Init(cfg, base_dict_path_, user_dicts_dir_)) {
        Deactivate();
        return E_OUTOFMEMORY;
    }

    // 导入已持久化的用户词频、按应用模式记忆、自进化账本与营养库
    std::string user_tsv, app_tsv, evo_tsv, nut_tsv;
    liana::ReadTextFileUtf8(liana::GetUserModelPathUtf8(), &user_tsv);
    user_model_mtime_ = liana::GetFileWriteTimeTicksUtf8(liana::GetUserModelPathUtf8());
    liana::ReadTextFileUtf8(liana::GetAppModePathUtf8(), &app_tsv);
    liana::ReadTextFileUtf8(liana::GetEvolutionPathUtf8(), &evo_tsv);
    liana::ReadTextFileUtf8(liana::GetNutritionPathUtf8(), &nut_tsv);
    core_.ImportUserData(user_tsv, app_tsv, evo_tsv, nut_tsv);

    InitDisplayAttributeAtom();
    if (!InitThreadMgrEventSink() || !InitKeyEventSink()) {
        Deactivate();
        return E_FAIL;
    }
    InitPreservedKeys();
    InitLangBarItem();

    liana::CandidateUiCallbacks cbs;
    cbs.on_select = [this](int slot) {
        ITfContext* ctx = GetFocusedContext();
        const auto act = core_.SelectVisibleCandidate(slot, CurrentUnixSeconds());
        ApplyKeyAction(ctx, act);
        if (ctx) ctx->Release();
    };
    cbs.on_pin = [this](int slot) {
        ITfContext* ctx = GetFocusedContext();
        const auto act = core_.PinVisibleCandidate(slot);
        ApplyKeyAction(ctx, act);
        if (ctx) ctx->Release();
    };
    cbs.on_ban = [this](int slot) {
        ITfContext* ctx = GetFocusedContext();
        const auto act = core_.BanVisibleCandidate(slot);
        ApplyKeyAction(ctx, act);
        if (ctx) ctx->Release();
    };
    cbs.on_page_delta = [this](int delta) {
        ITfContext* ctx = GetFocusedContext();
        const auto act = core_.PageDelta(delta);
        ApplyKeyAction(ctx, act);
        if (ctx) ctx->Release();
    };
    cbs.on_open_settings = [this]() { OpenSettingsApp(); };
    cbs.on_external_config_reload = [this]() { ReloadConfigFromDisk(); };
    cbs.on_external_dict_reload = [this]() { ReloadDictFromDisk(true); };
    cbs.on_pause_timer = [this]() {
        ITfContext* ctx = GetFocusedContext();
        const auto act = core_.TriggerPauseRerank();
        ApplyKeyAction(ctx, act);
        if (ctx) ctx->Release();
    };
    ui_.Create(g_hInst, std::move(cbs));

    SyncForegroundAppContext();
    RefreshLangBar();
    return S_OK;
}

STDMETHODIMP CTextService::Deactivate() {
    SaveUserData(true);
    ui_.Destroy();

    if (composition_) {
        composition_->Release();
        composition_ = nullptr;
    }
    UninitLangBarItem();
    UninitPreservedKeys();
    UninitKeyEventSink();
    UninitThreadMgrEventSink();
    core_.Shutdown();

    if (thread_mgr_) {
        thread_mgr_->Release();
        thread_mgr_ = nullptr;
    }
    client_id_ = TF_CLIENTID_NULL;
    return S_OK;
}

// ---- TSF Sinks 与辅助初始化 ----

bool CTextService::InitKeyEventSink() {
    if (!thread_mgr_) return false;
    ITfKeystrokeMgr* ks = nullptr;
    if (FAILED(thread_mgr_->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&ks))) || !ks) {
        return false;
    }
    const HRESULT hr = ks->AdviseKeyEventSink(client_id_, static_cast<ITfKeyEventSink*>(this), TRUE);
    ks->Release();
    return SUCCEEDED(hr);
}

void CTextService::UninitKeyEventSink() {
    if (!thread_mgr_ || client_id_ == TF_CLIENTID_NULL) return;
    ITfKeystrokeMgr* ks = nullptr;
    if (SUCCEEDED(thread_mgr_->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&ks))) && ks) {
        ks->UnadviseKeyEventSink(client_id_);
        ks->Release();
    }
}

bool CTextService::InitThreadMgrEventSink() {
    if (!thread_mgr_) return false;
    ITfSource* src = nullptr;
    if (FAILED(thread_mgr_->QueryInterface(IID_ITfSource, reinterpret_cast<void**>(&src))) || !src) {
        return false;
    }
    const HRESULT hr = src->AdviseSink(IID_ITfThreadMgrEventSink,
                                       static_cast<ITfThreadMgrEventSink*>(this),
                                       &thread_mgr_sink_cookie_);
    src->Release();
    return SUCCEEDED(hr);
}

void CTextService::UninitThreadMgrEventSink() {
    if (!thread_mgr_ || thread_mgr_sink_cookie_ == TF_INVALID_COOKIE) return;
    ITfSource* src = nullptr;
    if (SUCCEEDED(thread_mgr_->QueryInterface(IID_ITfSource, reinterpret_cast<void**>(&src))) && src) {
        src->UnadviseSink(thread_mgr_sink_cookie_);
        src->Release();
    }
    thread_mgr_sink_cookie_ = TF_INVALID_COOKIE;
}

bool CTextService::InitPreservedKeys() {
    if (!thread_mgr_) return false;
    ITfKeystrokeMgr* ks = nullptr;
    if (FAILED(thread_mgr_->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&ks))) || !ks) {
        return false;
    }
    TF_PRESERVEDKEY pk{};
    pk.uVKey = 'V';
    pk.uModifiers = TF_MOD_CONTROL | TF_MOD_ALT;
    const wchar_t desc[] = L"Liana Mac Clipboard Pull";
    ks->PreserveKey(client_id_, GUID_LianaPreservedKeyPeerPull, &pk, desc, static_cast<ULONG>(wcslen(desc)));

    TF_PRESERVEDKEY qp{};
    qp.uVKey = VK_OEM_3;
    qp.uModifiers = TF_MOD_CONTROL;
    const wchar_t qdesc[] = L"Liana Quick Panel";
    ks->PreserveKey(client_id_, GUID_LianaPreservedKeyQuickPanel, &qp, qdesc, static_cast<ULONG>(wcslen(qdesc)));

    TF_PRESERVEDKEY vk{};
    vk.uVKey = 'S';
    vk.uModifiers = TF_MOD_CONTROL | TF_MOD_ALT;
    const wchar_t vdesc[] = L"Liana Offline Voice Dictation";
    ks->PreserveKey(client_id_, GUID_LianaPreservedKeyVoice, &vk, vdesc, static_cast<ULONG>(wcslen(vdesc)));
    ks->Release();
    return true;
}

void CTextService::UninitPreservedKeys() {
    if (!thread_mgr_) return;
    ITfKeystrokeMgr* ks = nullptr;
    if (SUCCEEDED(thread_mgr_->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&ks))) && ks) {
        TF_PRESERVEDKEY pk{};
        pk.uVKey = 'V';
        pk.uModifiers = TF_MOD_CONTROL | TF_MOD_ALT;
        ks->UnpreserveKey(GUID_LianaPreservedKeyPeerPull, &pk);

        TF_PRESERVEDKEY qp{};
        qp.uVKey = VK_OEM_3;
        qp.uModifiers = TF_MOD_CONTROL;
        ks->UnpreserveKey(GUID_LianaPreservedKeyQuickPanel, &qp);

        TF_PRESERVEDKEY vk{};
        vk.uVKey = 'S';
        vk.uModifiers = TF_MOD_CONTROL | TF_MOD_ALT;
        ks->UnpreserveKey(GUID_LianaPreservedKeyVoice, &vk);
        ks->Release();
    }
}

void CTextService::InitDisplayAttributeAtom() {
    ITfCategoryMgr* cat = nullptr;
    if (SUCCEEDED(CoCreateInstance(GUID_LianaClsidCategoryMgr, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_ITfCategoryMgr, reinterpret_cast<void**>(&cat))) && cat) {
        cat->RegisterGUID(GUID_LianaDisplayAttributeInput, &display_attr_atom_);
        cat->Release();
    }
}

void CTextService::InitLangBarItem() {
    if (!thread_mgr_) return;
    ITfLangBarItemMgr* mgr = nullptr;
    if (SUCCEEDED(thread_mgr_->QueryInterface(IID_ITfLangBarItemMgr, reinterpret_cast<void**>(&mgr))) && mgr) {
        lang_bar_item_ = new (std::nothrow) CLangBarItemButton(this);
        if (lang_bar_item_) {
            if (FAILED(mgr->AddItem(lang_bar_item_))) {
                lang_bar_item_->Release();
                lang_bar_item_ = nullptr;
            }
        }
        mgr->Release();
    }
}

void CTextService::UninitLangBarItem() {
    if (!lang_bar_item_) return;
    lang_bar_item_->DetachOwner();
    if (thread_mgr_) {
        ITfLangBarItemMgr* mgr = nullptr;
        if (SUCCEEDED(thread_mgr_->QueryInterface(IID_ITfLangBarItemMgr, reinterpret_cast<void**>(&mgr))) && mgr) {
            mgr->RemoveItem(lang_bar_item_);
            mgr->Release();
        }
    }
    lang_bar_item_->Release();
    lang_bar_item_ = nullptr;
}

void CTextService::RefreshLangBar() {
    if (lang_bar_item_) lang_bar_item_->NotifyUpdate();
}

ITfContext* CTextService::GetFocusedContext() const {
    if (!thread_mgr_) return nullptr;
    ITfDocumentMgr* doc = nullptr;
    if (FAILED(thread_mgr_->GetFocus(&doc)) || !doc) return nullptr;
    ITfContext* ctx = nullptr;
    doc->GetTop(&ctx);
    doc->Release();
    return ctx;
}

void CTextService::RunEditSession(ITfContext* ctx, liana::EditOp op, const std::string& utf8_text) {
    if (!ctx) return;
    liana::EditSessionCallbacks cb;
    cb.composition_slot = &composition_;
    cb.composition_sink = static_cast<ITfCompositionSink*>(this);
    cb.display_attr_atom = display_attr_atom_;
    cb.out_caret_rect = &last_caret_rect_;
    cb.out_has_caret_rect = &has_caret_rect_;

    auto* es = new (std::nothrow) liana::CLianaEditSession(ctx, op, liana::Utf8ToUtf16(utf8_text), cb);
    if (!es) return;
    HRESULT hr_session = S_OK;
    const DWORD flags = (op == liana::EditOp::kQueryCaretRect)
        ? (TF_ES_SYNC | TF_ES_READ)
        : (TF_ES_SYNC | TF_ES_READWRITE);
    ctx->RequestEditSession(client_id_, es, flags, &hr_session);
    es->Release();
}

RECT CTextService::ResolveAnchorRect(ITfContext* ctx) {
    if (!has_caret_rect_ && ctx) {
        RunEditSession(ctx, liana::EditOp::kQueryCaretRect, "");
    }
    if (has_caret_rect_) {
        return last_caret_rect_;
    }
    // 兜底：GUI 线程光标或鼠标位置（适配 Electron/旧控件）
    GUITHREADINFO gti{};
    gti.cbSize = sizeof(gti);
    if (GetGUIThreadInfo(0, &gti) && gti.hwndCaret) {
        POINT pt{gti.rcCaret.left, gti.rcCaret.bottom};
        ClientToScreen(gti.hwndCaret, &pt);
        return RECT{pt.x, pt.y - 20, pt.x + 2, pt.y};
    }
    POINT cursor{};
    GetCursorPos(&cursor);
    return RECT{cursor.x, cursor.y - 20, cursor.x + 2, cursor.y};
}

void CTextService::ApplyKeyAction(ITfContext* ctx, const liana::KeyAction& action) {
    if (action.has_commit) {
        RunEditSession(ctx, liana::EditOp::kCommitText, action.commit_text);
        if (core_.Config().pet_enabled) {
            PostPetEvent(liana::PetIpcEventType::kCommit, CountUtf8Codepoints(action.commit_text), 0);
        }
    } else if (action.clear_preedit) {
        RunEditSession(ctx, liana::EditOp::kCancelComposition, "");
    } else if (action.update_preedit) {
        RunEditSession(ctx, liana::EditOp::kUpdatePreedit, action.preedit);
    }

    if (action.refresh_ui) {
        const auto vm = core_.BuildCandidateViewModel();
        if (vm.visible) {
            ui_.Update(vm, core_.Config(), ResolveAnchorRect(ctx));
            if (!vm.is_prediction) ui_.ArmPauseTimer();
            else ui_.CancelPauseTimer();
        } else {
            ui_.Hide();
        }
        RefreshLangBar();
    }

    if (action.show_toast && !action.toast_text.empty()) {
        ui_.ShowToast(action.toast_text, core_.Config(), ResolveAnchorRect(ctx));
    }

    if (action.save_config) {
        const std::string cfg_path = liana::GetConfigFilePathUtf8();
        liana::SaveConfigToPath(cfg_path, core_.Config());
        config_mtime_ = liana::GetFileWriteTimeTicksUtf8(cfg_path);
        RefreshLangBar();
    }

    if (action.save_user_data) {
        user_data_dirty_ = true;
        SaveUserData(false);
    }
}

void CTextService::SyncForegroundAppContext() {
    const std::string app = ForegroundAppBasename();
    if (app.empty()) return;
    const auto act = core_.OnAppFocusChanged(app, CurrentLocalHour(), CurrentUnixSeconds());
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, act);
    if (ctx) ctx->Release();
}

void CTextService::CheckExternalReloads() {
    const std::string cfg_path = liana::GetConfigFilePathUtf8();
    const uint64_t cm = liana::GetFileWriteTimeTicksUtf8(cfg_path);
    if (cm != 0 && cm != config_mtime_) {
        ReloadConfigFromDisk();
    }
    const std::string stamp_path = liana::GetDictVersionStampPathUtf8();
    const uint64_t dm = liana::GetFileWriteTimeTicksUtf8(stamp_path);
    if (dm != 0 && dm != dict_stamp_mtime_) {
        ReloadDictFromDisk(false);
    }
}

void CTextService::ReloadConfigFromDisk() {
    const std::string cfg_path = liana::GetConfigFilePathUtf8();
    config_mtime_ = liana::GetFileWriteTimeTicksUtf8(cfg_path);
    const liana::LianaConfig cfg = liana::LoadConfigFromPath(cfg_path);
    core_.ApplyConfig(cfg);
    RefreshLangBar();
    if (core_.HasComposition() || core_.HasPredictions()) {
        ITfContext* ctx = GetFocusedContext();
        ui_.Update(core_.BuildCandidateViewModel(), core_.Config(), ResolveAnchorRect(ctx));
        if (ctx) ctx->Release();
    }
}

void CTextService::ReloadDictFromDisk(bool show_toast) {
    dict_stamp_mtime_ = liana::GetFileWriteTimeTicksUtf8(liana::GetDictVersionStampPathUtf8());
    const int count = core_.ReloadDictionary(base_dict_path_, user_dicts_dir_);
    MergeExternalUserModelIfChanged();
    if (show_toast && count >= 0) {
        ITfContext* ctx = GetFocusedContext();
        ui_.ShowToast("\xE8\xAF\x8D\xE5\xBA\x93\xE5\xB7\xB2\xE9\x87\x8D\xE8\xBD\xBD",
                      core_.Config(), ResolveAnchorRect(ctx));
        if (ctx) ctx->Release();
    }
}

// 其他进程（PetLink 跨端同步、设置中心导入、另一个应用里的 TSF 实例）改写了 user_model.tsv：
// 以「同名取较大」并回内存，避免下一次自动保存把外部合并结果覆盖掉
void CTextService::MergeExternalUserModelIfChanged() {
    if (!core_.IsReady()) return;
    const std::string path = liana::GetUserModelPathUtf8();
    const uint64_t mtime = liana::GetFileWriteTimeTicksUtf8(path);
    if (mtime == 0 || mtime == user_model_mtime_) return;
    user_model_mtime_ = mtime;
    std::string disk;
    if (!liana::ReadTextFileUtf8(path, &disk) || disk.empty()) return;
    int changed = 0;
    const std::string merged = liana::MergeWordFreqMaxIntoUserModel(core_.ExportUserModel(), disk, &changed);
    if (changed > 0) core_.ImportUserData(merged, "", "", "");
}

void CTextService::SaveUserData(bool force) {
    if (!user_data_dirty_ || !core_.IsReady()) return;
    const uint64_t now = GetTickCount64();
    if (!force && (now - last_save_tick_) < 15000) return;

    last_save_tick_ = now;
    user_data_dirty_ = false;
    MergeExternalUserModelIfChanged();
    liana::WriteTextFileUtf8(liana::GetUserModelPathUtf8(), core_.ExportUserModel());
    user_model_mtime_ = liana::GetFileWriteTimeTicksUtf8(liana::GetUserModelPathUtf8());
    liana::WriteTextFileUtf8(liana::GetAppModePathUtf8(), core_.ExportAppMode());
    liana::WriteTextFileUtf8(liana::GetEvolutionPathUtf8(), core_.ExportEvolution());
    liana::WriteTextFileUtf8(liana::GetNutritionPathUtf8(), core_.ExportNutrition());
}

// ---- UI 触发动作 ----

void CTextService::ToggleChineseEnglishFromUi() {
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, core_.ToggleChineseEnglish(CurrentUnixSeconds()));
    if (ctx) ctx->Release();
}

void CTextService::SwitchModeFromUi(const std::string& mode_id) {
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, core_.SwitchMode(mode_id, true, true, CurrentUnixSeconds()));
    if (ctx) ctx->Release();
}

void CTextService::ToggleTraditionalFromUi() {
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, core_.ToggleTraditional());
    if (ctx) ctx->Release();
}

void CTextService::TogglePunctuationFromUi() {
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, core_.TogglePunctuation());
    if (ctx) ctx->Release();
}

void CTextService::ToggleTargetEnglishFromUi() {
    ITfContext* ctx = GetFocusedContext();
    ApplyKeyAction(ctx, core_.ToggleTargetLanguageEnglish());
    if (ctx) ctx->Release();
}

void CTextService::OpenSettingsApp() {
    const std::wstring exe = FindSiblingExe(L"liana-settings.exe");
    ShellExecuteW(nullptr, L"open", exe.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
}

void CTextService::OpenPetApp(bool open_chat) {
    HWND pet = FindWindowW(L"LianaPetWindowClass", nullptr);
    if (pet) {
        PostPetEvent(open_chat ? liana::PetIpcEventType::kOpenChat : liana::PetIpcEventType::kShowWindow);
        return;
    }
    const std::wstring exe = FindSiblingExe(L"liana-pet.exe");
    ShellExecuteW(nullptr, L"open", exe.c_str(),
                  open_chat ? L"--chat" : nullptr, nullptr, SW_SHOWNOACTIVATE);
}

void CTextService::OpenToolsApp(const wchar_t* arg) {
    const std::wstring exe = FindSiblingExe(L"liana-tools.exe");
    ShellExecuteW(nullptr, L"open", exe.c_str(), arg, nullptr, SW_SHOWNORMAL);
}

void CTextService::OpenAiApp(const wchar_t* arg) {
    const std::wstring exe = FindSiblingExe(L"liana-ai.exe");
    ShellExecuteW(nullptr, L"open", exe.c_str(), arg, nullptr, SW_SHOWNORMAL);
}

void CTextService::OpenLinkApp(const wchar_t* arg) {
    const std::wstring exe = FindSiblingExe(L"liana-link.exe");
    ShellExecuteW(nullptr, L"open", exe.c_str(), arg, nullptr, SW_SHOWNORMAL);
}

void CTextService::EnsurePetRunningIfEnabled() {
    if (!core_.Config().pet_enabled) return;
    if (FindWindowW(L"LianaPetWindowClass", nullptr) != nullptr) return;
    const uint64_t now = GetTickCount64();
    if (last_pet_launch_tick_ != 0 && (now - last_pet_launch_tick_) < 30000ULL) return;
    last_pet_launch_tick_ = now;
    const std::wstring exe = FindSiblingExe(L"liana-pet.exe");
    if (GetFileAttributesW(exe.c_str()) != INVALID_FILE_ATTRIBUTES) {
        ShellExecuteW(nullptr, L"open", exe.c_str(), nullptr, nullptr, SW_SHOWNOACTIVATE);
    }
}

// ---- ITfKeyEventSink ----

STDMETHODIMP CTextService::OnSetFocus(BOOL fForeground) {
    if (fForeground) {
        CheckExternalReloads();
        SyncForegroundAppContext();
        EnsurePetRunningIfEnabled();
    } else {
        ITfContext* ctx = GetFocusedContext();
        ApplyKeyAction(ctx, core_.OnFocusLost());
        if (ctx) ctx->Release();
        SaveUserData(false);
    }
    return S_OK;
}

STDMETHODIMP CTextService::OnTestKeyDown(ITfContext*, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) {
    if (!pfEaten) return E_INVALIDARG;
    CheckExternalReloads();
    const liana::KeyEvent ev = TranslateWinKey(wParam, lParam);
    *pfEaten = core_.ShouldEatKeyDown(ev) ? TRUE : FALSE;
    return S_OK;
}

STDMETHODIMP CTextService::OnKeyDown(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) {
    if (!pfEaten) return E_INVALIDARG;
    *pfEaten = FALSE;
    CheckExternalReloads();

    const liana::KeyEvent ev = TranslateWinKey(wParam, lParam);
    if (core_.Config().pet_enabled) {
        if (ev.ctrl && !ev.alt) {
            if (wParam == 'Z') PostPetEvent(liana::PetIpcEventType::kShortcut, 'z');
            else if (wParam == 'S') PostPetEvent(liana::PetIpcEventType::kShortcut, 's');
            else if (wParam == 'C') PostPetEvent(liana::PetIpcEventType::kShortcut, 'c');
            else if (wParam == 'V') PostPetEvent(liana::PetIpcEventType::kShortcut, 'v');
        } else if (!ev.ctrl && !ev.alt) {
            if (wParam == VK_BACK || wParam == VK_DELETE) {
                PostPetEvent(liana::PetIpcEventType::kDelete, 1);
            } else if (wParam == VK_RETURN) {
                PostPetEvent(liana::PetIpcEventType::kEnter);
            } else if (wParam == VK_TAB) {
                PostPetEvent(liana::PetIpcEventType::kTab);
            } else if (wParam == VK_ESCAPE) {
                PostPetEvent(liana::PetIpcEventType::kEsc);
            } else if (wParam == VK_LEFT) {
                PostPetEvent(liana::PetIpcEventType::kArrow, 0);
            } else if (wParam == VK_RIGHT) {
                PostPetEvent(liana::PetIpcEventType::kArrow, 1);
            } else if (wParam == VK_UP) {
                PostPetEvent(liana::PetIpcEventType::kArrow, 2);
            } else if (wParam == VK_DOWN) {
                PostPetEvent(liana::PetIpcEventType::kArrow, 3);
            } else {
                PostPetEvent(liana::PetIpcEventType::kKey, static_cast<uint16_t>(wParam & 0xFFFFu));
            }
        }
    }
    const liana::KeyAction act = core_.OnKeyDown(ev);
    *pfEaten = act.eaten ? TRUE : FALSE;
    ApplyKeyAction(pic, act);
    return S_OK;
}

STDMETHODIMP CTextService::OnTestKeyUp(ITfContext*, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) {
    if (!pfEaten) return E_INVALIDARG;
    const liana::KeyEvent ev = TranslateWinKey(wParam, lParam);
    *pfEaten = core_.ShouldEatKeyUp(ev) ? TRUE : FALSE;
    return S_OK;
}

STDMETHODIMP CTextService::OnKeyUp(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) {
    if (!pfEaten) return E_INVALIDARG;
    const liana::KeyEvent ev = TranslateWinKey(wParam, lParam);
    const liana::KeyAction act = core_.OnKeyUp(ev);
    *pfEaten = act.eaten ? TRUE : FALSE;
    ApplyKeyAction(pic, act);
    return S_OK;
}

STDMETHODIMP CTextService::OnPreservedKey(ITfContext* pic, REFGUID rguid, BOOL* pfEaten) {
    if (!pfEaten) return E_INVALIDARG;
    *pfEaten = FALSE;
    if (IsEqualGUID(rguid, GUID_LianaPreservedKeyQuickPanel)) {
        OpenToolsApp(L"--quick");
        *pfEaten = TRUE;
        return S_OK;
    }
    if (IsEqualGUID(rguid, GUID_LianaPreservedKeyVoice)) {
        OpenAiApp(L"--voice");
        *pfEaten = TRUE;
        return S_OK;
    }
    if (IsEqualGUID(rguid, GUID_LianaPreservedKeyPeerPull)) {
        const std::string text = RunPeerPull();
        if (!text.empty()) {
            CopyUtf8ToClipboard(text);
            if (pic) {
                RunEditSession(pic, liana::EditOp::kCommitText, text);
            }
            ui_.ShowToast("\xE5\xB7\xB2\xE6\x8B\x89\xE5\x8F\x96 Mac \xE5\x89\xAA\xE8\xB4\xB4\xE6\x9D\xBF",
                          core_.Config(), ResolveAnchorRect(pic));
            *pfEaten = TRUE;
        }
    }
    return S_OK;
}

// ---- ITfThreadMgrEventSink ----

STDMETHODIMP CTextService::OnInitDocumentMgr(ITfDocumentMgr*) { return S_OK; }
STDMETHODIMP CTextService::OnUninitDocumentMgr(ITfDocumentMgr*) { return S_OK; }

STDMETHODIMP CTextService::OnSetFocus(ITfDocumentMgr* pdimFocus, ITfDocumentMgr* pdimPrevFocus) {
    if (pdimPrevFocus && core_.HasComposition()) {
        ITfContext* prev_ctx = nullptr;
        if (SUCCEEDED(pdimPrevFocus->GetTop(&prev_ctx)) && prev_ctx) {
            ApplyKeyAction(prev_ctx, core_.OnFocusLost());
            prev_ctx->Release();
        }
    }
    has_caret_rect_ = false;
    if (pdimFocus) {
        CheckExternalReloads();
        SyncForegroundAppContext();
    } else {
        ui_.Hide();
    }
    return S_OK;
}

STDMETHODIMP CTextService::OnPushContext(ITfContext*) { return S_OK; }
STDMETHODIMP CTextService::OnPopContext(ITfContext*) { return S_OK; }

// ---- ITfCompositionSink ----

STDMETHODIMP CTextService::OnCompositionTerminated(TfEditCookie, ITfComposition* pComposition) {
    if (composition_ && composition_ == pComposition) {
        composition_->Release();
        composition_ = nullptr;
    }
    const auto act = core_.OnCompositionTerminated();
    if (act.refresh_ui) ui_.Hide();
    return S_OK;
}

// ---- ITfDisplayAttributeProvider ----

STDMETHODIMP CTextService::EnumDisplayAttributeInfo(IEnumTfDisplayAttributeInfo** ppEnum) {
    if (!ppEnum) return E_INVALIDARG;
    auto* e = new (std::nothrow) liana::CLianaEnumDisplayAttributeInfo();
    if (!e) return E_OUTOFMEMORY;
    *ppEnum = e;
    return S_OK;
}

STDMETHODIMP CTextService::GetDisplayAttributeInfo(REFGUID guid, ITfDisplayAttributeInfo** ppInfo) {
    if (!ppInfo) return E_INVALIDARG;
    *ppInfo = nullptr;
    if (IsEqualGUID(guid, GUID_LianaDisplayAttributeInput)) {
        auto* info = new (std::nothrow) liana::CLianaDisplayAttributeInfo();
        if (!info) return E_OUTOFMEMORY;
        *ppInfo = info;
        return S_OK;
    }
    return E_INVALIDARG;
}

// ---- COM 类厂与 DLL 入口 ----

class CClassFactory final : public IClassFactory {
public:
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_INVALIDARG;
        *ppv = nullptr;
        if (riid == IID_IUnknown || riid == IID_IClassFactory) {
            *ppv = static_cast<IClassFactory*>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return 2; }
    STDMETHODIMP_(ULONG) Release() override { return 2; }
    STDMETHODIMP CreateInstance(IUnknown* punk, REFIID riid, void** ppv) override {
        if (punk) return CLASS_E_NOAGGREGATION;
        auto* svc = new (std::nothrow) CTextService();
        if (!svc) return E_OUTOFMEMORY;
        const HRESULT hr = svc->QueryInterface(riid, ppv);
        svc->Release();
        return hr;
    }
    STDMETHODIMP LockServer(BOOL fLock) override {
        if (fLock) InterlockedIncrement(&g_cDllRef);
        else InterlockedDecrement(&g_cDllRef);
        return S_OK;
    }
};

static CClassFactory g_factory;

BOOL WINAPI DllMain(HINSTANCE hInst, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_hInst = hInst;
        DisableThreadLibraryCalls(hInst);
    }
    return TRUE;
}

STDAPI DllGetClassObject(REFCLSID rclsid, REFIID riid, void** ppv) {
    if (!IsEqualCLSID(rclsid, CLSID_LianaTextService)) return CLASS_E_CLASSNOTAVAILABLE;
    return g_factory.QueryInterface(riid, ppv);
}

STDAPI DllCanUnloadNow(void) {
    return g_cDllRef == 0 ? S_OK : S_FALSE;
}
