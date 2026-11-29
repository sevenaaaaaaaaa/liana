import Foundation

/// 口语整句/短语与高频词错义覆盖：翻译行的第一道闸，命中即短路。
///
/// 为什么要有这张表：词表翻译是「最长匹配 + 空格拼接」，没有任何句法——
/// 「你是谁」逐词只能拼出 You are who，「不是我」拼出 Is not I，这种错比不译更伤。
/// 高频口语整句在这里直接给地道译文；词典义错位的常用新词（复盘在 CC-CEDICT
/// 里是「恢复交易」）在 wordOverrides 里覆盖。
///
/// 只服务英文一行；其他语言暂无对应数据，走词表或诚实降级。
enum ColloquialPhrases {

    /// 归一化：去首尾空白与句末标点。整句匹配前先归一化，问句的问号由译文自带。
    static func normalized(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.last, "，。！？!?,.;；:：、…\"'".contains(last) {
            value.removeLast()
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// 整句命中（归一化后精确匹配）。译文自带地道的标点与大小写。
    static func sentenceMatch(_ text: String) -> String? {
        sentences[normalized(text)]
    }

    /// 单词级错义覆盖（en 列）。查词表前先查这里。
    static func wordOverride(_ word: String) -> String? {
        wordOverrides[word]
    }

    // 高频口语整句。加条目的标准：逐词拼接一定拼错，或拼出来的不是人话。
    static let sentences: [String: String] = [
        // 打招呼与社交
        "你好": "Hello", "您好": "Hello", "你们好": "Hello everyone",
        "你好吗": "How are you?", "你还好吗": "Are you okay?", "我很好": "I'm fine",
        "谢谢": "Thanks", "谢谢你": "Thank you", "非常感谢": "Thank you so much",
        "多谢": "Thanks a lot", "不客气": "You're welcome", "不用谢": "No need to thank me",
        "对不起": "I'm sorry", "不好意思": "Sorry about that", "抱歉": "Sorry",
        "没关系": "It's okay", "没事": "It's nothing", "没关系啦": "It's fine, really",
        "再见": "Goodbye", "拜拜": "Bye", "晚安": "Good night", "早安": "Good morning",
        "中午好": "Good afternoon", "辛苦了": "Thanks for your hard work",
        "恭喜": "Congratulations", "恭喜你": "Congrats!", "新年快乐": "Happy New Year",
        "生日快乐": "Happy birthday", "圣诞快乐": "Merry Christmas", "节日快乐": "Happy holidays",
        "玩得开心": "Have fun", "一路顺风": "Have a safe trip", "一路平安": "Safe travels",
        "保重": "Take care", "欢迎": "Welcome", "欢迎回来": "Welcome back", "干杯": "Cheers!",
        "好久不见": "Long time no see", "久仰": "I've heard a lot about you",
        // 身份与疑问
        "你是谁": "Who are you?", "是谁": "Who is it?", "是我": "It's me", "不是我": "Not me",
        "你叫什么": "What's your name?", "你叫什么名字": "What's your name?",
        "你多大": "How old are you?", "你多大了": "How old are you?",
        "你在哪": "Where are you?", "你在哪儿": "Where are you?", "你在哪里": "Where are you?",
        "你在干什么": "What are you doing?", "你在做什么": "What are you doing?", "干嘛呢": "What's up?",
        "你从哪里来": "Where are you from?", "你说什么": "What did you say?",
        "什么意思": "What does it mean?", "这是什么": "What's this?", "那是什么": "What's that?",
        "怎么了": "What's wrong?", "怎么啦": "What's the matter?", "怎么办": "What should I do?",
        "几点了": "What time is it?", "多少钱": "How much is it?", "多少钱一个": "How much for one?",
        "今天星期几": "What day is it today?", "今天几号": "What's the date today?",
        "能帮我吗": "Can you help me?", "你可以帮我吗": "Can you help me?", "帮帮我": "Help me",
        "厕所在哪": "Where is the bathroom?", "洗手间在哪": "Where is the restroom?",
        "哪个对": "Which one is right?", "哪个更好": "Which one is better?",
        // 存在与否定
        "有": "Yes", "没有": "No", "不是": "No", "是吗": "Is that so?", "不是吗": "Isn't it?",
        "是的": "Yes", "对的": "That's right", "对": "Right", "不对": "That's wrong",
        "好的": "OK", "好": "OK", "行": "OK", "不行": "No way", "不可以": "Not allowed",
        "可以": "Sure", "可以吗": "Is that okay?", "行吗": "Is that alright?",
        "不知道": "I don't know", "我不知道": "I don't know", "谁知道": "Who knows?",
        "我明白": "I see", "我明白了": "I see", "明白了吗": "Got it?", "我懂了": "Got it",
        "我不懂": "I don't understand", "听不懂": "I don't understand", "我不理解": "I don't get it",
        "我不会": "I can't", "我可以吗": "May I?", "真的吗": "Really?", "真的假的": "Seriously?",
        "当然": "Of course", "当然可以": "Of course", "也许": "Maybe", "可能吧": "Probably",
        "我同意": "I agree", "我不同意": "I disagree", "同意": "Agreed",
        // 情绪与评价
        "我爱你": "I love you", "我想你": "I miss you", "我喜欢你": "I like you",
        "太好了": "Great!", "太棒了": "Awesome!", "好极了": "Excellent!", "太糟糕了": "That's terrible",
        "我饿了": "I'm hungry", "我渴了": "I'm thirsty", "我累了": "I'm tired",
        "我困了": "I'm sleepy", "我病了": "I'm sick", "我不舒服": "I'm not feeling well",
        "好可爱": "So cute", "好漂亮": "So beautiful", "好看": "Good-looking", "好吃": "Delicious",
        "真好吃": "So good", "不好吃": "Doesn't taste good", "好玩": "Fun", "无聊": "Boring",
        "有趣": "Interesting", "可怕": "Scary", "感动": "Touching", "气死我了": "I'm furious",
        "别担心": "Don't worry", "别怕": "Don't be afraid", "放心": "Rest assured",
        // 聊天高频
        "在吗": "You there?", "在的": "I'm here", "在忙吗": "Are you busy?",
        "等一下": "Wait a moment", "等等": "Wait", "等我一下": "Give me a second",
        "快点": "Hurry up", "慢一点": "Slow down", "小心": "Be careful", "注意": "Watch out",
        "没问题": "No problem", "麻烦你了": "Sorry to trouble you", "没办法": "Can't help it",
        "随便": "Up to you", "看情况": "It depends", "我请客": "It's on me",
        "马上来": "Coming!", "我来了": "I'm here", "我走了": "I'm leaving", "出发了": "We're off",
        "到了": "We're here", "迟到了": "I'm late", "我到家了": "I'm home",
        "该走了": "It's time to go", "快到了": "Almost there", "睡了吗": "Are you asleep?",
        // 请求与指令
        "帮我一下": "Give me a hand", "请稍等": "One moment please", "让我想想": "Let me think",
        "告诉我": "Tell me", "看这里": "Look here", "听我说": "Listen to me", "说吧": "Go ahead",
        "继续": "Go on", "继续说": "Go on", "别说了": "Stop it", "小点声": "Keep it down",
        "大点声": "Speak up", "再来一次": "One more time", "试一试": "Give it a try",
        "别放弃": "Don't give up", "加油": "Go for it!", "走吧": "Let's go", "出发吧": "Let's go",
        "来吧": "Come on", "开始吧": "Let's start", "该睡了": "Time to sleep",
        "吃饭了吗": "Have you eaten?", "吃饭去": "Let's go eat", "喝水": "Drink some water",
        // 工作与现代生活
        "下班了": "Off work", "上班去": "Heading to work", "加班": "Working overtime",
        "开会": "In a meeting", "发工资了": "Payday!", "到家了吗": "Are you home yet?",
    ]

    // 单词级错义覆盖：CC-CEDICT 义项错位或缺失的常用词（多为网络时代新词）。
    // 只覆盖 en 列；这里给出的必须是聊天语境里最常用的那个意思。
    static let wordOverrides: [String: String] = [
        "复盘": "review", "打卡": "check in", "点赞": "like", "内卷": "rat race",
        "躺平": "lie flat", "摸鱼": "slack off", "带货": "livestream selling",
        "加载": "load", "下载": "download", "上传": "upload", "登录": "log in",
        "注册": "sign up", "刷新": "refresh", "缓存": "cache", "重启": "restart",
        "关机": "power off", "充电": "charging", "断网": "offline", "卡顿": "laggy",
        "崩溃": "crash", "蓝牙": "Bluetooth", "复制": "copy", "粘贴": "paste",
        "剪切": "cut", "保存": "save", "删除": "delete", "撤销": "undo", "重做": "redo",
        "搜索": "search", "设置": "settings", "通知": "notification", "更新": "update",
        "升级": "upgrade", "版本": "version", "验证码": "verification code",
        "二维码": "QR code", "扫码": "scan the code", "转账": "transfer money",
        "红包": "red envelope", "退款": "refund", "快递": "express delivery",
        "外卖": "food delivery", "打车": "take a taxi", "导航": "navigation",
        "定位": "location", "直播": "livestream", "弹窗": "popup", "广告": "ad",
        "会员": "membership", "优惠券": "coupon", "折扣": "discount", "充值": "top up",
        "余额": "balance", "账单": "bill", "发票": "invoice", "简历": "resume",
        "面试": "interview", "请假": "take leave", "迟到": "be late", "会议": "meeting",
        "日程": "schedule", "待办": "to-do", "备注": "note", "收藏": "favorite",
        "分享": "share", "评价": "review", "评论": "comment", "关注": "follow",
        "粉丝": "fan", "私信": "direct message", "群聊": "group chat", "视频": "video",
        "截图": "screenshot", "表情包": "sticker", "头像": "avatar", "昵称": "nickname",
    ]
}
