import Foundation

/// iOS 键盘本地表情目录（纯 Swift，不依赖内核，平台升级无需重建原生静态库）。
/// 覆盖 12 个分类、400+ 常用表情；支持拼音全拼/前缀、英文别名、中文名搜索与最近使用。
enum EmojiCatalog {
    struct Entry {
        let category: String
        let glyph: String
        let name: String
        let aliases: [String]
    }

    static let categories = [
        "常用", "笑脸", "手势", "爱心", "人物", "动物",
        "自然", "食物", "出行", "活动", "物品", "符号"
    ]

    static let recentsDefaultsKey = "keyboard.emoji.recents"
    static let maxRecents = 40

    /// 数据行：类别 \t 表情 \t 中文名 \t 空格分隔的别名（拼音 + 英文）。
    private static let rawData = """
    常用	😀	笑脸	xiaolian xiao lian smile happy grin
    常用	😂	笑哭	xiaoku xiao ku joy tears lol laugh
    常用	🥰	喜欢	xihuan xi huan love heart smile
    常用	😍	花痴	huachi hua chi love eyes heart
    常用	😎	酷	ku cool sunglasses
    常用	🤔	思考	sikao si kao think thinking
    常用	😭	大哭	daku da ku cry sob sad
    常用	😡	生气	shengqi sheng qi angry mad
    常用	👍	点赞	dianzan dian zan thumbs up like good
    常用	👏	鼓掌	guzhang gu zhang clap applause
    常用	🙏	谢谢	xiexie xie xie thanks please pray
    常用	🤝	握手	woshou wo shou handshake deal
    常用	👌	好的	haode hao de ok okay
    常用	✌️	胜利	shengli sheng li victory peace
    常用	💪	加油	jiayou jia you muscle strong fight
    常用	❤️	爱心	aixin ai xin love heart red
    常用	💔	心碎	xinsui xin sui broken heart sad
    常用	🌹	玫瑰	meigui mei gui rose flower
    常用	🎉	庆祝	qingzhu qing zhu celebrate party tada
    常用	🎂	蛋糕	dangao dan gao cake birthday
    常用	🎁	礼物	liwu li wu gift present
    常用	☕	咖啡	kafei ka fei coffee
    常用	🍺	啤酒	pijiu pi jiu beer
    常用	☀️	晴天	qingtian qing tian sun sunny
    常用	🌙	月亮	yueliang yue liang moon night
    常用	⭐	星星	xingxing xing xing star
    常用	🌈	彩虹	caihong cai hong rainbow
    常用	🔥	火	huo fire hot popular
    常用	🐶	狗	gou dog puppy
    常用	🐱	猫	mao cat kitty
    常用	🐼	熊猫	xiongmao xiong mao panda
    笑脸	😃	开心	kaixin kai xin happy smile
    笑脸	😄	大笑	daxiao da xiao happy smile laugh
    笑脸	😁	咧嘴笑	liezuixiao lie zui xiao grin beaming
    笑脸	😆	眯眼笑	miyanxiao mi yan xiao laugh squint
    笑脸	😅	冷汗	lengkao leng han sweat smile nervous
    笑脸	🤣	笑翻	xiaofan xiao fan rofl rolling
    笑脸	☺️	微笑	weixiao wei xiao relaxed smile
    笑脸	😊	害羞	haixiu hai xiu blush smile
    笑脸	😇	天使	tianshi tian shi angel halo
    笑脸	🙂	晚安	wanan wa an slight smile
    笑脸	🙃	倒脸	daolian dao lian upside down
    笑脸	😉	眨眼	zhayan zha yan wink
    笑脸	😌	放松	fangsong fang song relieved
    笑脸	😔	失落	shiluo shi luo pensive sad
    笑脸	😢	哭泣	kuqi ku qi cry tear
    笑脸	😤	哼	heng huff proud triumph
    笑脸	😠	愤怒	fennu fen nu angry
    笑脸	🤯	爆炸	baozha bao zha exploding head mind blown
    笑脸	😱	惊恐	jingkong jing kong scream fear
    笑脸	😨	害怕	haipa hai pa fearful
    笑脸	😰	焦虑	jiaolv jiao lv anxious sweat
    笑脸	😥	难过	nanguo nan guo disappointed sad
    笑脸	😓	汗	han downcast sweat
    笑脸	🤗	拥抱	yongbao yong bao hug
    笑脸	🤭	偷笑	touxiao tou xiao giggle hand
    笑脸	🤫	嘘	xu shush quiet
    笑脸	🤥	撒谎	sahuang sa huang liar nose
    笑脸	😶	无语	wuyu wu yu speechless
    笑脸	😐	平静	pingjing ping jing neutral
    笑脸	😑	面无表情	mianwu biaoqing expressionless
    笑脸	😬	尴尬	ganga gan ga grimace awkward
    笑脸	🙄	白眼	baiyan bai yan eye roll
    笑脸	😯	惊讶	jingya jing ya hushed
    笑脸	😦	张口	zhangkou zhang kou frowning
    笑脸	😧	痛苦	tongku tong ku anguished
    笑脸	😮	张嘴	zhangzui zhang zui open mouth wow
    笑脸	😲	目瞪口呆	mudengkoudai mu deng kou dai astonished
    笑脸	🥱	打哈欠	dahaqian da ha qian yawn
    笑脸	😴	睡觉	shuijiao shui jiao sleep zzz
    笑脸	🤤	流口水	liukoushui liu kou shui drool
    笑脸	😪	困	kun sleepy
    笑脸	😵	晕	yūn dizzy
    笑脸	🤐	闭嘴	bizui bi zui zipper
    笑脸	🥴	醉	zui woozy drunk
    笑脸	🤢	恶心	exin e xin nauseated
    笑脸	🤮	呕吐	outu ou tu vomit
    笑脸	🤧	打喷嚏	dapenti da pen ti sneeze
    笑脸	😷	口罩	kouzhao kou zhao mask sick
    笑脸	🤒	发烧	fashao fa shao thermometer
    笑脸	🤕	受伤	shoushang shou shang hurt bandage
    手势	👋	挥手	huishou hui shou wave hello bye
    手势	🤚	举手	jushou ju shou raised hand
    手势	🖐️	张开手	zhangkaishou zhang kai shou hand
    手势	✋	停	ting stop hand
    手势	🖖	瓦肯	waken wa ken vulcan
    手势	🫱	右手	youshou you shou right hand
    手势	🫲	左手	zuoshou zuo shou left hand
    手势	🫳	拍手	paishou pai shou palm down
    手势	🫴	托手	tuoshou tuo shou palm up
    手势	🤏	一点点	yidiandian yi dian dian pinch
    手势	🤌	捏合	niehe nie he fingers
    手势	🤞	好运	haoyun hao yun crossed fingers
    手势	🤟	爱你	aini ai ni love you
    手势	🤘	摇滚	yaogun yao gun rock on
    手势	🤙	打电话	dadianhua da dian hua call me
    手势	👈	左	zuo left point
    手势	👉	右	you right point
    手势	👆	上	shang up point
    手势	👇	下	xia down point
    手势	☝️	一指	yizhi yi zhi index up
    手势	✊	拳头	quantou quan tou fist
    手势	👊	碰拳	pengquan peng quan punch
    手势	🤛	左拳	zuoquan zuo quan fist left
    手势	🤜	右拳	youquan you quan fist right
    手势	🫰	比心	bixin bi xin finger heart
    手势	🫵	指你	zhini zhi ni point you
    手势	🤲	双手	shuangshou shuang shou palms
    手势	🙌	万岁	wansui wan sui raising hands
    手势	🧏	听不见	tingbujian deaf hear
    手势	💅	美甲	meijia mei jia nail polish
    爱心	🧡	橙心	chengxin cheng xin orange heart
    爱心	💛	黄心	huangxin huang xin yellow heart
    爱心	💚	绿心	lvxin lv xin green heart
    爱心	💙	蓝心	lanxin lan xin blue heart
    爱心	💜	紫心	zixin zi xin purple heart
    爱心	🖤	黑心	heixin hei xin black heart
    爱心	🤍	白心	baixin bai xin white heart
    爱心	🤎	棕心	zongxin zong xin brown heart
    爱心	💕	两颗心	liangke liang ke two hearts
    爱心	💞	旋转心	xuanzhuan xuan zhuan revolving
    爱心	💓	跳动	tiaodong tiao dong beating heart
    爱心	💗	成长	chengzhang cheng zhang growing heart
    爱心	💖	闪亮	shanliang shan liang sparkling heart
    爱心	💘	丘比特	qiubite qiu bi te cupid
    爱心	💝	心礼	xinli xin li gift heart
    爱心	💟	心装饰	xinzhuangshi heart decoration
    爱心	❣️	感叹	gantan gan tan heart exclamation
    爱心	💋	亲吻	qinwen qin wen kiss
    爱心	💌	情书	qingshu qing shu love letter
    爱心	💑	情侣	qinglv qing lv couple love
    爱心	💏	吻	wen kiss couple
    人物	👶	婴儿	yinger ying er baby
    人物	🧒	儿童	ertong er tong child
    人物	👦	男孩	nanhai nan hai boy
    人物	👧	女孩	nvhai nv hai girl
    人物	🧑	人	ren person
    人物	👱	金发	jinfa jin fa blond
    人物	👨	男人	nanren nan ren man
    人物	👩	女人	nvren nv ren woman
    人物	🧓	老人	laoren lao ren older
    人物	👴	爷爷	yeye ye ye grandpa
    人物	👵	奶奶	nainai nai nai grandma
    人物	🙍	皱眉	zhoumei zhou mei frown
    人物	🙎	撅嘴	jue zui pouting
    人物	🙅	不行	buxing bu xing no gesture
    人物	🙆	好的	haode hao de ok gesture
    人物	💁	咨询	zixun zi xun information
    人物	🙋	举手	jushou ju shou raising hand
    人物	🙇	鞠躬	jūgong ju gong bow
    人物	🤦	捂脸	wulian wu lian facepalm
    人物	🤷	摊手	tanshou tan shou shrug
    人物	🤵	新郎	xinlang xin lang tuxedo
    人物	👰	新娘	xinniang xin niang bride
    人物	🤰	怀孕	huaiyun huai yun pregnant
    人物	🤱	哺乳	buru bu ru breastfeeding
    人物	👼	天使	tianshi tian shi baby angel
    人物	🎅	圣诞老人	shengdanlaoren santa
    人物	🤶	圣诞奶奶	shengdan nainai mrs claus
    人物	🦸	英雄	yingxiong ying xiong superhero
    人物	🦹	反派	fanpai fan pai supervillain
    人物	🧙	法师	fashi fa shi mage wizard
    人物	🧚	仙女	xiannv xian nv fairy
    人物	🧛	吸血鬼	xixuegui xi xue gui vampire
    人物	🧜	美人鱼	meirenyu mei ren yu mermaid
    人物	🧝	精灵	jingling jing ling elf
    人物	💃	跳舞	tiaowu tiao wu dancer
    人物	🕺	跳舞男	tiaowunan tiao wu nan man dancing
    人物	👯	兔子舞	tuziwu tu zi wu bunny
    人物	🧖	桑拿	sangna sang na sauna
    人物	🧗	攀岩	panyan pan yan climbing
    人物	🏃	跑步	paobu pao bu running
    人物	🚶	走路	zoulu zou lu walking
    人物	🧘	冥想	mingxiang ming xiang yoga
    人物	🛀	洗澡	xizao xi zao bath
    人物	🛌	睡觉	shuijiao shui jiao sleeping
    人物	👭	姐妹	jiemei jie mei women
    人物	👫	情侣	qinglv qing lv couple
    人物	👬	兄弟	xiongdi xiong di men
    人物	👪	家庭	jiating jia ting family
    动物	🐭	老鼠	laoshu lao shu mouse
    动物	🐹	仓鼠	cangshu cang shu hamster
    动物	🐰	兔子	tuzi tu zi rabbit
    动物	🦊	狐狸	huli hu li fox
    动物	🐻	熊	xiong bear
    动物	🐨	考拉	kaola kao la koala
    动物	🐯	老虎	laohu lao hu tiger
    动物	🦁	狮子	shizi shi zi lion
    动物	🐮	牛	niu cow
    动物	🐷	猪	zhu pig
    动物	🐸	青蛙	qingwa qing wa frog
    动物	🐵	猴	hou monkey
    动物	🙈	不看	bukan bu kan see no evil
    动物	🙉	不听	buting bu ting hear no evil
    动物	🙊	不说	bushuo bu shuo speak no evil
    动物	🐔	鸡	ji chicken
    动物	🐧	企鹅	qi e penguin
    动物	🐦	鸟	niao bird
    动物	🐤	小鸡	xiaoji xiao ji chick
    动物	🦆	鸭子	yazi ya zi duck
    动物	🦅	老鹰	laoying lao ying eagle
    动物	🦉	猫头鹰	maotouying mao tou ying owl
    动物	🐺	狼	lang wolf
    动物	🐴	马	ma horse
    动物	🦄	独角兽	dujiaoshou du jiao shou unicorn
    动物	🐝	蜜蜂	mifeng mi feng bee
    动物	🦋	蝴蝶	hudie hu die butterfly
    动物	🐌	蜗牛	woniu wo niu snail
    动物	🐞	瓢虫	piaochong piao chong ladybug
    动物	🐢	乌龟	wugui wu gui turtle
    动物	🐍	蛇	she snake
    动物	🐙	章鱼	zhangyu zhang yu octopus
    动物	🦐	虾	xia shrimp
    动物	🦀	螃蟹	pangxie pang xie crab
    动物	🐠	鱼	yu fish
    动物	🐬	海豚	haitun hai tun dolphin
    动物	🐳	鲸鱼	jingyu jing yu whale
    动物	🦈	鲨鱼	shayu sha yu shark
    动物	🐊	鳄鱼	eyu e yu crocodile
    动物	🐘	大象	daxiang da xiang elephant
    动物	🐪	骆驼	luotuo luo tuo camel
    动物	🦒	长颈鹿	changjinglu chang jing lu giraffe
    动物	🐄	奶牛	nai niu na niu cow
    动物	🐑	羊	yang sheep
    动物	🦌	鹿	lu deer
    动物	🐕	狗	gou dog
    动物	🐈	猫	mao cat
    动物	🐓	公鸡	gongji gong ji rooster
    动物	🦜	鹦鹉	yingwu ying wu parrot
    动物	🕊️	和平鸽	hepingge he ping ge dove peace
    动物	🐇	兔子	tuzi tu zi bunny
    动物	🦦	水獭	shuita shui ta otter
    动物	🐿️	松鼠	songshu song shu squirrel
    自然	🌍	地球	diqiu di qiu earth
    自然	🌎	美洲	meizhou mei zhou americas
    自然	🌏	亚洲	yazhou ya zhou asia
    自然	🗺️	地图	ditu di tu map
    自然	🧭	指南针	zhinanzhen zhi nan zhen compass
    自然	⛰️	山	shan mountain
    自然	🌋	火山	huoshan huo shan volcano
    自然	🏕️	露营	luying lu ying camping
    自然	🏖️	海滩	haitan hai tan beach
    自然	🏝️	海岛	haidao hai dao island
    自然	🌊	海浪	hailang hai lang wave
    自然	💧	水滴	shuidi shui di droplet
    自然	💦	汗水	hanshui han shui sweat drops
    自然	🌪️	龙卷风	longjuanfeng tornado
    自然	🌫️	雾	wu fog
    自然	🌤️	晴间多云	qingjian duo yun sun cloud
    自然	⛅	多云	duoyun duo yun partly cloudy
    自然	☁️	云	yun cloud
    自然	🌧️	下雨	xiayu xia yu rain
    自然	⛈️	雷雨	leiyu lei yu thunder rain
    自然	🌩️	闪电	shandian shan dian lightning
    自然	🌨️	下雪	xiaxue xia xue snow cloud
    自然	❄️	雪花	xuehua xue hua snowflake
    自然	⛄	雪人	xueren xue ren snowman
    自然	💨	风	feng wind dash
    自然	🌱	发芽	faya fa ya seedling
    自然	🌿	草	cao herb
    自然	☘️	三叶草	sanyecao san ye cao shamrock
    自然	🍀	四叶草	siyecao si ye cao lucky clover
    自然	🌳	树	shu tree
    自然	🌲	松树	songshu song shu evergreen
    自然	🌴	椰树	yeshu ye shu palm
    自然	🌵	仙人掌	xianrenzhang xian ren zhang cactus
    自然	🌾	稻穗	daosui dao sui rice
    自然	🌷	郁金香	yujinxiang yu jin xiang tulip
    自然	🌼	雏菊	chuju chu ju blossom
    自然	🌸	樱花	yinghua ying hua cherry blossom
    自然	💐	花束	huashu hua shu bouquet
    自然	🌻	向日葵	xiangrikui xiang ri kui sunflower
    自然	🌞	太阳	taiyang tai yang sun face
    自然	🌝	满月	manyue man yue full moon
    自然	🌚	新月	xinyue xin yue new moon
    自然	🌕	圆月	yuanyue yuan yue full moon
    自然	🌑	暗月	anyue an yue new moon
    自然	🌟	闪耀	shanyao shan yao glowing star
    自然	✨	闪光	shanguang shan guang sparkles
    自然	⚡	闪电	shandian shan dian lightning bolt
    自然	💥	碰撞	pengzhuang peng zhuang collision
    自然	🌠	流星	liuxing liu xing shooting star
    自然	🌌	银河	yinhe yin he milky way
    食物	🍎	苹果	pingguo ping guo apple
    食物	🍐	梨	li pear
    食物	🍊	橘子	juzi ju zi orange
    食物	🍋	柠檬	ningmeng ning meng lemon
    食物	🍌	香蕉	xiangjiao xiang jiao banana
    食物	🍉	西瓜	xigua xi gua watermelon
    食物	🍇	葡萄	putao pu tao grapes
    食物	🍓	草莓	caomei cao mei strawberry
    食物	🍒	樱桃	yingtao ying tao cherry
    食物	🍑	桃子	taozi tao zi peach
    食物	🍍	菠萝	boluo bo luo pineapple
    食物	🥥	椰子	yezi ye zi coconut
    食物	🥝	猕猴桃	mihoutao mi hou tao kiwi
    食物	🍅	番茄	fanqie fan qie tomato
    食物	🍆	茄子	qiezi qie zi eggplant
    食物	🥑	牛油果	niuyouguo niu you guo avocado
    食物	🥦	西兰花	xilanhua xi lan hua broccoli
    食物	🥬	青菜	qingcai qing cai leafy green
    食物	🥒	黄瓜	huanggua huang gua cucumber
    食物	🌶️	辣椒	lajiao la jiao chili
    食物	🌽	玉米	yumi yu mi corn
    食物	🥕	胡萝卜	huluobo hu luo bo carrot
    食物	🧄	大蒜	dasuan da suan garlic
    食物	🧅	洋葱	yangcong yang cong onion
    食物	🥔	土豆	tudou tu dou potato
    食物	🍠	红薯	hongshu hong shu sweet potato
    食物	🥐	牛角包	niujiaobao croissant
    食物	🍞	面包	mianbao mian bao bread
    食物	🥖	法棍	fagun fa gun baguette
    食物	🧀	奶酪	nailao nai lao cheese
    食物	🥚	鸡蛋	jidan ji dan egg
    食物	🍳	煎蛋	jiandan jian dan fried egg
    食物	🥞	煎饼	jianbing jian bing pancakes
    食物	🥓	培根	peigen pei gen bacon
    食物	🍔	汉堡	hanbao han bao hamburger
    食物	🍟	薯条	shutiao shu tiao fries
    食物	🍕	披萨	pisa pi sa pizza
    食物	🌭	热狗	regou re gou hotdog
    食物	🌮	玉米饼	yumibing taco
    食物	🥗	沙拉	shala sha la salad
    食物	🍝	意面	yimian yi mian pasta
    食物	🍜	拉面	lamian la mian noodles
    食物	🍲	火锅	huoguo huo guo stew
    食物	🍣	寿司	shousi shou si sushi
    食物	🍱	便当	biandang bian dang bento
    食物	🥟	饺子	jiaozi jiao zi dumpling
    食物	🍤	炸虾	zhaxia fried shrimp
    食物	🍚	米饭	mifan mi fan rice
    食物	🍙	饭团	fantuan fan tuan rice ball
    食物	🍢	关东煮	guandongzhu oden
    食物	🍡	团子	tuanzi tuan zi dango
    食物	🍦	冰淇淋	bingqilin bing qi lin ice cream
    食物	🍰	蛋糕	dangao dan gao cake slice
    食物	🧁	纸杯蛋糕	zhibeidangao cupcake
    食物	🍭	棒棒糖	bangbangtang lollipop
    食物	🍫	巧克力	qiaokeli qiao ke li chocolate
    食物	🍿	爆米花	baomihua bao mi hua popcorn
    食物	🍩	甜甜圈	tiantianquan donut
    食物	🍪	饼干	binggan bing gan cookie
    食物	🥜	花生	huasheng hua sheng peanut
    食物	🍯	蜂蜜	fengmi feng mi honey
    食物	🥛	牛奶	niunai niu nai milk
    食物	🍵	茶	cha tea
    食物	🍷	红酒	hongjiu hong jiu wine
    食物	🍸	鸡尾酒	jiweijiu cocktail
    食物	🍹	果汁	guozhi guo zhi juice
    食物	🍻	干杯	ganbei gan bei cheers
    食物	🥤	汽水	qishui qi shui soda
    食物	🧋	奶茶	naicha nai cha bubble tea
    食物	🧊	冰块	bingkuai bing kuai ice
    食物	🥢	筷子	kuaizi kuai zi chopsticks
    食物	🍽️	餐具	cānjù can ju plate
    食物	🥄	勺子	shaozi shao zi spoon
    出行	🚗	汽车	qiche qi che car
    出行	🚕	出租车	chuzuche chu zu che taxi
    出行	🚙	越野车	yueyeche yue ye che suv
    出行	🚌	公交	gongjiao gong jiao bus
    出行	🚎	电车	dianche dian che trolley
    出行	🏎️	赛车	saiche sai che race car
    出行	🚓	警车	jingche jing che police
    出行	🚑	救护车	jiuhuche jiu hu che ambulance
    出行	🚒	消防车	xiaofangche xiao fang che fire engine
    出行	🚚	货车	huoche huo che truck
    出行	🚜	拖拉机	tuolaji tractor
    出行	🚲	自行车	zixingche zi xing che bicycle
    出行	🛵	电动车	diandongche dian dong che scooter
    出行	🏍️	摩托车	motuoche mo tuo che motorcycle
    出行	🚨	警报	jingbao jing bao alert
    出行	🚡	缆车	lache la che cable car
    出行	🚄	高铁	gaotie gao tie bullet train
    出行	🚂	火车	huoche huo che train
    出行	🚇	地铁	ditie di tie subway
    出行	🚉	车站	chezhan che zhan station
    出行	✈️	飞机	feiji fei ji airplane
    出行	🛫	起飞	qifei qi fei takeoff
    出行	🛬	降落	jiangluo jiang luo landing
    出行	💺	座位	zuowei zuo wei seat
    出行	🚀	火箭	huojian huo jian rocket
    出行	🛸	飞碟	feidie fei die ufo
    出行	🚁	直升机	zhishengji zhi sheng ji helicopter
    出行	⛵	帆船	fanchuan fan chuan sailboat
    出行	🚤	快艇	kua iting kuai ting speedboat
    出行	🚢	轮船	lunchuan lun chuan ship
    出行	⚓	锚	mao anchor
    出行	🚧	施工	shigong shi gong construction
    出行	⛽	加油站	jiayouzhan gas station
    出行	🚦	红绿灯	honglvdeng traffic light
    活动	⚽	足球	zuqiu zu qiu soccer
    活动	🏀	篮球	lanqiu lan qiu basketball
    活动	🏈	橄榄球	ganlanqiu american football
    活动	⚾	棒球	bangqiu bang qiu baseball
    活动	🎾	网球	wangqiu wang qiu tennis
    活动	🏐	排球	paiqiu pai qiu volleyball
    活动	🎱	台球	taiqiu tai qiu billiards
    活动	🏓	乒乓球	pingpangqiu ping pang qiu ping pong
    活动	🏸	羽毛球	yumaoqiu yu mao qiu badminton
    活动	🥊	拳击	quanji quan ji boxing
    活动	🥋	武术	wushu wu shu martial arts
    活动	🎣	钓鱼	diaoyu diao yu fishing
    活动	🎿	滑雪	huaxue hua xue skiing
    活动	⛸️	溜冰	liubing liu bing ice skate
    活动	🏂	单板	danban snowboard
    活动	🏄	冲浪	chonglang chong lang surfing
    活动	🏊	游泳	youyong you yong swimming
    活动	🚣	划船	huachuan hua chuan rowing
    活动	🏆	奖杯	jiangbei jiang bei trophy
    活动	🥇	金牌	jinpai jin pai gold medal
    活动	🥈	银牌	yinpai yin pai silver medal
    活动	🥉	铜牌	tongpai tong pai bronze medal
    活动	🏅	奖章	jiangzhang jiang zhang medal
    活动	🎫	门票	menpiao men piao ticket
    活动	🎪	马戏团	maxituan circus
    活动	🎭	戏剧	xiju xi ju theater
    活动	🎨	艺术	yishu yi shu art palette
    活动	🎬	电影	dianying dian ying clapper
    活动	🎤	麦克风	maikefeng microphone
    活动	🎧	耳机	erji er ji headphones
    活动	🎹	钢琴	gangqin gang qin piano
    活动	🥁	鼓	gu drum
    活动	🎷	萨克斯	sakesi saxophone
    活动	🎺	小号	xiaohao xiao hao trumpet
    活动	🎸	吉他	jita ji ta guitar
    活动	🎻	小提琴	xiaotiqin violin
    活动	🎲	骰子	shaizi shai zi dice
    活动	🎯	飞镖	feibiao fei biao target
    活动	🎳	保龄球	baolingqiu bowling
    活动	🎮	游戏	youxi you xi game
    活动	🎰	老虎机	laohuji slot
    活动	🧩	拼图	pintu pin tu puzzle
    活动	♟️	国际象棋	guojixiangqi chess
    活动	🤹	杂耍	zashua juggling
    活动	🏇	赛马	saima sai ma horse racing
    物品	⌚	手表	shoubiao shou biao watch
    物品	⌛	沙漏	shalou sha lou hourglass
    物品	⏰	闹钟	naozhong nao zhong alarm
    物品	📱	手机	shouji shou ji phone
    物品	💻	电脑	diannao dian nao laptop
    物品	⌨️	键盘	jianpan jian pan keyboard
    物品	🖥️	显示器	xianshiqi xian shi qi desktop
    物品	🖨️	打印机	dayinji da yin ji printer
    物品	🖱️	鼠标	shubiao shu biao mouse
    物品	🕹️	摇杆	yaogan yao gan joystick
    物品	💽	光盘	guangpan guang pan disk
    物品	💾	软盘	ruanpan ruan pan floppy
    物品	💿	光碟	guangdie cd
    物品	📀	DVD	dvd
    物品	📷	相机	xiangji xiang ji camera
    物品	📹	摄像机	shexiangji she xiang ji video camera
    物品	🎥	电影机	dianyingji movie camera
    物品	📞	电话	dianhua dian hua telephone
    物品	📟	传呼机	chuanhuji pager
    物品	📠	传真	chuanzhen fax
    物品	📺	电视	dianshi dian shi television
    物品	📻	收音机	shouyinji radio
    物品	🎙️	录音	liuyin studio microphone
    物品	🔋	电池	dianchi dian chi battery
    物品	🔌	插头	chatou cha tou plug
    物品	💡	灯泡	dengpao deng pao light bulb
    物品	🔦	手电筒	shoudiantong flashlight
    物品	🕯️	蜡烛	lazhu la zhu candle
    物品	🧯	灭火器	miehuoqi extinguisher
    物品	💸	飞钱	feiqian money wings
    物品	💵	美元	meiyuan dollar
    物品	💴	日元	riyuan yen
    物品	💶	欧元	ouyuan euro
    物品	💷	英镑	yingbang pound
    物品	💰	钱	qian money bag
    物品	💳	银行卡	yinhangka credit card
    物品	💎	钻石	zuanshi diamond
    物品	⚖️	天平	tianping scales
    物品	🔧	扳手	banshou wrench
    物品	🔨	锤子	chuizi hammer
    物品	⛏️	镐	gao pick
    物品	⚙️	齿轮	chilun gear
    物品	🧱	砖头	zhuantou brick
    物品	🧪	试管	shiguan test tube
    物品	🔬	显微镜	xianweijing microscope
    物品	🔭	望远镜	wangyuanjing telescope
    物品	💉	针筒	zhentong syringe
    物品	💊	药	yao pill
    物品	🩺	听诊器	tingshenqi stethoscope
    物品	🚪	门	men door
    物品	🪑	椅子	yizi chair
    物品	🛏️	床	chuang bed
    物品	🧳	行李箱	xinglixiang luggage
    物品	🛁	浴缸	yugang bathtub
    物品	🧹	扫帚	saozhou broom
    物品	🧺	篮子	lanzi basket
    物品	🧻	纸巾	zhijin toilet paper
    物品	🔑	钥匙	yaoshi yao shi key
    物品	🔒	锁	suo lock
    物品	🔓	开锁	kaisuo unlock
    符号	✅	对	dui check mark yes
    符号	❌	错	cuo cross no
    符号	❓	问号	wenhao question
    符号	❗	感叹号	gantanhao exclamation
    符号	💯	满分	manfen hundred
    符号	⚠️	警告	jinggao warning
    符号	♻️	回收	huishou recycle
    符号	💠	菱形	lingxing diamond shape
    符号	💹	涨	zhang chart
    符号	🎵	音符	yinfu yin fu music note
    符号	🎶	音符	yinlvyinfu yin lv notes
    符号	➕	加	jia plus
    符号	➖	减	jian minus
    符号	➗	除	chu divide
    符号	✖️	乘	cheng multiply
    符号	♾️	无限	wuxian infinity
    符号	💲	美元	meiyuan dollar sign
    符号	💱	汇率	huilv currency
    符号	™️	商标	shangbiao trademark
    符号	©️	版权	banquan copyright
    符号	®️	注册	zhuce registered
    符号	〰️	波浪	bolang wavy
    符号	➰	卷曲	juanqu curly
    符号	🔚	结束	jieshu end
    符号	🔙	返回	fanhui back
    符号	🔛	开启	kaiqi on
    符号	🔜	即将	jijiang soon
    符号	🔝	置顶	zhiding top
    符号	☑️	勾选	gouxuan checkbox
    符号	🔘	按钮	anniu radio
    符号	🔴	红圆	hongyuan red circle
    符号	🟠	橙圆	chengyuan orange circle
    符号	🟡	黄圆	huangyuan yellow circle
    符号	🟢	绿圆	lvyuan green circle
    符号	🔵	蓝圆	lanyuan blue circle
    符号	🟣	紫圆	ziyuan purple circle
    符号	⚫	黑圆	heiyuan black circle
    符号	⚪	白圆	baiyuan white circle
    符号	🟤	棕圆	zongyuan brown circle
    符号	🔺	上三角	shangsanjiao up triangle
    符号	🔻	下三角	xiasanjiao down triangle
    符号	🔸	小菱形	xiaolingxing small diamond
    符号	🔹	小蓝菱	xiao lan ling small blue diamond
    符号	🔶	大菱形	dalingxing large diamond
    符号	🔷	大蓝菱	da lan ling large blue diamond
    符号	🔳	方框	fangkuang square
    符号	🔲	方框	fangkuang framed square
    符号	▪️	方块	fangkuai square
    符号	▫️	白方块	bai fangkuai white square
    符号	◾	黑方块	hei fangkuai black medium square
    符号	◽	白方块	bai fangkuai white medium square
    符号	◼️	黑方框	hei fangkuang black square
    符号	◻️	白方框	bai fangkuang white square
    符号	🟥	红方	hongfang red square
    符号	🟧	橙方	chengfang orange square
    符号	🟨	黄方	huangfang yellow square
    符号	🟩	绿方	lvfang green square
    符号	🟦	蓝方	lanfang blue square
    符号	🟪	紫方	zifang purple square
    符号	⬛	黑方	hei fang black large square
    符号	⬜	白方	bai fang white large square
    符号	🟫	棕方	zongfang brown square
    符号	🔈	音量	yinliang speaker
    符号	🔉	音量	yinliang medium speaker
    符号	🔊	音量大	yinliang da loud speaker
    符号	🔇	静音	jingyin mute
    符号	📣	喇叭	laba megaphone
    符号	📢	广播	guangbo loudspeaker
    符号	💬	消息	xiaoxi speech balloon
    符号	💭	想法	xiangfa thought
    符号	🗯️	怒话	nu hua anger balloon
    符号	♠️	黑桃	heitao spade
    符号	♣️	梅花	meihua club
    符号	♥️	红桃	hongtao heart suit
    符号	♦️	方块	fangkuai diamond suit
    符号	🃏	王牌	wangpai joker
    符号	🀄	麻将	majiang mahjong
    符号	🎴	花牌	huapai flower cards
    """

