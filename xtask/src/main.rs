//! 松萝构建工具（零依赖）。
//!
//! ```text
//! xtask dict build <input.tsv> -o <output.ifd> [--with-base]
//! xtask dict import-rime <dict.yaml> -o <output.ifd> [--with-base]
//! xtask dict import-rime-multi -o <output.ifd> [--tsv out.tsv] [--max-entries N] \
//!     <file.yaml[:scale]> [<file.yaml[:scale]> ...]
//! xtask dict stats <file.ifd|file.tsv>
//! ```

use std::path::{Path, PathBuf};
use std::process::ExitCode;

mod eval_words;
mod gram;
mod lm_from_text;

use liana_dict::Dictionary;
use liana_dict::import::{ImportReport, parse_rime_dict, parse_rime_dicts, parse_tsv};
use liana_plugin::Pack;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("错误: {e}");
            eprintln!();
            usage();
            ExitCode::FAILURE
        }
    }
}

fn run(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("dict") => dict_cmd(&args[1..]),
        Some("plugin") => plugin_cmd(&args[1..]),
        Some("accuracy") if args.get(1).map(String::as_str) == Some("--hard") => {
            accuracy_hard_cmd(&args[2..])
        }
        Some("accuracy") => accuracy_cmd(),
        Some("eval-corpus") => eval_corpus_cmd(&args[1..]),
        Some("eval-words") => eval_words::run(&args[1..]),
        Some("learn-eval") => learn_eval_cmd(&args[1..]),
        Some("query") => query_cmd(&args[1..]),
        Some("lm") => lm_cmd(&args[1..]),
        Some("-h") | Some("--help") => {
            usage();
            Ok(())
        }
        Some(other) => Err(format!("未知命令: {other}")),
        None => {
            usage();
            Ok(())
        }
    }
}

/// `xtask accuracy`：输入准确率体检——生产词库跑 90+ 真实场景，
/// 按「首选是否就是想要的那一个」计分，暴露排序/词频/分词的真实短板。
fn accuracy_cmd() -> Result<(), String> {
    use std::collections::BTreeMap;
    use std::sync::Arc;

    use liana_core::Mode;
    use liana_engine::Session;

    let tsv = std::fs::read_to_string("crates/dict/data/base-large.tsv").map_err(|e| {
        format!("读不到 crates/dict/data/base-large.tsv: {e}（请在仓库根目录运行）")
    })?;
    let (dict, _) = parse_tsv(&tsv);
    let dict = Arc::new(dict);
    println!("词库: {} 词条，开始体检…", dict.entry_count());

    // (分组, 按键, 期望首选)
    let cases: &[(&str, &str, &str)] = &[
        // ── 日常高频词 ──
        ("日常高频", "nihao", "你好"),
        ("日常高频", "xiexie", "谢谢"),
        ("日常高频", "zaijian", "再见"),
        ("日常高频", "duibuqi", "对不起"),
        ("日常高频", "meiguanxi", "没关系"),
        ("日常高频", "huanying", "欢迎"),
        ("日常高频", "kuaile", "快乐"),
        ("日常高频", "mingtian", "明天"),
        ("日常高频", "zuotian", "昨天"),
        ("日常高频", "xianzai", "现在"),
        ("日常高频", "shijian", "时间"),
        ("日常高频", "keyi", "可以"),
        ("日常高频", "yinggai", "应该"),
        ("日常高频", "bixu", "必须"),
        ("日常高频", "xuyao", "需要"),
        ("日常高频", "xiwang", "希望"),
        ("日常高频", "yijing", "已经"),
        ("日常高频", "yinwei", "因为"),
        ("日常高频", "suoyi", "所以"),
        ("日常高频", "danshi", "但是"),
        ("日常高频", "haishi", "还是"),
        ("日常高频", "shenme", "什么"),
        ("日常高频", "zenme", "怎么"),
        ("日常高频", "zheyang", "这样"),
        ("日常高频", "zhidao", "知道"),
        ("日常高频", "mingbai", "明白"),
        ("日常高频", "jixu", "继续"),
        ("日常高频", "chongxin", "重新"),
        // ── 专名地名 ──
        ("专名地名", "beijing", "北京"),
        ("专名地名", "shanghai", "上海"),
        ("专名地名", "zhongguo", "中国"),
        ("专名地名", "changcheng", "长城"),
        ("专名地名", "huanghe", "黄河"),
        ("专名地名", "xi'an", "西安"),
        ("专名地名", "xingqitian", "星期天"),
        ("专名地名", "gongzuori", "工作日"),
        // ── 工作/科技 ──
        ("工作科技", "gongzuo", "工作"),
        ("工作科技", "xiangmu", "项目"),
        ("工作科技", "wenti", "问题"),
        ("工作科技", "jiejue", "解决"),
        ("工作科技", "jisuanji", "计算机"),
        ("工作科技", "chengxuyuan", "程序员"),
        ("工作科技", "daima", "代码"),
        ("工作科技", "ceshi", "测试"),
        ("工作科技", "yunxing", "运行"),
        ("工作科技", "bushu", "部署"),
        ("工作科技", "wenjian", "文件"),
        ("工作科技", "shezhi", "设置"),
        ("工作科技", "gengxin", "更新"),
        ("工作科技", "shengji", "升级"),
        ("工作科技", "anzhuang", "安装"),
        ("工作科技", "xiazai", "下载"),
        ("工作科技", "shangchuan", "上传"),
        ("工作科技", "fuzhi", "复制"),
        ("工作科技", "baocun", "保存"),
        ("工作科技", "shanchu", "删除"),
        ("工作科技", "baocuo", "报错"),
        ("工作科技", "keji", "科技"),
        ("工作科技", "jingji", "经济"),
        ("工作科技", "fazhan", "发展"),
        ("工作科技", "jiaoyu", "教育"),
        ("工作科技", "yinhang", "银行"),
        ("工作科技", "yonghu", "用户"),
        ("工作科技", "mima", "密码"),
        ("工作科技", "zhanghu", "账户"),
        ("工作科技", "youjian", "邮件"),
        // ── 设备/生活 ──
        ("设备生活", "shouji", "手机"),
        ("设备生活", "diannao", "电脑"),
        ("设备生活", "wangluo", "网络"),
        ("设备生活", "jianpan", "键盘"),
        ("设备生活", "pingmu", "屏幕"),
        ("设备生活", "shubiao", "鼠标"),
        ("设备生活", "ditu", "地图"),
        ("设备生活", "yiyuan", "医院"),
        ("设备生活", "xuexiao", "学校"),
        ("设备生活", "huoche", "火车"),
        ("设备生活", "feiji", "飞机"),
        ("设备生活", "ditie", "地铁"),
        ("设备生活", "gongyuan", "公园"),
        ("设备生活", "laoshi", "老师"),
        ("设备生活", "xuesheng", "学生"),
        ("设备生活", "pengyou", "朋友"),
        ("设备生活", "shenghuo", "生活"),
        ("设备生活", "xuexi", "学习"),
        // ── 易混淆音（声母韵母陷阱） ──
        ("易混淆音", "lvxing", "旅行"),
        ("易混淆音", "lvshi", "律师"),
        ("易混淆音", "falv", "法律"),
        ("易混淆音", "guilv", "规律"),
        ("易混淆音", "nuli", "努力"),
        ("易混淆音", "lue", "略"),
        ("易混淆音", "nve", "虐"),
        ("易混淆音", "jilu", "记录"),
        ("易混淆音", "huiyi", "会议"),
        ("易混淆音", "jihua", "计划"),
        // ── 整句转换（Viterbi） ──
        ("整句转换", "nihaoma", "你好吗"),
        ("整句转换", "jintiantianqi", "今天天气"),
        ("整句转换", "womenmingtiankaihui", "我们明天开会"),
        ("整句转换", "zhegexiangmu", "这个项目"),
        ("整句转换", "taihaole", "太好了"),
        ("整句转换", "chifanlema", "吃饭了吗"),
        ("整句转换", "zaoshanghao", "早上好"),
        ("整句转换", "wanshanghao", "晚上好"),
        ("整句转换", "shurufa", "输入法"),
        ("整句转换", "zhongwen", "中文"),
    ];

    let mut by_group: BTreeMap<&str, (usize, usize)> = BTreeMap::new();
    let mut failures: Vec<(&str, &str, &str, String)> = Vec::new();
    let mut total = 0usize;
    let mut pass = 0usize;

    for (group, keys, want) in cases {
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in keys.chars() {
            s.feed(ch);
        }
        let got = s
            .composition()
            .candidates
            .first()
            .map(|c| c.text.clone())
            .unwrap_or_default();
        total += 1;
        let entry = by_group.entry(group).or_insert((0, 0));
        entry.1 += 1;
        if got == *want {
            pass += 1;
            entry.0 += 1;
        } else {
            failures.push((group, keys, want, got));
        }
    }

    // 英文/网址：符号续接 + 原样上屏；中文组合仍拒绝符号（前端走 首选+全角标点）
    {
        let mut ok = true;
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in "example.ai".chars() {
            ok = ok && s.feed(ch);
        }
        ok = ok && s.commit_raw().as_deref() == Some("example.ai");

        let mut t = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in "http://x.com/a_1?k=v".chars() {
            ok = ok && t.feed(ch);
        }
        ok = ok && t.commit_raw().as_deref() == Some("http://x.com/a_1?k=v");

        let mut c = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in "nihao".chars() {
            c.feed(ch);
        }
        ok = ok && !c.feed('.');

        total += 1;
        let entry = by_group.entry("英文/网址").or_insert((0, 0));
        entry.1 += 1;
        if ok {
            pass += 1;
            entry.0 += 1;
        } else {
            failures.push((
                "英文/网址",
                "example.ai 等",
                "符号续接+原样上屏",
                "续接或上屏失败".into(),
            ));
        }
    }

    println!();
    println!("═══ 松萝输入准确率体检 ═══");
    for (group, (p, n)) in &by_group {
        let pct = if *n > 0 { p * 100 / n } else { 0 };
        let bar = "█".repeat(pct / 5) + &"░".repeat(20 - pct / 5);
        println!("  {group:<10} {p:>3}/{n:<3} {pct:>3}%  {bar}");
    }
    println!("  ──────────────────────────────");
    println!(
        "  总计         {pass:>3}/{total:<3} {:>3}%",
        pass * 100 / total
    );
    if failures.is_empty() {
        println!("  ✅ 全部通过");
    } else {
        println!("\n  失败明细（[分组] 按键 → 期望 ≠ 实际）:");
        for (group, keys, want, got) in &failures {
            println!("    [{group}] {keys} → 期望「{want}」实际「{got}」");
        }
    }
    Ok(())
}

