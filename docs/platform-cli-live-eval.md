# 平台 CLI 服务端免登录实测

结论：**目前没有候选通过“服务端免登录、分页到底、字段完整”的替换门槛。B站后续优先试点 `tamnd/bilibili-cli`；知乎本轮不采用 CLI。** 保留现有 Codex 浏览器采集，不能把本次部分列表写成完整历史，或把风控后的空增量当作成功。

## 环境与边界

先阅读 `/tmp/platform-cli-eval-report.md`，再实际安装和请求。本报告任务日期为 2026-11-04；服务器实际 `date -u` 与响应记录为 **2026-11-03 17:54–17:57 UTC**，以下时间以实际运行记录为准。测试在任务指定服务器的现有终端完成：系统 hostname/Tailscale self 均为 `cherry-lite`（旧文档称 cherry-lite-ts）。

所有候选源码、二进制、Python venv、测试脚本和响应放在 `/tmp/cli-eval`，没有向项目安装依赖、修改应用、访问数据库或调整生产服务。Go 使用隔离的 XDG 配置/数据/缓存目录，Python 测试入口把 `Path.home()` 定位到空的 `/tmp/cli-eval/isolated/home`；相关 Cookie 环境变量均不存在。没有登录、扫码、读取用户 Chrome Cookie、打开现有浏览器或生成登录二维码。可选小红书不测：五个现有目标没有小红书作者，不用无关样本代替指定作者验收。

目标直接来自仓库 [五源验收 JSON](codex-five-source-acceptance.json) 与[验收说明](codex-five-source-acceptance.md)，不使用示例账号：

| 平台 | 作者 | creator ID / 页面 |
| --- | --- | --- |
| B站 | 玄离199 | `67079745`；`https://space.bilibili.com/67079745/video` |
| B站 | Git源宝 | `38061207`；`https://space.bilibili.com/38061207/video` |
| 知乎 | yahah | `yahah-97`；`https://www.zhihu.com/people/yahah-97/activities` |
| 知乎 | 奇迹的闪光迪迦 | `91-53-41-34`；`https://www.zhihu.com/people/91-53-41-34/activities` |
| 知乎 | DeepSeek | `deepseek-75`；`https://www.zhihu.com/people/deepseek-75/activities`；已有浏览器证据确认机构页会转至同 slug 的 `/org/` |

## 实测结果

“可达”是本轮返回的唯一内容 ID 数，**不是网站全部可达范围的上界**。遇风控不继续尝试绕过或补 Cookie；知乎首次发现本地认证门槛后停止整个 CLI，其余作者仅做独立匿名页面 GET。

| CLI | 作者 | 免登录与退出状态 | 本轮分页、唯一条数 / 接口声明总数 | 本轮最旧内容 UTC | 命令耗时 |
| --- | --- | --- | --- | --- | ---: |
| tamnd Go v0.3.0 | 玄离199 | 前3页成功；第4页 risk control；exit 2 | 90 / 197；未到终点 | `2024-11-21T10:00:00+00:00`；`BV1FJUUYNEzY` | 10.555 s |
| tamnd Go v0.3.0 | Git源宝 | 第1页成功；第2页 risk control；exit 2 | 30 / 210；未到终点 | `2026-06-22T05:59:10+00:00`；`BV1po7P6aE3v` | 6.388 s |
| public-clis Python v0.6.2 | 玄离199 | 第2页 HTTP 412；**exit 0 / ok=true**，stderr 警告 | 50 / 197；未到终点 | `BV1JUKzzyEMk`；补充公开详情核对为 `2025-06-29T03:00:00+00:00` | 13.960 s |
| public-clis Python v0.6.2 | Git源宝 | 第2页 HTTP 412；**exit 0 / ok=true**，stderr 警告 | 50 / 210；未到终点 | `BV1eSrYBpEMv`；补充公开详情核对为 `2026-01-12T11:33:03+00:00` | 14.317 s |
| BAIGUANGMEI Python v0.2.4 | yahah | 本地 `Not authenticated — run zhihu login`；exit 1；0 HTTP 请求 | 未取列表 / 未知；不是作者0条 | 未取得 | 0.410 s |
| BAIGUANGMEI Python v0.2.4 | 奇迹的闪光迪迦 | 同一认证前置条件；按要求停止，未运行该作者命令 | 未测 / 未知 | 未取得 | 不适用 |
| BAIGUANGMEI Python v0.2.4 | DeepSeek | 同一认证前置条件；按要求停止，未运行该作者命令 | 未测 / 未知 | 未取得 | 不适用 |

