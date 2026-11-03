# Pi 浏览器采集模型评估

日期：2026-11-04。工作目录 `/home/yuweijie/projects/myrss-rsshub`，分支 `feature/server-rsshub-browser-worker`。本报告记录当前可复核的评估结果；由于 live 浏览器前置条件失败，模型对比尚未完成。

## 结果

| 项目 | DeepSeek | Ollama 小模型 |
| --- | --- | --- |
| Pi | 1.4.0，已安装 | 1.4.0；尚未配置 Ollama provider |
| 模型 | `deepseek-v4-pro`（现有 runner 默认值） | 本机有 `qwen3.5:2b`，1.9B、Q8_0；不是任务所指的 `qwen3:2b` |
| OpenCLI live 尝试 | 知乎 `deepseek-75` 一次，`browser_unavailable`，0 actions、0 tools、0 observations、0 items；2.66 秒 | 未运行 |
| 标题、发布时间、作者、摘要、URL、ID 完整度 | 无条目，无法评估 | 未评估 |
| 工具错误、步骤、延迟、token/cost | 在 Pi 启动前被阻断；模型调用 0，token/cost 0 | 未评估 |
| 内存与 tokens/s | 不适用 | 仅记录主机总内存：28 GiB，available 18 GiB；模型推理未运行，因此无峰值内存或 tokens/s 数据 |
| Fixture 离线工具调用 | 未运行 | 未运行 |

当前 OpenCLI 组状态没有通过 runner 的安全前置检查。根据仓库既有报告，`browser_unavailable` 可能表示缺少唯一的橙色 `OpenCLI Browser` 组及其唯一空白占位页；本次没有查询 Chrome 元数据、创建/整理标签组或尝试诊断修复。此前阶段报告中曾创建过该占位组，但不能假设其现在仍存在。本次没有触碰其他标签页，也没有数据库写入、部署或生产 Compose 操作。

任务要求的五个现有知乎/B站 browser-mode 源未能逐一运行。当前仓库检出中没有名为 `server-live-retry` 的提交历史（`git log --all --grep='server-live-retry'` 无匹配）；已读 `docs/browser-stage2-report.md`，其中最新的相关 live 验收也记录了 OpenCLI 组缺失以及后续一次单独授权的采集记录。

## 结论

现有证据不足以判断小模型能否完成 OpenCLI 工作，也不足以给出“完全 / 仅备用 / 完全不能”的模型能力结论。现在只能确认本机 Ollama 服务可访问且已安装 `qwen3.5:2b`；不能将它误报为 `qwen3:2b`，也没有依据拉取 4B 或评价 2B 是否不足。由于没有取得任何真实或 fixture 模型输出，严格输出模板（`title`、`published_at`、`author`、`summary`、`url`、`id`）的字段通过率为未知。

完成比较仍需先在获准的橙色 OpenCLI 标签组中恢复安全要求的唯一空白占位页，然后按每站每模型最多三次、顺序执行五个源；另需对录制页面 fixture 分别完成离线工具调用，并对齐同一输入契约与输出模板。此报告没有模型对比结论，未修改 DeepSeek 默认配置。
