import Foundation

/// 九键（九宫格）布局形态。
/// - sidebar：中间标准 3x3，左右窄列放符号与功能键（默认，拇指移动距离更短）。
/// - classic：中间 3x3，每行右侧一个附加键（⌫/清空/工具）。
enum NineKeyLayout: String, Codable, CaseIterable {
    case sidebar
    case classic

    var title: String {
        switch self {
        case .sidebar: return "九键 · 侧栏"
        case .classic: return "九键 · 经典"
        }
    }
}

/// 符号页的三行字符：用户自己配，不再写死。
enum KeyboardSymbols {
    static let defaultRows = ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"]
    /// 一行最多放几个：框宽固定，超出的按顺序截掉。
    static let maxPerRow = 10
    static let rowCount = 3

    /// 去空白、去重字符、按行截断；行数不足补空行，全空时退回默认。
    static func sanitize(_ rows: [String]) -> [String] {
        var out: [String] = []
        for row in rows.prefix(rowCount) {
            var seen = Set<Character>()
            let kept = row.filter { !$0.isWhitespace && seen.insert($0).inserted }
            out.append(String(kept.prefix(maxPerRow)))
        }
        while out.count < rowCount { out.append("") }
        return out.contains(where: { !$0.isEmpty }) ? out : defaultRows
    }
}

/// 可固定到 L1 顶栏的快捷入口：遵循「前端只放互动立即可见或直接输出的高频入口」，
/// 复杂配置与管理统一收口到宿主 App 设置中心。
enum ToolbarEntryID: String, Codable, CaseIterable, Equatable {
    case emoji
    case clipboard
    case voice
    case phrases
    case translate
    case skin
    case layoutSwitch
    case handwriting
    case traditional
    case oneHanded
    case haptics
    case sound
    // 以下为向后兼容旧配置保留的 rawValue，不再作为前端主推项展示
    case fileTransfer
    case commands
    case settings

    static let maxPinned = 6
    static let defaultPinned: [ToolbarEntryID] = [.emoji, .clipboard, .voice, .phrases]

    /// 前端与宿主顶栏配置器面向用户展示的精选入口（全员均为立即可见或直接输出动作）。
    static let frontendEntries: [ToolbarEntryID] = [
        .voice, .translate, .skin, .layoutSwitch,
        .emoji, .clipboard, .phrases, .handwriting,
        .haptics, .sound, .traditional, .oneHanded,
    ]

    var symbol: String {
        switch self {
        case .emoji: return "face.smiling"
        case .clipboard: return "doc.on.clipboard"
        case .voice: return "waveform"
        case .phrases: return "text.quote"
        case .translate: return "character.bubble"
        case .skin: return "paintpalette"
        case .fileTransfer: return "tray.and.arrow.down"
        case .handwriting: return "pencil.and.scribble"
        case .layoutSwitch: return "square.grid.3x3"
        case .traditional: return "character"
        case .oneHanded: return "hand.raised"
        case .haptics: return "iphone.radiowaves.left.and.right"
        case .sound: return "speaker.wave.2"
        case .commands: return "square.grid.2x2"
        case .settings: return "slider.horizontal.3"
        }
    }

    var title: String {
        switch self {
        case .emoji: return "表情"
        case .clipboard: return "剪贴板"
        case .voice: return "语音"
        case .phrases: return "常用语"
        case .translate: return "翻译"
        case .skin: return "换皮肤"
        case .fileTransfer: return "隔空传"
        case .handwriting: return "手写"
        case .layoutSwitch: return "布局"
        case .traditional: return "简繁"
        case .oneHanded: return "单手"
        case .haptics: return "触感"
        case .sound: return "按键音"
        case .commands: return "命令台"
        case .settings: return "设置"
        }
    }

    var accessibilityID: String {
        switch self {
        case .emoji: return "faces.open"
        case .clipboard: return "clip.open"
        case .voice: return "devices.open"
        case .phrases: return "phrases.open"
        case .translate: return "translate.toggle"
        case .skin: return "skin.open"
        case .fileTransfer: return "file.open"
        case .handwriting: return "handwriting.open"
        case .layoutSwitch: return "method.open"
        case .traditional: return "traditional.toggle"
        case .oneHanded: return "onehanded.toggle"
        case .haptics: return "haptics.toggle"
        case .sound: return "sound.toggle"
        case .commands: return "tools.open"
        case .settings: return "layout.settings"
        }
    }

    static func sanitize(_ items: [ToolbarEntryID]) -> [ToolbarEntryID] {
        var seen = Set<ToolbarEntryID>()
        var out: [ToolbarEntryID] = []
        for item in items where seen.insert(item).inserted {
            out.append(item)
            if out.count >= maxPinned { break }
        }
        return out
    }
}

/// 纯逻辑：顶栏快捷入口增删改序状态机（零 UIKit 依赖，可独立单测）。
struct ToolbarOrderEditor: Equatable {
    private(set) var pinned: [ToolbarEntryID]

    init(pinned: [ToolbarEntryID] = ToolbarEntryID.defaultPinned) {
        self.pinned = ToolbarEntryID.sanitize(pinned)
    }

    var available: [ToolbarEntryID] {
        let set = Set(pinned)
        return ToolbarEntryID.frontendEntries.filter { !set.contains($0) }
    }

    @discardableResult
    mutating func add(_ item: ToolbarEntryID) -> Bool {
        guard !pinned.contains(item), pinned.count < ToolbarEntryID.maxPinned else { return false }
        pinned.append(item)
        return true
    }