**与作者页面总数的比较仍不可验证。** 两个 B站匿名页面都 HTTP 200（各 10,155 bytes），HTML 有正确作者名/标题，但只是应用壳，没有可核对的投稿总数；没有启动或使用登录浏览器补测。表中的 197 / 210 是 Python 正常首屏响应 `data.page.count`，不是页面 DOM 显示数，也不是独立证明。三个知乎匿名活动页均 HTTP 403（各 674 bytes；0.056 / 0.066 / 0.061 s），无法取得回答、文章或活动总数。已有应用里的 10、10、13、12、4 条是历史验收集合，不能当页面总数。

Go 输出已带部分 JSONL 数据后仍返回失败，包装器必须同时处理 stdout 和退出码；不能丢掉失败状态而提交成功。其错误只报告 `risk control ... supply a logged-in cookie ... [api.bilibili.com/x/space/wbi/arc/search]`，没有暴露原始 HTTP 状态/业务码；本报告不擅自把它写为明确的 412 或 -352。Python 请求日志确认第二次 `/x/space/wbi/arc/search` 请求之后失败，CLI stderr 明确网络状态码 412；`nav` 的 -101 是匿名状态，不妨碍随后首屏列表成功。

## 登录、分页与速率

- Go 无需 API key，自动取得匿名 buvid、WBI key；本次没有 SESSDATA。失败后工具提示可提供登录 Cookie（`--cookie` / `--cookie-file`），但没有验证登录后可消除风控。`--limit 0` 确实表示不限条数，默认每页30，代码按空列表或 `page * page_size >= count` 结束；本轮两次均提前风控中断。
- Python `user-videos` 明确传 `credential=None`，本次不调用认证或浏览器提取函数。`--max 1000` 意图回溯全部，实际每页50；源码还有 **最多20页** 的硬上限，不能称无限分页。第二页失败被捕获后 `break`，返回先前列表，CLI 继续输出成功。该工具其他功能支持 SESSDATA 等持久凭据、浏览器提取和二维码；本次没有调用这些入口，也未验证 Cookie 能解锁分页。
- 知乎 `_get_client()` 在构造 HTTP client 前要求持久凭据；配置必需键为 `z_c0`、`_xsrf`、`d_c0`。无凭据直接退出，按任务约束停止。源码中的 `user-answers` / `user-articles` 只是把 `--limit` 传给**单次请求**，没有自动追踪 `paging.next/is_end`，CLI 不暴露 offset；底层 client 虽有 offset 参数，也不能据此声称 CLI 会翻到底。两类列表不覆盖现有活动源中的想法、转发等内容。
- 所有实测平台请求保持至少2秒间隔。Go 设置 `--rate 2100ms --workers 1 --retries 0 --no-cache --timeout 15s`，源码节流涵盖匿名初始化与分页；按调用路径推算两个作者分别6、4个请求，共10个（非抓包计数）。Python 在临时 harness 的 aiohttp/requests 请求入口强制2.1秒间隔、45次预算；两次有效测试各7个 HTTP 请求，日志最小间隔分别 2.10005 / 2.09997 s，共14个。未观测429，不代表已测出限流阈值；没有提高频率或压力测试。
- Python 初次 harness 过严，只允许 GET，分别在取得匿名 spi 后拦截 SDK 的匿名设备激活 POST；这两次是**评估脚本自身失败，不是站点失败**，耗时与内容不计有效表。查清 SDK 后仅放行 `api.bilibili.com/x/internal/gaia-gateway/ExClimbWuzhi` 与匿名 ticket 初始化 POST，仍禁止内容/账户操作，再运行上表有效测试；有效运行实际只发设备激活 POST。包含初次失败也仅16个 Python CLI HTTP 请求，远低于每 CLI 约50次上限。
- 独立诊断另有5个匿名作者页 GET、2个公开视频详情 GET；均逐次间隔2.1秒，无登录。详情仅核对 Python 列表末条的发布时间和作者，不算 CLI 已输出这些字段，也不算继续翻页。

本轮受控低频已经出现分页风控；10.6秒或14秒得到部分列表，不能用来估计抓完整197/210条的耗时。知乎0.410秒只是本地拒绝耗时，不能当接口性能。

## FeedItem 字段映射

实际合同见 `myrss/agent_contract.py` 的 `FeedItem`：title、author 非空；published_at 必须有时区；summary/url/platform_item_id/content_type 必填，cover_image_url 可空。当前合同还支持可选 content_html/content_extent。下表 Go/Python B站均依据**实际 JSON 输出**；知乎一列只说明源码意图，未取得任何真实列表或正文。

