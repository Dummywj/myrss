# Translation proper-noun prompt validation

Branch: `fix/server-translation-proper-nouns`, from `origin/main` `37db15493bf8ec93934fbe08478d67f2d8814dd6`, independent of Part A.

`PROPER_NOUNS_PROMPT` contains the supplied rule with the coordinator-approved Chinese-name exception documented below, appended to `TITLE_PROMPT`, `SUMMARY_PROMPT`, and `SYSTEM_PROMPT`. Existing JSON contracts, validators and Chinese spacing rules are unchanged. This change does not reject translations based on terminology and does not retranslate existing articles.

Validation: full `.venv/bin/pytest -q --tb=short` passed **639 tests** in **119.97s**, using the separate `myrss_proper_nouns_test` database; `.venv/bin/ruff check myrss tests migrations` and `git diff --check` passed. The only pytest warning is the existing Starlette/httpx deprecation.

Live acceptance used the configured real Haiku through temporary branch `translation.py` and a one-off script inside the existing worker container. Five source samples and existing translations were read using the app's SQLAlchemy `Session` with `SET TRANSACTION READ ONLY`, then the session was rolled back before model calls. Titles used `translate_titles` and paragraphs used the existing marker preparation, translation and validation path with `sender=request_batch_haiku`, bypassing database budget reservations and storage. No DB rows were changed, and no services were restarted/rebuilt/deployed. Temporary script/module copies were removed from host and container after the check.

These are input-article and model-output samples for prompt acceptance, not independent verification of the articles' claims. Existing production translations below remain stored unchanged. A prompt-only rule is model guidance; it does not guarantee every name choice in future output.

## Titles


Article `a7ef4cc99aaf4a8f89fa6247b574d16b`

- Original: The Only Thing Nathan Fielder Won’t Show
- Before (stored production): 内森·菲尔德唯一不肯展示的东西
- After (new Haiku output): Nathan Fielder 唯独不肯展示的东西


Article `0f66a6599b03467885fb28204cfbe952`

- Original: Nvidia and the World Without Jensen
- Before (stored production): 英伟达与没有黄仁勋的世界
- After (new Haiku output): 英伟达与没有 Jensen 的世界


Article `35d765e7e84b46c2b89102e8b10cb0b9`

- Original: How Anthropic teams use Claude Code
- Before (stored production): Anthropic 团队如何使用 Claude Code
- After (new Haiku output): Anthropic 团队如何使用 Claude Code


## Paragraphs


Article `19dea34048ac44d8bfa2c854060f0001`, Early progress on accelerating drug development with Claude, block `31`

Original:

In addition to our work with these partners, we’ve begun to run some research programs ourselves. We’ve acquired Mithril Medicine, a one-person company that has been developing treatments for two rare forms of muscular dystrophy. Its founder, Cody Tranbarger, used Claude to organize contracts, logistics, and experiments with 11 external labs, and delegated many other aspects of Mithril’s operations to Claude. As a result, Mithril took a possible treatment for one form of muscular dystrophy from an idea to promising results in mice in less than 18 months. Now at Anthropic, Cody is continuing this research, and plans to start several new programs. If his drug candidates continue to hold up, we expect a drug to be ready to start clinical trials in humans as soon as late 2028. Read more and see our technical report.

Before (stored production):

除了与这些合作伙伴的合作，我们还开始自行开展一些研究项目。我们收购了 Mithril Medicine，这是一家一人公司，一直在开发针对两种罕见肌营养不良症的治疗方法。其创始人 Cody Tranbarger 使用 Claude 来组织合同、物流以及与 11 个外部实验室的实验，并将 Mithril 运营的许多其他方面委托给 Claude。结果，Mithril 在不到 18 个月的时间里，将一种肌营养不良症的可能治疗方法从想法推进到小鼠身上取得有希望的结果。现在在 Anthropic，Cody 正在继续这项研究，并计划启动几个新项目。如果他的候选药物继续表现良好，我们预计最早在 2028 年底就有药物准备好开始人体临床试验。阅读更多并查看我们的技术报告。

After (new Haiku output):

