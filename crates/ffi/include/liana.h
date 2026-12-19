/* Liana C ABI v1
 *
 * 约定：
 * - 所有返回的 char* 由调用方用 liana_free_string 释放；
 * - 所有函数在内部捕获 panic，不会跨 FFI 边界展开；
 * - 组合态以 JSON 返回，字段见 liana_composition_json 注释。
 */
#ifndef LIANA_H
#define LIANA_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LianaSession LianaSession;
typedef struct LianaAppMode LianaAppMode;
typedef struct LianaEvolution LianaEvolution;

/* 创建会话。mode: "pinyin" | "flypy" | "mspy" | "zrm" | "en" | "ja"；
 * 传 NULL 时使用内置词典与拼音模式。 */
LianaSession *liana_new(const char *mode);

/* 使用外部 IFD1 词典文件创建会话；失败时回退内置词典。 */
LianaSession *liana_new_with_dict(const char *mode, const char *dict_path);

/* 基础词库 + 词包目录（支持 *.tsv / *.txt / *.dict.yaml / *.yaml / *.scel / *.ifd；
 * 没写拼音的词表自动注音）。进程内共享同一份词库；任一参数为 NULL 时跳过该层。 */
LianaSession *liana_new_with_layers(const char *mode, const char *dict_path, const char *layers_dir);

/* 强制刷新共享词库缓存并热替换当前会话词典（词库启停/导入后立即生效，无需重启输入法）。
 * 返回重载后的词典词条总数；失败返回 -1。 */
int32_t liana_reload_dict(LianaSession *session, const char *dict_path, const char *layers_dir);

/* 当前会话词典统计 JSON：{"keys":...,"entries":...,"hasLm":true/false,"lmEntries":...}。
 * 返回值由调用方用 liana_free_string 释放。 */
char *liana_dict_stats_json(LianaSession *session);

/* 导入/校验外部词库（支持 .scel / .dict.yaml / .yaml / .tsv / .txt / .ifd）并输出标准 TSV
 * 到 dest_tsv_path（传入 NULL 时仅校验不落盘）。返回 JSON 导入报告
 * {"total":...,"imported":...,"skipped":...,"errors":[...]}，由调用方释放。 */
char *liana_import_dict_file(const char *src_path, const char *dest_tsv_path, const char *base_dict_path);

/* 把第 index 个候选提到第一位（同层内换位，不改学习记录；前端本机模型重排长句用）。返回 1 表示换了位置。 */
int32_t liana_promote(LianaSession *session, uint32_t index);

/* 钉选候选（微信式「固定到首位」）：同层内置顶并持久化（用户模型 TSV @pin 段）。返回 1 表示已记录。 */
int32_t liana_pin_candidate(LianaSession *session, const char *text);

/* 屏蔽候选（「不再显示这个词」）：只对多字词生效，同时清除其个人词频（@ban 段）。返回 1 表示已屏蔽。 */
int32_t liana_ban_candidate(LianaSession *session, const char *text);

/* 停顿档模型是否已挂载（pause-model.safetensors，与 base.ifd 同目录或
 * models/rerank/ 下）。返回 1 表示 liana_pause_rerank 可用。 */
int32_t liana_pause_rerank_ready(LianaSession *session);

/* 停顿接手：用 25M 高精度模型对当前组合态做一次层内融合重排。返回 1 表示首选变了。 */
int32_t liana_pause_rerank(LianaSession *session);

void liana_free(LianaSession *session);

/* 释放进程级词典与重排模型缓存（供移动端内存警告时回收；存活会话不受影响）。 */
void liana_clear_caches(void);

/* 输入一个字符（UTF-8，单个码点）。返回 1 表示被接受。 */
int32_t liana_feed(LianaSession *session, const char *utf8_char);

int32_t liana_backspace(LianaSession *session);

/* 清空组合缓冲（保留已提交上下文与联想词上下文）。 */
void liana_clear(LianaSession *session);

/* 重置预测/二元组上下文（切应用、回车换行、句末标点等句界处调用，避免跨句污染个人二元组）。 */
void liana_reset_context(LianaSession *session);

/* 切换模式，返回 1 表示成功。 */
/* 目标语言候选（目前只有 "en"）：打开后中文候选照常在最前，目标语言的词义
 * 追加在候选栏末尾。传 "" 或 "off" 关闭；不支持的语言返回 0。
 * 候选 JSON 里用 comment:"EN" 标记这一类候选。 */
int32_t liana_set_target_language(LianaSession *session, const char *lang);

