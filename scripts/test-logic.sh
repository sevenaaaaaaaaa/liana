#!/usr/bin/env bash
# Swift 纯逻辑回归：用 swiftc 直接编译 + 运行，不需要 Xcode 工程、不需要模拟器。
#
# 为什么单独有这个脚本：仓库里这几个测试一直是「文档里写了命令、靠人记得跑」。
# 2026-11-17 复盘时核对：macOS 的 4 个 tests/*.swift 在 CI 里从未被执行过，
# iOS 的 XCTest 也只在本地。这个脚本把「能在命令行跑的」全部收进来，
# 由 .github/workflows/ci.yml 调用，改坏了就红。
#
# 不在这里跑的：platforms/ios/Tests 下用 XCTest + UIKit 的三个（需要模拟器），
# 以及 UITests。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

FAILED=0
PASSED=0

run() {
  local name="${1}"; shift
  local bin="$OUT/$name"
  if ! swiftc "$@" -o "$bin" 2>"$OUT/$name.log"; then
    echo "✗ $name 编译失败"; sed 's/^/    /' "$OUT/$name.log" | head -20; FAILED=$((FAILED+1)); return
  fi
  if "$bin" >"$OUT/$name.out" 2>&1; then
    echo "✓ $name"; PASSED=$((PASSED+1))
  else
    echo "✗ $name 断言失败"; sed 's/^/    /' "$OUT/$name.out" | head -20; FAILED=$((FAILED+1))
  fi
}

echo "==> macOS 纯逻辑"
run input-source-registration \
  platforms/macos/Sources/InputSourceRegistration.swift \
  platforms/macos/tests/InputSourceRegistrationTests.swift
run pet-studio \
  platforms/macos/Sources/PetStudioCore.swift \
  platforms/macos/tests/PetStudioTests.swift
run pet-gaze-gate \
  platforms/macos/Sources/PetGazeGate.swift \
  platforms/macos/tests/PetGazeGateTests.swift
run openflow-kb-sync \
  platforms/macos/Sources/OpenFlowKBSync.swift \
  platforms/macos/tests/OpenFlowKBSyncTests.swift
run triple-tap-gesture \
  platforms/macos/Sources/TripleTapGesture.swift \
  platforms/macos/tests/TripleTapGestureTests.swift

echo "==> iOS 纯逻辑（不依赖 UIKit）"
run language-catalog \
  platforms/ios/Keyboard/LanguageCatalog.swift \
  platforms/ios/Tests/LanguageCatalogTests.swift
run command-catalog \
  platforms/ios/Keyboard/CommandCatalog.swift \
  platforms/ios/Tests/CommandCatalogTests.swift
run fold-layout \
  platforms/ios/Keyboard/FoldLayout.swift \
  platforms/ios/Tests/FoldLayoutTests.swift
run candidate-noise \
  platforms/ios/Keyboard/CandidateNoiseFilter.swift \
  platforms/ios/Tests/CandidateNoiseFilterTests.swift
run t9-missing-digit \
  platforms/ios/Keyboard/MobileLexicon.swift \
  platforms/ios/Keyboard/CandidateNoiseFilter.swift \
  platforms/ios/Tests/T9MissingDigitLookupTests.swift
run learned-words-validation \
  platforms/ios/Keyboard/MobileLexicon.swift \
  platforms/ios/Tests/MobileWordStub.swift \
  platforms/ios/Tests/LearnedWordsValidationTests.swift
run translation-wire \
  platforms/ios/Keyboard/TranslationAPI.swift \
  platforms/ios/Tests/TranslationAPITests.swift
run colloquial-phrases \
  platforms/ios/Keyboard/ColloquialPhrases.swift \
  platforms/ios/Tests/ColloquialPhrasesTests.swift
run verification-code \
  platforms/ios/Keyboard/VerificationCode.swift \
  platforms/ios/Tests/VerificationCodeTests.swift
run kaomoji-catalog \
  platforms/ios/Keyboard/KaomojiCatalog.swift \
  platforms/ios/Tests/KaomojiCatalogTests.swift
run emoji-catalog \
  platforms/ios/Keyboard/EmojiCatalog.swift \
  platforms/ios/Tests/EmojiCatalogTests.swift
run t9-disambiguator \
  platforms/ios/Keyboard/T9Disambiguator.swift \
  platforms/ios/Tests/T9DisambiguatorTests.swift
run vault-core \
  platforms/ios/Shared/VaultCore.swift \
  platforms/ios/Tests/VaultCoreTests.swift
run keyboard-chrome-state \
  platforms/ios/Keyboard/KeyboardChromeState.swift \
  platforms/ios/Tests/KeyboardChromeStateTests.swift