/// `xtask plugin new|check`：插件包脚手架与校验（清单由内核 crate 统一把关）。
fn plugin_cmd(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("new") => plugin_new(&args[1..]),
        Some("check") => {
            let Some(dir) = args.get(1) else {
                return Err("check 需要包目录".into());
            };
            match Pack::from_dir(Path::new(dir)) {
                Ok(p) => {
                    println!(
                        "✓ {dir}: {} v{}（{}）入口 {}",
                        p.name,
                        p.version,
                        p.kind.id(),
                        p.entry
                    );
                    if !p.permissions.is_empty() {
                        println!("  权限: {:?}", p.permissions);
                    }
                    Ok(())
                }
                Err(e) => Err(format!("✗ {dir}: {e}")),
            }
        }
        Some(other) => Err(format!("未知 plugin 子命令: {other}")),
        None => Err("plugin 需要子命令（new/check）".into()),
    }
}

fn plugin_new(args: &[String]) -> Result<(), String> {
    let mut kind = String::new();
    let mut id = String::new();
    let mut name = String::new();
    let mut out = String::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--kind" => {
                i += 1;
                kind = args.get(i).ok_or("--kind 缺值")?.clone();
            }
            "--id" => {
                i += 1;
                id = args.get(i).ok_or("--id 缺值")?.clone();
            }
            "--name" => {
                i += 1;
                name = args.get(i).ok_or("--name 缺值")?.clone();
            }
            "-o" | "--output" => {
                i += 1;
                out = args.get(i).ok_or("-o 缺值")?.clone();
            }
            other => return Err(format!("无法识别的参数: {other}")),
        }
        i += 1;
    }
    if kind.is_empty() || id.is_empty() || name.is_empty() {
        return Err("需要 --kind <skin|pet> --id <包id> --name <显示名>".into());
    }
    let entry = match kind.as_str() {
        "skin" => "theme.json",
        "pet" => "pet.json",
        other => {
            return Err(format!(
                "--kind 只支持 skin|pet（dict 用 xtask dict build 生成）: {other}"
            ));
        }
    };
    let dir = if out.is_empty() {
        PathBuf::from(format!("plugins/{id}"))
    } else {
        PathBuf::from(&out).join(&id)
    };
    if dir.exists() {
        return Err(format!("目录已存在: {}", dir.display()));
    }
    std::fs::create_dir_all(&dir).map_err(|e| format!("创建目录失败: {e}"))?;

    let manifest = format!(
        r#"{{
  "id": "{id}",
  "name": "{name}",
  "version": "0.1.0",
  "kind": "{kind}",
  "authors": ["你的名字"],
  "description": "一句话说明这个包",
  "license": "CC0-1.0",
  "permissions": []
}}
"#
    );
    std::fs::write(dir.join("plugin.json"), &manifest).map_err(|e| format!("写清单失败: {e}"))?;

    match kind.as_str() {
        "skin" => std::fs::write(
            dir.join(entry),
            // 与 platforms/macos/Sources/Theme.swift 的 CandidateTheme 字段一一对应
            r##"{
  "light": {
    "surface": "#FFFFFFE6",
    "text": "#222222",
    "comment": "#888888",
    "accent": "#337BFF",
    "radius": 18,
    "font_size": 17
  },
  "dark": {
    "surface": "#3A3A3CD9",
    "text": "#F2F2F2",
    "comment": "#9A9A9A",
    "accent": "#5A9BFF",
    "radius": 18,
    "font_size": 17
  }
}
"##,
        ),
        _ => std::fs::write(
            dir.join(entry),
            // 与 platforms/macos/Sources/PetWindow.swift 的 PetPack 字段一一对应；
            // states 里至少要有 idle 指向包内的一张图片
            r#"{
  "size": 96,
  "states": {
    "idle": "idle.png",
    "composing": "composing.png",
    "commit": "commit.png"
  },
  "follow_cursor": true,
  "typing_bounce": true,
  "commit_particles": true
}
"#,
        ),
    }
    .map_err(|e| format!("写入口文件失败: {e}"))?;

    // 用内核校验回读，确保骨架天生合规
    let pack = Pack::from_dir(&dir).map_err(|e| format!("生成的包未通过内核校验: {e}"))?;
    println!(
        "已生成 {}（{} v{}）",
        dir.display(),
        pack.name,
        pack.version
    );
    println!(
        "下一步：编辑 {} 与图片/颜色数据，然后用 `xtask plugin check {}` 复验",
        entry,
        dir.display()
    );
    Ok(())
}

fn dict_cmd(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("build") => {
            let no_packs = args.iter().any(|a| a == "--no-packs");
            let rest: Vec<String> = args[1..]
                .iter()
                .filter(|a| *a != "--no-packs")
                .cloned()
                .collect();
            let (input, output, with_base) = parse_io(&rest)?;
            let src = read(&input)?;
            let (mut dict, report) = parse_tsv(&src);
            print_report("TSV", &input, &report);
            if !no_packs {
                merge_default_packs(&mut dict, Path::new(&input))?;
            }
            if with_base {
                let base = Dictionary::embedded();
                dict.merge(&base);
                println!("已合并内置基础词典：+{} 词条", base.entry_count());
            }
            write_ifd(&dict, &output)
        }
        Some("import-rime") => {
            let (input, output, with_base) = parse_io(&args[1..])?;
            let src = read(&input)?;
            let (mut dict, report) = parse_rime_dict(&src);
            print_report("Rime", &input, &report);
            if with_base {
                let base = Dictionary::embedded();
                dict.merge(&base);
                println!("已合并内置基础词典：+{} 词条", base.entry_count());
            }
            write_ifd(&dict, &output)
        }
        Some("import-rime-multi") => import_rime_multi(&args[1..]),
        Some("stats") => {
            let Some(path) = args.get(1) else {
                return Err("stats 需要文件路径".into());
            };
            let bytes = std::fs::read(path).map_err(|e| format!("读取 {path} 失败: {e}"))?;
            if bytes.starts_with(b"IFD1") {
                let dict =
                    Dictionary::from_bytes(&bytes).map_err(|e| format!("解析 {path} 失败: {e}"))?;
                println!("{path}: IFD1 词典");
                println!("  key 数: {}", dict.key_count());
                println!("  词条数: {}", dict.entry_count());
                println!("  文件大小: {} 字节", bytes.len());
            } else {
                let src = String::from_utf8(bytes).map_err(|_| "不是 UTF-8 文本".to_string())?;
                let (dict, report) = parse_tsv(&src);
                print_report("TSV", path, &report);
                println!("  key 数: {}", dict.key_count());
                println!("  词条数: {}", dict.entry_count());
            }
            Ok(())
        }
        Some(other) => Err(format!("未知 dict 子命令: {other}")),
        None => Err("dict 需要子命令（build/import-rime/import-rime-multi/stats）".into()),
    }
}

fn import_rime_multi(args: &[String]) -> Result<(), String> {
    let mut inputs: Vec<(String, f64)> = Vec::new();
    let mut output = None;
    let mut tsv = None;
    let mut max_entries = 0usize;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-o" | "--output" => {
                i += 1;
                output = Some(args.get(i).ok_or("--output 需要一个路径")?.clone());
            }
            "--tsv" => {
                i += 1;
                tsv = Some(args.get(i).ok_or("--tsv 需要一个路径")?.clone());
            }
            "--max-entries" => {
                i += 1;
                max_entries = args
                    .get(i)
                    .and_then(|v| v.parse().ok())
                    .ok_or("--max-entries 需要一个整数")?;
            }
            other => {
                let (path, scale) = match other.rsplit_once(':') {
                    Some((p, s)) => match s.parse::<f64>() {
                        Ok(v) => (p.to_string(), v),
                        Err(_) => (other.to_string(), 1.0),
                    },
                    None => (other.to_string(), 1.0),
                };
                inputs.push((path, scale));
            }
        }
        i += 1;
    }
    let output = output.ok_or("需要 -o 输出文件")?;
    if inputs.is_empty() {
        return Err("需要至少一个 Rime 词库文件".into());
    }
    let mut sources: Vec<(String, String, f64)> = Vec::with_capacity(inputs.len());
    for (path, scale) in &inputs {
        sources.push((path.clone(), read(path)?, *scale));
    }
    let (mut dict, report) = parse_rime_dicts(&sources);
    print_report("Rime 合并", &format!("{} 个来源", sources.len()), &report);
    for (path, scale) in &inputs {
        println!("  - {path} (×{scale})");
    }
    if max_entries > 0 {
        let (singles, multi) = dict.prune(max_entries);
        println!("剪枝: 保留单音节 {singles} / 多音节 {multi}");
    }
    write_ifd(&dict, &output)?;
    if let Some(path) = tsv {
        std::fs::write(&path, dict.to_tsv()).map_err(|e| format!("写入 {path} 失败: {e}"))?;
        println!("已写出 {path}: {} 词条", dict.entry_count());
    }
    Ok(())
}

