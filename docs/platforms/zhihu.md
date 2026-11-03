# 知乎

每条中间列和详情标题附近必须清楚显示内容类型，不能只显示“知乎”。标签优先使用 `content_type_label`；未知类型保留可读原值并兼容未来新增类型。

| content_type | 中文标签 | 识别依据 |
| --- | --- | --- |
| activity | 动态 | 活动条目或无法细分的动态 |
| pin | 想法 | /pin/ |
| answer | 回答 | /question/.../answer/... 或 /answer/... |
| article | 文章 | zhuanlan.zhihu.com/p/... |
| video | 视频 | /zvideo/ 或明确视频类型 |
| column | 专栏 | 专栏链接 |
| post | 动态 | 旧契约通用帖子 |
| audio | 音频 | 来源声明 |
| other | 其他 | 来源声明 |

浏览器明确 `content_type` 优先，缺省才按原文 URL 推断；RSSHub 根据每个条目的原文 URL 推断，而非把整个 activities 源统一叫“动态”。转发的活动与被转发原文无法仅靠 URL 区分时，以来源可确认的类型为准。

文字条目遵循 [text.md](text.md)：右栏完整原文与行内图片，中间列正文首图，无图无封面。视频条目遵循 [video.md](video.md)。zhimg.com 图片经认证代理添加 `Referer: https://www.zhihu.com/`。
