// Liana Windows 核心逻辑 + 真实 Rust FFI 端到端回归测试
// 可在 macOS/Linux (clang++) 与 Windows (MSVC) 上直接编译并链接 libliana_ffi 运行。
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "config.h"
#include "ime_core.h"
#include "theme_palette.h"

namespace {

int g_failed = 0;
int g_passed = 0;

void Check(bool cond, const char* expr, int line) {
    if (cond) {
        ++g_passed;
    } else {
        ++g_failed;
        std::fprintf(stderr, "  FAIL [line %d]: %s\n", line, expr);
    }
}

#define EXPECT(expr) Check((expr), #expr, __LINE__)

liana::KeyEvent MakeChar(char ch, double t = 1.0, bool repeat = false) {
    liana::KeyEvent ev;
    ev.code = liana::KeyCode::kChar;
    ev.ch = ch;
    ev.vk = static_cast<uint32_t>(ch);
    ev.is_repeat = repeat;
    ev.now_sec = t;
    ev.unix_sec = 1700000000ULL + static_cast<uint64_t>(t);
    return ev;
}

liana::KeyEvent MakeKey(liana::KeyCode code, double t = 1.0, bool shift = false) {
    liana::KeyEvent ev;
    ev.code = code;
    ev.shift = shift;
    ev.now_sec = t;
    ev.unix_sec = 1700000000ULL + static_cast<uint64_t>(t);
    return ev;
}

void TestJsonParsing() {
    const std::string comp_json =
        R"({"mode":"pinyin","raw":"nihao","preedit":"ni hao","englishLike":false,"candidates":[)"
        R"({"text":"\u4f60\u597d","consumed":5,"kind":"sentence","comment":"ni hao","reading":"exact"},)"
        R"({"text":"\uD83D\uDE00","consumed":5,"kind":"emoji","comment":"smile"}]})";
    const auto comp = liana::ParseCompositionJson(comp_json);
    EXPECT(comp.mode == "pinyin");
    EXPECT(comp.raw == "nihao");
    EXPECT(comp.preedit == "ni hao");
    EXPECT(!comp.english_like);
    EXPECT(comp.candidates.size() == 2);
    EXPECT(comp.candidates[0].text == "\xE4\xBD\xA0\xE5\xA5\xBD");  // 你好
    EXPECT(comp.candidates[0].reading == "exact");
    EXPECT(comp.candidates[1].text == "\xF0\x9F\x98\x80");          // 😀 (UTF-16 surrogate pair decoded!)
    EXPECT(comp.candidates[1].comment == "smile");

    const auto stats = liana::ParseDictStatsJson(
        R"({"keys":12345,"entries":67890,"hasLm":true,"lmEntries":99999})");
    EXPECT(stats.keys == 12345);
    EXPECT(stats.entries == 67890);
    EXPECT(stats.has_lm);
    EXPECT(stats.lm_entries == 99999);

    const auto report = liana::ParseImportReportJson(
        R"({"total":10,"imported":8,"skipped":2,"errors":["line 3 bad","line 9 bad"]})");
    EXPECT(report.total == 10);
    EXPECT(report.imported == 8);
    EXPECT(report.skipped == 2);
    EXPECT(report.errors.size() == 2);
}

void TestConfigAndTheme() {
    liana::LianaConfig def;
    EXPECT(def.mode == "pinyin");
    EXPECT(def.target_language == "off");
    EXPECT(def.predictions_enabled);
    EXPECT(!def.prediction_digit_select);
    EXPECT(def.page_size == 9);

    def.mode = "flypy";
    def.traditional = true;
    def.target_language = "en";
    def.page_size = 99;  // 应被裁剪为 9
    def.font_size = 5;   // 应被裁剪为 13
    def.colorway = "celadon";
    def.theme = "dark";
    def.horizontal_candidates = false;
    def.show_translation_line = true;
    def.translation_lang = "ja";

    const std::string ini = liana::SerializeConfigIni(def);
    const auto parsed = liana::ParseConfigIni(ini);
    EXPECT(parsed.mode == "flypy");
    EXPECT(parsed.traditional);
    EXPECT(parsed.target_language == "en");
    EXPECT(parsed.page_size == 9);
    EXPECT(parsed.font_size == 13);
    EXPECT(parsed.colorway == "celadon");
    EXPECT(parsed.theme == "dark");
    EXPECT(!parsed.horizontal_candidates);
    EXPECT(parsed.show_translation_line);
    EXPECT(parsed.translation_lang == "ja");

    EXPECT(liana::AllColorways().size() == 8);
    const auto& fog_light = liana::ResolvePalette("fog", false);
    const auto& fog_dark = liana::ResolvePalette("fog", true);
    EXPECT(fog_light.surface.r > 200);
    EXPECT(fog_dark.surface.r < 60);
    const auto& unknown_fb = liana::ResolvePalette("nonexistent", false);
    EXPECT(unknown_fb.surface.ToArgb() == fog_light.surface.ToArgb());
}

void TestDictHelpersAndLanguages() {
    const auto langs = liana::LoadKernelLanguages();
    EXPECT(langs.size() >= 9);
    bool has_pinyin = false, has_ja = false, has_ko = false, has_es = false, has_emoji = false;
    for (const auto& l : langs) {
        if (l.id == "pinyin") has_pinyin = true;
        if (l.id == "ja") has_ja = true;
        if (l.id == "ko") has_ko = true;
        if (l.id == "es") has_es = true;
        if (l.id == "emoji") has_emoji = true;
    }
    EXPECT(has_pinyin && has_ja && has_ko && has_es && has_emoji);

    EXPECT(liana::OfficialDictPacks().size() == 6);
    EXPECT(liana::InstalledPackFileName("medical") == "pack-medical.tsv");
    EXPECT(liana::SanitizeImportedDictStem("C:\\dicts\\rime_ice.dict.yaml") == "rime_ice");
    EXPECT(liana::SanitizeImportedDictStem("/tmp/sogou.scel") == "sogou");
    EXPECT(liana::SanitizeImportedDictStem("apps.tsv") == "user-apps");
    EXPECT(liana::SanitizeImportedDictStem("pack-law.tsv") == "user-pack-law");
    EXPECT(liana::FormatDictBadge("foo.dict.yaml") == "Rime");
    EXPECT(liana::FormatDictBadge("foo.scel.disabled") == "\xE6\x90\x9C\xE7\x8B\x97\xE7\xBB\x86\xE8\x83\x9E");
    EXPECT(liana::FormatDictBadge("foo.ifd") == "IFD");
}

void TestTripleTapAndPunctuation() {
    liana::TripleTapDetector det('l', 0.35);
    // 快速三连按触发
    EXPECT(!det.Process('l', false, "", 1.00));
    EXPECT(!det.Process('l', false, "l", 1.15));
    EXPECT(det.Process('l', false, "ll", 1.30));

    // 超时不应触发
    EXPECT(!det.Process('l', false, "", 2.00));
    EXPECT(!det.Process('l', false, "l", 2.10));
    EXPECT(!det.Process('l', false, "ll", 2.60));

    // 长按重复不应触发
    det.Reset();
    EXPECT(!det.Process('l', false, "", 3.00));
    EXPECT(!det.Process('l', true, "l", 3.05));
    EXPECT(!det.Process('l', false, "ll", 3.10));

    // 非空缓冲（hello/lili）不误触
    det.Reset();
    EXPECT(!det.Process('l', false, "he", 4.00));
    EXPECT(!det.Process('l', false, "hel", 4.05));

    // 标点映射 + 成对引号 + 数字小数点保留
    liana::PunctuationMapper pm;
    EXPECT(pm.Map(',', false) == "\xEF\xBC\x8C");  // ，
    EXPECT(pm.Map('.', false) == "\xE3\x80\x82");  // 。
    EXPECT(pm.Map('.', true) == ".");              // 3.14 保留半角小数点
    EXPECT(pm.Map(':', true) == ":");              // 12:30 保留半角冒号
    EXPECT(pm.Map('"', false) == "\xE2\x80\x9C");  // “
    EXPECT(pm.Map('"', false) == "\xE2\x80\x9D");  // ”
    EXPECT(pm.Map('\'', false) == "\xE2\x80\x98"); // ‘
    EXPECT(pm.Map('\'', false) == "\xE2\x80\x99"); // ’
}

void TestEndToEndFfiSession() {
    const char* env_dict = std::getenv("LIANA_TEST_BASE_IFD");
    const std::string base_dict = env_dict ? std::string(env_dict) : "";

    liana::LianaConfig cfg;
    cfg.page_size = 5;
    cfg.predictions_enabled = true;
    cfg.prediction_digit_select = false;
    cfg.target_language = "off";

    liana::ImeControllerCore core;
    EXPECT(core.Init(cfg, base_dict, ""));
    EXPECT(core.IsReady());

    // 1. 键入 nihao，检查预编辑与候选词
    const std::string keys = "nihao";
    double t = 10.0;
    for (char c : keys) {
        auto ev = MakeChar(c, t);
        EXPECT(core.ShouldEatKeyDown(ev));
        auto act = core.OnKeyDown(ev);
        EXPECT(act.eaten);
        EXPECT(act.update_preedit);
        t += 0.05;
    }
    EXPECT(core.HasComposition());
    auto vm = core.BuildCandidateViewModel();
    EXPECT(vm.visible && !vm.is_prediction);
    EXPECT(!vm.page_items.empty());
    EXPECT(vm.page_items[0].text == "\xE4\xBD\xA0\xE5\xA5\xBD");  // 你好
    EXPECT(vm.highlight_in_page == 0);

    // 2. 高亮光标移动与翻页
    if (vm.page_items.size() >= 2) {
        auto act_down = core.OnKeyDown(MakeKey(liana::KeyCode::kDown, 11.0));
        EXPECT(act_down.eaten && act_down.refresh_ui);
        auto vm2 = core.BuildCandidateViewModel();
        EXPECT(vm2.highlight_in_page == 1);

        auto act_up = core.OnKeyDown(MakeKey(liana::KeyCode::kUp, 11.1));
        EXPECT(act_up.eaten);
        EXPECT(core.BuildCandidateViewModel().highlight_in_page == 0);
    }

    // 3. 空格上屏首选「你好」，随后检查非侵入式离线链式联想
    auto act_commit = core.OnKeyDown(MakeKey(liana::KeyCode::kSpace, 12.0));
    EXPECT(act_commit.eaten);
    EXPECT(act_commit.has_commit);
    EXPECT(act_commit.commit_text == "\xE4\xBD\xA0\xE5\xA5\xBD");
    EXPECT(!core.HasComposition());

    if (core.HasPredictions()) {
        auto pvm = core.BuildCandidateViewModel();
        EXPECT(pvm.visible && pvm.is_prediction);
        EXPECT(pvm.highlight_in_page == -1);
        // 未按 ↓/Tab 时，Space 绝不劫持！
        EXPECT(!core.ShouldEatKeyDown(MakeKey(liana::KeyCode::kSpace, 12.1)));
        // 按 ↓ 激活第一条联想
        auto arm = core.OnKeyDown(MakeKey(liana::KeyCode::kDown, 12.2));
        EXPECT(arm.eaten);
        EXPECT(core.BuildCandidateViewModel().highlight_in_page == 0);
        // 激活后 Space 上屏联想
        auto pcommit = core.OnKeyDown(MakeKey(liana::KeyCode::kSpace, 12.3));
        EXPECT(pcommit.eaten && pcommit.has_commit && !pcommit.commit_text.empty());
        // Esc 清理剩余联想
        core.OnKeyDown(MakeKey(liana::KeyCode::kEscape, 12.4));
    }
    EXPECT(!core.HasPredictions());

    // 4. 快速三连按 l 开关多语言英文候选（中文态默认 off → en → off）
    EXPECT(core.Config().target_language == "off");
    auto l1 = core.OnKeyDown(MakeChar('l', 20.00));
    auto l2 = core.OnKeyDown(MakeChar('l', 20.10));
    auto l3 = core.OnKeyDown(MakeChar('l', 20.20));
    EXPECT(l1.eaten && l2.eaten && l3.eaten);
    EXPECT(l3.clear_preedit && l3.show_toast);
    EXPECT(!core.HasComposition());
    EXPECT(core.Config().target_language == "en");

    // 再次三击关回 off
    core.OnKeyDown(MakeChar('l', 21.00));
    core.OnKeyDown(MakeChar('l', 21.10));
    auto l6 = core.OnKeyDown(MakeChar('l', 21.20));
    EXPECT(l6.show_toast);
    EXPECT(core.Config().target_language == "off");

    // 5. Shift 单击切换中英文（Shift + 其它键不切换）
    EXPECT(core.Config().mode == "pinyin");
    core.OnKeyDown(MakeKey(liana::KeyCode::kShift, 30.0));
    auto shift_toggle = core.OnKeyUp(MakeKey(liana::KeyCode::kShift, 30.1));
    EXPECT(shift_toggle.show_toast);
    EXPECT(core.Config().mode == "en");

    // 英文模式小写字母直通不吃键
    EXPECT(!core.ShouldEatKeyDown(MakeChar('a', 30.2)));

    // 再次单击 Shift 切回拼音
    core.OnKeyDown(MakeKey(liana::KeyCode::kShift, 30.3));
    core.OnKeyUp(MakeKey(liana::KeyCode::kShift, 30.4));
    EXPECT(core.Config().mode == "pinyin");

    // Shift + A（有伴随键）抬起不切英文
    core.OnKeyDown(MakeKey(liana::KeyCode::kShift, 31.0));
    auto upper_a = MakeChar('A', 31.05);
    upper_a.shift = true;
    core.OnKeyDown(upper_a);
    core.OnKeyUp(MakeKey(liana::KeyCode::kShift, 31.1));
    EXPECT(core.Config().mode == "pinyin");

    // 6. 繁体输出开关
    auto trad = core.ToggleTraditional();
    EXPECT(trad.save_config && core.Config().traditional);
    core.ToggleTraditional();
    EXPECT(!core.Config().traditional);

    // 7. 词典统计与热重载接口可用
    const auto stats = core.GetDictStats();
    EXPECT(stats.entries > 0);
    const int reloaded = core.ReloadDictionary(base_dict, "");
    EXPECT(reloaded > 0);

    // 8. 离线译文行开关
    auto cfg2 = core.Config();
    cfg2.show_translation_line = true;
    cfg2.translation_lang = "en";
    core.ApplyConfig(cfg2);
    for (char c : std::string("nihao")) {
        core.OnKeyDown(MakeChar(c, 40.0));
    }
    auto vm_tr = core.BuildCandidateViewModel();
    EXPECT(vm_tr.visible);
    core.OnKeyDown(MakeKey(liana::KeyCode::kEscape, 40.5));
    EXPECT(!core.HasComposition());

    // 9. 用户词频与按应用模式记忆导出
    core.OnAppFocusChanged("code.exe", 14, 1700000500ULL);
    EXPECT(!core.ExportUserModel().empty());
}

}  // namespace

int main() {
    TestJsonParsing();
    TestConfigAndTheme();
    TestDictHelpersAndLanguages();
    TestTripleTapAndPunctuation();
    TestEndToEndFfiSession();

    std::printf("Windows C++/FFI tests: passed=%d failed=%d\n", g_passed, g_failed);
    return g_failed == 0 ? 0 : 1;
}
