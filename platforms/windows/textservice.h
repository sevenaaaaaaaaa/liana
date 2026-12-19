// Liana Windows TSF 文本服务（完整版：COM/TSF + 内联预编辑 + DPI 候选窗 + 语言栏 + 热重载）
#ifndef LIANA_TEXTSERVICE_H
#define LIANA_TEXTSERVICE_H

#include <windows.h>
#include <msctf.h>
#include <cstdint>
#include <string>

#include "candidate_window.h"
#include "config.h"
#include "edit_session.h"
#include "guids.h"
#include "ime_core.h"

class CLangBarItemButton;

class CTextService final
    : public ITfTextInputProcessorEx
    , public ITfKeyEventSink
    , public ITfThreadMgrEventSink
    , public ITfCompositionSink
    , public ITfDisplayAttributeProvider {
public:
    CTextService();
    ~CTextService();

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // ITfTextInputProcessor / ITfTextInputProcessorEx
    STDMETHODIMP Activate(ITfThreadMgr* ptim, TfClientId tid) override;
    STDMETHODIMP Deactivate() override;
    STDMETHODIMP ActivateEx(ITfThreadMgr* ptim, TfClientId tid, DWORD dwFlags) override;

    // ITfKeyEventSink
    STDMETHODIMP OnSetFocus(BOOL fForeground) override;
    STDMETHODIMP OnTestKeyDown(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnKeyDown(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnTestKeyUp(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnKeyUp(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnPreservedKey(ITfContext* pic, REFGUID rguid, BOOL* pfEaten) override;

    // ITfThreadMgrEventSink
    STDMETHODIMP OnInitDocumentMgr(ITfDocumentMgr* pdim) override;
    STDMETHODIMP OnUninitDocumentMgr(ITfDocumentMgr* pdim) override;
    STDMETHODIMP OnSetFocus(ITfDocumentMgr* pdimFocus, ITfDocumentMgr* pdimPrevFocus) override;
    STDMETHODIMP OnPushContext(ITfContext* pic) override;
    STDMETHODIMP OnPopContext(ITfContext* pic) override;

    // ITfCompositionSink
    STDMETHODIMP OnCompositionTerminated(TfEditCookie ecWrite, ITfComposition* pComposition) override;

    // ITfDisplayAttributeProvider
    STDMETHODIMP EnumDisplayAttributeInfo(IEnumTfDisplayAttributeInfo** ppEnum) override;
    STDMETHODIMP GetDisplayAttributeInfo(REFGUID guid, ITfDisplayAttributeInfo** ppInfo) override;

    // 供语言栏按钮与候选窗回调使用
    const liana::LianaConfig& Config() const { return core_.Config(); }
    void ToggleChineseEnglishFromUi();
    void SwitchModeFromUi(const std::string& mode_id);
    void ToggleTraditionalFromUi();
    void TogglePunctuationFromUi();
    void ToggleTargetEnglishFromUi();
    void OpenSettingsApp();
    void OpenPetApp(bool open_chat = false);
    void OpenToolsApp(const wchar_t* arg = L"--quick");
    void OpenAiApp(const wchar_t* arg = L"--voice");
    void OpenLinkApp(const wchar_t* arg = L"--agent");

private:
    bool InitKeyEventSink();
    void UninitKeyEventSink();
    bool InitThreadMgrEventSink();
    void UninitThreadMgrEventSink();
    bool InitPreservedKeys();
    void UninitPreservedKeys();
    void InitDisplayAttributeAtom();
    void InitLangBarItem();
    void UninitLangBarItem();

    ITfContext* GetFocusedContext() const;
    void ApplyKeyAction(ITfContext* ctx, const liana::KeyAction& action);
    void RunEditSession(ITfContext* ctx, liana::EditOp op, const std::string& utf8_text);
    RECT ResolveAnchorRect(ITfContext* ctx);
    void SyncForegroundAppContext();
    void CheckExternalReloads();
    void ReloadConfigFromDisk();
    void ReloadDictFromDisk(bool show_toast);
    void SaveUserData(bool force);
    void MergeExternalUserModelIfChanged();
    void RefreshLangBar();
    void EnsurePetRunningIfEnabled();

    LONG ref_ = 1;
    ITfThreadMgr* thread_mgr_ = nullptr;
    TfClientId client_id_ = TF_CLIENTID_NULL;
    DWORD activate_flags_ = 0;

    DWORD thread_mgr_sink_cookie_ = TF_INVALID_COOKIE;
    TfGuidAtom display_attr_atom_ = TF_INVALID_GUIDATOM;
    ITfComposition* composition_ = nullptr;
    CLangBarItemButton* lang_bar_item_ = nullptr;

    liana::ImeControllerCore core_;
    liana::CandidateWindow ui_;

    std::string base_dict_path_;
    std::string user_dicts_dir_;
    uint64_t config_mtime_ = 0;
    uint64_t dict_stamp_mtime_ = 0;
    uint64_t user_model_mtime_ = 0;
    uint64_t last_save_tick_ = 0;
    uint64_t last_pet_launch_tick_ = 0;
    bool user_data_dirty_ = false;
    RECT last_caret_rect_{};
    bool has_caret_rect_ = false;
};

// COM 导出（对应 liana_tsf.def）
STDAPI DllGetClassObject(REFCLSID rclsid, REFIID riid, void** ppv);
STDAPI DllCanUnloadNow(void);
STDAPI DllRegisterServer(void);
STDAPI DllUnregisterServer(void);

#endif  // LIANA_TEXTSERVICE_H
