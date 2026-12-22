import XCTest
import UIKit

private final class MemoryDocument: NSObject, UITextDocumentProxy {
    var text = ""
    var markedText: String?
    var unmarkCount = 0
    var events: [String] = []
    var hasText: Bool { !text.isEmpty }
    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { "" }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier = UUID()
    var keyboardAppearance: UIKeyboardAppearance = .default
    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default
    var isSecureTextEntry: Bool = false
    var deletes = 0
    func insertText(_ value: String) { markedText = nil; text += value; events.append("insert:" + value) }
    func deleteBackward() { deletes += 1; if !text.isEmpty { text.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) { events.append("cursor:\(offset)") }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) { self.markedText = markedText; events.append("marked:" + markedText) }
    func unmarkText() { markedText = nil; unmarkCount += 1; events.append("unmark") }
}

private final class FixtureKeyboard: KeyboardViewController {
    let document = MemoryDocument()
    var simulatedNeedsGlobe = false
    override var textDocumentProxy: UITextDocumentProxy { document }
    override var needsInputModeSwitchKey: Bool { simulatedNeedsGlobe }
}

private final class SimulatedPan: UIPanGestureRecognizer {
    var phase: UIGestureRecognizer.State = .began
    var delta = CGPoint.zero
    override var state: UIGestureRecognizer.State { get { phase } set { phase = newValue } }
    override func translation(in view: UIView?) -> CGPoint { delta }
}

