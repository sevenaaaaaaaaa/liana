import UIKit
import UniformTypeIdentifiers

/// iOS 词库管理中心：
/// - 展示 Rust 内核真实词条统计（`liana_dict_stats_json`）；
/// - 官方内置 6 个领域词包一键开关（随包 `DictPacks/`，无需 App Group 也可同步给键盘热重载）；
/// - 文件选择器导入外部词库（支持搜狗 `.scel`、Rime `.dict.yaml`、`.tsv`、`.txt`、`.ifd`）；
/// - 自定义词库启停、删除与一键同步热重载。
final class DictManagerViewController: UIViewController, UIDocumentPickerDelegate {
    private var snapshot = KeyboardConfigSync.loadHostMirror()
    private let statsLabel = LianaUI.label("正在读取词库统计…", size: 13, muted: true)
    private let statusLabel = LianaUI.label("开启领域词包或导入词库后会自动同步到键盘。", size: 12, muted: true)
    private let customListStack = LianaUI.vertical(spacing: 8)
    private let syncCustomButton = LianaPressButton(frame: .zero)

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "词库管理"
        LianaUI.navigation(self)
        if presentingViewController != nil && navigationController?.viewControllers.first === self {
            navigationItem.rightBarButtonItem = LianaUI.closeItem(id: "host.dict.done") { [weak self] in
                self?.dismiss(animated: true)
            }
        }
        view.backgroundColor = LianaPalette.background

        let stack = LianaUI.scrollStack(in: self, spacing: 16)
        stack.addArrangedSubview(LianaUI.label("词库与领域词包", size: 22, weight: .semibold))
        statusLabel.accessibilityIdentifier = "host.dict.status"
        stack.addArrangedSubview(statusLabel)

        // 1. 词库状态卡
        let statsTitle = LianaUI.label("当前词库状态", size: 15, weight: .semibold)
        statsLabel.accessibilityIdentifier = "host.dict.stats"
        stack.addArrangedSubview(LianaUI.card([statsTitle, statsLabel], spacing: 6))

        // 2. 官方内置领域词包（随包自带，零网络、一键开关）
        let enabledSet = Set(snapshot.enabledDictPacks ?? MobileDictManager.activeOfficialPackIDs())
        var packRows: [UIView] = [
            LianaUI.label("官方领域词包", size: 15, weight: .semibold),
            LianaUI.label("随包内置，打开后键盘立即加载对应专业词汇，不占外部存储。", size: 12, muted: true),
        ]
        for pack in MobileOfficialDictPack.all {
            packRows.append(makeOfficialPackRow(pack, isOn: enabledSet.contains(pack.id)))
        }
        stack.addArrangedSubview(LianaUI.card(packRows, spacing: 10))

        // 3. 导入外部词库（搜狗 .scel / Rime .dict.yaml / .tsv / .txt / .ifd）
        let importButton = LianaUI.button("导入外部词库（.scel / .dict.yaml / .tsv / .ifd）", icon: "square.and.arrow.down", role: .primary, id: "host.dict.import") { [weak self] in
            self?.pickDictFile()
        }
        let formatHint = LianaUI.label("直接由 Rust 内核离线解析搜狗细胞词库（.scel）、Rime 词库（.dict.yaml）、TSV/TXT 或松萝 IFD，导入即生效。", size: 12, muted: true)

