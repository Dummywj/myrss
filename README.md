# myrss

自托管 RSS 信息聚合服务。客户端导入 OPML；服务端保存订阅，定时或按需更新 RSS / Atom，并向多个客户端提供文章与阅读状态。

已实现第一版标准 RSS / Atom 更新服务：认证、订阅与分组管理、OPML 导入、持久化任务、HTTP 采集、文章查询、阅读状态和定时刷新。

- [服务端功能与架构](docs/architecture.md)
- [HTTP API 设计](docs/http-api.md)
- [MCP 接入与客户端配置](docs/mcp.md)｜5 个只读工具和 `mark_articles_read`。单篇传 `{"article_ids":["a"]}`，批量传 `{"article_ids":["a","b"]}`。默认 `is_read=true`，设为 `false` 可标为未读。重复调用幂等，保留星标，不修改订阅或订阅源，也不删除数据。
- [运行与验证](docs/running.md)
- [开发、分支与部署约定](docs/development.md)
- [客户端 HTTP OpenAPI 快照](contracts/http-api.openapi.json)

第一版按个人使用、多端同步设计；保留用户数据边界，暂不提供公开注册。采用 Python + FastAPI + PostgreSQL，API 和采集进程分别运行，共用代码和数据库。

采集只走两条路：订阅源的 RSS（没有 RSS 的网站用服务器内网自建的 RSSHub 生成），以及 RSS 只给摘要时按链接下载原网页提取全文（遵守 robots 规则、限速，不运行脚本、不登录）；另外每周日、二、五生成一期「GitHub 热门」。
