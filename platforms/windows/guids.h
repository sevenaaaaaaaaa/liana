// Liana Windows TSF GUID 定义（独立声明，避免 INITGUID 与 msctf_i.obj 符号重复）
#ifndef LIANA_WINDOWS_GUIDS_H
#define LIANA_WINDOWS_GUIDS_H

#include <windows.h>

extern HINSTANCE g_hInst;
extern LONG g_cDllRef;

// {B8A9F9A0-1C2D-4E3F-9A5B-A1B2C3D4E5F6} Liana TSF Text Service CLSID
extern const GUID CLSID_LianaTextService;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D401} Liana zh-CN Profile GUID
extern const GUID GUID_LianaProfile;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D402} Inline preedit display attribute GUID
extern const GUID GUID_LianaDisplayAttributeInput;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D403} Taskbar Language Bar / Tray Mode Button GUID
extern const GUID GUID_LianaLangBarItemButton;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D404} Preserved Key: Ctrl+Alt+V Mac Clipboard Pull
extern const GUID GUID_LianaPreservedKeyPeerPull;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D405} Preserved Key: Ctrl+` Quick Panel
extern const GUID GUID_LianaPreservedKeyQuickPanel;

// {6E44D9C1-5F8A-4B2C-8C12-90A1B2C3D406} Preserved Key: Ctrl+Alt+S Offline Voice Dictation
extern const GUID GUID_LianaPreservedKeyVoice;

// 兼容不同 Windows SDK（含移除 msctf.lib 的 10.0.26100+）的标准 TSF 公开 GUID 常量
extern const GUID GUID_LianaClsidInputProcessorProfiles;
extern const GUID GUID_LianaClsidCategoryMgr;
extern const GUID GUID_LianaPropAttribute;
extern const GUID GUID_LianaCatTipKeyboard;
extern const GUID GUID_LianaCatSecureMode;
extern const GUID GUID_LianaCatUiElementEnabled;
extern const GUID GUID_LianaCatInputModeCompartment;
extern const GUID GUID_LianaCatComless;
extern const GUID GUID_LianaCatDisplayAttributeProvider;
extern const GUID GUID_LianaCatImmersiveSupport;
extern const GUID GUID_LianaCatSysTraySupport;

#endif  // LIANA_WINDOWS_GUIDS_H
