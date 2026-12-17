// Liana Windows COM / CTF / TSF 注册与反注册（regsvr32 liana_tsf.dll / regsvr32 /u liana_tsf.dll）
#include "guids.h"

#include <msctf.h>
#include <objbase.h>
#include <strsafe.h>

namespace {

constexpr LANGID kLianaLangId = MAKELANGID(LANG_CHINESE, SUBLANG_CHINESE_SIMPLIFIED);  // 0x0804
constexpr wchar_t kServiceDesc[] = L"\x677E\x841D\x8F93\x5165\x6CD5 (Liana)";           // 松萝输入法 (Liana)
constexpr wchar_t kProfileDesc[] = L"\x677E\x841D\x8F93\x5165\x6CD5";                   // 松萝输入法

bool GuidToRegString(REFGUID guid, wchar_t* buf, size_t cch) {
    return StringFromGUID2(guid, buf, static_cast<int>(cch)) > 0;
}

bool RegisterInprocServer() {
    wchar_t clsid_str[64]{};
    if (!GuidToRegString(CLSID_LianaTextService, clsid_str, _countof(clsid_str))) return false;

    wchar_t module_path[MAX_PATH]{};
    if (!GetModuleFileNameW(g_hInst, module_path, MAX_PATH)) return false;

    wchar_t key_path[128]{};
    if (FAILED(StringCchPrintfW(key_path, _countof(key_path), L"CLSID\\%s", clsid_str))) return false;

    HKEY hkey = nullptr;
    if (RegCreateKeyExW(HKEY_CLASSES_ROOT, key_path, 0, nullptr, REG_OPTION_NON_VOLATILE,
                        KEY_WRITE, nullptr, &hkey, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    RegSetValueExW(hkey, nullptr, 0, REG_SZ,
                   reinterpret_cast<const BYTE*>(kServiceDesc),
                   static_cast<DWORD>((wcslen(kServiceDesc) + 1) * sizeof(wchar_t)));

    HKEY hsub = nullptr;
    bool ok = false;
    if (RegCreateKeyExW(hkey, L"InprocServer32", 0, nullptr, REG_OPTION_NON_VOLATILE,
                        KEY_WRITE, nullptr, &hsub, nullptr) == ERROR_SUCCESS) {
        const wchar_t threading[] = L"Apartment";
        const LONG r1 = RegSetValueExW(hsub, nullptr, 0, REG_SZ,
                                       reinterpret_cast<const BYTE*>(module_path),
                                       static_cast<DWORD>((wcslen(module_path) + 1) * sizeof(wchar_t)));
        const LONG r2 = RegSetValueExW(hsub, L"ThreadingModel", 0, REG_SZ,
                                       reinterpret_cast<const BYTE*>(threading),
                                       static_cast<DWORD>((wcslen(threading) + 1) * sizeof(wchar_t)));
        ok = (r1 == ERROR_SUCCESS && r2 == ERROR_SUCCESS);
        RegCloseKey(hsub);
    }
    RegCloseKey(hkey);
    return ok;
}

void UnregisterInprocServer() {
    wchar_t clsid_str[64]{};
    if (!GuidToRegString(CLSID_LianaTextService, clsid_str, _countof(clsid_str))) return;
    wchar_t key_path[128]{};
    if (SUCCEEDED(StringCchPrintfW(key_path, _countof(key_path), L"CLSID\\%s", clsid_str))) {
        RegDeleteTreeW(HKEY_CLASSES_ROOT, key_path);
    }
}

HRESULT RegisterProfiles() {
    wchar_t module_path[MAX_PATH]{};
    if (!GetModuleFileNameW(g_hInst, module_path, MAX_PATH)) {
        return HRESULT_FROM_WIN32(GetLastError());
    }

    ITfInputProcessorProfileMgr* mgr = nullptr;
    HRESULT hr = CoCreateInstance(GUID_LianaClsidInputProcessorProfiles, nullptr, CLSCTX_INPROC_SERVER,
                                  IID_ITfInputProcessorProfileMgr, reinterpret_cast<void**>(&mgr));
    if (SUCCEEDED(hr) && mgr) {
        hr = mgr->RegisterProfile(
            CLSID_LianaTextService,
            kLianaLangId,
            GUID_LianaProfile,
            kProfileDesc,
            static_cast<ULONG>(wcslen(kProfileDesc)),
            module_path,
            static_cast<ULONG>(wcslen(module_path)),
            0,
            nullptr,
            0,
            TRUE,
            0);
        mgr->Release();
        return hr;
    }

    // 兼容极老系统回退 ITfInputProcessorProfiles
    ITfInputProcessorProfiles* profiles = nullptr;
    hr = CoCreateInstance(GUID_LianaClsidInputProcessorProfiles, nullptr, CLSCTX_INPROC_SERVER,
                          IID_ITfInputProcessorProfiles, reinterpret_cast<void**>(&profiles));
    if (FAILED(hr) || !profiles) return hr;

    hr = profiles->Register(CLSID_LianaTextService);
    if (SUCCEEDED(hr)) {
        hr = profiles->AddLanguageProfile(
            CLSID_LianaTextService,
            kLianaLangId,
            GUID_LianaProfile,
            kProfileDesc,
            static_cast<ULONG>(wcslen(kProfileDesc)),
            module_path,
            static_cast<ULONG>(wcslen(module_path)),
            0);
    }
    profiles->Release();
    return hr;
}

void UnregisterProfiles() {
    ITfInputProcessorProfileMgr* mgr = nullptr;
    if (SUCCEEDED(CoCreateInstance(GUID_LianaClsidInputProcessorProfiles, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_ITfInputProcessorProfileMgr, reinterpret_cast<void**>(&mgr))) && mgr) {
        mgr->UnregisterProfile(CLSID_LianaTextService, kLianaLangId, GUID_LianaProfile, 0);
        mgr->Release();
    }
    ITfInputProcessorProfiles* profiles = nullptr;
    if (SUCCEEDED(CoCreateInstance(GUID_LianaClsidInputProcessorProfiles, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_ITfInputProcessorProfiles, reinterpret_cast<void**>(&profiles))) && profiles) {
        profiles->Unregister(CLSID_LianaTextService);
        profiles->Release();
    }
}

HRESULT RegisterCategories(bool install) {
    ITfCategoryMgr* cat_mgr = nullptr;
    HRESULT hr = CoCreateInstance(GUID_LianaClsidCategoryMgr, nullptr, CLSCTX_INPROC_SERVER,
                                  IID_ITfCategoryMgr, reinterpret_cast<void**>(&cat_mgr));
    if (FAILED(hr) || !cat_mgr) return hr;

    const GUID kCategories[] = {
        GUID_LianaCatTipKeyboard,
        GUID_LianaCatSecureMode,
        GUID_LianaCatUiElementEnabled,
        GUID_LianaCatInputModeCompartment,
        GUID_LianaCatComless,
        GUID_LianaCatImmersiveSupport,
        GUID_LianaCatSysTraySupport,
        GUID_LianaCatDisplayAttributeProvider,
    };

    for (const GUID& cat : kCategories) {
        if (install) {
            cat_mgr->RegisterCategory(CLSID_LianaTextService, cat, CLSID_LianaTextService);
        } else {
            cat_mgr->UnregisterCategory(CLSID_LianaTextService, cat, CLSID_LianaTextService);
        }
    }
    cat_mgr->Release();
    return S_OK;
}

}  // namespace

STDAPI DllRegisterServer(void) {
    const HRESULT co_hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    const bool need_uninit = SUCCEEDED(co_hr);

    HRESULT hr = E_FAIL;
    if (RegisterInprocServer()) {
        hr = RegisterProfiles();
        if (SUCCEEDED(hr)) {
            hr = RegisterCategories(true);
        }
    }

    if (FAILED(hr)) {
        RegisterCategories(false);
        UnregisterProfiles();
        UnregisterInprocServer();
    }
    if (need_uninit) CoUninitialize();
    return hr;
}

STDAPI DllUnregisterServer(void) {
    const HRESULT co_hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    const bool need_uninit = SUCCEEDED(co_hr);

    RegisterCategories(false);
    UnregisterProfiles();
    UnregisterInprocServer();

    if (need_uninit) CoUninitialize();
    return S_OK;
}