/// `xtask lm prune <in.lm> -o <out.lm> [--min-score S] [--max-entries N]`：
/// 把桌面整句搭配模型缩到移动端预算（按分数阈值或保留最高分的 N 条）。
fn lm_prune(args: &[String]) -> Result<(), String> {
    let mut input: Option<String> = None;
    let mut output: Option<String> = None;
    let mut min_score: f32 = 0.0;
    let mut max_entries: Option<usize> = None;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-o" => output = Some(it.next().ok_or("-o 缺值")?.clone()),
            "--min-score" => {
                min_score = it.next().ok_or("--min-score 缺值")?.parse().map_err(|_| "--min-score 不是数字")?
            }
            "--max-entries" => {
                max_entries = Some(
                    it.next().ok_or("--max-entries 缺值")?.parse().map_err(|_| "--max-entries 不是数字")?,
                )
            }
            // 下面三项在过滤阶段单独处理，这里只消费参数值。
            "--len2" | "--len3" | "--len4" => {
                it.next().ok_or(format!("{arg} 缺值"))?;
            }
            other if !other.starts_with('-') => input = Some(other.to_string()),
            other => return Err(format!("未知参数 {other}")),
        }
    }
    let input = input.ok_or("需要输入 .lm 路径")?;
    let output = output.ok_or("需要 -o 输出路径")?;
    let bytes = std::fs::read(&input).map_err(|e| format!("读取 {input}: {e}"))?;
    let lm = liana_dict::lm::Collocations::from_bytes(&bytes)
        .map_err(|e| format!("解析 {input}: {e:?}"))?;
    let total = lm.len();
    let mut entries = lm.entries();
    let mut by_len = [0usize; 8];
    for (text, _) in &entries {
        by_len[text.chars().count().min(7)] += 1;
    }
    println!("原模型 {} 条，按字数: {:?}", total, &by_len[2..=4]);
    entries.retain(|(_, value)| *value >= min_score);
    if let Some(max) = max_entries {
        if entries.len() > max {
            entries.sort_by(|a, b| b.1.total_cmp(&a.1));
            entries.truncate(max);
        }
    }
    // --lenN all|COUNT：按片段字数分别保留（2 字通常是交界证据的主体）。
    for (flag, len) in [("--len2", 2usize), ("--len3", 3), ("--len4", 4)] {
        if let Some(pos) = args.iter().position(|a| a == flag) {
            let raw = args.get(pos + 1).ok_or(format!("{flag} 缺值"))?;
            let keep_all = raw == "all";
            let cap: usize = if keep_all { usize::MAX } else { raw.parse().map_err(|_| format!("{flag} 不是数字"))? };
            let mut same: Vec<(String, f32)> = entries.iter().filter(|(t, _)| t.chars().count() == len).cloned().collect();
            if same.len() > cap {
                same.sort_by(|a, b| b.1.total_cmp(&a.1));
                same.truncate(cap);
            }
            let keep: std::collections::HashSet<(String, u32)> =
                same.iter().map(|(t, v)| (t.clone(), v.to_bits())).collect();
            entries.retain(|(t, v)| t.chars().count() != len || keep.contains(&(t.clone(), v.to_bits())));
        }
    }
    let pruned = liana_dict::lm::Collocations::build(entries);
    let out = pruned.to_bytes();
    std::fs::write(&output, &out).map_err(|e| format!("写入 {output}: {e}"))?;
    println!(
        "{} -> {}: {} -> {} 条，{:.1} MB -> {:.1} MB",
        input,
        output,
        total,
        pruned.len(),
        bytes.len() as f64 / 1e6,
        out.len() as f64 / 1e6
    );
    Ok(())
}

/// `xtask lm stats <.gram> [词…]`：统计语法模型里的搭配（按字数、按分数段），并查几个搭配自检。
fn lm_cmd(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("stats") => {
            let path = args.get(1).ok_or("需要 .gram 路径")?;
            let g = gram::GramFile::open(path)?;
            println!("双数组单元: {}", g.unit_count());
            for probe in &args[2..] {
                let v = g.lookup(&gram::encode(probe));
                println!("  {probe}: {:?}", v.map(|v| v as f64 / 10000.0));
            }
            let t = std::time::Instant::now();
            let mut by_len = [0usize; 10];
            let mut by_score = [0usize; 30];
            let mut non_han = 0usize;
            let is_han = |c: &char| ('\u{3400}'..='\u{9fff}').contains(c);
            g.for_each(&|_| true, &mut |chars, v| {
                if !chars.iter().all(is_han) {
                    non_han += 1;
                    return;
                }
                by_len[chars.len().min(9)] += 1;
                by_score[((v / 10000) as usize).min(29)] += 1;
            });
            println!("遍历用时 {:.1}s，非汉字键 {non_han}", t.elapsed().as_secs_f64());
            for (len, n) in by_len.iter().enumerate().filter(|(_, n)| **n > 0) {
                println!("  {len} 字: {n}");
            }
            let mut cum = 0usize;
            for (s, n) in by_score.iter().enumerate().rev().filter(|(_, n)| **n > 0) {
                cum += n;
                println!("  ln 频次 ≥ {s:>2}: 累计 {cum}");
            }
            Ok(())
        }
        Some("sample") => {
            // 每个（字数, 分数段）抽前几条看看
            let path = args.get(1).ok_or("需要 .gram 路径")?;
            let g = gram::GramFile::open(path)?;
            let mut seen: std::collections::BTreeMap<(usize, u32), Vec<String>> = Default::default();
            let mut n = 0u64;
            g.for_each(&|_| true, &mut |chars, v| {
                n += 1;
                if n % 997 != 0 {
                    return;
                }
                let e = seen.entry((chars.len(), v / 10000)).or_default();
                if e.len() < 6 {
                    e.push(format!("{}={:.2}", chars.iter().collect::<String>(), v as f64 / 10000.0));
                }
            });
            for ((len, s), list) in seen {
                println!("{len}字 {s:>2}: {}", list.join(" "));
            }
            Ok(())
        }
        Some("build") => lm_build(&args[1..]),
        Some("from-text") => {
            // 自建搭配模型：`lm from-text 语料/*.txt -o base.lm [--calibrate 万象.gram] …`
            let mut inputs = Vec::new();
            let (mut out, mut top_chars, mut min_count) = (None, 10000usize, 20u32);
            let (mut max2, mut max3, mut max4) = (2_000_000usize, 24_000_000usize, 32_000_000usize);
            let (mut prune_at, mut calibrate, mut score_scale) =
                (250_000_000usize, None::<String>, 0.6f64);
            let mut i = 1;
            while i < args.len() {
                let next = || args.get(i + 1).cloned().ok_or(format!("{} 缺值", args[i]));
                // 带值参数必须步进 2：否则参数值会被当成输入文件
                //（表现为「读不到 /tmp/base-wiki.lm」——-o 的输出路径被当输入打开）
                match args[i].as_str() {
                    "-o" => {
                        out = Some(next()?);
                        i += 2;
                    }
                    "--top-chars" => {
                        top_chars = next()?.parse().map_err(|_| "--top-chars 要整数")?;
                        i += 2;
                    }
                    "--min-count" => {
                        min_count = next()?.parse().map_err(|_| "--min-count 要整数")?;
                        i += 2;
                    }
                    "--max-2gram" => {
                        max2 = next()?.parse().map_err(|_| "--max-2gram 要整数")?;
                        i += 2;
                    }
                    "--max-3gram" => {
                        max3 = next()?.parse().map_err(|_| "--max-3gram 要整数")?;
                        i += 2;
                    }
                    "--max-4gram" => {
                        max4 = next()?.parse().map_err(|_| "--max-4gram 要整数")?;
                        i += 2;
                    }
                    "--prune-at" => {
                        prune_at = next()?.parse().map_err(|_| "--prune-at 要整数")?;
                        i += 2;
                    }
                    "--calibrate" => {
                        calibrate = Some(next()?);
                        i += 2;
                    }
                    "--score-scale" => {
                        score_scale = next()?.parse().map_err(|_| "--score-scale 要数字")?;
                        i += 2;
                    }
                    other => {
                        inputs.push(PathBuf::from(other));
                        i += 1;
                    }
                }
            }
            // 目录输入展开为其中的 .txt（维基抽取与字幕解包都落成纯文本）
            let mut files = Vec::new();
            for p in &inputs {
                if p.is_dir() {
                    let mut kids: Vec<PathBuf> = std::fs::read_dir(p)
                        .map_err(|e| format!("读目录 {p:?}: {e}"))?
                        .filter_map(|e| e.ok().map(|e| e.path()))
                        .filter(|p| p.extension().is_some_and(|x| x == "txt"))
                        .collect();
                    kids.sort();
                    files.extend(kids);
                } else {
                    files.push(p.clone());
                }
            }
            lm_from_text::run(lm_from_text::FromTextOptions {
                inputs: files,
                out: out.ok_or("需要 -o 输出路径")?,
                top_chars,
                max_per_len: [0, 0, max2, max3, max4],
                min_count,
                prune_at,
                calibrate,
                score_scale,
            })
        }
        Some("wiki-text") => lm_from_text::wiki_text(&args[1..]),
        Some("merge-fill") => lm_from_text::merge_fill(&args[1..]),
        Some("prune") => lm_prune(&args[1..]),
        Some("get") => {
            let path = args.get(1).ok_or("需要 .lm 路径")?;
            let bytes = std::fs::read(path).map_err(|e| format!("读取 {path}: {e}"))?;
            let lm = liana_dict::lm::Collocations::from_bytes(&bytes)
                .map_err(|e| format!("解析 {path}: {e:?}"))?;
            for probe in &args[2..] {
                let chars: Vec<char> = probe.chars().collect();
                println!("{probe}: {:?}", lm.get(&chars));
            }
            Ok(())
        }
        _ => Err("用法: xtask lm stats|sample <.gram> [搭配…]\n      xtask lm build <.gram> -o <base.lm> [--max-len 3] [--min-value 0] [--top-chars 6000]\n      xtask lm wiki-text <dump.xml> -o <out.txt> [--min-page N]（维基 dump 抽正文）\n      xtask lm from-text <语料.txt|目录> -o <base.lm> [--calibrate <万象.gram>] [--top-chars N]\n                          [--max-2gram N] [--max-3gram N] [--max-4gram N] [--min-count N]\n      xtask lm prune <in.lm> -o <out.lm> [--min-score S] [--max-entries N]".into()),
    }
}

