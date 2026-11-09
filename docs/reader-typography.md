# 阅读器排版规范（Mac / iPhone 共用）

适用范围：MyRSS 客户端所有文章正文（英文原文、中文译文、知乎、清水河畔、官方博客、HN 等）。Mac 与 iPhone 使用同一份 HTML 模板（`MyRSSKit/ArticleHTML.swift` 的 `ArticleHTML.document`），只靠响应式 CSS 区分断点，不另写平台样式。原生标题区的宽度和边距取自同一组常量（`Theme.swift`），保证标题与正文左边缘对齐。

## 1. 设计依据

- **W3C 中文排版需求（clreq）**：横排正文以两端不强制对齐的左对齐为稳妥选择；行距宜大于西文，约为字号的 1.7–2.0 倍；一行约 35–45 字为宜；标点避头尾（`line-break: strict`）、标点悬挂本规范不启用（会让标题的开括号探出版心）；中西文之间留出约四分之一字宽的间隙（`text-autospace`）；中文不使用斜体，强调用着重号、加粗或换字体，本规范统一用字重。
- **Apple Human Interface Guidelines · Typography / Reading**：正文使用系统字体与 Dynamic Type，不低于 17pt；阅读列宽受限，不随屏幕无限拉宽；对比度满足 WCAG AA（正文 ≥ 7:1，次要文字 ≥ 4.5:1）；尊重浅色与深色外观。
- **少数派（sspai）式中文阅读**：正文 16–18px，字间距略微放开（约 0.02em），段间距代替首行缩进，段落之间留白清爽；标题与正文之间字号差温和（不用巨大的 H1）；图片居中、带小号灰色图注；引用块有左侧色条；链接用细下划线而非高饱和蓝字。

## 2. 基础变量

模板里一切尺寸以 `em` 表示，根值只有一个：

| 变量 | 值 | 说明 |
| --- | --- | --- |
| `--fs` | 由原生传入，默认 17px | iPhone 受 Dynamic Type 影响（`@ScaledMetric`）；范围夹在 12–72 |
| 正文字号 | 窄屏 `1 × --fs`；≥ 700px 为 `1.0588 × --fs`（默认 18px） | 桌面阅读距离更远，略大 |
| 字体栈 | `-apple-system, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif` | 西文用 SF，中文落到苹方 |
| 代码字体 | `ui-monospace, "SF Mono", Menlo, monospace` | |

## 3. 版心与断点

| 视口宽度（CSS px） | 正文区外边距（左右） | 版心最大宽度 | 说明 |
| --- | --- | --- | --- |
| < 600（iPhone、窄窗口） | 20px | 无上限，铺满 | 390pt iPhone 每行约 20 个汉字，行宽完整利用 |
| 600 – 999（Mac 普通窗口） | 32px | `38em`（≈ 684px） | 每行约 38 个汉字 / 75 个西文字符 |
| ≥ 1000（Mac 宽窗口） | 40px | `38em`，居中 | 两侧留白均衡，不会因窗口变宽而拉长行 |

- 版心始终水平居中；窄屏**不得**设置会让内容偏向左侧的固定宽度、`min-width`、`min-height` 或 `100vh`。
- 页面底部留白 `4.5em`，顶部 `0.5em`（标题由原生视图或正文内的 `h1` 提供）。
- 原生标题区使用 `Theme.readerWidth`（= 38em × 18px + 左右边距）与 `Theme.readerInset`，与正文对齐。

## 4. 正文

| 项目 | 规范 |
| --- | --- |
| 行高 | 窄屏 1.75，≥ 700px 为 1.85（中文需要更疏） |
| 字间距 | `0.015em`（中西混排整体微松；代码不适用） |
| 对齐 | `text-align: left`（不用两端对齐，避免西文单词间出现河流） |
| 断行 | `line-break: strict`；`overflow-wrap: break-word`；`text-wrap: pretty` |
| 段间距 | 段后 `1.1em`；不使用首行缩进；段落内连续 `<br>` 超过 2 个压缩为 1 个段落间距 |
| 中西文间距 | `text-autospace: normal`（WebKit 支持时由浏览器自动加四分之一字宽）；不支持时保持原样，不手动插空格 |
| 标点 | `text-spacing-trim: space-first`（不支持则忽略）；不启用标点悬挂 |
| 字体平滑 | `-webkit-font-smoothing: antialiased` |

