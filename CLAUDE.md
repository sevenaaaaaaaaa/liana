# CLAUDE.md — InputFlow（松萝 Liana）

## 项目简介

松萝（Liana）是隐私优先的跨平台输入法：本地引擎、无服务器、仅局域网 E2EE 同步。六端（macOS / Android / iOS / Linux / HarmonyOS / Windows）共用同一 Rust 内核，通过 C ABI（`liana.h`）接入各平台。macOS 为日常可用端，其余平台处于构建/联调阶段。详见 `README.md`、`docs/architecture.md`、`docs/adr/`。

## 技术栈

- Rust（edition 2024，rust-version 1.85）Cargo workspace，内核零第三方依赖
- 平台层：macOS（Swift + InputMethodKit，swiftc 手工打 bundle）、iOS（Swift 键盘扩展，XcodeGen `project.yml`）、Android（Kotlin + JNI，Gradle KTS）、Linux（IBus，Python/GI + ctypes）、HarmonyOS（ArkTS + NAPI）、Windows（C++ TSF COM）
- License：AGPL-3.0-only

## 目录结构

```
crates/        内核 crates：core、dict、pinyin、en、ja、emoji、symbol、sync、zhconv、engine、ai、plugin、ffi（C ABI）
xtask/         构建工具（词库构建/导入、插件脚手架、准确率评测）
platforms/     各平台集成：macos/ ios/ android/ linux/ harmonyos/ windows/
examples/      插件示例
docs/          架构、ADR、同步协议、威胁模型、使用指南、设计 token
ops/           本地过程文档（gitignored，不进 GitHub）
tools/         零散工具
dist/ target/  构建产物（gitignored）
```

## 常用命令

```bash
cargo test                                   # 内核测试（全绿是合并底线）

# 质量闸门（.github/workflows/ci.yml 在每次 push/PR 都跑，本地同款）
scripts/check-accuracy.sh                    # 整句准确率闸门：固定语料 120 句 + 仓库内剪枝模型（--no-rerank，跨机器可复现），基线 58.3/76.7/93.6
scripts/check-native-artifacts.sh            # 签入的 Android .so / 鸿蒙 .a 必须覆盖内核全部 C ABI 符号
scripts/test-logic.sh                        # Swift 纯逻辑回归（macOS 3 + iOS 2，不需要模拟器）
cargo build --release -p liana-ffi           # 构建内核静态库

# macOS
./platforms/macos/build.sh                   # 构建 Universal 输入法（UNIVERSAL=0 单架构）
./platforms/macos/install.sh                 # 安装到 ~/Library/Input Methods
./platforms/macos/uninstall.sh

# 其他平台
./platforms/ios/build.sh
./platforms/android/build_native.sh
./platforms/linux/build.sh
./platforms/harmonyos/build_ohos.sh
platforms\windows\build.cmd

# xtask
cargo run -p xtask -- dict build <input.tsv> -o <out.ifd> [--with-base]
cargo run -p xtask -- dict stats <file>
cargo run -p xtask -- plugin new --kind skin --id skin-mine --name 我的皮肤
cargo run -p xtask -- plugin check plugins/skin-mine
cargo run -p xtask -- accuracy [--hard]
```

lint：无项目级配置（可用标准 `cargo clippy` / `cargo fmt`）。

## 部署方式

无服务器部署（产品本身无服务端）。分发方式为 macOS 签名打包：

```bash
./platforms/macos/dist.sh                # 签名 → Hardened Runtime → 公证 → DMG → staple → sha256，产物在 dist/
./platforms/macos/dist.sh --skip-build   # 复用已有构建产物
```

- 签名三级降级：Developer ID（可公证分发）→ Apple Development（仅本机）→ ad-hoc
- 本机只有 Apple Development 证书 → DMG 未公证，靠 DMG 内的放行助手解决「已损坏」
- CI：`.github/workflows/release.yml` 在推 `v*` tag 时构建三平台；Release 已存在时只补传缺失产物，不覆盖本地上传的 DMG
- 仓库已改名：GitHub `sevenaaaaaaaaa/liana`（原 inputflow，旧地址自动跳转）；本地目录仍是 `~/InputFlow`
- 分支 `main`（另有本地分支 `m1-p0-wrapup`、远端分支 `ui-glass-and-accuracy`）

## 发版（Nightly + 正式版）

**硬性规则：每天开发结束跑一次 daily-release（或由全局 launchd `com.nownexts.daily-release-all` 调度）。** 日常只出 Nightly；正式版只发主版本 `X.Y.0`（`X.Y.Z` 仅限正式版的紧急修复）。

**每轮修复都要发正式版（用户要求，2026-11-19）**：一轮修复合并进 `main` 后，紧接着发下一个 minor（`0.12.0` → `0.13.0` → …），发完再算这一轮结束；Nightly 仍按日构建，不互相替代。修复不发布等于没修。

**每次更新 / 发版 / 提交都要把 IPA 同步到 iCloud（用户要求，2026-11-20）**：真机安装靠 iCloud Drive 取件，任何时候去 iCloud 根目录都必须是最新那版 IPA。
- `platforms/ios/build.sh` 出完 IPA 会自动调 `scripts/sync-ipa-icloud.sh`；
- `scripts/release.sh` 发版结束也会调一次（覆盖同步，失败只告警不中断发版）；
- 手工补跑：`scripts/sync-ipa-icloud.sh`（把 `dist/` 里最新的 .ipa 与 .sha256 复制到 `~/Library/Mobile Documents/com~apple~CloudDocs/`，同名覆盖，不删旧版本）；目标目录可用 `LIANA_ICLOUD_DIR` 覆盖。