/// `xtask lm build`：从 octagram 语法模型抽出常用字组成的 2～max-len 字搭配，写成 LMC1。
fn lm_build(args: &[String]) -> Result<(), String> {
    use std::collections::{HashMap, HashSet};

    let mut gram_path = None;
    let mut out = None;
    let (mut max_len, mut min_value, mut top_chars) = (3usize, 0.0f64, 6000usize);
    // 4 字搭配只保留这个分数区间（体积主要在 4 字上）
    let (mut lo4, mut hi4) = (0.0f64, 99.0f64);
    // 3 字搭配的最低分
    let mut min3 = 0.0f64;
    // 4 字搭配要比同一交界处必然会查到的子片段（中间 2 字、前 3 字、后 3 字）高出这么多才收：
    // 交界取最高分，不比子片段高的 4 字搭配永远不会改变结果
    let mut delta4: Option<f64> = None;
    let mut i = 0;
    while i < args.len() {
        let next = || args.get(i + 1).cloned().ok_or(format!("{} 缺值", args[i]));
        match args[i].as_str() {
            "-o" => out = Some(next()?),
            "--max-len" => max_len = next()?.parse().map_err(|_| "--max-len 要整数")?,
            "--min-value" => min_value = next()?.parse().map_err(|_| "--min-value 要数字")?,
            "--top-chars" => top_chars = next()?.parse().map_err(|_| "--top-chars 要整数")?,
            "--delta4" => delta4 = Some(next()?.parse().map_err(|_| "--delta4 要数字")?),
            "--min3" => min3 = next()?.parse().map_err(|_| "--min3 要数字")?,
            "--band4" => {
                let v = next()?;
                let (a, b) = v.split_once(',').ok_or("--band4 格式: 下限,上限")?;
                lo4 = a.parse().map_err(|_| "--band4 下限要数字")?;
                hi4 = b.parse().map_err(|_| "--band4 上限要数字")?;
            }
            other if gram_path.is_none() => {
                gram_path = Some(other.to_string());
                i += 1;
                continue;
            }
            other => return Err(format!("未知参数: {other}")),
        }
        i += 2;
    }
    let gram_path = gram_path.ok_or("需要 .gram 路径")?;
    let out = out.ok_or("需要 -o 输出路径")?;
    let max_len = max_len.clamp(2, liana_dict::lm::MAX_KEY_CHARS);

    // 字表：基础词库里单字条目按词频取前 top_chars 个（覆盖日常用字，去掉生僻字以控制体积）
    // 按 xtask 所在位置找仓库根目录：构建脚本可能在别的目录调用
    let base_tsv = Path::new(env!("CARGO_MANIFEST_DIR")).join("../crates/dict/data/base-large.tsv");
    let tsv = read(&base_tsv.to_string_lossy())?;
    let mut char_freq: HashMap<char, u64> = HashMap::new();
    for line in tsv.lines() {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 3 {
            continue;
        }
        let mut cs = f[0].chars();
        if let (Some(c), None) = (cs.next(), cs.next()) {
            let fr: u64 = f[2].trim().parse().unwrap_or(0);
            *char_freq.entry(c).or_default() += fr;
        }
    }
    let mut ranked: Vec<(char, u64)> = char_freq.into_iter().collect();
    ranked.sort_by_key(|p| std::cmp::Reverse(p.1));
    let charset: HashSet<char> = ranked.iter().take(top_chars).map(|p| p.0).collect();

    let g = gram::GramFile::open(&gram_path)?;
    let t = std::time::Instant::now();
    let mut entries: Vec<(String, f32)> = Vec::new();
    let threshold = (min_value * 10000.0) as u32;
    // 先收 2～3 字（做 4 字的冗余判断用）
    let mut short: HashMap<Vec<char>, f32> = HashMap::new();
    if delta4.is_some() {
        g.for_each(
            &|prefix| prefix.len() <= 3 && prefix.iter().all(|c| charset.contains(c)),
            &mut |chars, v| {
                if chars.len() >= 2 {
                    short.insert(chars.to_vec(), v as f32 / 10000.0);
                }
            },
        );
    }
    let (mut dropped4, mut kept4) = (0usize, 0usize);
    g.for_each(
        &|prefix| prefix.len() <= max_len && prefix.iter().all(|c| charset.contains(c)),
        &mut |chars, v| {
            if let (Some(delta), 4) = (delta4, chars.len()) {
                let sub = [&chars[1..3], &chars[0..3], &chars[1..4]]
                    .iter()
                    .filter_map(|k| short.get(*k).copied())
                    .fold(f32::NEG_INFINITY, f32::max);
                if (v as f32 / 10000.0) <= sub + delta as f32 {
                    dropped4 += 1;
                    return;
                }
                kept4 += 1;
            }
            let score = v as f64 / 10000.0;
            if chars.len() == 4 && !(lo4..hi4).contains(&score) {
                return;
            }
            if chars.len() == 3 && score < min3 {
                return;
            }
            if chars.len() >= 2 && v >= threshold {
                entries.push((chars.iter().collect(), v as f32 / 10000.0));
            }
        },
    );
    if delta4.is_some() {
        println!("4 字冗余剪枝：保留 {kept4}，剪掉 {dropped4}");
    }
    let lm = liana_dict::lm::Collocations::build(entries);
    let bytes = lm.to_bytes();
    std::fs::write(&out, &bytes).map_err(|e| format!("写入 {out} 失败: {e}"))?;
    println!(
        "已写出 {out}: {} 条（≤{max_len} 字，分 ≥ {min_value}，常用字 {top_chars}），{:.1} MB，用时 {:.1}s",
        lm.len(),
        bytes.len() as f64 / 1e6,
        t.elapsed().as_secs_f64()
    );
    Ok(())
}

