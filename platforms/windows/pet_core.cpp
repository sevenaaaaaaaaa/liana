// Liana Windows 桌宠纯 C++17 核心实现（零 Win32 依赖）
#include "pet_core.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <sstream>

namespace liana {

namespace {

std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
    size_t b = s.size();
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
    return s.substr(a, b - a);
}

std::string ToLowerAscii(const std::string& s) {
    std::string out = s;
    for (char& c : out) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return out;
}

bool ContainsAny(const std::string& haystack, std::initializer_list<const char*> needles) {
    for (const char* n : needles) {
        if (n && *n && haystack.find(n) != std::string::npos) return true;
    }
    return false;
}

void PruneOld(std::vector<double>& times, double now_secs, double window_secs) {
    times.erase(
        std::remove_if(times.begin(), times.end(),
                       [now_secs, window_secs](double t) { return (now_secs - t) > window_secs; }),
        times.end());
}

int ParseDaySerial(const std::string& key) {
    int y = 0, m = 0, d = 0;
    if (std::sscanf(key.c_str(), "%d-%d-%d", &y, &m, &d) != 3) return -1;
    // Howard Hinnant civil-from-days formula
    y -= (m <= 2) ? 1 : 0;
    const int era = (y >= 0 ? y : y - 399) / 400;
    const unsigned yoe = static_cast<unsigned>(y - era * 400);
    const unsigned doy = (153u * static_cast<unsigned>(m + (m > 2 ? -3 : 9)) + 2u) / 5u + static_cast<unsigned>(d) - 1u;
    const unsigned doe = yoe * 365u + yoe / 4u - yoe / 100u + doy;
    return era * 146097 + static_cast<int>(doe) - 719468;
}

std::string PickLine(std::initializer_list<const char*> options, uint32_t& cursor) {
    const size_t n = options.size();
    if (n == 0) return {};
    const size_t idx = (cursor++) % n;
    auto it = options.begin();
    std::advance(it, static_cast<ptrdiff_t>(idx));
    return *it ? std::string(*it) : std::string();
}

}  // namespace

// ---- 内置形象目录 ----

const std::vector<PetStyleSpec>& AllPetStyles() {
    static const std::vector<PetStyleSpec> kStyles = {
        {
            "moss",
            "松萝精灵",
            "翠绿松芽 · 默认伴打精灵",
            0xFF5FB878u,
            0xFF3E8E57u,
            0xFFA8E6B3u,
            0xFFFF9EB5u,
            0xFF1E2923u,
        },
        {
            "sakura",
            "樱花团子",
            "软糯樱粉 · 温柔治愈",
            0xFFF6A6B8u,
            0xFFD97C93u,
            0xFFFFDCE5u,
            0xFFFF7A9Au,
            0xFF3B222Au,
        },
        {
            "amber",
            "琥珀柴柴",
            "暖橙柴犬 · 元气满满",
            0xFFEA9C4Cu,
            0xFFC4772Cu,
            0xFFFFE5B8u,
            0xFFFF8866u,
            0xFF2D1E12u,
        },
        {
            "obsidian",
            "墨玉猫猫",
            "暗夜黑猫 · 琥珀双眸",
            0xFF3B3F54u,
            0xFF242736u,
            0xFF7B82A8u,
            0xFFD97CA8u,
            0xFFFFC857u,
        },
    };
    return kStyles;
}

const PetStyleSpec& FindPetStyle(const std::string& id) {
    const auto& all = AllPetStyles();
    for (const auto& s : all) {
        if (s.id == id) return s;
    }
    return all[0];
}

// ---- 场景识别（前台应用名 → 场景；只看进程名，不看任何窗口/输入内容） ----

namespace {

std::string NormalizeAppName(const std::string& raw) {
    std::string s = ToLowerAscii(Trim(raw));
    const size_t slash = s.find_last_of("\\/");
    if (slash != std::string::npos) s = s.substr(slash + 1);
    if (s.size() > 4 && s.compare(s.size() - 4, 4, ".exe") == 0) s.resize(s.size() - 4);
    // UWP 进程名有时带 " - " 或多余空格
    const size_t dash = s.find(" - ");
    if (dash != std::string::npos) s = s.substr(0, dash);
    while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.pop_back();
    return s;
}

bool AppIn(const std::string& app, std::initializer_list<const char*> names) {
    for (const char* n : names) {
        if (n && app == n) return true;
    }
    return false;
}

}  // namespace

PetSceneKind SceneForApp(const std::string& app_name) {
    const std::string app = NormalizeAppName(app_name);
    if (app.empty()) return PetSceneKind::kNone;
    if (AppIn(app, {"steam", "steamwebhelper", "epicgameslauncher", "battlenet", "riotclient",
                    "riotclientux", "leagueclient", "league of legends", "valorant", "dota2",
                    "cs2", "minecraft", "goggalaxy", "wegame", "genshinimpact", "yuanshen",
                    "starrail", "ffxiv", "ffxiv_dx11", "wow", "wowclassic", "overwatch",
                    "hearthstone", "pubg", "xgame", "nsh", "mrfz", "hyp", "launcher"})) {
        return PetSceneKind::kGame;
    }
    if (AppIn(app, {"zoom", "teams", "ms-teams", "wemeetapp", "webexmsp", "txmeeting",
                    "tencentmeeting", "wemeet", "voovmeeting"})) {
        return PetSceneKind::kMeeting;
    }
    if (AppIn(app, {"code", "code - insiders", "cursors", "cursor", "windsurf", "devenv",
                    "idea64", "idea", "pycharm64", "pycharm", "webstorm64", "webstorm",
                    "goland64", "goland", "clion64", "clion", "rider64", "rider",
                    "studio64", "sublime_text", "notepad++", "zed", "nvim", "vim", "emacs",
                    "windowsterminal", "wt", "powershell", "pwsh", "cmd", "conhost",
                    "git-bash", "mintty", "wsl", "ubuntu", "debian", "hyper", "alacritty",
                    "wezterm", "kitty", "claude", "codex"})) {
        return PetSceneKind::kCoding;
    }
    if (AppIn(app, {"figma", "photoshop", "illustrator", "blender", "krita",
                    "clipstudiopaint", "sai", "sai2", "inkscape", "gimp-2.10", "gimp-3.0",
                    "canva", "pixso", "mastergo", "sketch", "xd", "affinityphoto",
                    "affinitydesigner", "lightroom", "afterfx", "premiere", "davinci resolve"})) {
        return PetSceneKind::kDesign;
    }
    if (AppIn(app, {"spotify", "cloudmusic", "qqmusic", "kugou", "kuwo", "itunes",
                    "apple music", "musicbee", "foobar2000", "lx-music-desktop", "yesplaymusic"})) {
        return PetSceneKind::kMusic;
    }
    if (AppIn(app, {"vlc", "potplayermini64", "potplayermini", "potplayer", "mpv",
                    "mpc-hc64", "mpc-be64", "wmplayer", "bilibili", "youku", "iqiyi",
                    "qqlive", "douyin", "douyinlauncher", "netflix", "primevideo"})) {
        return PetSceneKind::kVideo;
    }
    if (AppIn(app, {"wechat", "weixin", "qq", "tim", "telegram", "discord", "slack",
                    "whatsapp", "dingtalk", "feishu", "lark", "wxwork", "dingtalklauncher"})) {
        return PetSceneKind::kChat;
    }
    if (AppIn(app, {"winword", "excel", "powerpnt", "onenote", "outlook", "wps", "wpp", "et",
                    "notepad", "obsidian", "notion", "typora", "xmind", "remnote",
                    "thunderbird", "foxmail", "evernote", "youdaonote", "wiznote"})) {
        return PetSceneKind::kOffice;
    }
    if (AppIn(app, {"kindle", "calibre", "calibre-parallel", "sumatrapdf", "foxitreader",
                    "acrord32", "acrobat", "readest", "neatreader", "xiangzhi"})) {
        return PetSceneKind::kReading;
    }
    if (AppIn(app, {"chrome", "msedge", "firefox", "brave", "opera", "vivaldi", "arc",
                    "360se", "360chrome", "qqbrowser", "sogouexplorer", "iexplore",
                    "quark", "centbrowser", "maxthon"})) {
        return PetSceneKind::kBrowse;
    }
    return PetSceneKind::kNone;
}

