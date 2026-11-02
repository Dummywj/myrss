# 宿主浏览器 Worker 接入与验收

本阶段按协调端转达的新用户授权持续联调，使用已有 Pi、已登录 Chrome Default profile 与 OpenCLI。开发仅在 `/home/yuweijie/projects/myrss-rsshub` 的 `feature/server-rsshub-browser-worker`；主检出和部署检出未修改。部署仍由协调端审核明确 commit 后发指示；下列步骤不表示已经执行。

## 操作契约

- `MYRSS_BROWSER_WORKER_ENABLED` 默认 false：API 仍报告 browser_worker_unavailable，日程跳过 browser 源，browser-run 仍默认 dry-run。启用后，API 为 browser 源创建/复用现有 FeedTask，日程纳入这些源；宿主 `myrss browser-worker` 独立领取执行。容器不连接或伪造宿主浏览器。
- 浏览器复用事务 advisory lock / SKIP LOCKED 领取，数据库全局最多一个 browser running；RSS 保留独立最多5个和同域限制。宿主仍持跨检出文件锁，每轮一个 owned tab。浏览器租约至少240秒，覆盖默认180秒执行与清理。
- 执行前后均核对任务代次、running、租约、collection_mode 和管理员 target，feed-mode 继续使旧代次失效。浏览器错误及崩溃后的过期任务直接 failed，不自动重新调用模型或重置3次校验预算；再次明确刷新才创建新任务。
- CandidateReview 保留原始候选/摘要，要求 browser_submit_result 显式提交最新随机引用。运行器额外将条目与各自引用的有界 read_page 观察对照，检查 URL、归一空白后的非空标题、文本块和图片 URL；不匹配以逐字段 content_mismatch 在同一3次预算内反馈，不能用改写/自造摘要骗过校验。accept 和最终交付前再次对照，仍需 agent_settled、URL/DNS/期限/输出上限与确认清理。
- 对照仅覆盖本轮过滤后的可见数据，同一观察里的标题/链接各自存在也不能证明二者语义关联；不证明作者/日期、页面可信度或全文完整性；结构报告仍明确 content_verification=not_performed，另列 content_audit 的范围与计数。过滤观察仅在有界内存保留，不写普通日志。
- succeeded / partial 的合格条目复用 Article upsert，按 URL 摘要去重，若已有 RSS 条目的 URL 相同则复用原 Article ID/GUID 摘要及阅读/收藏状态，不重建已有记录。文本转义为安全段落，不解释页面/模型 HTML，不下载或代理媒体。summary 正文明示“页面摘要（非完整正文）”；HTTP 使用既有字段和已有枚举 content_source=web。partial 可保存可用内容，但任务 failed/extraction_incomplete；单源 Job 因而 failed，new_articles 仍准确，不冒充完整成功。
- 登录/CAPTCHA 返回明确错误，不自动登录或处理挑战，单源失败不阻止其他源。Pi 环境移除 MYRSS_* 应用配置后只注入本轮 IPC 参数，数据库连接配置不传给 Pi；其 provider 凭据仍留在原配置。
- `MYRSS_BROWSER_CREATE_BLANK_GROUP` 默认 false。启用后仅在 OpenCLI 橙色组完全不存在时允许不带 URL 的 tab new，再交叉核对唯一组/空白 native tab/session lease；open 直接使用同一已验证页。已有非空白或歧义仍阻断，不整理其他用户页。每轮真正清理 owned 页后，下一轮可再创建自己的空白组。

固定提取指令优先收集最多10条近期可见内容，最多两次滚动和等待后及时校验提交；标题/链接/短原文摘录须照抄，不添加省略号或改写。不放宽动作、滚动、绝对期限、输出或3次校验硬限制；模型精确工具白名单仍为7个，无新增系统/浏览器权限。

## 回归证据

