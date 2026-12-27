#!/usr/bin/env bash
# 松萝正式发版：只用于主版本 X.Y.0（紧急修复才发 X.Y.Z）。Nightly 在 1.0 前暂停。
#
# 用法：
#   scripts/release.sh 0.5.0              # 正式发版
#   scripts/release.sh 0.5.0 --dry-run    # 只校验前置条件 + CHANGELOG + 打印发版说明，不改任何东西
#
# 前提：CHANGELOG.md 已有对应小节——主版本 `## X.Y.0 — 日期 · 主题`，补丁 `### X.Y.Z — 日期  修复：…`
# （把 `## Unreleased` 的内容整理进去后再跑）。
#
# 流程：main + 干净 + 与 origin 同步 → cargo test → 版本写入所有位置（来源：Cargo.toml
# [workspace.package] version）→ 提交 `chore(release): vX.Y.Z` + 附注 tag → dist.sh 打 DMG 并校验
# → 构建 iOS IPA → push main 与 tag（触发 CI release.yml 补 Android/Linux/Windows 产物）
# → `gh release create --latest` → 等待 CI 并校验五平台资产 → 下载 APK 到 dist/
# → platforms/macos/install.sh 更新本机输入法 → sync-ipa-icloud.sh 同步 IPA + APK 到 iCloud。
# 中途失败可重跑：HEAD 已是 `chore(release): vX.Y.Z` 且 tag 在 HEAD 时跳过改版本，续跑后续步骤。
set -euo pipefail

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PRODUCT_BUNDLE_ID="dev.liana.inputmethod.ime"
LOG="$HOME/Library/Logs/liana-release.log"

VERSION=""; DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        v[0-9]*|[0-9]*) VERSION="${arg#v}" ;;
        *) echo "未知参数：$arg" >&2; exit 2 ;;
    esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "用法：scripts/release.sh X.Y.0 [--dry-run]" >&2; exit 2; }
TAG="v$VERSION"

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1
echo; echo "════════ $(date '+%F %T') release $TAG $* ════════"

log()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m⚠  %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# github.com 的 git 传输偶发 Empty reply / 连接超时；HTTP/1.1 + 限速重试比默认 HTTP/2 稳。
git_net() {
    git -c http.version=HTTP/1.1 -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20 "$@"
}
fetch_origin_tags() {
    local attempt
    for attempt in 1 2 3; do
        git_net fetch --quiet --tags --force origin && return 0
        warn "git fetch 失败（第 ${attempt}/3 次），10 秒后重试"
        sleep 10
    done
    return 1
}
push_with_retry() {
    local ref="$1" attempt
    for attempt in 1 2 3; do
        git_net push --quiet origin "$ref" && return 0
        warn "git push $ref 失败（第 ${attempt}/3 次），10 秒后重试"
        sleep 10
    done
    return 1
}