const char* SceneId(PetSceneKind scene) {
    switch (scene) {
        case PetSceneKind::kOffice: return "office";
        case PetSceneKind::kCoding: return "coding";
        case PetSceneKind::kGame: return "game";
        case PetSceneKind::kMusic: return "music";
        case PetSceneKind::kVideo: return "video";
        case PetSceneKind::kChat: return "chat";
        case PetSceneKind::kDesign: return "design";
        case PetSceneKind::kMeeting: return "meeting";
        case PetSceneKind::kReading: return "reading";
        case PetSceneKind::kBrowse: return "browse";
        default: return "none";
    }
}

const char* SceneEmote(PetSceneKind scene) {
    switch (scene) {
        case PetSceneKind::kGame: return "🎮";
        case PetSceneKind::kCoding: return "💻";
        case PetSceneKind::kOffice: return "☕";
        case PetSceneKind::kMusic: return "🎵";
        case PetSceneKind::kVideo: return "🍿";
        case PetSceneKind::kChat: return "💬";
        case PetSceneKind::kDesign: return "🎨";
        case PetSceneKind::kMeeting: return "🤫";
        case PetSceneKind::kReading: return "📖";
        default: return "";
    }
}

bool SceneKeepsAwake(PetSceneKind scene) {
    return scene == PetSceneKind::kGame || scene == PetSceneKind::kMusic ||
           scene == PetSceneKind::kVideo || scene == PetSceneKind::kMeeting ||
           scene == PetSceneKind::kDesign || scene == PetSceneKind::kReading;
}

std::string SceneLine(PetSceneKind scene, uint32_t& cursor) {
    switch (scene) {
        case PetSceneKind::kGame: return PickLine({"开黑吗？我来当你的队友！", "冲呀！", "这把稳了"}, cursor);
        case PetSceneKind::kCoding: return PickLine({"写代码啦，我帮你看着 bug", "今天也要少写点 bug 哦"}, cursor);
        case PetSceneKind::kOffice: return PickLine({"开工！我陪你", "先来杯咖啡吧"}, cursor);
        case PetSceneKind::kMusic: return PickLine({"这首好听～", "一起摇摆！"}, cursor);
        case PetSceneKind::kVideo: return PickLine({"看什么呢？带我一个", "爆米花准备好了"}, cursor);
        case PetSceneKind::kDesign: return PickLine({"画得真好看", "需要灵感吗？"}, cursor);
        case PetSceneKind::kReading: return PickLine({"我也想看～", "安静读书时间"}, cursor);
        default: return {};
    }
}

// ---- 桌宠互动引擎 ----

const char* TapRegionId(PetTapRegion region) {
    switch (region) {
        case PetTapRegion::kHead: return "head";
        case PetTapRegion::kFace: return "face";
        case PetTapRegion::kBody: return "body";
        case PetTapRegion::kHand: return "hand";
        case PetTapRegion::kFeet: return "feet";
        default: return "miss";
    }
}

const char* TapRegionTitle(PetTapRegion region) {
    switch (region) {
        case PetTapRegion::kHead: return "摸头";
        case PetTapRegion::kFace: return "戳脸";
        case PetTapRegion::kBody: return "挠痒痒";
        case PetTapRegion::kHand: return "击掌";
        case PetTapRegion::kFeet: return "踩脚";
        default: return "逗它找你";
    }
}

std::string PetInteractionEngine::PickLine(std::initializer_list<const char*> options) {
    return ::liana::PickLine(options, line_cursor_);
}

