@echo off
REM Liana Windows TSF + 设置与词库管理中心构建脚本（需 VS Build Tools / Windows SDK）
REM
REM 前置：
REM   1. Rust: rustup target add x86_64-pc-windows-msvc
REM   2. VS Build Tools（cl.exe 在 x64 Native Tools Command Prompt 里）
REM
REM 产物（位于 platforms\windows\build\）：
REM   - liana_tsf.dll        TSF 文本服务（含导出表、注册、内联预编辑、DPI 候选窗与语言栏）
REM   - liana-settings.exe   设置与词库管理中心（GUI + CLI）
REM   - liana-pet.exe        独立桌面伴打桌宠（透明置顶 + GDI+ 矢量渲染 + 托盘 + 自然语言对话窗）
REM   - liana-tools.exe      桌面效率工具集（Ctrl+` 功能面板 / 剪贴板历史 / 暂存架 / 喂食学习 / 隐私账本 / 更新检查）
REM   - liana-ai.exe         本地 AI 模型管理与离线语音/同传/代码口述中心（ADR-0004 零云 API）
REM   - liana-link.exe       跨端与生态联动中心（剪贴板意图 Agent / OpenFlow 只读知识库 / PetLink 局域网收件箱）
REM   - base.ifd / base.lm   桌面词库 + 整句搭配模型
REM   - DictPacks\*.tsv      6 个官方可选领域词包
REM   - install.cmd / uninstall.cmd

setlocal
set ROOT=%~dp0..\..
set HERE=%~dp0
if not exist "%HERE%build" mkdir "%HERE%build"
if not exist "%HERE%build\DictPacks" mkdir "%HERE%build\DictPacks"
if not exist "%HERE%build\obj_tsf" mkdir "%HERE%build\obj_tsf"
if not exist "%HERE%build\obj_settings" mkdir "%HERE%build\obj_settings"
if not exist "%HERE%build\obj_pet" mkdir "%HERE%build\obj_pet"
if not exist "%HERE%build\obj_tools" mkdir "%HERE%build\obj_tools"
if not exist "%HERE%build\obj_ai" mkdir "%HERE%build\obj_ai"
if not exist "%HERE%build\obj_link" mkdir "%HERE%build\obj_link"
if not exist "%HERE%build\obj_test" mkdir "%HERE%build\obj_test"

echo ==^> 1/6 Rust 静态库（x86_64-pc-windows-msvc，staticlib）
cargo rustc --release -p liana-ffi --target x86_64-pc-windows-msvc --crate-type staticlib ^
    --manifest-path "%ROOT%\Cargo.toml"
if errorlevel 1 goto :fail
copy /y "%ROOT%\target\x86_64-pc-windows-msvc\release\liana_ffi.lib" "%HERE%build\liana_ffi.lib" >nul
if errorlevel 1 goto :fail

echo ==^> 2/6 词典（base.ifd + base.lm + 官方领域词包 DictPacks）
cargo run --quiet --release -p xtask --manifest-path "%ROOT%\Cargo.toml" -- ^
    dict build "%ROOT%\crates\dict\data\base-large.tsv" -o "%HERE%build\base.ifd"
if errorlevel 1 goto :fail

if exist "%ROOT%\crates\dict\data\lm\base.lm" (
    copy /y "%ROOT%\crates\dict\data\lm\base.lm" "%HERE%build\base.lm" >nul
    if errorlevel 1 goto :fail
) else (
    echo     [warn] 缺少 crates\dict\data\lm\base.lm，本次不带整句搭配模型
)

for %%P in (medical.tsv law.tsv people.tsv poem.tsv animal.tsv) do (
    if exist "%ROOT%\crates\dict\data\packs\optional\%%P" (
        copy /y "%ROOT%\crates\dict\data\packs\optional\%%P" "%HERE%build\DictPacks\%%P" >nul
    )
)
if exist "%ROOT%\crates\dict\data\packs\mobile\colloquial.tsv" (
    copy /y "%ROOT%\crates\dict\data\packs\mobile\colloquial.tsv" "%HERE%build\DictPacks\colloquial.tsv" >nul
)

REM TSF 的 IID/CLSID 定义：Windows SDK 10.0.26100 起不再随附 msctf.lib，
REM 优先用旧版导入库；没有就从 msctf.idl 用 midl 生成 msctf_i.c 并编译成 .obj 一起链接。
set "TSF_IMPORTLIB=msctf.lib"
set "TSF_IDL=%WindowsSdkDir%Include\%WindowsSDKLibVersion%um\msctf.idl"
for /f "delims=" %%i in ('where /r "%ProgramFiles(x86)%\Windows Kits\10\Lib" msctf.lib 2^>nul') do if not defined TSF_OLD_LIB set "TSF_OLD_LIB=%%i"
if defined TSF_OLD_LIB set "TSF_IMPORTLIB=%TSF_OLD_LIB%"
if not defined TSF_OLD_LIB if exist "%TSF_IDL%" call :gen_tsf_iid
echo     TSF 接口定义来源: %TSF_IMPORTLIB%

if exist "%ROOT%\tools\liana-peer\target\release\liana-peer.exe" (
    copy /y "%ROOT%\tools\liana-peer\target\release\liana-peer.exe" "%HERE%build\liana-peer.exe" >nul
) else (
    echo     [info] 未检测到 liana-peer.exe（可选：如需 Ctrl+Alt+V 拉 Mac 剪贴板，可在 tools\liana-peer 构建）
)

set "RUST_WIN_LIBS=ws2_32.lib userenv.lib bcrypt.lib ntdll.lib Synchronization.lib"

echo ==^> 3/6 MSVC 编译 TSF DLL (liana_tsf.dll)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 /LD ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%ime_core.cpp" ^
    "%HERE%config.cpp" ^
    "%HERE%register.cpp" ^
    "%HERE%edit_session.cpp" ^
    "%HERE%candidate_window.cpp" ^
    "%HERE%textservice.cpp" ^
    "%HERE%linkage_core.cpp" ^
    /Fo"%HERE%build\obj_tsf\\" ^
    /Fe"%HERE%build\liana_tsf.dll" ^
    /link /DEF:"%HERE%liana_tsf.def" "%HERE%build\liana_ffi.lib" ^
    user32.lib gdi32.lib gdiplus.lib dwmapi.lib ole32.lib oleaut32.lib uuid.lib ^
    shell32.lib advapi32.lib %RUST_WIN_LIBS% %TSF_IMPORTLIB%
if errorlevel 1 goto :fail

echo ==^> 4/7 MSVC 编译设置与词库管理中心 (liana-settings.exe)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%liana_settings.cpp" ^
    "%HERE%ime_core.cpp" ^
    "%HERE%pet_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_settings\\" ^
    /Fe"%HERE%build\liana-settings.exe" ^
    /link /SUBSYSTEM:WINDOWS "%HERE%build\liana_ffi.lib" ^
    user32.lib gdi32.lib comctl32.lib comdlg32.lib shell32.lib advapi32.lib ole32.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail

echo ==^> 5/8 MSVC 编译桌面伴打桌宠 (liana-pet.exe)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%HERE%." ^
    "%HERE%liana_pet.cpp" ^
    "%HERE%pet_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_pet\\" ^
    /Fe"%HERE%build\liana-pet.exe" ^
    /link /SUBSYSTEM:WINDOWS ^
    user32.lib gdi32.lib gdiplus.lib shell32.lib advapi32.lib
if errorlevel 1 goto :fail

echo ==^> 6/9 MSVC 编译桌面效率工具集 (liana-tools.exe)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%liana_tools.cpp" ^
    "%HERE%productivity_core.cpp" ^
    "%HERE%pet_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_tools\\" ^
    /Fe"%HERE%build\liana-tools.exe" ^
    /link /SUBSYSTEM:WINDOWS "%HERE%build\liana_ffi.lib" ^
    user32.lib gdi32.lib gdiplus.lib comctl32.lib comdlg32.lib shell32.lib advapi32.lib winhttp.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail

echo ==^> 7/9 MSVC 编译本地 AI 与离线语音中心 (liana-ai.exe)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%liana_ai.cpp" ^
    "%HERE%ai_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_ai\\" ^
    /Fe"%HERE%build\liana-ai.exe" ^
    /link /SUBSYSTEM:WINDOWS "%HERE%build\liana_ffi.lib" ^
    user32.lib gdi32.lib comctl32.lib shell32.lib advapi32.lib winhttp.lib winmm.lib bcrypt.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail

echo ==^> 7b/9 MSVC 编译跨端与生态联动中心 (liana-link.exe)
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%liana_link.cpp" ^
    "%HERE%linkage_core.cpp" ^
    "%HERE%ai_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_link\\" ^
    /Fe"%HERE%build\liana-link.exe" ^
    /link /SUBSYSTEM:WINDOWS "%HERE%build\liana_ffi.lib" ^
    user32.lib gdi32.lib comctl32.lib comdlg32.lib shell32.lib advapi32.lib winhttp.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail

echo ==^> 8/9 编译并运行 Windows 核心逻辑 + 桌宠 + 效率 + AI + FFI 回归测试
cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%tests\ime_core_tests.cpp" ^
    "%HERE%ime_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_test\\" ^
    /Fe"%HERE%build\ime_core_tests.exe" ^
    /link "%HERE%build\liana_ffi.lib" shell32.lib advapi32.lib user32.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail
set "LIANA_TEST_BASE_IFD=%HERE%build\base.ifd"
"%HERE%build\ime_core_tests.exe"
if errorlevel 1 goto :fail

cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%HERE%." ^
    "%HERE%tests\pet_core_tests.cpp" ^
    "%HERE%pet_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_test\\" ^
    /Fe"%HERE%build\pet_core_tests.exe" ^
    /link shell32.lib advapi32.lib user32.lib
if errorlevel 1 goto :fail
"%HERE%build\pet_core_tests.exe"
if errorlevel 1 goto :fail

cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%HERE%." ^
    "%HERE%tests\productivity_core_tests.cpp" ^
    "%HERE%productivity_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_test\\" ^
    /Fe"%HERE%build\productivity_core_tests.exe" ^
    /link shell32.lib advapi32.lib user32.lib
if errorlevel 1 goto :fail
"%HERE%build\productivity_core_tests.exe"
if errorlevel 1 goto :fail

cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%tests\ai_core_tests.cpp" ^
    "%HERE%ai_core.cpp" ^
    "%HERE%config.cpp" ^
    /Fo"%HERE%build\obj_test\\" ^
    /Fe"%HERE%build\ai_core_tests.exe" ^
    /link "%HERE%build\liana_ffi.lib" shell32.lib advapi32.lib user32.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail
"%HERE%build\ai_core_tests.exe"
if errorlevel 1 goto :fail

cl /nologo /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W4 /EHsc /O2 ^
    /I"%ROOT%\crates\ffi\include" /I"%HERE%." ^
    "%HERE%tests\linkage_core_tests.cpp" ^
    "%HERE%linkage_core.cpp" ^
    /Fo"%HERE%build\obj_test\\" ^
    /Fe"%HERE%build\linkage_core_tests.exe" ^
    /link "%HERE%build\liana_ffi.lib" shell32.lib advapi32.lib user32.lib %RUST_WIN_LIBS%
if errorlevel 1 goto :fail
"%HERE%build\linkage_core_tests.exe"
if errorlevel 1 goto :fail

echo ==^> 9/9 复制安装脚本与说明文档
copy /y "%HERE%install.cmd" "%HERE%build\install.cmd" >nul
copy /y "%HERE%uninstall.cmd" "%HERE%build\uninstall.cmd" >nul
copy /y "%HERE%README.md" "%HERE%build\README.md" >nul

echo.
echo 完成！可安装产物已生成在：%HERE%build\
echo   · liana_tsf.dll       (TSF 文本服务)
echo   · liana-settings.exe  (设置与词库管理中心)
echo   · liana-pet.exe       (独立桌面伴打桌宠)
echo   · liana-tools.exe     (桌面效率工具集：功能面板/剪贴板/暂存架/喂食/隐私/更新)
echo   · liana-ai.exe        (本地 AI 模型管理与离线语音/同传/代码口述中心)
echo   · liana-link.exe      (剪贴板意图 Agent / OpenFlow 知识库 / PetLink 跨端收件箱)
echo   · base.ifd / base.lm  (词典与搭配模型)
echo   · DictPacks\*.tsv     (6 个官方可选领域词包)
echo   · install.cmd         (右键管理员运行或双击自动提权安装)
exit /b 0

:gen_tsf_iid
if not exist "%HERE%build\tsf" mkdir "%HERE%build\tsf"
echo     从 SDK 的 msctf.idl 生成接口定义（SDK 不再附带 msctf.lib）
midl /nologo /env x64 /out "%HERE%build\tsf" /h "%HERE%build\tsf\msctf_i.h" /iid "%HERE%build\tsf\msctf_i.c" /proxy "%HERE%build\tsf\msctf_p.c" /dlldata "%HERE%build\tsf\dlldata.c" "%TSF_IDL%"
if errorlevel 1 goto :fail
cl /nologo /O2 /c /I"%WindowsSdkDir%Include\%WindowsSDKLibVersion%um" /I"%HERE%build\tsf" "%HERE%build\tsf\msctf_i.c" /Fo"%HERE%build\tsf\msctf_i.obj"
if errorlevel 1 goto :fail
set "TSF_IMPORTLIB=%HERE%build\tsf\msctf_i.obj"
exit /b 0

:fail
echo 构建失败，见上方输出
exit /b 1
