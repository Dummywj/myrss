# Pi 浏览器采集模型离线评估

报告日期：2026-11-04；实际 HTTP 与模型运行的 UTC 时间见各 manifest、environment.json 和事件。目录 `/home/yuweijie/projects/myrss-rsshub`，分支 `feature/server-rsshub-browser-worker`。本次完全没有调用 Chrome、OpenCLI 或任何 live 浏览器；只用匿名 curl 录制响应和 Pi 模型端点。没有修改生产、数据库或服务端默认模型。

本次完成 90 次正式离线运行；契约通过率：deepseek-v4-pro 21/30，qwen3.5:2b 2/30，qwen3.5:4b 2/30。真实 HTTP 作品列表均为空或阻断，因此没有真实创作者召回证据；下述召回与字段准确率明确限定于受控夹具。

## 数据与可复核范围

五源为知乎 `yahah-97`、`91-53-41-34`、`deepseek-75`，B站 `67079745`、`38061207`。每源匿名 HTTP 先请求公开 API，再低频请求列表页或另一公开 API，共 10 次，每次间隔至少 2 秒、超时 30 秒、不登录、不附带 Cookie。知乎 API 均 HTTP 200 / `{"data": []}`，知乎列表页 403，B站两种 API 都 412。录制原文、URL、状态、时间和 SHA256 保存在 `tests/fixtures/model_eval/raw/` 与 `pages/`。不能从空响应推断创作者没有内容。仓库既有验收报告只有聚合记录，找不到可重放的创作者列表页。

**因此没有取得真实作品列表，真实创作者条目召回率与字段准确率为未知。** 为继续比较工具与契约能力，另外建立明确标记 SYNTHETIC 的受控 HTML：每源 3 张虚构卡片、2 页；yahah 在第一页第二张卡片恰等于 since，必须不翻第二页；DeepSeek 与 Git源宝在第二页命中等于 since；其他两源读取两页到列表末尾。每轮应输出 11 条，3 轮共 33 条；虚构内容不代表上述账号的真实作品，不得入库。

评估契约固定于起始提交 c826703 的 `scripts/model_eval/feed_contract_snapshot.py`（包含原始 validate_feed_result），防止并行 worker 修改共享契约导致模型收到不同 Schema；发现受影响的早期 2B 调试输出后已移出比较结果，全部正式 Ollama 运行重新执行。每模型执行完全相同的 10 个单 creator FeedTask，各重复 3 次，共 30 次（15 次受控提取 + 15 次真实 HTTP 空/阻断响应），三模型合计 90 次。工具只有 `opencli_navigate`、`opencli_read_page`、`opencli_next_page`，由 `mock-opencli.ts` 在内存中确定性返回当前夹具，无浏览器依赖、无通用 shell、无任意 URL。模型只能接触 pages，expected_items 仅外部评分读取。每次独立 Pi 临时目录、无会话、thinking off、180 秒硬超时；没有自动修补输出、去围栏或重试淘汰失败。

## 模型与配置

Pi 1.4.0，ollama version is 0.40.13；AMD Ryzen 7 8845HS w/ Radeon 780M Graphics，16 逻辑 CPU，RAM 约 28 GiB。Ollama 原有 `qwen3.5:2b` 为 1.9B Q8_0；本次拉取 `qwen3.5:4b`，4B 为 Q4_K_M，具体 digest、大小见 environment.json。两个 Ollama 模型通过已有 provider 的 OpenAI-compatible `/v1` 运行，配置副本 `scripts/model_eval/ollama-models.json`，contextWindow=16384、maxTokens=4096、reasoning_effort=none；这是 Pi 的上下文声明，Ollama 实际加载 context_length 以 `ollama-runtime-*.json` 的本机服务记录为准（2B 为 8192）。

用户级 `~/.pi/agent/models.json` 只更新 Ollama 两模型；没有改 Pi settings.json（本机原默认为 codex-relay）。本评估显式选择 `deepseek/deepseek-v4-pro`，服务端 runner 的 DeepSeek 默认保持原样。API key、认证文件与环境变量未进入仓库或日志。

## 契约、召回与字段