PetTapReaction PetInteractionEngine::Tapped(PetTapRegion region, int emotion_level, double now_secs) {
    last_touch_secs_ = now_secs;
    region_counts_[TapRegionId(region)] += 1;
    taps_.erase(std::remove_if(taps_.begin(), taps_.end(),
                               [now_secs](const TapSample& s) { return now_secs - s.at >= 8.0; }),
                taps_.end());
    taps_.push_back({region, now_secs});

    int streak = 0;
    for (auto it = taps_.rbegin(); it != taps_.rend(); ++it) {
        if (it->region != region || (now_secs - it->at) >= 5.0) break;
        ++streak;
    }

    if (high_five_until_ > 0.0 && now_secs < high_five_until_ && region == PetTapRegion::kHand) {
        high_five_until_ = -1.0;
        PetTapReaction r;
        r.valid = true;
        r.region = region;
        r.trigger = "highfive";
        r.line = PickLine({"耶！击掌成功！", "好默契！", "啪！✋"});
        r.emote = "✨";
        r.affection = 1.5;
        r.positive = true;
        return r;
    }
    if (invited_until_ > 0.0 && now_secs < invited_until_ && invited_region_ == region) {
        invited_until_ = -1.0;
        PetTapReaction r;
        r.valid = true;
        r.region = region;
        r.trigger = region == PetTapRegion::kHand ? "highfive"
                   : (region == PetTapRegion::kHead ? "tap_head"
                   : (region == PetTapRegion::kFace ? "tap_face"
                   : (region == PetTapRegion::kBody ? "tap_body" : "tap_feet")));
        r.line = PickLine({"就是这里～", "你还记得！", "嘿嘿，最喜欢这样了"});
        r.emote = "❤️";
        r.affection = 1.2;
        r.positive = true;
        return r;
    }

    const int level = (std::max)(0, (std::min)(3, emotion_level));
    PetTapReaction r;
    r.valid = true;
    r.region = region;
    switch (region) {
        case PetTapRegion::kHead: {
            r.trigger = "tap_head";
            r.positive = true;
            if (level == 0) r.line = PickLine({"嗯…谢谢", "你好呀"});
            else if (level == 1) r.line = PickLine({"嘿嘿～", "好舒服"});
            else if (level == 2) r.line = PickLine({"再摸一下嘛", "最喜欢被摸头了"});
            else r.line = PickLine({"要一直摸哦", "幸福～"});
            break;
        }
        case PetTapRegion::kFace: {
            if (streak >= 2) {
                r.trigger = "tap_face2";
                r.line = streak >= 3 ? "哼！脸都被戳红了" : "别戳脸啦！";
                r.emote = "😤";
                r.affection = -0.3;
                r.positive = false;
            } else {
                r.trigger = "tap_face";
                r.line = PickLine({"嗯？", "怎么啦？", "脸上有东西吗？"});
                r.affection = 0.2;
                r.positive = true;
            }
            break;
        }
        case PetTapRegion::kBody: {
            if (streak >= 2) {
                r.trigger = "tap_body2";
                r.line = PickLine({"哈哈哈哈别挠了！", "投降投降！"});
                r.affection = 0.5;
                r.positive = true;
            } else {
                r.trigger = "tap_body";
                r.line = PickLine({"好痒～", "嘻嘻"});
                r.affection = 0.3;
                r.positive = true;
            }
            break;
        }
        case PetTapRegion::kHand: {
            high_five_until_ = now_secs + 3.2;
            r.trigger = "tap_hand";
            r.line = "击个掌！";
            r.affection = 0.2;
            r.positive = true;
            break;
        }
        case PetTapRegion::kFeet: {
            r.trigger = "tap_feet";
            r.line = PickLine({"踩到我脚了！", "哎哟哟"});
            r.positive = false;
            break;
        }
        default: {
            r.trigger = "tap_miss";
            r.line = PickLine({"你在点哪儿呀？", "我在这儿～"});
            r.positive = false;
            break;
        }
    }
    return r;
}

bool PetInteractionEngine::HighFiveMissed(double now_secs, PetTapReaction* out) {
    if (!out || high_five_until_ <= 0.0 || now_secs < high_five_until_) return false;
    high_five_until_ = -1.0;
    PetTapReaction r;
    r.valid = true;
    r.region = PetTapRegion::kHand;
    r.trigger = "highfive_miss";
    r.line = PickLine({"哼，不跟我击掌…", "手都举酸了"});
    r.affection = -0.2;
    r.positive = false;
    *out = r;
    return true;
}

bool PetInteractionEngine::HasFavorite() const {
    int total = 0;
    for (const auto& kv : region_counts_) {
        if (kv.first != "miss") total += kv.second;
    }
    if (total < 10) return false;
    for (const auto& kv : region_counts_) {
        if (kv.first != "miss" && kv.second > 0) return true;
    }
    return false;
}

PetTapRegion PetInteractionEngine::FavoriteRegion() const {
    if (!HasFavorite()) return PetTapRegion::kMiss;
    const char* best_key = nullptr;
    int best_count = -1;
    for (const auto& kv : region_counts_) {
        if (kv.first == "miss") continue;
        if (kv.second > best_count) {
            best_count = kv.second;
            best_key = kv.first.c_str();
        }
    }
    if (!best_key) return PetTapRegion::kMiss;
    const std::string key(best_key);
    if (key == "head") return PetTapRegion::kHead;
    if (key == "face") return PetTapRegion::kFace;
    if (key == "body") return PetTapRegion::kBody;
    if (key == "hand") return PetTapRegion::kHand;
    if (key == "feet") return PetTapRegion::kFeet;
    return PetTapRegion::kMiss;
}

bool PetInteractionEngine::Invite(double now_secs, PetTapReaction* out) {
    if (!out) return false;
    if (last_invite_secs_ > -1e8 && (now_secs - last_invite_secs_) < 1200.0) return false;
    if (!HasFavorite()) return false;
    const PetTapRegion region = FavoriteRegion();
    if (region == PetTapRegion::kMiss) return false;
    last_invite_secs_ = now_secs;
    invited_region_ = region;
    invited_until_ = now_secs + 8.0;
    if (region == PetTapRegion::kHand) high_five_until_ = now_secs + 8.0;

    PetTapReaction r;
    r.valid = true;
    r.region = region;
    r.positive = true;
    r.emote = "🥺";
    switch (region) {
        case PetTapRegion::kHead: r.trigger = "invite"; r.line = "摸摸头？"; break;
        case PetTapRegion::kFace: r.trigger = "invite"; r.line = "要不要戳戳我的脸～"; break;
        case PetTapRegion::kBody: r.trigger = "invite"; r.line = "来挠挠我呀"; break;
        case PetTapRegion::kHand: r.trigger = "tap_hand"; r.line = "击个掌？"; break;
        case PetTapRegion::kFeet: r.trigger = "invite"; r.line = "我脚不疼了，再来？"; break;
        default: return false;
    }
    *out = r;
    return true;
}

void PetInteractionEngine::Forget() {
    region_counts_.clear();
    taps_.clear();
    high_five_until_ = -1.0;
    invited_region_ = PetTapRegion::kMiss;
    invited_until_ = -1.0;
}

std::string PetInteractionEngine::SerializeIni() const {
    std::ostringstream oss;
    oss << "# Liana Pet Interaction Memory (region counts only, no content)\n";
    for (const auto& kv : region_counts_) {
        oss << "region_" << kv.first << "=" << kv.second << "\n";
    }
    return oss.str();
}

void PetInteractionEngine::LoadIni(const std::string& content) {
    region_counts_.clear();
    std::istringstream iss(content);
    std::string line;
    while (std::getline(iss, line)) {
        const std::string t = Trim(line);
        if (t.empty() || t[0] == '#') continue;
        const size_t eq = t.find('=');
        if (eq == std::string::npos) continue;
        const std::string k = ToLowerAscii(Trim(t.substr(0, eq)));
        const std::string v = Trim(t.substr(eq + 1));
        if (k.rfind("region_", 0) == 0) {
            int n = 0;
            if (std::sscanf(v.c_str(), "%d", &n) == 1 && n >= 0) {
                region_counts_[k.substr(7)] = n;
            }
        }
    }
}

