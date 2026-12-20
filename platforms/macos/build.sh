#!/usr/bin/env bash
# 构建 macOS 输入法（不依赖 Xcode 工程：Rust 静态库 + swiftc + 手工 bundle）
#
# 默认产出 Universal Binary（arm64 + x86_64），覆盖 Apple Silicon（M1–M6…）
# 与 Intel 芯片；部署目标 macOS 13.0，可运行于 macOS 13/14/15/26+。
# 单架构构建：UNIVERSAL=0 ./build.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
APP="Liana"
BUILD="$HERE/build"
BUNDLE="$BUILD/$APP.app"
CONTENTS="$BUNDLE/Contents"
BIN_DIR="$CONTENTS/MacOS"
DEPLOY_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
UNIVERSAL="${UNIVERSAL:-1}"
# 交叉目标不可用时自动降级为单架构（例如 Homebrew Rust 未装 x86_64 标准库）
if [[ "$UNIVERSAL" == "1" ]]; then
    X86_LIB="$(rustc --print target-libdir --target x86_64-apple-darwin 2>/dev/null || true)"
    if [[ -z "$X86_LIB" || ! -d "$X86_LIB" ]]; then
        echo "⚠ 缺少 x86_64-apple-darwin 标准库，退回单架构 $(uname -m)"
        UNIVERSAL=0
    fi
fi
# 签名身份：优先 CODESIGN_IDENTITY，其次自动选用钥匙串里的 Apple Development，最后退回 ad-hoc。
# macOS 26+ 只收录有效签名（Apple 签发、带 Team ID）的第三方输入法，ad-hoc 不会出现。
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)}"
# bundle id：默认产品 id；本机开发可覆盖（例如系统对旧 id 留下负面缓存时）
# 升级优先保留已安装副本身份，避免旧的本机开发覆盖值把升级变成另一套输入法。
# 显式环境变量仍可覆盖；没有安装时再读取本地开发配置。
INSTALLED_ID=""
for INSTALLED_APP in "/Library/Input Methods/Liana.app" "$HOME/Library/Input Methods/Liana.app"; do
    if [[ -f "$INSTALLED_APP/Contents/Info.plist" ]]; then
        FOUND_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED_APP/Contents/Info.plist")"
        case "$FOUND_ID" in
            dev.liana.inputmethod.ime|dev.inputflow.inputmethod|dev.inputflow.inputmethod.dev)
                if [[ -n "$INSTALLED_ID" ]]; then
                    echo '检测到两处松萝安装；先使用安装器清理重复副本，再构建升级包。' >&2
                    exit 1
                fi
                INSTALLED_ID="$FOUND_ID"
                ;;
        esac
    fi
done
if [[ -z "${BUNDLE_ID:-}" && -n "$INSTALLED_ID" ]]; then
    BUNDLE_ID="$INSTALLED_ID"
    echo "沿用已安装输入法身份：$BUNDLE_ID"
elif [[ -f "$HERE/.bundle-id" ]]; then
    BUNDLE_ID="${BUNDLE_ID:-$(tr -d '[:space:]' < "$HERE/.bundle-id")}"
else
    BUNDLE_ID="${BUNDLE_ID:-dev.liana.inputmethod.ime}"
fi

echo "==> 1/5 构建 Rust 内核静态库"
mkdir -p "$ROOT/target/release"
if [[ "$UNIVERSAL" == "1" ]]; then
    # 零 crates 依赖，两个 target 都能干净交叉编译
    cargo build --release --manifest-path "$ROOT/Cargo.toml" -p liana-ffi \
        --target aarch64-apple-darwin
    cargo build --release --manifest-path "$ROOT/Cargo.toml" -p liana-ffi \
        --target x86_64-apple-darwin
    lipo -create \
        "$ROOT/target/aarch64-apple-darwin/release/libliana_ffi.a" \
        "$ROOT/target/x86_64-apple-darwin/release/libliana_ffi.a" \
        -output "$ROOT/target/release/libliana_ffi.a"
else
    cargo build --release --manifest-path "$ROOT/Cargo.toml" -p liana-ffi
fi

echo "==> 2/5 编译 Swift 外壳（目标 macOS ${DEPLOY_TARGET}）"
rm -rf "$BUNDLE"
mkdir -p "$BIN_DIR" "$CONTENTS/Resources"
# 显式链接静态库（避免链接到同目录的 .dylib，保证 app 自包含可分发）
RUST_LIB="$ROOT/target/release/libliana_ffi.a"
[[ -f "$RUST_LIB" ]] || { echo "缺少 $RUST_LIB" >&2; exit 1; }