除了与这些合作伙伴的合作，我们也开始自行开展一些研究项目。我们收购了 Mithril Medicine，这是一家只有一个人的公司，一直在研发两种罕见肌营养不良症的治疗方法。其创始人 Cody Tranbarger 借助 Claude 统筹合同、物流以及与 11 家外部实验室的实验安排，还把 Mithril 运营中的许多其他事务交给 Claude 处理。结果，Mithril 在不到 18 个月的时间里，将一种肌营养不良症的潜在疗法从构想推进到了小鼠实验中的积极结果。如今，Cody 加入 Anthropic 后继续这项研究，并计划启动几个新项目。如果他的候选药物持续表现良好，我们预计最早在 2028 年底就能让一款药物进入人体临床试验阶段。阅读更多内容，并查看我们的技术报告。


Article `f9457d5c54cd4c65a4187de95538cc9e`, The Parents Who Never Stop Tracking Their Kids, block `22`

Original:

Then, in 2015, Apple made a software change that may have done more to normalize location tracking than anything else: The company began shipping iPhones preloaded with Find My Friends, allowing people to share their location with one another. As the name implies, the app was not originally created for families, but it’s since become a default option for parents tracking their kids. (The app merged with Find My iPhone in 2019 to become just Find My.) Life360, which launched in 2008 after one of its founders saw families trying to find one another in Hurricane Katrina’s chaotic aftermath, has taken off in recent years too. Its monthly active users have quadrupled since 2020, with revenue totaling almost half a billion dollars last year. These are the two most popular location-tracking apps. Both are effortless to use.

Before (stored production):

2015 年，苹果做出一项软件改动，它或许比其他任何举措都更能让位置追踪变得司空见惯：公司开始出货时就在 iPhone 上预装“查找我的朋友”，允许人们彼此分享位置。正如其名字所示，这款应用最初并非为家庭设计，但它后来已成为家长追踪孩子的默认选项。（该应用于 2019 年与“查找我的 iPhone”合并，统一称为“查找”。）Life360 于 2008 年推出，其创始人之一在卡特里娜飓风的混乱余波中，看到家人彼此失散、四处寻找，于是有了这款应用。近年来，它同样发展迅猛：月活跃用户自 2020 年以来增至四倍，去年营收总计接近五亿美元。这是最受欢迎的两款位置追踪应用，而且使用起来都毫不费力。

After (new Haiku output):

随后在 2015 年，苹果推出的一项软件改动，可能比其他任何举措都更能让位置追踪变得司空见惯：这家公司开始在出厂的 iPhone 上预装 Find My Friends，让用户之间可以互相共享位置。顾名思义，这款应用最初并非为家庭设计，但如今它已成为家长追踪孩子行踪的默认选择。（该应用于 2019 年与 Find My iPhone 合并，统一为 Find My。）Life360 成立于 2008 年，其创始人之一目睹了卡特里娜飓风过后一片混乱之中家人们四处寻找彼此的情景，由此萌生了这款应用。近年来，它同样迅速走红。自 2020 年以来，其月活跃用户数已翻了两番，去年营收总额接近五亿美元。这两款是最受欢迎的位置追踪应用，而且使用起来都毫不费力。

## Review: widely established Chinese names

The coordinator supplied this exact replacement for the people-name sentence:

> Keep people's names in their original spelling, unless the person is widely known in Chinese media by a Chinese name (for example 黄仁勋, 苏姿丰, 张一鸣); then use that Chinese name.

Only that sentence and its test changed; the prompt remains shared by titles, summaries and full articles, and the existing contracts and validators remain intact. The three-title/two-paragraph section above records the first prompt version; this review reran only the requested title through real Haiku with a temporary module overlay and a read-only DB session.

- Original: Nvidia and the World Without Jensen
- Before (stored production): 英伟达与没有黄仁勋的世界
- Before (first prompt version): 英伟达与没有 Jensen 的世界
- After (revised prompt, real Haiku): 英伟达与没有黄仁勋的世界

Translation tests: **51 passed** in **3.84s** on `myrss_proper_nouns_test`; Ruff and diff check passed. The full **639-test** run above applies to the base proper-noun change; the sentence-only review reran the affected translation suite. No stored article was changed, and temporary files were removed.