| FeedItem | tamnd/bilibili-cli 实际 | public-clis/bilibili-cli 实际 | BAIGUANGMEI/zhihu-cli 源码意图（未实证） |
| --- | --- | --- | --- |
| title | `title`，非空 | `title`，非空 | 回答取 `question.title`；文章取 `title` |
| published_at（含tz） | `pubdate` 为 Unix秒，转换为 UTC aware ISO8601；`pubdate_text` 不带tz，不能直接用 | **规范化输出完全缺失** `created/pubdate`；需修适配层保留原始时间 | 列表请求 `created_time`；回答详情亦请求 `created_time`；须核对文章真实发表字段，不能用 updated 时间替代 |
| author | `owner_name`，实测与指定作者相符；`owner_mid` 可留原生身份 | `owner.name` / `owner.id` **均空**；规范化函数只看 owner 对象，漏掉列表顶层 `author/mid` | 理应从真实 `author.name` 取，不可盲填订阅源；转发尤其须核实 |
| summary | `description`；本轮最长255字符，部分在句中截止，不能当完整视频简介 | `description`；同样是列表简介，可能截断 | `excerpt`（若有）或从 `content` 派生；没有实测证据 |
| url | `url`，标准视频URL | `url`，标准视频URL | 回答需验证/构造公开 question/answer URL，文章 `https://zhuanlan.zhihu.com/p/{id}`；API URL 不可直接展示 |
| platform_item_id | `bvid`；应与平台/类型联合去重 | `id` / `bvid`；非空 | `id`，须按 answer/article/pin 区分命名空间 |
| content_type | 包装器明确设 `video`，不能直接拿 `type_id`（分区）代替 | 包装器设 `video` | 包装器按查询类型设 `answer` / `article`；不等价于 activities |
| cover_image_url | `cover_url`，实测为 http 图片；按契约/图片代理规则处理 | **输出缺失** `pic/cover`；需保留原始 pic 或取详情 | 可能 `image_url` 或正文首图，未验证 |
| content_html / 全文 | 视频列表不含完整详情或正文；描述不保证完整，不可填 full | 同左；详情命令 normalize 也不能修复列表缺失的全部字段 | client 的回答/文章列表 include 请求 `content`，回答详情也请求 `content`；CLI 原样 JSON 可能保留HTML，但**全文、图片、付费/折叠内容和完整性均未验证** |

Go 示例：`pubdate=1793444087` 应转换为 `2026-10-31T10:54:47+00:00`，不要把不带tz的 `2026-10-31 18:54:47` 当UTC。`fetched_at` 是抓取时间，绝不能代替发表时间。Python `normalize_video_summary()` 源码及真实数据同时证明发布时间/封面缺失、作者空：直接转换会违反 FeedItem，而不是可用空字符串或当前时间补齐的小问题。

## 维护与许可证（本次实际检出的默认分支 HEAD）

