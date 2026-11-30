import UIKit
import LocalAuthentication
import UniformTypeIdentifiers

/// 本地密码库（宿主 App）：导入 Bitwarden / 1Password / KeePass 导出文件，
/// 主密码 PBKDF2 + AES-GCM 加密落盘；Face ID / 主密码解锁后生成 120 秒授权，
/// 经系统剪贴板「复制授权给键盘」。密码永不进 UserDefaults、不写系统剪贴板明文。
final class PasswordVaultViewController: UIViewController {
    private let statusLabel = UILabel()
    private let passphraseField = UITextField()
    private let entriesLabel = UILabel()
    private var importedEntries: [VaultEntry] = []
    private var importedTitle = ""
    private var entries: [VaultEntry] = []
    private var unlocked = false
    private var vaultExists: Bool {
        FileManager.default.fileExists(atPath: Self.vaultURL.path)
    }

    private static var vaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Liana", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("vault.enc")
    }

    private lazy var importButton: UIButton = LianaUI.button("导入密码库导出文件", icon: "square.and.arrow.down", role: .utility, id: "vault.import") { [weak self] in self?.pickDocument() }
    private lazy var unlockButton: UIButton = LianaUI.button("设置主密码", icon: "faceid", role: .primary, id: "vault.unlock") { [weak self] in self?.unlock() }
    private lazy var grantButton: UIButton = LianaUI.button("把密码授权给键盘（120 秒）", icon: "key.radiowaves.forward", role: .primary, id: "vault.grant.copy") { [weak self] in self?.copyGrant() }

    init() {
        super.init(nibName: nil, bundle: nil)
        title = "密码库"
        LianaUI.navigation(self)
        navigationItem.rightBarButtonItem = LianaUI.closeItem(id: "vault.done") { [weak self] in self?.dismiss(animated: true) }

        let stack = LianaUI.scrollStack(in: self, spacing: 16)
        stack.addArrangedSubview(LianaUI.label("本地密码库（兼容 Bitwarden / 1Password / KeePass 导出）", size: 20, weight: .semibold))
        stack.addArrangedSubview(LianaUI.label("密码库只存在这台设备的沙盒里，主密码派生密钥加密落盘；不联网、不进 iCloud、不上传任何数据。", size: 13, muted: true))
        stack.addArrangedSubview(importButton)

        passphraseField.placeholder = "主密码（解锁密码库与授权键盘）"
        passphraseField.isSecureTextEntry = true
        passphraseField.font = LianaPalette.font(15)
        passphraseField.backgroundColor = LianaPalette.soft
        passphraseField.textColor = LianaPalette.ink
        passphraseField.layer.cornerRadius = 10
        passphraseField.heightAnchor.constraint(equalToConstant: 42).isActive = true
        stack.addArrangedSubview(passphraseField)
        stack.addArrangedSubview(unlockButton)
        stack.addArrangedSubview(grantButton)
        stack.addArrangedSubview(entriesLabel)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(LianaUI.label("授权以 120 秒时窗发放：期间在键盘工具面板点「密码」搜索并填入；超时自动锁定，需要重新解锁。", size: 12, muted: true))

        entriesLabel.font = LianaPalette.font(13)
        entriesLabel.textColor = LianaPalette.muted
        entriesLabel.numberOfLines = 0

        statusLabel.font = LianaPalette.font(13)
        statusLabel.textColor = LianaPalette.muted
        statusLabel.numberOfLines = 0

        refreshLockedState()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func pickDocument() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data, UTType.commaSeparatedText, UTType.json], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func setStatus(_ text: String) {
        statusLabel.text = text
        statusLabel.textColor = LianaPalette.muted
    }

    private func unlock() {
        let passphrase = passphraseField.text ?? ""
        guard !passphrase.isEmpty else { setStatus("请输入主密码。"); return }
        let authContext = LAContext()
        var authError: NSError?
        let reason = vaultExists ? "解锁密码库并授权键盘 120 秒" : "设置主密码并加密保存密码库"
        if authContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) {
            authContext.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { [weak self] success, _ in
                DispatchQueue.main.async { self?.finishUnlock(passphrase: passphrase) }
            }
            return
        }
        finishUnlock(passphrase: passphrase)
    }

    private func finishUnlock(passphrase: String) {
        do {
            if vaultExists {
                let data = try Data(contentsOf: Self.vaultURL)
                entries = try VaultCrypto.open(data, passphrase: passphrase)
            } else {
                guard !importedEntries.isEmpty else { setStatus("请先导入密码库导出文件。"); return }
                entries = importedEntries
                let sealed = try VaultCrypto.seal(entries, passphrase: passphrase)
                try sealed.write(to: Self.vaultURL)
            }
            unlocked = true
            grantButton.isHidden = false
            unlockButton.setTitle("已解锁（重新授权）", for: .normal)
            setStatus("已解锁 \(entries.count) 条账号。点「把密码授权给键盘」，在 120 秒内到键盘工具面板使用。")
        } catch let error as VaultError {
            setStatus(error.localizedDescription)
        } catch {
            setStatus(error.localizedDescription)
        }
    }

    private func copyGrant() {
        guard unlocked, !entries.isEmpty else { setStatus("请先解锁密码库。"); return }
        let envelope = VaultGrantEnvelope(entries: entries)
        do {
            try VaultGrantBox.copyGrant(envelope)
            setStatus("已复制授权到剪贴板：请打开松萝键盘 → 工具 → 同步 → 「密码」，在 120 秒内点「拉取授权」。")
        } catch {
            setStatus("授权复制失败：\(error.localizedDescription)")
        }
    }

    private func refreshLockedState() {
        let exists = vaultExists
        unlockButton.setTitle(exists ? "解锁密码库" : "设置主密码", for: .normal)
        grantButton.isHidden = true
    }
}

extension PasswordVaultViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        do {
            let data = try Data(contentsOf: url)
            importedEntries = try VaultImporter.parse(data)
            importedTitle = url.lastPathComponent
            entries = importedEntries
            unlockButton.setTitle(vaultExists ? "解锁并合并导入" : "设置主密码并保存", for: .normal)
            entriesLabel.text = "已解析 \(importedEntries.count) 条账号（\(importedTitle)）。设置主密码即可加密保存并授权键盘。"
            setStatus("导入成功。主密码用于加密保存与解锁，不会上传。")
        } catch {
            setStatus(error.localizedDescription)
        }
    }

    func documentPickerWasCancelled() {}
}
