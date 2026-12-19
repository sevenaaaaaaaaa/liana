import UIKit

/// 「剪贴」入口的落地面板：真正意义上的剪贴板。
///
/// 以前这个入口只是打开工具面板并跳到「同步」tab——用户点「剪贴」想看的是
/// 剪贴板内容本身，不是跨设备同步。现在：
/// - 顶部预览系统剪贴板当前内容（文本），点「插入」直接进输入框；
/// - 跨设备收发（发到 Mac / 从 Mac 接收）仍是面板内的动作，不再冒充剪贴板本身。
final class ClipboardPanel: UIView {
    var onInsert: ((String) -> Void)?
    var onSendToMac: (() -> Void)?
    var onReceiveFromMac: (() -> Void)?
    var onClose: (() -> Void)?
    /// 翻译剪贴板文字：source → 立即回调本地译文；云端润色（开启时）稍后经
    /// setTranslationResult 增强。VC 侧实现，面板不关心翻译管线。
    var onTranslate: ((String, @escaping (String?) -> Void) -> Void)?
    /// 「翻译这段话」按下后的实际动作（创建按钮后回填，避免闭包自引用）。
    private var onTranslateTap: (() -> Void)?

    private let hasFullAccess: () -> Bool
    private let preview = UILabel()
    private let translationResult = UILabel()
    private var translationCard: UIView?
    private var translateButton: LianaPressButton?
    private var insertTranslationButton: LianaPressButton?
    private var codeButton: LianaPressButton?
    private var detectedCode: String?
    private var cachedText: String = ""
    private var translatedText: String = ""

    init(hasFullAccess: @escaping () -> Bool = { true }) {
        self.hasFullAccess = hasFullAccess
        super.init(frame: .zero)
        backgroundColor = LianaPalette.keyboard

        let title = LianaUI.label("剪贴板", size: 15, weight: .semibold)
        let done = toolbarButton("xmark", label: "返回键盘", id: "clip.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [title, UIView(), done])
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        addSubview(head)

        preview.numberOfLines = 6
        preview.lineBreakMode = .byTruncatingTail
        preview.font = LianaPalette.font(14)
        preview.textColor = LianaPalette.ink
        let previewCard = LianaUI.card([preview], spacing: 4)
        previewCard.translatesAutoresizingMaskIntoConstraints = false

        let codeButton = LianaUI.button("插入验证码", icon: "shield.lefthalf.filled", role: .primary, id: "clip.code") { [weak self] in
            guard let self, let code = self.detectedCode else { return }
            self.onInsert?(code)
        }
        codeButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        codeButton.isHidden = true
        self.codeButton = codeButton

        let insert = LianaUI.button("插入剪贴板内容", icon: "arrow.down.doc", role: .primary, id: "clip.insert") { [weak self] in
            guard let self else { return }
            let text = self.cachedText.isEmpty ? (self.hasFullAccess() ? (UIPasteboard.general.string ?? "") : "") : self.cachedText
            guard !text.isEmpty else { return }
            self.onInsert?(text)
        }
        // 多语言 P1：剪贴板文字 → 翻译（本地立即出，云端润色若开启则异步增强）
        let translateButton = LianaUI.button("翻译这段话", icon: "character.bubble", role: .utility, id: "clip.translate") { [weak self] in
            self?.onTranslateTap?()
        }
        let insertTranslationButton = LianaUI.button("插入译文", icon: "arrow.turn.down.left", role: .primary, id: "clip.insert.translation") { [weak self] in
            guard let self, !self.translatedText.isEmpty else { return }
            self.onInsert?(self.translatedText)
            self.setTranslationResult(nil)
        }
        insertTranslationButton.isHidden = true
        translationResult.numberOfLines = 4
        translationResult.lineBreakMode = .byTruncatingTail
        translationResult.font = LianaPalette.font(14)
        translationResult.textColor = LianaPalette.ink
        let card = LianaUI.card([translationResult], spacing: 4)
        card.isHidden = true
        translationCard = card
        self.translateButton = translateButton
        self.insertTranslationButton = insertTranslationButton
        onTranslateTap = { [weak self, weak translateButton] in
            guard let self, let translateButton, let onTranslate = self.onTranslate else { return }
            let text = self.cachedText.isEmpty ? (self.hasFullAccess() ? (UIPasteboard.general.string ?? "") : "") : self.cachedText
            guard !text.isEmpty else { return }
            translateButton.isEnabled = false
            onTranslate(String(text.prefix(200))) { [weak self, weak translateButton] result in
                translateButton?.isEnabled = true
                self?.setTranslationResult(result)
            }
        }

        let actions = UIStackView(arrangedSubviews: [
            LianaUI.button("发到 Mac", icon: "arrow.up.right", role: .utility, id: "clip.send") { [weak self] in self?.onSendToMac?() },
            LianaUI.button("从 Mac 接收", icon: "arrow.down.left", role: .utility, id: "clip.receive") { [weak self] in self?.onReceiveFromMac?() },
        ])
        actions.spacing = 8
        actions.distribution = .fillEqually
        let note = LianaUI.label("跨设备收发走同一局域网；首次先在 App 配对 Mac。", size: 12, muted: true)

        let stack = LianaUI.vertical([previewCard, codeButton, insert, card, insertTranslationButton, translateButton, actions, note], spacing: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = LianaScrollView()
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        addSubview(scroll)

        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: topAnchor),
            head.heightAnchor.constraint(equalToConstant: 44),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 外观切换只更新色彩，不重复读系统剪贴板（避免 iOS 16+ 反复弹出粘贴权限提示）。
        preview.textColor = cachedText.isEmpty ? LianaPalette.muted : LianaPalette.ink
    }

    /// 每次出现都重读剪贴板：面板外的复制要能看到。
    func refresh() {
        guard hasFullAccess() else {
            cachedText = ""
            detectedCode = nil
            codeButton?.isHidden = true
            preview.text = "需要在「设置 → 通用 → 键盘 → 松萝键盘」允许完全访问，才能读取系统剪贴板。"
            preview.textColor = LianaPalette.muted
            return
        }
        let raw = UIPasteboard.general.string ?? ""
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedText = raw
        if let code = VerificationCodeExtractor.extract(from: raw) {
            detectedCode = code
            codeButton?.setTitle("插入验证码 \(code)", for: .normal)
            codeButton?.isHidden = false
        } else {
            detectedCode = nil
            codeButton?.isHidden = true
        }
        if text.isEmpty {
            preview.text = "剪贴板是空的。在别处复制一段文字，回来点「插入」。"
            preview.textColor = LianaPalette.muted
        } else {
            preview.text = text
            preview.textColor = LianaPalette.ink
        }
    }

    /// 显示/清除译文结果（云端润色异步回来也走这里）。
    func setTranslationResult(_ text: String?) {
        translatedText = text ?? ""
        translationCard?.isHidden = translatedText.isEmpty
        insertTranslationButton?.isHidden = translatedText.isEmpty
        translationResult.text = translatedText
    }

    private func toolbarButton(_ symbol: String, label: String, id: String) -> UIButton {
        let button = LianaPressButton(frame: .zero)
        button.rounded = 10
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 18, weight: .regular), forImageIn: .normal)
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        return button
    }
}
