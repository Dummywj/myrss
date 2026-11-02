# myrss

自托管 RSS 信息聚合服务。客户端导入 OPML；服务端保存订阅，定时或按需更新 RSS / Atom，并向多个客户端提供文章与阅读状态。

已实现第一版标准 RSS / Atom 更新服务：认证、订阅与分组管理、OPML 导入、持久化任务、HTTP 采集、文章查询、阅读状态和定时刷新。

- [服务端功能与架构](docs/architecture.md)
- [HTTP API 设计](docs/http-api.md)
- [运行与验证](docs/running.md)
- [开发、分支与部署约定](docs/development.md)
- [浏览器采集 Agent 契约](docs/agent-contract.md)
- [Apple 客户端任务书](docs/apple-client-task.md)
- [客户端 HTTP OpenAPI 快照](contracts/http-api.openapi.json)

第一版按个人使用、多端同步设计；保留用户数据边界，暂不提供公开注册。采用 Python + FastAPI + PostgreSQL，API 和采集进程分别运行，共用代码和数据库。

先完成标准订阅更新闭环，再接入 Chrome + OpenCLI 的站点适配与全文提取。具体依赖版本在实现时锁定。