```bash
scripts/daily-release.sh              # Nightly：构建并更新滚动预发布「Nightly」
scripts/daily-release.sh --dry-run    # 只测试 + 本地打 DMG，不动 tag/不推送/不发布/不安装
scripts/daily-release.sh --no-install # 发布 nightly 但不更新本机输入法
scripts/daily-release.sh --force      # nightly 已指向 HEAD 也重新发
scripts/release.sh 0.5.0 [--dry-run]  # 正式版（先把 CHANGELOG 的 Unreleased 整理成 0.5.0 小节）
```

- **版本号唯一来源**：`Cargo.toml` `[workspace.package] version`（= 最近的正式版）。`release.sh` 从它同步写入 `Cargo.lock`、两个 macOS `Info.plist`（含 CFBundleVersion +1）、Android `versionName`/`versionCode`、iOS `MARKETING_VERSION`。
- **Nightly**（`daily-release.sh`）：`main` + 工作区干净（否则打印改动，`skipped` 退出 0，绝不替你提交 WIP）→ 落后则 `pull --rebase --autostash`（冲突 abort 失败；本地领先 origin 则 skipped，nightly 从不推 main）→ `nightly` tag 已在 HEAD 且 Release 上已有本次构建则跳过 → `cargo test` → 版本 = 下一个 minor + 后缀，如 `0.5.0-nightly.YYYYMMDD`（semver 预发布，高于 0.4.x、低于正式 0.5.0），**只经 `LIANA_VERSION` 注入构建产物的 Info.plist，绝不改源文件/提交**；CFBundleVersion 保持源值 → `dist.sh` 打 DMG 并挂载校验（4 项 + 版本号）→ 强制移动 tag `nightly` 并推送（不匹配 CI 的 `v*`，不触发 CI）→ 更新唯一的预发布 `nightly`（标题「Nightly · YYYY-MM-DD」、`--prerelease --latest=false`、说明 = 上个正式 `v*` tag 以来的提交标题 + macOS 安装指引 + sha256，旧日期资产删除、新资产 `--clobber`）→ 优雅退出本机输入法，按 `.bundle-id` 重建并 `install.sh`，去隔离后拉起。
- 最后一行固定输出 `RESULT: built nightly <版本> <sha>` / `RESULT: skipped <原因>` / `RESULT: failed <原因>`（全局调度脚本据此判定）。失败直接重跑即可；单实例锁；日志 `~/Library/Logs/liana-daily-release.log`。
- **正式版**（`release.sh X.Y.0`）：前置条件 + `CHANGELOG.md` 必须有该版本小节 → `cargo test` → 写版本号 → 提交 `chore(release): vX.Y.0` + 附注 tag → `dist.sh` 打 DMG → push main 与 tag（CI `release.yml` 补 Android/Linux 产物）→ `gh release create --latest`（说明 = CHANGELOG 小节 + `.github/release-notes-template.md` + sha256）。可续跑；日志 `~/Library/Logs/liana-release.log`。
- `CHANGELOG.md` 是唯一面向用户的版本记录；未发布的改动写在顶部 `## Unreleased`。过程文档（路线图、调研、PRD、发版清理计划）放 gitignored 的 `ops/`。
- **macOS 放行助手**：DMG 内含 `Liana.app`、`松萝安装器.app`、`Applications` 链接、`打不开？双击我.command`、`安装说明.txt`；模板在 `packaging/macos/`，由 `dist.sh` 拷入。
- **改名禁区（勿动，否则用户数据/输入法注册失效）**：钥匙串服务名与偏好域 `dev.inputflow.inputmethod`、本机 `.bundle-id`（`dev.inputflow.inputmethod.dev`）、`main.swift` 迁移逻辑与 `uninstall.sh` 里的旧名。

## 注意事项

- 构建相关环境变量：`CODESIGN_IDENTITY`、`BUNDLE_ID`、`UNIVERSAL`、`MACOSX_DEPLOYMENT_TARGET`、`NOTARY_PROFILE`（默认 `liana-notary`，notarytool 凭据档案名）
- 本机 bundle id 覆盖写在 `platforms/macos/.bundle-id`（gitignored）
- **原生库是签入仓库的**（`platforms/android/app/src/main/jniLibs/*.so`、`platforms/harmonyos/.../libliana_ffi.a`）：改了 `crates/` 就必须重建它们（`platforms/android/build_native.sh`），否则 `check-native-artifacts` 会红。2026-11-17 复盘就是这条漏了：v0.10.1 的 APK 装着 10-13 的内核，缺 10 个 C ABI 符号。
- 已知欠账写在 `platforms/native-artifacts-known-stale.txt`，只放过「该产物 + 该符号」组合；清账后删行。鸿蒙 target 直连 rust-lang 源会 connection reset，用镜像：`RUSTUP_DIST_SERVER=https://rsproxy.cn rustup target add aarch64-unknown-linux-ohos`。
- 内核保持零第三方依赖；平台层改动不应要求改内核（经 `crates/ffi` 的 C ABI）
- 新输入法安装后若系统列表不显示，需注销重登；macOS 26+ 仅收录有效签名的输入法
