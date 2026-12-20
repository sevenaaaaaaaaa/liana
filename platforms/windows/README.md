# 松萝 Liana · Windows TSF 输入法

与 macOS / iOS / Android / 鸿蒙共享同一套 Rust 核心引擎（`liana-ffi` 静态链接，`liana.h` C ABI v1），Windows 端负责 TSF（Text Services Framework）系统集成、DPI 感知候选窗与独立设置管理中心。

## 架构

```
liana_tsf.dll (COM/TSF 文本服务 + GDI+/DWM 候选窗 + 任务栏语言栏)
  ├── ime_core.cpp / config.cpp   纯 C++17 核心状态机与配置（可跨平台 FFI 单测）
  ├── register.cpp / liana_tsf.def 完整 COM/CTF/TIP 注册（含 Win10/11 Immersive + SysTray）
  ├── edit_session.cpp            ITfEditSession 内联预编辑下划线 + GetTextExt 光标定位
  ├── candidate_window.cpp        DPI 感知候选窗、8 款主题配色、深浅自动跟随、右键钉选/屏蔽与轻提示条
  ├── candidate_layout.h          候选窗定位纯逻辑（左边缘跟随光标，超长候选才整体左移）
  └── textservice.cpp             ITfTextInputProcessorEx + 按键/焦点/组合/语言栏事件桥接

liana-settings.exe (独立设置与词库管理中心，GUI + CLI，Per-Monitor V2 DPI 缩放)
  └── 常规与输入方案 / 候选窗外观 / 桌宠与伴打 / 官方领域词包与 .scel·Rime·TSV 词库热重载 / 备份恢复

liana-pet.exe (独立桌面伴打桌宠进程，日常玩法对齐 macOS)
  ├── pet_core.cpp / config.cpp   纯 C++17 桌宠大脑（统计/好感度情绪/部位互动/场景识别/自然语言改设置/ADR-0013 空闲降频）
  └── liana_pet.cpp               GDI+ 逐像素透明置顶渲染（4 款矢量形象 + 图片形象包 + 缩放/画幅/场景道具/入场动画/快捷按钮/托盘/聊天）

liana-tools.exe (桌面效率工具集，Ctrl+` 随时呼出)
  ├── productivity_core.cpp       纯 C++17 剪贴板敏感过滤/暂存架 7 天清理/喂食术语提炼/SemVer 更新解析
  └── liana_tools.cpp             9 宫格快捷面板 / 剪贴板历史 / 暂存架 / WinRT 离线 OCR 喂食 / 知你隐私账本 / 手动更新检查

liana-ai.exe (本地 AI 与离线语音中心，Ctrl+Alt+S 随时呼出，严格遵循 ADR-0004 零云 API)
  ├── ai_core.cpp                 Rust 模型目录与内存推荐解析 / 127.0.0.1 环回守卫 / 长句重排护栏 / 代码模式口述
  └── liana_ai.cpp                开源模型下载与 BCrypt SHA-256 校验 / 原生 WAV 录音 / Whisper·系统离线听写 / 英日同传
