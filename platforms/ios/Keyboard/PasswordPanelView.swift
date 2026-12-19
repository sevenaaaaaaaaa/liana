import UIKit

/// 键盘侧密码面板：搜索已授权的密码条目，点按插入用户名或密码。
/// 安全模型：授权由宿主 App（Face ID / 主密码解锁后）经本地剪贴板载荷发放，
/// 120 秒时窗到期后面板自动回到锁定态；密码插入只走 textDocumentProxy，
/// 不写系统剪贴板、不入学习模型。
final class PasswordPanelView: UIView {
    var onInsert: ((String) -> Void)?
    var onPullGrant: (() -> Void)?
    var onClose: (() -> Void)?

    private(set) var grant: VaultGrant?
    private let searchField = UITextField()
    private let statusLabel = UILabel()
    private let lockButton = LianaPressButton(frame: .zero)
    private var results: [VaultEntry] = []
    private var query = ""
    private var expiryTimer: Timer?

    init() {
        super.init(frame: .zero)
        backgroundColor = LianaPalette.keyboard

        let head = UIStackView(arrangedSubviews: [
            LianaUI.label("密码", size: 15, weight: .semibold),
            UIView(),
        ])
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        let done = toolbarButton("xmark", label: "返回键盘", id: "vault.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        head.addArrangedSubview(done)
        addSubview(head)

        searchField.placeholder = "搜索域名 / 标题 / 用户名"
        searchField.font = LianaPalette.font(14)
        searchField.backgroundColor = LianaPalette.soft
        searchField.textColor = LianaPalette.ink
        searchField.layer.cornerRadius = 10
        searchField.textContentType = .none
        searchField.autocorrectionType = .no
        searchField.clearButtonMode = .whileEditing
        searchField.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        searchField.heightAnchor.constraint(equalToConstant: 38).isActive = true

        lockButton.surface = .primary
        lockButton.rounded = 10
        lockButton.setTitle("从宿主 App 拉取密码授权", for: .normal)
        lockButton.titleLabel?.font = LianaPalette.font(13, weight: .medium)
        lockButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        lockButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            switch VaultGrantBox.readGrant() {
            case .success(let grant):
                guard !grant.entries.isEmpty else {
                    self.statusLabel.text = "剪贴板里没有密码授权：先在松萝 App 解锁密码库并点「把密码授权给键盘」。"
                    return
                }
                self.setGrant(grant)
            case .failure(let error):
                self.statusLabel.text = error.localizedDescription
            }
        }, for: .touchUpInside)

        statusLabel.font = LianaPalette.font(12)
        statusLabel.textColor = LianaPalette.muted
        statusLabel.numberOfLines = 2

        let scroll = LianaScrollView()
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let content = UIStackView(arrangedSubviews: [searchField, statusLabel, lockButton])
        content.axis = .vertical
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        self.contentStack = content
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: topAnchor),
            head.heightAnchor.constraint(equalToConstant: 44),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])
        renderLocked()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        expiryTimer?.invalidate()
        grant = nil
    }

    private var contentStack: UIStackView?

    /// 宿主推送新授权（经剪贴板本地载荷），刷新面板。
    func setGrant(_ newGrant: VaultGrant) {
        grant = newGrant
        query = searchField.text ?? ""
        expiryTimer?.invalidate()
        let remaining = max(1, newGrant.remainingSeconds())
        expiryTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(remaining + 1), repeats: false) { [weak self] _ in
            self?.renderLocked()
        }
        render()
    }

    @objc private func searchChanged() {
        query = searchField.text ?? ""
        render()
    }

    private func renderLocked() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        grant = nil
        results = []
        contentStack?.arrangedSubviews.dropFirst(3).forEach { $0.removeFromSuperview() }
        statusLabel.text = "锁定中：先在松萝 App 用 Face ID / 主密码解锁密码库，再点上方按钮拉取授权（120 秒内有效）。"
    }

    private func render() {
        let valid = grant?.isValid(now: Date().timeIntervalSince1970) ?? false
        guard valid, let grant else {
            renderLocked()
            return
        }
        let remaining = grant.remainingSeconds()
        results = VaultSearch.filter(grant.entries, query: query, limit: 12)
        statusLabel.text = "已授权：\(grant.entries.count) 条 · 剩余 \(remaining)s（超时自动锁定）"
        contentStack?.arrangedSubviews.dropFirst(3).forEach { $0.removeFromSuperview() }
        if results.isEmpty {
            let empty = LianaUI.label("没有匹配的条目。", size: 13, muted: true)
            contentStack?.addArrangedSubview(empty)
            return
        }
        for entry in results {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            let userButton = LianaPressButton(frame: .zero)
            userButton.surface = .utility
            userButton.rounded = 9
            userButton.setTitle(entry.username.isEmpty ? "用户名" : entry.username, for: .normal)
            userButton.titleLabel?.font = LianaPalette.font(12)
            userButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
            userButton.addAction(UIAction { [weak self] _ in
                guard let self, self.grant?.isValid(now: Date().timeIntervalSince1970) == true else { return }
                self.onInsert?(entry.username)
                self.announceInserted("用户名")
            }, for: .touchUpInside)
            let passButton = LianaPressButton(frame: .zero)
            passButton.surface = .primary
            passButton.rounded = 9
            passButton.setTitle("密码", for: .normal)
            passButton.titleLabel?.font = LianaPalette.font(12, weight: .medium)
            passButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
            passButton.addAction(UIAction { [weak self] _ in
                guard let self, self.grant?.isValid(now: Date().timeIntervalSince1970) == true else { return }
                self.onInsert?(entry.password)
                self.announceInserted("密码")
            }, for: .touchUpInside)
            let label = LianaUI.label("\(entry.title) · \(entry.domain)", size: 12, muted: true)
            label.lineBreakMode = .byTruncatingMiddle
            row.addArrangedSubview(userButton)
            row.addArrangedSubview(passButton)
            let wrap = UIStackView(arrangedSubviews: [row, label])
            wrap.axis = .vertical
            wrap.spacing = 2
            wrap.translatesAutoresizingMaskIntoConstraints = false
            let cell = UIView()
            cell.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(wrap)
            NSLayoutConstraint.activate([
                wrap.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                wrap.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                wrap.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
                wrap.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
            ])
            contentStack?.addArrangedSubview(cell)
        }
    }

    private func announceInserted(_ what: String) {
        UIAccessibility.post(notification: .announcement, argument: "已插入\(what)")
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