/// `xtask learn-eval`：本机学习曲线——同一个词被选 1/2/3 次后，
/// 同一个按键串的首选是否稳定变成它。用来验证「一次纠正就记住」。
fn learn_eval_cmd(args: &[String]) -> Result<(), String> {
    use std::collections::BTreeMap;
    use std::sync::Arc;

    use liana_core::Mode;
    use liana_engine::Session;

    let mut dict_path = "crates/dict/data/base-large.tsv".to_string();
    let mut lm_path: Option<String> = None;
    let mut per_bucket = 18usize;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--dict" => dict_path = args.get(i + 1).ok_or("--dict 缺值")?.clone(),
            "--lm" => lm_path = Some(args.get(i + 1).ok_or("--lm 缺值")?.clone()),
            "--per-bucket" => {
                per_bucket = args.get(i + 1).ok_or("--per-bucket 缺值")?.parse().map_err(|_| "--per-bucket 需要数字")?
            }
            other => return Err(format!("未知参数: {other}")),
        }
        i += 2;
    }
    let mut dict = if dict_path.ends_with(".ifd") {
        let bytes = std::fs::read(&dict_path).map_err(|e| format!("读不到 {dict_path}: {e}"))?;
        Dictionary::from_bytes(&bytes).map_err(|e| format!("{dict_path}: {e}"))?
    } else {
        let tsv = std::fs::read_to_string(&dict_path)
            .map_err(|e| format!("读不到 {dict_path}: {e}（请在仓库根目录运行）"))?;
        let mut d = parse_tsv(&tsv).0;
        merge_default_packs(&mut d, Path::new(&dict_path))?;
        d
    };
    if let Some(path) = &lm_path {
        attach_lm(&mut dict, path)?;
    }
    let dict = Arc::new(dict);

    // 分级用例自动生成（精准度专项 P1）：同键多词里，目标词非首选但在候选
    // 可达范围内，按「首选与目标的词频差（ln 尺度）」分 1/2/3 三桶——
    // 个人加分的曲线设计目标就是：差 1~2 分选 1 次翻、2~3 分选 2 次翻、
    // 3~4 分选 3 次翻。确定性取样（按键名排序），跑分可对比。
    let tsv = dict.to_tsv();
    let mut by_key: BTreeMap<String, Vec<(String, u32)>> = BTreeMap::new();
    for line in tsv.lines() {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 3 || !f[1].contains(' ') {
            continue; // 只要多字词（含空格分隔音节）
        }
        let Ok(fr) = f[2].parse::<u32>() else { continue };
        by_key.entry(f[1].to_string()).or_default().push((f[0].to_string(), fr));
    }
    let mut buckets: BTreeMap<u32, Vec<(String, String, u32)>> = BTreeMap::new();
    let mut seen_targets: std::collections::HashSet<String> = std::collections::HashSet::new();
    for (key, mut entries) in by_key {
        if entries.len() < 2 {
            continue;
        }
        entries.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        let (top_word, top_freq) = &entries[0];
        if *top_freq < 2000 {
            continue; // 首选太冷门的键没有代表性
        }
        let ln_top = (*top_freq as f64).ln();
        for (word, freq) in entries.iter().skip(1) {
            if freq < &500 || seen_targets.contains(word) {
                continue;
            }
            let gap = ln_top - (*freq as f64).ln();
            if !(1.0..4.0).contains(&gap) {
                continue;
            }
            let bucket = gap as u32; // 1 / 2 / 3
            buckets.entry(bucket).or_default().push((key.clone(), word.clone(), *freq));
            seen_targets.insert(word.clone());
            break; // 每键只取一个对手，避免同键刷屏
        }
    }
    let mut cases: Vec<(String, String)> = Vec::new();
    let mut bucket_of: BTreeMap<String, u32> = BTreeMap::new();
    for (bucket, mut list) in buckets {
        list.sort_by(|a, b| a.0.cmp(&b.0).then(b.2.cmp(&a.2)));
        for (key, word, _) in list.into_iter().take(per_bucket) {
            bucket_of.insert(word.clone(), bucket);
            cases.push((key, word));
        }
    }
    const N_BUCKETS: usize = 3;
    let mut after = [[0usize; 3]; N_BUCKETS];
    let mut totals = [0usize; N_BUCKETS];
    let mut unavailable = 0usize;
    let mut trivial = 0usize;
    println!("分级用例 {} 组（词频差 1~2 / 2~3 / 3~4 分桶）", cases.len());
    for (keys, target) in &cases {
        let bucket = (bucket_of[target].checked_sub(1).unwrap_or(0) as usize).min(N_BUCKETS - 1);
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        s.set_evolution_context(Some("dev.xtask.learn"), 10, true, 1_000);
        // 预检：目标必须在候选里；若已是首选（简拼先验/搭配翻上来了）则跳过
        for ch in keys.chars() {
            s.feed(ch);
        }
        let pos = s.composition().candidates.iter().position(|c| c.text == *target);
        let Some(start_idx) = pos else {
            unavailable += 1;
            s.clear();
            continue;
        };
        if start_idx == 0 {
            trivial += 1;
            s.clear();
            continue;
        }
        totals[bucket] += 1;
        s.clear(); // 预检的组合态清掉，轮次从干净缓冲开始
        let mut line = format!("  [差{bucket}] {keys:<16} → {target}");
        for round in 0..3 {
            for ch in keys.chars() {
                s.feed(ch);
            }
            let Some(idx) = s.composition().candidates.iter().position(|c| c.text == *target)
            else {
                line.push_str("  (候选丢了)");
                break;
            };
            s.select(idx);
            s.reset_context();
            for ch in keys.chars() {
                s.feed(ch);
            }
            let top = s
                .composition()
                .candidates
                .first()
                .map(|c| c.text.clone())
                .unwrap_or_default();
            if top == *target {
                after[bucket][round] += 1;
                line.push_str("  ✓");
            } else {
                line.push_str("  ✗");
            }
            s.clear();
        }
        println!("{line}");
    }
    let sum = |round: usize| -> usize { (0..N_BUCKETS).map(|b| after[b][round]).sum() };
    let total: usize = totals.iter().sum();
    println!("  ──────────────────────────────");
    for b in 0..N_BUCKETS {
        if totals[b] == 0 {
            continue;
        }
        println!(
            "  词频差 {}~{} 分（{} 例）：选1次 {:>2}/{}  选2次 {:>2}/{}  选3次 {:>2}/{}",
            b + 1,
            b + 2,
            totals[b],
            after[b][0],
            totals[b],
            after[b][1],
            totals[b],
            after[b][2],
            totals[b],
        );
    }
    println!(
        "  全部（{} 例）：选1次 {}/{}（{:.0}%）  选2次 {}/{}（{:.0}%）  选3次 {}/{}（{:.0}%）",
        total,
        sum(0),
        total,
        sum(0) as f64 / total.max(1) as f64 * 100.0,
        sum(1),
        total,
        sum(1) as f64 / total.max(1) as f64 * 100.0,
        sum(2),
        total,
        sum(2) as f64 / total.max(1) as f64 * 100.0,
    );
    if unavailable > 0 || trivial > 0 {
        println!("  （候选里没有 {unavailable} 例；本就首选 {trivial} 例，不计入）");
    }
    Ok(())
}

/// 整句解码的字母上限（与内核 `MAX_INPUT_CHARS` 对齐）。
const CORPUS_MAX_LETTERS: usize = 64;
/// 分段口径每次喂入的字母数（留出已打未选的尾巴余量）。
const CORPUS_CHUNK_LETTERS: usize = 60;