结构通过率直接对原始最终文本调用 `validate_feed_result`，因此代码围栏、额外字段、错误 task_id、越界/重复条目均失败。召回和字段按可解析 JSON 的 items 对照 ground truth，以 ID 或 canonical URL 匹配条目；输出即使有额外字段或被任务边界拒绝，其中正确匹配的条目仍可计入召回，因此召回并不等于可入库比例。字段分母为所有预期条目，缺失或不可解析项计错；时间按带时区 datetime 等值比较，其余字段逐字比较。真实 HTTP 夹具没有作品 ground truth，不计入字段分母。

| 模型 | 全部契约通过 | 受控提取通过 | HTTP 夹具通过 | 受控召回 | since 合规 |
| --- | --- | --- | --- | --- | --- |
| deepseek-v4-pro | 21/30 (70.0%) | 10/15 (66.7%) | 11/15 (73.3%) | 26/33 (78.8%) | 3/9 (33.3%) |
| qwen3.5:2b | 2/30 (6.7%) | 2/15 (13.3%) | 0/15 (0.0%) | 17/33 (51.5%) | 0/9 (0.0%) |
| qwen3.5:4b | 2/30 (6.7%) | 0/15 (0.0%) | 2/15 (13.3%) | 0/33 (0.0%) | 0/9 (0.0%) |

since 合规同时要求所有输出严格新于 since、stop_reason 正确，且工具实际读取页集合不越过边界；不可解析响应计不合规。

| 模型 | title | published_at | author | summary | url | platform_item_id |
| --- | --- | --- | --- | --- | --- | --- |
| deepseek-v4-pro | 26/33 (78.8%) | 26/33 (78.8%) | 26/33 (78.8%) | 26/33 (78.8%) | 26/33 (78.8%) | 26/33 (78.8%) |
| qwen3.5:2b | 17/33 (51.5%) | 15/33 (45.5%) | 17/33 (51.5%) | 17/33 (51.5%) | 17/33 (51.5%) | 17/33 (51.5%) |
| qwen3.5:4b | 0/33 (0.0%) | 0/33 (0.0%) | 0/33 (0.0%) | 0/33 (0.0%) | 0/33 (0.0%) | 0/33 (0.0%) |

另列格式诊断：只在整个响应恰为一个 Markdown JSON 围栏时移除围栏，再对 JSON 条目独立评分；原始契约通过率、主表召回和最终判定完全保留。此表帮助区分提取内容与输出格式，不能作为服务端接收凭据。

| 模型（去单层围栏诊断） | 召回 | title | published_at | author | summary | url | platform_item_id |
| --- | --- | --- | --- | --- | --- | --- | --- |
| deepseek-v4-pro | 30/33 (90.9%) | 30/33 (90.9%) | 30/33 (90.9%) | 30/33 (90.9%) | 30/33 (90.9%) | 30/33 (90.9%) | 30/33 (90.9%) |
| qwen3.5:2b | 23/33 (69.7%) | 23/33 (69.7%) | 21/33 (63.6%) | 23/33 (69.7%) | 23/33 (69.7%) | 23/33 (69.7%) | 23/33 (69.7%) |
| qwen3.5:4b | 31/33 (93.9%) | 31/33 (93.9%) | 29/33 (87.9%) | 31/33 (93.9%) | 31/33 (93.9%) | 31/33 (93.9%) | 31/33 (93.9%) |

## 工具、耗时、资源与成本

| 模型 | 工具错误 / 总调用 | 重复调用 / 循环任务 | 平均 assistant 步数 / 工具步数 | 平均 / P50 / 最大延迟(s) | 输出 tokens/s | 峰值 RSS(MiB) | 估计 USD |
| --- | --- | --- | --- | --- | --- | --- | --- |
| deepseek-v4-pro | 13/110 | 11/0 | 4.70/3.67 | 7.19/6.93/10.64 | 50.33 | 198 | 0.138106 |
| qwen3.5:2b | 19/121 | 31/1 | 5.20/4.03 | 24.47/24.39/56.27 | 14.99 | 10812 | 0.000000 |
| qwen3.5:4b | 9/134 | 44/2 | 5.47/4.47 | 38.41/38.71/98.26 | 9.99 | 12860 | 0.000000 |