// ---- PetStatsTracker ----

void PetStatsTracker::TouchActivity(PetDayStats& day, double now_secs) {
    if (last_active_secs_ >= 0.0) {
        const double gap = now_secs - last_active_secs_;
        if (gap > 0.0 && gap <= 8.0) {
            day.active_secs += gap;
        }
    }
    last_active_secs_ = now_secs;
}

void PetStatsTracker::RecordKey(const std::string& day_key, double now_secs) {
    if (day_key.empty()) return;
    auto& d = days_[day_key];
    d.keys += 1;
    TouchActivity(d, now_secs);
}

void PetStatsTracker::RecordCommit(const std::string& day_key, int chars, int keys, double now_secs) {
    if (day_key.empty()) return;
    auto& d = days_[day_key];
    if (chars > 0) d.chars += chars;
    if (chars > 0 && keys > 0 && chars * 2 > keys) {
        d.saved += (chars * 2 - keys);
    }
    TouchActivity(d, now_secs);
}

void PetStatsTracker::RecordDelete(const std::string& day_key, double now_secs) {
    if (day_key.empty()) return;
    auto& d = days_[day_key];
    d.deletes += 1;
    TouchActivity(d, now_secs);
}

void PetStatsTracker::RecordEnter(const std::string& day_key, double now_secs) {
    if (day_key.empty()) return;
    auto& d = days_[day_key];
    d.enters += 1;
    TouchActivity(d, now_secs);
}

PetDayStats PetStatsTracker::Today(const std::string& day_key) const {
    auto it = days_.find(day_key);
    return (it != days_.end()) ? it->second : PetDayStats{};
}

int PetStatsTracker::TotalChars() const {
    int total = 0;
    for (const auto& kv : days_) total += kv.second.chars;
    return total;
}

void PetStatsTracker::PruneToRecentDays(size_t max_days) {
    while (days_.size() > max_days) {
        days_.erase(days_.begin());
    }
}

void PetStatsTracker::Clear() {
    days_.clear();
    last_active_secs_ = -1.0;
}

std::string PetStatsTracker::SerializeIni() const {
    std::ostringstream oss;
    oss << "# Liana Pet Stats (counts only, no text)\n";
    for (const auto& kv : days_) {
        const auto& d = kv.second;
        oss << kv.first << "=" << d.chars << "," << d.keys << "," << d.deletes << ","
            << d.enters << "," << d.saved << "," << static_cast<int>(std::round(d.active_secs)) << "\n";
    }
    return oss.str();
}

void PetStatsTracker::LoadIni(const std::string& content) {
    days_.clear();
    std::istringstream iss(content);
    std::string line;
    while (std::getline(iss, line)) {
        const std::string t = Trim(line);
        if (t.empty() || t[0] == '#') continue;
        const size_t eq = t.find('=');
        if (eq == std::string::npos) continue;
        const std::string day = Trim(t.substr(0, eq));
        const std::string val = Trim(t.substr(eq + 1));
        PetDayStats d;
        int active_int = 0;
        if (std::sscanf(val.c_str(), "%d,%d,%d,%d,%d,%d",
                        &d.chars, &d.keys, &d.deletes, &d.enters, &d.saved, &active_int) >= 4) {
            d.active_secs = static_cast<double>((std::max)(0, active_int));
            days_[day] = d;
        }
    }
    PruneToRecentDays(7);
}

// ---- PetEmotionEngine ----

void PetEmotionEngine::SetAffection(double v) {
    affection_ = (std::max)(0.0, (std::min)(100.0, v));
}

void PetEmotionEngine::Adjust(double delta) {
    SetAffection(affection_ + delta);
}

int PetEmotionEngine::Level() const {
    if (affection_ < 30.0) return 0;
    if (affection_ < 60.0) return 1;
    if (affection_ < 85.0) return 2;
    return 3;
}

std::string PetEmotionEngine::LevelLabel() const {
    switch (Level()) {
        case 0: return "还不太熟";
        case 1: return "挺熟了";
        case 2: return "很亲近";
        default: return "最喜欢对方";
    }
}

std::string PetEmotionEngine::HeartsUtf8() const {
    const int full = (std::max)(0, (std::min)(5, static_cast<int>(std::round(affection_ / 20.0))));
    std::string out;
    for (int i = 0; i < full; ++i) out += "❤️";
    for (int i = full; i < 5; ++i) out += "🤍";
    return out;
}

void PetEmotionEngine::ApplyDailyDecay(const std::string& today_key) {
    if (today_key.empty()) return;
    if (!last_day_.empty() && last_day_ != today_key) {
        const int prev_s = ParseDaySerial(last_day_);
        const int cur_s = ParseDaySerial(today_key);
        if (prev_s >= 0 && cur_s > prev_s) {
            const int days = cur_s - prev_s;
            if (days > 1) {
                const double floor = (std::min)(affection_, 20.0);
                SetAffection((std::max)(floor, affection_ - static_cast<double>(days - 1) * 3.0));
            }
        }
    }
    last_day_ = today_key;
}

void PetEmotionEngine::Reward(double delta) {
    Adjust(delta);
}

void PetEmotionEngine::OnCommitted(const std::string& day_key) {
    if (day_key.empty()) return;
    if (typing_day_ != day_key) {
        typing_day_ = day_key;
        typing_gained_ = 0.0;
    }
    if (typing_gained_ >= 5.0 - 1e-9) return;
    typing_gained_ += 0.05;
    Adjust(0.05);
}

PetReaction PetEmotionEngine::OnTick(bool typing_recently,
                                     int hour,
                                     const std::string& today_key,
                                     double now_secs) {
    if (!typing_recently) return {};
    if ((hour >= 23 || hour < 4) && !today_key.empty() && night_noticed_ != today_key) {
        night_noticed_ = today_key;
        PetReaction r;
        r.valid = true;
        r.trigger = "night";
        r.emote = "🌙";
        r.line = PickLine({"很晚了，早点睡吧", "熬夜对身体不好哦", "我都困了…你也早点休息"}, line_cursor_);
        r.proactive = true;
        return r;
    }
    if (last_touch_secs_ > -1e8 && (now_secs - last_touch_secs_) > 45.0 * 60.0 &&
        Ready("lonely", 45.0 * 60.0, now_secs)) {
        Adjust(-1.0);
        PetReaction r;
        r.valid = true;
        r.trigger = "lonely";
        r.emote = "💧";
        r.line = PickLine({"你都好久没理我了…", "陪我玩一会儿嘛", "是不是把我忘了"}, line_cursor_);
        r.proactive = true;
        return r;
    }
    return {};
}