| 仓库 | 安装版本 / 锁定提交 | 最后提交时间（原时区） | 许可证与维护判断 |
| --- | --- | --- | --- |
| [tamnd/bilibili-cli](https://github.com/tamnd/bilibili-cli) | release v0.3.0；`877663c6998eda2712025201ddbf8816c12d1c0c`；binary version匹配877663c | 2026-08-19T08:18:16+07:00 | 实际 LICENSE 为 Apache-2.0；距实际测试日约76天。Go模块要求1.26.6；服务器无Go，因此使用官方linux_amd64 release二进制 |
| [public-clis/bilibili-cli](https://github.com/public-clis/bilibili-cli) | 本地源码安装0.6.2；`dbe28551930df43b633baa52e9639832aeada967`；SDK `bilibili-api-python==17.4.2` | 2026-03-14T20:23:47+08:00 | 实际 LICENSE 为 Apache-2.0；约234天无新提交；项目标记Alpha，SDK依赖下界未锁，分页与字段缺陷需承担维护 |
| [BAIGUANGMEI/zhihu-cli](https://github.com/BAIGUANGMEI/zhihu-cli) | 本地源码安装pyzhihu-cli 0.2.4；`8e32b99e1883eaa0842653993618937a262817b6` | 2026-05-04T09:26:02+08:00 | 实际 LICENSE 为 Apache-2.0；约183天无新提交；项目标记Alpha，本次止于登录门槛 |

这些日期由网络浅克隆后的 `git log -1 --format='%H %cI'` 取得；不是网页搜索索引日期，也不是最近 issue/release 日期。Go GitHub latest release API 为 v0.3.0，下载包 SHA256 `8b3e113e4f1d7ca95b6afbaeb552e6d71dcf4b7a66abf7739a6e704655d86b6f` 与官方 checksums.txt 一致。Python 依赖清单留在 `/tmp/cli-eval/dependencies.txt`；本轮未评估依赖许可证全集。维护时间和许可证只能作为采用条件的一部分，不能证明线上可用性。

源码复核入口：[Go分页](https://github.com/tamnd/bilibili-cli/blob/877663c6998eda2712025201ddbf8816c12d1c0c/bili/user.go)、[Python分页及错误处理](https://github.com/public-clis/bilibili-cli/blob/dbe28551930df43b633baa52e9639832aeada967/bili_cli/client.py)、[Python字段归一](https://github.com/public-clis/bilibili-cli/blob/dbe28551930df43b633baa52e9639832aeada967/bili_cli/payloads.py)、[知乎认证和单页命令](https://github.com/BAIGUANGMEI/zhihu-cli/blob/8e32b99e1883eaa0842653993618937a262817b6/zhihu_cli/commands/user.py)、[知乎字段请求](https://github.com/BAIGUANGMEI/zhihu-cli/blob/8e32b99e1883eaa0842653993618937a262817b6/zhihu_cli/client.py)。

## 采用建议与 Codex 对照

| 平台 | 推荐 | 相对现有 Codex 浏览器采集的取舍 |
| --- | --- | --- |
| B站 | **候选优先 Go，当前不切主采集器。** 先定位匿名翻页风控及255字符列表简介边界；包装器须保留部分失败、规范化UTC、按BV去重并在需要时补公开详情 | Go已实测取得核心字段，进程简单、无模型生成误差；但历史只到90/197与30/210，完整简介未证。Codex已有两个作者各10条的作者、时间、真实视频简介验收，继续承担详情读取和fallback |
| 知乎 | **本轮无可采用CLI，维持Codex。** BAIGUANGMEI仅保留为未来明确授权登录环境的研究候选 | CLI强制登录、用户命令单页且缺活动/转发覆盖；无全文可用性实证。Codex已有49条跨五源的验收，其中知乎包含想法/转发，具备实际作者与正文观察证据，但仍受模型预算、页面变化、登录状态影响 |

现有 Codex 数据来自仓库已有[五源验收](codex-five-source-acceptance.md)及[生产验收记录](codex-production-rollout.md)，本轮没有重新运行模型或 Chrome。其49条是有界现有条目集合，48条有可信简介、45条有可信发表时间，不能称已取得全站历史。旧验收36次模型运行中26次 succeeded，最长372.053秒；与本轮CLI几秒到十几秒的**部分列表**工作量不同，不计算“快N倍”。保留Codex不等于承诺其全量完整性。

若后续引入确定性采集器，应先验收分页自然结束、唯一ID计数与作者页总数差异、首尾时间及真实完整详情；以 `(platform, content_type, native_id)` 去重。遇412/403/risk必须失败或partial并保留覆盖范围，不推进成功水位；尤其需要修复Python的“第二页失败仍ok=true”语义。现阶段不引入自动借用浏览器Cookie的桥接，也不因工具支持登录就假定登录态稳定。

## 复现与证据

仅文档进入Git。服务器 `/tmp/cli-eval/results/` 留存四次有效B站命令的stdout/stderr/退出码/耗时、知乎本地拒绝、Python逐请求路径与时间、五个匿名页面、两个末条详情核对；临时材料不是持久归档承诺。有效命令为：

```sh
/tmp/cli-eval/bin/bili user 67079745 --videos --limit 0 --rate 2100ms \
  --retries 0 --workers 1 --timeout 15s --no-cache -o jsonl
/tmp/cli-eval/bin/bili user 38061207 --videos --limit 0 --rate 2100ms \
  --retries 0 --workers 1 --timeout 15s --no-cache -o jsonl
/tmp/cli-eval/venv/bin/bili user-videos 67079745 --max 1000 --json
/tmp/cli-eval/venv/bin/bili user-videos 38061207 --max 1000 --json
/tmp/cli-eval/venv/bin/zhihu user-answers yahah-97 --json
```

上述Go命令由测试runner注入空XDG目录；Python命令必须通过本轮 `PYTHONPATH=/tmp/cli-eval/harness` 的隔离/节流入口运行，不能在用户默认配置下直接照抄。harness只做独立配置定位、请求节流、计数、匿名初始化白名单及响应状态记录，不改CLI的字段转换、分页参数、返回结果或错误处理。表中延迟包含进程启动及强制节流，不是单API响应延迟。