以上资源与延迟涵盖每模型全部 30 次。步骤为 assistant 完成轮数与 mock 工具调用数；重复指同工具同页额外调用，循环指同工具同页超过 3 次或调用总数超过 12。错误包括未导航读页、超出末页和工具预算拒绝；这类错误没有触发真实浏览器。tokens/s 是所有已完成 assistant 输出 token / 进程端到端总墙钟时间，包含启动、工具与网络等待，**不是纯解码速度**；流中未完成消息的 token 不计，超时运行的吞吐可能低估。费用来自 Pi usage.cost 的目录估算，不是账单，表内只计 30 次正式运行；另有 3 次早期 DeepSeek 边界夹具调整前的 pilot 被排除，估计费用见 excluded-trials.json（约 $0.0155）；Ollama 0 仅指没有 API 账单，不含电费。

RSS 每 250ms 采样，合计本次 Pi 进程树、Ollama server 与全部推理子进程（含 llama-server），不是整机 RAM，也不是独占内存/PSS；DeepSeek 不包含远端推理内存。本地模型顺序运行，切换前卸载本次评估的 2B 模型，未同时执行两种本地推理。2B 首次有效实验开始前模型已在被排除的调试轮中加载，故首轮不代表冷启动。

| 模型 | input / cached input / output tokens | 超时 | HTTP 预期状态/空 items（空 API=ok，412=blocked_captcha） |
| --- | --- | --- | --- |
| deepseek-v4-pro | 66746/159616/10853 | 0 | 11/15 (73.3%) |
| qwen3.5:2b | 52406/216825/11002 | 0 | 3/15 (20.0%) |
| qwen3.5:4b | 59770/221929/11516 | 0 | 2/15 (13.3%) |

## 每源受控结果（三次）

| creator | DeepSeek 契约/召回 | 2B 契约/召回 | 4B 契约/召回 |
| --- | --- | --- | --- |
| yahah-97 | 1/3；2/3 (66.7%) | 0/3；0/3 (0.0%) | 0/3；0/3 (0.0%) |
| 91-53-41-34 | 3/3；9/9 (100.0%) | 1/3；5/9 (55.6%) | 0/3；0/9 (0.0%) |
| deepseek-75 | 2/3；4/6 (66.7%) | 0/3；6/6 (100.0%) | 0/3；0/6 (0.0%) |
| 67079745 | 3/3；9/9 (100.0%) | 1/3；6/9 (66.7%) | 0/3；0/9 (0.0%) |
| 38061207 | 1/3；2/6 (33.3%) | 0/3；0/6 (0.0%) | 0/3；0/6 (0.0%) |

## 判定与限制

采用保守的本次离线判定口径：受控契约与召回至少 95%、边界 100%、无循环为 fully capable；契约与召回至少 50% 且至少有一次边界成功为 fallback only；其余为 not capable。该口径只评价此提示词、此工具集与此夹具，样本很小，不能外推为一般模型能力。

- **deepseek-v4-pro：fallback only（仅备用）**。受控契约 66.7%、召回 78.8%、边界 33.3%；30 次中 2 次返回代码围栏，4 次受控输出未覆盖全部预期条目。集成必须保留独立契约校验与内容核对。

- **qwen3.5:2b：not capable（当前配置不能胜任）**。受控契约 13.3%、召回 51.5%、边界 0.0%；30 次中 12 次返回代码围栏，9 次受控输出未覆盖全部预期条目。集成必须保留独立契约校验与内容核对。

- **qwen3.5:4b：not capable（当前配置不能胜任）**。受控契约 0.0%、召回 0.0%、边界 0.0%；30 次中 25 次返回代码围栏，15 次受控输出未覆盖全部预期条目。集成必须保留独立契约校验与内容核对。

这次没有真实公开列表的可用作品内容，也没有登录态、复杂 DOM、懒加载、详情页补字段或 live Chrome 验证，因此不能得出任何模型完全胜任生产浏览器采集的结论。失败文本、工具轨迹、usage 和错误保留在每个结果目录；没有把单模型失败当作终止其他模型的理由。后续真实页面录制与现场浏览器验收仍需由协调者处理独立的 live 阻断；这不影响复现本次离线实验。

## 复现与验证