最终实现已阶段提交 `a7115498accec3966c1a431fda30f5e5edea2c27`，全量208 passed（64.92秒），1个既有 Starlette/httpx 弃用警告；随后 `5220aec` 补强重复刷新必须成功及真实关页后重建，最终全量209 passed（68.28秒），其他检查均通过。数据库/HTTP测试覆盖 browser 刷新→离线Pi/OpenCLI协议→显式提交→对应检查→去重入库→文章查询→已读收藏保持，以及登录/挑战/伪造内容/缺提交拒绝、partial、不自动重试、并发1/RSS独立、模式切换隔离、租约过期及每日调度。

所有数据库检查强制 `_test`。离线浏览器锁隔离到每个测试临时目录；早期曾与真实审计共享宿主锁而返回 browser_busy，隔离夹具后已重跑，生产锁未削弱。ruff、两种契约快照再生成、仅测试库 alembic check 通过。systemd unit 用临时副本替换为已存在 executable 后通过 verify；目标 release 尚未安装，不称服务已启用。

## 真实源检查（不写运行文章库）

| 目标 | 首轮结果 | 观察对应及限制 |
| --- | --- | --- |
| 知乎 deepseek-75/activities | succeeded，4条 summary | 标题4/4、链接4/4、文本4/4；1次读页/校验，确认清理 |
| 知乎 91-53-41-34/activities | succeeded，14条 summary | 运行器归一对照标题14/14、链接14/14、文本14/14；2次读页、1次校验，确认清理 |
| 知乎 yahah-97/activities | budget_exceeded，0条 | 4次读页/11条观察，无候选校验，确认清理；不能据此判断空源/登录/挑战 |
| B站 38061207/video | budget_exceeded，0条 | 4次读页/11条观察，无候选校验，确认清理；不能据此判断空源/登录/挑战 |
| B站 67079745/video | budget_exceeded，0条 | 4次读页/11条观察，无候选校验，确认清理；不能据此判断空源/登录/挑战 |

91-53-41-34 的早期外部比较器未归一链接标题，记为12/14；运行器按引用归一比对14/14。不能把归一匹配说成原始字节相同。yahah 首次收窄指令复测84.32秒内生成10条，标题/链接10/10、原文块仅2/10，运行器拒收，最终0条；因此把对照错误提前纳入主动校验，允许原预算内纠正。后续复测：yahah 76.78秒返回10条，标题/链接/文本各10/10；B站38061207 102.82秒返回10条，标题/链接/封面各10/10、两次校验；B站67079745 87.01秒返回10条，标题/链接/原文/封面各10/10、一次校验。三轮均显式提交通过、execution_error=null、tab_closed=true；因此五源均已有非空真实读取。失败候选不计成功，媒体匹配不代表下载成功或已保存媒体。

未查询组外页或修改 Chrome profile/daemon/扩展/网络配置。原生产仍是 phase1；只读核实现有五源历史文章数均0。独立 `myrss_browser_live_test` 库的真实刷新→入库→HTTP链正在单独验收，截至本提交yahah10条和B站67079745 10条已入库并经同版API查询通过，余下源/重复刷新结果另行追加；不能把它当作生产部署验收。

### 最终真实测试库全链路

完整证据见 [脱敏JSON报告](browser-live-chain-report.json)。最终 Job=succeeded，progress 为 total=5 / completed=5 / succeeded=5 / failed=0；新增44条，同版HTTP API可查询44条。所有条目均有非空标题和合格内容路径，匹配其引用的有界观察；所有运行 execution_error=null、tab_closed=true。

| 目标 | 本轮新增/HTTP条数 | 候选校验次数 |
| --- | --- | --- |
| 知乎 yahah-97 | 10 | 2 |
| B站 67079745 | 10 | 2 |
| 知乎 91-53-41-34 | 10 | 3（剩余0时仍成功显式提交） |
| B站 38061207 | 10 | 1 |
| 知乎 deepseek-75 | 4 | 1 |