bool PetEmotionEngine::Ready(const std::string& key, double cooldown_secs, double now_secs) {
    auto it = cooldowns_.find(key);
    if (it != cooldowns_.end() && (now_secs - it->second) < cooldown_secs) {
        return false;
    }
    cooldowns_[key] = now_secs;
    return true;
}

PetReaction PetEmotionEngine::OnPetted(double now_secs) {
    last_touch_secs_ = now_secs;
    PruneOld(pets_, now_secs, 60.0);
    pets_.push_back(now_secs);
    if (pets_.size() <= 8) Adjust(+1.5);

    int recent6 = 0;
    for (double t : pets_) {
        if ((now_secs - t) <= 6.0) ++recent6;
    }
    if (recent6 < 4 || !Ready("love", 25.0, now_secs)) return {};

    PetReaction r;
    r.valid = true;
    r.trigger = "love";
    r.emote = "❤️";
    r.proactive = false;
    switch (Level()) {
        case 0: r.line = PickLine({"嘿嘿，痒～", "你、你干嘛…"}, line_cursor_); break;
        case 1: r.line = PickLine({"好开心～", "再摸一下嘛"}, line_cursor_); break;
        case 2: r.line = PickLine({"最喜欢被你摸头了", "嘿嘿嘿～"}, line_cursor_); break;
        default: r.line = PickLine({"最喜欢你了！", "要一直在一起哦", "你是最好的！"}, line_cursor_); break;
    }
    return r;
}

PetReaction PetEmotionEngine::OnPoked(double now_secs) {
    last_touch_secs_ = now_secs;
    PruneOld(pokes_, now_secs, 10.0);
    pokes_.push_back(now_secs);

    int recent4 = 0;
    for (double t : pokes_) {
        if ((now_secs - t) <= 4.0) ++recent4;
    }
    if (recent4 < 3 || !Ready("angry", 20.0, now_secs)) {
        Adjust(+0.3);
        return {};
    }
    Adjust(-2.0);
    pokes_.clear();
    PetReaction r;
    r.valid = true;
    r.trigger = "angry";
    r.emote = "💢";
    r.line = PickLine({"哼！不理你了", "再戳我就生气了！", "别戳啦！"}, line_cursor_);
    r.proactive = false;
    return r;
}

PetReaction PetEmotionEngine::OnDeleted(double now_secs) {
    PruneOld(deletes_, now_secs, 20.0);
    deletes_.push_back(now_secs);
    if (deletes_.size() < 15 || !Ready("comfort", 300.0, now_secs)) return {};
    deletes_.clear();
    PetReaction r;
    r.valid = true;
    r.trigger = "comfort";
    r.emote = "🍵";
    r.line = PickLine({"别急，慢慢来", "写不顺就先喝口水", "没关系，改改就好"}, line_cursor_);
    r.proactive = true;
    return r;
}

PetReaction PetEmotionEngine::OnResumed(double idle_secs, double now_secs) {
    if (idle_secs < 600.0 || !Ready("welcome", 1800.0, now_secs)) return {};
    Adjust(+1.0);
    PetReaction r;
    r.valid = true;
    r.trigger = "welcome";
    r.emote = "✨";
    r.line = (Level() >= 2)
                 ? PickLine({"你回来啦！想你了～", "欢迎回来！等你好久了"}, line_cursor_)
                 : PickLine({"你回来啦！", "欢迎回来～"}, line_cursor_);
    r.proactive = true;
    return r;
}

PetReaction PetEmotionEngine::OnShaken(double now_secs) {
    if (!Ready("dizzy", 20.0, now_secs)) return {};
    last_touch_secs_ = now_secs;
    PetReaction r;
    r.valid = true;
    r.trigger = "dizzy";
    r.emote = "💫";
    r.line = PickLine({"别晃啦，晕了…", "眼前全是星星"}, line_cursor_);
    r.proactive = false;
    return r;
}