        syncCustomButton.surface = .utility
        syncCustomButton.rounded = 12
        syncCustomButton.setTitle("同步已导入词库到键盘", for: .normal)
        syncCustomButton.setImage(UIImage(systemName: "arrow.triangle.2.circlepath"), for: .normal)
        syncCustomButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: -5, bottom: 0, right: 5)
        syncCustomButton.contentEdgeInsets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        syncCustomButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        syncCustomButton.accessibilityIdentifier = "host.dict.syncCustom"
        syncCustomButton.addAction(UIAction { [weak self] _ in self?.syncCustomDictsToKeyboard() }, for: .touchUpInside)

        var customCardViews: [UIView] = [
            LianaUI.label("自定义词库", size: 15, weight: .semibold),
            formatHint,
            importButton,
            customListStack,
        ]
        if !MobileDictManager.hasSharedContainer {
            customCardViews.append(syncCustomButton)
        }
        stack.addArrangedSubview(LianaUI.card(customCardViews, spacing: 10))

        reloadCustomList()
        refreshStatsAsync()
    }

    private func makeOfficialPackRow(_ pack: MobileOfficialDictPack, isOn: Bool) -> UIView {
        let icon = UIImageView(image: UIImage(systemName: pack.symbol))
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        icon.tintColor = LianaPalette.primary
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let title = LianaUI.label(pack.title, size: 15, weight: .medium)
        let sub = LianaUI.label(pack.subtitle, size: 12, muted: true)
        let labels = LianaUI.vertical([title, sub], spacing: 2)

        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.onTintColor = LianaPalette.primary
        toggle.accessibilityIdentifier = "host.dict.pack.\(pack.id)"
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle else { return }
            self.setOfficialPack(pack.id, enabled: toggle.isOn)
        }, for: .valueChanged)

        let row = UIStackView(arrangedSubviews: [icon, labels, toggle])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        return row
    }

    private func setOfficialPack(_ id: String, enabled: Bool) {
        var current = Set(snapshot.enabledDictPacks ?? MobileDictManager.activeOfficialPackIDs())
        if enabled { current.insert(id) } else { current.remove(id) }
        let ordered = MobileOfficialDictPack.all.map(\.id).filter { current.contains($0) }
        snapshot.enabledDictPacks = ordered
        _ = MobileDictManager.syncOfficialPacks(ordered, bundle: .main)
        publishDictChange(note: enabled ? "已开启领域词包，切回键盘自动热重载。" : "已停用领域词包，切回键盘自动生效。")
        refreshStatsAsync()
    }

    private func pickDictFile() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        statusLabel.text = "正在解析「\(url.lastPathComponent)」…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MobileDictManager.importDictFile(from: url)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let info):
                    self.reloadCustomList()
                    self.publishDictChange(
                        includeCustomTransfer: true,
                        note: "已导入「\(info.displayName)」（\(info.entryCount) 条词），切回键盘即刻生效。"
                    )
                    self.refreshStatsAsync()
                case .failure(let error):
                    self.statusLabel.text = error.localizedDescription
                }
            }
        }
    }

    private func reloadCustomList() {
        customListStack.arrangedSubviews.forEach {
            customListStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let items = MobileDictManager.listCustomDicts()
        syncCustomButton.isHidden = items.isEmpty
        if items.isEmpty {
            customListStack.addArrangedSubview(LianaUI.label("还没有导入自定义词库。支持搜狗细胞词库（.scel）、Rime 词库或 TSV/TXT。", size: 12, muted: true))
            return
        }
        for item in items {
            let nameLabel = LianaUI.label(item.displayName, size: 14, weight: .medium)
            let sizeText = ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file)
            let meta = LianaUI.label("\(item.formatLabel) · \(sizeText)\(item.enabled ? "" : " · 已停用")", size: 12, muted: true)
            let labels = LianaUI.vertical([nameLabel, meta], spacing: 2)

            let toggle = UISwitch()
            toggle.isOn = item.enabled
            toggle.onTintColor = LianaPalette.primary
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                _ = MobileDictManager.setCustomDictEnabled(filename: item.filename, enabled: toggle.isOn)
                self.reloadCustomList()
                self.publishDictChange(includeCustomTransfer: true, note: toggle.isOn ? "已启用「\(item.displayName)」。" : "已停用「\(item.displayName)」。")
                self.refreshStatsAsync()
            }, for: .valueChanged)

            let deleteBtn = LianaPressButton(frame: .zero)
            deleteBtn.surface = .plain
            deleteBtn.setImage(UIImage(systemName: "trash"), for: .normal)
            deleteBtn.tintColor = LianaPalette.muted
            deleteBtn.widthAnchor.constraint(equalToConstant: 32).isActive = true
            deleteBtn.heightAnchor.constraint(equalToConstant: 32).isActive = true
            deleteBtn.accessibilityLabel = "删除 \(item.displayName)"
            deleteBtn.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                _ = MobileDictManager.deleteCustomDict(filename: item.filename)
                self.reloadCustomList()
                self.publishDictChange(includeCustomTransfer: true, note: "已删除「\(item.displayName)」。")
                self.refreshStatsAsync()
            }, for: .touchUpInside)

            let row = UIStackView(arrangedSubviews: [labels, toggle, deleteBtn])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 8
            let wrapper = UIView()
            wrapper.backgroundColor = LianaPalette.soft
            wrapper.layer.cornerRadius = 12
            wrapper.layer.cornerCurve = .continuous
            row.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
                row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -10),
                row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
                row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -10),
            ])
            customListStack.addArrangedSubview(wrapper)
        }
    }

    private func syncCustomDictsToKeyboard() {
        publishDictChange(includeCustomTransfer: true, note: "自定义词库已准备同步：切回任意输入框唤起松萝键盘即可自动载入。")
    }

    private func publishDictChange(includeCustomTransfer: Bool = false, note: String) {
        snapshot.dictRevision = (snapshot.dictRevision ?? 0) + 1
        snapshot.updatedAt = Date().timeIntervalSinceReferenceDate
        if includeCustomTransfer, !MobileDictManager.hasSharedContainer,
           let payload = MobileDictManager.buildCustomDictTransferData() {
            UIPasteboard.general.setItems(
                [[MobileDictManager.customDictPasteboardType: payload]],
                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]
            )
        }
        KeyboardConfigSync.saveHostMirror(snapshot)
        _ = KeyboardConfigSync.publish(snapshot)
        statusLabel.text = note
    }

    private func refreshStatsAsync() {
        DispatchQueue.global(qos: .userInitiated).async {
            let stats = MobileDictManager.queryStats(bundle: .main)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let stats else {
                    self.statsLabel.text = "基础词库已就绪（层叠词库会在键盘中自动生效）"
                    return
                }
                let lmPart = stats.hasLm ? " · 搭配模型 \(Self.formatCount(stats.lmEntries)) 条" : ""
                self.statsLabel.text = "共 \(Self.formatCount(stats.entries)) 词条 · \(Self.formatCount(stats.keys)) 音节键\(lmPart)"
            }
        }
    }

    private static func formatCount(_ count: Int) -> String {
        if count >= 10_000 {
            return String(format: "%.1f 万", Double(count) / 10_000.0)
        }
        return "\(count)"
    }
}