```

## 已对齐能力（对标 macOS / iOS v0.43.0）

| 能力 | 状态 | 说明 |
|---|---|---|
| Rust 内核静态链接 + 桌面全量词典 `base.ifd` + `base.lm` | ✅ | 与 macOS / Linux 共用同一词典与搭配模型 |
| 完整 COM / TSF 注册与导出表（`liana_tsf.def`） | ✅ | 支持 `install.cmd` 一键安装 / `regsvr32`，含 UWP / 终端 / Edge 兼容类别 |
| 内联预编辑与光标跟随（`ITfEditSession` + `ITfDisplayAttributeProvider`） | ✅ | 虚线下划线预编辑 + 折叠到预编辑末端的真实插入光标 `GetTextExt` 定位；候选窗左边缘稳定跟随光标，只有候选过长、向右放不下时才整体左移 |
| 候选窗与主题（8 款松萝配色 + Win11 圆角 + 深浅跟随） | ✅ | 支持横排 / 竖排、每页 5–9 项、13–24px 字号、可选离线译文行；宽度上限钳制在当前屏幕工作区 |
| 设置中心高分屏适配 | ✅ | Per-Monitor V2 DPI 感知，控件/字体/窗口按系统 DPI 缩放，跨显示器 DPI 变化时重建字体并重排控件，窗口居中显示 |
| 候选交互（高亮光标 / 翻页 / 钉选 / 屏蔽 / 停顿重排） | ✅ | `↑/↓/←/→/Tab` 移动高亮、`- / =` `, / .` `PgUp/PgDn` 翻页、`Ctrl+Shift+1..9` 或右键钉选/屏蔽 |
| 离线多源链式联想词（`liana_predictions_json`） | ✅ | 与 macOS 一致：上屏后非侵入待选，不劫持空格/回车/数字；按 `↓/Tab` 激活或鼠标直选 |
| 多语言候选三击开关（`l l l`） | ✅ | 中文态默认纯中文，快速连按三下 `l` 即时开关英文附带候选 |
| 内核多语言方案（`liana_languages()`） | ✅ | 全拼 / 小鹤·微软·自然码双拼 / 表情 / English / Español / 日本語 / 한국어 |
| 多格式词库导入 + 6 大官方领域词包 + 实时热重载 | ✅ | 支持搜狗 `.scel` / Rime `.dict.yaml` / `.tsv` / `.txt` / `.ifd`，导入或勾选词包即刻热重载 |
| 个性化学习与持久化（`%APPDATA%\Liana\`） | ✅ | 用户词频、按应用自动记忆中英文、`知你` 自进化、营养库与备份导入导出 |
| 局域网 Mac 剪贴板拉取（`Ctrl+Alt+V`） | ✅ | 配合 `liana-peer.exe` 直接插入当前光标并写入剪贴板 |
| 独立桌面伴打桌宠（`liana-pet.exe`） | ✅ | 4 款松萝矢量形象 + 自定义图片形象包（`%APPDATA%\Liana\plugins\<id>\pet.json` 的 idle/composing/commit 图）；5%–150% 缩放（Ctrl+滚轮 / 设置 / 菜单）、全身/半身画幅、场景跟随与场景道具（游戏/写代码/办公/听歌/看剧/聊天/设计/会议/阅读/浏览）、入场动画、跟随鼠标走、90 秒犯困、按时段问候、电量低提醒、部位互动（头/脸/身体/手/脚/空白 + 击掌超时 + 最常互动部位主动邀请 + 遗忘互动）、连续打字 50 分钟休息提醒、今日/昨日统计卡、媒体控制、悬停快捷按钮（中英/统计/聊天）、好感度每日衰减与打字奖励、亲密等级与字数里程碑、系统托盘与自然语言聊天改设置（零内容泄露 IPC） |
| 桌面效率工具集（`liana-tools.exe` + `Ctrl+``） | ✅ | 9 宫格功能面板、剪贴板历史（自动过滤密钥）、7 天暂存架、离线 OCR 喂食学习、知你隐私账本、手动检查更新与 Inno Setup 安装向导 |
| 本地 AI 与离线语音（`liana-ai.exe` + `Ctrl+Alt+S`） | ✅ | Rust 官方模型目录与 SHA-256 校验下载、127.0.0.1 `llama-server` 翻译与长句重排、本地 Whisper/系统离线语音、英日同传与代码口述 |

## 常用快捷键

- `Shift` 单击：快速切换中 / 英文
- `Ctrl+Shift+F`：简体 / 繁体切换
- `Ctrl+Shift+M`：循环切换输入方案
- `Ctrl+.`：全角 / 半角标点切换（中文态数字后的 `.` / `:` 自动保留半角）
- `l l l`（中文态空缓冲快速连按三下 `l`）：开关多语言英文对照候选
- `↑ / ↓ / ← / → / Tab`：移动候选高亮或激活联想词
- `- / =`、`, / .`、`PageUp / PageDown`、鼠标滚轮：候选翻页
- `Ctrl+Shift+1..9` 或候选词右键：固定到首位（钉选）/ 不再显示（屏蔽）
- `Ctrl+Alt+V`：从局域网 Mac 拉取剪贴板并直接上屏

## 安装（使用发布包）

解压 `liana-<version>-windows-x64.zip` 后，双击运行 `install.cmd`（自动请求管理员权限），完成后按 `Win + Space` 即可切换到「松萝输入法」。卸载运行 `uninstall.cmd`（默认保留 `%APPDATA%\Liana` 下的个人词库与设置）。

## 从源码构建（Windows x64）

```cmd
:: 在 x64 Native Tools Command Prompt 中运行
cd platforms\windows
build.cmd
:: 构建产物在 platforms\windows\build\，包含 liana_tsf.dll / liana-settings.exe / install.cmd
```

## 跨平台核心逻辑与 FFI 回归测试

`ime_core.cpp` 与 `config.cpp` 零 Win32 依赖，可在 macOS / Linux / Windows 上直接链接真实 `libliana_ffi` 运行完整回归测试（见 `platforms/windows/tests/ime_core_tests.cpp` 与 `scripts/test-logic.sh`）。