# 等待 tag 触发的 release.yml 跑完，CI 会把 Android/Linux/Windows 产物补传到 Release。
wait_for_release_ci() {
    local sha="$1" deadline run_id status conclusion
    deadline=$(( $(date +%s) + ${RELEASE_CI_TIMEOUT_SECS:-3600} ))
    while (( $(date +%s) < deadline )); do
        run_id="$(gh run list --workflow release.yml --limit 30 \
            --json databaseId,headSha,event \
            -q "[.[] | select(.headSha == \"$sha\" and .event == \"push\")][0].databaseId" 2>/dev/null || true)"
        if [[ -n "$run_id" && "$run_id" != "null" ]]; then
            status="$(gh run view "$run_id" --json status -q .status 2>/dev/null || true)"
            if [[ "$status" == "completed" ]]; then
                conclusion="$(gh run view "$run_id" --json conclusion -q .conclusion 2>/dev/null || true)"
                if [[ "$conclusion" == "success" ]]; then
                    log "release.yml CI（run $run_id）完成：success"
                    return 0
                fi
                warn "release.yml CI（run $run_id）结束：$conclusion"
                return 1
            fi
            log "等待 release.yml CI（run $run_id，$status）..."
        else
            log "等待 tag 触发 release.yml CI..."
        fi
        sleep 20
    done
    warn "等待 release.yml CI 超时（${RELEASE_CI_TIMEOUT_SECS:-3600}s）"
    return 1
}

verify_release_assets() {
    local assets="$1" ver_re missing=0 pat
    ver_re="${VERSION//./\\.}"
    local -a patterns=(
        "^Liana-${ver_re}-universal\\.dmg$"
        "^Liana-${ver_re}-universal\\.dmg\\.sha256$"
        "^Liana-${ver_re}-android\\.apk$"
        "^Liana-${ver_re}-android\\.apk\\.sha256$"
        "^liana-${ver_re}-windows-x64\\.zip$"
        "^liana-${ver_re}-windows-x64\\.zip\\.sha256$"
        "^liana-v${ver_re}-linux-x86_64\\.tar\\.gz$"
        "^liana-v${ver_re}-linux-x86_64\\.tar\\.gz\\.sha256$"
        "^Liana-iOS-${ver_re}-build[0-9]+-unsigned\\.ipa$"
        "^Liana-iOS-${ver_re}-build[0-9]+-unsigned\\.ipa\\.sha256$"
    )
    for pat in "${patterns[@]}"; do
        if ! grep -Eq "$pat" <<<"$assets"; then
            warn "Release $TAG 缺少资产匹配：$pat"
            missing=1
        fi
    done
    return "$missing"
}

# ──────────────────── 1. 前置条件 ────────────────────

[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || die "正式发版只在 main 上进行"
[[ -z "$(git status --porcelain)" ]] || die "工作区不干净，请先提交或暂存"
# --force：远端 nightly tag 曾每天被 daily-release 强制移动，本地旧副本会让不带
# --force 的 --tags 拉取以 tag 冲突拒收而失败（daily-release.sh 同款）。
fetch_origin_tags || die "git fetch 失败"
[[ "$(git rev-list --count HEAD..origin/main)" == 0 ]] || die "落后 origin/main，请先 pull"

CUR="$(sed -n -E '/^\[workspace\.package\]/,/^\[/ s/^version = "([^"]+)"/\1/p' Cargo.toml | head -1)"
IFS=. read -r NMAJ NMIN NPAT <<<"$VERSION"
if [[ "$NPAT" != 0 ]]; then
    warn "$TAG 是补丁版本：只应用于正式版的紧急修复"
fi

# Release notes come from the CHANGELOG section of this version (heading `## X.Y.Z` or `### X.Y.Z`).
changelog_section() {
    awk -v v="$VERSION" '
        BEGIN { esc = v; gsub(/\./, "\\.", esc) }
        $0 ~ "^##+ " esc "( |$)" { on = 1; lvl = match($0, /[^#]/) - 1; print; next }
        on && /^##+ / { l = match($0, /[^#]/) - 1; if (l <= lvl) exit }
        on { print }
    ' CHANGELOG.md
}
SECTION="$(changelog_section)"
[[ -n "$SECTION" ]] || die "CHANGELOG.md 里没有 $VERSION 小节（先把 Unreleased 整理成 \`## $VERSION — 日期 · 主题\`）"

RESUME=0
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    if [[ "$(git rev-parse "$TAG^{commit}")" == "$(git rev-parse HEAD)" \
          && "$(git log -1 --format=%s)" == "chore(release): $TAG" ]]; then
        RESUME=1; log "HEAD 已是 $TAG 的发版提交：续跑"
    else
        die "tag $TAG 已存在但不在 HEAD——请人工检查"
    fi
fi

if [[ $DRY_RUN == 1 ]]; then
    log "DRY-RUN：当前版本 $CUR → ${TAG}（不改任何东西）"
    echo "──── 发版说明（CHANGELOG 小节）────"; echo "$SECTION"
    exit 0
fi

log "运行测试：cargo test"
cargo test --workspace --quiet || die "cargo test 未通过"

# ──────────────────── 2. 写版本号 + 提交 + tag ────────────────────

# Every place the project keeps a version string; the source of truth is Cargo.toml.
set_version() {
    local v="$1"
    sed -i '' -E '/^\[workspace\.package\]/,/^\[/ s/^version = "[^"]*"/version = "'"$v"'"/' Cargo.toml
    cargo update --workspace --offline --quiet
    # Text substitution (not PlistBuddy) keeps the hand-written plist formatting intact.
    V="$v" perl -0pi -e 's{(<key>CFBundleShortVersionString</key>\s*<string>)[^<]*}{$1$ENV{V}}' \
        platforms/macos/Info.plist platforms/macos/installer/Info.plist
    # Build number: one monotonically increasing counter shared by the IME and the installer.
    local build=0 b f
    for f in platforms/macos/Info.plist platforms/macos/installer/Info.plist; do
        b="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$f" 2>/dev/null || echo 0)"
        [[ "$b" =~ ^[0-9]+$ ]] && (( b > build )) && build=$b
    done
    B="$((build + 1))" perl -0pi -e 's{(<key>CFBundleVersion</key>\s*<string>)[^<]*}{$1$ENV{B}}' \
        platforms/macos/Info.plist platforms/macos/installer/Info.plist
    local code
    code="$(sed -n -E 's/^ *versionCode = ([0-9]+).*/\1/p' platforms/android/app/build.gradle.kts)"
    sed -i '' -E "s/^( *)versionCode = [0-9]+/\1versionCode = $((code + 1))/; s/^( *)versionName = \"[^\"]*\"/\1versionName = \"$v\"/" \
        platforms/android/app/build.gradle.kts
    sed -i '' -E "s/(MARKETING_VERSION: ).*/\1$v/" platforms/ios/project.yml
}
VERSION_FILES=(Cargo.toml Cargo.lock platforms/macos/Info.plist platforms/macos/installer/Info.plist
               platforms/android/app/build.gradle.kts platforms/ios/project.yml)

if [[ $RESUME == 0 ]]; then
    log "写入版本号 $CUR → $VERSION"
    set_version "$VERSION"
    git add -- "${VERSION_FILES[@]}"
    git commit --quiet -m "chore(release): $TAG" || die "发版提交失败（pre-commit 检查未通过？）"
    git tag -a "$TAG" -m "$TAG" || die "打 tag 失败"
fi

# ──────────────────── 3. 构建 DMG ────────────────────

log "构建 + 打包 DMG（${VERSION}）"
LIANA_VERSION="$VERSION" BUNDLE_ID="$PRODUCT_BUNDLE_ID" platforms/macos/dist.sh || die "dist.sh 失败"
DMG="$(ls -t dist/Liana-"$VERSION"-*.dmg 2>/dev/null | head -1)"
[[ -f "$DMG" ]] || die "没有找到 dist/Liana-$VERSION-*.dmg"
DMG_SUM="$DMG.sha256"
[[ -f "$DMG_SUM" ]] || (cd dist && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG_SUM")")
MOUNT="$(hdiutil attach -nobrowse -readonly -noautoopen "$DMG" | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -1)"
for entry in Liana.app Applications "打不开？双击我.command" "安装说明.txt"; do
    [[ -e "$MOUNT/$entry" ]] || { hdiutil detach "$MOUNT" -quiet; die "DMG 缺少：$entry"; }
done
hdiutil detach "$MOUNT" -quiet

# ──────────────────── 3.5 构建 iOS IPA ────────────────────

# 正式版也带 IPA：以前只有 Nightly 出 iOS 包，正式 Release 没有与版本号一致的
# iPhone 安装包（release.yml 四平台也没有 iOS job）。未签名，装机方自行重签。
log "构建 iPhone IPA（未签名）"
platforms/ios/build.sh device || die "iOS build 失败"
IPA="$(ls -t dist/Liana-iOS-"$VERSION"-build*-unsigned.ipa 2>/dev/null | head -1)"
[[ -f "$IPA" ]] || die "没有找到 dist/Liana-iOS-$VERSION-build*-unsigned.ipa"
IPA_SUM="$IPA.sha256"
[[ -f "$IPA_SUM" ]] || (cd dist && shasum -a 256 "$(basename "$IPA")" > "$(basename "$IPA_SUM")")

# ──────────────────── 4. 推送 + GitHub Release ────────────────────

log "推送 main 与 $TAG"
push_with_retry main || die "push main 失败"
push_with_retry "$TAG" || die "push $TAG 失败"

NOTES="$(mktemp)"
{
    # Drop the version heading itself; the Release title carries it.
    echo "$SECTION" | sed '1d'
    echo
    cat .github/release-notes-template.md
    cat "$DMG_SUM"
    cat "$IPA_SUM"
    echo '```'
    IOS_BUILD="$(basename "$IPA" | sed -n -E 's/-build([0-9]+)-unsigned\.ipa$/\1/p')"
    echo "### iOS 预览版"
    echo
    echo "- 包内版本：\`$VERSION ($IOS_BUILD)\`；iOS 15+、iPhone arm64，未签名。使用自己的工具同时重签主 App 与内嵌键盘扩展。"
    echo '- 安装后：设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 松萝键盘；长按地球键切换。普通输入无需完全访问。'
} > "$NOTES"
TITLE_THEME="$(head -1 <<<"$SECTION" | sed -n -E 's/^#+ [^·]*· *(.*)$/\1/p')"
TITLE="$TAG${TITLE_THEME:+ — $TITLE_THEME}"

# CI (release.yml) also builds on the tag push and only uploads assets missing from an existing release.
if gh release view "$TAG" >/dev/null 2>&1; then
    log "Release $TAG 已存在：更新说明并补传缺失产物"
    gh release edit "$TAG" --title "$TITLE" --notes-file "$NOTES" --latest || die "gh release edit 失败"
    existing="$(gh release view "$TAG" --json assets -q '.assets[].name')"
    for f in "$DMG" "$DMG_SUM" "$IPA" "$IPA_SUM"; do
        grep -qxF "$(basename "$f")" <<<"$existing" || gh release upload "$TAG" "$f" || die "上传 $f 失败"
    done
else
    gh release create "$TAG" --verify-tag --latest --title "$TITLE" --notes-file "$NOTES" "$DMG" "$DMG_SUM" "$IPA" "$IPA_SUM" \
        || die "gh release create 失败"
fi
rm -f "$NOTES"

# ──────────────────── 4.5 等待全平台 CI 并校验资产 ────────────────────

if [[ "${LIANA_SKIP_CI_WAIT:-0}" == "1" ]]; then
    warn "LIANA_SKIP_CI_WAIT=1：跳过等待 release.yml CI，仅检查现有资产"
elif wait_for_release_ci "$(git rev-parse HEAD)"; then
    :
else
    warn "CI 未确认成功，继续检查 Release 现有资产"
fi
ASSETS_NOW="$(gh release view "$TAG" --json assets -q '.assets[].name' 2>/dev/null || true)"
verify_release_assets "$ASSETS_NOW" || die "Release $TAG 尚未收齐五平台产物（macOS/iOS/Android/Windows/Linux）"
log "Release $TAG 五平台资产齐全"

# 把 Android APK 落到 dist/，供 iCloud 同步与本机留存
APK="dist/Liana-$VERSION-android.apk"
APK_SUM="$APK.sha256"
if [[ ! -f "$APK" || ! -f "$APK_SUM" ]]; then
    log "下载 Android APK 到 dist/"
    gh release download "$TAG" --pattern "Liana-$VERSION-android.apk*" --dir dist --clobber \
        || die "下载 Android APK 失败"
fi
[[ -f "$APK" && -f "$APK_SUM" ]] || die "缺少 Android APK 或其校验和"
EXPECTED_APK_SHA="$(awk '{print $1}' "$APK_SUM" | head -1)"
ACTUAL_APK_SHA="$(shasum -a 256 "$APK" | awk '{print $1}')"
[[ "$EXPECTED_APK_SHA" == "$ACTUAL_APK_SHA" ]] || die "Android APK 校验失败（sha256 不匹配）"

# ──────────────────── 5. 更新本机 macOS 输入法 ────────────────────

log "更新本机 macOS 输入法（$VERSION）"
INSTALLED_APP="$HOME/Library/Input Methods/Liana.app"
if platforms/macos/install.sh; then
    xattr -dr com.apple.quarantine "$INSTALLED_APP" 2>/dev/null || true
    open -g "$INSTALLED_APP" 2>/dev/null || warn "重新启动松萝失败（下次切换输入法时系统会自动拉起）"
    INSTALLED_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED_APP/Contents/Info.plist" 2>/dev/null || echo '?')"
    if [[ "$INSTALLED_VER" == "$VERSION" ]]; then
        log "本机输入法已更新到 $INSTALLED_VER"
    else
        warn "本机输入法版本为 $INSTALLED_VER（期望 $VERSION）"
    fi
else
    warn "本机输入法更新失败（检测到系统级副本或安装自检未通过）；Release 已发布，iCloud 同步继续"
fi

# ──────────────────── 6. 同步移动端产物到 iCloud ────────────────────

log "同步最新 IPA 与 APK 到 iCloud"
"$ROOT/scripts/sync-ipa-icloud.sh" || die "iCloud 同步失败或缺少 IPA/APK"

log "完成：$(gh release view "$TAG" --json url -q .url 2>/dev/null || echo "$TAG")"