/// `xtask eval-corpus`：固定语料整句评测（精准度专项 P0，对齐社区口径）。
///
/// 语料文件在 `xtask/data/corpus/`：
///   2 列 `全拼<TAB>句子`（Sime cases 格式，Apache-2.0 引入）；
///   3 列 `类别<TAB>全拼<TAB>句子`（自建种子集）。
///
/// 指标（对齐白霜/水杉协议）：
///   句准确率 = 首选与句子完全一致的比率；Top-3 = 句子出现在前三候选；
///   字准确率 = 1 − 总编辑距离 / 总字数（全语料按字数加权）。
/// 每句独立会话（隔离个人数据、不跨句学习）。全拼 ≤64 字母走整句口径；
/// 更长的句子单独走「喂 60 字母→选首选→续打」的分段口径，不与整句混算。
fn eval_corpus_cmd(args: &[String]) -> Result<(), String> {
    use std::sync::Arc;
    use liana_core::Mode;
    use liana_engine::Session;

    let mut corpus_dir = PathBuf::from("xtask/data/corpus");
    let mut dict_path = "crates/dict/data/base-large.tsv".to_string();
    let mut lm_path: Option<String> = None;
    let mut no_lm = false;
    let mut filter: Option<String> = None;
    let mut limit: usize = usize::MAX;
    let mut dump_path: Option<String> = None;
    let mut show = 10usize;
    let mut lang = "pinyin".to_string();
    let mut rerank_path: Option<String> = None;
    let mut no_rerank = false;
    let mut i = 0;
    while i < args.len() {
        let mut step = 2usize;
        match args[i].as_str() {
            "--corpus-dir" => corpus_dir = PathBuf::from(args.get(i + 1).ok_or("--corpus-dir 缺值")?),
            "--dict" => dict_path = args.get(i + 1).ok_or("--dict 缺值")?.clone(),
            "--lm" => lm_path = Some(args.get(i + 1).ok_or("--lm 缺值")?.clone()),
            "--no-lm" => {
                no_lm = true;
                step = 1;
            }
            "--set" => filter = Some(args.get(i + 1).ok_or("--set 缺值")?.clone()),
            "--limit" => limit = args.get(i + 1).ok_or("--limit 缺值")?.parse().map_err(|_| "--limit 需要数字")?,
            "--dump" => dump_path = Some(args.get(i + 1).ok_or("--dump 缺值")?.clone()),
            "--show" => show = args.get(i + 1).ok_or("--show 缺值")?.parse().map_err(|_| "--show 需要数字")?,
            "--lang" => lang = args.get(i + 1).ok_or("--lang 缺值")?.clone(),
            "--rerank" => rerank_path = Some(args.get(i + 1).ok_or("--rerank 缺值")?.clone()),
            "--no-rerank" => {
                no_rerank = true;
                step = 1;
            }
            other => return Err(format!("未知参数: {other}")),
        }
        i += step;
    }
    // 神经重排模型（精准度专项 P1）：给了 --rerank 就逐会话挂载；未给路径时
    // 依次找环境变量/生产目录的 sentence-model.safetensors。
    #[cfg(feature = "rerank")]
    let rerank_model: Option<std::sync::Arc<liana_engine::SentenceModelHandle>> = if no_rerank {
        None
    } else {
        use liana_engine::SentenceModelHandle;
        let candidates: Vec<String> = match &rerank_path {
            Some(p) => vec![p.clone()],
            None => {
                let mut v = Vec::new();
                if let Ok(p) = std::env::var("LIANA_RERANK_MODEL") {
                    v.push(p);
                }
                if let Ok(home) = std::env::var("HOME") {
                    v.push(format!("{home}/Library/Application Support/Liana/models/rerank/sentence-model.safetensors"));
                }
                v
            }
        };
        match candidates.iter().find_map(|p| {
            let bytes = std::fs::read(p).ok()?;
            SentenceModelHandle::load(&bytes)
                .ok()
                .map(|m| (p.clone(), std::sync::Arc::new(m)))
        }) {
            Some((p, m)) => {
                println!("神经重排 {p}");
                Some(m)
            }
            None => {
                if rerank_path.is_some() {
                    return Err(format!("重排模型加载失败: {:?}", rerank_path));
                }
                println!("神经重排：未配置模型（--rerank <safetensors> 可开启）");
                None
            }
        }
    };
    #[cfg(not(feature = "rerank"))]
    let rerank_model: Option<()> = {
        if rerank_path.is_some() {
            return Err("本 xtask 构建未启用 rerank 特性".to_string());
        }
        None
    };

    // 语言清单来自内核注册表：加一门语言不必再改这里。
    if lang != "mix"
        && !liana_engine::builtin_languages()
            .iter()
            .any(|(id, _, _)| *id == lang)
    {
        let ids: Vec<&str> = liana_engine::builtin_languages()
            .iter()
            .map(|(id, _, _)| *id)
            .collect();
        return Err(format!("未知语言 {lang}；可用：{}", ids.join(", ")));
    }

    // 词典与搭配模型（同 accuracy --hard 的加载方式；未指定 --lm 时回落生产 base.lm）
    let mut dict = if dict_path.ends_with(".ifd") {
        let bytes = std::fs::read(&dict_path).map_err(|e| format!("读不到 {dict_path}: {e}"))?;
        Dictionary::from_bytes(&bytes).map_err(|e| format!("{dict_path}: {e}"))?
    } else {
        let tsv = std::fs::read_to_string(&dict_path)
            .map_err(|e| format!("读不到 {dict_path}: {e}（请在仓库根目录运行）"))?;
        let mut d = parse_tsv(&tsv).0;
        merge_default_packs(&mut d, Path::new(&dict_path))?;
        d
    };
    let mut lm_used = "无".to_string();
    match lm_path {
        Some(p) => {
            attach_lm(&mut dict, &p)?;
            lm_used = p;
        }
        None if !no_lm => {
            let p = format!(
                "{}/Library/Application Support/Liana/base.lm",
                std::env::var("HOME").unwrap_or_default()
            );
            if Path::new(&p).exists() {
                attach_lm(&mut dict, &p)?;
                lm_used = format!("{p}（生产）");
            }
        }
        // --no-lm：显式不带搭配模型。没有这个开关就做不出干净的 A/B——
        // 不给 --lm 时会自动回落到生产位 base.lm，「对照组」其实带着模型，
        // 测出来的差值全是假的（移动端 LM 分档对比曾因此得出错误结论）。
        None => {}
    }
    let dict = Arc::new(dict);
    println!(
        "词典 {}（{} 条）· 搭配模型 {lm_used}",
        dict_path,
        dict.entry_count()
    );

    // 收集语料文件（按文件名排序，--set 按文件名子串过滤）
    let mut paths: Vec<PathBuf> = std::fs::read_dir(&corpus_dir)
        .map_err(|e| format!("读不到语料目录 {}: {e}", corpus_dir.display()))?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| matches!(p.extension().and_then(|x| x.to_str()), Some("txt") | Some("tsv")))
        .collect();
    paths.sort();
    // 语料按语言隔离：ja 只跑日文语料，其它语言跳过日文文件（否则 kana 会被
    // ASCII 过滤成空串，白白计入 skipped）。
    if lang == "mix" {
        paths.retain(|p| p.file_name().and_then(|x| x.to_str()).is_some_and(|n| n.contains("mix")));
    } else if lang == "ja" {
        paths.retain(|p| {
            p.file_name()
                .and_then(|x| x.to_str())
                .is_some_and(|n| n.contains("ja") && !n.contains("words"))
        });
    } else {
        paths.retain(|p| {
            p.file_name().and_then(|x| x.to_str()).is_some_and(|n| {
                !n.contains("-ja") && !n.contains("mix")
            })
        });
    }
    if let Some(f) = &filter {
        paths.retain(|p| p.file_name().and_then(|x| x.to_str()).is_some_and(|n| n.contains(f)));
    }
    if paths.is_empty() {
        return Err(format!("{} 下没有语料文件", corpus_dir.display()));
    }

    let mut key_micros: Vec<u32> = Vec::new();

    #[derive(Default)]
    struct Metrics {
        n: usize,
        whole_n: usize,
        top1: usize,
        top3: usize,
        chars: usize,
        dist: usize,
        long_n: usize,
        long_top1: usize,
        long_chars: usize,
        long_dist: usize,
        skipped: usize,
    }
    let mut dump = String::from("set\tidx\t口径\t全拼\t期望\t实际\t句命中\tTop3\n");
    let mut grand = Metrics::default();

    println!("\n═══ 松萝固定语料整句评测 ══");
    println!("  语言 {lang}");
    println!("  语料集               N    整句Top-1   Top-3     字准确率    长句连打Top-1");

    for path in &paths {
        let set = path
            .file_stem()
            .and_then(|x| x.to_str())
            .unwrap_or("corpus")
            .to_string();
        let src =
            std::fs::read_to_string(path).map_err(|e| format!("读不到 {}: {e}", path.display()))?;
        let mut cases: Vec<(String, String, String)> = Vec::new(); // (类别, 全拼, 句子)
        for line in src.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let cols: Vec<&str> = line.split('\t').collect();
            let (cat, py, text) = match cols.len() {
                2 => (set.clone(), cols[0], cols[1]),
                3 => (cols[0].to_string(), cols[1], cols[2]),
                _ => continue,
            };
            // 日文语料第二列是假名，不能按 ASCII 过滤；其它语言保持原口径。
            let py: String = if lang == "ja" {
                py.to_string()
            } else if lang == "mix" {
                py.chars()
                    .filter(|c| c.is_ascii_alphabetic() || c.is_whitespace())
                    .collect()
            } else {
                py.chars()
                    .filter(|c| c.is_ascii_alphabetic())
                    .map(|c| c.to_ascii_lowercase())
                    .collect()
            };
            let text = text.trim().to_string();
            if py.is_empty() || text.is_empty() {
                continue;
            }
            cases.push((cat, py, text));
        }
        if cases.len() > limit {
            cases.truncate(limit);
        }

        let mut m = Metrics::default();
        let mut misses: Vec<String> = Vec::new();
        for (idx, (cat, py, text)) in cases.iter().enumerate() {
            let letters: Vec<char> = py.chars().collect();
            let expected: Vec<char> = text.chars().collect();
            if lang == "mix" {
                // 混输：按空格分段，每段用独立会话（拼音模式 + 脚本自动识别）。
                // 测的是「不切模式，每段都能出对」；段与段之间不共享上下文。
                let mut got = String::new();
                for seg in py.split_whitespace() {
                    let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
                    for ch in seg.chars() {
                        s.feed(ch);
                    }
                    if let Some(top) = s.composition().candidates.first() {
                        got.push_str(&top.text);
                    }
                }
                let got_chars: Vec<char> = got.chars().collect();
                let hit = got_chars == expected;
                m.n += 1;
                m.whole_n += 1;
                m.chars += expected.len();
                m.dist += edit_distance(&got_chars, &expected);
                if hit {
                    m.top1 += 1;
                }
                if !hit && misses.len() < show {
                    misses.push(format!("  [{cat}] {} → 期望「{text}」实际「{got}」", short_pinyin(&py)));
                }
                dump.push_str(&format!(
                    "{set}\t{idx}\t整句\t{py}\t{text}\t{got}\t{}\t\n",
                    hit as u8
                ));
                continue;
            }
            if lang == "ja" {
                // 假名 → 汉字：口径固定为整句，不经过罗马字与 feed。
                let cands = liana_ja::decode_kana(&py);
                let top1 = cands.first().map(|c| c.text.clone()).unwrap_or_default();
                let top3 = cands.iter().take(3).any(|c| c.text == *text);
                let got: Vec<char> = top1.chars().collect();
                let hit = got == expected;
                m.n += 1;
                m.whole_n += 1;
                m.chars += expected.len();
                m.dist += edit_distance(&got, &expected);
                if hit {
                    m.top1 += 1;
                }
                if top3 {
                    m.top3 += 1;
                }
                if !hit && misses.len() < show {
                    misses.push(format!(
                        "  [{cat}] {} → 期望「{text}」实际「{top1}」",
                        short_pinyin(&py)
                    ));
                }
                dump.push_str(&format!(
                    "{set}\t{idx}\t整句\t{py}\t{text}\t{top1}\t{}\t{top3}\n",
                    hit as u8
                ));
                continue;
            }
            if letters.len() <= CORPUS_MAX_LETTERS {
                // 整句口径
                let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
                if lang != "pinyin" && !s.set_language(&lang) {
                    return Err(format!("语言 {lang} 切换失败"));
                }
                #[cfg(feature = "rerank")]
                if let Some(model) = &rerank_model {
                    s.set_sentence_reranker(model.clone());
                }
                for ch in &letters {
                    let t = std::time::Instant::now();
                    s.feed(*ch);
                    key_micros.push(t.elapsed().as_micros() as u32);
                }
                let cands = s.composition().candidates.clone();
                let top1 = cands.first().map(|c| c.text.clone()).unwrap_or_default();
                let top3 = cands.iter().take(3).any(|c| c.text == *text);
                let got: Vec<char> = top1.chars().collect();
                let hit = got == expected;
                m.n += 1;
                m.whole_n += 1;
                m.chars += expected.len();
                m.dist += edit_distance(&got, &expected);
                if hit {
                    m.top1 += 1;
                }
                if top3 {
                    m.top3 += 1;
                }
                if !hit && misses.len() < show {
                    misses.push(format!(
                        "  [{cat}] {} → 期望「{text}」实际「{top1}」",
                        short_pinyin(py)
                    ));
                }
                dump.push_str(&format!(
                    "{set}\t{idx}\t整句\t{py}\t{text}\t{top1}\t{}\t{top3}\n",
                    hit as u8
                ));
            } else {
                // 分段口径：喂 60 字母 → 选首选 → 续打
                let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
                if lang != "pinyin" && !s.set_language(&lang) {
                    return Err(format!("语言 {lang} 切换失败"));
                }
                #[cfg(feature = "rerank")]
                if let Some(model) = &rerank_model {
                    s.set_sentence_reranker(model.clone());
                }
                let mut committed = String::new();
                let mut fed = 0usize;
                while fed < letters.len() {
                    let take = (letters.len() - fed).min(CORPUS_CHUNK_LETTERS);
                    for ch in &letters[fed..fed + take] {
                        let t = std::time::Instant::now();
                        s.feed(*ch);
                        key_micros.push(t.elapsed().as_micros() as u32);
                    }
                    fed += take;
                    if s.composition().is_empty() {
                        break;
                    }
                    match s.select(0) {
                        Some(t) => committed.push_str(&t),
                        None => break,
                    }
                }
                let got: Vec<char> = committed.chars().collect();
                let hit = got == expected;
                m.n += 1;
                m.long_n += 1;
                m.long_chars += expected.len();
                m.long_dist += edit_distance(&got, &expected);
                if hit {
                    m.long_top1 += 1;
                }
                if !hit && misses.len() < show {
                    misses.push(format!(
                        "  [{cat}] {}（长句分段）→ 期望「{text}」实际「{committed}」",
                        short_pinyin(py)
                    ));
                }
                dump.push_str(&format!(
                    "{set}\t{idx}\t分段\t{py}\t{text}\t{committed}\t{}\t\n",
                    hit as u8
                ));
            }
        }

        let pct = |a: usize, b: usize| {
            if b == 0 {
                "  -  ".to_string()
            } else {
                format!("{:>5.1}%", a as f64 / b as f64 * 100.0)
            }
        };
        let char_acc = |chars: usize, dist: usize| {
            if chars == 0 {
                "  -  ".to_string()
            } else {
                format!("{:>5.1}%", (1.0 - dist as f64 / chars as f64) * 100.0)
            }
        };
        println!(
            "  {:<18} {:>5}    {}     {}     {}       {}",
            set,
            m.n,
            pct(m.top1, m.whole_n),
            pct(m.top3, m.whole_n),
            char_acc(m.chars, m.dist),
            pct(m.long_top1, m.long_n),
        );
        for miss in &misses {
            println!("{miss}");
        }
        grand.n += m.n;
        grand.whole_n += m.whole_n;
        grand.top1 += m.top1;
        grand.top3 += m.top3;
        grand.chars += m.chars;
        grand.dist += m.dist;
        grand.long_n += m.long_n;
        grand.long_top1 += m.long_top1;
        grand.long_chars += m.long_chars;
        grand.long_dist += m.long_dist;
        grand.skipped += m.skipped;
    }

    let pct = |a: usize, b: usize| {
        if b == 0 {
            "  -  ".to_string()
        } else {
            format!("{:>5.1}%", a as f64 / b as f64 * 100.0)
        }
    };
    let char_acc = |chars: usize, dist: usize| {
        if chars == 0 {
            "  -  ".to_string()
        } else {
            format!("{:>5.1}%", (1.0 - dist as f64 / chars as f64) * 100.0)
        }
    };
    println!("  ──────────────────────────────────────────────");
    println!(
        "  整句子集(≤64字母)  {:>5}    {}     {}     {}",
        grand.whole_n,
        pct(grand.top1, grand.whole_n),
        pct(grand.top3, grand.whole_n),
        char_acc(grand.chars, grand.dist),
    );
    println!(
        "  长句分段(>64字母)  {:>5}    {}     字准确率 {}",
        grand.long_n,
        pct(grand.long_top1, grand.long_n),
        char_acc(grand.long_chars, grand.long_dist),
    );

    if !key_micros.is_empty() {
        let mut sorted = key_micros.clone();
        sorted.sort_unstable();
        let p = |q: f64| -> f64 {
            let idx = ((sorted.len() as f64) * q).ceil() as usize;
            sorted[idx.min(sorted.len()) - 1] as f64 / 1000.0
        };
        println!(
            "  逐键延迟 ms：p50 {:.1}  p95 {:.1}  max {:.1}（{} 键）",
            p(0.50),
            p(0.95),
            *sorted.last().unwrap_or(&0) as f64 / 1000.0,
            sorted.len(),
        );
    }

    if let Some(p) = &dump_path {
        std::fs::write(p, &dump).map_err(|e| format!("写入 {p} 失败: {e}"))?;
        println!("逐句明细已写入 {p}");
    }
    Ok(())
}