# swiftc 驱动不支持 -arch：逐架构编译出可执行文件，最后 lipo 合成 Universal
SWIFT_SOURCES=("$HERE/Sources/main.swift" "$HERE/Sources/Engine.swift" \
    "$HERE/../apple/PetLinkTransport.swift" "$HERE/../apple/PetLinkV2.swift" "$HERE/../apple/PetLinkReceiver.swift" \
    "$HERE/../apple/PetLinkSender.swift" "$HERE/../apple/PetLinkSync.swift" \
    "$HERE/Sources/PetLinkWindow.swift" "$HERE/Sources/PetLinkSenderWindow.swift" \
    "$HERE/Sources/InputSourceRegistration.swift" \
    "$HERE/Sources/CandidateWindow.swift" "$HERE/Sources/AppProfile.swift" \
    "$HERE/Sources/PetWindow.swift" "$HERE/Sources/PetGazeGate.swift" \
    "$HERE/Sources/EncryptedStore.swift" \
    "$HERE/Sources/ClipboardMonitor.swift" "$HERE/Sources/ClipboardWindow.swift" \
    "$HERE/Sources/AIModelStore.swift" "$HERE/Sources/BackupManager.swift" \
    "$HERE/Sources/SettingsWindow.swift" "$HERE/Sources/InputController.swift" \
    "$HERE/Sources/AppModeMemory.swift" "$HERE/Sources/Theme.swift" \
    "$HERE/Sources/PermissionCenter.swift" "$HERE/Sources/PetStats.swift" \
    "$HERE/Sources/FeedWindow.swift" \
    "$HERE/Sources/AppNameLexicon.swift" \
    "$HERE/Sources/DictManager.swift" \
    "$HERE/Sources/TripleTapGesture.swift" \
    "$HERE/Sources/SentenceRerank.swift" \
    "$HERE/Sources/LianaUpdater.swift" \
    "$HERE/Sources/VRMPetView.swift" \
    "$HERE/Sources/PetWebView.swift" \
    "$HERE/Sources/Live2DPetView.swift" \
    "$HERE/Sources/PetRuntimeStore.swift" \
    "$HERE/Sources/PetCatalog.swift" \
    "$HERE/Sources/PetCatalogWindow.swift" \
    "$HERE/Sources/PetImporter.swift" \
    "$HERE/Sources/PetPuppet.swift" \
    "$HERE/Sources/PetWorkshopWindow.swift" \
    "$HERE/Sources/PetStudioCore.swift" \
    "$HERE/Sources/PetStudioView.swift" \
    "$HERE/Sources/PetCommunity.swift" \
    "$HERE/Sources/PetEmotion.swift" \
    "$HERE/Sources/PetInteraction.swift" \
    "$HERE/Sources/PetChat.swift" \
    "$HERE/Sources/PetReactions.swift" \
    "$HERE/Sources/ClipboardActions.swift" \
    "$HERE/Sources/PetScene.swift" \
    "$HERE/Sources/PetImageGen.swift" \
    "$HERE/Sources/AvatarCreatorWindow.swift" \
    "$HERE/Sources/VoiceInput.swift" \
    "$HERE/Sources/DevDictation.swift" \
    "$HERE/Sources/TranslateClient.swift" \
    "$HERE/Sources/LianaUI.swift" \
    "$HERE/Sources/LianaActions.swift" \
    "$HERE/Sources/MediaController.swift" \
    "$HERE/Sources/StagingShelf.swift" \
    "$HERE/Sources/QuickPanel.swift" \
    "$HERE/Sources/PetRendering.swift" \
    "$HERE/Sources/OpenFlowKBSync.swift" \
    "$HERE/Sources/SettingsCenter.swift")
if [[ "$UNIVERSAL" == "1" ]]; then
    SWIFT_ARCHS=(arm64 x86_64)
else
    SWIFT_ARCHS=("$(uname -m)")
fi
for arch in "${SWIFT_ARCHS[@]}"; do
    swiftc -O -wmo \
        -target "${arch}-apple-macos${DEPLOY_TARGET}" \
        -import-objc-header "$ROOT/crates/ffi/include/liana.h" \
        "$RUST_LIB" \
        -framework AppKit -framework InputMethodKit -framework Carbon -framework WebKit \
        -framework Speech -framework AVFoundation -framework Vision -framework SwiftUI \
        -o "$BIN_DIR/$APP.$arch" \
        "${SWIFT_SOURCES[@]}"