    @discardableResult
    mutating func remove(_ item: ToolbarEntryID) -> Bool {
        guard let idx = pinned.firstIndex(of: item) else { return false }
        pinned.remove(at: idx)
        return true
    }

    @discardableResult
    mutating func move(from source: Int, to destination: Int) -> Bool {
        guard pinned.indices.contains(source), pinned.indices.contains(destination), source != destination else {
            return false
        }
        let item = pinned.remove(at: source)
        pinned.insert(item, at: destination)
        return true
    }

    mutating func resetDefault() {
        pinned = ToolbarEntryID.defaultPinned
    }
}

/// Values stay in the keyboard's own sandbox; ordinary typing needs no shared group.
struct KeyboardPreferences: Codable, Equatable {
    var keyHeight: Double = 46
    var width: Double = 1
    var alignment: Double = 0.5
    var candidateFont: Double = 18
    var bottomPadding: Double = 0
    var entryPosition: Double = 1
    /// 九键布局形态。旧版本保存的数据里没有这个字段，解码时回落为新默认（侧栏）。
    var nineKeyLayout: NineKeyLayout = .sidebar
    /// 九键数字键 / 回车键的长按滑动手势前置时长（秒）。删除键的清空手势固定 3 秒。
    var gestureHold: Double = KeyboardGestureDefaults.hold
    /// 符号页的三行字符。旧版本没有这个字段，解码时回到默认三行。
    var symbolRows: [String] = KeyboardSymbols.defaultRows
    /// 输入框内联拼音（UITextDocumentProxy.setMarkedText）。
    /// 关闭后降级为键盘顶栏左侧紧凑拼音胶囊，兼容不支持 markedText 的游戏/自定义输入框。
    var inlineMarkedText: Bool = true
    /// L1 顶栏固定快捷入口（0–6 个，可自由增删和调整顺序）。
    var toolbarEntries: [ToolbarEntryID] = ToolbarEntryID.defaultPinned
    /// 选词上屏后在顶栏展示离线多源链式联想词（点击即上屏并继续联想）。
    var predictionsEnabled: Bool = true
    /// 启用的官方领域词包 ID（对应随包打包的 DictPacks/<id>.tsv）。
    var enabledDictPacks: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case keyHeight, width, alignment, candidateFont, bottomPadding, entryPosition, nineKeyLayout, gestureHold, symbolRows, inlineMarkedText, toolbarEntries, predictionsEnabled, enabledDictPacks
    }

    // 手写 init(from:)：新增字段只做 decodeIfPresent，旧快照仍能恢复其余手感设置。
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        keyHeight = try values.decodeIfPresent(Double.self, forKey: .keyHeight) ?? 46
        width = try values.decodeIfPresent(Double.self, forKey: .width) ?? 1
        alignment = try values.decodeIfPresent(Double.self, forKey: .alignment) ?? 0.5
        candidateFont = try values.decodeIfPresent(Double.self, forKey: .candidateFont) ?? 18
        bottomPadding = try values.decodeIfPresent(Double.self, forKey: .bottomPadding) ?? 0
        entryPosition = try values.decodeIfPresent(Double.self, forKey: .entryPosition) ?? 1
        nineKeyLayout = try values.decodeIfPresent(NineKeyLayout.self, forKey: .nineKeyLayout) ?? .sidebar
        gestureHold = try values.decodeIfPresent(Double.self, forKey: .gestureHold) ?? KeyboardGestureDefaults.hold
        symbolRows = KeyboardSymbols.sanitize(try values.decodeIfPresent([String].self, forKey: .symbolRows) ?? KeyboardSymbols.defaultRows)
        inlineMarkedText = try values.decodeIfPresent(Bool.self, forKey: .inlineMarkedText) ?? true
        toolbarEntries = ToolbarEntryID.sanitize(try values.decodeIfPresent([ToolbarEntryID].self, forKey: .toolbarEntries) ?? ToolbarEntryID.defaultPinned)
        predictionsEnabled = try values.decodeIfPresent(Bool.self, forKey: .predictionsEnabled) ?? true
        enabledDictPacks = try values.decodeIfPresent([String].self, forKey: .enabledDictPacks) ?? []
    }

    mutating func normalize() {
        keyHeight = Self.clamp(keyHeight, 44...64, fallback: 46)
        width = Self.clamp(width, 0.78...1, fallback: 1)
        alignment = Self.clamp(alignment, 0...1, fallback: 0.5)
        candidateFont = Self.clamp(candidateFont, 14...24, fallback: 18)
        bottomPadding = Self.clamp(bottomPadding, 0...24, fallback: 0)
        entryPosition = Self.clamp(entryPosition, 0...1, fallback: 1)
        gestureHold = Self.clamp(gestureHold, 0.5...2, fallback: KeyboardGestureDefaults.hold)
        symbolRows = KeyboardSymbols.sanitize(symbolRows)
        toolbarEntries = ToolbarEntryID.sanitize(toolbarEntries)
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    func contentWidth(in available: CGFloat) -> CGFloat {
        min(available, max(320, available * CGFloat(width)))
    }

    static func load(from defaults: UserDefaults = .standard) -> KeyboardPreferences {
        guard let data = defaults.data(forKey: "keyboard.layout.v1"),
              var value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        value.normalize()
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        var value = self
        value.normalize()
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "keyboard.layout.v1") }
    }
}