PetReaction PetEmotionEngine::OnStared(double now_secs) {
    if (!Ready("shy", 40.0, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    r.trigger = "shy";
    r.emote = "☺️";
    r.line = PickLine({"一直盯着我看干嘛…", "被看得不好意思了"}, line_cursor_);
    r.proactive = false;
    return r;
}

PetReaction PetEmotionEngine::OnBreakReminder(double continuous_secs, double now_secs) {
    const double limit = static_cast<double>(kPetBreakMinutes) * 60.0;
    if (continuous_secs < limit || !Ready("break", limit, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    r.trigger = "break";
    r.emote = "☕";
    r.line = PickLine({"连续打字 50 分钟啦，站起来伸个懒腰吧～", "眼睛辛苦了，远眺休息一下呀"}, line_cursor_);
    r.proactive = true;
    return r;
}

void PetEmotionEngine::OnTouched(double now_secs) {
    last_touch_secs_ = now_secs;
}

PetReaction PetEmotionEngine::ApplyQuietMode(PetReaction r, bool quiet_mode) {
    if (quiet_mode && r.proactive) {
        r.line.clear();
    }
    return r;
}

std::string PetEmotionEngine::SerializeIni() const {
    std::ostringstream oss;
    oss << "# Liana Pet Emotion State\n";
    oss << "affection=" << static_cast<int>(std::round(affection_ * 10.0)) << "\n";
    oss << "last_day=" << last_day_ << "\n";
    oss << "typing_day=" << typing_day_ << "\n";
    oss << "typing_gained=" << static_cast<int>(std::round(typing_gained_ * 1000.0)) << "\n";
    oss << "night_noticed=" << night_noticed_ << "\n";
    return oss.str();
}

void PetEmotionEngine::LoadIni(const std::string& content) {
    std::istringstream iss(content);
    std::string line;
    while (std::getline(iss, line)) {
        const std::string t = Trim(line);
        if (t.empty() || t[0] == '#') continue;
        const size_t eq = t.find('=');
        if (eq == std::string::npos) continue;
        const std::string k = ToLowerAscii(Trim(t.substr(0, eq)));
        const std::string v = Trim(t.substr(eq + 1));
        if (k == "affection") {
            int x10 = 500;
            if (std::sscanf(v.c_str(), "%d", &x10) == 1) {
                SetAffection(static_cast<double>(x10) / 10.0);
            }
        } else if (k == "last_day") {
            last_day_ = v;
        } else if (k == "typing_day") {
            typing_day_ = v;
        } else if (k == "typing_gained") {
            int milli = 0;
            if (std::sscanf(v.c_str(), "%d", &milli) == 1) {
                typing_gained_ = (std::max)(0.0, (std::min)(5.0, static_cast<double>(milli) / 1000.0));
            }
        } else if (k == "night_noticed") {
            night_noticed_ = v;
        }
    }
}

// ---- PetKeyObserver ----

bool PetKeyObserver::Ready(const std::string& key, double cooldown_secs, double now_secs) {
    auto it = cooldowns_.find(key);
    if (it != cooldowns_.end() && (now_secs - it->second) < cooldown_secs) return false;
    cooldowns_[key] = now_secs;
    return true;
}

void PetKeyObserver::NoteCommit(double now_secs) {
    last_commit_secs_ = now_secs;
}

double PetKeyObserver::IdleSeconds(double now_secs) const {
    if (last_key_secs_ < -1e8) return 0.0;
    return (std::max)(0.0, now_secs - last_key_secs_);
}

double PetKeyObserver::ContinuousTypingSeconds(double now_secs) const {
    if (session_start_secs_ < -1e8 || last_key_secs_ < -1e8) return 0.0;
    if ((now_secs - last_key_secs_) > 300.0) return 0.0;
    return (std::max)(0.0, now_secs - session_start_secs_);
}

PetReaction PetKeyObserver::NoteError(double now_secs) {
    PruneOld(error_times_, now_secs, 90.0);
    error_times_.push_back(now_secs);
    if (error_times_.size() < 3 || !Ready("confused", 180.0, now_secs)) return {};
    error_times_.clear();
    PetReaction r;
    r.valid = true;
    r.trigger = "confused";
    r.emote = "🤔";
    r.line = PickLine({"是不是没找到想要的字？多打几个拼音试试",
                       "这个词不好打吗？打一次我就记住啦",
                       "选错啦？别急～"}, line_cursor_);
    r.proactive = true;
    return r;
}

PetReaction PetKeyObserver::OnShortcut(char lower_ch, double now_secs) {
    PetReaction r;
    switch (lower_ch) {
        case 'z':
            if (!Ready("undo", 4.0, now_secs)) return {};
            r.valid = true; r.trigger = "undo"; r.emote = "⏪";
            return r;
        case 's':
            if (!Ready("save", 20.0, now_secs)) return {};
            r.valid = true; r.trigger = "save"; r.emote = "💾";
            if (Ready("save-line", 600.0, now_secs)) r.line = "保存了，安心～";
            r.proactive = true;
            return r;
        case 'c':
            if (!Ready("copy", 3.0, now_secs)) return {};
            r.valid = true; r.trigger = "copy"; r.emote = "📋";
            return r;
        case 'v':
            if (!Ready("paste", 3.0, now_secs)) return {};
            r.valid = true; r.trigger = "paste"; r.emote = "📋";
            return r;
        default:
            return {};
    }
}

PetReaction PetKeyObserver::OnKey(uint16_t vk_code, double now_secs) {
    // 狂敲同一个键（7 次 / 2 秒）
    if (vk_code != 0) {
        if (same_key_code_ == vk_code) {
            PruneOld(same_key_times_, now_secs, 2.0);
            same_key_times_.push_back(now_secs);
        } else {
            same_key_code_ = vk_code;
            same_key_times_.assign(1, now_secs);
        }
        if (same_key_times_.size() >= 7 && Ready("noisy", 30.0, now_secs)) {
            same_key_times_.clear();
            PetReaction r;
            r.valid = true;
            r.trigger = "noisy";
            r.emote = "💥";
            r.line = PickLine({"好吵呀～", "键盘要被敲坏啦", "轻一点嘛"}, line_cursor_);
            r.proactive = true;
            return r;
        }
    }

    if (last_key_secs_ > -1e8) {
        const double gap = now_secs - last_key_secs_;
        if (gap >= 20.0 && gap < 600.0) {
            resumed_secs_ = now_secs;
        }
        if (gap > 300.0) {
            session_start_secs_ = now_secs;
        }
    } else {
        session_start_secs_ = now_secs;
    }
    last_key_secs_ = now_secs;

    PruneOld(key_times_, now_secs, 3.0);
    key_times_.push_back(now_secs);

    if (resumed_secs_ > -1e8 && (now_secs - resumed_secs_) < 4.0) {
        int burst = 0;
        for (double t : key_times_) {
            if (t >= resumed_secs_) ++burst;
        }
        if (burst >= 14 && Ready("eureka", 300.0, now_secs)) {
            resumed_secs_ = -1e9;
            PetReaction r;
            r.valid = true;
            r.trigger = "eureka";
            r.emote = "💡";
            r.line = PickLine({"灵感来了！", "想到了！", "就是这个！"}, line_cursor_);
            r.proactive = true;
            return r;
        }
    }

    if (key_times_.size() >= 24 && Ready("typing_fast", 180.0, now_secs)) {
        PetReaction r;
        r.valid = true;
        r.trigger = "typing_fast";
        r.emote = "🔥";
        r.line = PickLine({"手速好快！", "噼里啪啦～", "停不下来了！"}, line_cursor_);
        r.proactive = true;
        return r;
    }
    return {};
}

PetReaction PetKeyObserver::OnDelete(double now_secs) {
    if (last_commit_secs_ > -1e8 && (now_secs - last_commit_secs_) < 2.0) {
        last_commit_secs_ = -1e9;
        auto confused = NoteError(now_secs);
        if (confused.valid) return confused;
        if (Ready("oops", 30.0, now_secs)) {
            PetReaction r;
            r.valid = true;
            r.trigger = "oops";
            r.emote = "😛";
            return r;
        }
    }
    PruneOld(delete_times_, now_secs, 1.0);
    delete_times_.push_back(now_secs);
    if (delete_times_.size() >= 3 && Ready("deleting", 3.0, now_secs)) {
        PetReaction r;
        r.valid = true;
        r.trigger = "deleting";
        r.emote = "🧽";
        return r;
    }
    return {};
}

PetReaction PetKeyObserver::OnEnter(double now_secs) {
    if (!Ready("enter", 2.5, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    r.trigger = "enter";
    return r;
}

PetReaction PetKeyObserver::OnTab(double now_secs) {
    if (!Ready("tab", 1.5, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    r.trigger = "tab";
    return r;
}

PetReaction PetKeyObserver::OnEsc(double now_secs) {
    if (!Ready("esc", 4.0, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    r.trigger = "esc";
    r.emote = "🙅";
    return r;
}

PetReaction PetKeyObserver::OnArrow(uint16_t dir, double now_secs) {
    if (!Ready("arrow", 0.5, now_secs)) return {};
    PetReaction r;
    r.valid = true;
    switch (dir) {
        case 0: r.trigger = "arrow_left"; break;
        case 1: r.trigger = "arrow_right"; break;
        case 2: r.trigger = "arrow_up"; break;
        default: r.trigger = "arrow_down"; break;
    }
    return r;
}

PetReaction PetKeyObserver::OnSelectFailed(double now_secs) {
    return NoteError(now_secs);
}

// ---- PetChatBrain ----

PetChatReply PetChatBrain::Reply(const std::string& message_utf8,
                                 LianaConfig& cfg,
                                 const PetStatsTracker& stats,
                                 const PetEmotionEngine& emotion,
                                 const std::string& today_key,
                                 const std::string& timestamp_text) {
    const std::string raw = Trim(message_utf8);
    const std::string t = ToLowerAscii(raw);
    PetChatReply reply;
    if (raw.empty()) {
        reply.text = "我在呢～你可以跟我说「统计」「换樱花」「别乱跑」「关掉联想词」或「记个愿望：…」";
        return reply;
    }

    const bool wants_off = ContainsAny(t, {"别", "不要", "关闭", "关掉", "去掉", "取消", "停"});
    const bool wants_on = ContainsAny(t, {"打开", "开启", "启用", "恢复", "回来", "继续", "显示"});

    // 1. 愿望单记录
    if (ContainsAny(t, {"愿望", "记一下", "许愿", "需求"})) {
        reply.wish_recorded = true;
        reply.wish_line = "[" + timestamp_text + "] " + raw;
        reply.trigger = "chat_happy";
        reply.emote = "📝";
        reply.text = "好哒，已经写进本地愿望单（%APPDATA%\\Liana\\wishlist.txt）啦！";
        return reply;
    }

    // 2. 统计 / 战绩 / 好感度
    if (ContainsAny(t, {"多少字", "统计", "战绩", "好感", "亲密", "今天"})) {
        const PetDayStats d = stats.Today(today_key);
        char buf[320]{};
        std::snprintf(buf, sizeof(buf),
                      "今天打了 %d 字（敲了 %d 键、少敲 %d 键，删字 %d 次）；我们现在「%s」 %s",
                      d.chars, d.keys, d.saved, d.deletes,
                      emotion.LevelLabel().c_str(), emotion.HeartsUtf8().c_str());
        reply.text = buf;
        reply.trigger = "chat_happy";
        reply.emote = "📊";
        return reply;
    }

    // 3. 切换桌宠形象
    if (ContainsAny(t, {"换", "形象", "皮肤", "角色", "变身"})) {
        if (ContainsAny(t, {"樱花", "粉", "sakura"})) {
            cfg.pet_style = "sakura";
            reply.config_changed = true;
            reply.trigger = "love";
            reply.emote = "🌸";
            reply.text = "变身成「樱花团子」啦～好看吗？";
            return reply;
        }
        if (ContainsAny(t, {"柴", "狗", "橙", "琥珀", "amber"})) {
            cfg.pet_style = "amber";
            reply.config_changed = true;
            reply.trigger = "love";
            reply.emote = "🐕";
            reply.text = "汪！切换成「琥珀柴柴」陪你打字～";
            return reply;
        }
        if (ContainsAny(t, {"猫", "黑", "墨玉", "暗", "obsidian"})) {
            cfg.pet_style = "obsidian";
            reply.config_changed = true;
            reply.trigger = "love";
            reply.emote = "🐈‍⬛";
            reply.text = "喵～「墨玉猫猫」上线！";
            return reply;
        }
        if (ContainsAny(t, {"松萝", "绿", "默认", "moss"})) {
            cfg.pet_style = "moss";
            reply.config_changed = true;
            reply.trigger = "love";
            reply.emote = "🌿";
            reply.text = "变回「松萝精灵」啦～";
            return reply;
        }
    }

    // 4. 安静模式
    if (ContainsAny(t, {"安静", "别说话", "闭嘴", "静音"})) {
        cfg.pet_quiet = !wants_on || ContainsAny(t, {"安静", "别说话", "闭嘴", "静音"});
        if (ContainsAny(t, {"取消安静", "关闭安静", "开口", "说话吧"})) cfg.pet_quiet = false;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_quiet
                         ? "好，进入安静模式——我只做动作和表情，不主动冒泡打扰你"
                         : "耶！退出安静模式啦，又可以陪你唠嗑了";
        return reply;
    }

    // 5. 溜达 / 跟随鼠标 / 休息提醒
    if (ContainsAny(t, {"乱跑", "溜达", "走来走去"})) {
        cfg.pet_roam = wants_on && !wants_off;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_roam ? "好呀，空闲时我会偶尔溜达一下" : "好，我不到处溜达了，乖乖待在原地";
        return reply;
    }
    if (ContainsAny(t, {"跟随鼠标", "跟着鼠标", "看鼠标", "眼神"})) {
        cfg.pet_follow_mouse = wants_on && !wants_off;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_follow_mouse ? "好，眼睛继续跟着你的光标转～" : "好，我不再盯着鼠标看了";
        return reply;
    }
    if (ContainsAny(t, {"休息提醒", "久坐"})) {
        cfg.pet_break_reminder = wants_on && !wants_off;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_break_reminder ? "收到，连打 50 分钟会提醒你喝水伸懒腰" : "好，休息提醒关掉了，不过还是要注意护眼哦";
        return reply;
    }
    if (ContainsAny(t, {"走过来", "跟着我走", "跟我走"})) {
        cfg.pet_follow_walk = !wants_off;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_follow_walk ? "好，鼠标停在远处我就走过去找你～" : "好，我待在原地看着你";
        return reply;
    }
    if (ContainsAny(t, {"场景", "道具"})) {
        if (ContainsAny(t, {"道具"})) {
            cfg.pet_scene_props = wants_on && !wants_off;
            reply.text = cfg.pet_scene_props ? "好呀，场景里会把道具也摆出来" : "好，只让角色自己表演，不摆道具";
        } else {
            cfg.pet_scenes = wants_on && !wants_off;
            reply.text = cfg.pet_scenes ? "场景跟随打开啦：打游戏 / 写代码 / 听歌时我会摆出对应样子" : "好，不再跟着应用换场景了";
        }
        reply.config_changed = true;
        reply.trigger = "chat";
        return reply;
    }
    if (ContainsAny(t, {"入场", "离场", "动画"})) {
        cfg.pet_entrance = wants_on && !wants_off;
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = cfg.pet_entrance ? "入场 / 离场动画打开啦" : "好，出场直接出现，不播动画了";
        return reply;
    }
    if (ContainsAny(t, {"放大", "大一点", "变大", "太小"})) {
        cfg.pet_zoom = (std::min)(1.5, cfg.pet_zoom + 0.1);
        reply.config_changed = true;
        reply.trigger = "chat";
        char buf[96]{};
        std::snprintf(buf, sizeof(buf), "变大啦，现在大小 %d%%", static_cast<int>(std::round(cfg.pet_zoom * 100.0)));
        reply.text = buf;
        return reply;
    }
    if (ContainsAny(t, {"缩小", "小一点", "变小", "太大"})) {
        cfg.pet_zoom = (std::max)(0.05, cfg.pet_zoom - 0.1);
        reply.config_changed = true;
        reply.trigger = "chat";
        char buf[96]{};
        std::snprintf(buf, sizeof(buf), "缩小啦，现在大小 %d%%", static_cast<int>(std::round(cfg.pet_zoom * 100.0)));
        reply.text = buf;
        return reply;
    }
    if (ContainsAny(t, {"半身"})) {
        cfg.pet_framing = "bust";
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = "画幅切成半身啦～";
        return reply;
    }
    if (ContainsAny(t, {"全身"})) {
        cfg.pet_framing = "full";
        reply.config_changed = true;
        reply.trigger = "chat";
        reply.text = "画幅切回全身啦～";
        return reply;
    }

    // 6. 联动修改输入法核心偏好（立刻写回 config.ini 并通知 TSF）
    if (ContainsAny(t, {"联想", "预测"})) {
        if (wants_off) {
            cfg.predictions_enabled = false;
            reply.config_changed = true;
            reply.text = "已帮你关闭上屏后联想词（设置 › 常规与输入 可随时开回来）";
            return reply;
        }
        if (wants_on) {
            cfg.predictions_enabled = true;
            reply.config_changed = true;
            reply.text = "已开启上屏后离线链式联想词～";
            return reply;
        }
    }
    if (ContainsAny(t, {"竖排", "纵向"})) {
        cfg.horizontal_candidates = false;
        reply.config_changed = true;
        reply.text = "候选窗已切换为竖排显示！";
        return reply;
    }
    if (ContainsAny(t, {"横排", "横向"})) {
        cfg.horizontal_candidates = true;
        reply.config_changed = true;
        reply.text = "候选窗已切换为横排显示！";
        return reply;
    }
    if (ContainsAny(t, {"深色", "暗色", "夜间"})) {
        cfg.theme = "dark";
        reply.config_changed = true;
        reply.text = "候选窗已切到深色外观～";
        return reply;
    }
    if (ContainsAny(t, {"浅色", "亮色", "白天"})) {
        cfg.theme = "light";
        reply.config_changed = true;
        reply.text = "候选窗已切到浅色外观～";
        return reply;
    }
    if (ContainsAny(t, {"繁体", "繁體"})) {
        cfg.traditional = !wants_off;
        reply.config_changed = true;
        reply.text = cfg.traditional ? "已切换为繁体候选输出" : "已切回简体候选输出";
        return reply;
    }
    if (ContainsAny(t, {"简体", "簡體"})) {
        cfg.traditional = false;
        reply.config_changed = true;
        reply.text = "已切回简体候选输出～";
        return reply;
    }

    // 7. 温暖陪聊兜底（根据好感度分级）
    if (ContainsAny(t, {"你好", "哈喽", "hi", "hello", "在吗"})) {
        reply.trigger = "welcome";
        reply.emote = "✨";
        reply.text = (emotion.Level() >= 2)
                         ? "在呀在呀！随时陪着你～想查统计还是调输入法设置？"
                         : "你好呀！我是松萝桌宠，你可以让我改设置、查今天字数或换形象～";
        return reply;
    }
    if (ContainsAny(t, {"累", "困", "辛苦", "烦", "难"})) {
        reply.trigger = "comfort";
        reply.emote = "🍵";
        reply.text = "辛苦啦～先喝口热水缓一缓，我在这里安静陪你";
        return reply;
    }

    reply.trigger = "chat";
    reply.text = (emotion.Level() >= 2)
                     ? "嗯嗯，我都听着呢～对了，直接跟我说「统计」「换樱花」「竖排」「别乱跑」我就能当场帮你改！"
                     : "收到！你可以试着对我说「今天打了多少字」「换琥珀柴柴」「关掉联想词」或「记一下愿望：…」";
    return reply;
}

// ---- PetGazeGate ----

PetGazeState PetGazeGate::Update(double cursor_dx,
                                 double cursor_dy,
                                 bool follow_mouse,
                                 bool has_active_anim,
                                 double now_secs) {
    if (std::fabs(cursor_dx - last_dx_) > 1.5 || std::fabs(cursor_dy - last_dy_) > 1.5) {
        last_dx_ = cursor_dx;
        last_dy_ = cursor_dy;
        last_move_secs_ = now_secs;
    }

    double target_x = 0.0;
    double target_y = 0.0;
    if (follow_mouse) {
        const double dist = std::hypot(cursor_dx, cursor_dy);
        if (dist > 1.0) {
            const double scale = (std::min)(1.0, dist / 240.0);
            target_x = (cursor_dx / dist) * scale;
            target_y = (cursor_dy / dist) * scale;
        }
    }

    // 指数平滑追随
    cur_x_ += (target_x - cur_x_) * 0.28;
    cur_y_ += (target_y - cur_y_) * 0.28;

    PetGazeState st;
    st.eye_x = cur_x_;
    st.eye_y = cur_y_;
    const bool pointer_idle = (now_secs - last_move_secs_) >= 2.0;
    const bool eyes_settled = std::fabs(target_x - cur_x_) < 0.02 && std::fabs(target_y - cur_y_) < 0.02;
    st.idle_throttled = !has_active_anim && pointer_idle && eyes_settled;
    st.recommended_fps = st.idle_throttled ? 4 : 30;
    return st;
}

// ---- 时间工具 ----

std::string FormatDayKeyUtc(int64_t unix_secs) {
    const std::time_t tt = static_cast<std::time_t>(unix_secs);
    std::tm tm_val{};
#ifdef _WIN32
    localtime_s(&tm_val, &tt);
#else
    localtime_r(&tt, &tm_val);
#endif
    char buf[32]{};
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
                  tm_val.tm_year + 1900, tm_val.tm_mon + 1, tm_val.tm_mday);
    return buf;
}

std::string FormatTimestampUtc(int64_t unix_secs) {
    const std::time_t tt = static_cast<std::time_t>(unix_secs);
    std::tm tm_val{};
#ifdef _WIN32
    localtime_s(&tm_val, &tt);
#else
    localtime_r(&tt, &tm_val);
#endif
    char buf[32]{};
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d",
                  tm_val.tm_year + 1900, tm_val.tm_mon + 1, tm_val.tm_mday,
                  tm_val.tm_hour, tm_val.tm_min);
    return buf;
}

}  // namespace liana