/* 当前目标语言（"en" 或空串）；返回值由调用方用 liana_free_string 释放。 */
char *liana_target_language(LianaSession *session);

int32_t liana_set_mode(LianaSession *session, const char *mode);

/* 当前语言 id（自定义语言包下可能与 mode 枚举不同）。 */
char *liana_mode(LianaSession *session);

/* 内置语言清单（JSON 数组）：[{"id":"...","label":"...","policy":"ascii|unicode"}]。
 * id 可直接传给 liana_set_mode；policy 是该语言的输入闸门。
 * 返回值由调用方用 liana_free_string 释放。 */
char *liana_languages(void);

/* 是否处于组合态：不生成 JSON，供前端每键走快路径。 */
int32_t liana_has_composition(LianaSession *session);

/* 简繁显示：on 非 0 时候选转成繁体（学习与重排仍以简体为准）。 */
int32_t liana_set_traditional(LianaSession *session, int32_t on);
int32_t liana_traditional(LianaSession *session);

/* 组合态 JSON：
 * {"raw":"nihao","preedit":"ni hao","candidates":[
 *    {"text":"你好","consumed":5,"kind":"sentence","comment":"ni hao","reading":"exact"}]}
 * "reading" 仅在 comment 是拼音读音时出现："exact" = 与输入拼写一致（可隐藏），
 * "corrected" = 模糊音 / 纠错 / 简拼 / 补全得到的读音（建议显示）。
 * 无 "reading" 的 comment 是标签（短语、表情名等），应始终显示。
 */
char *liana_composition_json(LianaSession *session);

/* 上屏后的离线联想词 JSON 数组（格式与 composition.candidates 一致）。
 * 融合个人二元组 + 词典扩展词 + LMC2 字级搭配模型；无联想时返回 "[]"。
 * 返回值由调用方用 liana_free_string 释放。 */
char *liana_predictions_json(LianaSession *session, uint32_t limit);

/* 选择候选上屏，返回提交文本；索引越界返回 NULL。 */
char *liana_select(LianaSession *session, uint32_t index);

/* 原样上屏当前缓冲，返回提交文本；缓冲为空返回 NULL。 */
char *liana_commit_raw(LianaSession *session);

/* 用户词学习：导入/导出 TSV（词\t次数），供加密存储层使用。 */
char *liana_user_export(LianaSession *session);

int32_t liana_user_import(LianaSession *session, const char *tsv);

/* 外部文本上屏（语音等）的学习入口：记词并更新二元组上下文；成功 0，参数无效 -1。 */
int32_t liana_record_commit(LianaSession *session, const char *text);

/* 备份与恢复：导出带版本头与 CRC32 的明文包（前端负责加密落盘、明文导出二次确认）；
 * 导入时 merge 非 0 表示同名条目取较大次数，返回条目数，失败返回 -1。 */
char *liana_backup_export(LianaSession *session);
int32_t liana_backup_import(LianaSession *session, const char *text, int32_t merge);

void liana_free_string(char *s);

/* 本地 AI 增强（零云 API）：模型目录与内存推荐，JSON 由调用方释放。 */
char *liana_ai_catalog_json(void);
char *liana_ai_recommend_json(uint64_t total_ram_mb);

/* 每应用中英模式记忆：本地统计模型，只存 bundle id 与票数，无按键内容。
 * 句柄独立于输入会话，整个进程共享一份；持久化由前端负责。 */
LianaAppMode *liana_app_mode_new(void);
void liana_app_mode_free(LianaAppMode *memory);

/* 记录一次信号：zh 非 0 为中文侧；strong 非 0 为手动切换（Shift/菜单），
 * 否则为上屏弱信号；now 为 Unix 秒。返回 1 表示已记录。 */
int32_t liana_app_mode_observe(LianaAppMode *memory, const char *app_id,
                                   int32_t zh, int32_t strong, uint64_t now);

/* 记录一次信号（按语言 id，M2）：lang = zh/ja/en/ko/es...；strong 非 0 为手动切换。 */
int32_t liana_app_mode_observe_lang(LianaAppMode *memory, const char *app_id,
                                       const char *lang, int32_t strong, uint64_t now);

/* 该应用最该用哪种语言？返回语言 id（调用方释放），NULL = 样本不足不干预。 */
char *liana_app_mode_decide_lang(LianaAppMode *memory, const char *app_id,
                                    uint64_t now);