echo
echo "==> iOS T9 刷新周期（真实 FFI 会话 + 词库）"
# 0.37.0 给 t9 建了 pinyin 会话后，refresh() 曾用空会话的 raw="" 覆盖数字输入，
# 候选栏全空（全键盘正常）。这个 bug 只有「会话存在」才复现，所以必须真编内核：
# 类型检查和普通单测都发现不了它，只有 FFI 全链路能红。
if ! command -v cargo >/dev/null 2>&1; then
  echo "✗ t9-refresh-raw 环境缺 cargo"; FAILED=$((FAILED+1))
elif ! cargo build --release -p liana-ffi -q 2>"$OUT/t9-cargo.log"; then
  echo "✗ t9-refresh-raw 内核静态库构建失败"; sed 's/^/    /' "$OUT/t9-cargo.log" | head -10; FAILED=$((FAILED+1))
elif ! cargo run --release -q -p xtask -- dict build crates/dict/data/base.tsv -o "$OUT/base.ifd" 2>>"$OUT/t9-cargo.log"; then
  echo "✗ t9-refresh-raw 生成 base.ifd 失败"; sed 's/^/    /' "$OUT/t9-cargo.log" | tail -5; FAILED=$((FAILED+1))
else
  T9_BIN="$OUT/t9-refresh-raw"
  swiftc platforms/ios/Tests/MobileWordStub.swift \
    platforms/ios/Tests/T9RefreshRawTests.swift \
    platforms/ios/Keyboard/MobileEngine.swift \
    platforms/ios/Keyboard/EmojiCatalog.swift \
    platforms/ios/Keyboard/MobileLexicon.swift \
    platforms/ios/Keyboard/MobilePhraseComposer.swift \
    platforms/ios/Keyboard/T9Disambiguator.swift \
    platforms/ios/Keyboard/GlideDecoder.swift \
    platforms/ios/Keyboard/HandwritingRecognizer.swift \
    platforms/ios/Keyboard/CandidateNoiseFilter.swift \
    platforms/ios/Keyboard/PinyinSyllables.swift \
    -import-objc-header platforms/ios/Keyboard/bridge.h \
    -Xcc -I"$ROOT/crates/ffi/include" \
    -o "$T9_BIN" "$ROOT/target/release/libliana_ffi.a" -lsqlite3 2>"$OUT/t9-refresh-raw.log"
  if [[ ! -x "$T9_BIN" ]]; then
    echo "✗ t9-refresh-raw 编译失败"; sed 's/^/    /' "$OUT/t9-refresh-raw.log" | head -20; FAILED=$((FAILED+1))
  elif LIANA_BASE_IFD="$OUT/base.ifd" LIANA_REPO_ROOT="$ROOT" "$T9_BIN" >"$OUT/t9-refresh-raw.out" 2>&1; then
    echo "✓ t9-refresh-raw"; head -1 "$OUT/t9-refresh-raw.out"; PASSED=$((PASSED+1))
  else
    echo "✗ t9-refresh-raw 断言失败"; sed 's/^/    /' "$OUT/t9-refresh-raw.out" | head -12; FAILED=$((FAILED+1))
  fi

  echo
  echo "==> Windows C++ 核心逻辑与 FFI 端到端回归"
  if command -v clang++ >/dev/null 2>&1; then
    WIN_BIN="$OUT/windows-ime-core"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/crates/ffi/include" -I"$ROOT/platforms/windows" \
      platforms/windows/tests/ime_core_tests.cpp \
      platforms/windows/ime_core.cpp \
      platforms/windows/config.cpp \
      "$ROOT/target/release/libliana_ffi.a" \
      -lsqlite3 -o "$WIN_BIN" 2>"$OUT/windows-ime-core.log"
    if [[ ! -x "$WIN_BIN" ]]; then
      echo "✗ windows-ime-core 编译失败"; sed 's/^/    /' "$OUT/windows-ime-core.log" | head -20; FAILED=$((FAILED+1))
    elif LIANA_TEST_BASE_IFD="$OUT/base.ifd" "$WIN_BIN" >"$OUT/windows-ime-core.out" 2>&1; then
      echo "✓ windows-ime-core"; head -1 "$OUT/windows-ime-core.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-ime-core 断言失败"; sed 's/^/    /' "$OUT/windows-ime-core.out" | head -12; FAILED=$((FAILED+1))
    fi

    WIN_LAYOUT_BIN="$OUT/windows-candidate-layout"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/platforms/windows" \
      platforms/windows/tests/candidate_layout_tests.cpp \
      -o "$WIN_LAYOUT_BIN" 2>"$OUT/windows-candidate-layout.log"
    if [[ ! -x "$WIN_LAYOUT_BIN" ]]; then
      echo "✗ windows-candidate-layout 编译失败"; sed 's/^/    /' "$OUT/windows-candidate-layout.log" | head -20; FAILED=$((FAILED+1))
    elif "$WIN_LAYOUT_BIN" >"$OUT/windows-candidate-layout.out" 2>&1; then
      echo "✓ windows-candidate-layout"; head -1 "$OUT/windows-candidate-layout.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-candidate-layout 断言失败"; sed 's/^/    /' "$OUT/windows-candidate-layout.out" | head -12; FAILED=$((FAILED+1))
    fi

    WIN_PET_BIN="$OUT/windows-pet-core"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/platforms/windows" \
      platforms/windows/tests/pet_core_tests.cpp \
      platforms/windows/pet_core.cpp \
      platforms/windows/config.cpp \
      -o "$WIN_PET_BIN" 2>"$OUT/windows-pet-core.log"
    if [[ ! -x "$WIN_PET_BIN" ]]; then
      echo "✗ windows-pet-core 编译失败"; sed 's/^/    /' "$OUT/windows-pet-core.log" | head -20; FAILED=$((FAILED+1))
    elif "$WIN_PET_BIN" >"$OUT/windows-pet-core.out" 2>&1; then
      echo "✓ windows-pet-core"; head -1 "$OUT/windows-pet-core.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-pet-core 断言失败"; sed 's/^/    /' "$OUT/windows-pet-core.out" | head -12; FAILED=$((FAILED+1))
    fi

    WIN_PROD_BIN="$OUT/windows-productivity-core"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/platforms/windows" \
      platforms/windows/tests/productivity_core_tests.cpp \
      platforms/windows/productivity_core.cpp \
      platforms/windows/config.cpp \
      -o "$WIN_PROD_BIN" 2>"$OUT/windows-productivity-core.log"
    if [[ ! -x "$WIN_PROD_BIN" ]]; then
      echo "✗ windows-productivity-core 编译失败"; sed 's/^/    /' "$OUT/windows-productivity-core.log" | head -20; FAILED=$((FAILED+1))
    elif "$WIN_PROD_BIN" >"$OUT/windows-productivity-core.out" 2>&1; then
      echo "✓ windows-productivity-core"; head -1 "$OUT/windows-productivity-core.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-productivity-core 断言失败"; sed 's/^/    /' "$OUT/windows-productivity-core.out" | head -12; FAILED=$((FAILED+1))
    fi

    WIN_AI_BIN="$OUT/windows-ai-core"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/crates/ffi/include" -I"$ROOT/platforms/windows" \
      platforms/windows/tests/ai_core_tests.cpp \
      platforms/windows/ai_core.cpp \
      platforms/windows/config.cpp \
      "$ROOT/target/release/libliana_ffi.a" \
      -lsqlite3 -o "$WIN_AI_BIN" 2>"$OUT/windows-ai-core.log"
    if [[ ! -x "$WIN_AI_BIN" ]]; then
      echo "✗ windows-ai-core 编译失败"; sed 's/^/    /' "$OUT/windows-ai-core.log" | head -20; FAILED=$((FAILED+1))
    elif "$WIN_AI_BIN" >"$OUT/windows-ai-core.out" 2>&1; then
      echo "✓ windows-ai-core"; head -1 "$OUT/windows-ai-core.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-ai-core 断言失败"; sed 's/^/    /' "$OUT/windows-ai-core.out" | head -12; FAILED=$((FAILED+1))
    fi

    WIN_LINK_BIN="$OUT/windows-linkage-core"
    clang++ -std=c++17 -Wall -Wextra -Werror \
      -I"$ROOT/crates/ffi/include" -I"$ROOT/platforms/windows" \
      platforms/windows/tests/linkage_core_tests.cpp \
      platforms/windows/linkage_core.cpp \
      "$ROOT/target/release/libliana_ffi.a" \
      -lsqlite3 -o "$WIN_LINK_BIN" 2>"$OUT/windows-linkage-core.log"
    if [[ ! -x "$WIN_LINK_BIN" ]]; then
      echo "✗ windows-linkage-core 编译失败"; sed 's/^/    /' "$OUT/windows-linkage-core.log" | head -20; FAILED=$((FAILED+1))
    elif "$WIN_LINK_BIN" >"$OUT/windows-linkage-core.out" 2>&1; then
      echo "✓ windows-linkage-core"; head -1 "$OUT/windows-linkage-core.out"; PASSED=$((PASSED+1))
    else
      echo "✗ windows-linkage-core 断言失败"; sed 's/^/    /' "$OUT/windows-linkage-core.out" | head -12; FAILED=$((FAILED+1))
    fi
  else
    echo "⚠ 跳过 windows-ime-core（缺少 clang++）"
  fi
fi

echo
echo "通过 ${PASSED}，失败 ${FAILED}"
[[ $FAILED -eq 0 ]] || { echo "RESULT: swift logic tests failed"; exit 1; }
echo "RESULT: swift logic tests passed"