/// 全拼超过 20 字母时截断展示（失败明细里避免刷屏）。
fn short_pinyin(py: &str) -> String {
    if py.chars().count() <= 20 {
        py.to_string()
    } else {
        let head: String = py.chars().take(20).collect();
        format!("{head}…")
    }
}

/// Levenshtein 编辑距离（按 char 计）。
fn edit_distance(a: &[char], b: &[char]) -> usize {
    let (m, n) = (a.len(), b.len());
    if m == 0 {
        return n;
    }
    if n == 0 {
        return m;
    }
    let mut prev: Vec<usize> = (0..=n).collect();
    let mut cur = vec![0usize; n + 1];
    for i in 1..=m {
        cur[0] = i;
        for j in 1..=n {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            cur[j] = (prev[j] + 1).min(cur[j - 1] + 1).min(prev[j - 1] + cost);
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    prev[n]
}

fn attach_lm(dict: &mut Dictionary, path: &str) -> Result<(), String> {
    let bytes = std::fs::read(path).map_err(|e| format!("读不到 {path}: {e}"))?;
    let lm =
        liana_dict::lm::Collocations::from_bytes(&bytes).map_err(|e| format!("{path}: {e}"))?;
    println!("搭配模型 {path}: {} 条", lm.len());
    dict.set_collocations(Some(std::sync::Arc::new(lm)));
    Ok(())
}

/// `xtask query <按键>…`：打印生产词库（含官方词包）下的前 10 个候选与分数，排查排序用。
fn query_cmd(args: &[String]) -> Result<(), String> {
    use std::sync::Arc;

    use liana_core::Mode;
    use liana_engine::Session;

    let path = "crates/dict/data/base-large.tsv";
    let tsv = std::fs::read_to_string(path)
        .map_err(|e| format!("读不到 {path}: {e}（请在仓库根目录运行）"))?;
    let mut dict = parse_tsv(&tsv).0;
    merge_default_packs(&mut dict, Path::new(path))?;
    let mut keys_args: Vec<&String> = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--lm" {
            attach_lm(&mut dict, it.next().ok_or("--lm 缺值")?)?;
        } else {
            keys_args.push(a);
        }
    }
    let dict = Arc::new(dict);
    for keys in keys_args {
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        let mut slowest = std::time::Duration::ZERO;
        for ch in keys.chars() {
            let t = std::time::Instant::now();
            s.feed(ch);
            let _ = s.composition();
            slowest = slowest.max(t.elapsed());
        }
        println!("{keys}:（最慢一键 {:.2} ms）", slowest.as_secs_f64() * 1000.0);
        for c in s.composition().candidates.iter().take(10) {
            println!(
                "  {:<12} {:>7.2}  {:?} 消耗 {}",
                c.text, c.score, c.kind, c.consumed
            );
        }
    }
    Ok(())
}

/// 官方词包：输入文件同目录的 `packs/default/*.tsv` 全部合并（同词同音取较大词频，只补词、抬词频）。
fn merge_default_packs(dict: &mut Dictionary, input: &Path) -> Result<usize, String> {
    let dir = input
        .parent()
        .unwrap_or(Path::new("."))
        .join("packs/default");
    let Ok(read_dir) = std::fs::read_dir(&dir) else {
        return Ok(0);
    };
    let mut paths: Vec<PathBuf> = read_dir
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "tsv"))
        .collect();
    paths.sort();
    let before = dict.entry_count();
    for path in &paths {
        let src = std::fs::read_to_string(path)
            .map_err(|e| format!("读取 {} 失败: {e}", path.display()))?;
        let (pack, report) = parse_tsv(&src);
        if report.skipped > 0 {
            print_report("词包", &path.display().to_string(), &report);
        }
        dict.merge(&pack);
    }
    let added = dict.entry_count() - before;
    if !paths.is_empty() {
        println!(
            "已合并官方词包 {} 个：+{added} 词条（共 {}）",
            paths.len(),
            dict.entry_count()
        );
    }
    Ok(added)
}

