import AppKit
import UniformTypeIdentifiers

/// Mac 主动向 Windows 或另一台松萝设备发起 PetLink 发送（文件 / 剪贴板 / 词库同步）。
/// 收件仍由 PetLinkWindow 的桌宠收件箱负责。
final class PetLinkSenderWindow: NSWindowController {
    static let shared = PetLinkSenderWindow()
    private let peerField = NSTextField()
    private let status = NSTextField(wrappingLabelWithString: "未连接对端")
    private let connect = NSButton(title: "连接对端", target: nil, action: nil)
    private let sendFile = NSButton(title: "发送文件…", target: nil, action: nil)
    private let sendClipboard = NSButton(title: "发送剪贴板", target: nil, action: nil)
    private let pullClipboard = NSButton(title: "接收剪贴板", target: nil, action: nil)
    private let sync = NSButton(title: "同步词库", target: nil, action: nil)
    private var sender: PetLinkSender?
    private var connected = false

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 370), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "发送到 Windows / 另一台松萝"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let stack = NSStackView()
        stack.orientation = .vertical; stack.spacing = 12; stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 20),
        ])
        let title = NSTextField(labelWithString: "主动发送到对端")
        title.font = .systemFont(ofSize: 21, weight: .bold)
        stack.addArrangedSubview(title)
        let hint = NSTextField(wrappingLabelWithString: "粘贴对端配对码：Windows 在 liana-link 复制「本机配对码」；另一台 Mac 在收件箱复制配对码。iPhone 通过主 App「连接桌宠」向 Windows 发送；此窗口用于 Mac 向 Windows / 另一台 Mac 主动发送文件、剪贴板与词库。")
        hint.font = .systemFont(ofSize: 12)
        stack.addArrangedSubview(hint)
        hint.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        peerField.placeholderString = "liana-pair://v1?... 或 liana-pet://pair/..."
        peerField.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(peerField)
        peerField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let connectRow = NSStackView(views: [connect])
        stack.addArrangedSubview(connectRow)
        connectRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let actions = NSStackView(views: [sendFile, sendClipboard, pullClipboard, sync])
        actions.spacing = 8
        stack.addArrangedSubview(actions)
        status.font = .systemFont(ofSize: 13)
        status.maximumNumberOfLines = 4
        stack.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let note = NSTextField(wrappingLabelWithString: "剪贴板需要对方勾选允许；每次最多 4KB。文件需为普通非空文件且不超过 200MB。配对码含密钥，只应交给自己的设备。")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        connect.target = self; connect.action = #selector(toggleConnection)
        sendFile.target = self; sendFile.action = #selector(chooseFile)
        sendClipboard.target = self; sendClipboard.action = #selector(sendLocalClipboard)
        pullClipboard.target = self; pullClipboard.action = #selector(pullRemoteClipboard)
        sync.target = self; sync.action = #selector(syncWords)
        updateButtons()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        ensureSender()
        window?.center(); showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func ensureSender() {
        guard sender == nil else { return }
        let deviceID = UUID(uuidString: PetLinkWindow.macDeviceID()) ?? UUID()
        let sender = PetLinkSender(deviceID: deviceID, deviceName: Host.current().localizedName ?? "我的 Mac")
        sender.onStatus = { [weak self] in self?.status.stringValue = $0 }
        sender.onReady = { [weak self] in self?.connected = true; self?.updateButtons() }
        sender.onDisconnected = { [weak self] in self?.connected = false; self?.updateButtons() }
        sender.onFailure = { [weak self] in self?.updateButtons() }
        sender.onSaved = { [weak self] name in
            self?.status.stringValue = "对端已保存：\(name)"; self?.updateButtons()
        }
        sender.onClipboard = { [weak self] text in
            guard let self else { return }
            if let text {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                self.status.stringValue = "已接收对端剪贴板文字。"
            } else {
                self.status.stringValue = "文字已发送到对端剪贴板。"
            }
            self.updateButtons()
        }
        sender.onSyncReceived = { tsv, settings in
            if !tsv.isEmpty {
                EncryptedStore.shared.mergeUserModel(tsv: tsv)
                NotificationCenter.default.post(name: .lianaSyncWordFreq, object: EncryptedStore.shared.userModelTsv)
            }
            if !settings.isEmpty {
                _ = SyncStoreHost.applySettings(settings)
                NotificationCenter.default.post(name: .lianaSyncSettings, object: settings)
            }
        }
        self.sender = sender
    }

    private func updateButtons() {
        connect.title = connected ? "断开连接" : "连接对端"
        for button in [sendFile, sendClipboard, pullClipboard, sync] { button.isEnabled = connected }
    }

    @objc private func toggleConnection() {
        ensureSender()
        guard let sender else { return }
        if connected { sender.disconnect(); connected = false; updateButtons(); return }
        let code = peerField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let profile = try? PetLink.Profile.parse(code) else {
            status.stringValue = "配对码无效，请粘贴完整的松萝配对码。"
            return
        }
        sender.connect(profile: profile)
    }
    @objc private func chooseFile() {
        guard let sender, connected else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [UTType.item]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sender.send(url)
    }
    @objc private func sendLocalClipboard() {
        guard let sender, connected else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            status.stringValue = "本机剪贴板没有可发送的文字。"
            return
        }
        sender.clipboard(text: text)
    }
    @objc private func pullRemoteClipboard() {
        guard let sender, connected else { return }
        sender.clipboard(text: nil)
    }
    @objc private func syncWords() {
        guard let sender, connected else { return }
        let source = LianaInputController.syncLocalSource()
        sender.sendSync(userTsv: source.tsv, device: source.device)
    }
}
