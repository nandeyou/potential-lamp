# M6 增量：阅读（Legado）书源备份导入适配

> 这是 M1–M5 交付之后的增量能力，不改变已确认的设计边界：
> 仍然只支持 v1 子集（GET + HTTPS，CSS / Regex / JSONPath，无 JavaScript、POST、登录态、验证码、付费绕过），
> 不内置书源、不提供书源下载。适配层只做**格式转换**：把 Legado 备份中能用 v1 表达的书源转成 v1 书源，
> 再走原有的校验、预览、冲突处理与导入流程；跑不了的条目逐条跳过并给出原因。

## 1. 支持的输入

粘贴 JSON 导入 / 从文件导入现在同时识别以下三种 Legado 备份形态：

| 输入 | 示例 | 识别规则 |
|---|---|---|
| 单个 Legado 书源 | `{ "bookSourceUrl": "https://…", "bookSourceName": "…", "ruleSearch": {…}, … }` | 顶层对象含 `bookSourceUrl` 或 `bookSourceName`，且不含 `schemaVersion` |
| Legado 书源数组（源仓库备份包的常见形态） | `[ { "bookSourceUrl": … }, { … }, … ]` | 顶层数组，且至少有一项含 `bookSourceUrl` / `bookSourceName` |
| 包装对象 | `{ "sources": [ { "bookSourceUrl": … }, … ] }` | 无 `format` / `schemaVersion`，`sources` 数组含 Legado 条目 |

原生 v1 单源 / 批量包（含 `schemaVersion` 或 `format: "novelreader.sources"`）仍走原流程，行为不变。

## 2. 字段映射

| Legado 字段 | v1 字段 | 规则 |
|---|---|---|
| `bookSourceUrl` | `baseUrl` + `id` | 取 `scheme://host[:port]`；`id = legado-<host 规范化>`（小写字母/数字/`.`/`-`，最长 64；批内重复追加 `-2`、`-3`…）。`http://` 站点在严格 HTTPS 下跳过 |
| `bookSourceName` | `name` | 去首尾空白与换行，最长 80 字符；为空用 host |
| `enabled` | `enabled` | 缺省 `true` |
| `charset` / `bookSourceCharset` | `charset` | `auto` / `utf-8` / `gbk`（含 `gb2312`）/ `gb18030`，其它按 `utf-8` |
| `header`（JSON 字符串或对象） | `headers` | 过滤非法头名、CR/LF、超长与黑名单头（Host / Connection 等）；出现 `Cookie` / `Authorization` / `Proxy-Authorization` 直接跳过（需要登录态） |
| `searchUrl` | `searchUrl` | `{{key}}` / `{{searchKey}}` / `{{keyword}}` → `{{keyword}}`；`{{baseUrl}}` → 站点根地址；`{{page}}` → `1`；其余变量、JS、POST/请求选项（`url,{…}`）、`http://` 均跳过 |
| `ruleSearch.bookList` | `rules.search.list` | CSS / JSONPath |
| `ruleSearch.name` / `author` / `lastChapter` | `rules.search.name` / `author` / `latestChapter` | `lastChapter` 无法转换时省略该可选字段，不跳过整条 |
| `ruleSearch.bookUrl` | `rules.search.detailUrl` | URL 字段：未写后缀默认取 `href` |
| `ruleBookInfo.name` / `author` / `intro` | `rules.detail.name` / `author` / `intro` | 必填，缺失则跳过 |
| `ruleBookInfo.coverUrl` | `rules.detail.coverUrl` | URL 字段：未写后缀默认取 `src` |
| `ruleBookInfo.tocUrl` | `rules.detail.tocUrl` | 空 → `{{bookUrl}}`；支持 `{{bookUrl}}` / `{{baseUrl}}` 模板、绝对 https 地址、`/` 开头相对路径或选择器 |
| `ruleToc.chapterList` / `chapterName` / `chapterUrl` | `rules.toc.list` / `name` / `url` | `chapterUrl` 默认取 `href` |
| `ruleContent.content` | `rules.content.text` | CSS / JSONPath |
| `ruleContent.replaceRegex` | `rules.content.clean` | 仅保留「替换为空」的 `##正则##` 条目（最多 30 条）；带替换文本的条目、无法编译的正则、注释行丢弃 |
| 其它 Legado 字段（`weight`、`customOrder`、`enabledExplore`、`ruleExplore` 等） | — | 忽略 |

## 3. 选择器支持范围

- **支持**：裸 CSS 选择器、`@css:…`、`@json:…` 与裸 `$.…` / `$[…` JSONPath；
  单后缀 `@text`、`@ownText`、`@textNodes`（按文本处理）、`@href`、`@src`、`@content` 等属性后缀；
  单段旧式写法 `class.x` → `.x`、`id.x` → `#x`、`tag.x` → `x`。
- **不支持（该条书源跳过）**：`@js:` / `<js>`、`@XPath:` / `//…`、`&&` / `||` / `%%` 组合选择器、`@html` / `@all`、
  多段旧式选择器（如 `class.a@tag.b@text`）、列表倒序前缀 `-` / `+`、Legado 模板 `{{…}}`（`searchUrl` / `tocUrl` 白名单之外）。
- **有损转换**：字段选择器尾部的 `##正则##替换` 净化会被剥离（v1 字段提取不做后处理）；`@textNodes` 按 `@text` 处理。

## 4. 预览与导入界面

- 预览页顶部显示「Legado 备份适配」：可适配 N 个 / 跳过 M 个；
- 「已跳过」分区逐条列出示意图：第几项、原书源名、跳过原因（最多显示前 80 条，其余汇总计数）；
- 可适配条目仍按原流程展示摘要、冲突（同 id 已存在 → 替换 / 取消）与导入；
- 若全部条目都被跳过，则显示汇总错误且不可导入；被跳过的条目不会写入数据库。

## 5. 合规边界（未放宽）

- 不引入 JavaScript 引擎、不实现 POST、不保存/伪造 Cookie 或登录态、不处理验证码、不做任何付费/DRM/反爬绕过；
- 适配层只做本地静态 JSON 转换，不联网；书源是否可用由用户自行编写的规则与网络环境决定，仍通过「测试」逐源验证；
- 仅用于你有权访问的公开内容；备份包里那些依赖登录、付费、验证码或反爬规避的源会被自动跳过。

## 6. 测试

`Packages/NovelKit/Tests/NovelKitTests/LegadoSourceAdapterTests.swift`（9 个用例）：
单源适配全字段断言、数组混合（可转换 + JS / POST / XPath / 组合选择器逐条跳过）、JSONPath 与模板变量、
旧式单段选择器、全部跳过的汇总错误、`{"sources":[…]}` 包装、同域 id 去重、http 与 Cookie 跳过、原生 v1 回退。