done
if [[ "${#SWIFT_ARCHS[@]}" -gt 1 ]]; then
    lipo -create "$BIN_DIR/$APP."{"${SWIFT_ARCHS[0]}","${SWIFT_ARCHS[1]}"} -output "$BIN_DIR/$APP"
    rm -f "$BIN_DIR/$APP."*
else
    mv "$BIN_DIR/$APP.${SWIFT_ARCHS[0]}" "$BIN_DIR/$APP"
fi

cp "$HERE/Info.plist" "$CONTENTS/Info.plist"
# Version override for nightly/formal release builds: patch only the build copy, never the source plist.
if [[ -n "${LIANA_VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${LIANA_VERSION#v}" "$CONTENTS/Info.plist"
fi
printf 'APPL????' > "$CONTENTS/PkgInfo"
cp "$HERE/assets/Liana.icns" "$CONTENTS/Resources/Liana.icns"
cp "$HERE/assets/LianaMenu.png" "$CONTENTS/Resources/LianaMenu.png"

# 形象目录（内置可下载条目）
cp "$HERE/assets/PetCatalog.json" "$CONTENTS/Resources/PetCatalog.json"

# VRM 桌宠运行时（three.js + three-vrm，本地离线）
rm -rf "$CONTENTS/Resources/PetRuntime"
cp -R "$HERE/assets/PetRuntime" "$CONTENTS/Resources/PetRuntime"
cp -R "$HERE/assets/PetTools" "$CONTENTS/Resources/PetTools"

# 随包分发示例插件（皮肤/桌宠形象包），首次启动 seeding 到用户插件目录
mkdir -p "$CONTENTS/Resources/Plugins"
for d in "$ROOT"/examples/plugins/*/; do
    name="$(basename "$d")"
    case "$name" in
        pet-*|skin-*) cp -R "${d%/}" "$CONTENTS/Resources/Plugins/$name" ;;
    esac
done

# 随包分发官方可选领域词包（医学/法律/人名/古诗词/动物/口语），用户在「设置 › 输入 › 官方领域词包」一键启停
mkdir -p "$CONTENTS/Resources/DictPacks"
for f in "$ROOT"/crates/dict/data/packs/optional/*.tsv "$ROOT"/crates/dict/data/packs/mobile/colloquial.tsv; do
    if [[ -f "$f" ]]; then
        cp "$f" "$CONTENTS/Resources/DictPacks/$(basename "$f")"
    fi
done

# 覆盖 bundle id（默认与 Info.plist 一致；本机开发可用 BUNDLE_ID=... 规避系统负面缓存）
if [[ "$BUNDLE_ID" != "dev.liana.inputmethod.ime" ]]; then
    PB=/usr/libexec/PlistBuddy
    PL="$CONTENTS/Info.plist"
    "$PB" -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PL"
    "$PB" -c "Set :TISInputSourceID $BUNDLE_ID" "$PL"
    # IMK 强制约定：连接名必须是 <bundle-id>_Connection
    CONNECTION="${BUNDLE_ID}_Connection"
    "$PB" -c "Set :InputMethodConnectionName $CONNECTION" "$PL"
    "$PB" -c "Copy :ComponentInputModeDict:tsInputModeListKey:dev.liana.inputmethod.ime.zh :ComponentInputModeDict:tsInputModeListKey:${BUNDLE_ID}.zh" "$PL"
    "$PB" -c "Delete :ComponentInputModeDict:tsInputModeListKey:dev.liana.inputmethod.ime.zh" "$PL"
    "$PB" -c "Set :ComponentInputModeDict:tsInputModeListKey:${BUNDLE_ID}.zh:TISInputSourceID ${BUNDLE_ID}.zh" "$PL"
    "$PB" -c "Set :ComponentInputModeDict:tsVisibleInputModeOrderedArrayKey:0 ${BUNDLE_ID}.zh" "$PL"
    echo "    bundle id 覆盖为: $BUNDLE_ID"
fi

# 输入模式的本地化显示名：以模式的 TISInputSourceID 为 key 写入 InfoPlist.strings，
# 否则切换器/系统设置里会显示裸 bundle id（如 dev.liana.ime.zh），既长又难认。
MODE_ID="${BUNDLE_ID}.zh"
mkdir -p "$CONTENTS/Resources/zh-Hans.lproj" "$CONTENTS/Resources/Base.lproj"
write_strings() {
    local path="$1" name="$2"
    cat > "$path" <<EOF
"${MODE_ID}" = "${name}";
"CFBundleDisplayName" = "${name}";
"CFBundleName" = "${name}";
EOF
}
write_strings "$CONTENTS/Resources/zh-Hans.lproj/InfoPlist.strings" "松萝"
write_strings "$CONTENTS/Resources/Base.lproj/InfoPlist.strings" "松萝"

echo "==> 3/5 生成外部词典（base.ifd：基础词库 + 官方词包）"
DICT_OUT="$HERE/build/base.ifd"
DICT_SRC="$ROOT/crates/dict/data/base-large.tsv"
# 基础词库或官方词包（同目录 packs/default，构建时自动合并）有变化就重建
if [[ ! -f "$DICT_OUT" || -n "$(find "$(dirname "$DICT_SRC")" -name "*.tsv" -newer "$DICT_OUT" -print -quit)" ]]; then
    cargo run --quiet --manifest-path "$ROOT/Cargo.toml" -p xtask -- \
        dict build "$DICT_SRC" -o "$DICT_OUT"
else
    echo "词典已是最新，跳过（源文件未变）"
fi

# 整句搭配模型 base.lm：从万象 LMDG 语法模型（CC BY 4.0）抽取常用搭配，见 crates/dict/data/SOURCES.md。
# 原始 .gram 约 400MB，只下载一次放在本机缓存；LIANA_NO_LM=1 跳过（输入法没有它也能用，只是整句不看上下文）
LM_OUT="$HERE/build/base.lm"
LM_CACHE="${LIANA_LM_CACHE:-$HOME/Library/Caches/Liana-build}"
GRAM="$LM_CACHE/wanxiang-lts-zh-hans.gram"
GRAM_URL="https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram"
# 抽取参数即模型身份：改了参数必须重建，否则旧的 .lm 会因为「文件存在且比词典新」被一直沿用
# （10000 字全量档升级后，本机安装位仍停在 6000 字 42MB 旧档就是这么来的）。
LM_ARGS="--max-len 4 --top-chars 10000"
LM_STAMP="$LM_OUT.params"
if [[ "${LIANA_NO_LM:-0}" == "1" ]]; then
    echo "    跳过整句搭配模型（LIANA_NO_LM=1）"
elif [[ ! -f "$LM_OUT" || "$DICT_SRC" -nt "$LM_OUT" || "$(cat "$LM_STAMP" 2>/dev/null)" != "$LM_ARGS" ]]; then
    if [[ ! -f "$GRAM" ]]; then
        echo "    下载语法模型（约 400MB，只需一次）→ $GRAM"
        mkdir -p "$LM_CACHE"
        curl -fL --retry 3 -o "$GRAM.part" "$GRAM_URL" && mv "$GRAM.part" "$GRAM" \
            || echo "    ⚠️ 下载失败，本次不带整句搭配模型"
    fi
    if [[ -f "$GRAM" ]]; then
        # 10000 字 + 4 字全量（无 band4 阈值）。修好语料后的实测（桌面词典，整句 Top-1/Top-3）：
        #   不带模型 55.8/66.7 · iOS 17MB 档 64.2/76.7 · 仓库签入 42MB 档 69.2/79.2 · 本档 75.0/82.5
        # 模型越大越准且单调，桌面端装得下就用全量档。
        cargo run --quiet --release --manifest-path "$ROOT/Cargo.toml" -p xtask -- \
            lm build "$GRAM" -o "$LM_OUT" $LM_ARGS \
            && echo "$LM_ARGS" > "$LM_STAMP" \
            || { rm -f "$LM_OUT" "$LM_STAMP"; echo "    ⚠️ 生成整句搭配模型失败，本次不带"; }
    fi
else
    # 注意：$LM_ARGS 后必须跟 ASCII 字符——bash 在 UTF-8 locale 下会把紧跟的
    # 全角括号「）」并进变量名（LM_ARGS）），set -u 直接报 unbound，发版曾死在这。
    echo "    整句搭配模型已是最新（参数 $LM_ARGS ），跳过"
fi
# CI 没有 400MB 语法模型缓存、也未必能下载成功：退到仓库里签入的 42MB 共享档。
# 它比不带模型高 13.4 个点（seed 整句 Top-1 55.8% → 69.2%），比全量档低 5.8 个点，
# 是「拿不到 .gram」时能给出的最好结果——不要因为构建失败就干脆不带模型。
if [[ ! -f "$LM_OUT" && -f "$ROOT/crates/dict/data/lm/base.lm" ]]; then
    cp "$ROOT/crates/dict/data/lm/base.lm" "$LM_OUT"
    echo "    使用仓库内共享搭配模型（$(du -h "$LM_OUT" | cut -f1)）"
fi

echo "==> 4/5 构建图形安装器"
INSTALLER="$BUILD/松萝安装器.app"
INSTALLER_CONTENTS="$INSTALLER/Contents"
INSTALLER_BIN="$INSTALLER_CONTENTS/MacOS"
INSTALLER_RES="$INSTALLER_CONTENTS/Resources"
rm -rf "$INSTALLER"
mkdir -p "$INSTALLER_BIN" "$INSTALLER_RES"
swiftc -O -wmo -parse-as-library \
    -target "$(uname -m)-apple-macos${DEPLOY_TARGET}" \
    -framework AppKit -framework Carbon -framework SwiftUI \
    -o "$INSTALLER_BIN/LianaInstaller" \
    "$HERE/installer/Installer.swift" "$HERE/Sources/InputSourceRegistration.swift"
cp "$HERE/installer/Info.plist" "$INSTALLER_CONTENTS/Info.plist"
if [[ -n "${LIANA_VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${LIANA_VERSION#v}" "$INSTALLER_CONTENTS/Info.plist"
fi
printf 'APPL????' > "$INSTALLER_CONTENTS/PkgInfo"
cp "$HERE/assets/LianaInstaller.icns" "$INSTALLER_RES/LianaInstaller.icns"
cp "$HERE/assets/Liana.icns" "$INSTALLER_RES/Liana.icns"
# 把输入法本体与词库作为安装包内嵌资源
cp -R "$BUNDLE" "$INSTALLER_RES/Liana.app"
cp "$HERE/build/base.ifd" "$INSTALLER_RES/base.ifd"
rm -f "$INSTALLER_RES/base.lm"
if [[ -f "$HERE/build/base.lm" ]]; then cp "$HERE/build/base.lm" "$INSTALLER_RES/base.lm"; fi

echo "==> 5/5 签名"
if [[ -n "$CODESIGN_IDENTITY" ]]; then
    echo "    使用签名身份: $CODESIGN_IDENTITY"
    codesign --force --deep --sign "$CODESIGN_IDENTITY" "$BUNDLE" >/dev/null 2>&1 \
        || echo "（签名失败，退化为 ad-hoc）"
    # --deep 不递归 Resources/ 下的内嵌 .app；漏签会让安装器装出未签名输入法，系统静默拒绝收录
    codesign --force --deep --sign "$CODESIGN_IDENTITY" "$INSTALLER_RES/Liana.app" >/dev/null 2>&1 \
        || echo "（内嵌输入法签名失败）"
    codesign --force --deep --sign "$CODESIGN_IDENTITY" "$INSTALLER" >/dev/null 2>&1 \
        || echo "（安装器签名失败）"
else
    echo "    未找到有效签名身份，使用 ad-hoc（macOS 26+ 不会被系统收录）"
    codesign --force --deep --sign - "$BUNDLE" >/dev/null 2>&1 \
        || echo "（签名失败不影响本地安装）"
    codesign --force --deep --sign - "$INSTALLER_RES/Liana.app" >/dev/null 2>&1 \
        || echo "（内嵌输入法签名失败不影响本地使用）"
    codesign --force --deep --sign - "$INSTALLER" >/dev/null 2>&1 \
        || echo "（安装器签名失败不影响本地使用）"
fi
codesign -dv "$BUNDLE" 2>&1 | rg 'TeamIdentifier|Signature' | sed 's/^/    /' || true

# 构建目录里的这份不参与文件关联：双击 .lianapet 只交给 ~/Library/Input Methods 里正式安装的那份
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$BUNDLE" >/dev/null 2>&1 || true
"$LSREGISTER" -u "$INSTALLER_RES/Liana.app" >/dev/null 2>&1 || true

echo
echo "完成: $BUNDLE"
echo "安装器: $INSTALLER"
echo "下一步: ./install.sh 或双击安装器"
