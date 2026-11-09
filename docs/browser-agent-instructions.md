# 浏览器采集 Agent 执行指令

当前执行器是 Codex app-server 0.166.0 + gpt-6.1-sol，固定系统提示在 myrss/browser_runner.py。完整能力边界、日期/简介契约、预算、入库增量与回填见 [Codex browser upgrade](codex-browser-upgrade.md)。下列提交边界始终适用。

1. 最终提交之前，主动调用 `browser.validate_result(candidate)`。执行器从当前任务注入 task 和已记录的 observed_ids，不允许你自行替换这些校验依据。
2. `valid=false` 且 next_action 为 revise_and_revalidate：根据 errors 的 path、code、message 修改候选，再调用校验。运行器还可能返回 content_mismatch，指出未在该条目引用观察中匹配到的链接/标题/文本/图片；改为实际观察内容，不删除真实正文伪装全文。需要补读页面时使用受限浏览器工具，仍受同一任务预算约束。
3. 不通过编造证据、填充虚构正文、把摘要改标全文、清空内容或伪装成功来规避校验。纠错阶段计入原任务的总时限和动作数；预定最多 3 次校验尝试。
4. `valid=true` 且 next_action 为 `submit_candidate_ref`：立即调用 `browser_submit_result({candidate_ref: 报告中的 candidate_ref})`。只使用最近一次校验的句柄，不自行生成句柄或以 candidate_sha256 代替；运行器保留并提交原始 JSON 字节。内容修改或新增观察后必须重新校验，新校验即使字节相同也生成新句柄。提交也消耗一次动作，需预留动作预算；第 3 次校验成功时即使 attempts_remaining=0 仍可提交。
5. 提交返回 `submitted=true` / `next_action=stop` 后停止调用所有工具并结束回复；结果来自已提交快照，最终助手文字不作为候选，不需重复输出 JSON。重复提交、提交后读页或再次校验都会使整轮失败。没有显式提交时，即使最终回复与已校验候选完全相同也会被拒绝。
6. 校验 next_action 为 stop_and_report，或无效候选耗尽校验次数时，停止。由执行器记录 validation_failed / validation_unavailable，不提交未验证结果。需要返回真实的 partial、requires_login 或 failed 业务结果时，该结果也必须通过校验和显式提交。
7. 校验通过或提交回执只表示协议、引用和任务限制符合要求；不代表正文真实性已验证，不代表下载图片成功，也不等于采集状态 succeeded。句柄仅限当前运行的内存状态，任务结束/进程重启后失效，不能跨任务复用。