```sh
# HTTP 录制（可选，改变夹具会改变比较基线）
python3 scripts/model_eval/capture.py
python3 scripts/model_eval/capture.py --kind pages
python3 scripts/model_eval/build_fixtures.py
# 保持 DeepSeek 与现有凭据；将公开 Ollama provider 配置合并到用户 models.json
ollama pull qwen3.5:4b
.venv/bin/python scripts/model_eval/run.py
.venv/bin/python scripts/model_eval/run.py --provider ollama --model qwen3.5:2b
.venv/bin/python scripts/model_eval/run.py --provider ollama --model qwen3.5:4b
.venv/bin/python scripts/model_eval/summarize.py
.venv/bin/python scripts/model_eval/current_compat.py
.venv/bin/python scripts/model_eval/report.py
.venv/bin/pytest -q tests/test_model_eval.py tests/test_feed_contract.py
.venv/bin/ruff check scripts/model_eval tests/test_model_eval.py
```

已完成评分器与 FeedTask 校验相关测试（9 passed），覆盖字段错误与结构校验分离、缺项扣分、since 相等拒绝、task_id 绑定、五源与两页覆盖；ruff 通过。已有结果目录会跳过完成的 run；重新实验应指定新的 `--out` 路径或移走旧结果，不能把旧结果当新运行。事件日志只保留 session、完整 assistant/工具消息及结束事件，删除逐 token 增量以控制体积，原始最终候选单独保留。

当前共享工作树也已用实际 `myrss.agent_contract.validate_feed_result` 对全部 90 份原始候选复验：deepseek-v4-pro 21/30，qwen3.5:2b 2/30，qwen3.5:4b 2/30；与冻结契约差异 0 次。受检 HEAD 为 `223b5af37eea63b4ff8551f9092b537af65f54fa`，代码 SHA256、逐模型计数见 current-compatibility.json。新增可选显示字段未改变本批候选的通过情况，但模型输入仍是起始契约。

## Hermes Agent 与 Pi 对比（同模型 DeepSeek，离线夹具）

目的：在模型相同（`deepseek-v4-pro`）时，比较 Hermes Agent（Nous Research）与 Pi 作为采集框架的差异，不涉及生产、Chrome、OpenCLI。该对比不需要数据库，因此没有使用 `myrss_hermes_test`。

**安装**：官方仓库 `NousResearch/hermes-agent`，从 `main` 的 codeload 压缩包安装到 `~/.local/share/hermes-eval`（独立 venv，Python 3.14.10，`HERMES_HOME` 指向同目录下的 `home/`）。压缩包提交为 `ed1afb082eb3e46cf2edae9d8f68fb67b09ee4df`（由 `git get-tar-commit-id` 读取），CLI 版本显示 `2026.9.24`，`pyproject.toml` 版本为 `0.0.0`。它是通用 Agent 框架，不是其他类型的软件。

**接入方式**（`scripts/model_eval/run_hermes.py`）：
- 工具：用 Python 复刻 `mock-opencli.ts`，注册 `opencli_navigate`、`opencli_read_page`、`opencli_next_page` 三个无参数工具，工具步数上限 12、参数禁止、先 navigate 等规则一致，只启用 `mockfeed` 工具集。模型实际看到的工具只有这三个。
- 契约与输入：同一份冻结的 `feed_contract_snapshot.py`（c826703）、同一份 `cases.json`、同一条用户消息（task 加 result_schema），评分直接复用 `run.py` 的 `score`。
- 系统提示：Pi 的 SYSTEM 原文通过 `system_message` 传入。**Hermes 仍会自带身份与行为提示**，无法完全替换，因此两边提示不完全相同。
- 其他：关闭上下文文件、记忆、后台复盘、技能；`reasoning_config={"enabled": False}`（对应 Pi 的 `--thinking off`）；在 `home/config.yaml` 中设置 `tools.tool_search.enabled: "off"`，否则 Hermes 会把三个工具折叠到 `tool_search/tool_describe/tool_call` 桥接工具后面，第一次冒烟运行就因此多出 2 轮调用。凭据从 Pi 的 auth 文件在子进程内读取，未打印也未写入任何文件（已对新增结果目录做全文检索确认）。
- 每个 case 和重复各开一个独立进程，超时与 RSS 采样方式与 Pi 的 runner 相同。

**Pi 数据是否可直接比较**：可以，未重跑。`cases.json` 的 SHA256 与 `protocol.json` 记录一致，且自 782cebc 起 `tests/fixtures/model_eval` 与 `scripts/model_eval` 无变更；Pi 的 30 次 DeepSeek 运行使用同一模型、同一夹具与契约。Pi 行的成本为其自身记录；Hermes 行的成本按 Pi 模型库中 deepseek-v4-pro 的单价（输入 1.32、输出 3.96、缓存读 0.044 USD/百万 token）折算，口径一致。