    static let entries: [Entry] = {
        var result: [Entry] = []
        for line in rawData.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { continue }
            let aliases = parts[3].lowercased().split(separator: " ").map(String.init)
            result.append(Entry(category: parts[0], glyph: parts[1], name: parts[2], aliases: aliases))
        }
        return result
    }()

    private static let entriesByGlyph: [String: Entry] = {
        var map: [String: Entry] = [:]
        for entry in entries where map[entry.glyph] == nil { map[entry.glyph] = entry }
        return map
    }()

    private static let featuredGlyphs: [String] = [
        "😀", "😂", "🥰", "😍", "😎", "🤔", "😭", "😡", "👍", "👏", "🙏", "🤝",
        "👌", "✌️", "💪", "❤️", "💔", "🌹", "🎉", "🎂", "🎁", "☕", "🍺", "☀️",
        "🌙", "⭐", "🌈", "🔥", "🐶", "🐱", "🐼", "🍻", "🎵", "✅", "❌", "💯"
    ]

    /// 按类别取表情（保持数据里的顺序）。
    static func glyphs(in category: String) -> [String] {
        entries.filter { $0.category == category }.map(\.glyph)
    }

    /// 表情及其名称/别名（供无障碍标签或 UI 提示）。
    static func info(for glyph: String) -> Entry? {
        entriesByGlyph[glyph]
    }

    /// 搜索：别名全等 > 别名前缀 > 别名包含 > 中文名全等/包含。结果按分数降序、原始顺序稳定排序并去重。
    static func search(_ query: String, limit: Int = 20) -> [String] {
        guard limit > 0 else { return [] }
        let normalized = normalize(query)
        guard !normalized.isEmpty else { return [] }
        var scored: [(glyph: String, score: Int, order: Int)] = []
        var seen = Set<String>()
        for (index, entry) in entries.enumerated() {
            guard seen.insert(entry.glyph).inserted else { continue }
            var best = 0
            for alias in entry.aliases {
                if alias == normalized {
                    best = max(best, 400)
                } else if alias.hasPrefix(normalized) {
                    best = max(best, 320 - min(80, alias.count - normalized.count))
                } else if alias.contains(normalized) {
                    best = max(best, 180)
                }
            }
            let name = normalize(entry.name)
            if name == normalized {
                best = max(best, 380)
            } else if !name.isEmpty, name.hasPrefix(normalized) {
                best = max(best, 300)
            } else if !name.isEmpty, name.contains(normalized) {
                best = max(best, 160)
            }
            if best > 0 { scored.append((entry.glyph, best, index)) }
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.order < $1.order
        }
        return scored.prefix(limit).map(\.glyph)
    }

    static func recentGlyphs(defaults: UserDefaults = .standard) -> [String] {
        let stored = defaults.stringArray(forKey: recentsDefaultsKey) ?? []
        var seen = Set<String>()
        return stored.filter { entriesByGlyph[$0] != nil && seen.insert($0).inserted }
    }

    static func recentsOrDefaults(defaults: UserDefaults = .standard) -> [String] {
        let recent = recentGlyphs(defaults: defaults)
        return recent.isEmpty ? featuredGlyphs : recent
    }

    static func recordRecent(_ glyph: String, defaults: UserDefaults = .standard) {
        guard entriesByGlyph[glyph] != nil else { return }
        var list = recentGlyphs(defaults: defaults)
        list.removeAll { $0 == glyph }
        list.insert(glyph, at: 0)
        if list.count > maxRecents { list = Array(list.prefix(maxRecents)) }
        defaults.set(list, forKey: recentsDefaultsKey)
    }

    /// 判断一段文本是否是表情（用于候选栏字体放大、跳过把表情写进中文词库学习）。
    static func isEmojiGlyph(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var sawEmoji = false
        for scalar in text.unicodeScalars {
            if scalar.value == 0xFE0F { return true }
            if scalar.properties.isEmojiPresentation { sawEmoji = true }
            else if scalar.properties.isEmoji && scalar.value > 0x2000 { sawEmoji = true }
        }
        return sawEmoji
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}