fn parse_io(args: &[String]) -> Result<(String, String, bool), String> {
    let mut input = None;
    let mut output = None;
    let mut with_base = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-o" | "--output" => {
                i += 1;
                output = Some(
                    args.get(i)
                        .ok_or_else(|| "-o 需要一个输出路径".to_string())?
                        .clone(),
                );
            }
            "--with-base" => with_base = true,
            other if input.is_none() && !other.starts_with('-') => input = Some(other.to_string()),
            other => return Err(format!("无法识别的参数: {other}")),
        }
        i += 1;
    }
    match (input, output) {
        (Some(i), Some(o)) => Ok((i, o, with_base)),
        _ => Err("需要输入文件与 -o 输出文件".into()),
    }
}

fn read(path: &str) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("读取 {path} 失败: {e}"))
}

fn print_report(kind: &str, path: &str, report: &ImportReport) {
    println!("{kind} 导入 {path}");
    println!(
        "  总计 {} 行，导入 {} 条，跳过 {} 条",
        report.total, report.imported, report.skipped
    );
    for e in &report.errors {
        println!("  ! {e}");
    }
}

fn write_ifd(dict: &Dictionary, output: &str) -> Result<(), String> {
    let bytes = dict.to_bytes();
    std::fs::write(output, &bytes).map_err(|e| format!("写入 {output} 失败: {e}"))?;
    println!(
        "已写出 {output}: {} key / {} 词条 / {} 字节",
        dict.key_count(),
        dict.entry_count(),
        bytes.len()
    );
    Ok(())
}

fn usage() {
    eprintln!(
        "用法:\n  \
         xtask dict build <input.tsv> -o <output.ifd> [--with-base]\n  \
         xtask dict import-rime <dict.yaml> -o <output.ifd> [--with-base]\n  \
         xtask dict import-rime-multi -o <output.ifd> [--tsv out.tsv] [--max-entries N] \\\n      \
             <file.yaml[:scale]> [<file.yaml[:scale]> ...]\n  \
         xtask dict stats <file.ifd|file.tsv>\n  \
         xtask plugin new --kind <skin|pet> --id <包id> --name <显示名> [-o 输出目录]\n      \
             生成一个可编辑的插件包骨架（清单 + 入口文件），并通过内核校验回读。\n  \
         xtask plugin check <包目录>\n      \
             用内核校验一个插件包，打印通过/失败原因。\n  \
         xtask learn-eval [--lm <base.lm>] [--dict <file>]\n      \
             本机学习曲线：同一个词被选 1/2/3 次后，同一按键串的首选是否变成它。\n  \
         xtask eval-corpus [--corpus-dir <dir>] [--set <名字>] [--dict <file>] \\\n      \
             [--lm <base.lm> | --no-lm] [--limit N] [--dump <out.tsv>]\n      \
             固定语料整句评测：句准确率 / Top-3 / 字准确率（Levenshtein 加权）。\n      \
             不给 --lm 时自动回落生产位 base.lm；要测「不带搭配模型」必须显式 --no-lm。\n      \
             全拼 ≤64 字母逐句整体解码（整句口径）；更长的句子按「喂 60 字母选首选续打」\n      \
             的分段口径单独统计。每句独立会话，不加载个人数据（对齐水杉评测协议）。"
    );
}

/// `xtask accuracy --hard`：困难评测集（单字/口语/简拼/半截/长整句/成语/科技）+ 学习能力。
/// 同时报 Top-1 与 Top-5：Top-1 决定「一次打对」，Top-5 决定「翻页成本」。
fn accuracy_hard_cmd(args: &[String]) -> Result<(), String> {
    use std::collections::BTreeMap;
    use std::sync::Arc;

    use liana_core::Mode;
    use liana_engine::Session;

    // --cases <评测集>（默认困难集）、--dict <词典 .ifd/.tsv>（默认 base-large.tsv）
    let mut cases_path = "xtask/data/accuracy-hard.tsv".to_string();
    let mut dict_path = "crates/dict/data/base-large.tsv".to_string();
    let mut lm_path: Option<String> = None;
    // 把每条用例的前 5 个候选（文本 + 类型）导出成 TSV，给外部重排实验用
    let mut dump_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--cases" => cases_path = args.get(i + 1).ok_or("--cases 缺值")?.clone(),
            "--dict" => dict_path = args.get(i + 1).ok_or("--dict 缺值")?.clone(),
            "--lm" => lm_path = Some(args.get(i + 1).ok_or("--lm 缺值")?.clone()),
            "--dump" => dump_path = Some(args.get(i + 1).ok_or("--dump 缺值")?.clone()),
            other => return Err(format!("未知参数: {other}")),
        }
        i += 2;
    }
    let dict = if dict_path.ends_with(".ifd") {
        let bytes = std::fs::read(&dict_path).map_err(|e| format!("读不到 {dict_path}: {e}"))?;
        Dictionary::from_bytes(&bytes).map_err(|e| format!("{dict_path}: {e}"))?
    } else {
        let tsv = std::fs::read_to_string(&dict_path)
            .map_err(|e| format!("读不到 {dict_path}: {e}（请在仓库根目录运行）"))?;
        let mut dict = parse_tsv(&tsv).0;
        merge_default_packs(&mut dict, Path::new(&dict_path))?;
        dict
    };
    let mut dict = dict;
    if let Some(path) = &lm_path {
        attach_lm(&mut dict, path)?;
    }
    let dict = Arc::new(dict);
    let cases_src =
        std::fs::read_to_string(&cases_path).map_err(|e| format!("读不到 {cases_path}: {e}"))?;

    let mut dump = String::new();
    let run = |keys: &str| -> Vec<(String, String)> {
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in keys.chars() {
            s.feed(ch);
        }
        s.composition()
            .candidates
            .iter()
            .take(5)
            .map(|c| (c.text.clone(), format!("{:?}", c.kind)))
            .collect()
    };

    let mut groups: BTreeMap<String, (usize, usize, usize)> = BTreeMap::new();
    let mut fails = Vec::new();
    let (mut t1, mut t5, mut n) = (0usize, 0usize, 0usize);
    for line in cases_src.lines() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 3 {
            continue;
        }
        let (g, keys, want) = (f[0], f[1], f[2]);
        let got_kinds = run(keys);
        if dump_path.is_some() {
            let cands: Vec<String> = got_kinds.iter().map(|(t, k)| format!("{t}:{k}")).collect();
            dump.push_str(&format!("{g}\t{keys}\t{want}\t{}\n", cands.join("|")));
        }
        let got: Vec<String> = got_kinds.into_iter().map(|(t, _)| t).collect();
        let e = groups.entry(g.to_string()).or_insert((0, 0, 0));
        e.2 += 1;
        n += 1;
        if got.first().map(String::as_str) == Some(want) {
            e.0 += 1;
            t1 += 1;
        } else {
            fails.push(format!("[{g}] {keys} → 期望「{want}」实际 {:?}", got));
        }
        if got.iter().any(|c| c == want) {
            e.1 += 1;
            t5 += 1;
        }
    }

    if let Some(path) = &dump_path {
        std::fs::write(path, &dump).map_err(|e| format!("写入 {path} 失败: {e}"))?;
    }

    // 学习能力：在 setup 按键下选中一次目标词后，test 按键的首选应体现它。
    // 前两条考「选一次就记住」，后两条考「个人词进入整句解码」。
    let learn_cases = [
        ("shiyan", "试验", "shiyan", "试验"),
        ("gongshi", "攻势", "gongshi", "攻势"),
        ("huifu", "回复", "wohuijinkuaihuifuni", "我会尽快回复你"),
        ("kuaidi", "快递", "kuaididaole", "快递到了"),
    ];
    let mut learn_ok = 0;
    for (setup, word, test, want) in learn_cases {
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        for ch in setup.chars() {
            s.feed(ch);
        }
        let found = match s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == word)
        {
            Some(i) => {
                s.select(i);
                true
            }
            None => {
                s.clear();
                false
            }
        };
        s.reset_context();
        for ch in test.chars() {
            s.feed(ch);
        }
        let top = s
            .composition()
            .candidates
            .first()
            .map(|c| c.text.clone())
            .unwrap_or_default();
        if found && top == want {
            learn_ok += 1;
        } else {
            fails.push(format!(
                "[学习] 选一次「{word}」后 {test} 首选「{top}」≠「{want}」(候选里{})",
                if found { "有" } else { "没有" }
            ));
        }
    }

    println!("\n═══ 松萝困难评测集 ═══");
    println!("  {:<8} {:>9} {:>9}", "分组", "Top-1", "Top-5");
    for (g, (a, b, c)) in &groups {
        println!(
            "  {g:<8} {a:>3}/{c:<3}{:>3}%  {b:>3}/{c:<3}{:>3}%",
            a * 100 / c,
            b * 100 / c
        );
    }
    println!("  ──────────────────────────────");
    println!(
        "  总计     {t1:>3}/{n:<3}{:>3}%  {t5:>3}/{n:<3}{:>3}%",
        t1 * 100 / n,
        t5 * 100 / n
    );
    println!("  学习     {learn_ok}/{}", learn_cases.len());
    if !fails.is_empty() {
        println!("\n  失败明细:");
        for f in &fails {
            println!("    {f}");
        }
    }
    Ok(())
}