随后经真实 Pi 再刷新 deepseek 源：Job=succeeded、新增0，原4条Article ID全部保持，URL没有重复；该结论同时检查成功状态，不以失败时的0新增冒充去重成功。B站67079745本轮为仅标题/链接的条目，没有文本或媒体块，未冒称正文/图片已入库。这里是专用测试库和同版本进程内HTTP应用的完整链路，仍不能代替生产容器/宿主用户服务/真实客户端的部署后验收。

## 协调端审核后的部署

1. 审核明确目标 commit，重新记录当前部署 SHA/镜像并按现有脚本备份。当前已核实基线 `1c2fd8d`，操作前再核实。停止已有宿主 browser-worker 并等清理，避免旧新进程处理同一队列。
2. 仅在 myrss-deploy fetch 功能分支、checkout 审核 SHA（detached），不合并 main。构建该版 API/RSS Worker；这次无迁移。生产私有 Compose 配置设 `MYRSS_BROWSER_WORKER_ENABLED=true`，仅重建/启动 API 与 RSS Worker，不重启数据库/RSSHub/Chrome/网络服务。
3. 在同一用户的 `~/.local/share/myrss-browser/releases/<审核SHA>` 用 git archive 提取相同版本；创建 `~/.local/share/myrss-browser/venv`，安装该 release 的 requirements.lock 和项目包（非 editable），将 current 链接指向它。用户须为现有 Chrome/Pi 的 yuweijie，不复制浏览器凭据或新建 profile。
4. 从[环境模板](../deploy/browser-worker.env.example)安全写入 `~/.config/myrss/browser-worker.env`，父目录0700、文件0600。使用已有生产数据库凭据与本机已发布55432端口，明确生产库名；不打印连接串，不把秘密写进 unit/Git/参数。设置 enabled=true 和 create_blank_group=true。
5. 安装[用户服务](../deploy/myrss-browser-worker.service)，执行 `systemctl --user daemon-reload`、`systemctl --user enable --now myrss-browser-worker`。已只读核实用户管理器 running、Linger=yes，尚无myrss用户服务，无需为本次调整linger；不得为此改 Chrome/daemon/网络配置。服务停止给210秒完成本轮和清理，随后才终止残留进程组。
6. 用原有私有文件凭据在进程内请求一次真实刷新，轮询 Job/每源子项，再查文章列表/详情验证新增、摘要标记、来源链接；重复刷新确认去重，既有已读收藏保持。凭据不进参数/日志。这一步才构成生产刷新链路验收，须另报实际结果。

状态命令按角色分别返回 worker_alive/worker_last_seen_at（RSS/调度）和 browser_worker_alive/browser_worker_last_seen_at，浏览器 pulse 不掩盖普通Worker离线。/health/ready 仍只检查数据库及迁移，不代表任一Worker在线。

部署前只读记录的旧镜像：API `sha256:4277073908e33562bf7fbe77c62fcdb6af41074087096284414743b3ebe46359`，Worker `sha256:727ea5c33888ba7bac8ef596b074e0652c9f434bda77ecfae1a67de32f3a08d7`，Compose容器工作目录确为myrss-deploy；正式执行前重新记录并加rollback标签。

## 回滚

先停宿主用户服务等清理；API/RSS Worker 的 enabled 恢复 false，部署检出/镜像恢复记录的旧版本。旧代码恢复前，对未终结 browser queued/running 任务用受审查事务明确 failed 并推进代次，避免旧 Worker 重新领取未知结果；不删除订阅、文章或阅读状态，不自动重试。没有 schema downgrade。仅回滚宿主代码时，current 与 venv 的项目包均恢复至同一旧 release。

边界仍为 top_level_pre_post_only，不保证事前拦截子资源/中间重定向或 DNS rebinding。原生 fresh-only/原子所有权、证据和候选持久化恢复、完整媒体策略及一般真实性验证仍待后续实现。