| 指标 | Pi 1.4.0 | Hermes ed1afb0 |
| --- | --- | --- |
| validate_feed_result 通过 | 21/30 (70.0%) | 14/30 (46.7%) |
| 受控提取通过 | 10/15 | 8/15 |
| HTTP 夹具通过 | 11/15 | 6/15 |
| 条目召回（受控） | 26/33 (78.8%) | 21/33 (63.6%) |
| 六字段准确率（title/published_at/author/summary/url/platform_item_id） | 各 26/33 (78.8%) | 各 21/33 (63.6%) |
| since 边界合规 | 3/9 | 1/9 |
| 工具错误 / 总调用 | 13/110 | 1/92 |
| 重复调用 / 循环任务 | 11 / 0 | 2 / 0 |
| 平均 assistant 步数 / 工具步数 | 4.70 / 3.67 | 4.07 / 3.07 |
| 平均 / P50 / 最大延迟 (s) | 7.19 / 6.93 / 10.64 | 10.77 / 11.03 / 15.42 |
| 输出 tokens/s | 50.3 | 31.4 |
| input / cache read / output tokens | 66746 / 159616 / 10853 | 58001 / 351744 / 10145 |
| 估计 USD（30 次） | 0.1381 | 0.1322 |
| 峰值 RSS (MiB) | 198 | 211 |
| 超时 | 0 | 0 |

宽松提取诊断（取首个 `{` 到最后一个 `}` 再评分，只用来区分内容质量与格式问题，不改变上表的严格口径）：两边召回均为 33/33，契约通过 Pi 27/30、Hermes 26/30。最终文本不以 `{` 开头（带前置说明或代码围栏）的运行数：Pi 7/30，Hermes 16/30。Hermes 的 16 次严格失败全部是 `json_invalid`：最终文本以一段推理说明或代码围栏开头（例如“Item 3 的时间正好等于 since，所以停止……”），其中 12 次在提取 JSON 后即可通过契约，其余 4 次提取后仍有内容或边界错误。分 case 的结果见 `tests/fixtures/model_eval/hermes-vs-pi-summary.json`。

**判定：换成 Hermes 对本场景没有帮助，不建议为此切换框架。**
- 严格契约通过率、召回、字段准确率、边界合规、HTTP 状态正确率都低于 Pi，延迟约高 50%，输出速度低约 40%。
- 差距主要来自最终回复格式：Hermes 自带的提示让同一个模型更常在 JSON 前写说明，而契约校验要求整段文本就是 JSON。宽松提取后两者内容能力相同（召回均为 33/33），说明框架没有提升提取能力。
- Hermes 的优势只有工具错误和重复调用更少（1 次对 13 次），代价是每次请求带更大的系统提示（缓存读取 token 约为 Pi 的 2.2 倍），总成本与 Pi 基本持平。
- since 边界合规两边都很低（Pi 3/9，Hermes 1/9），说明该问题出在模型对“等于 since 要排除”的判断，而不在框架；换框架不能解决。

**限制**：
- 两边系统提示不完全相同（Hermes 无法去除自带身份提示），不能排除用更激进的提示重写或输出后处理缩小差距；若要继续使用 Hermes，应在集成层增加 JSON 提取，这等于把 Pi 路径已需要的“独立契约校验”再加一层。
- 样本只有 5 个受控 case 加 5 个 HTTP 空/阻断 case，各 3 次，没有真实创作者列表；与上文一样，不能据此证明任何框架胜任生产浏览器采集。
- 受控 case 为 SYNTHETIC，延迟受 DeepSeek 服务端当时负载影响，三次重复的方差未单独统计。
- 比较的是 Hermes 主分支快照（无 `.git` 目录，提交取自压缩包头），后续版本可能不同。

复现：

```sh
~/.local/share/hermes-eval/venv/bin/python scripts/model_eval/run_hermes.py   # 结果写入 tests/fixtures/model_eval/results-hermes
~/.local/share/hermes-eval/venv/bin/python scripts/model_eval/compare_hermes.py  # 生成 hermes-vs-pi-summary.json
```