/* 兼容旧接口：1 = 中文，0 = 英文，-1 = 样本不足或不干预（含日语等第三种语言）。 */
int32_t liana_app_mode_decide(LianaAppMode *memory, const char *app_id,
                                  uint64_t now);

/* 忘记单个应用的偏好。返回 1 表示存在过并已删除。 */
int32_t liana_app_mode_forget(LianaAppMode *memory, const char *app_id);

/* 清空全部学习结果（关闭学习开关时调用，不留数据）。 */
void liana_app_mode_forget_all(LianaAppMode *memory);

/* 学习结果 TSV 导出/导入（应用\t中文票\t英文票\t上屏天\t上屏票\t更新时间）。 */
char *liana_app_mode_export(LianaAppMode *memory);
int32_t liana_app_mode_import(LianaAppMode *memory, const char *tsv);

/* 输入统计总结（全为计数，零内容）：返回指标 JSON，由调用方释放。
 * 最后四个参数是 E3 评估层：selections = 选词数，top1_hits = 实际首选命中，
 * base_top1_hits = 反事实首选命中（剔除学习修正的基线排序），reselects = 重选次数；
 * 输出含 top1_rate / base_top1_rate / reselect_rate（百分数，无选词时为 0）。 */
char *liana_stats_digest_json(uint64_t chars, uint64_t keys, uint64_t deletes,
                                  uint64_t enters, uint64_t saved_keys,
                                  uint64_t voice_chars, uint64_t active_secs,
                                  uint64_t stare_max_secs, uint64_t selections,
                                  uint64_t top1_hits, uint64_t base_top1_hits,
                                  uint64_t reselects);

/* 插件包扫描（皮肤/桌宠/词典声明式数据包，零代码执行）：
 * 返回目录 JSON {"packs":[...],"errors":[...]}，由调用方释放。 */
char *liana_plugin_scan_json(const char *dir);

/* 知你自进化（ADR-0008 决策层）：上下文赌动机账本，全本地可解释。
 * reward_x100：100 选词 / 150 重选 / -200 删除 / 60 次选。 */
LianaEvolution *liana_evolution_new(void);
void liana_evolution_free(LianaEvolution *memory);

int32_t liana_evolution_reward(LianaEvolution *memory, const char *word,
                                   const char *lex_window, const char *app,
                                   uint32_t hour, int32_t reward_x100, uint64_t now);

/* 候选重排：输入 [{"text":..,"score":..},...]，输出按修正后分降序
 * [{"text":..,"score":..,"delta":..},...]，由调用方释放。 */
char *liana_evolution_adjust_json(LianaEvolution *memory, const char *candidates_json,
                                      const char *lex_window, const char *app,
                                      uint32_t hour, uint64_t now);

/* 决策轨道：[{"feature":..,"affinity":..},...]，由调用方释放。 */
char *liana_evolution_explain_json(LianaEvolution *memory, const char *word,
                                       const char *lex_window, const char *app,
                                       uint32_t hour, uint64_t now);

/* 学习账本 TSV 导出/导入与清空。 */
char *liana_evolution_export(LianaEvolution *memory);
int32_t liana_evolution_import(LianaEvolution *memory, const char *tsv);
void liana_evolution_forget_all(LianaEvolution *memory);

/* 知你教学层接线（ADR-0008 E1）：会话内的选词/删除序列 → 共享账本奖励，
 * 候选排序自动接 adjust（仅同层重排，封顶 ±3）。账本为进程单例，
 * 经任意会话读写；持久化由前端负责。 */

/* 同步决策上下文与开关（会话激活时调用）：app 可为 NULL/空串；
 * hour 0-23；enabled 非 0 开学习；now 为 Unix 秒（兼作重排时钟）。返回 1 表示已设置。 */
int32_t liana_set_evolution_context(LianaSession *session, const char *app,
                                        uint32_t hour, int32_t enabled, uint64_t now);

/* 把中文候选翻成一行目标语言：lang 取 "en"/"ja"/"ko"/"fr"/"de"/"es"/"ru"。
 * 离线对照表 + 最长匹配，拉丁片段原样保留；不认识的语言码返回空串。
 * 返回值由调用方用 liana_free_string 释放。 */
char *liana_translate(const char *text, const char *lang);

/* 确认一次选词：必须在 liana_select 成功后调用。alt_rank 非 0 表示
 * 数字键选了第 2+ 候选（+0.6），否则 +1.0；删除后的窗口内重选自动记 +1.5。 */
int32_t liana_evolution_note_selection(LianaSession *session, int32_t alt_rank,
                                           uint64_t now);

