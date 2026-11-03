# 固定北京时间采集交付说明

本次只修改服务端调度、采集入口权限、相关测试与文档，没有部署、运行真实浏览器采集或修改另一位 Worker 的模型评估文件。

- 自动采集统一为 `Asia/Shanghai` 每日 **03:00、15:00**，即 UTC 前日 19:00、当日 07:00；覆盖所有用户未暂停的订阅，继续遵守 browser Worker 启用开关。停用浏览器 Worker 时跳过 browser 源，不转成 HTTP。
- 删除按用户设置和单订阅到期时间触发的采集；`worker_poll_seconds` 仅用于检查任务队列和全局时段，不产生间隔采集。旧设置字段保留兼容读写但不影响时段，API `next_refresh_at` 展示下一全局时段。
- 新增数据库 `collection_schedule` 游标；事务级 advisory lock 串行化调度，游标与任务原子提交。首次启动/停机后只补最近一个时段，多天遗漏合并成一次；同一时段重启不重复排队。已有任务复用，网络重试/冷却可使实际采集晚于时段；这是任务恢复，不是新增周期采集。
- GET、令牌验证（含 `/me`）不触发采集；没有独立密码登录路径。新增订阅和 OPML 导入也不立即采集，`initial_refresh_job_id`、导入结果 `refresh_job_id` 返回 null。
- 手动 `POST /api/v1/refresh-jobs` 保留给管理员/CLI；新增 `api_tokens.is_admin`，现有令牌及默认新令牌均为 false。管理员可在服务端用 `myrss token-create --admin --name operations` 创建独立令牌；普通客户端调用返回 403 `admin_required`。Apple 客户端按新契约不再调用此接口，启动/登录/界面刷新只读缓存；本工作树不含 Apple 实现，实际客户端调用移除和 nullable 字段兼容由协调者在 Apple 分支验收。

## 验证

离线测试覆盖两个时段前后边界、UTC 换日/跨年、不同时区与夏令时、拒绝无时区输入、首次启动和多天停机合并、并发防重、提交前崩溃回滚、多用户共享源去重、旧设置失效、暂停语义，以及 API 读取/导入不采集和普通令牌无手动权限。采集测试通过管理员接口显式排队，不依赖订阅创建的副作用。

最终验证：完整 `pytest -q` 为 **285 passed**（254.91 秒，仅现有 Starlette/httpx 弃用警告），`ruff check myrss tests migrations scripts/smoke.py` 全部通过，Alembic check 为 `No new upgrade operations detected`。因其他 Worker 在共享工作树并行修改文章展示/浏览器代码，完整验证使用 `c826703` 加本次补丁的隔离 worktree `/tmp/myrss-schedule-verify`，数据库为独立 `myrss_schedule_isolated_test`；不代表其他进行中改动的集成验收。测试使用离线浏览器替身，未触碰生产数据。

## 部署说明（本次不部署）

**建议在 `1c2fd8d` 上仅移植本次调度提交，再审查、验证并固定新 SHA 发布，不建议把当前功能分支的第二阶段代码与调度一起上线。** 本分支还包含尚未部署的第二阶段采集/契约代码；直接部署分支 HEAD 会一并改变浏览器执行与校验行为，超出这次固定时段需求。

移植不是原样 cherry-pick 后直接发布：本分支迁移 `d90e27503a11` 的父版本是 `c28f961d4a10`，而 `1c2fd8d` 的 schema head 为 `b6ac904fb173`。移植时将新迁移接到 `b6ac904fb173`，解决 worker/service/文档上下文冲突并复跑完整测试与 Alembic check；不带入第二阶段的 `browser_metadata` 迁移和运行时代码。

生产实际变化仅应为：增加调度游标表、给令牌增加默认 false 的管理员权限列，自动采集改成北京时间两个统一时段，首次启动补最近一个时段，停止订阅创建/导入/客户端手动刷新触发采集；已有文章、订阅、已读/收藏、客户端 Bearer 令牌读取权限保持有效。既有排队任务仍会继续执行。Apple 客户端需要先兼容空首次任务 ID 并停止调用手动采集；管理员维护工具改用专用管理员令牌。

正式操作应只在生产 worktree 固定经审查 SHA，备份数据库和现有环境，执行上述两项增量 schema 变更并更新 API/RSS Worker；保留现有 Compose 项目、卷、配置及浏览器开关，不顺带启动或更换浏览器阶段。部署后核验北京时间时段、重启防重、普通令牌 GET、普通令牌手动采集被拒与客户端缓存刷新。回滚恢复旧固定 SHA/镜像并保留新增表列即可；旧版本恢复旧调度，不能让新旧 Worker 并行运行。
