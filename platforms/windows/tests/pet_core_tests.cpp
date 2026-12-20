// Liana Windows 桌宠核心逻辑跨平台单元测试（可在 macOS / Linux / Windows 无 Win32 依赖运行）
#include <cmath>
#include <cstdio>
#include <iostream>
#include <string>

#include "config.h"
#include "pet_core.h"

namespace {

int g_passed = 0;
int g_failed = 0;

#define EXPECT(cond)                                                                         \
    do {                                                                                     \
        if (cond) {                                                                          \
            ++g_passed;                                                                      \
        } else {                                                                             \
            ++g_failed;                                                                      \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " -> " << #cond << "\n"; \
        }                                                                                    \
    } while (0)

void TestIpcPackUnpack() {
    const auto wp = liana::PackPetIpcWParam(liana::PetIpcEventType::kCommit, 12);
    const auto lp = liana::PackPetIpcLParam(34);
    const auto p = liana::UnpackPetIpc(wp, lp);
    EXPECT(p.type == liana::PetIpcEventType::kCommit);
    EXPECT(p.arg1 == 12);
    EXPECT(p.arg2 == 34);

    const auto wp2 = liana::PackPetIpcWParam(liana::PetIpcEventType::kShortcut, 's');
    const auto p2 = liana::UnpackPetIpc(wp2, 0);
    EXPECT(p2.type == liana::PetIpcEventType::kShortcut);
    EXPECT(p2.arg1 == 's');
}

void TestConfigPetRoundtrip() {
    liana::LianaConfig cfg;
    EXPECT(cfg.pet_enabled);
    EXPECT(!cfg.pet_quiet);
    EXPECT(cfg.pet_follow_mouse);
    EXPECT(cfg.pet_roam);
    EXPECT(cfg.pet_break_reminder);
    EXPECT(cfg.pet_style == "moss");
    EXPECT(cfg.pet_size == 132);
    EXPECT(cfg.prediction_auto_hide);

    cfg.pet_enabled = false;
    cfg.pet_quiet = true;
    cfg.pet_follow_mouse = false;
    cfg.pet_roam = false;
    cfg.pet_break_reminder = false;
    cfg.pet_style = "obsidian";
    cfg.pet_size = 160;
    cfg.pet_x = 1200;
    cfg.pet_y = 700;
    cfg.prediction_auto_hide = false;

    const std::string ini = liana::SerializeConfigIni(cfg);
    const liana::LianaConfig parsed = liana::ParseConfigIni(ini);
    EXPECT(!parsed.pet_enabled);
    EXPECT(parsed.pet_quiet);
    EXPECT(!parsed.pet_follow_mouse);
    EXPECT(!parsed.pet_roam);
    EXPECT(!parsed.pet_break_reminder);
    EXPECT(parsed.pet_style == "obsidian");
    EXPECT(parsed.pet_size == 160);
    EXPECT(parsed.pet_x == 1200);
    EXPECT(parsed.pet_y == 700);
    EXPECT(!parsed.prediction_auto_hide);

    // 越界与非法风格应自动钳位
    liana::LianaConfig bad = liana::ParseConfigIni("pet_style=unknown\npet_size=999\n");
    EXPECT(bad.pet_style == "moss");
    EXPECT(bad.pet_size == 200);

    // 与 macOS 对齐的桌宠扩展配置：缩放 / 画幅 / 场景 / 入场 / 跟随
    liana::LianaConfig ext = liana::ParseConfigIni(
        "pet_zoom=1.25\npet_framing=bust\npet_scenes=0\npet_scene_props=1\n"
        "pet_entrance=0\npet_follow_walk=1\npet_pack=my-pack\n");
    EXPECT(ext.pet_zoom > 1.24 && ext.pet_zoom < 1.26);
    EXPECT(ext.pet_framing == "bust");
    EXPECT(!ext.pet_scenes);
    EXPECT(ext.pet_scene_props);
    EXPECT(!ext.pet_entrance);
    EXPECT(ext.pet_follow_walk);
    EXPECT(ext.pet_pack == "my-pack");
    const liana::LianaConfig rt = liana::ParseConfigIni(liana::SerializeConfigIni(ext));
    EXPECT(rt.pet_zoom > 1.24 && rt.pet_zoom < 1.26);
    EXPECT(rt.pet_framing == "bust");
    EXPECT(!rt.pet_scenes && rt.pet_scene_props && !rt.pet_entrance && rt.pet_follow_walk);
    EXPECT(rt.pet_pack == "my-pack");
    const liana::LianaConfig clamped = liana::ParseConfigIni("pet_zoom=9\npet_framing=weird\n");
    EXPECT(clamped.pet_zoom == 1.5);
    EXPECT(clamped.pet_framing == "full");
}

void TestPetStylesCatalog() {
    const auto& styles = liana::AllPetStyles();
    EXPECT(styles.size() == 4);
    EXPECT(liana::FindPetStyle("sakura").id == "sakura");
    EXPECT(liana::FindPetStyle("amber").id == "amber");
    EXPECT(liana::FindPetStyle("obsidian").id == "obsidian");
    EXPECT(liana::FindPetStyle("nonexistent").id == "moss");
}

void TestStatsTrackerAndRollingWindow() {
    liana::PetStatsTracker st;
    st.RecordKey("2026-12-19", 100.0);
    st.RecordKey("2026-12-19", 101.0);
    st.RecordCommit("2026-12-19", 4, 5, 102.0);
    st.RecordDelete("2026-12-19", 103.0);
    st.RecordEnter("2026-12-19", 104.0);

    const auto d = st.Today("2026-12-19");
    EXPECT(d.keys == 2);
    EXPECT(d.chars == 4);
    EXPECT(d.saved == 3);  // 4*2 - 5 = 3
    EXPECT(d.deletes == 1);
    EXPECT(d.enters == 1);
    EXPECT(d.active_secs >= 3.9 && d.active_secs <= 4.1);

    // 9 天写入后仅保留最近 7 天
    for (int day = 10; day <= 18; ++day) {
        char key[32]{};
        std::snprintf(key, sizeof(key), "2026-12-%02d", day);
        st.RecordCommit(key, 10, 10, 200.0 + day);
    }
    st.PruneToRecentDays(7);
    EXPECT(st.Today("2026-12-10").chars == 0);
    EXPECT(st.Today("2026-12-19").chars == 4);

    // INI 持久化回读
    const std::string ini = st.SerializeIni();
    liana::PetStatsTracker reloaded;
    reloaded.LoadIni(ini);
    EXPECT(reloaded.Today("2026-12-19").chars == 4);
    EXPECT(reloaded.Today("2026-12-19").saved == 3);
}

void TestEmotionEngine() {
    liana::PetEmotionEngine emo;
    EXPECT(emo.Level() == 1);
    EXPECT(emo.Affection() == 50.0);

    // 连续摸头 4 次触发心动
    liana::PetReaction r;
    for (int i = 0; i < 4; ++i) {
        r = emo.OnPetted(10.0 + i * 0.5);
    }
    EXPECT(r.valid);
    EXPECT(r.trigger == "love");
    EXPECT(emo.Affection() > 55.0);

    // 4 秒内连戳 3 次生气并掉好感
    const double before_poke = emo.Affection();
    liana::PetReaction poke;
    for (int i = 0; i < 3; ++i) {
        poke = emo.OnPoked(50.0 + i * 0.5);
    }
    EXPECT(poke.valid);
    EXPECT(poke.trigger == "angry");
    EXPECT(emo.Affection() < before_poke);

    // 安静模式屏蔽主动台词，但保留非主动交互台词
    liana::PetReaction comfort;
    for (int i = 0; i < 15; ++i) {
        comfort = emo.OnDeleted(100.0 + i * 0.4);
    }
    EXPECT(comfort.valid && comfort.proactive && !comfort.line.empty());
    const auto quiet_comfort = liana::PetEmotionEngine::ApplyQuietMode(comfort, true);
    EXPECT(quiet_comfort.valid && quiet_comfort.line.empty() && !quiet_comfort.emote.empty());

    // 久别重逢 + 休息提醒 + 跨日衰减
    const auto welcome = emo.OnResumed(700.0, 800.0);
    EXPECT(welcome.valid && welcome.trigger == "welcome");

    const auto brk_early = emo.OnBreakReminder(46.0 * 60.0, 3000.0);
    EXPECT(!brk_early.valid);
    const auto brk = emo.OnBreakReminder(51.0 * 60.0, 3000.0);
    EXPECT(brk.valid && brk.trigger == "break");

    // 持久化 + 缺席 3 天衰减
    emo.ApplyDailyDecay("2026-12-10");
    const double before_decay = emo.Affection();
    const std::string ini = emo.SerializeIni();
    liana::PetEmotionEngine reloaded;
    reloaded.LoadIni(ini);
    reloaded.ApplyDailyDecay("2026-12-14");  // 缺席 3 天 -> -4.5
    EXPECT(reloaded.Affection() < before_decay - 4.0);
}

void TestKeyObserverReactions() {
    liana::PetKeyObserver obs;
    // 狂敲同一个键 7 次 -> noisy
    liana::PetReaction noisy;
    for (int i = 0; i < 7; ++i) {
        noisy = obs.OnKey('A', 10.0 + i * 0.1);
    }
    EXPECT(noisy.valid && noisy.trigger == "noisy");

    // 停顿 30 秒后爆发 14 键 -> eureka
    liana::PetReaction eureka;
    for (int i = 0; i < 14; ++i) {
        eureka = obs.OnKey(static_cast<uint16_t>('A' + (i % 10)), 45.0 + i * 0.1);
    }
    EXPECT(eureka.valid && eureka.trigger == "eureka");

    // 3 秒内 24 键 -> typing_fast
    liana::PetReaction fast;
    for (int i = 0; i < 24; ++i) {
        fast = obs.OnKey(static_cast<uint16_t>('A' + (i % 12)), 200.0 + i * 0.08);
    }
    EXPECT(fast.valid && fast.trigger == "typing_fast");

    // 刚上屏就删 -> oops；90 秒内出错 3 次 -> confused
    obs.NoteCommit(400.0);
    const auto oops = obs.OnDelete(400.5);
    EXPECT(oops.valid && oops.trigger == "oops");

    obs.NoteCommit(410.0);
    (void)obs.OnDelete(410.5);
    obs.NoteCommit(420.0);
    const auto confused = obs.OnDelete(420.5);
    EXPECT(confused.valid && confused.trigger == "confused");

    // 快捷键反馈
    const auto save_r = obs.OnShortcut('s', 500.0);
    EXPECT(save_r.valid && save_r.trigger == "save" && !save_r.line.empty());
    const auto undo_r = obs.OnShortcut('z', 501.0);
    EXPECT(undo_r.valid && undo_r.trigger == "undo");
}

void TestChatBrainNaturalLanguagePrefs() {
    liana::LianaConfig cfg;
    liana::PetStatsTracker stats;
    liana::PetEmotionEngine emo;
    stats.RecordCommit("2026-12-19", 128, 180, 10.0);

    // 查统计
    auto r1 = liana::PetChatBrain::Reply("今天打了多少字", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r1.text.find("128") != std::string::npos);
    EXPECT(!r1.config_changed);

    // 换形象
    auto r2 = liana::PetChatBrain::Reply("帮我换樱花团子", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r2.config_changed && cfg.pet_style == "sakura");

    // 改输入法核心设置：关闭联想、竖排、深色、繁体
    auto r3 = liana::PetChatBrain::Reply("帮我关掉联想词", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r3.config_changed && !cfg.predictions_enabled);

    auto r4 = liana::PetChatBrain::Reply("候选窗改成竖排", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r4.config_changed && !cfg.horizontal_candidates);

    auto r5 = liana::PetChatBrain::Reply("换成深色主题", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r5.config_changed && cfg.theme == "dark");

    auto r6 = liana::PetChatBrain::Reply("别乱跑了", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r6.config_changed && !cfg.pet_roam);

    // 愿望单
    auto r7 = liana::PetChatBrain::Reply("记一下愿望：希望能自定义快捷键", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(r7.wish_recorded && r7.wish_line.find("自定义快捷键") != std::string::npos);
}

void TestGazeGateIdleThrottle() {
    liana::PetGazeGate gate;
    // 光标移动时保持 30fps
    auto s1 = gate.Update(200.0, -50.0, true, false, 1.0);
    EXPECT(s1.recommended_fps == 30);
    EXPECT(s1.eye_x > 0.0 && s1.eye_y < 0.0);

    // 连续静止并收敛超过 2 秒后降频至 4fps（ADR-0013）
    liana::PetGazeState last;
    for (int i = 0; i < 30; ++i) {
        last = gate.Update(200.0, -50.0, true, false, 1.0 + i * 0.12);
    }
    EXPECT(last.idle_throttled);
    EXPECT(last.recommended_fps == 4);

    // 有动画时立即恢复 30fps
    auto active = gate.Update(200.0, -50.0, true, true, 5.0);
    EXPECT(!active.idle_throttled && active.recommended_fps == 30);
}


void TestSceneDetection() {
    EXPECT(liana::SceneForApp("C:\\Program Files\\Steam\\steam.exe") == liana::PetSceneKind::kGame);
    EXPECT(liana::SceneForApp("CODE.EXE") == liana::PetSceneKind::kCoding);
    EXPECT(liana::SceneForApp("WeChat.exe") == liana::PetSceneKind::kChat);
    EXPECT(liana::SceneForApp("WINWORD.EXE") == liana::PetSceneKind::kOffice);
    EXPECT(liana::SceneForApp("Spotify.exe") == liana::PetSceneKind::kMusic);
    EXPECT(liana::SceneForApp("vlc.exe") == liana::PetSceneKind::kVideo);
    EXPECT(liana::SceneForApp("Photoshop.exe") == liana::PetSceneKind::kDesign);
    EXPECT(liana::SceneForApp("ms-teams.exe") == liana::PetSceneKind::kMeeting);
    EXPECT(liana::SceneForApp("SumatraPDF.exe") == liana::PetSceneKind::kReading);
    EXPECT(liana::SceneForApp("msedge.exe") == liana::PetSceneKind::kBrowse);
    EXPECT(liana::SceneForApp("") == liana::PetSceneKind::kNone);
    EXPECT(std::string(liana::SceneId(liana::PetSceneKind::kCoding)) == "coding");
    EXPECT(liana::SceneKeepsAwake(liana::PetSceneKind::kGame));
    EXPECT(!liana::SceneKeepsAwake(liana::PetSceneKind::kOffice));
    uint32_t cursor = 0;
    EXPECT(!liana::SceneLine(liana::PetSceneKind::kCoding, cursor).empty());
    EXPECT(liana::SceneLine(liana::PetSceneKind::kNone, cursor).empty());
}

void TestInteractionEngine() {
    liana::PetInteractionEngine eng;
    EXPECT(!eng.HasFavorite());
    // 摸头 / 击掌 / 击掌超时 / 连续戳脸
    auto head = eng.Tapped(liana::PetTapRegion::kHead, 2, 10.0);
    EXPECT(head.valid && head.trigger == "tap_head" && head.positive && !head.line.empty());
    auto hand = eng.Tapped(liana::PetTapRegion::kHand, 2, 11.0);
    EXPECT(hand.valid && hand.trigger == "tap_hand");
    auto hi = eng.Tapped(liana::PetTapRegion::kHand, 2, 12.0);
    EXPECT(hi.valid && hi.trigger == "highfive" && hi.emote == "✨" && hi.affection > 0.0);
    auto hand2 = eng.Tapped(liana::PetTapRegion::kHand, 2, 20.0);
    EXPECT(hand2.valid && hand2.trigger == "tap_hand");
    liana::PetTapReaction missed;
    EXPECT(!eng.HighFiveMissed(22.0, &missed));
    EXPECT(eng.HighFiveMissed(24.0, &missed));
    EXPECT(missed.valid && missed.trigger == "highfive_miss" && !missed.positive);

    auto face1 = eng.Tapped(liana::PetTapRegion::kFace, 1, 30.0);
    auto face2 = eng.Tapped(liana::PetTapRegion::kFace, 1, 30.5);
    EXPECT(face1.trigger == "tap_face");
    EXPECT(face2.trigger == "tap_face2" && face2.emote == "😤" && face2.affection < 0.0);

    // 累计 10 次非 miss 互动后产生最常互动部位与主动邀请
    for (int i = 0; i < 10; ++i) {
        (void)eng.Tapped(liana::PetTapRegion::kHead, 2, 100.0 + i);
    }
    EXPECT(eng.HasFavorite());
    EXPECT(eng.FavoriteRegion() == liana::PetTapRegion::kHead);
    liana::PetTapReaction invite;
    EXPECT(eng.Invite(200.0, &invite));
    EXPECT(invite.valid && invite.positive && invite.region == liana::PetTapRegion::kHead);
    liana::PetTapReaction invited_tap = eng.Tapped(liana::PetTapRegion::kHead, 2, 201.0);
    EXPECT(invited_tap.valid && invited_tap.trigger == "tap_head" && invited_tap.positive && !invited_tap.line.empty());
    // 邀请有 20 分钟冷却
    liana::PetTapReaction invite2;
    EXPECT(!eng.Invite(300.0, &invite2));

    // 持久化与遗忘
    const std::string ini = eng.SerializeIni();
    liana::PetInteractionEngine loaded;
    loaded.LoadIni(ini);
    EXPECT(loaded.HasFavorite());
    EXPECT(loaded.FavoriteRegion() == liana::PetTapRegion::kHead);
    eng.Forget();
    EXPECT(!eng.HasFavorite());
    EXPECT(std::string(liana::TapRegionTitle(liana::PetTapRegion::kHand)) == "击掌");
}

void TestEmotionMacParity() {
    liana::PetEmotionEngine emo;
    const double before = emo.Affection();
    emo.OnCommitted("2026-12-19");
    EXPECT(emo.Affection() > before);
    // 每天打字奖励封顶 +5
    for (int i = 0; i < 300; ++i) emo.OnCommitted("2026-12-19");
    EXPECT(emo.Affection() <= before + 5.0 + 1e-6);
    // 第二天重新累计
    const double day1 = emo.Affection();
    emo.OnCommitted("2026-12-20");
    EXPECT(emo.Affection() > day1);

    // 深夜提醒只触发一次 / 每晚
    liana::PetEmotionEngine night;
    auto n1 = night.OnTick(true, 23, "night-1", 10.0);
    EXPECT(n1.valid && n1.trigger == "night" && n1.proactive);
    auto n2 = night.OnTick(true, 23, "night-1", 20.0);
    EXPECT(!n2.valid);
    auto n3 = night.OnTick(true, 1, "night-2", 30.0);
    EXPECT(n3.valid && n3.trigger == "night");

    // 冷落 >45 分钟提醒一次并掉好感
    liana::PetEmotionEngine lonely;
    lonely.OnTouched(100.0);
    bool saw_lonely = false;
    for (int i = 0; i < 50; ++i) {
        const auto one = lonely.OnTick(true, 14, "day", 101.0 + i * 60.0);
        if (one.valid && one.trigger == "lonely") {
            saw_lonely = true;
            break;
        }
    }
    EXPECT(saw_lonely);
    const double after_lonely = lonely.Affection();
    auto again = lonely.OnTick(true, 14, "day", 4000.0);
    EXPECT(!(again.valid && again.trigger == "lonely"));
    EXPECT(after_lonely < 50.0);
}

void TestChatBrainMacParity() {
    liana::LianaConfig cfg;
    liana::PetStatsTracker stats;
    liana::PetEmotionEngine emo;
    auto z = liana::PetChatBrain::Reply("大一点", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(z.config_changed && cfg.pet_zoom > 1.0);
    auto s = liana::PetChatBrain::Reply("半身", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(s.config_changed && cfg.pet_framing == "bust");
    auto sc = liana::PetChatBrain::Reply("关掉场景", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(sc.config_changed && !cfg.pet_scenes);
    auto fw = liana::PetChatBrain::Reply("走过来", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(fw.config_changed && cfg.pet_follow_walk);
    auto en = liana::PetChatBrain::Reply("打开入场动画", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(en.config_changed && cfg.pet_entrance);
    auto br = liana::PetChatBrain::Reply("打开休息提醒", cfg, stats, emo, "2026-12-19", "2026-12-19 20:40");
    EXPECT(br.config_changed && br.text.find("50") != std::string::npos);
}

}  // namespace

int main() {
    TestIpcPackUnpack();
    TestConfigPetRoundtrip();
    TestPetStylesCatalog();
    TestStatsTrackerAndRollingWindow();
    TestEmotionEngine();
    TestKeyObserverReactions();
    TestChatBrainNaturalLanguagePrefs();
    TestGazeGateIdleThrottle();
    TestSceneDetection();
    TestInteractionEngine();
    TestEmotionMacParity();
    TestChatBrainMacParity();

    std::cout << "Windows Pet Core tests: passed=" << g_passed << " failed=" << g_failed << "\n";
    return g_failed == 0 ? 0 : 1;
}