@MainActor
final class KeyboardBehaviorTests: XCTestCase {
    private var savedPreferences: Data?
    private var savedAppearance: Any?
    private var savedMethod: Any?
    private var savedDraft: Any?
    private var savedPhrases: Any?
    override func setUp() {
        super.setUp()
        savedDraft=UserDefaults.standard.object(forKey:MobileToolsViewController.draftKey)
        UserDefaults.standard.removeObject(forKey:MobileToolsViewController.draftKey)
        savedMethod = UserDefaults.standard.object(forKey: "keyboard.method")
        UserDefaults.standard.removeObject(forKey: "keyboard.method")
        savedPreferences = UserDefaults.standard.data(forKey: "keyboard.layout.v1")
        savedPhrases = UserDefaults.standard.object(forKey: MobilePhrases.key)
        UserDefaults.standard.removeObject(forKey: MobilePhrases.key)
        savedAppearance = UserDefaults.standard.object(forKey: "keyboard.appearance")
        UserDefaults.standard.set(0, forKey: "keyboard.appearance")
        KeyboardPreferences().save()
        // 截图与断言都按最终状态：测试里关闭 UIView 动画，避免面板 reveal 拍到半透明。
        UIView.setAnimationsEnabled(false)
    }
    override func tearDown() {
        UserDefaults.standard.set(savedPreferences, forKey: "keyboard.layout.v1")
        UserDefaults.standard.set(savedPhrases, forKey: MobilePhrases.key)
        UserDefaults.standard.set(savedAppearance, forKey: "keyboard.appearance")
        UserDefaults.standard.set(savedMethod, forKey: "keyboard.method")
        UserDefaults.standard.set(savedDraft,forKey:MobileToolsViewController.draftKey)
        UIView.setAnimationsEnabled(true)
        super.tearDown()
    }
    private func fixture() -> FixtureKeyboard {
        let keyboard = FixtureKeyboard()
        keyboard.loadViewIfNeeded()
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 375, height: 301)
        keyboard.view.setNeedsLayout()
        keyboard.view.layoutIfNeeded()
        drain(keyboard)
        return keyboard
    }

    private func allViews(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(allViews) }
    private func button(_ id: String, _ keyboard: FixtureKeyboard, file: StaticString = #filePath, line: UInt = #line) throws -> UIButton {
        try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == id || $0.title(for: .normal) == id }, "Missing button: \(id)", file: file, line: line)
    }
    private func tap(_ id: String, _ keyboard: FixtureKeyboard) throws {
        let target = try button(id, keyboard)
        UIView.performWithoutAnimation { target.sendActions(for: .touchUpInside) }
        drain(keyboard)
    }
    private func drain(_ keyboard: FixtureKeyboard) {
        let idle = expectation(description: "decode queue idle")
        keyboard.whenInputIdle { idle.fulfill() }
        wait(for: [idle], timeout: 15)
    }
    private func typePinyin(_ value: String, _ keyboard: FixtureKeyboard) throws {
        for character in value { try tap("key." + String(character), keyboard) }
    }

    /// 让短过渡（面板 reveal）走完再截图。
    private func settle(_ seconds: TimeInterval = 0.25) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func attachScreenshot(_ name: String, _ keyboard: FixtureKeyboard) {
        keyboard.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: keyboard.view.bounds).image { context in keyboard.view.layer.render(in: context.cgContext) }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCandidateSelectionAndComposition() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        let composition = allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "composition" }
        XCTAssertEqual(composition?.text, "ni hao")
        keyboard.view.layoutIfNeeded()
        let firstCandidate = try button("candidate.0", keyboard)
        XCTAssertGreaterThanOrEqual(firstCandidate.bounds.height, 44)
        XCTAssertGreaterThanOrEqual(firstCandidate.bounds.width, firstCandidate.intrinsicContentSize.width)
        XCTAssertNotNil(try button("key.⏎", keyboard).image(for: .normal))
        let image = UIGraphicsImageRenderer(bounds: keyboard.view.bounds).image { context in
            keyboard.view.layer.render(in: context.cgContext)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "iPhone-keyboard-candidates"
        attachment.lifetime = .keepAlways
        add(attachment)
        try tap("candidate.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
    }

    func testPunctuationCommitsChineseBeforeComma() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        try tap("key.，", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好，")
    }

    func testModeSwitchKeepsPendingComposition() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        try tap("key.中", keyboard)
        try tap("key.a", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好a")
    }

    func testNumberSymbolShiftAndGlobe() throws {
        let keyboard = fixture()
        try tap("key.123", keyboard)
        try tap("key.1", keyboard)
        try tap("key.2", keyboard)
        try tap("key.#+=", keyboard)
        try tap("key.€", keyboard)
        try tap("key.ABC", keyboard)
        try tap("key.⇧", keyboard)
        try tap("key.A", keyboard)
        XCTAssertEqual(keyboard.document.text, "12€A")
        // 全面屏默认 needsInputModeSwitchKey == false：不重复显示冗余地球键
        XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.🌐" })
        // 仅在系统要求地球键时展示
        keyboard.simulatedNeedsGlobe = true
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        XCTAssertNotNil(try button("key.🌐", keyboard).image(for: .normal))
    }

    func testBackspaceAndCancelDoNotDeleteCommittedText() throws {
        let keyboard = fixture()
        keyboard.document.text = "保留"
        try typePinyin("nihao", keyboard)
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "保留")
        try tap("composition.clear", keyboard)
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "保")
    }

    func testResizeKeepsComposition() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        keyboard.view.frame.size.width = 430
        keyboard.view.setNeedsLayout()
        keyboard.view.layoutIfNeeded()
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
    }

    func testAdjustmentPreservesCompositionAndReset() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        try tap("layout.settings", keyboard)
        let slider = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISlider }.first { $0.accessibilityIdentifier == "layout.height" })
        slider.value = 60
        slider.sendActions(for: .valueChanged)
        keyboard.view.layoutIfNeeded()
        XCTAssertEqual(try button("key.q", keyboard).bounds.height, 60, accuracy: 0.1)
        attachScreenshot("iPhone-layout-adjustments", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        try tap("layout.reset", keyboard)
        keyboard.view.layoutIfNeeded()
        XCTAssertEqual(try button("key.q", keyboard).bounds.height, 46, accuracy: 0.1)
        try tap("layout.settings", keyboard)
        try tap("candidate.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
    }

    func testOptionalBluetoothIsGatedWithoutFullAccess() throws {
        let keyboard = fixture()
        try tap("devices.open", keyboard)
        try tap("devices.scan", keyboard)
        let status = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "devices.status" })
        XCTAssertTrue(status.text?.contains("允许完全访问") == true)
        attachScreenshot("iPhone-bluetooth-entry", keyboard)
        try tap("devices.open", keyboard)
        try typePinyin("nihao", keyboard)
        try tap("candidate.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
    }

    func testBLEPreviewRequiresExplicitInsertAndKeepsComposition() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        try tap("devices.open", keyboard)
        let panel = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? BluetoothDevicePanel }.first)
        panel.receive(.partial("code"))
        XCTAssertEqual(keyboard.document.text, "")
        XCTAssertFalse(try button("devices.insert", keyboard).isEnabled)
        panel.receive(.final("code"))
        XCTAssertEqual(keyboard.document.text, "")
        try tap("devices.insert", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好code")
        try tap("devices.insert", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好code")
    }

    func testBLEFramingHandlesSplitUTF8AndJSONDeduplication() throws {
        var decoder = BLETextDecoder()
        let bytes = Data("你好\n".utf8)
        XCTAssertEqual(try decoder.append(bytes.prefix(2)), [])
        XCTAssertEqual(try decoder.append(bytes.dropFirst(2)), [.final("你好")])
        decoder = BLETextDecoder(format: .json)
        let partial = Data("{\"type\":\"partial\",\"text\":\"你\"}\n".utf8)
        XCTAssertEqual(try decoder.append(partial), [.partial("你")])
        let final = Data("{\"type\":\"final\",\"id\":\"1\",\"text\":\"你好\"}\n".utf8)
        XCTAssertEqual(try decoder.append(final), [.final("你好")])
        XCTAssertEqual(try decoder.append(final), [])
        XCTAssertThrowsError(try decoder.append(Data(repeating: 65, count: 65_537)))
    }

    func testPreferencesClampAndRoundTrip() {
        var preferences = KeyboardPreferences()
        preferences.keyHeight = 200
        preferences.width = 0.1
        preferences.entryPosition = .nan
        preferences.normalize()
        XCTAssertEqual(preferences.keyHeight, 64)
        XCTAssertEqual(preferences.width, 0.78)
        XCTAssertEqual(preferences.entryPosition, 1)
        XCTAssertEqual(preferences.contentWidth(in: 375), 320)
        preferences.save()
        XCTAssertEqual(KeyboardPreferences.load(), preferences)
    }

    func testDragResizesAndMovesEntryWithoutLosingInput() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        let action = NSSelectorFromString("dragLayout:")
        XCTAssertTrue(keyboard.responds(to: action))
        let pan = SimulatedPan()
        keyboard.perform(action, with: pan)
        pan.delta = CGPoint(x: -100, y: -40)
        pan.phase = .ended
        keyboard.perform(action, with: pan)
        keyboard.view.layoutIfNeeded()
        XCTAssertEqual(try button("key.q", keyboard).bounds.height, 56, accuracy: 0.1)
        // 入口组整体左移（6 个入口后，「工具」不再是第一个，按整组位置断言）。
        let dock = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "layout.drag" })
        XCTAssertLessThan(dock.convert(dock.bounds, to: keyboard.view).minX, 60)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        keyboard.viewWillDisappear(false)
        XCTAssertEqual(KeyboardPreferences.load().keyHeight, 56)
    }

    func testNarrowOneHandLayoutAndLargeCandidatesInDarkMode() throws {
        let keyboard = fixture()
        let window = UIWindow(frame: keyboard.view.frame)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = keyboard
        window.isHidden = false
        defer { window.isHidden = true }
        keyboard.overrideUserInterfaceStyle = .dark
        keyboard.view.layoutIfNeeded()
        XCTAssertEqual(keyboard.view.traitCollection.userInterfaceStyle, .dark)
        try typePinyin("nihao", keyboard)
        try tap("layout.settings", keyboard)
        for (id, value): (String, Float) in [("width", 0.78), ("alignment", 1), ("font", 24), ("entry", 0)] {
            let slider = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISlider }.first { $0.accessibilityIdentifier == "layout." + id })
            slider.value = value
            slider.sendActions(for: .valueChanged)
        }
        try tap("layout.settings", keyboard)
        keyboard.view.layoutIfNeeded()
        let q = try button("key.q", keyboard)
        let p = try button("key.p", keyboard)
        XCTAssertGreaterThan(q.convert(q.bounds, to: keyboard.view).minX, 40)
        XCTAssertLessThanOrEqual(p.convert(p.bounds, to: keyboard.view).maxX, 375)
        XCTAssertEqual(try button("candidate.0", keyboard).titleLabel?.font.pointSize, 24)
        let candidate = try button("candidate.0", keyboard)
        let strip = try XCTUnwrap(candidate.superview?.superview as? UIScrollView)
        XCTAssertGreaterThanOrEqual(candidate.convert(candidate.bounds, to: strip).intersection(strip.bounds).height, 44)
        attachScreenshot("iPhone-one-hand-dark", keyboard)
        keyboard.view.frame.size.width = 320
        keyboard.view.layoutIfNeeded()
        let narrowP = try button("key.p", keyboard)
        XCTAssertLessThanOrEqual(narrowP.convert(narrowP.bounds, to: keyboard.view).maxX, 320)
    }

    func testOnlyBlackWhiteThemesCanFollowSystemAndPersist() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        try tap("layout.settings", keyboard)
        let appearance = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "layout.appearance" })
        XCTAssertEqual(appearance.numberOfSegments, 3)
        appearance.selectedSegmentIndex = 2
        appearance.sendActions(for: .valueChanged)
        XCTAssertEqual(keyboard.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(fixture().overrideUserInterfaceStyle, .dark)
        appearance.selectedSegmentIndex = 1
        appearance.sendActions(for: .valueChanged)
        XCTAssertEqual(keyboard.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
    }

    func testHostOffersMacPairingAndExplicitFileSelection() throws {
        let host = ViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.loadViewIfNeeded()
        let open = try XCTUnwrap(allViews(host.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "mac.open" })
        UIView.performWithoutAnimation { open.sendActions(for: .touchUpInside) }
        let navigation = try XCTUnwrap(host.presentedViewController as? UINavigationController)
        let link = try XCTUnwrap(navigation.topViewController as? PetLinkViewController)
        link.loadViewIfNeeded()
        let identifiers = Set(allViews(link.view).compactMap { $0.accessibilityIdentifier })
        XCTAssertTrue(identifiers.isSuperset(of: ["mac.scan", "mac.paste", "mac.connect", "mac.send", "mac.cancel", "mac.forget"]))
        let send = try XCTUnwrap(allViews(link.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "mac.send" })
        XCTAssertFalse(send.isEnabled)
        link.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: link.view.bounds).image { context in link.view.layer.render(in: context.cgContext) }
        let attachment = XCTAttachment(image: image)
        attachment.name = "iPhone-Mac-pairing"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testBottomKeysHaveGuaranteedFooterAndSelfSizing() throws {
        let keyboard = fixture()
        for width: CGFloat in [320, 375, 430] {
            keyboard.view.frame.size = CGSize(width: width, height: keyboard.view.intrinsicContentSize.height)
            keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
            let key = try button("key.⏎", keyboard)
            let rect = key.convert(key.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(keyboard.view.bounds.maxY - rect.maxY, 8)
            XCTAssertGreaterThanOrEqual(rect.height, 44)
        }
        let input = try XCTUnwrap(keyboard.inputView as? KeyboardInputView)
        XCTAssertTrue(input.allowsSelfSizing)
        XCTAssertEqual(input.systemLayoutSizeFitting(CGSize(width:430,height:216)).height,input.requestedHeight)
        attachScreenshot("iPhone-bottom-spacing",keyboard)
    }
    func testRapidTapsEnqueueWithoutBlockingTouchThread() throws {
        let keyboard = fixture()
        let start = CACurrentMediaTime()
        for _ in 0..<20 {
            for character in "nihao" { try button("key."+String(character),keyboard).sendActions(for:.touchUpInside) }
            try button("key.空格",keyboard).sendActions(for:.touchUpInside)
        }
        let elapsed = CACurrentMediaTime()-start
        XCTAssertLessThan(elapsed,0.5,"Touch handling must not wait for decoding")
        drain(keyboard)
        XCTAssertEqual(keyboard.document.text,String(repeating:"你好",count:20))
        print("120 rapid touch actions enqueued in \(elapsed) seconds")
    }
    func testNineKeyAndHandwritingLayoutsAreRealAndContained() throws {
        UserDefaults.standard.set("t9",forKey:"keyboard.method")
        let keyboard = fixture()
        for key in ["6 MNO","4 GHI","4 GHI","2 ABC","6 MNO"] { try tap("key."+key,keyboard) }
        XCTAssertEqual(try button("candidate.0",keyboard).title(for:.normal),"你好")
        try tap("candidate.0",keyboard); XCTAssertEqual(keyboard.document.text,"你好")
        attachScreenshot("iPhone-nine-key",keyboard)
        UserDefaults.standard.set("handwriting",forKey:"keyboard.method")
        let hand = fixture()
        let canvas = try XCTUnwrap(allViews(hand.view).compactMap { $0 as? HandwritingPanel }.first)
        canvas.onStrokes?([[[20,100],[128,100],[236,100]]]); drain(hand)
        XCTAssertTrue((0..<9).contains { (try? button("candidate.\($0)",hand).title(for:.normal)) == "一" })
        attachScreenshot("iPhone-handwriting",hand)
    }
    func testDictionaryParserAndGitHubURLs() throws {
        let words=try MobileDictionaryImport.parse(Data("---\nname: test\n...\n松萝测试\tsong luo ce shi\t9999\n".utf8),wubi:false)
        XCTAssertEqual(words.count,1); XCTAssertEqual(words[0].code,"song luo ce shi")
        XCTAssertEqual(try MobileDictionaryImport.githubURL("https://github.com/rime/rime-wubi/blob/master/wubi86.dict.yaml").host,"raw.githubusercontent.com")
        for bad in ["http://github.com/a/b/blob/main/a.txt","https://evil.example/a.txt","https://github.com/a/b"] { XCTAssertThrowsError(try MobileDictionaryImport.githubURL(bad)) }
        XCTAssertThrowsError(try MobileDictionaryImport.parse(Data("invalid: yaml".utf8),wubi:true))
    }

    private func engineUpdate(_ engine: MobileEngine, _ action: MobileEngine.Action) -> MobileEngine.Update {
        let done = expectation(description: "engine action")
        var result: MobileEngine.Update!
        engine.onUpdate = { result=$0; done.fulfill() }
        engine.submit(action,document:nil)
        wait(for:[done],timeout:15)
        return result
    }
    func testWubiAndAllDoublePinyinSchemes() throws {
        for (mode,code) in [("flypy","nihc"),("mspy","nihk"),("zrm","nihk"),("wubi","wqiy")] {
            let engine=MobileEngine()
            let ready=expectation(description:"start"); engine.onUpdate={ _ in ready.fulfill() }
            engine.start(bundle:Bundle(for:Self.self),mode:mode); wait(for:[ready],timeout:15)
            let decoded=engineUpdate(engine,.feed(code))
            XCTAssertEqual(decoded.snapshot.candidates.first,mode == "wubi" ? "你" : "你好",mode)
            let chosen=engineUpdate(engine,.space)
            XCTAssertEqual(chosen.committed,mode == "wubi" ? "你" : "你好",mode)
        }
        UserDefaults.standard.set("mspy",forKey:"keyboard.method")
        let keyboard=fixture()
        XCTAssertNotNil(try button("key.;",keyboard))
    }
    func testGlideDecoderProducesChineseAndEnglishCandidates() throws {
        let db=MobileLexicon(bundle:Bundle(for:Self.self))
        var centers:[String:CGPoint]=[:]
        for (r,row) in ["qwertyuiop","asdfghjkl","zxcvbnm"].enumerated() {
            for (c,ch) in row.enumerated() { centers[String(ch)]=CGPoint(x:Double(c)*35+Double(r)*12,y:Double(r)*50) }
        }
        let chinese=GlideDecoder.decode(points:"nihao".map { centers[String($0)]! },centers:centers,lexicon:db,english:false)
        XCTAssertEqual(chinese.first?.word,"你好")
        let english=GlideDecoder.decode(points:"hello".map { centers[String($0)]! },centers:centers,lexicon:db,english:true)
        XCTAssertEqual(english.first?.word,"hello")
    }
    func testStaleCandidateSelectionPreservesNewSuffix() throws {
        let engine=MobileEngine()
        let ready=expectation(description:"start"); engine.onUpdate={ _ in ready.fulfill() }
        engine.start(bundle:Bundle(for:Self.self),mode:"pinyin"); wait(for:[ready],timeout:15)
        let before=engineUpdate(engine,.feed("nihao"))
        XCTAssertEqual(before.snapshot.candidates.first,"你好")
        _=engineUpdate(engine,.feed("ma"))
        let selected=engineUpdate(engine,.select(0,raw:"nihao",text:"你好"))
        XCTAssertEqual(selected.committed,"你好"); XCTAssertEqual(selected.snapshot.raw,"ma")
    }
    func testImportedShortcutIsLocalAndCompletionKeepsExactRanking() throws {
        let engine=MobileEngine()
        let ready=expectation(description:"start"); engine.onUpdate={ _ in ready.fulfill() }
        engine.start(bundle:Bundle(for:Self.self),mode:"pinyin"); wait(for:[ready],timeout:15)
        let words=[MobileWord(word:"拟好",code:"ni hao",frequency:1,reading:"ni hao"),MobileWord(word:"松萝快捷测试",code:"lianatestshortcut",reading:"song luo kuai jie ce shi"),MobileWord(word:"你好世界测试",code:"ni hao shi jie ce shi",reading:"ni hao shi jie ce shi")]
        _=engineUpdate(engine,.importWords(words))
        XCTAssertEqual(engineUpdate(engine,.feed("lianatestshortcut")).snapshot.candidates.first,"松萝快捷测试")
        XCTAssertEqual(engineUpdate(engine,.space).committed,"松萝快捷测试")
        XCTAssertEqual(engineUpdate(engine,.feed("nihao")).snapshot.candidates.first,"你好")
    }
    func testToolsContainRealActionsAndKaomojiInserts() throws {
        let keyboard=fixture()
        try openLegacyTools(keyboard)
        XCTAssertNotNil(try button("tools.receive",keyboard))
        let tabs = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "tools.section" })
        tabs.selectedSegmentIndex = 3; tabs.sendActions(for:.valueChanged)
        XCTAssertNotNil(try button("tools.system",keyboard))
        tabs.selectedSegmentIndex = 2; tabs.sendActions(for:.valueChanged)
        XCTAssertNotNil(try button("tools.clip.send",keyboard)); XCTAssertNotNil(try button("tools.clip.receive",keyboard))
        tabs.selectedSegmentIndex = 1; tabs.sendActions(for:.valueChanged)
        try tap("face.0",keyboard)
        XCTAssertFalse(keyboard.document.text.isEmpty)
        try tap("tools.close",keyboard)
        XCTAssertNotNil(try button("key.q",keyboard))
        try openLegacyTools(keyboard)
        try tap("method.wubi",keyboard)
        try typePinyin("wqiy",keyboard)
        XCTAssertEqual(try button("candidate.0",keyboard).title(for:.normal),"你")
    }

    func testGlideCandidatesSurviveBackgroundSave() throws {
        let engine=MobileEngine()
        let ready=expectation(description:"start"); engine.onUpdate={ _ in ready.fulfill() }
        engine.start(bundle:Bundle(for:Self.self),mode:"pinyin"); wait(for:[ready],timeout:15)
        var centers:[String:CGPoint]=[:]
        for (r,row) in ["qwertyuiop","asdfghjkl","zxcvbnm"].enumerated() {
            for (c,ch) in row.enumerated() { centers[String(ch)]=CGPoint(x:Double(c)*35+Double(r)*12,y:Double(r)*50) }
        }
        let result=engineUpdate(engine,.glide("nihao".map { centers[String($0)]! },centers,false))
        XCTAssertEqual(result.snapshot.candidates.first,"你好")
        XCTAssertEqual(engineUpdate(engine,.save).snapshot.candidates.first,"你好")
        XCTAssertEqual(engineUpdate(engine,.space).committed,"你好")
        XCTAssertTrue(engineUpdate(engine,.save).snapshot.candidates.isEmpty)
    }
    func testDocumentSwitchDropsQueuedCommitAndClearsComposition() throws {
        let keyboard=fixture()
        try typePinyin("nihao",keyboard)
        try button("key.空格",keyboard).sendActions(for:.touchUpInside)
        keyboard.document.documentIdentifier=UUID()
        try button("key.a",keyboard).sendActions(for:.touchUpInside)
        drain(keyboard)
        XCTAssertEqual(keyboard.document.text,"")
        try tap("composition.clear",keyboard)
        try tap("key.中",keyboard)
        try tap("key.x",keyboard)
        XCTAssertEqual(keyboard.document.text,"x")
    }

    func testMonochromePalettesMeetTextContrast() {
        func luminance(_ color:UIColor,_ traits:UITraitCollection)->Double {
            var r:CGFloat=0,g:CGFloat=0,b:CGFloat=0,a:CGFloat=0
            color.resolvedColor(with:traits).getRed(&r,green:&g,blue:&b,alpha:&a)
            func linear(_ v:CGFloat)->Double { let n=Double(v); return n<=0.04045 ? n/12.92 : pow((n+0.055)/1.055,2.4) }
            return 0.2126*linear(r)+0.7152*linear(g)+0.0722*linear(b)
        }
        for style:UIUserInterfaceStyle in [.light,.dark] {
            let traits=UITraitCollection(userInterfaceStyle:style)
            for (foreground,background) in [(LianaPalette.ink,LianaPalette.key),(LianaPalette.muted,LianaPalette.keyboard),(LianaPalette.muted,LianaPalette.card),(LianaPalette.onPrimary,LianaPalette.primary)] {
                let a=luminance(foreground,traits),b=luminance(background,traits)
                XCTAssertGreaterThanOrEqual((max(a,b)+0.05)/(min(a,b)+0.05),4.5)
            }
        }
    }
    func testPressFeedbackDoesNotMoveKeyAndPresetsKeepComposition() throws {
        let keyboard=fixture()
        let key=try button("key.q",keyboard); let frame=key.frame; let before=key.backgroundColor
        key.isHighlighted=true
        XCTAssertEqual(key.frame,frame); XCTAssertNotEqual(key.backgroundColor,before)
        key.isHighlighted=false
        try typePinyin("nihao",keyboard)
        try tap("layout.settings",keyboard)
        for index in [1,2,0] {
            try tap("layout.preset.\(index)",keyboard)
            XCTAssertEqual(try button("candidate.0",keyboard).title(for:.normal),"你好")
        }
        try tap("layout.done",keyboard)
        try tap("candidate.0",keyboard)
        XCTAssertEqual(keyboard.document.text,"你好")
    }
    func testCopyPayloadSupportsDirectPasteAndKeepsPairingPrivate() throws {
        let item=try KeyboardPayload(kind:"text",text:"可以直接粘贴").pasteboardItem()
        XCTAssertEqual(item["public.utf8-plain-text"] as? String,"可以直接粘贴")
        let decoded=try JSONDecoder().decode(KeyboardPayload.self,from:try XCTUnwrap(item[KeyboardPayload.pasteboardType] as? Data))
        XCTAssertEqual(decoded.text,"可以直接粘贴")
        let gif=Data(base64Encoded:"R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        XCTAssertEqual(try KeyboardPayload(kind:"gif",gif:gif).pasteboardItem()["com.compuserve.gif"] as? Data,gif)
        let pairing=try KeyboardPayload(kind:"pairing",text:"private-pairing-material").pasteboardItem()
        XCTAssertNil(pairing["public.utf8-plain-text"])
        XCTAssertNotNil(pairing[KeyboardPayload.pasteboardType])
    }
    func testHostVoiceCopyIsAvailableAfterEditingWithoutRecording() throws {
        let cardTools=MobileToolsViewController(); cardTools.loadViewIfNeeded()
        let cardExport=allViews(cardTools.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "voice.card" }
        XCTAssertNotNil(cardExport, "语音页应有「导出卡片」入口")
        XCTAssertEqual(cardExport?.isEnabled, false, "没有文字时「导出卡片」不该可点")
        let tools=MobileToolsViewController(); tools.loadViewIfNeeded()
        let text=try XCTUnwrap(allViews(tools.view).compactMap { $0 as? UITextView }.first)
        let copy=try XCTUnwrap(allViews(tools.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier=="voice.copy" })
        XCTAssertFalse(copy.isEnabled)
        text.text="编辑好的文字"; tools.textViewDidChange(text)
        XCTAssertTrue(copy.isEnabled)
        XCTAssertEqual(text.text,"编辑好的文字")
    }
    func testKeyboardGalleryPhoneAndTabletInBothThemes() throws {
        for style:UIUserInterfaceStyle in [.light,.dark] {
            let keyboard=fixture()
            let window=UIWindow(frame:keyboard.view.frame); window.overrideUserInterfaceStyle=style; window.rootViewController=keyboard; window.isHidden=false
            keyboard.overrideUserInterfaceStyle=style; keyboard.view.layoutIfNeeded()
            XCTAssertEqual(keyboard.view.traitCollection.userInterfaceStyle,style)
            func fit(_ width:CGFloat) {
                for _ in 0..<3 {
                    let height=keyboard.view.intrinsicContentSize.height
                    window.frame=CGRect(x:0,y:0,width:width,height:height)
                    keyboard.view.frame=window.bounds; keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
                }
            }
            func visibleKeys(_ width:CGFloat) throws {
                let area=try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier=="keyboard.keys" })
                let viewport=area.convert(area.bounds,to:keyboard.view)
                for key in allViews(keyboard.view).compactMap({ $0 as? UIButton }) where key.accessibilityIdentifier?.hasPrefix("key.")==true {
                    let rect=key.convert(key.bounds,to:keyboard.view)
                    XCTAssertGreaterThanOrEqual(rect.minX,-0.5); XCTAssertLessThanOrEqual(rect.maxX,width+0.5)
                    XCTAssertGreaterThanOrEqual(rect.intersection(viewport).height,43.5,key.accessibilityIdentifier ?? "")
                }
            }
            fit(375); try typePinyin("shuru",keyboard)
            attachScreenshot("keyboard-\(style.rawValue)-phone",keyboard)
            try openLegacyTools(keyboard); attachScreenshot("tools-\(style.rawValue)-phone",keyboard); try tap("tools.close",keyboard)
            if #available(iOS 17.0,*) { keyboard.traitOverrides.horizontalSizeClass = .regular }
            fit(1024); try visibleKeys(1024); attachScreenshot("keyboard-\(style.rawValue)-tablet",keyboard)
            if #available(iOS 17.0,*) { keyboard.traitOverrides.verticalSizeClass = .compact }
            fit(932); try visibleKeys(932)
            let before=keyboard.view.intrinsicContentSize.height
            XCTAssertLessThan(before,310)
            attachScreenshot("keyboard-\(style.rawValue)-landscape",keyboard)
            try tap("candidate.0",keyboard)
            XCTAssertEqual(keyboard.document.text,"输入")
            XCTAssertEqual(keyboard.view.intrinsicContentSize.height,before)
            window.isHidden=true
        }
    }
    func testCursorMoveCommitsBeforeAdjustingTheDocument() throws {
        let keyboard=fixture()
        if #available(iOS 17.0,*) { keyboard.traitOverrides.horizontalSizeClass = .regular }
        keyboard.view.frame.size.width=1024; keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        try typePinyin("nihao",keyboard); try tap("key.←",keyboard)
        XCTAssertEqual(keyboard.document.events,["insert:你好","cursor:-1"])
    }
    func testHostLargeTypeHasNoHorizontalOverflow() throws {
        for style:UIUserInterfaceStyle in [.light,.dark] {
            for width:CGFloat in [375,1024] {
                let host=ViewController(); host.overrideUserInterfaceStyle=style
                if #available(iOS 17.0,*) { host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge }
                let window=UIWindow(frame:CGRect(x:0,y:0,width:width,height:width>600 ? 768:900)); window.rootViewController=host; window.isHidden=false
                host.loadViewIfNeeded(); host.view.layoutIfNeeded()
                let scroll=try XCTUnwrap(allViews(host.view).compactMap { $0 as? UIScrollView }.first { !($0 is UITextView) })
                XCTAssertEqual(scroll.contentSize.width,scroll.bounds.width,accuracy:1)
                XCTAssertFalse(scroll.subviews.compactMap { $0 as? UIStackView }.first?.hasAmbiguousLayout ?? true)
                let attachment=XCTAttachment(image:UIGraphicsImageRenderer(bounds:host.view.bounds).image { context in host.view.layer.render(in:context.cgContext) }); attachment.name="home-large-type-\(style.rawValue)-\(Int(width))"; attachment.lifetime = .keepAlways; add(attachment)
                window.isHidden=true
            }
        }
    }

    func testReducedMotionClosesPanelWithoutAHiddenDelay() throws {
        guard UIAccessibility.isReduceMotionEnabled else { throw XCTSkip("Run this check with simulator Reduce Motion enabled") }
        let parent=UIView(frame:CGRect(x:0,y:0,width:375,height:199))
        let panel=UIView(frame:parent.bounds); parent.addSubview(panel)
        LianaMotion.reveal(panel)
        XCTAssertEqual(panel.alpha,1); XCTAssertEqual(panel.transform,.identity)
        var completed=false
        LianaMotion.dismiss(panel) { completed=true }
        XCTAssertTrue(completed); XCTAssertNil(panel.superview)
    }

    func testVoiceDraftSurvivesClosingAndCanUndoClear() throws {
        let tools=MobileToolsViewController(); tools.loadViewIfNeeded()
        let editor=try XCTUnwrap(allViews(tools.view).compactMap { $0 as? UITextView }.first)
        editor.text="保留这一段草稿"; tools.textViewDidChange(editor); tools.viewWillDisappear(false)
        let restored=MobileToolsViewController(); restored.loadViewIfNeeded()
        let restoredEditor=try XCTUnwrap(allViews(restored.view).compactMap { $0 as? UITextView }.first)
        XCTAssertEqual(restoredEditor.text,"保留这一段草稿")
        let clear=try XCTUnwrap(allViews(restored.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier=="voice.clear" })
        clear.sendActions(for:.touchUpInside)
        XCTAssertEqual(restoredEditor.text,"")
        XCTAssertNil(UserDefaults.standard.object(forKey:MobileToolsViewController.draftKey))
        let undo=try XCTUnwrap(allViews(restored.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier=="voice.undo" })
        XCTAssertFalse(undo.isHidden); undo.sendActions(for:.touchUpInside)
        XCTAssertEqual(restoredEditor.text,"保留这一段草稿")
    }

    // MARK: - 词库覆盖与分段回退（问题 1：候选空白）

    private func nineKeyTitle(_ digit: Character) -> String {
        let titles: [Character: String] = ["1": "1 · 符号", "2": "2 ABC", "3": "3 DEF", "4": "4 GHI", "5": "5 JKL", "6": "6 MNO", "7": "7 PQRS", "8": "8 TUV", "9": "9 WXYZ"]
        return titles[digit] ?? String(digit)
    }

    private func typeNineKey(_ digits: String, _ keyboard: FixtureKeyboard) throws {
        for digit in digits { try tap("key." + nineKeyTitle(digit), keyboard) }
    }

    private func candidateTitles(_ keyboard: FixtureKeyboard) -> [String] {
        allViews(keyboard.view).compactMap { $0 as? UIButton }
            .filter { $0.accessibilityIdentifier?.hasPrefix("candidate.") == true && !$0.isHidden }
            .sorted {
                let left = Int(($0.accessibilityIdentifier ?? "").dropFirst("candidate.".count)) ?? 0
                let right = Int(($1.accessibilityIdentifier ?? "").dropFirst("candidate.".count)) ?? 0
                return left < right
            }
            .map { $0.title(for: .normal) ?? "" }
    }

    /// 全拼整句：多音节输入必须立刻给出非空候选，且首候选是常用词。
    func testPinyinPhrasesProduceCandidates() throws {
        let keyboard = fixture()
        let cases: [(String, String)] = [
            ("jintiantianqi", "今天天气"),
            ("mingtianqugongsi", "明天去公司"),
            ("zhegeshouji", "这个手机"),
            ("wanshangyiqichifan", "晚上一起吃饭"),
            ("gongzuoshunli", "工作顺利"),
            ("nizaiganma", "你在干嘛"),
            ("xiexienile", "谢谢你了"),
            ("woxiangchi", "我想吃"),
            ("wobuyaole", "我不要了"),
            ("kuaiyidian", "快一点"),
            ("zheshishayisi", "这是啥意思"),
            ("zhongguorenmin", "中国人民"),
            ("dajiahao", "大家好"),
            ("kandianying", "看电影"),
        ]
        for (raw, expected) in cases {
            try typePinyin(raw, keyboard)
            let titles = candidateTitles(keyboard)
            XCTAssertFalse(titles.isEmpty, "\(raw) 没有候选")
            XCTAssertEqual(titles.first, expected, "\(raw) 首候选")
            XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), expected)
            try tap("composition.clear", keyboard)
        }
        attachScreenshot("iPhone-pinyin-phrases", keyboard)
    }

    /// Rust 会话拿不到（设备上随包词典加载失败）时，全拼仍要能给出整句候选。
    func testPhraseComposerFallbackWhenSessionIsUnavailable() throws {
        let engine = MobileEngine()
        engine.sessionFactory = { _, _ in nil }
        let ready = expectation(description: "start")
        engine.onUpdate = { _ in ready.fulfill() }
        engine.start(bundle: Bundle(for: Self.self), mode: "pinyin")
        wait(for: [ready], timeout: 15)
        let cases: [(String, String)] = [
            ("jintiantianqi", "今天天气"),
            ("mingtianqugongsi", "明天去公司"),
            ("zhegeshouji", "这个手机"),
            ("wanshangyiqichifan", "晚上一起吃饭"),
            ("gongzuoshunli", "工作顺利"),
            ("kuaiyidian", "快一点"),
            ("zheshishayisi", "这是啥意思"),
            ("zhongguorenmin", "中国人民"),
        ]
        for (raw, expected) in cases {
            let update = engineUpdate(engine, .feed(raw))
            XCTAssertFalse(update.snapshot.candidates.isEmpty, "\(raw) 回退后没有候选")
            XCTAssertEqual(update.snapshot.candidates.first, expected, "\(raw) 回退首候选")
            XCTAssertEqual(update.snapshot.raw, raw)
            _ = engineUpdate(engine, .clear)
        }
        _ = engineUpdate(engine, .feed("jintiantianqi"))
        XCTAssertEqual(engineUpdate(engine, .space).committed, "今天天气")
    }

    /// 九键长数字串：真实整句输入此前完全没有候选（候选栏空白）。
    func testNineKeyPhrasesProduceCandidates() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        let cases: [(String, String)] = [
            ("5468426842674", "今天天气"),
            ("6464842678466474", "明天去公司"),
            ("94343746854", "这个手机"),
            ("926742649474244326", "晚上一起吃饭"),
            ("4664986748654", "工作顺利"),
            ("6492442662", "你在干嘛"),
            ("9439436453", "谢谢你了"),
            ("9694264244", "我想吃"),
            ("5824943426", "快一点"),
            ("6442662", "你好吗"),
            ("962892653", "我不要了"),
        ]
        for (digits, expected) in cases {
            try typeNineKey(digits, keyboard)
            let titles = candidateTitles(keyboard)
            XCTAssertFalse(titles.isEmpty, "\(digits) 没有候选")
            XCTAssertEqual(titles.first, expected, "\(digits) 首候选")
            try tap("composition.clear", keyboard)
        }
        // 多音字/同码歧义也要给出真实词条，不能回退成拉丁字母。
        try typeNineKey("74683269426", keyboard)
        let ambiguous = candidateTitles(keyboard)
        XCTAssertFalse(ambiguous.isEmpty, "74683269426 没有候选")
        XCTAssertTrue(ambiguous.allSatisfy { $0.allSatisfy { !$0.isASCII } }, "\(ambiguous)")
        try tap("composition.clear", keyboard)
        try typeNineKey("5468426842674", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "今天天气")
        attachScreenshot("iPhone-nine-key-phrases", keyboard)
        try tap("composition.clear", keyboard)
    }

    /// 九键 · 侧栏：黄金 5 列宽比（393pt 下 64|79|79|79|64）、单层 44pt 顶栏、
    /// 右下 2 行合一「确认/发送」、左列输入态切「拼音选音轨」、全面屏去除冗余地球键。
    func testNineKeySidebarLayoutIsContainedAndComplete() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        XCTAssertEqual(KeyboardPreferences.load().nineKeyLayout, .sidebar)
        let keyboard = fixture()
        XCTAssertEqual(keyboard.view.backgroundColor, .clear, "键盘底色必须透明以承接系统原生圆角容器")
        for width: CGFloat in [320, 375, 393, 430] {
            keyboard.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboard.view.intrinsicContentSize.height)
            keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
            let height = keyboard.view.bounds.height
            XCTAssertLessThanOrEqual(height, 265, "单层 44pt 顶栏下总高应 ≤ 265pt，避免压扁按键")
            for title in ["1 · 符号", "2 ABC", "5 JKL", "9 WXYZ", "，", "。", "？！", "⌫", "重输", "⏎", "符号", "123", "中", "空格"] {
                let key = try button("key." + title, keyboard)
                let rect = key.convert(key.bounds, to: keyboard.view)
                XCTAssertGreaterThanOrEqual(rect.minX, -0.5, "key.\(title) 左越界")
                XCTAssertLessThanOrEqual(rect.maxX, width + 0.5, "key.\(title) 右越界")
                XCTAssertGreaterThanOrEqual(rect.height, 44, "key.\(title) 热区高度")
                XCTAssertGreaterThanOrEqual(rect.width, 44, "key.\(title) 热区宽度")
                XCTAssertGreaterThanOrEqual(rect.minY, -0.5)
                XCTAssertLessThanOrEqual(rect.maxY, height + 0.5)
            }
            let punctuation = try button("key.，", keyboard)
            let side = punctuation.convert(punctuation.bounds, to: keyboard.view).width
            let middle = try button("key.5 JKL", keyboard)
            let main = middle.convert(middle.bounds, to: keyboard.view).width
            XCTAssertLessThan(side, main, "侧栏必须窄于主键")
            if width == 393 {
                XCTAssertEqual(side, 64, accuracy: 0.5, "393pt 屏宽两侧列宽应为 64pt")
                XCTAssertEqual(main, 79, accuracy: 0.5, "393pt 屏宽中间三列宽应为 79pt")
            }
            let confirm = try button("key.⏎", keyboard)
            let confirmRect = confirm.convert(confirm.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(confirmRect.height, 96, "右下确认键应为 2 行合并高度（~97.5pt）")
            attachScreenshot("iPhone-nine-key-sidebar-\(Int(width))", keyboard)
        }
        // 工具键已移除（入口只在顶栏），全面屏下不重复展示冗余地球键。
        XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.工具" })
        XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.🌐" })
        // 暗色输入框自动同步 overrideUserInterfaceStyle
        keyboard.document.keyboardAppearance = .dark
        keyboard.document.returnKeyType = .send
        keyboard.textDidChange(nil)
        XCTAssertEqual(keyboard.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(try button("key.⏎", keyboard).title(for: .normal), "发送")

        // 输入 64526（nikan/milan）：验证 markedText、左列选音轨、顶栏切候选、右下变「确认」。
        try typeNineKey("64526", keyboard)
        XCTAssertFalse(candidateTitles(keyboard).isEmpty, "九键输入应出候选")
        XCTAssertEqual(try button("key.⏎", keyboard).title(for: .normal), "确认")
        XCTAssertFalse(keyboard.document.markedText?.isEmpty ?? true, "默认应通过 setMarkedText 在输入框展示内联拼音")
        let sylRail = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "t9.syllables" })
        XCTAssertFalse(sylRail.isHidden, "输入态左列应切换为拼音选音轨")
        let sylButtons = allViews(sylRail).compactMap { $0 as? UIButton }
        XCTAssertFalse(sylButtons.isEmpty, "选音轨应列出可选首音节")
        // 点击选音按钮筛选候选，随后点「重输」一键清空
        UIView.performWithoutAnimation { sylButtons[0].sendActions(for: .touchUpInside) }
        drain(keyboard)
        try tap("key.重输", keyboard)
        XCTAssertNil(keyboard.document.markedText, "重输后应清除 markedText")
        XCTAssertTrue(sylRail.isHidden, "清空后左列应恢复标点条")

        // 左列符号与长按更多符号。
        try tap("key.，", keyboard)
        XCTAssertEqual(keyboard.document.text, "，")
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "")
        let more = try button("key.？！", keyboard)
        XCTAssertEqual(more.menu?.children.count, 5)
        try tap("key.？！", keyboard)
        XCTAssertEqual(keyboard.document.text, "？")
        attachScreenshot("iPhone-nine-key-sidebar", keyboard)
    }

    /// 九键组合态顶栏不能显示原始数字串（用户反馈「顶栏莫名其妙多出来数字」）。
    func testNineKeyCompositionShowsPinyinNotDigits() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        let label = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "composition" })
        try typeNineKey("5468426842674", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "今天天气")
        let reading = try XCTUnwrap(label.text)
        XCTAssertFalse(reading.isEmpty)
        XCTAssertFalse(reading.contains { "0123456789".contains($0) }, reading)
        XCTAssertTrue(reading.contains("jin"), reading)
        XCTAssertTrue(reading.contains("tian"), reading)
        attachScreenshot("iPhone-nine-key-reading", keyboard)
        // 退格后仍然是可读拼音，不能回退成数字串。
        try tap("key.⌫", keyboard)
        let afterBackspace = try XCTUnwrap(label.text)
        XCTAssertFalse(afterBackspace.contains { "0123456789".contains($0) }, afterBackspace)
        // 词库切不出来时也不能露出数字。
        try tap("composition.clear", keyboard)
        try typeNineKey("999999999999999", keyboard)
        let fallback = try XCTUnwrap(label.text)
        XCTAssertFalse(fallback.contains { "0123456789".contains($0) }, fallback)
        XCTAssertFalse(fallback.isEmpty)
        attachScreenshot("iPhone-nine-key-reading-fallback", keyboard)
        try tap("composition.clear", keyboard)
    }

    /// 顶栏六个同级入口：语音设备／剪贴板／文件／表情／工具／布局。
    func testEntryDockSharesSixQuickEntries() throws {
        let keyboard = fixture()
        let ids = ["devices.open", "clip.open", "file.open", "faces.open", "tools.open", "layout.settings"]
        var rects: [CGRect] = []
        for id in ids {
            let entry = try button(id, keyboard)
            XCTAssertFalse(entry.accessibilityLabel?.isEmpty ?? true, "\(id) 缺少 accessibilityLabel")
            let rect = entry.convert(entry.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(rect.width, 44, id)
            XCTAssertGreaterThanOrEqual(rect.height, 44, id)
            rects.append(rect)
        }
        let first = try XCTUnwrap(rects.first)
        for rect in rects {
            XCTAssertEqual(rect.minY, first.minY, accuracy: 0.5, "入口不在同一排")
            XCTAssertGreaterThanOrEqual(rect.minX, -0.5)
            XCTAssertLessThanOrEqual(rect.maxX, 375.5)
        }
        for (left, right) in zip(rects, rects.dropFirst()) { XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5) }
        // 单层智能顶栏：输入态快捷栏隐藏让位给候选条，清空后恢复；各宽度均不越界。
        try typePinyin("nihao", keyboard)
        let dock = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "layout.drag" })
        XCTAssertTrue(dock.isHidden, "输入态单层顶栏应隐藏快捷图标，让位给候选条")
        try tap("composition.clear", keyboard)
        XCTAssertFalse(dock.isHidden, "空闲态应恢复快捷图标栏")
        for width: CGFloat in [320, 375, 430, 1024] {
            keyboard.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboard.view.intrinsicContentSize.height)
            keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
            let dockFrame = dock.convert(dock.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(dockFrame.minX, -0.5, "宽度 \(Int(width)) 入口左越界")
            XCTAssertLessThanOrEqual(dockFrame.maxX, width + 0.5, "宽度 \(Int(width)) 入口右越界")
            for (index, rect) in rects.enumerated() {
                XCTAssertLessThanOrEqual(rect.width * 6, width + 0.5, "入口 \(index) 在 \(Int(width)) 下溢出")
            }
        }
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 375, height: keyboard.view.intrinsicContentSize.height)
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        // 横屏一行式：入口组仍在顶栏内，不越界。
        if #available(iOS 17.0, *) { keyboard.traitOverrides.verticalSizeClass = .compact }
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 932, height: keyboard.view.intrinsicContentSize.height)
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        let landscapeDock = dock.convert(dock.bounds, to: keyboard.view)
        XCTAssertGreaterThanOrEqual(landscapeDock.minX, -0.5)
        XCTAssertLessThanOrEqual(landscapeDock.maxX, 932.5)
        if #available(iOS 17.0, *) { keyboard.traitOverrides.verticalSizeClass = .regular }
        // 表情入口 → 表情分类；剪贴板入口 → 同步分类。
        try tap("faces.open", keyboard)
        let tabs = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "tools.section" })
        XCTAssertEqual(tabs.selectedSegmentIndex, 1)
        XCTAssertNotNil(try button("face.0", keyboard))
        try tap("clip.open", keyboard)
        XCTAssertEqual(tabs.selectedSegmentIndex, 2)
        XCTAssertNotNil(try button("tools.clip.send", keyboard))
        // 文件入口在没有 App 内容时要给出明确状态。
        try tap("file.open", keyboard)
        let status = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "tools.status" })
        XCTAssertFalse(status.isHidden)
        XCTAssertFalse(status.text?.isEmpty ?? true)
        attachScreenshot("iPhone-entry-dock", keyboard)
    }

    /// 旧九键布局必须仍可选用，且候选行为不回归。
    func testNineKeyClassicLayoutRemainsAvailable() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        var preferences = KeyboardPreferences()
        preferences.nineKeyLayout = .classic
        preferences.save()
        let keyboard = fixture()
        XCTAssertTrue(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.清空" })
        // 经典布局第 3 行右侧现在是「，」；侧栏独有的「。」「？！」不存在。
        XCTAssertTrue(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.，" })
        XCTAssertFalse(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.。" })
        XCTAssertFalse(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.？！" })
        try typeNineKey("64426", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        try tap("candidate.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
        // 布局面板里切回新布局。
        try tap("layout.settings", keyboard)
        let control = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "layout.ninekey" })
        XCTAssertEqual(control.numberOfSegments, 2)
        control.selectedSegmentIndex = 0
        control.sendActions(for: .valueChanged)
        try tap("layout.done", keyboard)
        XCTAssertEqual(KeyboardPreferences.load().nineKeyLayout, .sidebar)
        XCTAssertTrue(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.。" })
    }

    /// 新布局是默认值；旧版本保存的手感快照（没有该字段）仍能解码。
    func testNineKeyLayoutPreferenceDefaultsAndRoundTrips() throws {
        XCTAssertEqual(KeyboardPreferences().nineKeyLayout, .sidebar)
        var preferences = KeyboardPreferences()
        preferences.nineKeyLayout = .classic
        preferences.save()
        XCTAssertEqual(KeyboardPreferences.load().nineKeyLayout, .classic)
        let legacy = Data(#"{"keyHeight":52,"width":0.9,"alignment":0.4,"candidateFont":19,"bottomPadding":2,"entryPosition":0.3}"#.utf8)
        UserDefaults.standard.set(legacy, forKey: "keyboard.layout.v1")
        let restored = KeyboardPreferences.load()
        XCTAssertEqual(restored.keyHeight, 52)
        XCTAssertEqual(restored.width, 0.9, accuracy: 0.001)
        XCTAssertEqual(restored.nineKeyLayout, .sidebar)
        XCTAssertEqual(restored.gestureHold, KeyboardGestureDefaults.hold)
    }

    // MARK: - 长按滑动手势与常用短语（第三轮）

    private func holdSwipe(on title: String, _ keyboard: FixtureKeyboard) throws -> HoldSwipeGestureRecognizer {
        let key = try button("key." + title, keyboard)
        return try XCTUnwrap(key.gestureRecognizers?.compactMap { $0 as? HoldSwipeGestureRecognizer }.first, "key.\(title) 缺少长按滑动识别器")
    }

    private func trigger(_ gesture: HoldSwipeGestureRecognizer, _ direction: HoldSwipeDirection, hold: TimeInterval) {
        gesture.begin()
        gesture.update(elapsed: hold + 0.01, translation: .zero)
        let translation: CGPoint
        switch direction {
        case .up: translation = CGPoint(x: 0, y: -40)
        case .down: translation = CGPoint(x: 0, y: 40)
        case .left: translation = CGPoint(x: -40, y: 0)
        case .right: translation = CGPoint(x: 40, y: 0)
        }
        gesture.update(elapsed: hold + 0.05, translation: translation)
    }

    func testHoldSwipePolicyTimingThresholdsAndDirections() {
        let policy = HoldSwipePolicy(holdDuration: 1, threshold: 28)
        // 未达到时长：不 arm、不触发。
        XCTAssertEqual(policy.outcome(elapsed: 0.5, translation: CGPoint(x: 0, y: -60), armed: false), .none)
        // 达到时长：只 arm，不因未滑动而触发。
        XCTAssertEqual(policy.outcome(elapsed: 1.02, translation: .zero, armed: false), .armed)
        XCTAssertEqual(policy.outcome(elapsed: 1.02, translation: .zero, armed: true), .none)
        // 四个方向。
        XCTAssertEqual(policy.outcome(elapsed: 1.1, translation: CGPoint(x: 0, y: -28), armed: true), .fire(.up))
        XCTAssertEqual(policy.outcome(elapsed: 1.1, translation: CGPoint(x: 0, y: 28), armed: true), .fire(.down))
        XCTAssertEqual(policy.outcome(elapsed: 1.1, translation: CGPoint(x: -28, y: 0), armed: true), .fire(.left))
        XCTAssertEqual(policy.outcome(elapsed: 1.1, translation: CGPoint(x: 28, y: 0), armed: true), .fire(.right))
        // 未达阈值 / 主方向 / 取消。
        XCTAssertNil(policy.direction(for: CGPoint(x: 12, y: 20)))
        XCTAssertEqual(policy.direction(for: CGPoint(x: 40, y: -30)), .right)
        XCTAssertEqual(policy.outcome(elapsed: 2, translation: CGPoint(x: 0, y: -60), armed: true, cancelled: true), .cancelled)
        // 有状态判定器：只触发一次，取消后不再触发。
        var tracker = HoldSwipeTracker(policy: policy)
        tracker.begin()
        XCTAssertFalse(tracker.armIfDue(elapsed: 0.4))
        XCTAssertNil(tracker.swipe(translation: CGPoint(x: 0, y: -40)))
        XCTAssertTrue(tracker.armIfDue(elapsed: 1))
        XCTAssertNil(tracker.swipe(translation: .zero))
        XCTAssertEqual(tracker.swipe(translation: CGPoint(x: 0, y: -40)), .up)
        XCTAssertNil(tracker.swipe(translation: CGPoint(x: 0, y: -60)), "只触发一次")
        tracker.begin()
        tracker.cancel()
        XCTAssertNil(tracker.swipe(translation: CGPoint(x: 0, y: -60)))
    }

    /// 删除键：3 秒上滑清空；普通点按仍然只删一个字。
    func testDeleteHoldSwipeClearsInputWithoutExtraDelete() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        keyboard.document.text = "保留"
        try typeNineKey("64426", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        let delete = try holdSwipe(on: "⌫", keyboard)
        XCTAssertEqual(delete.policy.holdDuration, KeyboardGestureDefaults.clearHold, "清空手势固定 3 秒")
        delete.begin()
        delete.update(elapsed: 2.9, translation: .zero)
        XCTAssertNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.hint" }, "未到 3 秒不能提示")
        delete.update(elapsed: 3.01, translation: .zero)
        XCTAssertNotNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.hint" }, "armed 后要提示上滑")
        attachScreenshot("iPhone-gesture-clear-hint", keyboard)
        delete.update(elapsed: 3.05, translation: CGPoint(x: 0, y: -40))
        drain(keyboard)
        XCTAssertEqual(keyboard.document.text, "")
        XCTAssertEqual(keyboard.document.deletes, 2, "只删掉已上屏的两个字，不能多删")
        XCTAssertTrue(candidateTitles(keyboard).isEmpty, "清空后候选应消失")
        // 普通点按不受影响：仍然只删一个字。
        let second = fixture()
        second.document.text = "保留"
        try tap("key.⌫", second)
        XCTAssertEqual(second.document.text, "保")
    }

    /// 回车：长按下滑换行，有组合串时只提交一次。
    func testEnterHoldSwipeInsertsNewlineOnce() throws {
        let keyboard = fixture()
        try typePinyin("nihao", keyboard)
        trigger(try holdSwipe(on: "⏎", keyboard), .down, hold: KeyboardGestureDefaults.hold)
        drain(keyboard)
        XCTAssertEqual(keyboard.document.text, "你好\n")
        // 空组合串时下滑只换行。
        let empty = fixture()
        trigger(try holdSwipe(on: "⏎", empty), .down, hold: KeyboardGestureDefaults.hold)
        drain(empty)
        XCTAssertEqual(empty.document.text, "\n")
    }

    /// 九键数字键：上滑选数字/字母大小写、下滑短语、左右移动光标。
    func testDigitHoldSwipesPickLettersPhrasesAndCursor() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        // 未达到时长不触发。
        let two = try holdSwipe(on: "2 ABC", keyboard)
        two.begin()
        two.update(elapsed: 0.9, translation: CGPoint(x: 0, y: -40))
        XCTAssertNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.digits" })
        XCTAssertEqual(keyboard.document.text, "")
        // 上滑：数字 + 大小写字母。
        trigger(two, .up, hold: KeyboardPreferences.load().gestureHold)
        XCTAssertNotNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.digits" })
        for option in ["2", "A", "B", "C", "a", "b", "c"] { XCTAssertNotNil(try button("digit.option." + option, keyboard), option) }
        settle()
        attachScreenshot("iPhone-digit-options", keyboard)
        try tap("digit.option.B", keyboard)
        XCTAssertEqual(keyboard.document.text, "B")
        XCTAssertNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.digits" })
        // 下滑：常用短语条。
        let phrases = MobilePhrases.load()
        let three = try holdSwipe(on: "3 DEF", keyboard)
        trigger(three, .down, hold: KeyboardPreferences.load().gestureHold)
        XCTAssertNotNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.phrases" })
        settle()
        attachScreenshot("iPhone-phrase-strip", keyboard)
        try tap("phrase.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "B" + phrases[0])
        XCTAssertNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "gesture.phrases" })
        // 数字 1 兼作页面键，长按上滑仍给数字与常用标点。
        let one = try holdSwipe(on: "1 · 符号", keyboard)
        trigger(one, .up, hold: KeyboardPreferences.load().gestureHold)
        XCTAssertNotNil(try button("digit.option.1", keyboard))
        XCTAssertNotNil(try button("digit.option.，", keyboard))
        try tap("gesture.close", keyboard)
        // 左右滑：移动光标。
        let before = keyboard.document.events
        let four = try holdSwipe(on: "4 GHI", keyboard)
        trigger(four, .left, hold: KeyboardPreferences.load().gestureHold)
        drain(keyboard)
        trigger(four, .right, hold: KeyboardPreferences.load().gestureHold)
        drain(keyboard)
        XCTAssertEqual(Array(keyboard.document.events.dropFirst(before.count)), ["cursor:-1", "cursor:1"])
        try tap("composition.clear", keyboard)
    }

    /// 常用短语：内置默认、清洗规则与主 App payload 接入。
    func testPhrasesDefaultsSanitizeAndImport() throws {
        XCTAssertEqual(MobilePhrases.load(), MobilePhrases.builtIn)
        let messy = "\n好的\n\n谢谢\n好的\n" + String(repeating: "长", count: MobilePhrases.maxLength + 1) + "\n" + (1...25).map { "第\($0)条" }.joined(separator: "\n")
        let cleaned = MobilePhrases.sanitize(text: messy)
        XCTAssertLessThanOrEqual(cleaned.count, MobilePhrases.limit)
        XCTAssertEqual(cleaned.first, "好的")
        XCTAssertEqual(cleaned.filter { $0 == "好的" }.count, 1)
        XCTAssertFalse(cleaned.contains { $0.count > MobilePhrases.maxLength })
        let keyboard = fixture()
        try openLegacyTools(keyboard)
        let tabs = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "tools.section" })
        tabs.selectedSegmentIndex = 3; tabs.sendActions(for: .valueChanged)
        XCTAssertNotNil(try button("tools.phrases", keyboard))
        XCTAssertNotNil(try button("tools.phrases.receive", keyboard))
        XCTAssertEqual(keyboard.importPhrases("甲\n乙\n甲\n\n丙"), 3)
        XCTAssertEqual(MobilePhrases.load(), ["甲", "乙", "丙"])
        let status = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "tools.status" })
        XCTAssertEqual(status.text, "已保存 3 条常用短语")
        XCTAssertEqual(keyboard.importPhrases("\n  \n"), 0, "空内容不覆盖")
        XCTAssertEqual(MobilePhrases.load(), ["甲", "乙", "丙"])
        attachScreenshot("iPhone-phrases-tools", keyboard)
    }

    /// 工具键从键盘移除，但顶栏 tools.open 仍能打开面板。
    func testKeyboardHasNoToolKeyEverywhere() throws {
        for layout in NineKeyLayout.allCases {
            UserDefaults.standard.set("t9", forKey: "keyboard.method")
            var preferences = KeyboardPreferences()
            preferences.nineKeyLayout = layout
            preferences.save()
            let keyboard = fixture()
            XCTAssertFalse(allViews(keyboard.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.工具" || $0.title(for: .normal) == "工具" }, "\(layout) 仍有工具键")
            try openLegacyTools(keyboard)
            XCTAssertNotNil(try button("tools.close", keyboard), "\(layout) 顶栏工具入口失效")
            try tap("tools.close", keyboard)
            XCTAssertNotNil(try button("key.5 JKL", keyboard))
            attachScreenshot("iPhone-nine-key-\(layout.rawValue)", keyboard)
        }
        UserDefaults.standard.set("handwriting", forKey: "keyboard.method")
        let hand = fixture()
        XCTAssertFalse(allViews(hand.view).compactMap { $0 as? UIButton }.contains { $0.accessibilityIdentifier == "key.工具" })
        try openLegacyTools(hand)
        XCTAssertNotNil(try button("tools.close", hand))
    }

    /// 九键侧栏底行提供 123 与 1·符号双入口；经典布局与 QWERTY 均可正常切数字页并返回。
    func testNineKeyOneKeySwitchesPagesAndNoSeparateNumbersKey() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        for layout in NineKeyLayout.allCases {
            var preferences = KeyboardPreferences()
            preferences.nineKeyLayout = layout
            preferences.save()
            let keyboard = fixture()
            if layout == .classic {
                XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.123" }, "classic 不应有独立 123")
            } else {
                XCTAssertNotNil(try button("key.123", keyboard), "sidebar 底行应提供 123 键")
            }
            try tap("key.1 · 符号", keyboard)
            XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.q" }, "\(layout) 未切到数字页")
            XCTAssertNotNil(try button("key.1", keyboard))
            XCTAssertNotNil(try button("key.ABC", keyboard))
            settle()
            attachScreenshot("iPhone-nine-key-numbers-\(layout.rawValue)", keyboard)
            try tap("key.1", keyboard)
            XCTAssertEqual(keyboard.document.text, "1")
            try tap("key.ABC", keyboard)
            XCTAssertNotNil(try button("key.2 ABC", keyboard), "\(layout) 未回到九键字母页")
            XCTAssertNil(allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.q" }, "九键字母页不应出现 QWERTY 字母")
        }
        UserDefaults.standard.removeObject(forKey: "keyboard.method")
        let qwerty = fixture()
        XCTAssertNotNil(try button("key.123", qwerty), "QWERTY 仍有 123")
    }

    // MARK: - 命令台（一个键 + 当前对象 + 算子）

    /// 短按「输入工具」现在直接进命令台——这是主路径。
    private func openCommands(_ keyboard: FixtureKeyboard) {
        try? tap("tools.open", keyboard)
        keyboard.view.setNeedsLayout()
        keyboard.view.layoutIfNeeded()
    }

    /// 旧的四格工具面板：短按进命令台，再从「更多工具」下去。
    /// 之前所有直接点「输入工具」就期待旧面板的用例，都改走这里。
    private func openLegacyTools(_ keyboard: FixtureKeyboard) throws {
        openCommands(keyboard)
        try tap("command.op.toolbox", keyboard)
        keyboard.view.setNeedsLayout()
        keyboard.view.layoutIfNeeded()
    }

    private func commandLabel(_ id: String, _ keyboard: FixtureKeyboard) -> UILabel? {
        allViews(keyboard.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == id }
    }

    private func commandOp(_ id: String, _ keyboard: FixtureKeyboard) -> UIButton? {
        allViews(keyboard.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "command.op." + id }
    }

    func testToolEntryOpensCommandSheetAndLongPressReachesLegacyPanel() throws {
        let keyboard = fixture()
        // 短按：命令台，接管原来的「输入工具」入口。
        openCommands(keyboard)
        XCTAssertNotNil(commandLabel("command.title", keyboard), "短按应打开命令台")
        XCTAssertNil(try? button("tools.section", keyboard), "命令台打开时旧面板不该同时存在")
        try tap("command.close", keyboard)
        XCTAssertNil(commandLabel("command.title", keyboard), "返回后命令台应关闭")
        XCTAssertNotNil(try? button("key.a", keyboard), "关闭后应回到键盘")
        // 长按：直达旧的四格面板，作为熟练用户的捷径保留。
        let press = SimulatedLongPress()
        keyboard.perform(NSSelectorFromString("openLegacyToolsLongPress:"), with: press)
        keyboard.view.layoutIfNeeded()
        XCTAssertNotNil(try? button("tools.section", keyboard), "长按应直达旧面板")
        XCTAssertNil(commandLabel("command.title", keyboard), "长按不该同时打开命令台")
    }

    func testCommandSheetPutsCurrentTextOnTop() throws {
        let keyboard = fixture()
        keyboard.document.text = "今天先注册广告后台"
        openCommands(keyboard)
        XCTAssertEqual(commandLabel("command.context", keyboard)?.text, "今天先注册广告后台")
        XCTAssertEqual(commandOp("copy", keyboard)?.isEnabled, true, "有文字时「复制这段」应可用")
        let ops = allViews(keyboard.view).compactMap { $0 as? UIButton }
            .filter { $0.accessibilityIdentifier?.hasPrefix("command.op.") == true }
        XCTAssertEqual(ops.first?.accessibilityIdentifier, "command.op.copy", "可用的文字算子应排在最前")
    }

    func testCommandSheetDisablesTextOperatorsWhenEmpty() throws {
        let keyboard = fixture()
        openCommands(keyboard)
        XCTAssertEqual(commandLabel("command.context", keyboard)?.text, "这里还没有可以处理的文字")
        XCTAssertEqual(commandOp("copy", keyboard)?.isEnabled, false, "没文字时不该允许复制")
        XCTAssertEqual(commandOp("feel", keyboard)?.isEnabled, true, "不需要文字的算子始终可用")
        let ops = allViews(keyboard.view).compactMap { $0 as? UIButton }
            .filter { $0.accessibilityIdentifier?.hasPrefix("command.op.") == true }
        XCTAssertEqual(ops.first?.accessibilityIdentifier, "command.op.traditional", "没文字时应先列不需要文字的算子")
    }

    func testCommandCopyWritesTheCurrentText() throws {
        UIPasteboard.general.string = ""
        let keyboard = fixture()
        keyboard.document.text = "要被复制的一段话"
        openCommands(keyboard)
        try tap("command.op.copy", keyboard)
        XCTAssertEqual(UIPasteboard.general.string, "要被复制的一段话")
        XCTAssertFalse(commandLabel("command.status", keyboard)?.text?.isEmpty ?? true, "复制后应给出状态提示")
    }

    func testCommandMoreToolsFallsBackToTheOldPanel() throws {
        let keyboard = fixture()
        openCommands(keyboard)
        try tap("command.op.toolbox", keyboard)
        XCTAssertNotNil(try? button("tools.section", keyboard), "「更多工具」应落到旧面板")
        XCTAssertNil(commandLabel("command.title", keyboard), "命令台应已收起")
    }

    func testCommandOrderingIsStableAndComplete() {
        for hasText in [true, false] {
            let first = CommandCatalog.ordered(hasText: hasText).map(\.id)
            let second = CommandCatalog.ordered(hasText: hasText).map(\.id)
            XCTAssertEqual(first, second, "同一输入必须给出同一顺序")
            XCTAssertEqual(Set(first), Set(CommandCatalog.catalog.map(\.id)), "排序不该丢算子")
            let lead = CommandCatalog.ordered(hasText: hasText).prefix { $0.needsText == hasText }
            XCTAssertFalse(lead.isEmpty, "应有一段与当前状态匹配的算子排在最前")
        }
    }

    func testCommandSnippetKeepsTheTail() {
        let long = String(repeating: "甲", count: 80)
        let snippet = CommandCatalog.snippet(long, limit: 10)
        XCTAssertTrue(snippet.hasPrefix("…"))
        XCTAssertEqual(snippet.count, 11)
        XCTAssertEqual(CommandCatalog.snippet("  短文  "), "短文")
    }

    // MARK: - P1：keyboardType / returnKeyType / 横屏游戏紧凑态

    func testKeyboardTypesPureNumberDecimalPhoneURLAndEmail() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()

        // 1) .numberPad：纯 3x4 数字盘，无顶栏，直出数字且不进中文引擎
        keyboard.document.keyboardType = .numberPad
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 393, height: keyboard.view.intrinsicContentSize.height)
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        XCTAssertLessThanOrEqual(keyboard.view.bounds.height, 235, "纯数字盘应隐藏顶栏保持紧凑")
        try tap("numpad.1", keyboard)
        try tap("numpad.3", keyboard)
        try tap("numpad.8", keyboard)
        try tap("numpad.0", keyboard)
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "138")
        XCTAssertNil(keyboard.document.markedText)

        // 逃生口：身份证含 X 等误标 .numberPad 场景可切回常规键盘
        try tap("numpad.escape", keyboard)
        XCTAssertNotNil(try button("key.2 ABC", keyboard))

        // 2) .decimalPad：新文档自动恢复数字盘且左下为小数点
        keyboard.document.text = ""
        keyboard.document.keyboardType = .decimalPad
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        try tap("numpad.1", keyboard)
        try tap("numpad..", keyboard)
        try tap("numpad.5", keyboard)
        XCTAssertEqual(keyboard.document.text, "1.5")

        // 3) .phonePad：支持 +*# 电话符号切换
        keyboard.document.text = ""
        keyboard.document.keyboardType = .phonePad
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        try tap("numpad.phoneSymbols", keyboard)
        try tap("numpad.+", keyboard)
        try tap("numpad.phoneSymbols", keyboard)
        try tap("numpad.8", keyboard)
        try tap("numpad.6", keyboard)
        XCTAssertEqual(keyboard.document.text, "+86")

        // 4) .URL 与 .emailAddress：自动切英文直出并提供 / . 或 @ . 快捷键，离开后恢复中文九键
        keyboard.document.text = ""
        keyboard.document.keyboardType = .URL
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        XCTAssertNotNil(try button("key./", keyboard))
        XCTAssertNotNil(try button("key..", keyboard))
        try tap("key.a", keyboard)
        try tap("key..", keyboard)
        XCTAssertEqual(keyboard.document.text, "a.")

        keyboard.document.text = ""
        keyboard.document.keyboardType = .emailAddress
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        XCTAssertNotNil(try button("key.@", keyboard))
        try tap("key.a", keyboard)
        try tap("key.@", keyboard)
        XCTAssertEqual(keyboard.document.text, "a@")

        keyboard.document.keyboardType = .default
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        XCTAssertNotNil(try button("key.2 ABC", keyboard), "切回普通框应恢复用户九宫格中文")
    }

    func testSecureTextEntryPrivacyIsolation() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        keyboard.document.isSecureTextEntry = true
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        XCTAssertFalse(try button("clip.open", keyboard).isEnabled, "密码框必须禁用剪贴板入口")
        try tap("key.⇧", keyboard)
        try tap("key.A", keyboard)
        try tap("key.b", keyboard)
        XCTAssertEqual(keyboard.document.text, "Ab")
        XCTAssertNil(keyboard.document.markedText, "密码框绝不能调用 setMarkedText")
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "A")
        // 离开密码框恢复常规状态
        keyboard.document.isSecureTextEntry = false
        keyboard.document.documentIdentifier = UUID()
        keyboard.textDidChange(nil)
        XCTAssertTrue(try button("clip.open", keyboard).isEnabled)
        XCTAssertNotNil(try button("key.2 ABC", keyboard))
    }

    func testReturnKeyTypeAcrossT9AndQwerty() throws {
        // QWERTY 语义动作名 vs 默认图标
        let qwerty = fixture()
        XCTAssertNotNil(try button("key.⏎", qwerty).image(for: .normal))
        for (kind, expected) in [(UIReturnKeyType.send, "发送"), (.search, "搜索"), (.go, "前往"), (.done, "完成"), (.next, "下一项")] {
            qwerty.document.returnKeyType = kind
            qwerty.textDidChange(nil)
            XCTAssertEqual(try button("key.⏎", qwerty).title(for: .normal), expected)
        }
        qwerty.document.returnKeyType = .default
        qwerty.textDidChange(nil)
        XCTAssertNotNil(try button("key.⏎", qwerty).image(for: .normal))
    }

    func testLandscapeCompactGameModeHeightSafeAreaAndWidthCap() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let keyboard = fixture()
        if #available(iOS 17.0, *) { keyboard.traitOverrides.verticalSizeClass = .compact }
        keyboard.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 59, bottom: 0, right: 59)
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 852, height: 220)
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        let t9Height = keyboard.view.intrinsicContentSize.height
        XCTAssertLessThanOrEqual(t9Height, 182.5, "横屏游戏九宫格总高应 ≤ 182pt，实测 \(t9Height)")
        keyboard.view.frame.size.height = t9Height
        keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
        let leftKey = try button("key.，", keyboard).convert(try button("key.，", keyboard).bounds, to: keyboard.view)
        let rightKey = try button("key.⌫", keyboard).convert(try button("key.⌫", keyboard).bounds, to: keyboard.view)
        XCTAssertGreaterThanOrEqual(leftKey.minX, 58.5, "横屏必须避开左侧灵动岛安全区")
        XCTAssertLessThanOrEqual(rightKey.maxX, 852 - 58.5, "横屏必须避开右侧安全区")
        XCTAssertLessThanOrEqual(rightKey.maxX - leftKey.minX, 461, "横屏九宫格内容宽必须封顶 ≤ 460pt")

        // 横屏全键盘（模拟 932pt Pro Max 横屏）：同样 ≤ 182pt、不误触发 iPad 分体、封顶 ≤ 560pt
        UserDefaults.standard.set("pinyin", forKey: "keyboard.method")
        let qwerty = fixture()
        if #available(iOS 17.0, *) {
            qwerty.traitOverrides.verticalSizeClass = .compact
            qwerty.traitOverrides.horizontalSizeClass = .regular
        }
        qwerty.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 59, bottom: 0, right: 59)
        qwerty.view.frame = CGRect(x: 0, y: 0, width: 932, height: 220)
        qwerty.view.setNeedsLayout(); qwerty.view.layoutIfNeeded()
        let qwertyH = qwerty.view.intrinsicContentSize.height
        XCTAssertLessThanOrEqual(qwertyH, 182.5, "横屏全键盘总高应 ≤ 182pt，实测 \(qwertyH)")
        let qRect = try button("key.q", qwerty).convert(try button("key.q", qwerty).bounds, to: qwerty.view)
        let pRect = try button("key.p", qwerty).convert(try button("key.p", qwerty).bounds, to: qwerty.view)
        XCTAssertGreaterThanOrEqual(qRect.minX, 58.5)
        XCTAssertLessThanOrEqual(pRect.maxX, 932 - 58.5)
        XCTAssertLessThanOrEqual(pRect.maxX - qRect.minX, 561, "横屏全键盘宽必须封顶 ≤ 560pt")

        // 横屏纯数字盘：总高 ≤ 162pt，宽 ≤ 420pt
        qwerty.document.keyboardType = .numberPad
        qwerty.document.documentIdentifier = UUID()
        qwerty.textDidChange(nil)
        qwerty.view.setNeedsLayout(); qwerty.view.layoutIfNeeded()
        XCTAssertLessThanOrEqual(qwerty.view.intrinsicContentSize.height, 162)
        let n1 = try button("numpad.1", qwerty).convert(try button("numpad.1", qwerty).bounds, to: qwerty.view)
        let n3 = try button("numpad.3", qwerty).convert(try button("numpad.3", qwerty).bounds, to: qwerty.view)
        XCTAssertLessThanOrEqual(n3.maxX - n1.minX, 421)
    }

    // MARK: - P2：KeyboardSurfaceView 双指 Rollover + 零死区 + 1-swap 纠错 + 1.5s 撤回

    func testKeyboardSurfaceRolloverZeroDeadZoneAndLiftForgiveness() throws {
        let keyboard = fixture()
        let surface = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? KeyboardSurfaceView }.first)
        XCTAssertTrue(surface.isMultipleTouchEnabled, "统一触控层必须支持多点触控")
        XCTAssertTrue(keyboard.view.isMultipleTouchEnabled, "键盘根视图必须支持多点触控")

        // 零死区：点在 q 与 w 之间的视觉缝隙，仍能准确吸附到最近按键
        let qBtn = try button("key.q", keyboard)
        let wBtn = try button("key.w", keyboard)
        let qFrame = qBtn.convert(qBtn.bounds, to: surface)
        let wFrame = wBtn.convert(wBtn.bounds, to: surface)
        let gapPoint = CGPoint(x: (qFrame.maxX + wFrame.minX) / 2, y: qFrame.midY)
        XCTAssertNotNil(surface.keyButton(at: gapPoint), "按键缝隙不应是触控死区")

        // 0ms 按下放大气泡：单字母窄键弹出且位于键顶上方，松手即隐藏
        surface.showCallout(for: qBtn)
        let callout = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "key.callout" })
        XCTAssertFalse(callout.isHidden, "单字母按下应 0ms 弹出放大气泡")
        surface.hideCallout()
        XCTAssertTrue(callout.isHidden)

        // 纯状态机确定性验证：双指 Rollover 严序 + 18pt 抬手容差
        var rollover = RolloverTouchEngine<Int, String>()
        let rects = [
            KeyHitRect(id: "n", frame: CGRect(x: 0, y: 0, width: 34, height: 46)),
            KeyHitRect(id: "i", frame: CGRect(x: 40, y: 0, width: 34, height: 46)),
        ]
        var emitted: [String] = []
        // 手指 1 按下 "n"
        let b1 = rollover.began(touchID: 1, at: CGPoint(x: 17, y: 23), in: rects)
        XCTAssertEqual(b1.pressedKey, "n")
        XCTAssertTrue(b1.rolloverCommits.isEmpty)
        // 手指 1 尚未抬起，手指 2 按下 "i"（甚至落在缝隙偏右 38pt 处）→ 立刻先结算 "n"，0ms 激活 "i"
        let b2 = rollover.began(touchID: 2, at: CGPoint(x: 38, y: 23), in: rects)
        emitted.append(contentsOf: b2.rolloverCommits)
        XCTAssertEqual(b2.rolloverCommits, ["n"], "双指滚键必须先结算手指 1 的 n")
        XCTAssertEqual(b2.pressedKey, "i")
        // 手指 2 抬手时轻微滑出 "i" 上边缘 12pt（在 18pt 容差内）→ 仍准确提交 "i"
        let e2 = rollover.ended(touchID: 2, at: CGPoint(x: 56, y: -12), in: rects)
        if let c = e2.committedKey { emitted.append(c) }
        // 手指 1 最后抬起 → 已通过 Rollover 提交，绝不重复触发
        let e1 = rollover.ended(touchID: 1, at: CGPoint(x: 17, y: 23), in: rects)
        XCTAssertNil(e1.committedKey)
        XCTAssertEqual(emitted, ["n", "i"], "高速交替输入严格保序且零吞键")
    }

    func testPinyinOneSwapTranspositionAndBackspaceAfterCommit() throws {
        let keyboard = fixture()
        // 1-swap 纠错：输入 nihoa 应把「你好」救回首位候选
        try typePinyin("nihoa", keyboard)
        XCTAssertTrue(candidateTitles(keyboard).prefix(3).contains("你好"),
                      "nihoa 应通过 1-swap 纠错出「你好」，实际：\(candidateTitles(keyboard).prefix(5))")
        try tap("composition.clear", keyboard)

        // 邻键误触纠错：输入 nihap（o 偏按成相邻键 p）应救回「你好」
        try typePinyin("nihap", keyboard)
        XCTAssertTrue(candidateTitles(keyboard).prefix(3).contains("你好"),
                      "nihap 应通过邻键纠错出「你好」，实际：\(candidateTitles(keyboard).prefix(5))")
        try tap("composition.clear", keyboard)

        // 上屏后按退格 = 普通删除 1 个字，绝不撤回成旧组合态/旧候选（全拼）
        try typePinyin("nihao", keyboard)
        XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), "你好")
        try tap("key.空格", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "你", "上屏后退格应只删最后一个字，不能整词撤回")
        XCTAssertFalse(candidateTitles(keyboard).contains("你好"), "上屏后退格不应恢复旧候选")
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "", "继续退格才删掉剩余的字")

        // T9 上屏后同样只删 1 个字，不退回九键组合态
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let t9 = fixture()
        try typeNineKey("64426", t9)
        XCTAssertEqual(try button("candidate.0", t9).title(for: .normal), "你好")
        try tap("key.空格", t9)
        XCTAssertEqual(t9.document.text, "你好")
        try tap("key.⌫", t9)
        XCTAssertEqual(t9.document.text, "你", "T9 上屏后退格应只删最后一个字，不能撤回回组合态")
        XCTAssertFalse(candidateTitles(t9).contains("你好"), "T9 上屏后退格不应恢复旧候选")
    }

    func testEmojiPinyinCandidatesAndEmojiPanel() throws {
        let keyboard = fixture()
        // 拼音候选栏直接出表情，且出现在首屏（不会被 60 条候选上限截掉）
        try typePinyin("daxiao", keyboard)
        let titles = candidateTitles(keyboard)
        XCTAssertTrue(titles.prefix(10).contains("😄"), "daxiao 候选首屏应有「😄」，实际：\(titles.prefix(12))")
        let index = try XCTUnwrap(titles.firstIndex(of: "😄"))
        try tap("candidate.\(index)", keyboard)
        XCTAssertEqual(keyboard.document.text, "😄")
        try tap("key.⌫", keyboard)
        XCTAssertEqual(keyboard.document.text, "", "表情上屏后退格同样应普通删除")

        // 表情面板：分类网格与颜文字都在，点表情可上屏
        try tap("faces.open", keyboard)
        let tabs = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? UISegmentedControl }.first { $0.accessibilityIdentifier == "tools.section" })
        XCTAssertEqual(tabs.selectedSegmentIndex, 1)
        XCTAssertNotNil(try button("faces.category.1", keyboard))
        try tap("faces.category.1", keyboard)
        try tap("face.1.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "😀")
        // 最后一个分类是颜文字，仍然保留
        let lastCategory = 1 + EmojiCatalog.categories.count
        XCTAssertNotNil(try button("faces.category.\(lastCategory)", keyboard))
    }

    func testPinyinDirectSymbolCandidatesPrioritized() throws {
        let keyboard = fixture()
        let cases: [(String, String)] = [
            ("douhao", "，"), ("juhao", "。"), ("pozhehao", "——"),
            ("xiangshang", "↑"), ("xiangxia", "↓"), ("xiangzuo", "←"), ("xiangyou", "→"),
            ("zuobian", "←"), ("youbian", "→"), ("shangbian", "↑"), ("xiabian", "↓"),
            ("jiahao", "+"), ("jianhao", "-"), ("chenghao", "×"), ("chuhao", "÷"), ("baifenhao", "%"),
        ]
        for (input, glyph) in cases {
            keyboard.document.text = ""
            try typePinyin(input, keyboard)
            XCTAssertEqual(try button("candidate.0", keyboard).title(for: .normal), glyph,
                           "\(input) 首选应为「\(glyph)」，实际：\(candidateTitles(keyboard).prefix(6))")
            try tap("candidate.0", keyboard)
            XCTAssertEqual(keyboard.document.text, glyph, "\(input) 选中应上屏「\(glyph)」")
        }
    }

    /// 精确全拼不混入离谱错拼音候选：符号名查询去噪 + 用户高频字不再把 的/一/以 拼成首选。
    func testPinyinWrongReadingNoiseSuppressed() throws {
        let keyboard = fixture()
        let exactCases: [(input: String, first: String, banned: [String])] = [
            ("douhao", "，", ["多好", "多哈"]),
            ("juhao", "。", ["举报", "记号"]),
            ("shangbian", "↑", ["上班", "双边"]),
            ("xiabian", "↓", ["下班", "西边"]),
            ("zuobian", "←", ["主编", "走遍", "作弊"]),
            ("youbian", "→", ["有伴", "淤斑"]),
            ("ci", "此", ["的"]),
            ("diyi", "第一", ["的一"]),
        ]
        for (input, first, banned) in exactCases {
            keyboard.document.text = ""
            try typePinyin(input, keyboard)
            let titles = candidateTitles(keyboard)
            XCTAssertEqual(titles.first, first, "\(input) 首选应为 \(first)，实际：\(titles.prefix(8))")
            for word in banned {
                XCTAssertFalse(titles.contains(word), "\(input) 不应出现错拼音词 \(word)：\(titles.prefix(12))")
            }
            if input == "shangbian" { XCTAssertTrue(titles.contains("上边"), "\(titles.prefix(12))") }
            if input == "xiabian" { XCTAssertTrue(titles.contains("下边"), "\(titles.prefix(12))") }
            if input == "zuobian" { XCTAssertTrue(titles.contains("左边"), "\(titles.prefix(12))") }
            if input == "youbian" { XCTAssertTrue(titles.contains("右边"), "\(titles.prefix(12))") }
            try tap("composition.clear", keyboard)
        }
        keyboard.document.text = ""
        try typePinyin("deyi", keyboard)
        let deyi = candidateTitles(keyboard)
        XCTAssertTrue(["得以", "得意"].contains(deyi.first ?? ""), "deyi 首选应为 得以/得意，实际：\(deyi.prefix(8))")
        XCTAssertFalse(deyi.contains("的以"), "deyi 不应出现 的以：\(deyi.prefix(12))")
        XCTAssertFalse(deyi.contains("的一"), "deyi 不应出现 的一：\(deyi.prefix(12))")
    }

    // MARK: - 阶段 1：L1 固定品牌键 + L2 4×2 抽屉 + 前端「定制工具栏」增删改序

    func testL1BrandDrawerAndCustomizableToolbarAddRemoveReorder() throws {
        let keyboard = fixture()
        // L1 顶栏：左侧固定品牌键 + 默认 5 颗可定制纯图标圆钮，不重叠且不越界
        let brand = try button("drawer.open", keyboard)
        let dock = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "layout.drag" })
        for width: CGFloat in [320, 375, 393, 430] {
            keyboard.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboard.view.intrinsicContentSize.height)
            keyboard.view.setNeedsLayout(); keyboard.view.layoutIfNeeded()
            let brandFrame = brand.convert(brand.bounds, to: keyboard.view)
            let dockFrame = dock.convert(dock.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(brandFrame.minX, 0)
            XCTAssertLessThanOrEqual(brandFrame.maxX, dockFrame.minX + 0.5, "宽度 \(Int(width)) 品牌键与快捷栏重叠")
            XCTAssertLessThanOrEqual(dockFrame.maxX, width + 0.5, "宽度 \(Int(width)) 快捷栏右越界")
        }
        // 默认 5 颗入口都在顶栏
        for entry in ToolbarEntryID.defaultPinned {
            XCTAssertNotNil(try button(entry.accessibilityID, keyboard))
        }

        // 输入态品牌键与快捷栏同时让位给候选条，清空后恢复
        try typePinyin("nihao", keyboard)
        XCTAssertTrue(brand.isHidden)
        XCTAssertTrue(dock.isHidden)
        try tap("composition.clear", keyboard)
        XCTAssertFalse(brand.isHidden)
        XCTAssertFalse(dock.isHidden)

        // 点品牌键展开 L2 4×2 抽屉，验证键盘选择子面板与定制工具栏入口
        try tap("drawer.open", keyboard)
        XCTAssertNotNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.drawer" })
        try tap("drawer.tile.methodPicker", keyboard)
        XCTAssertNotNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "drawer.methodPicker" })
        try tap("drawer.method.t9", keyboard)
        XCTAssertNotNil(try button("key.2 ABC", keyboard), "从抽屉切到九宫格应立刻生效")

        // 打开「定制工具栏」：移除、添加、改序、上限 6、清空到 0、重置默认
        try tap("drawer.open", keyboard)
        try tap("drawer.tile.customizeToolbar", keyboard)
        let customizer = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? ToolbarCustomizerPanel }.first)

        // 移除 translate（5 → 4）
        try tap("customizer.pinned.translate", keyboard)
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries.count, 4)
        XCTAssertFalse(KeyboardPreferences.load().toolbarEntries.contains(.translate))

        // 添加 handwriting 与 fileTransfer（4 → 6 上限），再点 traditional 应被上限拦截
        try tap("customizer.add.handwriting", keyboard)
        try tap("customizer.add.fileTransfer", keyboard)
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries.count, 6)
        try tap("customizer.add.traditional", keyboard)
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries.count, 6, "顶栏固定数不得超过 6")

        // 拖拽改序：把第 0 个移到第 2 个，顺序实时落盘并同步到 L1
        let beforeMove = KeyboardPreferences.load().toolbarEntries
        XCTAssertTrue(customizer.movePinned(from: 0, to: 2))
        let afterMove = KeyboardPreferences.load().toolbarEntries
        XCTAssertEqual(afterMove[2], beforeMove[0])
        XCTAssertEqual(afterMove[0], beforeMove[1])

        // 全部移除到 0 个：dock 隐藏但品牌键常驻，不会锁死用户
        for item in afterMove {
            try tap("customizer.pinned." + item.rawValue, keyboard)
        }
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries, [])
        XCTAssertTrue(dock.isHidden)
        XCTAssertFalse(brand.isHidden)

        // 重置恢复默认 5 项，点完成关闭面板
        try tap("customizer.reset", keyboard)
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries, ToolbarEntryID.defaultPinned)
        try tap("customizer.done", keyboard)
        XCTAssertNil(allViews(keyboard.view).first { $0.accessibilityIdentifier == "toolbar.customizer" })
    }

    // MARK: - 阶段 2：宿主 App 完整设置页 + 静默双通道配置同步

    func testHostSettingsDualChannelConfigSyncAppGroupAndPasteboard() throws {
        // 保存并恢复全局通道注入点与主题状态
        let origGroup = KeyboardConfigSync.sharedDefaultsProvider
        let origHasPB = KeyboardConfigSync.pasteboardHasConfig
        let origReadPB = KeyboardConfigSync.pasteboardRead
        let origWritePB = KeyboardConfigSync.pasteboardWrite
        let origColorway = LianaPalette.colorway
        let origEffect = KeyEffectSettings.current
        let origBilingual = BilingualSettings.isOn
        let suiteName = "dev.liana.test.sync.\(UUID().uuidString)"
        let fakeGroup = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            KeyboardConfigSync.sharedDefaultsProvider = origGroup
            KeyboardConfigSync.pasteboardHasConfig = origHasPB
            KeyboardConfigSync.pasteboardRead = origReadPB
            KeyboardConfigSync.pasteboardWrite = origWritePB
            fakeGroup.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removeObject(forKey: KeyboardConfigSync.lastAppliedKey)
            LianaPalette.colorway = origColorway
            KeyEffectSettings.current = origEffect
            BilingualSettings.isOn = origBilingual
        }

        // 1) 通道 1（App Group）：宿主发布全量配置快照，键盘静默吸收且自动去重
        UserDefaults.standard.removeObject(forKey: KeyboardConfigSync.lastAppliedKey)
        KeyboardConfigSync.sharedDefaultsProvider = { fakeGroup }
        let keyboard = fixture()

        let snap1 = KeyboardConfigSnapshot(
            updatedAt: 5000.0,
            appearance: 2,
            colorway: LianaColorway.pine.rawValue,
            keyEffect: KeyEffect.ink.rawValue,
            keyHeight: 54,
            nineKeyLayout: "classic",
            inlineMarkedText: false,
            symbolRows: ["!@#$%", "^&*()", ".,?"],
            toolbarEntries: [ToolbarEntryID.voice.rawValue, ToolbarEntryID.clipboard.rawValue],
            bilingualOn: true
        )
        XCTAssertEqual(KeyboardConfigSync.publish(snap1), .appGroup)
        XCTAssertEqual(keyboard.applySyncedConfigIfAvailable(allowPasteboard: false), .appGroup)
        XCTAssertEqual(LianaPalette.colorway, .pine)
        XCTAssertEqual(KeyEffectSettings.current, .ink)
        XCTAssertEqual(KeyboardPreferences.load().keyHeight, 54)
        XCTAssertEqual(KeyboardPreferences.load().nineKeyLayout, .classic)
        XCTAssertFalse(KeyboardPreferences.load().inlineMarkedText)
        XCTAssertEqual(KeyboardPreferences.load().toolbarEntries, [.voice, .clipboard])
        XCTAssertTrue(BilingualSettings.isOn)
        XCTAssertEqual(keyboard.overrideUserInterfaceStyle, .dark)
        // 去重：同一时间戳不重复应用
        XCTAssertNil(keyboard.applySyncedConfigIfAvailable(allowPasteboard: false))

        // 2) 通道 2（个人重签无 App Group → 专属 UTI 剪贴板降级）：局部配色同步不覆盖其他手感项
        var fakePB: Data?
        KeyboardConfigSync.sharedDefaultsProvider = { nil }
        KeyboardConfigSync.pasteboardHasConfig = { fakePB != nil }
        KeyboardConfigSync.pasteboardRead = { fakePB }
        KeyboardConfigSync.pasteboardWrite = { fakePB = $0 }

        let partial = KeyboardConfigSnapshot(updatedAt: 5010.0, colorway: LianaColorway.celadon.rawValue)
        XCTAssertEqual(KeyboardConfigSync.publish(partial), .pasteboard)
        // 无完全访问时不触碰剪贴板
        XCTAssertNil(keyboard.applySyncedConfigIfAvailable(allowPasteboard: false))
        // 有完全访问时静默吸收局部配色，且保留之前同步过来的 keyHeight=54
        XCTAssertEqual(keyboard.applySyncedConfigIfAvailable(allowPasteboard: true), .pasteboard)
        XCTAssertEqual(LianaPalette.colorway, .celadon)
        XCTAssertEqual(KeyboardPreferences.load().keyHeight, 54, "局部快照不得覆盖未包含的手感项")

        // 3) 宿主完整设置页正常加载并渲染核心控件
        let hostSettings = KeyboardSettingsViewController()
        hostSettings.loadViewIfNeeded()
        hostSettings.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        hostSettings.view.layoutIfNeeded()
        let ids = Set(allViews(hostSettings.view).compactMap(\.accessibilityIdentifier))
        XCTAssertTrue(ids.isSuperset(of: [
            "host.settings.appearance",
            "host.settings.colorways",
            "host.settings.keyHeight",
            "host.settings.markedText",
            "host.settings.saveSymbols",
            "host.settings.saveCloud",
        ]))
    }

    /// 四层 UI 框架防回归专项断言：
    /// 1. Layer 1 顶栏与 Layer 2 键区严格物理分离、零重叠；
    /// 2. 候选栏与候选词按钮及全部祖先视图零 `layer.mask`；
    /// 3. 空闲/候选/联想/验证码三槽严格互斥（任意时刻可见数 == 1），无任何兄弟/浮层遮挡 `candidate.0`；
    /// 4. 顶行字母放大气泡、底部提示条、展开候选与抽屉面板均严格裁切在 Layer 2 `bodyStage` 内，物理无法触及候选词；
    /// 5. 候选项从多到少变化（60 → 3）与多宽度切换下零布局遮挡与零负宽折叠。
    func testCandidateBarZeroOcclusionZeroMaskAndLayerIsolation() throws {
        defer { VerificationCodeStore.clear() }

        func isEffectivelyVisible(_ view: UIView) -> Bool {
            var cursor: UIView? = view
            while let v = cursor {
                if v.isHidden || v.alpha < 0.01 { return false }
                cursor = v.superview
            }
            return !view.bounds.isEmpty
        }

        func isRelated(_ a: UIView, _ b: UIView) -> Bool {
            a === b || a.isDescendant(of: b) || b.isDescendant(of: a)
        }

        func assertCandidateUnobstructed(_ keyboard: FixtureKeyboard, context: String) throws {
            keyboard.view.setNeedsLayout()
            keyboard.view.layoutIfNeeded()
            let header = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.header" })
            let body = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.body" })
            let headerRect = header.convert(header.bounds, to: keyboard.view)
            let bodyRect = body.convert(body.bounds, to: keyboard.view)
            XCTAssertLessThanOrEqual(headerRect.maxY, bodyRect.minY + 0.5, "\(context): Layer 1 与 Layer 2 不得重叠")
            XCTAssertTrue(header.clipsToBounds, "\(context): headerBar 必须 clipsToBounds")
            XCTAssertTrue(body.clipsToBounds, "\(context): bodyStage 必须 clipsToBounds")

            // 单态互斥检查：idle / candidates / otp 三槽恰好仅 candidateSlot 可见
            let idleSlot = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.header.idle" })
            let candSlot = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.header.candidates" })
            let otpSlot = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.header.otp" })
            XCTAssertTrue(idleSlot.isHidden && !idleSlot.isUserInteractionEnabled, "\(context): 候选态下 idleSlot 必须完全隐藏并禁交互")
            XCTAssertFalse(candSlot.isHidden, "\(context): 候选态下 candidateSlot 必须可见")
            XCTAssertTrue(otpSlot.isHidden && !otpSlot.isUserInteractionEnabled, "\(context): 候选态下 otpSlot 必须完全隐藏让位")

            let scroll = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "candidates.scroll" })
            XCTAssertFalse(scroll is UIScrollView, "\(context): Layer 1 候选视口不得使用 UIScrollView，彻底免疫 iOS 26 Liquid Glass 顶边模糊口袋")
            XCTAssertTrue(
                allViews(header).allSatisfy { !($0 is UIScrollView) },
                "\(context): Layer 1 KeyboardHeaderBar 内严禁出现任何 UIScrollView"
            )
            if #available(iOS 26.0, *) {
                for sv in allViews(keyboard.view).compactMap({ $0 as? UIScrollView }) {
                    XCTAssertTrue(sv.topEdgeEffect.isHidden, "\(context): Layer 2 UIScrollView 必须关闭 topEdgeEffect")
                    XCTAssertTrue(sv.leftEdgeEffect.isHidden, "\(context): Layer 2 UIScrollView 必须关闭 leftEdgeEffect")
                    XCTAssertTrue(sv.bottomEdgeEffect.isHidden, "\(context): Layer 2 UIScrollView 必须关闭 bottomEdgeEffect")
                    XCTAssertTrue(sv.rightEdgeEffect.isHidden, "\(context): Layer 2 UIScrollView 必须关闭 rightEdgeEffect")
                }
            }
            let first = try button("candidate.0", keyboard)
            XCTAssertFalse(first.isHidden, "\(context): candidate.0 必须可见")

            // 祖先链路零不明 layer.mask
            var cursor: UIView? = first
            while let v = cursor {
                XCTAssertNil(v.layer.mask, "\(context): 候选词祖先 \(type(of: v)) 不得挂 layer.mask")
                cursor = v.superview
            }

            let firstRect = first.convert(first.bounds, to: keyboard.view)
            let scrollRect = scroll.convert(scroll.bounds, to: keyboard.view)
            XCTAssertGreaterThanOrEqual(firstRect.height, 44, "\(context): candidate.0 触控高 ≥ 44pt")
            XCTAssertGreaterThanOrEqual(firstRect.minX, 10, "\(context): candidate.0 左侧应避开 iOS 26 圆角区域")
            XCTAssertTrue(scrollRect.insetBy(dx: -1, dy: -1).contains(firstRect), "\(context): candidate.0 必须完整落在 candidateScroll 可见区内")

            // 遍历整棵视图树：绝不能有任何无关的可见视图与 candidate.0 区域相交
            for other in allViews(keyboard.view) {
                guard !isRelated(other, first), isEffectivelyVisible(other) else { continue }
                let otherRect = other.convert(other.bounds, to: keyboard.view)
                let overlap = otherRect.intersection(firstRect)
                let overlaps = !overlap.isNull && overlap.width > 0.5 && overlap.height > 0.5
                XCTAssertFalse(
                    overlaps,
                    "\(context): 发现未知视图 \(type(of: other))(\(other.accessibilityIdentifier ?? "nil")) frame=\(otherRect) 遮挡 candidate.0 \(firstRect)"
                )
            }
        }

        // 1) 待用验证码存在时：空闲显示 OTP，一旦开始打字立刻让位给候选词，零遮挡
        VerificationCodeStore.save(code: "829401")
        let keyboard = fixture()
        keyboard.checkPendingOTP()
        keyboard.view.layoutIfNeeded()
        let otpSlot = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "keyboard.header.otp" })
        XCTAssertFalse(otpSlot.isHidden, "空闲且有待用验证码时应显示 otpSlot")

        // 先打单字母 n（产生 60 个候选），再打 ihao（收敛为少量词），验证隐藏池零冲突且零遮挡
        try typePinyin("n", keyboard)
        try assertCandidateUnobstructed(keyboard, context: "qwerty-n-with-otp")
        try typePinyin("ihao", keyboard)
        try assertCandidateUnobstructed(keyboard, context: "qwerty-nihao-with-otp")

        // 2) 顶行字母键按下弹出放大气泡时：气泡严格落在 Layer 2C transientLayer，绝不覆盖 candidate.0
        let surface = try XCTUnwrap(allViews(keyboard.view).compactMap { $0 as? KeyboardSurfaceView }.first)
        let qBtn = try button("key.q", keyboard)
        surface.showCallout(for: qBtn)
        let callout = try XCTUnwrap(allViews(keyboard.view).first { $0.accessibilityIdentifier == "key.callout" })
        XCTAssertFalse(callout.isHidden)
        try assertCandidateUnobstructed(keyboard, context: "qwerty-with-top-row-callout")
        surface.hideCallout()

        // 3) 展开多行候选面板时：面板仅覆盖 Layer 2B，顶部候选栏依然零遮挡
        try tap("candidates.expand", keyboard)
        try assertCandidateUnobstructed(keyboard, context: "qwerty-expanded-candidates")
        try tap("candidates.expand", keyboard)

        // 4) 多宽度验证（320 / 375 / 393 / 430）+ 深浅色
        for width: CGFloat in [320, 375, 393, 430] {
            keyboard.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboard.view.intrinsicContentSize.height)
            try assertCandidateUnobstructed(keyboard, context: "qwerty-width-\(Int(width))")
        }

        // 5) 选中候选词进入链式联想态：同样零遮挡且保留左侧松萝抽屉键
        try tap("candidate.0", keyboard)
        XCTAssertEqual(keyboard.document.text, "你好")
        if let pred0 = allViews(keyboard.view).compactMap({ $0 as? UIButton }).first(where: { $0.accessibilityIdentifier == "candidate.0" && !$0.isHidden }) {
            XCTAssertFalse(pred0.title(for: .normal)?.isEmpty ?? true)
            try assertCandidateUnobstructed(keyboard, context: "qwerty-predictions")
        }

        // 6) 九宫格侧栏 + 暗色模式：零遮挡
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let t9 = fixture()
        t9.overrideUserInterfaceStyle = .dark
        try typeNineKey("64426", t9)
        try assertCandidateUnobstructed(t9, context: "t9-dark-candidates")
    }

    /// 真实坐标 hitTest 回归：九宫格输入 726（san/ran/pan）时点左栏 `ran`，
    /// 绝不允许被 KeyboardSurfaceView 过期缓存劫持到隐藏的「，/。」标点键导致误上屏 san，
    /// 同时验证多字词组 726468（ran + hou → 然后）连续锁音与退格逐级解锁全链路。
    func testT9SyllableSelectionRealHitTestAndMultiSyllablePhrase() throws {
        UserDefaults.standard.set("t9", forKey: "keyboard.method")
        let t9 = fixture()
        t9.view.layoutIfNeeded()

        // 1) 空闲态先在左栏标点区域做一次真实 hitTest，主动预热 KeyboardSurfaceView 缓存（复现旧版真机触发条件）
        let surface = try XCTUnwrap(allViews(t9.view).compactMap { $0 as? KeyboardSurfaceView }.first)
        let commaKey = try button("key.，", t9)
        let commaCenterInView = commaKey.convert(CGPoint(x: commaKey.bounds.midX, y: commaKey.bounds.midY), to: t9.view)
        _ = t9.view.hitTest(commaCenterInView, with: nil)

        // 2) 键入 726（san / ran / pan / pao）
        try typeNineKey("726", t9)
        t9.view.layoutIfNeeded()
        XCTAssertTrue(t9.document.text.isEmpty, "输入 726 组合阶段不应有任何误上屏")

        // 中文 T9 候选首屏绝不能出现纯 ASCII 噪声（san / santa / sa）
        let visibleCands = allViews(t9.view).compactMap { $0 as? CandidateChipButton }
            .filter { !$0.isHidden }
            .compactMap { $0.title(for: .normal) }
        XCTAssertFalse(visibleCands.isEmpty)
        XCTAssertTrue(visibleCands.allSatisfy { !$0.unicodeScalars.allSatisfy(\.isASCII) },
                      "中文 T9 候选不得混入纯 ASCII 噪声：\(visibleCands)")

        // 3) 真实坐标命中左栏 `t9.syl.ran`：必须命中 ran 按钮本身，绝不能命中 KeyboardSurfaceView 或隐藏标点键！
        let ranBtn = try button("t9.syl.ran", t9)
        let ranCenterInView = ranBtn.convert(CGPoint(x: ranBtn.bounds.midX, y: ranBtn.bounds.midY), to: t9.view)
        let hitView = t9.view.hitTest(ranCenterInView, with: nil)
        XCTAssertTrue(hitView === ranBtn, "点击 ran 真实坐标必须命中 t9.syl.ran 本身，而非 \(String(describing: hitView))")
        XCTAssertFalse(hitView === surface, "KeyboardSurfaceView 绝不能劫持左栏音节触摸")

        // 触发真实命中的按钮：绝不能把 san / 三 误录入，候选应立刻切为 ran 的字，且 markedText 变为 ran
        (hitView as? UIButton)?.sendActions(for: .touchUpInside)
        drain(t9)
        XCTAssertEqual(t9.document.text, "", "点击 ran 筛选音节绝不能触发上屏（旧 bug 会把 san/三 误录）")
        XCTAssertEqual(t9.document.markedText, "ran", "锁定 ran 后内联拼音应立即切为 ran")
        let cand0AfterRan = try button("candidate.0", t9).title(for: .normal) ?? ""
        XCTAssertNotEqual(cand0AfterRan, "三", "锁定 ran 后首选不能仍是 san 的「三」")
        XCTAssertTrue(["然", "染", "燃", "冉"].contains(cand0AfterRan), "锁定 ran 后首选应为 ran 同音字，实际=\(cand0AfterRan)")

        // 左栏空白区域也必须放行给 UIScrollView（确保音节栏可流畅上下滑动）
        let sylScroll = try XCTUnwrap(allViews(t9.view).first { $0.accessibilityIdentifier == "t9.syllables" } as? UIScrollView)
        let scrollEdgePt = sylScroll.convert(CGPoint(x: 2, y: 2), to: t9.view)
        let scrollHit = t9.view.hitTest(scrollEdgePt, with: nil)
        XCTAssertTrue(scrollHit === sylScroll || scrollHit?.isDescendant(of: sylScroll) == true,
                      "左栏滚动容器触摸应由 t9SyllableScroll 原生接管，实际=\(String(describing: scrollHit))")

        // 4) 词组多音节连续锁音：在已锁 ran 基础上继续键入 468（构成 726468 = ranhou）
        try typeNineKey("468", t9)
        t9.view.layoutIfNeeded()
        let locked0 = try button("t9.locked.0", t9)
        XCTAssertEqual(locked0.title(for: .normal), "ran ×", "多音节词组应展示已锁前缀 ran 胶囊")
        let houBtn = try button("t9.syl.hou", t9)
        let houCenter = houBtn.convert(CGPoint(x: houBtn.bounds.midX, y: houBtn.bounds.midY), to: t9.view)
        let houHit = t9.view.hitTest(houCenter, with: nil)
        XCTAssertTrue(houHit === houBtn, "第二音节 hou 也必须经真实坐标直达 t9.syl.hou")
        (houHit as? UIButton)?.sendActions(for: .touchUpInside)
        drain(t9)
        XCTAssertEqual(try button("candidate.0", t9).title(for: .normal), "然后", "连续锁定 ran + hou 后首选应为「然后」")
        XCTAssertEqual(t9.document.text, "", "锁定多音节过程中绝不提前上屏")

        // 5) 退格逐级解锁：第一次退格只解 hou，不删数字 8
        try tap("key.⌫", t9)
        XCTAssertEqual(t9.document.text, "")
        XCTAssertNotNil(allViews(t9.view).first { $0.accessibilityIdentifier == "t9.locked.0" && !$0.isHidden },
                        "第一次退格应只解锁 hou，保留首音节锁 ran")
    }

}

/// 长按手势的 state 是只读的，测试里用子类把它变成可写的。
private final class SimulatedLongPress: UILongPressGestureRecognizer {
    var phase: UIGestureRecognizer.State = .began
    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }
}