/* 无组合态的删除键：按「选了又删」记 −2 并武装重选期待；窗口外/重复删忽略。 */
int32_t liana_evolution_note_delete(LianaSession *session, uint64_t now);

/* 取走最近一次选词的评估（E3 反事实对比）：必须在 note_selection 之后调用。
 * 返回 {"actualTop1":..,"baseTop1":..,"reselect":..,"altRank":..}，由调用方释放；
 * actualTop1 = 选的是学习重排后的首选，baseTop1 = 基线（无学习）排序里也是首选，
 * 两者之差就是学习的收益；无待取评估时返回 NULL。 */
char *liana_evolution_eval_json(LianaSession *session);

/* 共享账本 TSV 导出/导入/清空（格式与 E0 独立句柄一致）。 */
char *liana_evolution_session_export(LianaSession *session);
int32_t liana_evolution_session_import(LianaSession *session, const char *tsv);
void liana_evolution_session_forget(LianaSession *session);

/* 知你喂食层（ADR-0008 E2）：文档 → 术语提炼 → 营养库。
 * 营养词获得词典级加分与按键召回（内核按词典单字读音派生拼音串），
 * 忘记即全部效果消失。 */

/* 术语提炼（纯函数，不经会话）：输入文档文本，输出
 * [{"term":..,"count":..},...]（复现次数降序，上限 50），由调用方释放。 */
char *liana_feed_extract_json(const char *text);

/* 喂入一条营养词；strength 为文档内复现次数（>=1），now 为 Unix 秒。
 * 返回 1 表示已入库（重复喂同一词：强度累加、出处与时间刷新）。 */
int32_t liana_nutrition_add(LianaSession *session, const char *term,
                                const char *source, uint32_t strength, uint64_t now);

/* 营养库列举（按加入时间倒序）：[{"term":..,"keys":..,"source":..,
 * "strength":..,"addedAt":..},...]，由调用方释放。 */
char *liana_nutrition_list_json(LianaSession *session);

/* 忘记一条营养词：返回 1 表示存在过并已删除。 */
int32_t liana_nutrition_forget(LianaSession *session, const char *term);

/* 清空营养库。 */
void liana_nutrition_forget_all(LianaSession *session);

/* 营养库 TSV 导出/导入（词\t按键串\t出处\t强度\t加入时间）；导入返回行数。 */
char *liana_nutrition_export(LianaSession *session);
int32_t liana_nutrition_import(LianaSession *session, const char *tsv);

/* 卡片：把一段文字排成卡片，返回自包含 HTML（内联 CSS、亮暗跟随系统）。
 * meta 可为 NULL。不需要模型：编号行拆成事项，其余原文进转写区。
 * 返回字符串由调用方用 liana_free_string 释放。 */
char *liana_card_html(const char *text, const char *meta);

/* 卡片：同一棵排版树导出的 Markdown，由调用方释放。 */
char *liana_card_markdown(const char *text, const char *meta);

/* 版本字符串（静态，勿释放）。 */
const char *liana_version(void);

/* —— 跨设备同步载荷（liana-sync CRDT 内核：HLC + LWW/G-Counter） ——
 * Store 不透明，前端单线程顺序调用；乱序/重复投递安全（合并幂等）。
 * 线文本（wire）为 TSV 行格式（crates/sync）；apply 返回成功行数，解析失败 -1。
 * 返回字符串由调用方用 liana_free_string 释放。 */
typedef struct LianaSyncStore LianaSyncStore;
LianaSyncStore *liana_sync_new(void);
void liana_sync_free(LianaSyncStore *store);
int32_t liana_sync_apply_wire(LianaSyncStore *store, const char *wire);
char *liana_sync_export_wire(LianaSyncStore *store);
char *liana_sync_wordfreq_tsv(LianaSyncStore *store);
char *liana_sync_settings_json(LianaSyncStore *store);
/* 载荷构建：把本端的一条增量灌进 Store（Hlc 由 wall_ms + device 组成，counter 0）。 */
int32_t liana_sync_push_wordfreq(LianaSyncStore *store, const char *key, const char *word,
                                 int64_t delta, uint64_t wall_ms, const char *device);
int32_t liana_sync_push_setting(LianaSyncStore *store, const char *key, const char *value,
                                uint64_t wall_ms, const char *device);
int32_t liana_sync_push_wordbook(LianaSyncStore *store, const char *key, const char *word,
                                 uint32_t freq, uint64_t wall_ms, const char *device);

#ifdef __cplusplus
}
#endif

#endif /* LIANA_H */
