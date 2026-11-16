# GitHub digest ranking style validation

Branch: `feat/server-github-digest-ranking-style`, based on `ea8743ac7b66a3f577da5b4f7add53997470d220` / `origin/main` `c75fbcaafa61448c8d229b1033371463d04acbd9`.

The Claude-authored prompt is defined once in `myrss/translation.py` and imported into `myrss/github_digest.py`. Blurbs target 4–6 sentences / 150–250 characters, with loose validation at 80–320; audience accepts up to 20. Single Chinese numerals no longer trigger the nearby star/gain check, and the hook prefix is removed before validation, rendering and summary storage. Ranking rendering, facts, per-row dropping with a three-row minimum and three validation-feedback attempts remain in place.

The host fetch failed on the existing SSRF guard. Live acceptance used temporary branch modules and a one-off script under `/tmp` in the existing worker container, without changing the installed application, restarting services, building images, opening a database session or writing article rows. `generate_copy(..., dry_run=True)` called the configured real Haiku and `render_html` produced the output below. Temporary host/container scripts and module copies were removed after the run; the rendered artifact is `data/github-digest-dryrun.html` (ignored local data).

Valid rows: **4**, in source order. Blurb character lengths: **239, 204, 229, 215**. Dropped: **backnotprop/plannotator — audience too long**. This live sample was produced before the review fix below. No manual edits were made to model output; its hook still mentions annotation, which belonged to the dropped row. The live run was not repeated after the review fix.

Validation: focused digest suite **44 passed**; final full suite **651 passed in 120.53s**; `.venv/bin/ruff check myrss tests migrations` passed; `.venv/bin/alembic check` after asserting the configured database name ends in `_test` reported **No new upgrade operations detected**. An earlier full run passed 643 tests before the final test additions; a subsequent run using the shared test database encountered a migration/schema failure with cascading setup errors. Final verification uses the isolated `myrss_digest_style_test` database. The only pytest warning in the successful run is the existing Starlette/httpx deprecation. No deployment was performed; production integration and deployment belong to the coordinator.

## Full rendered plain text

🔥 本期看点：AI 写前端别再写老古董，agent 管浏览器，批注一键发回去，连记账都能自己养。

No.1 modern-web-guidance-src ｜ AI 写前端还在用上古写法？给它补补课



写前端最怕 AI 一本正经地给你写一堆老古董代码。这个项目就是给编程 agent 补课的：把现代 Web 平台的 API 用法、最佳实践和浏览器兼容数据做成一组技能，直接塞进 agent 的上下文里。比如做个弹窗，它会引导你用原生 dialog，而不是硬套一坨 JS。内容按 token 精简过，只留模型容易答错的部分。覆盖 250 个特性，从 View Transitions 到 Popover API 都有。想让 agent 写出现代网页，而不是十年前的写法，这个值得装。

⭐ 7,740 · 本周 +5,692 · TypeScript ｜ 适合：用 AI 写前端的开发者

🔧 上手：npx modern-web-guidance@latest install

No.2 astryx ｜ Meta 的设计系统，连 AI 都能照着搭界面



Meta 内部用了八年的设计系统，现在开源了，用 React 19 加 StyleX 做。它给你 150 多个无障碍组件、暗色模式和现成模板，还带一个 CLI。不锁死的意思是：组件能拆开用，真要改就 swizzle 把源码拷进项目，自己拥有。换肤是覆盖 CSS 变量，样式也能用 Tailwind 或 CSS modules 覆盖。人和 AI 助手共用同一套文档和工具，目前还是 Beta，生产用前先摸摸底。

⭐ 29,304 · TypeScript ｜ 适合：想要可改造设计系统的 React 团队

🔧 上手：npm install @astryxdesign/core @astryxdesign/theme-neutral @stylexjs/stylex

No.3 agent-browser ｜ AI 的浏览器遥控器，一条命令走一步



让 AI agent 直接用命令行操控浏览器。页面会被 snapshot 成一段带编号的无障碍树，比如 @e1 对应一个链接，agent 点它、再看结果，一步步推进。浏览器在命令之间保持打开，所以每一步只是一条短命令，不用反复重启。底层走 Chrome DevTools Protocol，也能接上你已经开着的 Chrome，还能当 MCP 服务用。适合让 agent 自动填表、抓页面、做回归测试。小提醒：ref 只对当前快照有效，页面一变就得重新拍一张。

⭐ 51,843 · 本周 +4,217 · Rust ｜ 适合：想让 agent 自动操作网页的开发者

🔧 上手：npm install -g agent-browser

No.4 sure ｜ 原公司停摆的理财 App，社区接着养



Maybe Finance 当年花了将近一百万美元做的个人理财应用，后来开源、项目停摆，社区接过来维护了一个分支，叫 Sure。它能自托管，用 Docker 跑起来，浏览器、macOS 桌面端、手机端、API 和 LLM agent 都能接，数据留在自己的机器上。想要一个不把账单交给第三方的记账工具，它就是为此而生。注意：它是 Maybe 的社区分支，不隶属原公司，名字和商标的规则也要看清楚。性能问题有公开面板，欢迎动手优化。

⭐ 15,870 · 本周 +4,556 · Ruby ｜ 适合：想自托管记账、会折腾 Docker 的人

## Review follow-up

`generate_copy` now treats row drops as a failed attempt while attempts remain, and sends every dropped repo and reason back through `validation_error`. A partial result meeting the minimum is accepted only on attempt three. At that final acceptance, a hook containing a dropped project's repo or name (case-insensitive) is replaced with `No.1 <name>：<headline>` from the first project actually shown in source order, capped at 60 characters; long names are bounded to leave room for the headline. The requested name-match fallback does not detect purely descriptive references that contain neither the dropped repo nor its name.

Production dedupe is applied before candidate selection: `run_slot` calls `select_candidates(candidates, previous_repos(db, slot_at))`; `previous_repos` queries `GithubDigestRepo.featured_at >= slot_at - timedelta(days=30)`. Accordingly, astryx and agent-browser featured on November 13 and sure featured on November 16 are excluded from the next November 18 slot. `run_dry_run` deliberately passes an empty history set to `select_candidates`, so their presence in the live preview does not bypass production dedupe.

Review validation: focused digest suite **50 passed**; final full suite **657 passed in 119.95s** on `myrss_digest_style_test`; Ruff and diff whitespace check passed. No additional live model call, deployment or production DB write was performed for this review.
