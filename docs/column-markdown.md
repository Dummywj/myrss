# 专栏正文的 Markdown 与 HTML 约定

原文和译文使用相同的 HTML 结构。以下属性可供阅读器直接识别。

## 双图

单独一行写 `:::pair`，后面可选写一条总图注。块内恰好两行图片，两行之间可以留空行。用单独一行 `:::` 结束。

```markdown
:::pair 城市的清晨和黄昏
![清晨](morning.jpg)
![黄昏](evening.jpg)
:::
```

- 外层是 `figure[data-layout="image-pair"]`，按原顺序包含两个 `figure[data-layout="image-pair-item"]`，每个子图包含一张 `img`。
- 有总图注时，仅在外层末尾输出 `figcaption[data-layout="image-pair-caption"]`。每张图片仍保留自己的 `alt`。没有总图注时，非空的 `alt` 同时作为该子图内的 `figcaption`。
- 图片入库时保留已有正整数 `width` 和 `height`，从可读的本地栅格图片补齐缺失值。尺寸可用于等高排版，客户端仍需兼容缺少尺寸的图片。
- 普通相邻图片保持原布局。代码块中的围栏只作示例。

## 提示引用

```markdown
> [!NOTE] **标题** 正文
>
> 第二段可以包含链接和行内代码。
```

类型标记可以单独占一行。输出为 `blockquote[data-callout]`，属性值限定为 `note`、`tip`、`important`、`warning`、`caution`。标记本身不进入正文。INFO、ABSTRACT、SUMMARY、EXAMPLE、QUOTE 归为 note，TODO 归为 important。

## 数学公式

`$$…$$`、`\[…\]`、`\(…\)`、`$latex …$` 和无歧义的行内 `$…$` 保留为文本，由客户端渲染。行内单美元符号紧贴公式，数字开头时请使用明确的运算符或变量。容易与金额混淆的公式可用 `\(…\)`。
