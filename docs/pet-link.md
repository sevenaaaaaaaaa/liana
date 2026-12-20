# 桌宠收件箱与跨端互传（iPhone / Mac / Windows）

此功能只传输用户主动选择的文件、按需文字剪贴板与词频/配置同步。它与按键流无关，不监听剪贴板变化。Mac、iPhone 与 Windows 需要升级到包含此功能的松萝版本。

## 使用

1. Mac 右键桌宠，或在输入法菜单中选择「连接 iPhone / Windows · 收件箱…」。打开即开始接收，显示 iPhone 扫描的二维码，以及给 Windows 使用的 **Windows 配对码**（`liana-pair://v1?...`）。
2. iPhone 打开松萝主 App →「连接桌宠」→ 扫描 Mac 二维码，或粘贴 Mac 复制的配对码。要连接 Windows，在 Windows 打开 `liana-link.exe --petlink`，复制「本机配对码」，在 iPhone 点「粘贴配对码」。
3. Windows 打开 `liana-link.exe --petlink`：
   - **Windows → Mac**：勾选「开启局域网接收服务」后把 Mac 收件箱显示的 Windows 配对码粘贴到「对端配对码」，即可发送文件、推送/拉取剪贴板、CRDT 词频同步。
   - **iPhone → Windows**：Windows 勾选「开启局域网接收服务」，把「本机配对码」交给 iPhone 粘贴；Windows 如需接收剪贴板需勾选「允许已配对设备双向读写文字剪贴板」（默认关闭）。
   - **Windows → Windows**：两台 Windows 互相粘贴本机配对码即可。
4. 配对保存在 Apple 设备本机钥匙串（Windows 每次打开窗口生成新码，不持久化）。Mac 首次收到 iPhone 连接时需要在 Mac 允许配对；Windows 设备以持有配对码中的 PSK 作为认证，不再弹出首次确认。iPhone 扫描/粘贴一次后可直接连接。
5. Mac 校验并保存后，iPhone 才显示送达，桌宠会提示收到文件。文件位于 `~/Downloads/松萝收件箱/`，接收窗口可直接打开此文件夹。Windows 收件箱位于 `liana-link` 打开的收件箱目录。

两端需在同一局域网，并允许本地网络访问。扫码需要 iPhone 相机权限，粘贴配对码可跳过相机授权。配对和选文件在主 App 完成，不要求键盘完全访问权限。

关闭 Mac 接收窗口仍继续接收；「停止接收」才关闭服务，并保留配对。接收开启状态会在输入法下次启动时恢复，首次使用默认关闭。「撤销全部配对并换码」会更换密钥，所有 iPhone 与 Windows 都需要重新配对，已收到的文件保留。

## 文件与连接

- 单文件上限 200MiB，一次发送一个普通文件；文件夹可先压缩。iPhone 进入后台或点取消会断开连接，没有断点续传。Windows PetLink v2 要求非空文件。
- 每个文件使用独立编号，保留文件名并添加编号前缀，避免覆盖已有文件。接收文件不自动打开、不自动执行，收件箱不定期清理。
- 以分块方式传输，接收端按约定大小限长；Apple ↔ Apple 还会用 SHA-256 校验。只有完整校验并完成本地保存后才确认送达。Windows PetLink v2 协议本身不携带文件哈希，接收端校验约定长度、逐块限长并原子改名；中断文件会清理，不留作可打开的最终文件。
- 连接中断时，以接收端收件箱为准：保存后的确认消息若丢失，发送端可能未显示送达；手动重发会产生另一份带编号的文件。
- 配对码包含随机密钥，相当于设备的连接凭证，只应交给自己的设备；撤销配对会使旧码失效。当前提供整批撤销，不提供逐设备密钥吊销。

## 实现与验证

### Apple ↔ Apple（TLS-PSK）

Apple Network.framework 使用 Bonjour `_liana-pet._tcp` 发现服务，TLS 1.2 PSK + AES-128-GCM 认证与加密传输。256 位随机 PSK 留在两端钥匙串，二维码负责线下交换；不使用服务器、账号或证书信任绕过。Mac 首次额外确认发送设备，后续记住授权。每帧限长 70KiB，JSON 控制消息限长 8KiB，文件分块 64KiB；认证连接超时 20 秒，会话空闲超时 5 分钟，最多同时 8 个连接。文件选择与读取在 iPhone 主 App 内进行。

### Windows 与 Mac / iPhone 互通（PetLink v2）

Windows 端没有 TLS-PSK（SChannel 不支持外部 PSK），因此 Windows 之间使用 PetLink v2；现在 **Mac 收件箱与 iPhone 发件端也实现了同一套 PetLink v2**，不再要求 Windows 改走 TLS：

- 握手：客户端与服务端各出 32 字节随机数，双方分别用 `HMAC-SHA256(PSK, 标签|nonce_c|nonce_s)` 证明持有配对密钥，**PSK 本身永不上网**；标签区分服务端/客户端证明与两个方向的密钥派生，不能反射回放。
- 传输：两个方向各派生一把 AES-256-GCM 密钥，nonce 为递增计数器；每帧 4 字节长度 + 密文 + 16 字节 tag，任何篡改、重放、乱序都会使连接失败。
- 配对码两种格式都能解析：
  - `liana-pet://pair/<base64 JSON>`：Apple 二维码（Bonjour + TLS-PSK）；
  - `liana-pair://v1?host=...&port=...&psk=<64hex>&name=...`：Windows 兼容码。Mac 收件箱用同一把 PSK 生成 Windows 配对码；iPhone 主 App 也可粘贴/解析该码，直连 Windows 的接收服务或 Mac 的 v2 服务。