## 5. 标题层级

字号以正文 `em` 计，字重 650，行高 1.35，字间距 `0.01em`，`text-wrap: balance`。

| 标签 | 字号 | 上间距 | 下间距 | 颜色 |
| --- | --- | --- | --- | --- |
| h1 | 1.6em | 0（若非首元素 1.6em） | 0.7em | 墨色 |
| h2 | 1.3em | 2em | 0.6em | 墨色 |
| h3 | 1.12em | 1.7em | 0.5em | 墨色 |
| h4 | 1em | 1.5em | 0.4em | 次要色 |
| h5 / h6 | 0.95em | 1.4em | 0.4em | 次要色 |

标题紧跟标题时，上间距折半；标题不使用分隔线、背景色或编号装饰。`details > summary` 视同 h4（字重 600）。

## 6. 列表、引用、分隔线

- **列表**：左缩进 `1.5em`；项间距 `0.4em`；嵌套列表上间距 `0.4em`；列表内段落段后 `0.5em`；`ul` 圆点用系统默认，`ol` 数字等宽对齐（`font-variant-numeric: tabular-nums`）。
- **引用**：左侧 3px 强调色（强调色 55% 透明度）；背景使用淡底色 token（见 §10）；内边距 `0.6em 1em`；右侧圆角 8px；文字用次要色；其中首段上边距、末段下边距为 0。
- **分隔线**：1px 发丝线，上下 `2em`。
- **定义列表**：`dt` 字重 600；`dd` 左缩进 `1.4em`。

## 7. 代码

- 行内 `code`：等宽 `0.86em`，淡底色，圆角 4px，左右内边距 `0.35em`。
- 代码块 `pre`：内边距 `14px 16px`（窄屏 `12px 14px`）；圆角 10px；1px 发丝线描边；淡底色；`line-height: 1.55`；字号 `0.85em`；**窄屏横向滚动**（`overflow-x: auto; white-space: pre`），不强制折行，避免打乱缩进；块内不再套行内样式。
- `kbd`：`0.8em`，圆角 5px，下边框 2px。

## 8. 表格

- 外层容器宽度不超过版心；超宽表格**在表格内部**横向滚动（`display: block; overflow-x: auto`），绝不撑宽页面。
- 单元格内边距 `0.4em 0.7em`；1px 发丝线；表头淡底色、字重 600；偶数行淡底色；字号 `0.94em`（窄屏 `0.9em`）；顶部对齐，左对齐。
- 表格忽略源 HTML 的 `width`、`style`、`bgcolor` 属性。

## 9. 图片与图注

- 图片：宽度**固定为版心的 75%**（`max-width: 75%`），居中，圆角 8px，上下 `1.4em`；`height: auto`，忽略源 HTML 的 `width`、`height`、`style`、`srcset`。极小图（原始宽度 < 版心 75%）按原始尺寸，由 `max-width` 约束而不放大。
- `figure`：左右边距 0；图片与图注间距 `0.8em`。
- `figcaption`：宽度同图片（75%），居中，字号 `0.85em`，次要色，行高 1.5。
- 视频与 `iframe`：宽度 100%，16:9，圆角 10px。
- `svg`、`video`：`max-width: 100%`，`height: auto`。
- 图片失败加载或无尺寸时，不得出现负间距或空白块；空的 `figure` 删除。

## 10. 链接与强调

- 链接：强调色 + 1px 同色 40% 透明度下划线（`border-bottom`），悬停时下划线完全不透明；不使用默认的浏览器蓝色与粗下划线。长 URL 允许在任意位置断行（`overflow-wrap: anywhere` 只作用于 `a`）。
- 强调：`em`、`i`、`cite`、`dfn`、`var`、`address` 一律 `font-style: normal`；`em`、`i` 字重 600。`strong`、`b` 字重 650。
- `mark`：强调色 20% 底，圆角 3px。`sup`/`sub`：`line-height: 0`。

