# 用 MCP 阅读 MyRSS 和更新已读状态

客户端选择 [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports)，地址填 `https://<your-host>/myrss/mcp`。反向代理应将该路径转发到 FastAPI 的 `/mcp`，保留认证和协议头。浏览器客户端的 Origin 需列入 `MYRSS_ALLOWED_ORIGINS`。

## 创建和撤销令牌

在服务端为已有用户单独创建令牌。将 `owner` 换成实际用户名。

```sh
myrss token-create --user owner --name mcp
```

在私密终端保存仅显示一次的令牌，将其安全注入客户端环境变量 `MYRSS_MCP_TOKEN`。不要把令牌写进仓库、日志或聊天记录。使用 `myrss token-list` 查询 ID，使用 `myrss token-revoke <id>` 撤销。

MCP 提供 5 个只读工具和 1 个写入工具 `mark_articles_read`。写入仅限当前用户的文章已读状态，不能修改订阅或订阅源，也不能删除数据。 该令牌也能访问普通 MyRSS API，包括非管理员可用的写接口。仅向可信客户端提供令牌。每次经过认证的请求都计入常规 API 限流。

## 客户端配置

[Codex](https://developers.openai.com/codex/mcp/) 在 `~/.codex/config.toml` 添加以下配置。

```toml
[mcp_servers.myrss]
url = "https://local.xinsuanzhiqing.com/myrss/mcp"
bearer_token_env_var = "MYRSS_MCP_TOKEN"
```

[Claude Code](https://code.claude.com/docs/en/mcp) 使用单引号保留变量引用，由客户端在连接时展开。

```sh
claude mcp add --scope user --transport http myrss https://local.xinsuanzhiqing.com/myrss/mcp \
  --header 'Authorization: Bearer ${MYRSS_MCP_TOKEN}'
claude mcp list
```

支持环境变量展开的通用客户端可使用以下配置。其他客户端请在其私密设置中配置 `Authorization: Bearer <token>`。

```json
{
  "mcpServers": {
    "myrss": {
      "type": "http",
      "url": "https://local.xinsuanzhiqing.com/myrss/mcp",
      "headers": {"Authorization": "Bearer ${MYRSS_MCP_TOKEN}"}
    }
  }
}
```

## 读取示例

- 用 `list_groups` 查看分组和直属订阅统计，再用 `list_subscriptions` 筛选 `only_with_unread=true` 的订阅。
- 用 `list_articles` 查询 `days=7`、`is_read=false` 的文章。保留筛选条件，将 `next_cursor` 作为下一页的 `cursor`。分组筛选包含子分组，重名时请使用 ID。
- 用 `search_articles` 传入 `query`。向量服务或索引不可用时自动回退到关键词搜索。
- 用 `get_article` 传入 `article_id`，默认优先返回中文，缺译时返回原文。可选 `language=original` 或 `both`。继续阅读时保持语言不变，将 `next_offset` 传给 `offset`。

## 标为已读或未读

调用 `mark_articles_read` 时，将下列参数中的示例 ID 换成文章列表返回的 `id`。

- 单篇标为已读，传入 `{"article_ids":["a"]}`，默认 `is_read=true`。
- 批量标为已读，传入 `{"article_ids":["a","b"]}`。
- 恢复未读，传入 `{"article_ids":["a","b"],"is_read":false}`。

每次传入 1 至 50 个 ID。只要有一篇文章不存在、未发布或当前用户不可见，整批就会返回 `not_found`，所有文章均保持原状。操作幂等，重复调用会刷新 `updated_at`，星标始终保留。

成功时，`updated_count` 表示去重后的文章数，包含已处于目标状态的文章。`is_read` 表示目标状态，`items` 按 ID 首次出现的顺序返回每篇文章的 `article_id`、`is_read`、`is_starred` 和 `updated_at`。

## 传输协议

服务无会话，每次 POST 发送一个 JSON-RPC 消息。支持协商 2025-06-18、2025-03-26、2024-11-05。客户端应发送 `Accept: application/json, text/event-stream`。请求返回 JSON，通知返回空的 202。GET 返回 405，不提供旧版 SSE 端点。
