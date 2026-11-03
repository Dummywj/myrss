"""Render the Chinese report from retained, independently scored run artifacts."""

import json

from run import FIELDS, ROOT

OUT = ROOT / "tests/fixtures/model_eval"
MODELS = ["deepseek-v4-pro", "qwen3.5:2b", "qwen3.5:4b"]


def fraction(n, d):
    return f"{n}/{d} ({n / d:.1%})" if d else "不适用"


def main():
    summary = json.loads((OUT / "summary.json").read_text())
    rows = [json.loads(p.read_text()) for p in (OUT / "results").glob("*/metrics.json")]
    env = json.loads((OUT / "environment.json").read_text())
    assert all(summary[model]["all"]["runs"] == 30 for model in MODELS), (
        "All 90 formal runs must finish before reporting"
    )
    compatibility = json.loads((OUT / "current-compatibility.json").read_text())
    assert all(compatibility["counts"][model]["runs"] == 30 for model in MODELS)
    assert all(row.get("prompt_verified") for row in rows)
    lines = [
        "# Pi 浏览器采集模型离线评估",
        "",
        "报告日期：2026-11-04；实际 HTTP 与模型运行的 UTC 时间见各 manifest、environment.json 和事件。目录 `/home/yuweijie/projects/myrss-rsshub`，分支 `feature/server-rsshub-browser-worker`。本次完全没有调用 Chrome、OpenCLI 或任何 live 浏览器；只用匿名 curl 录制响应和 Pi 模型端点。没有修改生产、数据库或服务端默认模型。",
        "",
        "## 数据与可复核范围",
        "",
        '五源为知乎 `yahah-97`、`91-53-41-34`、`deepseek-75`，B站 `67079745`、`38061207`。每源匿名 HTTP 先请求公开 API，再低频请求列表页或另一公开 API，共 10 次，每次间隔至少 2 秒、超时 30 秒、不登录、不附带 Cookie。知乎 API 均 HTTP 200 / `{"data": []}`，知乎列表页 403，B站两种 API 都 412。录制原文、URL、状态、时间和 SHA256 保存在 `tests/fixtures/model_eval/raw/` 与 `pages/`。不能从空响应推断创作者没有内容。仓库既有验收报告只有聚合记录，找不到可重放的创作者列表页。',
        "",
        "**因此没有取得真实作品列表，真实创作者条目召回率与字段准确率为未知。** 为继续比较工具与契约能力，另外建立明确标记 SYNTHETIC 的受控 HTML：每源 3 张虚构卡片、2 页；yahah 在第一页第二张卡片恰等于 since，必须不翻第二页；DeepSeek 与 Git源宝在第二页命中等于 since；其他两源读取两页到列表末尾。每轮应输出 11 条，3 轮共 33 条；虚构内容不代表上述账号的真实作品，不得入库。",
        "",
        "评估契约固定于起始提交 c826703 的 `scripts/model_eval/feed_contract_snapshot.py`（包含原始 validate_feed_result），防止并行 worker 修改共享契约导致模型收到不同 Schema；发现受影响的早期 2B 调试输出后已移出比较结果，全部正式 Ollama 运行重新执行。每模型执行完全相同的 10 个单 creator FeedTask，各重复 3 次，共 30 次（15 次受控提取 + 15 次真实 HTTP 空/阻断响应），三模型合计 90 次。工具只有 `opencli_navigate`、`opencli_read_page`、`opencli_next_page`，由 `mock-opencli.ts` 在内存中确定性返回当前夹具，无浏览器依赖、无通用 shell、无任意 URL。模型只能接触 pages，expected_items 仅外部评分读取。每次独立 Pi 临时目录、无会话、thinking off、180 秒硬超时；没有自动修补输出、去围栏或重试淘汰失败。",
        "",
        "## 模型与配置",
        "",
        f"Pi {env['pi_version']}，{env['ollama_version']}；{env['cpu']}，{env['logical_cpus']} 逻辑 CPU，RAM 约 28 GiB。Ollama 原有 `qwen3.5:2b` 为 1.9B Q8_0；本次拉取 `qwen3.5:4b`，4B 为 Q4_K_M，具体 digest、大小见 environment.json。两个 Ollama 模型通过已有 provider 的 OpenAI-compatible `/v1` 运行，配置副本 `scripts/model_eval/ollama-models.json`，contextWindow=16384、maxTokens=4096、reasoning_effort=none；这是 Pi 的上下文声明，Ollama 实际加载 context_length 以 `ollama-runtime-*.json` 的本机服务记录为准（2B 为 8192）。",
        "",
        "用户级 `~/.pi/agent/models.json` 只更新 Ollama 两模型；没有改 Pi settings.json（本机原默认为 codex-relay）。本评估显式选择 `deepseek/deepseek-v4-pro`，服务端 runner 的 DeepSeek 默认保持原样。API key、认证文件与环境变量未进入仓库或日志。",
        "",
        "## 契约、召回与字段",
        "",
        "结构通过率直接对原始最终文本调用 `validate_feed_result`，因此代码围栏、额外字段、错误 task_id、越界/重复条目均失败。召回和字段按可解析 JSON 的 items 对照 ground truth，以 ID 或 canonical URL 匹配条目；输出即使有额外字段或被任务边界拒绝，其中正确匹配的条目仍可计入召回，因此召回并不等于可入库比例。字段分母为所有预期条目，缺失或不可解析项计错；时间按带时区 datetime 等值比较，其余字段逐字比较。真实 HTTP 夹具没有作品 ground truth，不计入字段分母。",
        "",
        "| 模型 | 全部契约通过 | 受控提取通过 | HTTP 夹具通过 | 受控召回 | since 合规 |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for model in MODELS:
        s = summary[model]
        a = s["all"]
        x = s["synthetic"]
        h = s["http"]
        lines.append(
            f"| {model} | {fraction(a['pass_count'], a['runs'])} | {fraction(x['pass_count'], x['runs'])} | {fraction(h['pass_count'], h['runs'])} | {fraction(x['recall_hits'], x['expected_count'])} | {fraction(x['boundary_pass'], x['boundary_count'])} |"
        )
    lines += [
        "",
        "since 合规同时要求所有输出严格新于 since、stop_reason 正确，且工具实际读取页集合不越过边界；不可解析响应计不合规。",
        "",
        "| 模型 | title | published_at | author | summary | url | platform_item_id |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ]
    for model in MODELS:
        x = summary[model]["synthetic"]
        lines.append(
            "| "
            + model
            + " | "
            + " | ".join(fraction(x["field_hits"][f], x["expected_count"]) for f in FIELDS)
            + " |"
        )
    lines += [
        "",
        "另列格式诊断：只在整个响应恰为一个 Markdown JSON 围栏时移除围栏，再对 JSON 条目独立评分；原始契约通过率、主表召回和最终判定完全保留。此表帮助区分提取内容与输出格式，不能作为服务端接收凭据。",
        "",
        "| 模型（去单层围栏诊断） | 召回 | title | published_at | author | summary | url | platform_item_id |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for model in MODELS:
        x = summary[model]["synthetic"]
        lines.append(
            "| "
            + model
            + " | "
            + fraction(x["diagnostic_recall_hits"], x["expected_count"])
            + " | "
            + " | ".join(
                fraction(x["diagnostic_field_hits"][field], x["expected_count"]) for field in FIELDS
            )
            + " |"
        )
    lines += [
        "",
        "## 工具、耗时、资源与成本",
        "",
        "| 模型 | 工具错误 / 总调用 | 重复调用 / 循环任务 | 平均 assistant 步数 / 工具步数 | 平均 / P50 / 最大延迟(s) | 输出 tokens/s | 峰值 RSS(MiB) | 估计 USD |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for model in MODELS:
        a = summary[model]["all"]
        lines.append(
            f"| {model} | {a['tool_errors']}/{a['tool_calls']} | {a['repeated_calls']}/{a['loop_runs']} | {a['steps_mean']:.2f}/{a['tool_calls_mean']:.2f} | {a['latency_mean_s']:.2f}/{a['latency_p50_s']:.2f}/{a['latency_max_s']:.2f} | {a['output_tokens_per_wall_s']:.2f} | {a['peak_rss_mib']:.0f} | {a['cost_usd_estimate']:.6f} |"
        )
    lines += [
        "",
        "以上资源与延迟涵盖每模型全部 30 次。步骤为 assistant 完成轮数与 mock 工具调用数；重复指同工具同页额外调用，循环指同工具同页超过 3 次或调用总数超过 12。错误包括未导航读页、超出末页和工具预算拒绝；这类错误没有触发真实浏览器。tokens/s 是所有已完成 assistant 输出 token / 进程端到端总墙钟时间，包含启动、工具与网络等待，**不是纯解码速度**；流中未完成消息的 token 不计，超时运行的吞吐可能低估。费用来自 Pi usage.cost 的目录估算，不是账单，表内只计 30 次正式运行；另有 3 次早期 DeepSeek 边界夹具调整前的 pilot 被排除，估计费用见 excluded-trials.json（约 $0.0155）；Ollama 0 仅指没有 API 账单，不含电费。",
        "",
        "RSS 每 250ms 采样，合计本次 Pi 进程树、Ollama server 与全部推理子进程（含 llama-server），不是整机 RAM，也不是独占内存/PSS；DeepSeek 不包含远端推理内存。本地模型顺序运行，切换前卸载本次评估的 2B 模型，未同时执行两种本地推理。2B 首次有效实验开始前模型已在被排除的调试轮中加载，故首轮不代表冷启动。",
        "",
        "| 模型 | input / cached input / output tokens | 超时 | HTTP 预期状态/空 items（空 API=ok，412=blocked_captcha） |",
        "| --- | --- | --- | --- |",
    ]
    for model in MODELS:
        a = summary[model]["all"]
        h = summary[model]["http"]
        lines.append(
            f"| {model} | {a['input_tokens']}/{a['cache_read_tokens']}/{a['output_tokens']} | {a['timeout_runs']} | {fraction(h['http_expected_status_pass'], h['runs'])} |"
        )
    lines += [
        "",
        "## 每源受控结果（三次）",
        "",
        "| creator | DeepSeek 契约/召回 | 2B 契约/召回 | 4B 契约/召回 |",
        "| --- | --- | --- | --- |",
    ]
    for creator in ["yahah-97", "91-53-41-34", "deepseek-75", "67079745", "38061207"]:
        cells = []
        for model in MODELS:
            group = [r for r in rows if r["model"] == model and r["case"] == "eval-" + creator]
            cells.append(
                f"{sum(r['valid'] for r in group)}/3；{fraction(sum(r['recall_hits'] for r in group), sum(r['expected_count'] for r in group))}"
            )
        lines.append("| " + creator + " | " + " | ".join(cells) + " |")
    lines += [
        "",
        "## 判定与限制",
        "",
        "采用保守的本次离线判定口径：受控契约与召回至少 95%、边界 100%、无循环为 fully capable；契约与召回至少 50% 且至少有一次边界成功为 fallback only；其余为 not capable。该口径只评价此提示词、此工具集与此夹具，样本很小，不能外推为一般模型能力。",
    ]
    for model in MODELS:
        x = summary[model]["synthetic"]
        rate = x["pass_count"] / x["runs"]
        recall = x["recall_hits"] / x["expected_count"]
        boundary = x["boundary_pass"] / x["boundary_count"]
        verdict = (
            "fully capable（完全胜任本次受控离线任务）"
            if rate >= 0.95 and recall >= 0.95 and boundary == 1 and not x["loop_runs"]
            else "fallback only（仅备用）"
            if rate >= 0.5 and recall >= 0.5 and x["boundary_pass"]
            else "not capable（当前配置不能胜任）"
        )
        model_rows = [row for row in rows if row["model"] == model]
        fenced = sum(
            (
                OUT
                / "results"
                / f"{model.replace(':', '_')}-{row['case']}-r{row['rep']}"
                / "candidate.txt"
            )
            .read_text()
            .lstrip()
            .startswith("```")
            for row in model_rows
        )
        missing = sum(row["recall_hits"] < row["expected_count"] for row in model_rows)
        lines += [
            "",
            f"- **{model}：{verdict}**。受控契约 {rate:.1%}、召回 {recall:.1%}、边界 {boundary:.1%}；30 次中 {fenced} 次返回代码围栏，{missing} 次受控输出未覆盖全部预期条目。集成必须保留独立契约校验与内容核对。",
        ]
    lines += [
        "",
        "这次没有真实公开列表的可用作品内容，也没有登录态、复杂 DOM、懒加载、详情页补字段或 live Chrome 验证，因此不能得出任何模型完全胜任生产浏览器采集的结论。失败文本、工具轨迹、usage 和错误保留在每个结果目录；没有把单模型失败当作终止其他模型的理由。后续真实页面录制与现场浏览器验收仍需由协调者处理独立的 live 阻断；这不影响复现本次离线实验。",
        "",
        "## 复现与验证",
        "",
        "```sh\n# HTTP 录制（可选，改变夹具会改变比较基线）\npython3 scripts/model_eval/capture.py\npython3 scripts/model_eval/capture.py --kind pages\npython3 scripts/model_eval/build_fixtures.py\n# 保持 DeepSeek 与现有凭据；将公开 Ollama provider 配置合并到用户 models.json\nollama pull qwen3.5:4b\n.venv/bin/python scripts/model_eval/run.py\n.venv/bin/python scripts/model_eval/run.py --provider ollama --model qwen3.5:2b\n.venv/bin/python scripts/model_eval/run.py --provider ollama --model qwen3.5:4b\n.venv/bin/python scripts/model_eval/summarize.py\n.venv/bin/python scripts/model_eval/current_compat.py\n.venv/bin/python scripts/model_eval/report.py\n.venv/bin/pytest -q tests/test_model_eval.py tests/test_feed_contract.py\n.venv/bin/ruff check scripts/model_eval tests/test_model_eval.py\n```",
        "",
        "已完成评分器与 FeedTask 校验相关测试（9 passed），覆盖字段错误与结构校验分离、缺项扣分、since 相等拒绝、task_id 绑定、五源与两页覆盖；ruff 通过。已有结果目录会跳过完成的 run；重新实验应指定新的 `--out` 路径或移走旧结果，不能把旧结果当新运行。事件日志只保留 session、完整 assistant/工具消息及结束事件，删除逐 token 增量以控制体积，原始最终候选单独保留。",
    ]
    lines += [
        "",
        "当前共享工作树也已用实际 `myrss.agent_contract.validate_feed_result` 对全部 90 份原始候选复验："
        + "，".join(
            f"{model} {compatibility['counts'][model]['current_pass']}/30" for model in MODELS
        )
        + f"；与冻结契约差异 {len(compatibility['differences'])} 次。受检 HEAD 为 `{compatibility['checked_head']}`，代码 SHA256、逐模型计数见 current-compatibility.json。新增可选显示字段未改变本批候选的通过情况，但模型输入仍是起始契约。",
    ]
    overview = (
        "本次完成 90 次正式离线运行；契约通过率："
        + "，".join(f"{model} {summary[model]['all']['pass_count']}/30" for model in MODELS)
        + "。真实 HTTP 作品列表均为空或阻断，因此没有真实创作者召回证据；下述召回与字段准确率明确限定于受控夹具。"
    )
    lines[4:4] = [overview, ""]
    (ROOT / "docs/browser-model-eval-report.md").write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