## 11. 颜色 Token

| Token | 浅色 | 深色 | 用途 |
| --- | --- | --- | --- |
| 背景 | `#fbfaf8` | `#1c1d21` | 页面背景（与原生阅读区同步，来自 `ArticleHTML.readerBackground`） |
| 墨色（正文） | `#26282d` | `#dcdee3` | 正文、标题 |
| 次要色 | `#6a6f78` | `#9a9ea8` | 引用、图注、h4 以下、页脚 |
| 强调色 | `#2563c9` | `#82b2ff` | 链接、引用色条 |
| 发丝线 | `#0000001a` | `#ffffff1f` | 分隔线、表格边框、代码块描边 |
| 淡底色 | `#0000000a` | `#ffffff0d` | 代码、引用、表头 |

对比度：墨色 / 背景 ≈ 13:1（浅）与 ≈ 11:1（深）；次要色 / 背景 ≥ 4.8:1。

## 12. 篇尾（Footer）

- 篇尾与正文之间：上间距 `2.4em`，1px 发丝线，内边距 `1em`。
- HN 元信息：`<footer class="hn-meta">`，字号 `0.8em`，次要色，格式 `HN · N points · M comments`，其中 HN 与评论数均链接到讨论页；链接继承文字颜色（不用强调色）。
- 来源链接：由原生工具栏的“打开原文”提供，不在网页内重复渲染。
- 篇尾是正文最后一个可见元素，之后只有底部留白（`4.5em`）；正文末尾的空段落、空 `div`、`<br>` 一律删除，保证篇尾上方不出现大块空白。

## 13. 源 HTML 规范化

在进入模板前（`ArticleHTML.normalizeSource`）统一处理，使不同来源的结构得到同一种版式：

1. 删除所有元素上的内联 `style`、`width`、`height`、`bgcolor`、`align`、`color`、`face`、`size`、`class` 与 `data-*` 尺寸属性（`data-rawwidth` 等），保留 `href`、`src`、`alt`、`title`、`colspan`、`rowspan`、`start`。
2. 反复删除空容器（`<p>`、`<div>`、`<span>`、`<section>`、`<figure>`、`<figcaption>` 仅含空白、`&nbsp;`、`<br>`），嵌套的空容器逐层剥掉。
3. 连续 3 个及以上的 `<br>` 折叠为 2 个（保留一个空行，清水河畔等纯 `<br>` 分段的帖子仍保持段落感）；块级元素首尾的 `<br>` 删除。
4. 删除文档末尾的空节点（空 `p`、空 `div`、孤立 `<br>`、`&nbsp;`）。
5. 不改变文字内容与链接目标。

## 14. 实现与验证

- 模板：`ArticleHTML.document(body:fontSize:dark:lead:embed:)`；CSS 全部内联在模板内，不依赖外部资源（CSP 为 `default-src 'none'`）。
- 回归：`ReaderTypographyTests` 检查规范化与关键 CSS 约束；`TypographySnapshotTests` 在设置 `MYRSS_TYPO_SHOTS`（输出目录）与 `MYRSS_TYPO_DATA`（文章 JSON / HTML 目录）后离屏渲染 WKWebView 并输出截图与溢出指标。
- 截图验证矩阵：宽度 390（iPhone）/ 720 / 1100（Mac）× 浅色 / 深色 × 4 篇代表文章（长篇英译中、Anthropic/OpenAI 官方文章、知乎回答、清水河畔帖子）。截图存于 `clients/apple/screenshots/typo-*.png`。
- 验收标准：任何宽度下 `document.documentElement.scrollWidth <= clientWidth`（无横向溢出）；正文右边缘与视口右边缘的距离等于设定的外边距（窄屏左右对称）；文末最后一个可见元素下方空白等于底部留白。
