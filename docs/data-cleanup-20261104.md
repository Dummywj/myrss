# Production cleanup, 2026-11-04

User-authorized data cleanup ran in one transaction inside the existing API container, using the same spacing module as the code change, copied only into `/tmp`. No application code was deployed; collection stayed stopped throughout. The pre-apply custom-format pg_dump backup is `/home/yuweijie/projects/myrss-deploy/data/backups/cleanup-spacing-bbbfde-before-apply-20261104.dump`; its archive directory was verified with pg_restore.

Legacy Zhihu platform/type fields were empty. Per coordinator instruction, authors verified by the prior browser audit were compared with feed creator names after removing whitespace/invisible characters. Clear author mismatches were removed as activity re-shares; this establishes third-party authorship, not the precise historical activity action. No unknown authors occurred.

| Category | Articles deleted | States deleted | Articles remaining |
| --- | ---: | ---: | ---: |
| Zhihu third-party activity re-shares | 12 | 5 | 17 |
| Python Blog | 50 | 11 | 0 |
| HN outside November 4, Asia/Shanghai | 100 | 10 | 8 |

Python Blog was already unsubscribed (zero subscription deletions); its feed and 14 task rows were removed, with 14 historical job-item task links cleared. At cleanup commit time, total remaining articles: 50; states: 25 (Zhihu 4, HN 1, Python 0). A subsequent read-only check saw 55 total articles because another authorized worker added five OpenAI articles; our cleanup targets remain unchanged. Explicit upvote rows remaining: zero. Spacing changed one surviving content_html_zh and three translation block caches across three articles; no title_zh values needed changes. Source fields, fingerprints, markup and code were preserved.

## Deleted Zhihu items

| Title | Author | Creator |
| --- | --- | --- |
| 菊厂计算架构面试问题 | 乱序摸鱼​ | 奇迹的闪光迪迦 |
| arch research 方向 | yahah | 奇迹的闪光迪迦 |
| 把学术梦想埋葬在昨天 | 知返 | 奇迹的闪光迪迦 |
| ICCAD'26 TensorForge | lemo03110​ | yahah​ |
| google-tpu 内部实现详细剖析 | ppppp | yahah​ |
| 怎么看DeepSeek官宣单集群日均吞吐达 155 万亿 Token，单卡每小时收入38 美金？ | 机智的Ryan​ | yahah​ |
| 大规模模型(GLM5.2)集群推理实践 | 菽陌松囿 | yahah​ |
| 碎碎念 | momo | yahah​ |
| AI 芯片同步机制的设计思考：从 mbarrier 到乱序同步的底层思考 | ppppp | yahah​ |
| 从零构建 新架构AI芯片的AI 编译器，Agent 能走多远？ | 代旭​ | yahah​ |
| 如何评价2026年纪录片「人生七年」系列的最终章《70up》? | momo | yahah​ |
| 长鑫科技宣布 4F²DRAM 架构研发获关键进展，这意味着什么？ | 知返​ | yahah​ |

## Retained Zhihu items

| Title | Author | Creator |
| --- | --- | --- |
| 多核gpu之间的cache如何实现一致性？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| 为什么PTX中mbarrier的tx-count field被设计成一个有符号数？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| NVIDIA H100引入了SM之间的互联，称为DSMEM，目前业界是否有相关的应用？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| 为什么软流水之后，还要做Warp Specialization优化呢？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| 英伟达TensorCore的原理是什么，它是如何演进的，演进的方向是如何，我们平时那些代码用到了？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| CUDA全局访存指令延迟怎么算？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| cuda的swizzle是怎么实现bank conflict free的？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| 谁能为我介绍一下 Hopper 架构的 TMA 的使用细节？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| Volta独立线程调度机制是否解决了warp处理分支的问题，跟Warp Shuffle有什么不同？ | 奇迹的闪光迪迦 | 奇迹的闪光迪迦 |
| DeepSeek V4.1 Flash 大规模推理部署实践 | DeepSeek​ | DeepSeek |
| DeepSeek 弹性计算 (DSec)：面向大规模 Agent 训练的沙盒基础设施 | DeepSeek​ | DeepSeek |
| DeepSeek-V3 / R1 推理系统概览 | DeepSeek​ | DeepSeek |
| Super-agent 设计探索：迈向更自主的 Agent 系统 | DeepSeek | DeepSeek |
| AI芯片设计从入门到放弃 | yahah​ | yahah​ |
| NVIDIA GPU 架构专利整理：十代演进 | yahah​ | yahah​ |
| arch research 方向，我试了不同的模型 | yahah​ | yahah​ |
| 很有意义的探索 | yahah​ | yahah​ |

Validation: 85 targeted tests passed using `myrss_spacing_bbbfde_test`, plus Ruff and diff checks; all production translated fields were verified idempotent after cleanup.