- Mac 收件箱额外监听 `47832`（若被占用自动改用随机端口，并写进 Windows 配对码），按 Windows 命令协议处理 `CLIP_PUSH`、`CLIP_PULL`、`FILE_SEND`、`SYNC_CRDT`；剪贴板仍默认关闭，必须在 Mac 收件箱勾选允许，文件仍进入松萝收件箱。
- 限额：文字剪贴板 4KB（远程需勾选允许），文件 200MiB、64KiB 分块，词频同步载荷上限 2MiB；收件箱编号命名，不覆盖已有文件。
- 词频同步按「同名取较大」合并，只交换「词\t次数」，二元搭配与自造短语留在本机。Windows 目前只合并词频，不消费 Apple 配置快照；Mac/iPhone 会同时应用白名单配置。
- 权限边界：iPhone 主 App 作为发件端（向 Mac 或 Windows 发送文件/剪贴板/同步）；Mac 收件箱接收 iPhone 与 Windows，Mac 的「发送到对端…」窗口可主动向 Windows（或另一台 Mac）发送文件/剪贴板/同步；Windows 既可接收也可作为发送端连接 Mac。

共享实现位于 `platforms/apple/`（`PetLinkTransport.swift`、`PetLinkV2.swift`、`PetLinkSender.swift`、`PetLinkReceiver.swift`、`PetLinkSync.swift`）。Windows 仍使用同一套 `platforms/windows/liana_link.cpp` 协议与配对码，无需为 Mac/iPhone 改协议。

```bash
# 需要先生成 Rust 静态库：cargo build --release -p liana-ffi
swiftc -import-objc-header crates/ffi/include/liana.h \
  platforms/apple/PetLinkTransport.swift platforms/apple/PetLinkV2.swift \
  platforms/apple/PetLinkSync.swift platforms/apple/PetLinkReceiver.swift \
  platforms/apple/PetLinkSender.swift platforms/apple/Tests/PetLinkTests.swift \
  target/release/libliana_ffi.a -lsqlite3 -o /tmp/liana-petlink-tests
/tmp/liana-petlink-tests

swiftc -import-objc-header crates/ffi/include/liana.h \
  platforms/apple/PetLinkTransport.swift platforms/apple/PetLinkV2.swift \
  platforms/apple/PetLinkSync.swift platforms/apple/PetLinkReceiver.swift \
  platforms/apple/PetLinkSender.swift platforms/apple/Tests/PetLinkV2Tests.swift \
  target/release/libliana_ffi.a -lsqlite3 -o /tmp/liana-petlink-v2-tests
/tmp/liana-petlink-v2-tests

# Mac 原生收发窗口构造、控件边界与配对码解码（需登录图形会话）
swiftc -import-objc-header crates/ffi/include/liana.h \
  platforms/apple/PetLinkTransport.swift platforms/apple/PetLinkV2.swift \
  platforms/apple/PetLinkSync.swift platforms/apple/PetLinkReceiver.swift \
  platforms/apple/PetLinkSender.swift \
  platforms/macos/Sources/PetLinkWindow.swift platforms/macos/Sources/PetLinkSenderWindow.swift \
  platforms/macos/tests/PetLinkWindowTests.swift \
  target/release/libliana_ffi.a -lsqlite3 -o /tmp/liana-petlink-window-tests
/tmp/liana-petlink-window-tests
```

自动验证包含：

- 真实本机 TLS-PSK 传输：错误配对密钥拒绝、半传文件清理、记住首次授权、分块、SHA-256 校验与保存确认；
- PetLink v2 协议向量（握手 transcript、HMAC、AES-GCM 帧与 nonce 布局与 Windows 实现逐字节对照）、Windows/Mac 配对码互转与中文设备名；
- v2 错误配对密钥拒绝；iPhone 发件端 ↔ Mac 收件端的文件、剪贴板推送/拉取、CRDT 词频同步；模拟 Windows 服务端的文件、剪贴板、同步请求；
- iOS 模拟器验证键盘与配对页面。实体 iPhone 的相机、局域网发现及跨设备传输，以及 Windows/Mac 实机互通仍待实机验收。

## 按需文字剪贴板（iOS build 6 起）

两端升级后，在 Mac 收件箱勾选「允许已配对设备发送／读取文字剪贴板」（默认关闭）；Windows 在 `liana-link` 勾选「允许已配对设备双向读写文字剪贴板」（默认关闭）。iPhone 主 App 配对完成，再在移动输入工具复制配对到键盘；键盘工具面板接收后可发送当前文字剪贴板或接收对端文字剪贴板。键盘需允许完全访问，首次会作为独立设备在 Mac 确认配对（连接 Windows 时以配对码认证）。

每次最多 4KB UTF-8 文字，文件传输期间禁止交叉发送。接收后写入剪贴板，由用户粘贴；不监听剪贴板变化，不后台同步，不读取图片、历史或输入框上下文。文件传输本身不需要开启剪贴板选项。
